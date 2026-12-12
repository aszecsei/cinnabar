package render

import "core:log"
import "core:math"
import "core:math/linalg"

import "cinnabar:core"
import "cinnabar:core/gpu"
import "cinnabar:engine/ecs"

// The lights and their clusters (see docs/rendering/lighting-and-shadows.md#lights-and-clusters). Each frame writes the lights relative to
// the camera, the directional ones first. A compute pass then gives each cluster, a tile of the screen and a depth
// slice, the punctual lights that reach it, and the forward pass loops over the lights of its pixel's cluster.

// Clusters are tiles of this many pixels, in this many depth slices from the near plane to CLUSTER_FAR, which slice
// exponentially; the last slice reaches on to infinity.
CLUSTER_TILE :: 64
CLUSTER_SLICES :: 32
CLUSTER_FAR :: 500
// The index list has room for this many lights per cluster on average. A cluster that finds it full gets fewer.
CLUSTER_AVERAGE_LIGHTS :: 32
CLUSTER_GROUP_SIZE :: 64
// At most this many lights in a frame, of which this many directional ones. Later ones are left out.
MAX_LIGHTS :: 1024
MAX_DIRECTIONAL_LIGHTS :: 4

// CLUSTER_SHADER is the engine's light clustering shader (lib/engine/content/shaders/cluster_lights.hlsl).
CLUSTER_SHADER :: #load("../content/shaders/cluster_lights.hlsl.meta", string)

// The area lights' lookup tables (see docs/rendering/lighting-and-shadows.md#area-lights), which tools/ltc_fit fits: two LTC_SIZE x LTC_SIZE
// RGBA32_Float textures, one after the other. Matches LTC_SIZE in ltc.hlsli.
LTC_SIZE :: 64
@(private = "file", rodata)
ltc_tables := #load("ltc_ggx.bin")

Light_Type :: enum u32 {
	Directional,
	Point,
	Spot,
	Quad,
	Disk,
	Line,
}

Light_Flag :: enum u32 {
	// An area light that shines from both of its faces.
	Two_Sided,
	// The light's shadow is the virtual shadow map (see virtual_shadows.odin).
	Virtual_Shadow,
	// The clouds shadow the light through the cloud shadow map (see clouds.odin).
	Cloud_Shadow,
	// The forward pass darkens the light by the contact shadows, as well as by its shadow map (see shadows.odin).
	Contact_Shadow,
}

// Light_Record matches Light_Record in material_common.hlsli: a light relative to the camera. direction is where the
// light travels. A spot light's cone falls off as saturate(cos * spot_scale + spot_offset), squared. shadow is the
// light's first shadow view and mask its channel of the shadow mask, each -1 for none.
//
// An area light's position is its middle, and its range reaches past its shape by the component's range. extent is its
// half size along its +x in the world: a quad's half width, a disk's radius, a line's half length. extent_y is a quad's
// half height or a disk's radius along its +y, which is cross(direction, extent), or a line's radius. Its color is a
// point light's that is as bright, which the shaders spread over its area. The other lights have no shape, so extent.x
// holds their size: a directional light's angular radius as its tangent, and a point or a spot light's source radius
// (see light_size).
Light_Record :: struct {
	position:    [3]f32,
	range:       f32,
	color:       [3]f32,
	type:        Light_Type,
	direction:   [3]f32,
	spot_scale:  f32,
	spot_offset: f32,
	shadow:      i32,
	mask:        i32,
	flags:       bit_set[Light_Flag;u32],
	extent:      [3]f32,
	extent_y:    f32,
}

#assert(size_of(Light_Record) == 80)

// light_size is how big a light is to its shadows (see docs/rendering/lighting-and-shadows.md#soft-shadows): a
// directional light's angular radius as its tangent, which is its disk's radius 1 m away, and any other light's radius
// in meters. An area light's is the radius of a sphere with its quad's or its disk's area, or its line's half length.
// A size of 0 is a point, whose shadows are hard. Matches light_size in light_record.hlsli.
light_size :: proc(l: Light_Record) -> f32 {
	#partial switch l.type {
	case .Quad:
		return math.sqrt(4 * linalg.length(l.extent) * l.extent_y / math.PI)
	case .Disk:
		return math.sqrt(linalg.length(l.extent) * l.extent_y)
	case .Line:
		return linalg.length(l.extent)
	}
	return l.extent.x
}

// Ambient is the light from everything else until global illumination (see docs/rendering/sky.md#ambient-light): from a
// direction d, constant + x * d.x + y * d.y + z * d.z, per channel. A linear function holds the Flat sky's light from
// above and the ground's from below exactly, and the Atmosphere's sky as its first spherical harmonics, convolved with
// the cosine.
Ambient :: struct {
	constant: [3]f32,
	x, y, z:  [3]f32,
}

// The Flat ambient light's default colors.
DEFAULT_SKY_COLOR :: [3]f32{0.3, 0.36, 0.45}
DEFAULT_GROUND_COLOR :: [3]f32{0.14, 0.12, 0.1}

// flat_ambient is the light of a sky's color from above and a ground's from below, between them on the horizon.
flat_ambient :: proc(sky, ground: [3]f32) -> Ambient {
	return {constant = (sky + ground) * 0.5, y = (sky - ground) * 0.5}
}

// flat_ambient of the default colors.
DEFAULT_AMBIENT :: Ambient {
	constant = {0.22, 0.24, 0.275},
	y        = {0.08, 0.12, 0.175},
}

// ambient_at is the ambient light from a direction, as ambient_light in ambient.hlsli has it.
ambient_at :: proc(a: Ambient, d: [3]f32) -> [3]f32 {
	return linalg.max(a.constant + a.x * d.x + a.y * d.y + a.z * d.z, 0)
}

// ambient_scattered is the ambient light that a medium with Henyey-Greenstein's g scatters along toward, per unit of
// scattering, as ambient_scattered in ambient.hlsli has it: the fog's sky light.
ambient_scattered :: proc(a: Ambient, g: f32, toward: [3]f32) -> [3]f32 {
	return linalg.max(a.constant - 1.5 * g * (a.x * toward.x + a.y * toward.y + a.z * toward.z), 0)
}

// ambient_hemisphere is the ambient light averaged over the hemisphere around axis, as ambient_hemisphere in
// ambient.hlsli has it: the clouds' sky light from above and the ground's from below.
ambient_hemisphere :: proc(a: Ambient, axis: [3]f32) -> [3]f32 {
	return linalg.max(a.constant + 0.75 * (a.x * axis.x + a.y * axis.y + a.z * axis.z), 0)
}

// ambient_constants is an Ambient as the shaders take it: constant, x, y and z in four float4s.
@(private)
ambient_constants :: proc(a: Ambient) -> [4][4]f32 {
	return {
		{a.constant.r, a.constant.g, a.constant.b, 0},
		{a.x.r, a.x.g, a.x.b, 0},
		{a.y.r, a.y.g, a.y.b, 0},
		{a.z.r, a.z.g, a.z.b, 0},
	}
}

// Cluster_Constants matches Cluster_Constants in cluster_lights.hlsl. The view's axes turn positions relative to its
// eye, which is relative to the camera, into view space. The reflection probes' records and their lists are 0 without
// them (see reflection_probe_cluster_fields).
Cluster_Constants :: struct {
	right:          [4]f32,
	up:             [4]f32,
	forward:        [4]f32,
	// The projection's x and y scales, the near plane, and the slices' scale.
	projection:     [4]f32,
	size:           [2]f32,
	columns:        u32,
	rows:           u32,
	lights:         u32,
	lights_offset:  u32,
	first_light:    u32,
	light_count:    u32,
	clusters:       u32,
	indices:        u32,
	counter:        u32,
	capacity:       u32,
	eye:            [3]f32,
	probes:         u32,
	probes_offset:  u32,
	probe_count:    u32,
	probe_clusters: u32,
	// The view's far plane when it is orthographic, and 0 otherwise.
	far:            f32,
	// The decals' records and their bitmasks, 0 without them (see decal_cluster_fields).
	decals:         u32,
	decals_offset:  u32,
	decal_count:    u32,
	decal_masks:    u32,
}

#assert(size_of(Cluster_Constants) == 160)

// Lights is the lights' state between frames, in the Renderer: the extractors of the light components, and the
// clusters' buffers, which grow with the frame's size.
Lights :: struct {
	// Registrations, created again in renderer_reload.
	directional:      Extractor,
	point:            Extractor,
	spot:             Extractor,
	quad:             Extractor,
	disk:             Extractor,
	line:             Extractor,
	clusters:         gpu.Buffer,
	indices:          gpu.Buffer,
	counter:          gpu.Buffer,
	cluster_capacity: int,
	index_capacity:   int,
	pipeline:         Shader_Pipeline,
	// The area lights' lookup tables, and their bilinear sampler.
	ltc_matrix:       gpu.Texture,
	ltc_amplitude:    gpu.Texture,
	ltc_sampler:      gpu.Sampler,
}

// Light_Frame is one frame's lights, in frame memory. casts says which lights want a shadow, as the shadows assign
// them (see assign_shadows).
@(private)
Light_Frame :: struct {
	records:           [dynamic]Light_Record,
	casts:             [dynamic]bool,
	// Each record's entity, which a channel of the traced mask's history follows (see Mask_History), and its position in
	// the world, which a cached shadow map's light keeps (see shadow_cache.odin).
	entities:          [dynamic]ecs.Entity,
	positions:         [dynamic]ecs.World_Position,
	// Each record's Light_Options, as its entity has them or DEFAULT_LIGHT_OPTIONS.
	options:           [dynamic]Light_Options,
	directional_count: int,
	// The directional lights' entities, in their records' order, so the sky finds its sun's.
	directional:       [MAX_DIRECTIONAL_LIGHTS]ecs.Entity,
	upload:            gpu.Upload,
	columns:           u32,
	rows:              u32,
	slice_scale:       f32,
	slice_bias:        f32,
	// Whether the clusters are made this frame. Without them the forward pass skips the punctual lights. With
	// binned_probes, they bin the reflection probes too.
	clustered:         bool,
	binned_probes:     bool,
	constants:         gpu.Upload,
	zero:              gpu.Upload,
	// The hits' light grid (see light_grid_upload): nil until its first request in the frame.
	grid:              Light_Grid_Upload,
	clusters:          Buffer,
	indices:           Buffer,
	counter:           Buffer,
}

lights_init :: proc(l: ^Lights, platform: ^core.Platform_API, w: ^ecs.World) {
	lights_register(l, w)
	l.counter = platform.gpu_create_buffer(
		{size = 4, usage = {.Storage}, label = "light cluster counter"},
		nil,
	)
	l.pipeline = shader_pipeline(CLUSTER_SHADER)
	table_size := LTC_SIZE * LTC_SIZE * 16
	assert(
		len(ltc_tables) == 2 * table_size,
		"render: ltc_ggx.bin is not two tables of LTC_SIZE; run just ltc-fit",
	)
	desc := gpu.Texture_Desc {
		size   = {LTC_SIZE, LTC_SIZE},
		format = .RGBA32_Float,
		usage  = {.Sampled},
		label  = "ltc matrix",
	}
	l.ltc_matrix = platform.gpu_create_texture(desc, ltc_tables[:table_size])
	desc.label = "ltc amplitude"
	l.ltc_amplitude = platform.gpu_create_texture(desc, ltc_tables[table_size:])
	l.ltc_sampler = platform.gpu_create_sampler(
		{filter = .Linear, address = .Clamp, label = "ltc sampler"},
	)
}

// lights_register makes the light extractors, in init and after a code reload.
lights_register :: proc(l: ^Lights, w: ^ecs.World) {
	// Each light's Light_Options, at LIGHT_OPTIONS_TERM (see light_options).
	options := ecs.optional(ecs.read(w, Light_Options))
	l.directional = extractor(w, {ecs.read(w, Directional_Light), options})
	l.point = extractor(w, {ecs.read(w, Point_Light), options})
	l.spot = extractor(w, {ecs.read(w, Spot_Light), options})
	l.quad = extractor(w, {ecs.read(w, Quad_Light), options})
	l.disk = extractor(w, {ecs.read(w, Disk_Light), options})
	l.line = extractor(w, {ecs.read(w, Line_Light), options})
}

// The term of a light extractor's optional Light_Options, after the light's own.
@(private = "file")
LIGHT_OPTIONS_TERM :: EXTRACT_TERMS + 1

// light_options is the Light_Options of a light extractor's row, or DEFAULT_LIGHT_OPTIONS for an entity without one.
@(private = "file")
light_options :: proc(view: ecs.Chunk_View, i: int) -> Light_Options {
	options := ecs.column(view, LIGHT_OPTIONS_TERM, Light_Options)
	return options != nil ? options[i] : DEFAULT_LIGHT_OPTIONS
}

lights_destroy :: proc(l: ^Lights, platform: ^core.Platform_API) {
	for b in ([]gpu.Buffer{l.clusters, l.indices, l.counter}) {
		platform.gpu_destroy_buffer(b)
	}
	destroy_shader_pipeline(&l.pipeline, platform)
	platform.gpu_destroy_texture(l.ltc_matrix)
	platform.gpu_destroy_texture(l.ltc_amplitude)
	platform.gpu_destroy_sampler(l.ltc_sampler)
}

// cluster_grid is the clusters' columns and rows for a frame's size.
cluster_grid :: proc(size: [2]u32) -> (columns, rows: u32) {
	return max(
		(size.x + CLUSTER_TILE - 1) / CLUSTER_TILE,
		1,
	), max((size.y + CLUSTER_TILE - 1) / CLUSTER_TILE, 1)
}

// cluster_slice is the depth slice of a view depth, as cluster_of in material_lighting.hlsli finds it: slices are
// exponential from the near plane to CLUSTER_FAR in perspective, and even from the near plane to the far plane in
// orthographic.
cluster_slice :: proc(depth: f32, projection: Projection) -> int {
	scale, bias := slice_constants(projection)
	_, orthographic := projection.(Orthographic)
	return int(
		clamp((orthographic ? depth : math.log2(depth)) * scale + bias, 0, CLUSTER_SLICES - 1),
	)
}

// slice_constants are what a view depth's slice is found with: log2(depth) * scale + bias in perspective, and
// depth * scale + bias in orthographic (see slice_of in view_projection.hlsli).
@(private)
slice_constants :: proc(projection: Projection) -> (scale, bias: f32) {
	switch p in projection {
	case Perspective:
		scale = CLUSTER_SLICES / math.log2(CLUSTER_FAR / p.near)
		return scale, -math.log2(p.near) * scale
	case Orthographic:
		scale = CLUSTER_SLICES / max(p.far - p.near, 1e-6)
		return scale, -p.near * scale
	}
	return
}

// extract_lights writes the frame's lights relative to the camera, the directional ones first, and leaves out those
// of hidden entities. A field at 0 takes its default (see the components).
@(private)
extract_lights :: proc(f: ^Frame, w: ^ecs.World, hidden: []u32) -> ^Light_Frame {
	r := f.renderer
	lf := new(Light_Frame, r.platform.frame_allocator)
	lf.records = make([dynamic]Light_Record, r.platform.frame_allocator)
	lf.casts = make([dynamic]bool, r.platform.frame_allocator)
	lf.entities = make([dynamic]ecs.Entity, r.platform.frame_allocator)
	lf.positions = make([dynamic]ecs.World_Position, r.platform.frame_allocator)
	lf.options = make([dynamic]Light_Options, r.platform.frame_allocator)
	l := &r.lights

	add :: proc(
		lf: ^Light_Frame,
		record: Light_Record,
		casts: bool,
		entity: ecs.Entity,
		position: ecs.World_Position,
		options: Light_Options,
	) {
		if len(lf.records) == MAX_LIGHTS {
			return
		}
		append(&lf.records, record)
		append(&lf.casts, casts)
		append(&lf.entities, entity)
		append(&lf.positions, position)
		append(&lf.options, options)
	}
	color_of :: proc(color: [3]f32, intensity: f32) -> [3]f32 {
		return (color == {} ? 1 : color) * intensity
	}
	size_or_default :: proc(size: f32) -> f32 {
		return size > 0 ? size : DEFAULT_AREA_SIZE
	}
	// area is an area light's record, its range grown by the radius of its shape's bounding sphere.
	area :: proc(
		f: ^Frame,
		pose: ecs.Transform,
		type: Light_Type,
		color: [3]f32,
		range, half_x, half_y, bounds: f32,
		two_sided: bool,
	) -> Light_Record {
		return {
			type = type,
			position = ecs.position_sub(pose.position, f.view.position),
			range = (range > 0 ? range : DEFAULT_LIGHT_RANGE) + bounds,
			color = color,
			direction = forward_of(pose),
			shadow = -1,
			mask = -1,
			flags = two_sided ? {.Two_Sided} : {},
			extent = right_of(pose) * half_x,
			extent_y = half_y,
		}
	}

	it := ecs.query_iter(w, l.directional.query)
	for view in ecs.query_next(&it) {
		for e, i in ecs.entities(view) {
			pose, ok := light_pose(w, view, i, hidden, e)
			light := ecs.column(view, EXTRACT_TERMS, Directional_Light)[i]
			if !ok || lf.directional_count == MAX_DIRECTIONAL_LIGHTS {
				continue
			}
			record := Light_Record {
				type      = .Directional,
				color     = color_of(light.color, light.intensity),
				direction = forward_of(pose),
				shadow    = -1,
				mask      = -1,
				extent    = {
					math.tan(math.to_radians(clamp(light.angular_diameter, 0, 90)) * 0.5),
					0,
					0,
				},
			}
			add(lf, record, light.cast_shadows, e, pose.position, light_options(view, i))
			lf.directional[lf.directional_count] = e
			lf.directional_count += 1
		}
	}
	it = ecs.query_iter(w, l.point.query)
	for view in ecs.query_next(&it) {
		for e, i in ecs.entities(view) {
			pose, ok := light_pose(w, view, i, hidden, e)
			light := ecs.column(view, EXTRACT_TERMS, Point_Light)[i]
			if !ok {
				continue
			}
			add(
				lf,
				{
					type = .Point,
					position = ecs.position_sub(pose.position, f.view.position),
					range = light.range > 0 ? light.range : DEFAULT_LIGHT_RANGE,
					color = color_of(light.color, light.intensity),
					shadow = -1,
					mask = -1,
					extent = {max(light.source_radius, 0), 0, 0},
				},
				light.cast_shadows,
				e,
				pose.position,
				light_options(view, i),
			)
		}
	}
	it = ecs.query_iter(w, l.spot.query)
	for view in ecs.query_next(&it) {
		for e, i in ecs.entities(view) {
			pose, ok := light_pose(w, view, i, hidden, e)
			light := ecs.column(view, EXTRACT_TERMS, Spot_Light)[i]
			if !ok {
				continue
			}
			outer := light.outer_angle > 0 ? light.outer_angle : DEFAULT_SPOT_OUTER
			inner := light.inner_angle > 0 ? min(light.inner_angle, outer) : outer
			cos_outer, cos_inner := math.cos(outer), math.cos(inner)
			scale := 1 / max(cos_inner - cos_outer, 1e-4)
			add(
				lf,
				{
					type = .Spot,
					position = ecs.position_sub(pose.position, f.view.position),
					range = light.range > 0 ? light.range : DEFAULT_LIGHT_RANGE,
					color = color_of(light.color, light.intensity),
					direction = forward_of(pose),
					spot_scale = scale,
					spot_offset = -cos_outer * scale,
					shadow = -1,
					mask = -1,
					extent = {max(light.source_radius, 0), 0, 0},
				},
				light.cast_shadows,
				e,
				pose.position,
				light_options(view, i),
			)
		}
	}
	it = ecs.query_iter(w, l.quad.query)
	for view in ecs.query_next(&it) {
		for e, i in ecs.entities(view) {
			pose, ok := light_pose(w, view, i, hidden, e)
			light := ecs.column(view, EXTRACT_TERMS, Quad_Light)[i]
			if !ok {
				continue
			}
			half_x, half_y := size_or_default(light.width) / 2, size_or_default(light.height) / 2
			bounds := math.sqrt(half_x * half_x + half_y * half_y)
			add(
				lf,
				area(
					f,
					pose,
					.Quad,
					color_of(light.color, light.intensity),
					light.range,
					half_x,
					half_y,
					bounds,
					light.two_sided,
				),
				light.cast_shadows,
				e,
				pose.position,
				light_options(view, i),
			)
		}
	}
	it = ecs.query_iter(w, l.disk.query)
	for view in ecs.query_next(&it) {
		for e, i in ecs.entities(view) {
			pose, ok := light_pose(w, view, i, hidden, e)
			light := ecs.column(view, EXTRACT_TERMS, Disk_Light)[i]
			if !ok {
				continue
			}
			half_x, half_y := size_or_default(light.width) / 2, size_or_default(light.height) / 2
			add(
				lf,
				area(
					f,
					pose,
					.Disk,
					color_of(light.color, light.intensity),
					light.range,
					half_x,
					half_y,
					max(half_x, half_y),
					light.two_sided,
				),
				light.cast_shadows,
				e,
				pose.position,
				light_options(view, i),
			)
		}
	}
	it = ecs.query_iter(w, l.line.query)
	for view in ecs.query_next(&it) {
		for e, i in ecs.entities(view) {
			pose, ok := light_pose(w, view, i, hidden, e)
			light := ecs.column(view, EXTRACT_TERMS, Line_Light)[i]
			if !ok {
				continue
			}
			half, radius := size_or_default(light.length) / 2, max(light.radius, 0)
			add(
				lf,
				area(
					f,
					pose,
					.Line,
					color_of(light.color, light.intensity),
					light.range,
					half,
					radius,
					half + radius,
					false,
				),
				light.cast_shadows,
				e,
				pose.position,
				light_options(view, i),
			)
		}
	}
	if len(lf.records) == MAX_LIGHTS {
		log.warnf("render: more than %d lights; the rest are left out", MAX_LIGHTS)
	}
	lf.columns, lf.rows = cluster_grid(f.size)
	lf.slice_scale, lf.slice_bias = slice_constants(f.view.projection)
	return lf
}

// light_pose is a light's presented pose, unless its entity is hidden.
@(private)
light_pose :: proc(
	w: ^ecs.World,
	view: ecs.Chunk_View,
	i: int,
	hidden: []u32,
	e: ecs.Entity,
) -> (
	pose: ecs.Transform,
	ok: bool,
) {
	if is_hidden(hidden, e) {
		return
	}
	pose = ecs.column(view, 0, ecs.Transform)[i]
	if previous := ecs.column(view, 1, ecs.Previous_Transform); previous != nil {
		pose = ecs.interpolate(ecs.Transform(previous[i]), pose, w.clock.alpha)
	}
	return pose, true
}

// forward_of is a pose's +z in the world, where a light shines.
@(private)
// turn_directional_lights turns a frame's directional lights about the world's up axis by yaw radians, as the
// editor's sunYaw asks, before the sky, the shadows and the hits read them.
turn_directional_lights :: proc(lf: ^Light_Frame, yaw: f32) {
	if yaw == 0 {
		return
	}
	c, s := math.cos(yaw), math.sin(yaw)
	for &record in lf.records {
		if record.type == .Directional {
			d := record.direction
			record.direction = {c * d.x + s * d.z, d.y, -s * d.x + c * d.z}
		}
	}
}

forward_of :: proc(pose: ecs.Transform) -> [3]f32 {
	return linalg.normalize(linalg.quaternion128_mul_vector3(pose.rotation, [3]f32{0, 0, 1}))
}

// right_of is a pose's +x in the world, along an area light's width or length.
@(private)
right_of :: proc(pose: ecs.Transform) -> [3]f32 {
	return linalg.normalize(linalg.quaternion128_mul_vector3(pose.rotation, [3]f32{1, 0, 0}))
}

// upload_lights writes the light records into the upload ring, after the shadows set their views and channels, and
// readies the clusters: their pipeline, their buffers for the frame's size, and their pass's constants.
@(private)
upload_lights :: proc(f: ^Frame) {
	r := f.renderer
	lf := f.lights
	l := &r.lights
	platform := r.platform
	ok: bool
	lf.upload, ok = platform.gpu_upload(max(len(lf.records), 1) * size_of(Light_Record), 16)
	if !ok {
		clear(&lf.records)
		lf.directional_count = 0
		return
	}
	copy(lf.upload.data, ([^]byte)(raw_data(lf.records))[:len(lf.records) * size_of(Light_Record)])

	sync_compute_pipeline(
		&l.pipeline,
		platform,
		r.residency.assets,
		{label = "cluster lights"},
		r.reloaded,
	)
	// The reflection probes and the decals are binned with the lights, so the clusters are made for them without punctual
	// lights too.
	if l.pipeline.pipeline == {} ||
	   (len(lf.records) == lf.directional_count && !has_reflection_probes(f) && !has_decals(f)) {
		return
	}
	cluster_count := int(lf.columns * lf.rows) * CLUSTER_SLICES
	if cluster_count > l.cluster_capacity {
		platform.gpu_destroy_buffer(l.clusters)
		platform.gpu_destroy_buffer(l.indices)
		l.cluster_capacity = cluster_count
		l.index_capacity = cluster_count * CLUSTER_AVERAGE_LIGHTS
		l.clusters = platform.gpu_create_buffer(
			{size = u32(cluster_count * 8), usage = {.Storage}, label = "light clusters"},
			nil,
		)
		l.indices = platform.gpu_create_buffer(
			{
				size = u32(l.index_capacity * 4),
				usage = {.Storage},
				label = "light cluster indices",
			},
			nil,
		)
	}
	lf.zero, ok = platform.gpu_upload(4, 4)
	if !ok {
		return
	}
	(^u32)(raw_data(lf.zero.data))^ = 0
	right, up, forward := view_axes(f.view)
	constants := Cluster_Constants {
		right         = {right.x, right.y, right.z, 0},
		up            = {up.x, up.y, up.z, 0},
		forward       = {forward.x, forward.y, forward.z, 0},
		projection    = {f.projection.x, f.projection.y, f.projection.z, lf.slice_scale},
		far           = f.projection.w,
		size          = {f32(f.size.x), f32(f.size.y)},
		columns       = lf.columns,
		rows          = lf.rows,
		lights        = gpu.read_index(lf.upload.buffer),
		lights_offset = lf.upload.offset,
		first_light   = u32(lf.directional_count),
		light_count   = u32(len(lf.records) - lf.directional_count),
		clusters      = gpu.write_index(l.clusters),
		indices       = gpu.write_index(l.indices),
		counter       = gpu.write_index(l.counter),
		capacity      = u32(l.index_capacity),
	}
	lf.constants, ok = platform.gpu_upload(size_of(Cluster_Constants), gpu.PASS_CONSTANTS_ALIGN)
	if !ok {
		return
	}
	lf.binned_probes = reflection_probe_cluster_fields(f, &constants, cluster_count)
	if decal_cluster_fields(f, &constants, cluster_count) {
		f.decals.binned = true
	}
	(^Cluster_Constants)(raw_data(lf.constants.data))^ = constants
	lf.clustered = true
}

// add_cluster_passes adds the passes that assign the punctual lights to the clusters: one that zeroes the index list's
// counter, and one that fills the clusters.
@(private)
add_cluster_passes :: proc(f: ^Frame) {
	lf := f.lights
	if !lf.clustered {
		return
	}
	l := &f.renderer.lights
	g := f.graph
	lf.clusters = import_buffer(g, l.clusters)
	lf.indices = import_buffer(g, l.indices)
	lf.counter = import_buffer(g, l.counter)
	p := add_compute_pass(g, "clear light counter", proc(ctx: ^Pass_Context) {
			lf := (^Frame)(ctx.data).lights
			gpu.cmd_copy_buffer(
				ctx.cb,
				lf.zero.buffer,
				lf.zero.offset,
				gpu_buffer(ctx.graph, lf.counter),
				0,
				4,
			)
		}, f)
	copy_dest(g, p, lf.counter)
	p = add_compute_pass(g, "cluster lights", proc(ctx: ^Pass_Context) {
			f := (^Frame)(ctx.data)
			count := f.lights.columns * f.lights.rows * CLUSTER_SLICES
			gpu.cmd_set_pipeline(ctx.cb, f.renderer.lights.pipeline.pipeline)
			gpu.cmd_set_pass_constants(ctx.cb, f.lights.constants)
			gpu.cmd_dispatch(ctx.cb, {(count + CLUSTER_GROUP_SIZE - 1) / CLUSTER_GROUP_SIZE, 1, 1})
		}, f)
	write(g, p, lf.counter)
	write(g, p, lf.clusters)
	write(g, p, lf.indices)
	if lf.binned_probes {
		pf := f.reflection_probes
		pf.clusters = import_buffer(g, f.renderer.reflection_probes.clusters)
		write(g, p, pf.clusters)
	}
	if has_decals(f) && f.decals.binned {
		f.decals.masks = import_buffer(g, f.renderer.decals.masks)
		write(g, p, f.decals.masks)
	}
}

// projection_scale is a perspective projection's x and y scales: a view-space x maps to x * scale.x / z in normalized
// device coordinates. What draws in an orthographic view too takes Frame.projection.
@(private)
projection_scale :: proc(view_projection: matrix[4, 4]f32) -> [2]f32 {
	// The rotation keeps each row's length, so the rows' lengths are the scales.
	return {
		linalg.length([3]f32{view_projection[0, 0], view_projection[0, 1], view_projection[0, 2]}),
		linalg.length([3]f32{view_projection[1, 0], view_projection[1, 1], view_projection[1, 2]}),
	}
}
