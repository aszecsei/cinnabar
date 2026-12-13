package asset_format

import "core:mem"

import "cinnabar:core/layout"

// Materials and their instances (see docs/rendering/materials.md#materials). A material compiles one variant for each static
// switch combination that it or an instance uses, for each pass. A parameter block is the bytes that the material's
// Params struct loads from the material table, with each texture as its bindless index, which the runtime writes.

SHADING_EXTENSION :: ".shading"
MATERIAL_EXTENSION :: ".material"
MATERIAL_INSTANCE_EXTENSION :: ".material_instance"
MATERIAL_FUNCTION_EXTENSION :: ".material_function"
// At most this many static switches, a bit each in a variant's mask.
MAX_MATERIAL_SWITCHES :: 16

Material_Blend :: enum u32 {
	Opaque,
	// Opaque, but the shading model's opacity below the cutoff discards the pixel.
	Masked,
	// Blended over what is behind by its opacity, with moment-based order-independent transparency, or sorted back to
	// front with the Sorted flag (see docs/rendering/transparency.md#transparency).
	Transparent,
	// Its light times its opacity adds to what is behind, sorted with the sorted transparent draws.
	Additive,
}

// Material_Domain is what a material is for. A Surface material is a shading model's evaluate, compiled to the passes that
// draw meshes. A Decal material is a fixed set of parameters, Decal_Params, with no code: the forward pass projects it
// onto the surfaces inside a Decal's box (see docs/rendering/decals.md#decals).
Material_Domain :: enum u32 {
	Surface,
	Decal,
}

Material_Flag :: enum u32 {
	Two_Sided,
	Cast_Shadows,
	// The shading model only emits, so the template skips the light loop.
	No_Lighting,
	// The material reads the frame's time, so its look changes from frame to frame without a change of its own. The
	// editor's previews draw it every frame.
	Reads_Time,
	// A Transparent material that draws sorted back to front instead of with moment-based transparency.
	Sorted,
	// The material defines displace, which moves its vertices (see docs/rendering/materials.md#vertex-displacement).
	Displaces,
	// The material draws the patches of Surface_Renderers, not meshes (see docs/rendering/surfaces.md#surfaces).
	Patches,
	// The material draws its meshes as billboards, which face the camera, or with Billboard_Axis turn about their +y
	// only (see docs/rendering/gpu-scene.md#billboards).
	Billboard,
	Billboard_Axis,
	// The material draws particle ribbons, not meshes (see docs/rendering/particles.md#ribbons).
	Ribbon,
}

Material_Flags :: bit_set[Material_Flag;u32]

Material_Pass :: enum u32 {
	Forward,
	// Depth, the normal and the velocity, before the forward pass.
	Prepass,
	// Depth only, for the shadow maps. An opaque material's has no pixel stage.
	Depth,
	// A Transparent material's optical depth and its moments, which the transparent pass reconstructs the
	// transmittance in front of each surface from.
	Moments,
	// A transparent or additive material's shading, premultiplied by its opacity.
	Transparent,
	// A transparent or additive material's entity IDs and depth wherever it shows, for the editor.
	Transparent_Ids,
	// The impostor path's forward pass, prepass and depth pass: one quad that draws a mesh's impostor with the
	// material, past the mesh's coarsest level of detail (see docs/rendering/gpu-scene.md#impostors). An opaque or
	// masked material of meshes has them.
	Impostor_Forward,
	Impostor_Prepass,
	Impostor_Depth,
	// A compute stage that evaluates the material at ray hits, for the ray scene's hit shading (see
	// docs/rendering/ray-scene.md#hit-shading). An opaque or masked material of meshes has it.
	Hit,
	// The pixel stages of the virtual shadow map's depth pass and of its impostor path, which write depth to its pool (see
	// docs/rendering/lighting-and-shadows.md#virtual-shadow-maps). They draw with the depth passes' other stages.
	Virtual_Depth,
	Impostor_Virtual_Depth,
	// The pixel stage of the global illumination's voxelization, which writes the surface's albedo, normal and emission
	// to the voxels that it covers (see docs/rendering/global-illumination.md#voxel-cones). It draws with the prepass's
	// other stages. An opaque or masked material has it.
	Voxelize,
}

// material_impostor_pass is the impostor path's pass that stands in for an opaque pass.
material_impostor_pass :: proc "contextless" (pass: Material_Pass) -> Material_Pass {
	#partial switch pass {
	case .Forward:
		return .Impostor_Forward
	case .Prepass:
		return .Impostor_Prepass
	case .Depth:
		return .Impostor_Depth
	case .Virtual_Depth:
		return .Impostor_Virtual_Depth
	}
	return pass
}

// material_transparent is whether a blend draws after the opaque surfaces, without a prepass, shadows or a forward pass.
material_transparent :: proc "contextless" (blend: Material_Blend) -> bool {
	return blend == .Transparent || blend == .Additive
}

// material_main_pass is the pass that every variant of a material has: the forward pass, or the transparent pass.
material_main_pass :: proc "contextless" (blob: ^Material_Blob) -> Material_Pass {
	return material_transparent(blob.blend) ? .Transparent : .Forward
}

Material_Param_Type :: enum u32 {
	Float,
	Float2,
	Float3,
	Float4,
	// A float4 that the editor shows as a color.
	Color,
	// A texture asset, which the block holds as its bindless index and its sampler's: two u32s.
	Texture,
}

// Material_Texture_Default is what a texture parameter without a texture, or with one that is not resident yet, samples.
Material_Texture_Default :: enum u32 {
	White,
	Black,
	// A flat normal, (0.5, 0.5, 1).
	Normal,
}

Material_Param :: struct {
	name:   Slice,
	type:   Material_Param_Type,
	offset: u32,
}

// Material_Texture is a texture in a parameter block: where its index goes, with its sampler's after it, and the
// texture, or its default.
Material_Texture :: struct {
	offset:  u32,
	default: Material_Texture_Default,
	guid:    Guid,
}

// Material_Variant is the bytecode of one stage of a pass for one combination of static switches.
Material_Variant :: struct {
	switches: u32,
	pass:     Material_Pass,
	stage:    Shader_Stage,
	code:     Slice,
}

// Material_Blob is the start of a material blob (see docs/content/blobs-and-loading.md#blob-format).
Material_Blob :: struct {
	header:             Blob_Header,
	flags:              Material_Flags,
	blend:              Material_Blend,
	domain:             Material_Domain,
	// The opacity below which a Masked material discards.
	cutoff:             f32,
	// How far displace may move a vertex, in meters, which culling adds to each sphere.
	displacement_bound: f32,
	// Material_Param records, in the block's order.
	params:             Slice,
	// The switches' names, a Slice each, a switch's bit being its index.
	switches:           Slice,
	default_switches:   u32,
	// The default parameter block, and its Material_Texture records.
	block:              Slice,
	textures:           Slice,
	// Material_Variant records, sorted by switches, pass and stage.
	variants:           Slice,
	source_path:        Slice,
}

// Material_Instance_Blob is the start of a material instance blob: the material that it is an instance of, through any
// instances between, its switches, and its parameter block with every value resolved.
Material_Instance_Blob :: struct {
	header:      Blob_Header,
	material:    Guid,
	switches:    u32,
	block:       Slice,
	textures:    Slice,
	source_path: Slice,
}

material_layout :: proc() -> u64 {
	return(
		layout.hash(Material_Blob) ~
		layout.hash(Material_Param) * 31 ~
		layout.hash(Material_Texture) * 961 ~
		layout.hash(Material_Variant) * 29791 \
	)
}

material_instance_layout :: proc() -> u64 {
	return layout.hash(Material_Instance_Blob) ~ layout.hash(Material_Texture) * 31
}

// material_view checks a material blob: its header, its layout, and that its slices and records are inside it.
material_view :: proc(data: []byte) -> (blob: ^Material_Blob, ok: bool) {
	blob = blob_open(data, .Material, material_layout(), Material_Blob) or_return
	if !slice_fits(data, blob.params, size_of(Material_Param), align_of(Material_Param)) ||
	   !slice_fits(data, blob.switches, size_of(Slice), align_of(Slice)) ||
	   !slice_fits(data, blob.block, 1, 1) ||
	   !slice_fits(data, blob.textures, size_of(Material_Texture), align_of(Material_Texture)) ||
	   !slice_fits(data, blob.variants, size_of(Material_Variant), align_of(Material_Variant)) ||
	   !slice_fits(data, blob.source_path, 1, 1) {
		return nil, false
	}
	for v in material_variants(data, blob) {
		slice_fits(data, v.code, 1, 1) or_return
	}
	for p in material_params(data, blob) {
		slice_fits(data, p.name, 1, 1) or_return
	}
	for s in material_switches(data, blob) {
		slice_fits(data, s, 1, 1) or_return
	}
	if !textures_inside(material_textures(data, blob), blob.block.size) {
		return nil, false
	}
	return blob, true
}

material_instance_view :: proc(data: []byte) -> (blob: ^Material_Instance_Blob, ok: bool) {
	blob = blob_open(
		data,
		.Material_Instance,
		material_instance_layout(),
		Material_Instance_Blob,
	) or_return
	if !slice_fits(data, blob.block, 1, 1) ||
	   !slice_fits(data, blob.textures, size_of(Material_Texture), align_of(Material_Texture)) ||
	   !slice_fits(data, blob.source_path, 1, 1) {
		return nil, false
	}
	if !textures_inside(instance_textures(data, blob), blob.block.size) {
		return nil, false
	}
	return blob, true
}

@(private = "file")
textures_inside :: proc(textures: []Material_Texture, block_size: u32) -> bool {
	for t in textures {
		if t.offset + 4 > block_size {
			return false
		}
	}
	return true
}

material_params :: proc "contextless" (data: []byte, blob: ^Material_Blob) -> []Material_Param {
	return blob_records(data, blob.params, Material_Param)
}

material_switches :: proc "contextless" (data: []byte, blob: ^Material_Blob) -> []Slice {
	return blob_records(data, blob.switches, Slice)
}

material_textures :: proc "contextless" (
	data: []byte,
	blob: ^Material_Blob,
) -> []Material_Texture {
	return blob_records(data, blob.textures, Material_Texture)
}

material_variants :: proc "contextless" (
	data: []byte,
	blob: ^Material_Blob,
) -> []Material_Variant {
	return blob_records(data, blob.variants, Material_Variant)
}

instance_textures :: proc "contextless" (
	data: []byte,
	blob: ^Material_Instance_Blob,
) -> []Material_Texture {
	return blob_records(data, blob.textures, Material_Texture)
}

// material_code is a variant's bytecode, or nil if the material has no such variant.
material_code :: proc "contextless" (
	data: []byte,
	blob: ^Material_Blob,
	switches: u32,
	pass: Material_Pass,
	stage: Shader_Stage,
) -> []byte {
	for v in material_variants(data, blob) {
		if v.switches == switches && v.pass == pass && v.stage == stage {
			return blob_bytes(data, v.code)
		}
	}
	return nil
}

Material_Param_Entry :: struct {
	name:   string,
	type:   Material_Param_Type,
	offset: u32,
}

Material_Variant_Entry :: struct {
	switches: u32,
	pass:     Material_Pass,
	stage:    Shader_Stage,
	code:     []byte,
}

Material_Contents :: struct {
	guid:               Guid,
	key:                u64,
	flags:              Material_Flags,
	blend:              Material_Blend,
	domain:             Material_Domain,
	cutoff:             f32,
	displacement_bound: f32,
	params:             []Material_Param_Entry,
	switches:           []string,
	default_switches:   u32,
	block:              []byte,
	textures:           []Material_Texture,
	variants:           []Material_Variant_Entry,
	source_path:        string,
}

material_write :: proc(contents: Material_Contents, allocator := context.allocator) -> []byte {
	buffer := make([dynamic]byte, size_of(Material_Blob), allocator)
	params := reserve_bytes(
		&buffer,
		len(contents.params) * size_of(Material_Param),
		align_of(Material_Param),
	)
	switches := reserve_bytes(&buffer, len(contents.switches) * size_of(Slice), align_of(Slice))
	textures := reserve_bytes(
		&buffer,
		len(contents.textures) * size_of(Material_Texture),
		align_of(Material_Texture),
	)
	if len(contents.textures) > 0 {
		mem.copy(
			&buffer[textures.offset],
			raw_data(contents.textures),
			len(contents.textures) * size_of(Material_Texture),
		)
	}
	variants := reserve_bytes(
		&buffer,
		len(contents.variants) * size_of(Material_Variant),
		align_of(Material_Variant),
	)
	block := reserve_bytes(&buffer, len(contents.block), BLOB_ALIGN)
	copy(buffer[block.offset:], contents.block)
	for v, i in contents.variants {
		code := reserve_bytes(&buffer, len(v.code), BLOB_ALIGN)
		copy(buffer[code.offset:], v.code)
		record := Material_Variant{v.switches, v.pass, v.stage, code}
		mem.copy(
			&buffer[variants.offset + u32(i * size_of(Material_Variant))],
			&record,
			size_of(record),
		)
	}
	for p, i in contents.params {
		record := Material_Param{append_bytes(&buffer, transmute([]byte)p.name), p.type, p.offset}
		mem.copy(
			&buffer[params.offset + u32(i * size_of(Material_Param))],
			&record,
			size_of(record),
		)
	}
	for name, i in contents.switches {
		record := append_bytes(&buffer, transmute([]byte)name)
		mem.copy(&buffer[switches.offset + u32(i * size_of(Slice))], &record, size_of(record))
	}
	source_path := append_bytes(&buffer, transmute([]byte)contents.source_path)
	blob := Material_Blob {
		header = {
			magic = BLOB_MAGIC,
			kind = .Material,
			layout = material_layout(),
			key = contents.key,
			guid = contents.guid,
		},
		flags = contents.flags,
		blend = contents.blend,
		domain = contents.domain,
		cutoff = contents.cutoff,
		displacement_bound = contents.displacement_bound,
		params = params,
		switches = switches,
		default_switches = contents.default_switches,
		block = block,
		textures = textures,
		variants = variants,
		source_path = source_path,
	}
	mem.copy(raw_data(buffer), &blob, size_of(blob))
	return buffer[:]
}

Material_Instance_Contents :: struct {
	guid:        Guid,
	key:         u64,
	material:    Guid,
	switches:    u32,
	block:       []byte,
	textures:    []Material_Texture,
	source_path: string,
}

material_instance_write :: proc(
	contents: Material_Instance_Contents,
	allocator := context.allocator,
) -> []byte {
	buffer := make([dynamic]byte, size_of(Material_Instance_Blob), allocator)
	textures := reserve_bytes(
		&buffer,
		len(contents.textures) * size_of(Material_Texture),
		align_of(Material_Texture),
	)
	if len(contents.textures) > 0 {
		mem.copy(
			&buffer[textures.offset],
			raw_data(contents.textures),
			len(contents.textures) * size_of(Material_Texture),
		)
	}
	block := reserve_bytes(&buffer, len(contents.block), BLOB_ALIGN)
	copy(buffer[block.offset:], contents.block)
	source_path := append_bytes(&buffer, transmute([]byte)contents.source_path)
	blob := Material_Instance_Blob {
		header = {
			magic = BLOB_MAGIC,
			kind = .Material_Instance,
			layout = material_instance_layout(),
			key = contents.key,
			guid = contents.guid,
		},
		material = contents.material,
		switches = contents.switches,
		block = block,
		textures = textures,
		source_path = source_path,
	}
	mem.copy(raw_data(buffer), &blob, size_of(blob))
	return buffer[:]
}

// Decal_Params is the parameter block of a Decal material, as the forward pass loads it: the tint, the textures as
// Cn_Texture's two words each, and the weights. Matches Decal_Params in decals.hlsli.
Decal_Params :: struct {
	tint:            [4]f32,
	base_color:      [2]u32,
	normal:          [2]u32,
	surface:         [2]u32,
	emissive:        [2]u32,
	emission:        [3]f32,
	roughness:       f32,
	metallic:        f32,
	normal_strength: f32,
	color_weight:    f32,
	surface_weight:  f32,
}

#assert(size_of(Decal_Params) == 80)

// Decal_Param_Decl is a parameter of a Decal material: its name in the material's file, its type, where it is in
// Decal_Params, and its default, which a texture parameter without a texture takes as Material_Texture_Default.
Decal_Param_Decl :: struct {
	name:            string,
	type:            Material_Param_Type,
	offset:          u32,
	value:           [4]f32,
	texture_default: Material_Texture_Default,
}

// DECAL_PARAMS are the parameters of every Decal material, in the order of its block. A material names the ones that
// it sets; the others keep their defaults.
@(rodata)
DECAL_PARAMS := [?]Decal_Param_Decl {
	{"tint", .Color, u32(offset_of(Decal_Params, tint)), {1, 1, 1, 1}, .White},
	{"base_color", .Texture, u32(offset_of(Decal_Params, base_color)), {}, .White},
	{"normal", .Texture, u32(offset_of(Decal_Params, normal)), {}, .Normal},
	{"surface", .Texture, u32(offset_of(Decal_Params, surface)), {}, .White},
	{"emissive", .Texture, u32(offset_of(Decal_Params, emissive)), {}, .White},
	{"emission", .Float3, u32(offset_of(Decal_Params, emission)), {0, 0, 0, 0}, .White},
	{"roughness", .Float, u32(offset_of(Decal_Params, roughness)), {1, 0, 0, 0}, .White},
	{"metallic", .Float, u32(offset_of(Decal_Params, metallic)), {0, 0, 0, 0}, .White},
	{
		"normal_strength",
		.Float,
		u32(offset_of(Decal_Params, normal_strength)),
		{1, 0, 0, 0},
		.White,
	},
	{"color_weight", .Float, u32(offset_of(Decal_Params, color_weight)), {1, 0, 0, 0}, .White},
	{"surface_weight", .Float, u32(offset_of(Decal_Params, surface_weight)), {1, 0, 0, 0}, .White},
}
