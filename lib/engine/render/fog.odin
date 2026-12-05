package render

import "cinnabar:core"
import "cinnabar:core/gpu"
import "cinnabar:engine/ecs"

// Volumetric fog (see docs/rendering/fog.md#volumetric-fog): a froxel volume with the clusters' depth slices, halved. A
// compute pass injects each froxel's density and the light that reaches it, and blends it with last frame's in a
// history texture. Another integrates the volume along each view ray, and the forward pass dims each pixel by it and
// adds its light. A last pass fogs the background, where the forward pass drew nothing.

// The engine's fog shaders, by their .meta files. The traced injection traces the lights that have a channel of the
// shadow mask, and needs Ray_Query. The probes' injection is the traced one that also takes the world probes' light, in
// a frame where they ran.
FOG_INJECT_SHADER :: #load("../content/shaders/fog_inject.hlsl.meta", string)
FOG_INJECT_TRACED_SHADER :: #load("../content/shaders/fog_inject_traced.hlsl.meta", string)
FOG_INJECT_PROBES_SHADER :: #load("../content/shaders/fog_inject_probes.hlsl.meta", string)
FOG_INTEGRATE_SHADER :: #load("../content/shaders/fog_integrate.hlsl.meta", string)
FOG_BACKGROUND_SHADER :: #load("../content/shaders/fog_background.hlsl.meta", string)

// A froxel is a screen tile of the level's FOG_LEVEL_TILE pixels in one of its depth slices, which divide the clusters'
// slices. The tile reaches the shaders in Fog_Push.tile and Integrate_Push.tile, and the slices in Fog_Push.grid and
// Frame_Constants.fog_slices. Every level takes 16 pixels: 8 at Ultra tripled the injection's time and quadrupled the
// volume's memory for no difference that a capture showed (see docs/rendering/fog.md#tile-size).
@(rodata)
FOG_LEVEL_TILE := [Quality_Level]u32 {
	.Low    = 16,
	.Medium = 16,
	.High   = 16,
	.Ultra  = 16,
}
@(rodata)
FOG_LEVEL_SLICES := [Quality_Level]u32 {
	.Low    = CLUSTER_SLICES,
	.Medium = CLUSTER_SLICES * 3 / 2,
	.High   = CLUSTER_SLICES * 2,
	.Ultra  = CLUSTER_SLICES * 3,
}
FOG_FORMAT :: gpu.Format.RGBA16_Float
FOG_GROUP_SIZE :: 4
// This frame's share of the injected volume. The history holds the rest.
FOG_BLEND :: 0.1

// Volumetric_Fog is the fog's state between frames, in the Renderer.
Volumetric_Fog :: struct {
	inject:        Shader_Pipeline,
	inject_traced: Shader_Pipeline,
	inject_probes: Shader_Pipeline,
	integrate:     Shader_Pipeline,
	background:    Shader_Pipeline,
}

// Fog_Push matches Fog_Push in fog_inject.hlsli.
@(private = "file")
Fog_Push :: struct {
	shadow_atlas:   u32,
	shadow_mask:    u32,
	history:        u32,
	output:         u32,
	right:          [4]f32,
	up:             [4]f32,
	forward:        [4]f32,
	albedo:         [3]f32,
	density:        f32,
	height_falloff: f32,
	base_height:    f32,
	anisotropy:     f32,
	jitter:         f32,
	grid:           [3]u32,
	valid:          u32,
	accel:          u32,
	blend:          f32,
	// The froxels' tile in pixels.
	tile:           f32,
}

// Integrate_Push matches Push in fog_integrate.hlsl.
@(private = "file")
Integrate_Push :: struct {
	input:        u32,
	output:       u32,
	grid:         [2]u32,
	scale:        [2]f32,
	slices:       [2]f32,
	screen_size:  [2]f32,
	slice_count:  u32,
	// Whether the view is orthographic, whose slices are even.
	orthographic: u32,
	// The froxels' tile in pixels.
	tile:         f32,
}

// Background_Push matches Push in fog_background.hlsl.
@(private = "file")
Background_Push :: struct {
	depth:         u32,
	scene:         u32,
	fog:           u32,
	sampler_index: u32,
	exposure:      u32,
	padding:       u32,
	size:          [2]u32,
	fog_scale:     [2]f32,
}

#assert(size_of(Fog_Push) <= 128)

// Fog_Injection is the injection's shader in a frame: the plain one, the traced one, which traces the lights that have a
// channel of the shadow mask, or the traced one that also takes the world probes' light.
@(private)
Fog_Injection :: enum u8 {
	Plain,
	Traced,
	Probes,
}

// Fog_Frame is what one frame's fog passes need, in frame memory.
@(private)
Fog_Frame :: struct {
	push:      Fog_Push,
	// begin_fog chooses Plain or Traced, and add_fog_passes Probes once the probes are added.
	injection: Fog_Injection,
	grid:      [3]u32,
	// The share of the volume's width and height that the screen covers.
	scale:     [2]f32,
	history:   History,
	// The integrated volume, which the forward pass reads, and the scene that the background pass fogs: later passes
	// replace Frame.scene before the passes record.
	volume:    Texture,
	scene:     Texture,
	accel:     Accel,
}

fog_init :: proc(v: ^Volumetric_Fog) {
	v.inject = shader_pipeline(FOG_INJECT_SHADER)
	v.inject_traced = shader_pipeline(FOG_INJECT_TRACED_SHADER)
	v.inject_probes = shader_pipeline(FOG_INJECT_PROBES_SHADER)
	v.integrate = shader_pipeline(FOG_INTEGRATE_SHADER)
	v.background = shader_pipeline(FOG_BACKGROUND_SHADER)
}


fog_destroy :: proc(v: ^Volumetric_Fog, platform: ^core.Platform_API) {
	for p in ([]^Shader_Pipeline{&v.inject, &v.inject_traced, &v.inject_probes, &v.integrate, &v.background}) {
		destroy_shader_pipeline(p, platform)
	}
}

@(private)
sync_fog_pipelines :: proc(r: ^Renderer, force: bool) {
	v := &r.fog
	assets := r.residency.assets
	// A device without Ray_Query cannot create the traced pipelines, and has no shadow mask to trace for and no world
	// probes. With it, all are kept, since the quality turns tracing and the probes on and off.
	if r.caps.ray_query {
		sync_compute_pipeline(
			&v.inject_traced,
			r.platform,
			assets,
			{label = "fog inject (traced)"},
			force,
		)
		sync_compute_pipeline(
			&v.inject_probes,
			r.platform,
			assets,
			{label = "fog inject (probes)"},
			force,
		)
	}
	sync_compute_pipeline(&v.inject, r.platform, assets, {label = "fog inject"}, force)
	sync_compute_pipeline(&v.integrate, r.platform, assets, {label = "fog integrate"}, force)
	sync_compute_pipeline(&v.background, r.platform, assets, {label = "fog background"}, force)
}

// fog_grid is the fog volume's froxels across, down and deep for a frame's size at a level: the tiles that cover the
// screen, the last ones past its edges, and the level's slices.
@(private)
fog_grid :: proc(size: [2]u32, level: Quality_Level) -> [3]u32 {
	tile := FOG_LEVEL_TILE[level]
	return {(size.x + tile - 1) / tile, (size.y + tile - 1) / tile, FOG_LEVEL_SLICES[level]}
}

// begin_fog readies the frame's fog volume, from the Fog settings at the camera, before the scene's constants are
// written, which say whether there is fog. It runs after assign_shadows: the injection traces the lights that have a
// channel of the mask. Without fog or its pipelines, Frame.fog stays nil.
@(private)
begin_fog :: proc(f: ^Frame, fog: Fog_Settings) {
	r := f.renderer
	v := &r.fog
	platform := r.platform
	// Until the traced pipeline is ready, the lights in the mask light the fog unshadowed, unless the probes' injection,
	// which traces too, takes its place (see add_fog_passes).
	traced := f.shadows.mask_count > 0 && pipeline_ready(platform, &v.inject_traced)
	if !pipeline_ready(platform, traced ? &v.inject_traced : &v.inject) ||
	   !pipeline_ready(platform, &v.integrate) {
		return
	}
	if fog.density <= 0 {
		return
	}
	tile := FOG_LEVEL_TILE[fog.level]
	grid := fog_grid(f.size, fog.level)
	history := history_texture(
		f.graph,
		{size = grid.xy, depth = grid.z, format = FOG_FORMAT, label = "fog history"},
	)
	if history.current == 0 {
		return
	}
	f.state.fog_frame += 1
	right, up, forward := view_axes(f.view)
	scale := f.projection.xy
	ff := new(Fog_Frame, platform.frame_allocator)
	ff^ = {
		injection = traced ? .Traced : .Plain,
		grid = grid,
		scale = {f32(f.size.x) / f32(grid.x * tile), f32(f.size.y) / f32(grid.y * tile)},
		history = history,
		push = {
			right          = {right.x, right.y, right.z, scale.x},
			up             = {up.x, up.y, up.z, scale.y},
			forward        = {forward.x, forward.y, forward.z, 0},
			albedo         = fog.albedo,
			density        = fog.density,
			height_falloff = fog.height_falloff,
			// Relative to the camera, in f64 so a camera far from the origin keeps it exact.
			base_height    = f32(f64(fog.base_height) - ecs.position_to_meters(f.view.position).y),
			anisotropy     = clamp(fog.anisotropy, -0.95, 0.95),
			jitter         = halton(f.state.fog_frame % JITTER_SAMPLES + 1, 2),
			grid           = grid,
			valid          = u32(history.valid),
			blend          = FOG_BLEND,
			tile           = f32(tile),
		},
	}
	f.fog = ff
}

// add_fog_passes adds the injection and the integration, after the clusters, the shadows, the cloud shadow map and the
// world probes, whose results they read. The integrated volume becomes Frame.fog_volume.
@(private)
add_fog_passes :: proc(f: ^Frame) {
	ff := f.fog
	sf := f.scene_frame
	if ff == nil || sf == nil || len(sf.view_constants) == 0 {
		f.fog = nil
		return
	}
	g := f.graph
	// The probes' injection takes their light at each froxel, in a frame where they ran. Until its pipeline is ready, the
	// fog takes the ambient light.
	if f.gi != nil &&
	   f.gi.probes != nil &&
	   pipeline_ready(f.renderer.platform, &f.renderer.fog.inject_probes) {
		ff.injection = .Probes
	}
	p := add_compute_pass(g, "fog inject", run_fog_inject, f)
	if f.lights.clustered {
		read(g, p, f.lights.clusters)
		read(g, p, f.lights.indices)
	}
	if f.shadows.atlas != 0 {
		read(g, p, f.shadows.atlas)
	}
	declare_virtual_shadows(f, p)
	declare_cloud_shadow(f, p)
	declare_fume_shadow(f, p)
	// The camera's constants carry the probes (see fog_ambient in fog_inject.hlsli).
	if ff.injection == .Probes {
		declare_probe_reads(f, p)
	}
	// The probes' injection traces as the traced one does.
	if ff.injection != .Plain && f.shadows.mask_count > 0 {
		ff.accel = ray_scene_accel(f)
		read_accel(g, p, ff.accel)
	}
	read(g, p, ff.history.previous)
	write(g, p, ff.history.current)

	ff.volume = create_texture(
		g,
		{size = ff.grid.xy, depth = ff.grid.z, format = FOG_FORMAT, label = "fog volume"},
	)
	p = add_compute_pass(g, "fog integrate", run_fog_integrate, f)
	read(g, p, ff.history.current)
	write(g, p, ff.volume)
	f.fog_volume = ff.volume
}

// add_fog_background adds the pass that fogs the background after the world pass, where the scene holds the clear
// color.
@(private)
add_fog_background :: proc(f: ^Frame) {
	if f.fog == nil || !pipeline_ready(f.renderer.platform, &f.renderer.fog.background) {
		return
	}
	g := f.graph
	f.fog.scene = f.scene
	p := add_compute_pass(g, "fog background", run_fog_background, f)
	read(g, p, f.depth)
	read(g, p, f.fog_volume)
	read(g, p, f.exposure)
	write(g, p, f.scene)
}

@(private = "file")
run_fog_inject :: proc(ctx: ^Pass_Context) {
	f := (^Frame)(ctx.data)
	ff := f.fog
	g := ctx.graph
	r := f.renderer
	push := ff.push
	white := gpu.read_index(r.materials.defaults[.White])
	push.shadow_atlas, push.shadow_mask = white, white
	if f.shadows.atlas != 0 {
		push.shadow_atlas = gpu.read_index(gpu_texture(g, f.shadows.atlas))
	}
	if ff.accel != 0 {
		push.accel = gpu.read_index(gpu_accel(g, ff.accel))
	}
	push.history = gpu.read_index(gpu_texture(g, ff.history.previous))
	push.output = gpu.write_index(gpu_texture(g, ff.history.current))
	pipeline: gpu.Pipeline
	switch ff.injection {
	case .Plain:
		pipeline = r.fog.inject.pipeline
	case .Traced:
		pipeline = r.fog.inject_traced.pipeline
	case .Probes:
		pipeline = r.fog.inject_probes.pipeline
	}
	gpu.cmd_set_pipeline(ctx.cb, pipeline)
	gpu.cmd_set_pass_constants(ctx.cb, f.scene_frame.view_constants[VIEW_CAMERA])
	gpu.cmd_push_constants(ctx.cb, &push)
	gpu.cmd_dispatch(ctx.cb, (ff.grid + FOG_GROUP_SIZE - 1) / FOG_GROUP_SIZE)
}

@(private = "file")
run_fog_integrate :: proc(ctx: ^Pass_Context) {
	f := (^Frame)(ctx.data)
	ff := f.fog
	g := ctx.graph
	scale, bias := slice_constants(f.view.projection)
	push := Integrate_Push {
		input        = gpu.read_index(gpu_texture(g, ff.history.current)),
		output       = gpu.write_index(gpu_texture(g, ff.volume)),
		grid         = ff.grid.xy,
		scale        = {ff.push.right.w, ff.push.up.w},
		slices       = {scale, bias},
		screen_size  = {f32(f.size.x), f32(f.size.y)},
		slice_count  = ff.grid.z,
		orthographic = u32(is_orthographic(f.view)),
		tile         = ff.push.tile,
	}
	gpu.cmd_set_pipeline(ctx.cb, f.renderer.fog.integrate.pipeline)
	gpu.cmd_push_constants(ctx.cb, &push)
	gpu.cmd_dispatch(ctx.cb, groups(ff.grid.xy, POST_GROUP_SIZE))
}

@(private = "file")
run_fog_background :: proc(ctx: ^Pass_Context) {
	f := (^Frame)(ctx.data)
	g := ctx.graph
	r := f.renderer
	push := Background_Push {
		depth         = gpu.read_index(gpu_texture(g, f.depth)),
		scene         = gpu.write_index(gpu_texture(g, f.fog.scene)),
		fog           = gpu.read_index(gpu_texture(g, f.fog_volume)),
		sampler_index = gpu.sampler_index(r.post.sampler),
		exposure      = gpu.read_index(gpu_buffer(g, f.exposure)),
		size          = f.size,
		fog_scale     = f.fog.scale,
	}
	gpu.cmd_set_pipeline(ctx.cb, r.fog.background.pipeline)
	gpu.cmd_push_constants(ctx.cb, &push)
	gpu.cmd_dispatch(ctx.cb, groups(f.size, POST_GROUP_SIZE))
}
