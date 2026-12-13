package render

import "core:log"
import "core:math"
import "core:math/linalg"
import "core:slice"

import "cinnabar:core/gpu"
import format "cinnabar:engine/asset/format"
import "cinnabar:engine/ecs"

// The decals (see docs/rendering/decals.md#decals). A Decal is a box that projects a decal material, base
// color, normal, roughness, metallic and emission, onto the opaque surfaces inside it. Each frame writes the decals that
// the view sees as records relative to the camera, in the order that they draw in. The cluster pass writes a bit for each
// decal that reaches a cluster, and the forward pass loops over the bits of its pixel's cluster and paints the surface
// before the light shades it (see decals.hlsli). The prepass is not touched, so the ambient occlusion, the global
// illumination's rays and the shadow masks see the surface without them.

// At most this many decals in a view. The ones with the lowest order are left out.
MAX_DECALS :: 1024
// A decal whose bounding sphere shows fewer pixels across than the first fades out between the two, and draws at all
// above the first.
DECAL_FADE_PIXELS :: [2]f32{2, 4}
// The least angle, in radians, that a Decal's max_angle is taken as, which keeps its fade defined.
DECAL_MIN_ANGLE :: 0.01

// Decal_Record matches Decal_Record in decals.hlsli: a decal's box relative to the camera, with its axes and each one's
// half size in w, and its material's parameter block in the frame's material table. The surface's angle fades the decal
// by saturate(cos * angle_scale + angle_bias) for the cosine between the surface's normal and the decal's -z.
Decal_Record :: struct {
	center:      [3]f32,
	material:    u32,
	axes:        [3][4]f32,
	opacity:     f32,
	layers:      u32,
	angle_scale: f32,
	angle_bias:  f32,
	depth_fade:  f32,
	_:           [3]f32,
}

#assert(size_of(Decal_Record) == 96)

// Decals is the decals' state between frames, in the Renderer: the extractor, which is made again in renderer_reload,
// and the buffer of the clusters' bitmasks, which grows with the frame's size and the count of decals.
Decals :: struct {
	extractor:     Extractor,
	// The default decal material's GUID, which a Decal without a material, or with one that is not a decal, draws with.
	default_guid:  format.Guid,
	masks:         gpu.Buffer,
	// The masks' size in bytes.
	mask_capacity: int,
	// Whether a frame with more than MAX_DECALS decals said so.
	capped:        bool,
}

// DEFAULT_DECAL_MATERIAL is the engine's default decal material (decal.material), which a Decal without a material, or
// with one that is not a decal material, draws with.
DEFAULT_DECAL_MATERIAL :: #load("../content/materials/decal.material.meta", string)

// Decal_Frame is one view's decals, in frame memory: their records, in draw order, and the clusters' bitmasks.
@(private)
Decal_Frame :: struct {
	records: []Decal_Record,
	upload:  gpu.Upload,
	masks:   Buffer,
	// Whether the clusters bin the decals this frame.
	binned:  bool,
}

// Decal_Use is a decal material as a frame draws it: where its block is in the frame's material table, and whether its
// textures are resident, so that it can draw.
@(private = "file")
Decal_Use :: struct {
	block: u32,
	ready: bool,
}

@(private)
decals_init :: proc(d: ^Decals, w: ^ecs.World) {
	decals_register(d, w)
	d.default_guid, _ = format.meta_guid(DEFAULT_DECAL_MATERIAL)
}

// decals_register makes the decals' extractor, in init and after a code reload.
@(private)
decals_register :: proc(d: ^Decals, w: ^ecs.World) {
	d.extractor = extractor(w, {ecs.read(w, Decal)})
}

@(private)
decals_destroy :: proc(d: ^Decals, r: ^Renderer) {
	r.platform.gpu_destroy_buffer(d.masks)
	d.masks = {}
}

// decal_layer_flags are the bits of an instance record's flags that a Decal_Receiver gives (see INSTANCE_LAYERS_SHIFT):
// the layers that its mesh takes, flipped in layer 0, so that the zero that records without one hold is layer 1.
@(private)
decal_layer_flags :: proc "contextless" (receiver: []Decal_Receiver) -> u32 {
	layers := u8(1)
	if len(receiver) > 0 {
		layers = receiver[0].layers
	}
	return u32(layers ~ 1) << INSTANCE_LAYERS_SHIFT
}

// decal_axes are a decal's unit axes in the world and the half size along each: its extent, times its Transform's
// scale.
decal_axes :: proc(d: Decal, pose: ecs.Transform) -> (axes: [3][3]f32, half: [3]f32, ok: bool) {
	for a in 0 ..< 3 {
		unit: [3]f32
		unit[a] = 1
		axes[a] = linalg.normalize(linalg.quaternion128_mul_vector3(pose.rotation, unit))
		half[a] = d.extent[a] * abs(pose.scale[a])
		if !(half[a] > 0) || math.is_inf(half[a]) {
			return {}, {}, false
		}
	}
	return axes, half, true
}

// decal_angle_fade gives the scale and bias of the fade by the angle between the surface and the decal: a surface fully
// takes the decal below 75% of max_angle, and takes none at max_angle.
decal_angle_fade :: proc(max_angle: f32) -> (scale, bias: f32) {
	angle := clamp(max_angle, DECAL_MIN_ANGLE, math.PI)
	full, none := math.cos(angle * 0.75), math.cos(angle)
	scale = 1 / (full - none)
	return scale, -none * scale
}

// decal_pixel_fade is how much of its opacity a decal keeps by the pixels that its bounding sphere shows across: all
// above the larger of DECAL_FADE_PIXELS and none below the smaller.
decal_pixel_fade :: proc(pixels: f32) -> f32 {
	fade := DECAL_FADE_PIXELS
	return clamp((pixels - fade[0]) / (fade[1] - fade[0]), 0, 1)
}

// Decal_Candidate is a decal that a frame may draw, with what orders it.
@(private = "file")
Decal_Candidate :: struct {
	order:  i32,
	entity: ecs.Entity,
	record: Decal_Record,
}

// decal_before is whether a decal draws before another: by order, then by entity, so the order is the same every frame.
@(private = "file")
decal_before :: proc(a, b: Decal_Candidate) -> bool {
	if a.order != b.order {
		return a.order < b.order
	}
	return a.entity < b.entity
}

// extract_decals writes the frame's decals relative to the camera, in draw order, and uploads them. A decal draws if its
// entity is shown, its box is in the view, it has a box, and its material's textures are resident. It adds each material's
// block to the table, and keeps the textures of every live decal resident, also of one that is out of view, so that a
// decal that comes into view does not pop. It sets Frame.decals, nil without decals.
@(private)
extract_decals :: proc(f: ^Frame, w: ^ecs.World, hidden: []u32, table: ^Material_Table) {
	r := f.renderer
	platform := r.platform
	d := &r.decals
	planes := frustum_planes_6(f.view_projection)
	uses := make(map[format.Guid]Decal_Use, platform.frame_allocator)
	candidates := make([dynamic]Decal_Candidate, platform.frame_allocator)
	it := ecs.query_iter(w, d.extractor.query)
	for view in ecs.query_next(&it) {
		entities := ecs.entities(view)
		decals := ecs.column(view, EXTRACT_TERMS, Decal)
		for e, i in entities {
			decal := decals[i]
			pose := light_pose(w, view, i, hidden, e) or_continue
			axes, half := decal_axes(decal, pose) or_continue
			use := decal_use(r, table, &uses, decal.material)
			center := ecs.position_sub(pose.position, f.view.position)
			radius := linalg.length(half)
			if !sphere_in_planes(planes, center, radius) || !use.ready {
				continue
			}
			fade :=
				table.look.scale > 0 ? decal_pixel_fade(sphere_pixels(&table.look, linalg.length(center), radius)) : 1
			if fade <= 0 {
				continue
			}
			angle_scale, angle_bias := decal_angle_fade(decal.max_angle)
			append(
				&candidates,
				Decal_Candidate {
					order = decal.order,
					entity = e,
					record = {
						center = center,
						material = use.block,
						axes = {
							{axes[0].x, axes[0].y, axes[0].z, half.x},
							{axes[1].x, axes[1].y, axes[1].z, half.y},
							{axes[2].x, axes[2].y, axes[2].z, half.z},
						},
						opacity = clamp(decal.opacity, 0, 1) * fade,
						layers = u32(decal.layers),
						angle_scale = angle_scale,
						angle_bias = angle_bias,
						depth_fade = clamp(decal.depth_fade, 0, 1),
					},
				},
			)
		}
	}
	if len(candidates) == 0 {
		return
	}
	slice.sort_by(candidates[:], decal_before)
	first := max(len(candidates) - MAX_DECALS, 0)
	if first > 0 && !d.capped {
		d.capped = true
		log.warnf(
			"render: more than %d decals in a view; the ones with the lowest order are left out",
			MAX_DECALS,
		)
	}
	df := new(Decal_Frame, platform.frame_allocator)
	df.records = make([]Decal_Record, len(candidates) - first, platform.frame_allocator)
	for c, i in candidates[first:] {
		df.records[i] = c.record
	}
	ok: bool
	df.upload, ok = upload_bytes(platform, slice.to_bytes(df.records))
	if !ok {
		return
	}
	f.decals = df
}

// sphere_in_planes is whether a sphere is not wholly outside any of a frustum's planes.
@(private = "file")
sphere_in_planes :: proc(planes: [6][4]f32, center: [3]f32, radius: f32) -> bool {
	for p in planes {
		if linalg.dot(p.xyz, center) + p.w < -radius {
			return false
		}
	}
	return true
}

// decal_use gives where a decal material's block is in the table, and whether it is ready: the material is cooked and its
// textures are resident. A decal without a material, or with one that is not a decal material, takes the default decal.
// The first use of a material in a frame writes its block, with each texture's index and sampler: whole textures, as the
// decals sample them with the derivatives of their own projection, and clamped, since a decal's box ends where its
// image does. Until a texture is resident the decal draws nothing, since a default texture would paint the whole box.
@(private = "file")
decal_use :: proc(
	r: ^Renderer,
	table: ^Material_Table,
	uses: ^map[format.Guid]Decal_Use,
	guid: format.Guid,
) -> Decal_Use {
	wanted := guid if guid != {} else r.decals.default_guid
	if found, seen := uses[wanted]; seen {
		return found
	}
	use, ok := make_decal_use(r, table, wanted)
	if !ok && wanted != r.decals.default_guid {
		use = decal_use(r, table, uses, r.decals.default_guid)
	}
	uses[wanted] = use
	return use
}

@(private = "file")
make_decal_use :: proc(
	r: ^Renderer,
	table: ^Material_Table,
	guid: format.Guid,
) -> (
	use: Decal_Use,
	ok: bool,
) {
	data := material_data(r, guid) or_return
	b := material_block(data, guid) or_return
	// An instance of a decal material is one, and the blob of a surface material or its instance is not.
	root := material_data(r, b.material) or_return
	blob := format.material_view(root) or_return
	if blob.domain != .Decal || len(b.block) != size_of(format.Decal_Params) {
		return
	}
	// Asks for every texture before it waits for any, so that they load together.
	ready := true
	for t in b.textures {
		if t.guid == {} {
			continue
		}
		_, resident := resident_texture(&r.residency, t.guid)
		ready &&= resident
	}
	if !ready {
		table.waiting = true
		return {}, true
	}
	offset := u32(len(table.bytes))
	append(&table.bytes, ..b.block)
	for _ in 0 ..< (16 - len(b.block) % 16) % 16 {
		append(&table.bytes, 0)
	}
	for t in b.textures {
		index := gpu.read_index(r.materials.defaults[t.default])
		sampler: format.Texture_Sampler
		if t.guid != {} {
			texture, _ := resident_texture(&r.residency, t.guid)
			index, sampler = gpu.read_index(texture.texture), texture.sampler
		}
		sampler.wrap = .Clamp
		slot := (^[2]u32)(&table.bytes[offset + t.offset])
		slot^ = {index, texture_sampler(r, sampler)}
	}
	return {offset, true}, true
}

// has_decals is whether the frame has decals to draw, so the clusters bin them without lights or probes too.
@(private)
has_decals :: proc(f: ^Frame) -> bool {
	return f.decals != nil && len(f.decals.records) > 0
}

// decals_binned is whether the frame's clusters bin its decals, so their bitmasks are written and the passes read them.
// Only decal_cluster_fields sets it.
@(private)
decals_binned :: proc(f: ^Frame) -> bool {
	return has_decals(f) && f.decals.binned
}

// decal_cluster_fields gives the camera's clusters' constants the decals to bin, and readies their bitmasks for a count of
// clusters: a bit for each decal in words of 32. It marks the frame's decals as binned, and it does nothing without
// decals.
@(private)
decal_cluster_fields :: proc(f: ^Frame, constants: ^Cluster_Constants, cluster_count: int) {
	if !has_decals(f) {
		return
	}
	r := f.renderer
	d := &r.decals
	df := f.decals
	words := (len(df.records) + 31) / 32
	size := cluster_count * words * 4
	if size > d.mask_capacity {
		r.platform.gpu_destroy_buffer(d.masks)
		d.masks = r.platform.gpu_create_buffer(
			{size = u32(size), usage = {.Storage}, label = "decal masks"},
			nil,
		)
		d.mask_capacity = d.masks != {} ? size : 0
	}
	if d.masks == {} {
		return
	}
	constants.decals, constants.decals_offset = gpu.read_index(df.upload.buffer), df.upload.offset
	constants.decal_count = u32(len(df.records))
	constants.decal_masks = gpu.write_index(d.masks)
	f.decals.binned = true
}

// write_decal_masks imports the decals' bitmasks into the graph and declares the cluster pass's write of them. Only it
// sets Decal_Frame.masks.
@(private)
write_decal_masks :: proc(f: ^Frame, g: ^Graph, p: Pass) {
	if decals_binned(f) {
		f.decals.masks = import_buffer(g, f.renderer.decals.masks)
		write(g, p, f.decals.masks)
	}
}

// decal_constants gives the camera's constants the decals, once the clusters bin them.
@(private)
decal_constants :: proc(c: ^Frame_Constants, f: ^Frame) {
	if !decals_binned(f) {
		return
	}
	c.decals, c.decals_offset = gpu.read_index(f.decals.upload.buffer), f.decals.upload.offset
	c.decal_count = u32(len(f.decals.records))
	c.decal_masks = gpu.read_index(f.renderer.decals.masks)
}

// declare_decal_reads declares a pass's read of the decals' bitmasks, which its shaders look up.
@(private)
declare_decal_reads :: proc(f: ^Frame, p: Pass) {
	if decals_binned(f) {
		read(f.graph, p, f.decals.masks)
	}
}

// box_reaches_box is whether a box reaches a box in a view's space, whose axes in the world are right, up and forward,
// from an eye: the box in view space that holds the turned box, with its center and each axis's half size, overlaps it.
// Matches box_reaches in cluster_lights.hlsl.
box_reaches_box :: proc(
	center: [3]f32,
	axes: [3][3]f32,
	half_sizes: [3]f32,
	eye, right, up, forward: [3]f32,
	box_min, box_max: [3]f32,
) -> bool {
	to_view :: proc(v, right, up, forward: [3]f32) -> [3]f32 {
		return {linalg.dot(v, right), linalg.dot(v, up), linalg.dot(v, forward)}
	}
	middle := to_view(center - eye, right, up, forward)
	half: [3]f32
	for a in 0 ..< 3 {
		axis := to_view(axes[a], right, up, forward)
		half += [3]f32{abs(axis.x), abs(axis.y), abs(axis.z)} * half_sizes[a]
	}
	lo, hi := middle - half, middle + half
	return(
		lo.x <= box_max.x &&
		lo.y <= box_max.y &&
		lo.z <= box_max.z &&
		hi.x >= box_min.x &&
		hi.y >= box_min.y &&
		hi.z >= box_min.z \
	)
}
