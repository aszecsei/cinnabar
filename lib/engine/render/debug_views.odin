package render

import "cinnabar:core/gpu"

// Debug views (see docs/rendering/post-processing.md#debug-views): the editor's views of what makes the frame, in place of the lit
// scene, and features that it turns off in its viewport.

DEBUG_VIEW_SHADER :: #load("../content/shaders/debug_view.hlsl.meta", string)

// Debug_View is what the frame shows. The forward pass draws the views up to Shadow_Cascades, Meshlets, Lod_Depth,
// Emission, Shadow_Virtual and Reflection_Probes, and a pass from the frame's textures the rest. Matches DEBUG_* in material_common.hlsli and
// debug_view.hlsl, and link.Debug_View, so a new view goes at the end.
Debug_View :: enum u8 {
	Lit,
	// The lighting on a grey surface, without emission.
	Lighting_Only,
	// Only the lights' light, or only the indirect light.
	Direct_Light,
	Indirect_Light,
	// Only the light that the fog scatters toward the camera.
	Fog,
	// The surface's base color, or an unlit surface's color.
	Albedo,
	// The number of lights that shade each pixel, as heat colors to 16.
	Light_Complexity,
	// The directional lights' cascade at each pixel: red, green, blue, yellow, then grey beyond.
	Shadow_Cascades,
	Normals,
	// On a log scale from the near plane to 1 km.
	Depth,
	Velocity,
	Ambient_Occlusion,
	Gi_Diffuse,
	Gi_Specular,
	// Each traced light's channel in its own color.
	Shadow_Mask,
	// Each entity in a color of its own.
	Entity_Ids,
	// EV100 as heat colors, from -4 to 16.
	Luminance,
	// The number of transparent surfaces at each pixel, as heat colors from 1 to 8, which the moments pass counts.
	Transparent_Overdraw,
	// The mesh shader path's meshlets, each in a color of its own, and their levels of detail as heat colors to 8.
	Meshlets,
	Lod_Depth,
	// The shading model's emission alone.
	Emission,
	// The split cascades' first probes: each in a color of its own, as bright as its confidence, red where a pixel's
	// cell has no probe, and grey past the last level of detail (see docs/rendering/global-illumination.md#split-cascades).
	Gi_Probes,
	// The times that the forward pass shaded each 2x2 quad of the screen, as heat colors from 1 to 4, which its pixel
	// shader counts (see docs/rendering/lighting-and-shadows.md#quad-overdraw).
	Quad_Overdraw,
	// The virtual shadow map's level at each pixel in a color of its own, half red where its pages were not allocated and
	// it fell back to a coarser level, magenta where it found none, and grey without a virtual shadow map.
	Shadow_Virtual,
	// The prepass's roughness, from black, smooth, to white, rough, and white where it drew nothing.
	Roughness,
	// The reflection probe that counts the most at each pixel, each in a color of its own, and red where none does (see
	// docs/rendering/lighting-and-shadows.md#reflection-probes).
	Reflection_Probes,
	// The screen-space or traced reflections' light, as bright as their weight, which is black where the probes take
	// over (see docs/rendering/lighting-and-shadows.md#screen-space-reflections).
	Reflections,
	// The clouds' history over black: their light at the cloud buffer's texels, exposed as the scene is (see
	// docs/rendering/clouds.md#passes).
	Clouds,
	// The virtual shadow map's pages that drew this frame over its levels' colors, dimmed: red where a caster that changed
	// dropped the page and it drew again, yellow where it is new to the pool, and grey without a virtual shadow map (see
	// docs/rendering/lighting-and-shadows.md#caching).
	Shadow_Virtual_Invalidated,
	// The depth of field's circle of confusion at each pixel, from the view's lens (see
	// docs/rendering/post-processing.md#depth-of-field): blue in front of the focus and orange behind it, brighter as it
	// grows, the focus plane in green, and grey without a lens.
	Circle_Of_Confusion,
	// The rate of the light that each wave of the fumes' march reached at its lowest, over the volumes' coverage: blue
	// full, green half, red quarter (see docs/rendering/fumes.md#the-shared-light).
	Fume_Rate,
	// The fumes' march's light over black: what it adds to the scene, before the scene behind the volumes (see
	// docs/rendering/fumes.md#other-views-and-modes).
	Fumes,
}

// Feature is a part of the frame that the editor's viewport can turn off.
Feature :: enum u8 {
	Temporal_Aa,
	Bloom,
	// Without it, a plain roll-off to white in place of the tone mapper and the grading.
	Tone_Mapping,
	Fog,
	Ambient_Occlusion,
	Gi,
	Shadows,
	// The game's post effects.
	Post_Effects,
	// Two-phase occlusion culling, without which the camera's view is culled by its frustum only.
	Occlusion_Culling,
	// The walk of the hierarchy over meshlets, without which each amplification shader tests every meshlet of every
	// level of its submesh. Both draw the same meshlets.
	Meshlet_Hierarchy,
	// The volumetric clouds and their shadow (see docs/rendering/clouds.md#clouds).
	Clouds,
	// The fumes' volumes and their shadows, in this view alone (see docs/rendering/fumes.md#the-viewports-toggle).
	Fumes,
}

Features :: bit_set[Feature;u16]

// debug_view_shaded is whether a view is exposed and tone mapped, as the lit scene is. The others are colors as they
// are, which the output pass only encodes.
debug_view_shaded :: proc(view: Debug_View) -> bool {
	#partial switch view {
	case .Lit,
	     .Lighting_Only,
	     .Direct_Light,
	     .Indirect_Light,
	     .Fog,
	     .Gi_Diffuse,
	     .Gi_Specular,
	     .Emission,
	     .Reflections,
	     .Clouds,
	     .Fumes:
		return true
	}
	return false
}

// debug_view_from_textures is whether a view comes from the frame's textures, not the forward pass.
debug_view_from_textures :: proc(view: Debug_View) -> bool {
	#partial switch view {
	case .Lit ..=
	     .Shadow_Cascades,
	     .Meshlets,
	     .Lod_Depth,
	     .Emission,
	     .Shadow_Virtual,
	     .Reflection_Probes,
	     .Shadow_Virtual_Invalidated:
		return false
	}
	return true
}

// apply_debug turns off what a debug view and the disabled features leave out of the frame's settings, and adds the
// exposure offset in stops. A view other than Lit has no bloom and no post effects, and a view that is not shaded no
// temporal AA, no fog and no clouds, so its colors stay as they are. The fumes stay in every view, since the overdraw
// and the Fume_Rate views, which are not shaded, show them.
@(private)
apply_debug :: proc(
	s: ^Frame_Settings,
	view: Debug_View,
	disable: Features,
	exposure_offset: f32,
) {
	shaded := debug_view_shaded(view)
	s.post.no_aa ||= .Temporal_Aa in disable || !shaded
	s.post.no_bloom ||= .Bloom in disable || view != .Lit
	s.post.no_dof ||= view != .Lit
	s.post.exposure_compensation += exposure_offset
	if .Fog in disable || (!shaded && view != .Fog) {
		s.fog.density = 0
	}
	if .Clouds in disable || !shaded {
		s.clouds.off = true
	}
	s.ambient_occlusion.off ||= .Ambient_Occlusion in disable
	s.gi.off ||= .Gi in disable
	s.fumes.off ||= .Fumes in disable
}

// Debug_View_Push matches Push in debug_view.hlsl.
@(private = "file")
Debug_View_Push :: struct {
	view:          u32,
	source:        u32,
	output:        u32,
	exposure:      u32,
	size:          [2]u32,
	near:          f32,
	mask_channels: u32,
	// The source's texels are this many pixels on a side, as the clouds' are: 1 for the others.
	divisor:       u32,
	// The far plane of an orthographic view, and 0 otherwise.
	far:           f32,
	// The circle of confusion's lens (see dof_lens), 0 without one, and the radius at its brightest, in pixels.
	coc_scale:     f32,
	focus:         f32,
	coc_high:      f32,
}

// Debug_View_Frame is the pass of a view from the frame's textures, in frame memory.
@(private = "file")
Debug_View_Frame :: struct {
	frame:  ^Frame,
	source: Texture,
	output: Texture,
}

// add_debug_view_pass writes a view from the frame's textures into a new scene color, before post-processing. A view
// whose texture the frame does not have, such as the global illumination when it is off, is black.
@(private)
add_debug_view_pass :: proc(f: ^Frame) {
	r := f.renderer
	if !debug_view_from_textures(f.debug_view) || !pipeline_ready(r.platform, &r.debug_view) {
		return
	}
	source: Texture
	#partial switch f.debug_view {
	case .Normals:
		source = f.normals
	case .Depth:
		source = f.depth
	case .Velocity:
		source = f.velocity
	case .Roughness:
		source = f.roughness
	case .Ambient_Occlusion:
		source = f.ambient_occlusion
	case .Gi_Diffuse:
		source = f.gi_diffuse
	case .Gi_Specular:
		source = f.gi_specular
	case .Reflections:
		source = f.reflections
	case .Gi_Probes:
		source = f.gi != nil ? f.gi.probe_view : 0
	case .Shadow_Mask:
		// A frame that does not trace shows the sun's contact shadows in the mask's place, as its first channel.
		if f.shadows != nil {
			source = f.shadows.mask != 0 ? f.shadows.mask : f.shadows.contact
		}
	case .Entity_Ids:
		source = f.ids
	case .Luminance:
		source = f.scene
	case .Transparent_Overdraw:
		source = f.moments_zeroth
	case .Quad_Overdraw:
		source = f.shading != nil ? f.shading.quad_counts : 0
	case .Clouds:
		source = f.clouds != nil ? f.clouds.history.current : 0
	case .Circle_Of_Confusion:
		source = f.depth
	case .Fume_Rate, .Fumes:
		source = f.fume_light
	}
	g := f.graph
	dv := new(Debug_View_Frame, r.platform.frame_allocator)
	dv^ = {
		frame  = f,
		source = source,
		output = create_texture(g, {size = f.size, format = SCENE_FORMAT, label = "debug view"}),
	}
	p := add_compute_pass(g, "debug view", run_debug_view, dv)
	if source != 0 {
		read(g, p, source)
	}
	read(g, p, f.exposure)
	write(g, p, dv.output)
	f.scene = dv.output
}

@(private = "file")
run_debug_view :: proc(ctx: ^Pass_Context) {
	dv := (^Debug_View_Frame)(ctx.data)
	f := dv.frame
	g := ctx.graph
	push := Debug_View_Push {
		// With nothing to show, a view that the shader does not know, which is black.
		view     = dv.source != 0 ? u32(f.debug_view) : max(u32),
		output   = gpu.write_index(gpu_texture(g, dv.output)),
		exposure = gpu.read_index(gpu_buffer(g, f.exposure)),
		size     = f.size,
		near     = f.projection.z,
		far      = f.projection.w,
		divisor  = 1,
	}
	if f.shadows != nil {
		push.mask_channels = f.shadows.mask != 0 ? u32(f.shadows.mask_count) : 1
	}
	if f.debug_view == .Clouds && f.clouds != nil {
		push.divisor = f.clouds.params.divisor
	}
	if f.debug_view == .Circle_Of_Confusion {
		if lens, ok := dof_lens(f.view, f.size.y, f.post.settings.dof_scale); ok {
			push.coc_scale, push.focus = lens.scale, lens.focus
		}
		push.coc_high = DOF_PARAMS[.Bokeh].max_radius * f32(f.size.y)
	}
	if dv.source != 0 {
		push.source = gpu.read_index(gpu_texture(g, dv.source))
	}
	gpu.cmd_set_pipeline(ctx.cb, f.renderer.debug_view.pipeline)
	gpu.cmd_push_constants(ctx.cb, &push)
	gpu.cmd_dispatch(ctx.cb, groups(f.size, POST_GROUP_SIZE))
}
