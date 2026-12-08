package render

import "cinnabar:core/gpu"

// The compute queue's depth: a copy of the prepass's depth and stencil, which the graphics queue makes after the late
// prepass for the compute queue's passes (see docs/gpu/render-graph.md#render-graph). The world pass's depth attachment
// is in a layout that the compute queue cannot read in, so without the copy, the world pass would wait for every
// compute pass that reads the depth: the global illumination, the screen-space reflections, the ambient occlusion and
// the clouds' march. The world pass's impostors read the copy too (see forward_scene_depth).
QUEUE_DEPTH_SHADER :: #load("../content/shaders/queue_depth.hlsl.meta", string)

// The read index of the stencil's copy carries this bit, so load_stencil in the shaders reads it as a copy. Match
// STENCIL_COPY in queue_depth.hlsli.
STENCIL_COPY :: u32(0x80000000)

// Matches Queue_Depth_Push in queue_depth.hlsl.
@(private = "file")
Queue_Depth_Push :: struct {
	depth:       u32,
	stencil:     u32,
	out_depth:   u32,
	out_stencil: u32,
	size:        [2]u32,
}

#assert(size_of(Queue_Depth_Push) <= 128)

// Queue_Depth_Pass is the copy's textures, which its pass records with.
@(private = "file")
Queue_Depth_Pass :: struct {
	pipeline: gpu.Pipeline,
	depth:    Texture,
	copy:     Texture,
	stencil:  Texture,
	size:     [2]u32,
}

// add_queue_depth adds the copy of the prepass's depth and stencil, and sets Frame.queue_depth and
// Frame.queue_stencil. Without its pipeline the compute queue's passes read the depth itself. With the global
// illumination or the reflections, the depth's copy is a history, and Frame.previous_depth is last frame's, which tells
// the world pass where last frame's light no longer belongs (see light_lag.odin). Otherwise a frame whose compute queue
// reads nothing of the copy culls the pass.
@(private)
add_queue_depth :: proc(f: ^Frame) {
	r := f.renderer
	if f.depth == 0 || !pipeline_ready(r.platform, &r.queue_depth) {
		return
	}
	g := f.graph
	desc := gpu.Texture_Desc {
		size   = f.size,
		format = .R32_Float,
		label  = "queue depth",
	}
	if f.gi != nil || f.ssr != nil {
		depth := history_texture(g, desc)
		f.queue_depth = depth.current
		if depth.valid {
			f.previous_depth = depth.previous
		}
	}
	if f.queue_depth == 0 {
		f.queue_depth = create_texture(g, desc)
	}
	f.queue_stencil = create_texture(
		g,
		{size = f.size, format = .R32_Uint, label = "queue stencil"},
	)
	add_depth_copy(f, "queue depth", f.depth, f.queue_depth, f.queue_stencil, f.size)
}

// add_depth_copy adds a pass, named name, that copies a depth attachment of size and its stencil into copy, an
// R32_Float texture, and stencil, an R32_Uint one. The caller makes sure of the copy's pipeline.
@(private)
add_depth_copy :: proc(f: ^Frame, name: string, depth, copy, stencil: Texture, size: [2]u32) {
	g := f.graph
	data := new(Queue_Depth_Pass, f.renderer.platform.frame_allocator)
	data^ = {f.renderer.queue_depth.pipeline, depth, copy, stencil, size}
	p := add_compute_pass(g, name, run_queue_depth, data)
	read(g, p, depth)
	write(g, p, copy)
	write(g, p, stencil)
}

// draws_impostors is whether the frame has a bin of impostors, whose forward pass reads a copy of the depth that it
// tests against (see forward_scene_depth).
@(private)
draws_impostors :: proc(f: ^Frame) -> bool {
	sf := f.scene_frame
	if sf == nil {
		return false
	}
	for impostors in sf.bin_impostors {
		if impostors {
			return true
		}
	}
	return false
}

// forward_scene_depth is the copy of the depth that the world pass's impostors read, or 0 when the frame draws none or
// has no copy. The forward pass writes no depth of an impostor's pixel, so the device tests the quad's depth before the
// pixel shader, and the shader keeps a pixel whose surface is at the depth that the prepass left (see
// ps_impostor_forward in material_impostor.hlsli). A reflection probe's face reads a copy of its own depth.
@(private)
forward_scene_depth :: proc(f: ^Frame) -> Texture {
	return draws_impostors(f) ? f.queue_depth : 0
}

@(private = "file")
run_queue_depth :: proc(ctx: ^Pass_Context) {
	data := (^Queue_Depth_Pass)(ctx.data)
	g := ctx.graph
	depth := gpu_texture(g, data.depth)
	push := Queue_Depth_Push {
		depth       = gpu.read_index(depth),
		stencil     = gpu.stencil_index(depth),
		out_depth   = gpu.write_index(gpu_texture(g, data.copy)),
		out_stencil = gpu.write_index(gpu_texture(g, data.stencil)),
		size        = data.size,
	}
	gpu.cmd_set_pipeline(ctx.cb, data.pipeline)
	gpu.cmd_push_constants(ctx.cb, &push)
	gpu.cmd_dispatch(ctx.cb, groups(data.size, POST_GROUP_SIZE))
}

// read_queue_depth declares a compute-queue pass's read of the prepass's depth and stencil: the copy's when the frame
// has one, or the depth itself (see add_queue_depth).
@(private)
read_queue_depth :: proc(g: ^Graph, p: Pass, f: ^Frame) {
	if f.queue_depth == 0 {
		read(g, p, f.depth)
		return
	}
	read(g, p, f.queue_depth)
	read(g, p, f.queue_stencil)
}

// queue_depth_indices are a compute-queue pass's read indices of the prepass's depth and of its stencil, which
// load_stencil reads (see read_queue_depth).
@(private)
queue_depth_indices :: proc(g: ^Graph, f: ^Frame) -> (depth, stencil: u32) {
	if f.queue_depth == 0 {
		texture := gpu_texture(g, f.depth)
		return gpu.read_index(texture), gpu.stencil_index(texture)
	}
	return gpu.read_index(gpu_texture(g, f.queue_depth)),
		gpu.read_index(gpu_texture(g, f.queue_stencil)) | STENCIL_COPY
}
