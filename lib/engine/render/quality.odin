package render

import "core:mem"

import "cinnabar:core"
import "cinnabar:core/gpu"
import format "cinnabar:engine/asset/format"

// Quality (see docs/rendering/quality.md#quality) is what the frame may cost: each feature's technique and its level,
// which a game's settings menu chooses and the hardware limits. The volumes' settings are the look, and stay the same
// at every level: a room's ambient occlusion radius is the art's, how many slices find it is the quality's. In
// draw_frame the volumes resolve first, then apply_quality, then the editor's apply_debug, and each can only turn a
// feature off.

// Quality_Level is a feature's level. Each feature's parameters for it are in a table beside the feature, such as
// SHADOW_PARAMS.
Quality_Level :: enum u8 {
	Low,
	Medium,
	High,
	Ultra,
}

// Quality_Preset is every feature at one level, or Custom when they differ from every preset.
Quality_Preset :: enum u8 {
	Low,
	Medium,
	High,
	Ultra,
	Custom,
}

// The ambient occlusion's techniques (see docs/rendering/ambient-occlusion.md#techniques), in the order that they were added, so a
// code reload keeps a quality's choice: GTAO after XeGTAO, the most faithful; SSAO, the cheapest; and HBAO between.
Ao_Technique :: enum u8 {
	Off,
	Gtao,
	Ssao,
	Hbao,
}

// The global illumination's techniques, in the order that they were added.
Gi_Technique :: enum u8 {
	Off,
	// Screen-space radiance cascades (see docs/rendering/global-illumination.md#global-illumination).
	Screen_Cascades,
	// Split radiance cascades in world space, with a probe grid for the light beyond them, both traced with ray queries
	// (see docs/rendering/global-illumination.md#split-cascades). Needs Ray_Query. It was World_Probes, which the
	// settings files still take.
	Split_Cascades,
	// Voxel cone tracing through a clipmap of voxels around the camera, which the rasterizer voxelizes (see
	// docs/rendering/global-illumination.md#voxel-cones). It needs no ray queries.
	Voxel_Cones,
	// ReSTIR GI: a ray a pixel from the prepass's surfaces, traced through the ray scene, whose samples each pixel
	// resamples from its last frame's and its neighbours' reservoirs, with the world probes for the light past the
	// first bounce (see docs/rendering/global-illumination.md#restir-gi). Needs Ray_Query.
	Restir,
}

// A code reload keeps a quality's technique by its value.
#assert(
	int(Gi_Technique.Split_Cascades) == 2 &&
	int(Gi_Technique.Voxel_Cones) == 3 &&
	int(Gi_Technique.Restir) == 4,
)

// The reflections' techniques (see docs/rendering/quality.md#quality), in the order that they were added, so a code
// reload keeps a quality's choice. Each adds its value with its preset and its clamp.
Reflection_Technique :: enum u8 {
	Off,
	// Local reflection probes, looked up through the light clusters, with the sky's cubemap where none counts (see
	// docs/rendering/lighting-and-shadows.md#reflection-probes).
	Probes,
	// Stochastic screen-space reflections, which march the depth buffer and take last frame's lit scene where they hit,
	// in front of the probes, which fill in where they miss (see
	// docs/rendering/lighting-and-shadows.md#screen-space-reflections).
	Screen,
	// Ray-traced reflections, which trace the ray scene and shade their hits through hit shading, in front of the probes
	// (see docs/rendering/lighting-and-shadows.md#ray-traced-reflections). Needs Ray_Query.
	Ray_Traced,
}

#assert(
	int(Reflection_Technique.Probes) == 1 &&
	int(Reflection_Technique.Screen) == 2 &&
	int(Reflection_Technique.Ray_Traced) == 3,
)

// The anti-aliasing's techniques (see docs/rendering/anti-aliasing.md#anti-aliasing), in the order that they were
// added: temporal AA, the sharpest on still images and the softest in motion, then FXAA and SMAA 1x, which see one
// frame and do not blur in motion, then AMD's FSR, an upscaler in temporal AA's place where the device runs it.
Aa_Technique :: enum u8 {
	Off,
	Taa,
	Fxaa,
	Smaa,
	Fsr,
}

// The denoisers of traced light (see docs/rendering/global-illumination.md#denoising), in the order that they were
// added, so a code reload keeps a quality's choice. Engine is the technique's own filter. The others are vendors'
// denoisers, which the device runs where the backend has their libraries, in the filter's place: they take ReSTIR GI's
// diffuse light.
Denoiser_Technique :: enum u8 {
	Engine,
	// NVIDIA's ReLAX, through the GPU interface's denoisers (see docs/gpu/denoisers.md#nrd).
	Relax,
}

// The depth of field's techniques (see docs/rendering/post-processing.md#depth-of-field), in the order that they were
// added, so a code reload keeps a quality's choice.
Dof_Technique :: enum u8 {
	Off,
	// A gather at half resolution on a round disk, with few taps.
	Gather,
	// A gather at half resolution with more taps on the aperture's polygon, whose bright taps weigh more, so highlights
	// open into the blades' shape.
	Bokeh,
}

#assert(int(Dof_Technique.Gather) == 1 && int(Dof_Technique.Bokeh) == 2)

Shadow_Quality :: struct {
	level:         Quality_Level,
	// Traced shadows for the first MAX_MASK_LIGHTS lights, which needs Ray_Query. The shadow maps still take the rest,
	// at level.
	ray_traced:    bool,
	// A virtual shadow map in place of the cascades, for a directional light that is not traced (see
	// docs/rendering/lighting-and-shadows.md#virtual-shadow-maps). Low has none.
	virtual:       bool,
	// Whether the virtual shadow map keeps its pages from frame to frame, and draws only those that are new (see
	// docs/rendering/lighting-and-shadows.md#caching). The pages under a caster that changed draw again, so every preset
	// with a virtual shadow map has it.
	virtual_cache: bool,
	// Whether the atlas keeps each spot, point and area light's static casters from frame to frame in a cache, and draws
	// only its dynamic casters each frame (see docs/rendering/lighting-and-shadows.md#cached-shadow-maps). Every preset
	// has it.
	atlas_cache:   bool,
}

Ao_Quality :: struct {
	technique: Ao_Technique,
	level:     Quality_Level,
}

Gi_Quality :: struct {
	technique: Gi_Technique,
	level:     Quality_Level,
}

Reflection_Quality :: struct {
	technique: Reflection_Technique,
	level:     Quality_Level,
}

// Quality is plain data, so it lives in Game_State and a code reload keeps it. Its zero value is the cheapest frame
// at full resolution, with every feature that can be off off; preset_quality and default_quality give the others.
Quality :: struct {
	shadows:            Shadow_Quality,
	ao:                 Ao_Quality,
	gi:                 Gi_Quality,
	reflections:        Reflection_Quality,
	fog:                Quality_Level,
	// The clouds' march, shadow map and history (CLOUD_PARAMS, see clouds.odin).
	clouds:             Quality_Level,
	// The fumes' copy, march and shadow views (FUME_PARAMS and FUME_SHADOW_PARAMS, see docs/rendering/fumes.md#levels).
	// It has no Off: a scene without a Fume_Renderer adds no passes.
	fumes:              Quality_Level,
	aa:                 Aa_Technique,
	// The denoiser of the traced light, which gives the technique's own filter where the device has no other.
	denoiser:           Denoiser_Technique,
	// The depth of field's gather (DOF_PARAMS, see depth_of_field.odin). Low has none.
	depth_of_field:     Dof_Technique,
	// The share of the frame's width and height that the scene renders at, from MIN_RENDER_SCALE to 1, 0 giving 1.
	// Temporal AA upscales the scene to the frame's size (see docs/rendering/anti-aliasing.md#upscaling); with the
	// other techniques, the output pass stretches it.
	render_scale:       f32,
	// The mesh shader path's level of detail: the largest error, in pixels, that a simplified part of a mesh may show,
	// from MIN_LOD_ERROR to MAX_LOD_ERROR, 0 giving 1 (see docs/rendering/gpu-scene.md#mesh-shader-path).
	lod_error:          f32,
	// The budget of the pool of mesh pages in MiB, from MIN_MESH_POOL to MAX_MESH_POOL and at most a quarter of the
	// device's video memory, 0 giving DEFAULT_MESH_POOL: the meshlets and vertices of paged meshes that are resident at
	// once (see docs/rendering/assets.md#mesh-pages).
	mesh_pool:          u32,
	// The budget of the pool of virtual texture pages in MiB, from MIN_TEXTURE_POOL to MAX_TEXTURE_POOL and at most a
	// quarter of the device's video memory, 0 giving DEFAULT_TEXTURE_POOL: the pages of virtual textures that are resident
	// at once (see docs/rendering/assets.md#virtual-textures).
	texture_pool:       u32,
	// The most anisotropy that a texture's sampler takes, from 1 to MAX_TEXTURE_ANISOTROPY, 0 giving
	// DEFAULT_TEXTURE_ANISOTROPY: it caps each texture's own (see docs/content/kinds/textures.md#textures).
	texture_anisotropy: u8,
	// The budget of the GPU memory of the assets that are resident, in MiB, from MIN_RESIDENCY_BUDGET to
	// MAX_RESIDENCY_BUDGET and at most half of the device's video memory, 0 giving DEFAULT_RESIDENCY_BUDGET: past it, the
	// assets that were used longest ago are unloaded (see docs/rendering/assets.md#gpu-residency).
	residency_budget:   u32,
	// How many frames an asset may go without being asked for before it is unloaded, from MIN_RESIDENCY_IDLE to
	// MAX_RESIDENCY_IDLE, 0 giving DEFAULT_RESIDENCY_IDLE.
	residency_idle:     u32,
	// How many mips coarser than their size on the screen says the textures of materials stream, from MIN_TEXTURE_MIP_BIAS
	// to MAX_TEXTURE_MIP_BIAS: a negative number is finer.
	texture_mip_bias:   i8,
	// The budget of the pool of fume frames in MiB, from MIN_FUME_POOL to MAX_FUME_POOL and at most a quarter of the
	// device's video memory, 0 giving DEFAULT_FUME_POOL: the frames of the playing sequences that are resident at once
	// (see docs/rendering/fumes.md#the-pool-and-the-stream).
	fume_pool:          u32,
}

// Caps are what the device can do that quality depends on, from Platform_API.gpu_features and gpu_adapter.
Caps :: struct {
	ray_query:    bool,
	// Amplification and mesh shaders, which the opaque passes draw meshlets with (see
	// docs/rendering/gpu-scene.md#mesh-shader-path).
	mesh_shaders: bool,
	vendor:       gpu.Vendor,
	// The adapter's own memory in bytes, 0 when unknown.
	video_memory: u64,
	// The vendors' upscalers that the device runs, from Platform_API.gpu_upscalers.
	upscalers:    gpu.Upscaler_Kinds,
	// The vendors' denoisers that the device runs, from Platform_API.gpu_denoisers.
	denoisers:    gpu.Denoiser_Kinds,
}

// The smallest render scale: below half, temporal AA has too few samples a pixel to upscale from.
MIN_RENDER_SCALE :: 0.5

// The level of detail's error at each level, in pixels: below a quarter of a pixel, a finer level shows no change.
@(rodata)
LOD_ERRORS := [Quality_Level]f32 {
	.Low    = 2,
	.Medium = 1.5,
	.High   = 1,
	.Ultra  = 0.5,
}
MIN_LOD_ERROR :: 0.25
MAX_LOD_ERROR :: 8

// The pool of mesh pages' budget at each level, in MiB.
@(rodata)
MESH_POOLS := [Quality_Level]u32 {
	.Low    = 256,
	.Medium = 512,
	.High   = 1024,
	.Ultra  = 2048,
}
MIN_MESH_POOL :: 16
MAX_MESH_POOL :: 3584
DEFAULT_MESH_POOL :: 1024

// The pool of virtual texture pages' budget at each level, in MiB.
@(rodata)
TEXTURE_POOLS := [Quality_Level]u32 {
	.Low    = 256,
	.Medium = 512,
	.High   = 1024,
	.Ultra  = 2048,
}
MIN_TEXTURE_POOL :: 16
MAX_TEXTURE_POOL :: 3584
DEFAULT_TEXTURE_POOL :: 1024

// The pool of fume frames' budget at each level, in MiB.
@(rodata)
FUME_POOLS := [Quality_Level]u32 {
	.Low    = 64,
	.Medium = 128,
	.High   = 256,
	.Ultra  = 512,
}
// The least is twice MAX_FUME_FRAME_BYTES, so that the largest frame fits beside the one that a renderer shows.
MIN_FUME_POOL :: 16
MAX_FUME_POOL :: 2048
DEFAULT_FUME_POOL :: 256

// The most anisotropy that a texture's sampler takes at each level.
@(rodata)
TEXTURE_ANISOTROPIES := [Quality_Level]u8 {
	.Low    = 2,
	.Medium = 4,
	.High   = 8,
	.Ultra  = 16,
}
DEFAULT_TEXTURE_ANISOTROPY :: 8

// The budget of the assets that are resident at each level, in MiB.
@(rodata)
RESIDENCY_BUDGETS := [Quality_Level]u32 {
	.Low    = 1024,
	.Medium = 2048,
	.High   = 4096,
	.Ultra  = 8192,
}
MIN_RESIDENCY_BUDGET :: 64
MAX_RESIDENCY_BUDGET :: 16384
DEFAULT_RESIDENCY_BUDGET :: 4096

// How many frames an asset may go unused at each level before it is unloaded.
@(rodata)
RESIDENCY_IDLES := [Quality_Level]u32 {
	.Low    = 300,
	.Medium = 600,
	.High   = 1200,
	.Ultra  = 2400,
}
MIN_RESIDENCY_IDLE :: 60
MAX_RESIDENCY_IDLE :: 36000
DEFAULT_RESIDENCY_IDLE :: 1200

// How many mips coarser than a texture's size on the screen each level streams it.
@(rodata)
TEXTURE_MIP_BIASES := [Quality_Level]i8 {
	.Low    = 1,
	.Medium = 0,
	.High   = 0,
	.Ultra  = 0,
}
MIN_TEXTURE_MIP_BIAS :: -2
MAX_TEXTURE_MIP_BIAS :: 4

// The video memory below which default_quality picks each preset. Unknown memory picks High.
QUALITY_LOW_MEMORY :: 4 << 30
QUALITY_MEDIUM_MEMORY :: 6 << 30
QUALITY_HIGH_MEMORY :: 10 << 30

// device_caps are the caps of the platform's device. A platform without a GPU, as in the tests, has none.
device_caps :: proc(platform: ^core.Platform_API) -> (caps: Caps) {
	if platform.gpu_features != nil {
		features := platform.gpu_features()
		caps.ray_query, caps.mesh_shaders = .Ray_Query in features, .Mesh_Shaders in features
	}
	if platform.gpu_adapter != nil {
		adapter := platform.gpu_adapter()
		caps.vendor, caps.video_memory = adapter.vendor, adapter.video_memory
	}
	if platform.gpu_upscalers != nil {
		caps.upscalers = platform.gpu_upscalers()
	}
	if platform.gpu_denoisers != nil {
		caps.denoisers = platform.gpu_denoisers()
	}
	return
}

// preset_quality is every feature at a preset's level, with traced shadows, the split cascades and the traced reflections
// from High up where the device has ray queries, ReSTIR GI in the split cascades' place at Ultra, the reflection probes
// at Low, and the screen-space reflections between. Custom gives High's.
preset_quality :: proc(preset: Quality_Preset, caps: Caps) -> Quality {
	level := preset == .Custom ? Quality_Level.High : Quality_Level(u8(preset))
	traced := caps.ray_query && level >= .High
	gi := Gi_Technique.Screen_Cascades
	if traced {
		gi = level == .Ultra ? .Restir : .Split_Cascades
	}
	reflections := Reflection_Technique.Screen
	dof := level >= .High ? Dof_Technique.Bokeh : level == .Medium ? .Gather : .Off
	switch {
	case level == .Low:
		reflections = .Probes
	case traced:
		reflections = .Ray_Traced
	}
	return {
		shadows = {
			level = level,
			ray_traced = traced,
			virtual = level >= .Medium,
			virtual_cache = level >= .Medium,
			atlas_cache = true,
		},
		ao = {technique = .Gtao, level = level},
		gi = {technique = gi, level = level},
		reflections = {technique = reflections, level = level},
		fog = level,
		clouds = level,
		fumes = level,
		aa = .Taa,
		depth_of_field = dof,
		render_scale = 1,
		lod_error = LOD_ERRORS[level],
		mesh_pool = min(MESH_POOLS[level], max_mesh_pool(caps)),
		texture_pool = min(TEXTURE_POOLS[level], max_texture_pool(caps)),
		texture_anisotropy = TEXTURE_ANISOTROPIES[level],
		residency_budget = min(RESIDENCY_BUDGETS[level], max_residency_budget(caps)),
		residency_idle = RESIDENCY_IDLES[level],
		texture_mip_bias = TEXTURE_MIP_BIASES[level],
		fume_pool = min(FUME_POOLS[level], max_fume_pool(caps)),
	}
}

// max_residency_budget is the most that the budget of the resident assets may be, in MiB: half of a device's video
// memory, and all of MAX_RESIDENCY_BUDGET when that is unknown.
max_residency_budget :: proc(caps: Caps) -> u32 {
	if caps.video_memory == 0 {
		return MAX_RESIDENCY_BUDGET
	}
	return u32(
		clamp(caps.video_memory / 2 / mem.Megabyte, MIN_RESIDENCY_BUDGET, MAX_RESIDENCY_BUDGET),
	)
}

// max_mesh_pool is the most that a device's pool of mesh pages may be, in MiB: a quarter of its video memory, and all
// of MAX_MESH_POOL when that is unknown.
max_mesh_pool :: proc(caps: Caps) -> u32 {
	if caps.video_memory == 0 {
		return MAX_MESH_POOL
	}
	return u32(clamp(caps.video_memory / 4 / mem.Megabyte, MIN_MESH_POOL, MAX_MESH_POOL))
}

// max_texture_pool is the most that a device's pool of virtual texture pages may be, in MiB: a quarter of its video
// memory, and all of MAX_TEXTURE_POOL when that is unknown.
max_texture_pool :: proc(caps: Caps) -> u32 {
	if caps.video_memory == 0 {
		return MAX_TEXTURE_POOL
	}
	return u32(clamp(caps.video_memory / 4 / mem.Megabyte, MIN_TEXTURE_POOL, MAX_TEXTURE_POOL))
}

// max_fume_pool is the most that a device's pool of fume frames may be, in MiB: a quarter of its video memory, and all
// of MAX_FUME_POOL when that is unknown.
max_fume_pool :: proc(caps: Caps) -> u32 {
	if caps.video_memory == 0 {
		return MAX_FUME_POOL
	}
	return u32(clamp(caps.video_memory / 4 / mem.Megabyte, MIN_FUME_POOL, MAX_FUME_POOL))
}

// quality_preset is the preset that a quality is, or Custom.
quality_preset :: proc(q: Quality, caps: Caps) -> Quality_Preset {
	for preset in Quality_Preset.Low ..= Quality_Preset.Ultra {
		if q == preset_quality(preset, caps) {
			return preset
		}
	}
	return .Custom
}

// default_quality is the preset for a device: by its video memory, the less memory the lower.
default_quality :: proc(caps: Caps) -> Quality {
	preset := Quality_Preset.High
	switch {
	case caps.video_memory == 0:
	case caps.video_memory < QUALITY_LOW_MEMORY:
		preset = .Low
	case caps.video_memory < QUALITY_MEDIUM_MEMORY:
		preset = .Medium
	case caps.video_memory >= QUALITY_HIGH_MEMORY:
		preset = .Ultra
	}
	return preset_quality(preset, caps)
}

// clamp_quality turns off what the device cannot do, and puts each enum back in its range, since a settings file or a
// script may give any number. An upscaler that the device does not run gives temporal AA, which upscales too, the split
// cascades and ReSTIR GI without Ray_Query give the screen-space cascades alone, the traced reflections the
// screen-space ones, and a denoiser that the device does not run the technique's own filter.
clamp_quality :: proc(q: Quality, caps: Caps) -> Quality {
	q := q
	clamp_enum :: proc(value: $T, fallback: T) -> T {
		return value >= min(T) && value <= max(T) ? value : fallback
	}
	q.shadows.level = clamp_enum(q.shadows.level, .High)
	q.shadows.ray_traced &&= caps.ray_query
	q.shadows.virtual &&= SHADOW_PARAMS[q.shadows.level].virtual_levels > 0
	q.shadows.virtual_cache &&= q.shadows.virtual
	q.ao.technique = clamp_enum(q.ao.technique, .Off)
	q.ao.level = clamp_enum(q.ao.level, .High)
	q.gi.technique = clamp_enum(q.gi.technique, .Off)
	if gi_traces_world(q.gi.technique) && !caps.ray_query {
		q.gi.technique = .Screen_Cascades
	}
	q.gi.level = clamp_enum(q.gi.level, .High)
	q.reflections.technique = clamp_enum(q.reflections.technique, .Off)
	if q.reflections.technique == .Ray_Traced && !caps.ray_query {
		q.reflections.technique = .Screen
	}
	q.reflections.level = clamp_enum(q.reflections.level, .High)
	q.fog = clamp_enum(q.fog, .High)
	q.clouds = clamp_enum(q.clouds, .High)
	q.fumes = clamp_enum(q.fumes, .High)
	q.aa = clamp_enum(q.aa, .Off)
	q.depth_of_field = clamp_enum(q.depth_of_field, .Off)
	if kind, upscales := upscaler_kind(q.aa); upscales && kind not_in caps.upscalers {
		q.aa = .Taa
	}
	q.denoiser = clamp_enum(q.denoiser, .Engine)
	if kind, vendor := denoiser_kind(q.denoiser); vendor && kind not_in caps.denoisers {
		q.denoiser = .Engine
	}
	// Not a number, or 0, is full resolution.
	q.render_scale = q.render_scale > 0 ? clamp(q.render_scale, MIN_RENDER_SCALE, 1) : 1
	q.lod_error = q.lod_error > 0 ? clamp(q.lod_error, MIN_LOD_ERROR, MAX_LOD_ERROR) : 1
	q.mesh_pool = clamp(
		q.mesh_pool > 0 ? q.mesh_pool : DEFAULT_MESH_POOL,
		MIN_MESH_POOL,
		max_mesh_pool(caps),
	)
	q.texture_pool = clamp(
		q.texture_pool > 0 ? q.texture_pool : DEFAULT_TEXTURE_POOL,
		MIN_TEXTURE_POOL,
		max_texture_pool(caps),
	)
	q.texture_anisotropy =
		q.texture_anisotropy > 0 ? clamp(q.texture_anisotropy, 1, format.MAX_TEXTURE_ANISOTROPY) : DEFAULT_TEXTURE_ANISOTROPY
	q.residency_budget = clamp(
		q.residency_budget > 0 ? q.residency_budget : DEFAULT_RESIDENCY_BUDGET,
		MIN_RESIDENCY_BUDGET,
		max_residency_budget(caps),
	)
	q.residency_idle = clamp(
		q.residency_idle > 0 ? q.residency_idle : DEFAULT_RESIDENCY_IDLE,
		MIN_RESIDENCY_IDLE,
		MAX_RESIDENCY_IDLE,
	)
	q.texture_mip_bias = clamp(q.texture_mip_bias, MIN_TEXTURE_MIP_BIAS, MAX_TEXTURE_MIP_BIAS)
	q.fume_pool = clamp(
		q.fume_pool > 0 ? q.fume_pool : DEFAULT_FUME_POOL,
		MIN_FUME_POOL,
		max_fume_pool(caps),
	)
	return q
}

// render_size is the scene's size for a frame's size at a render scale, at least a pixel on each side.
render_size :: proc(size: [2]u32, scale: f32) -> [2]u32 {
	if scale >= 1 {
		return size
	}
	return {max(u32(f32(size.x) * scale + 0.5), 1), max(u32(f32(size.y) * scale + 0.5), 1)}
}

// set_quality makes a quality the renderer's from the next frame on, as far as the device can do it.
set_quality :: proc(r: ^Renderer, q: Quality) {
	r.quality = clamp_quality(q, r.caps)
}

// apply_quality gives a frame's settings the quality's techniques and levels. It only turns features off: a volume that
// turned one off keeps it off.
apply_quality :: proc(settings: ^Frame_Settings, q: Quality) {
	settings.shadows.level = q.shadows.level
	settings.shadows.ray_traced = q.shadows.ray_traced
	settings.shadows.virtual = q.shadows.virtual
	settings.shadows.virtual_cache = q.shadows.virtual_cache
	settings.shadows.atlas_cache = q.shadows.atlas_cache
	settings.ambient_occlusion.technique = q.ao.technique
	settings.ambient_occlusion.level = q.ao.level
	settings.ambient_occlusion.off ||= q.ao.technique == .Off
	settings.gi.technique = q.gi.technique
	settings.gi.level = q.gi.level
	settings.gi.off ||= q.gi.technique == .Off
	settings.gi.denoiser = q.denoiser
	settings.reflections.technique = q.reflections.technique
	settings.reflections.level = q.reflections.level
	settings.reflections.off ||= q.reflections.technique == .Off
	settings.fog.level = q.fog
	settings.clouds.level = q.clouds
	settings.fumes.level = q.fumes
	settings.post.aa = q.aa
	settings.post.no_aa ||= q.aa == .Off
	settings.post.dof = q.depth_of_field
	settings.post.no_dof ||= q.depth_of_field == .Off
}
