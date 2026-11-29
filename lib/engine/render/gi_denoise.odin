package render

import "core:log"
import "core:math/linalg"

import core "cinnabar:core"
import "cinnabar:core/gpu"

// ReSTIR GI's diffuse light through a vendor's denoiser, in the technique's own filter's place (see
// docs/rendering/global-illumination.md#denoising). The resolve writes the denoiser's inputs, and the denoiser keeps
// its own history, so its output takes the place of the resolve's history and the filter's steps.

// The view depth past which a pixel has nothing to denoise, in meters: the resolve marks the sky and the view model's
// pixels with NO_SURFACE_Z in gi_restir_resolve.hlsl, which is past it.
DENOISE_RANGE :: 1000
// The denoiser's inputs (see gpu.Denoise): the light with its hit distance, the view depth, and the normal with the
// roughness.
DENOISE_SIGNAL_FORMAT :: gpu.Format.RGBA16_Float
DENOISE_VIEW_Z_FORMAT :: gpu.Format.R32_Float
DENOISE_GUIDE_FORMAT :: gpu.Format.RGBA16_Float

// denoiser_kind is the GPU interface's denoiser that a technique runs, if it runs one.
denoiser_kind :: proc(technique: Denoiser_Technique) -> (kind: gpu.Denoiser_Kind, ok: bool) {
	#partial switch technique {
	case .Relax:
		return .Relax, true
	}
	return
}

// Denoiser_State is one view's denoiser between frames, in Gi_State: none until a frame wants one, then the one made for
// the view's size, or the description that the device could not make one for, which is not tried again. Only
// frame_denoiser changes it.
Denoiser_State :: union {
	Denoiser_Ready,
	Denoiser_Failed,
}

Denoiser_Ready :: struct {
	denoiser: gpu.Denoiser,
	desc:     gpu.Denoiser_Desc,
}

Denoiser_Failed :: struct {
	desc: gpu.Denoiser_Desc,
}

// Denoised_Frame is the last frame whose denoise executed: its denoiser, the view's frame count and the camera's
// jitter in pixels. The denoiser's history goes on only into the next frame with the same denoiser. Only
// commit_denoise sets it.
Denoised_Frame :: struct {
	denoiser: gpu.Denoiser,
	frame:    u64,
	jitter:   [2]f32,
}

// Gi_Denoise_State is a view's denoiser and its last denoised frame, in Gi_State.
Gi_Denoise_State :: struct {
	denoiser: Denoiser_State,
	last:     Maybe(Denoised_Frame),
}

// Gi_Denoise_Frame is one frame's denoise, in frame memory.
@(private)
Gi_Denoise_Frame :: struct {
	frame:    ^Frame,
	denoiser: gpu.Denoiser,
	signal:   Texture,
	view_z:   Texture,
	guide:    Texture,
	output:   Texture,
	reset:    bool,
	jitter:   [2]f32,
	previous: [2]f32,
}

// denoise_state_destroy frees a view's denoiser.
@(private)
denoise_state_destroy :: proc(s: ^Gi_Denoise_State, platform: ^core.Platform_API) {
	if ready, ok := s.denoiser.(Denoiser_Ready); ok && platform.gpu_destroy_denoiser != nil {
		platform.gpu_destroy_denoiser(ready.denoiser)
	}
	s^ = {}
}

// frame_denoiser is the denoiser that a frame with a technique denoises with, made the first time that the frame's size
// or the technique needs it, or nil when the technique is the engine's own filter or the device cannot make one. It
// keeps the denoiser of the last frame that used one.
@(private)
frame_denoiser :: proc(f: ^Frame, technique: Denoiser_Technique) -> gpu.Denoiser {
	r := f.renderer
	platform := r.platform
	s := &f.state.gi.denoise
	kind, ok := denoiser_kind(technique)
	if !ok || kind not_in r.caps.denoisers || platform.gpu_create_denoiser == nil {
		return {}
	}
	desc := gpu.Denoiser_Desc {
		kind    = kind,
		signals = {.Diffuse},
		size    = f.size,
		label   = "gi denoiser",
	}
	switch state in s.denoiser {
	case Denoiser_Ready:
		if state.desc == desc {
			return state.denoiser
		}
		platform.gpu_destroy_denoiser(state.denoiser)
	case Denoiser_Failed:
		if state.desc == desc {
			return {}
		}
	}
	denoiser := platform.gpu_create_denoiser(desc)
	if denoiser == {} {
		s.denoiser = Denoiser_Failed{desc}
		log.errorf("render: no %v denoiser at %v: ReSTIR GI's filter stands in", kind, desc.size)
		return {}
	}
	s.denoiser = Denoiser_Ready{denoiser, desc}
	log.debugf("render: %v denoises ReSTIR GI at %v", kind, desc.size)
	return denoiser
}

// denoise_reset is whether a frame's denoise starts its history again: when the last denoised frame was not the one
// before it with the same denoiser, as after a frame with the filter or the screen cascades, a skipped frame or a new
// denoiser, or when the GI's own history is not this frame's, as after a cut or a resize.
@(private)
denoise_reset :: proc(
	last: Maybe(Denoised_Frame),
	denoiser: gpu.Denoiser,
	frame: u64,
	history_valid: bool,
) -> bool {
	l, ok := last.?
	return !ok || l.denoiser != denoiser || l.frame + 1 != frame || !history_valid
}

// begin_gi_denoise makes a frame's denoise, with the resolve's outputs for it, or nil when the frame filters its light
// itself.
@(private)
begin_gi_denoise :: proc(f: ^Frame) -> ^Gi_Denoise_Frame {
	gf := f.gi
	denoiser := frame_denoiser(f, gf.settings.denoiser)
	if denoiser == {} {
		return nil
	}
	g := f.graph
	s := &f.state.gi.denoise
	// The jitter in the render's pixels, y down, as Frame.jitter moved the projection by in normalized device
	// coordinates.
	jitter := [2]f32{f.jitter.x * f32(f.size.x) * 0.5, -f.jitter.y * f32(f.size.y) * 0.5}
	last, has_last := s.last.?
	d := new_clone(
		Gi_Denoise_Frame {
			frame = f,
			denoiser = denoiser,
			signal = create_texture(
				g,
				{size = f.size, format = DENOISE_SIGNAL_FORMAT, label = "gi denoise signal"},
			),
			view_z = create_texture(
				g,
				{size = f.size, format = DENOISE_VIEW_Z_FORMAT, label = "gi denoise view z"},
			),
			guide = create_texture(
				g,
				{size = f.size, format = DENOISE_GUIDE_FORMAT, label = "gi denoise guide"},
			),
			output = create_texture(g, {size = f.size, format = GI_FORMAT, label = "gi denoised"}),
			reset = denoise_reset(s.last, denoiser, f.state.frames, gf.diffuse.valid),
			jitter = jitter,
			previous = has_last ? last.jitter : jitter,
		},
		f.renderer.platform.frame_allocator,
	)
	return d
}

// declare_denoise_writes declares the resolve's writes of the denoiser's inputs.
@(private)
declare_denoise_writes :: proc(d: ^Gi_Denoise_Frame, g: ^Graph, p: Pass) {
	write(g, p, d.signal)
	write(g, p, d.view_z)
	write(g, p, d.guide)
	write(g, p, d.output)
}

// add_gi_denoise adds the denoise after the resolve, on the compute queue, and makes its output Frame.gi_diffuse.
@(private)
add_gi_denoise :: proc(d: ^Gi_Denoise_Frame) {
	f := d.frame
	g := f.graph
	p := add_compute_pass(g, "gi denoise", run_gi_denoise, d, queue = .Compute)
	read(g, p, d.view_z)
	read(g, p, d.guide)
	read(g, p, f.velocity)
	read(g, p, d.signal)
	write(g, p, d.output)
	// NRD's own history is a result that the graph cannot see, and commit_denoise says that the pass ran.
	keep_pass(g, p)
	on_executed(g, commit_denoise, d)
	f.gi_diffuse = d.output
}

// denoise_cameras are the camera's matrices that a denoise takes, in the space relative to this frame's camera, which
// the frame's positions are in: from there to the view and from the view to clip space, this frame's and last frame's.
// Last frame's view is at the camera's motion behind this one's.
@(private)
denoise_cameras :: proc(
	f: ^Frame,
) -> (
	world_to_view, view_to_clip, previous_world_to_view, previous_view_to_clip: matrix[4, 4]f32,
) {
	rotation := linalg.matrix4_from_quaternion_f32(f.view.rotation)
	previous_rotation := linalg.matrix4_from_quaternion_f32(f.previous_rotation)
	world_to_view = linalg.matrix4_from_quaternion_f32(conj(f.view.rotation))
	view_to_clip = f.view_projection * rotation
	previous_world_to_view =
		linalg.matrix4_from_quaternion_f32(conj(f.previous_rotation)) *
		linalg.matrix4_translate_f32(f.camera_motion)
	previous_view_to_clip = f.previous_view_projection * previous_rotation
	return
}

@(private = "file")
run_gi_denoise :: proc(ctx: ^Pass_Context) {
	d := (^Gi_Denoise_Frame)(ctx.data)
	f := d.frame
	g := ctx.graph
	columns :: proc(m: matrix[4, 4]f32) -> [4][4]f32 {
		return transmute([4][4]f32)m
	}
	world_to_view, view_to_clip, previous_world_to_view, previous_view_to_clip := denoise_cameras(
		f,
	)
	gpu.cmd_denoise(
		ctx.cb,
		{
			denoiser               = d.denoiser,
			view_z                 = gpu_texture(g, d.view_z),
			normal_roughness       = gpu_texture(g, d.guide),
			motion                 = gpu_texture(g, f.velocity),
			diffuse                = gpu_texture(g, d.signal),
			diffuse_output         = gpu_texture(g, d.output),
			world_to_view          = columns(world_to_view),
			view_to_clip           = columns(view_to_clip),
			previous_world_to_view = columns(previous_world_to_view),
			previous_view_to_clip  = columns(previous_view_to_clip),
			jitter                 = d.jitter,
			previous_jitter        = d.previous,
			// The velocity is this frame's UV less last frame's.
			motion_scale           = {-1, -1},
			denoising_range        = DENOISE_RANGE,
			frame_index            = u32(f.state.frames),
			reset                  = b32(d.reset),
		},
	)
}

// commit_denoise records the denoised frame once its work has executed.
@(private = "file")
commit_denoise :: proc(data: rawptr) {
	d := (^Gi_Denoise_Frame)(data)
	f := d.frame
	f.state.gi.denoise.last = Denoised_Frame{d.denoiser, f.state.frames, d.jitter}
}
