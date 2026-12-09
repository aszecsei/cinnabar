// Package render is the render frontend. Its render graph culls unused passes, creates transient textures and
// records every barrier. See docs/gpu/render-graph.md#render-graph.
package render

import "base:runtime"
import "core:log"

import "cinnabar:core"
import "cinnabar:core/gpu"
import "cinnabar:core/jobs"
import "cinnabar:core/profile"

// Graph handles are valid in the graph that returned them. 0 is the nil handle.
Texture :: distinct u32
Buffer :: distinct u32
Accel :: distinct u32
Pass :: distinct u32

Texture_Use :: enum u8 {
	// Read in shaders through gpu.read_index.
	Sampled,
	// Read and written in shaders through gpu.write_index.
	Storage,
	// A color attachment of a render pass.
	Color,
	// The depth attachment of a render pass.
	Depth,
	// The destination of cmd_copy_buffer_to_texture.
	Copy_Dest,
}

Buffer_Use :: enum u8 {
	// Read in shaders through gpu.read_index.
	Read,
	// Read and written in shaders through gpu.write_index.
	Storage,
	Index,
	// Indirect arguments or a count, read by an indirect command.
	Indirect,
	// Geometry that an acceleration structure build reads.
	Build_Input,
	// The source or destination of cmd_copy_buffer.
	Copy_Source,
	Copy_Dest,
	// Written by cmd_write_accel_size.
	Accel_Size,
}

Accel_Use :: enum u8 {
	// The pass builds or updates the structure.
	Build,
	// Shaders in the pass trace against the structure.
	Read,
	// A build in the pass reads the structure: a top-level build reads its bottom-level structures.
	Build_Input,
	// cmd_write_accel_size in the pass reads the structure.
	Size_Source,
	// cmd_compact_accel in the pass reads or writes the structure.
	Compact_Source,
	Compact_Dest,
}

Pass_Kind :: enum u8 {
	Render,
	Compute,
	// A pass that dispatches rays with a ray tracing pipeline.
	Ray_Tracing,
}

// A pass can be split into at most this many pieces.
MAX_PASS_PIECES :: 64

// Pass_Context is what a Pass_Proc records with. A pass split into pieces runs its Pass_Proc once per piece, with
// piece from 0 to piece_count - 1. Each piece records into its own command buffer and draws its share of the work.
Pass_Context :: struct {
	graph:       ^Graph,
	cb:          ^gpu.Command_Buffer,
	data:        rawptr,
	piece:       int,
	piece_count: int,
}

// Pass_Proc records a pass's commands. For a render pass, the graph records Begin_Pass before it and End_Pass after it.
// Each pass, and each piece of a split pass, records on its own job in parallel with the others. It may read the
// graph and its data, and use context.temp_allocator, but it must not write shared state without synchronization.
// Each piece of a render pass starts with nothing bound, so it binds its own pipeline and constants.
Pass_Proc :: #type proc(ctx: ^Pass_Context)

// Commit_Proc changes state that lasts across frames to say that the frame's GPU work ran (see on_executed).
Commit_Proc :: #type proc(data: rawptr)

@(private)
Commit :: struct {
	commit: Commit_Proc,
	data:   rawptr,
}

// Graph holds one frame's passes and resources in frame memory. Declare the passes in execution order, then call execute.
Graph :: struct {
	platform:   ^core.Platform_API,
	cache:      ^Texture_Cache,
	allocator:  runtime.Allocator,
	textures:   [dynamic]Texture_Node,
	buffers:    [dynamic]Buffer_Node,
	passes:     [dynamic]Pass_Node,
	commits:    [dynamic]Commit,
	// The histories of the view that the graph draws (see history_texture).
	histories:  ^History_Set,
	// A graph after the first of its frame (see begin_extra).
	extra:      bool,
	// What the transient textures took, once record has created them.
	transients: Transient_Stats,
}

// Transient_Stats is what a graph's transient textures took: the graph textures that a live pass uses and their size if
// each took a texture of its own, and the textures that they share, which the cache holds (see create_transients).
Transient_Stats :: struct {
	textures:    int,
	bytes:       int,
	taken:       int,
	taken_bytes: int,
}

// State is what a resource's last uses did. Buffers have no layout, so theirs stays Undefined.
@(private)
State :: struct {
	sync:   gpu.Syncs,
	access: gpu.Accesses,
	layout: gpu.Texture_Layout,
}

@(private)
Texture_Node :: struct {
	// A transient texture's usage is the union of its uses in live passes.
	desc:       gpu.Texture_Desc,
	texture:    gpu.Texture,
	imported:   bool,
	// The layout an imported texture has between frames.
	resting:    gpu.Texture_Layout,
	sharing:    Sharing,
	// A pass read it beside a read on the other queue, without a wait (see share), so its uses are not in one order.
	concurrent: bool,
	// Culling: a later live pass reads the contents.
	needed:     bool,
	used:       bool,
	// The transient texture whose texture this one takes after it on the same queue, whose state it starts from, or 0
	// (see create_transients).
	follows:    Texture,
}

// Acceleration structures share the buffer nodes: accel selects the barrier type, and buffer holds the handle.
@(private)
Buffer_Node :: struct {
	buffer:  gpu.Buffer,
	accel:   bool,
	sharing: Sharing,
	needed:  bool,
}

// Sharing is what the live passes so far did with a resource on the two queues, for its waits and its barriers. A
// queue sees the contents when it changed them last, or waited for the queue that did: the fence completes that
// queue's work so far and makes it visible. The queues share a texture's layout, and each keeps the accesses since its
// own last barrier, which only its own barriers wait for. A frame starts after the last one's work on both queues, so
// at the start both see the contents.
@(private)
Sharing :: struct {
	// A texture's layout. A buffer's stays Undefined.
	layout:  gpu.Texture_Layout,
	// The queue that changed the contents or the layout last, and the queues that do not see that change.
	changer: gpu.Queue,
	unseen:  gpu.Queues,
	// The queues that read the resource since the last change, and whose reads no wait has ordered.
	readers: gpu.Queues,
	// Each queue's accesses since its own last barrier.
	states:  [gpu.Queue]State,
	// The index of the last live pass that used it, once touched.
	last:    int,
	touched: bool,
}

@(private)
Use :: struct {
	index:  u32,
	buffer: bool,
	state:  State,
	// The pass reads the contents that earlier passes left.
	reads:  bool,
	writes: bool,
}

@(private)
Pass_Node :: struct {
	name:           string,
	kind:           Pass_Kind,
	queue:          gpu.Queue,
	// The queues whose earlier work this pass uses resources from.
	wait_for:       gpu.Queues,
	execute:        Pass_Proc,
	data:           rawptr,
	color_count:    int,
	colors:         [gpu.MAX_COLOR_ATTACHMENTS]gpu.Color_Attachment,
	color_textures: [gpu.MAX_COLOR_ATTACHMENTS]Texture,
	depth:          gpu.Depth_Attachment,
	depth_texture:  Texture,
	// What a render pass with no attachments rasterizes in (see rasterize_size).
	size:           [2]u32,
	// A render pass's shaders write storage resources.
	storage_writes: bool,
	uses:           [dynamic]Use,
	keep:           bool,
	live:           bool,
	piece_count:    int,
	// Computed in order before the passes record. The first piece records barriers, and the last piece records after
	// once the pass's work is recorded: the layout changes that a later pass on the compute queue cannot make.
	barriers:       Barriers,
	after:          [dynamic]gpu.Texture_Barrier,
	cbs:            []gpu.Command_Buffer,
	graph:          ^Graph,
}

@(private)
Piece :: struct {
	pass:  ^Pass_Node,
	index: int,
}

@(private)
Barriers :: struct {
	buffers:  [dynamic]gpu.Buffer_Barrier,
	textures: [dynamic]gpu.Texture_Barrier,
	accels:   [dynamic]gpu.Accel_Barrier,
}

// begin starts the frame's graph, and with it the cache's frame. Build one graph per frame for each cache. histories is
// the set of history textures that the graph's view keeps (see View_State); nil takes the cache's own.
begin :: proc(
	platform: ^core.Platform_API,
	cache: ^Texture_Cache,
	histories: ^History_Set = nil,
) -> Graph {
	cache_begin_frame(cache, platform)
	return new_graph(platform, cache, histories)
}

// begin_extra starts the graph of another view of the frame that the last begin started (see
// docs/rendering/frame.md#views): it does not start a cache frame, so the histories of every view of the frame are valid
// by the same count. Its textures are its own, since the cache gives no texture twice in a frame, and its first
// submission on each queue waits for the earlier work of the other, which the views before it did.
begin_extra :: proc(
	platform: ^core.Platform_API,
	cache: ^Texture_Cache,
	histories: ^History_Set = nil,
) -> Graph {
	g := new_graph(platform, cache, histories)
	g.extra = true
	return g
}

@(private = "file")
new_graph :: proc(
	platform: ^core.Platform_API,
	cache: ^Texture_Cache,
	histories: ^History_Set,
) -> Graph {
	allocator := platform.frame_allocator
	set := histories != nil ? histories : &cache.histories
	history_set_trim(cache, set, platform)
	return {
		platform = platform,
		cache = cache,
		histories = set,
		allocator = allocator,
		textures = make([dynamic]Texture_Node, allocator),
		buffers = make([dynamic]Buffer_Node, allocator),
		passes = make([dynamic]Pass_Node, allocator),
		commits = make([dynamic]Commit, allocator),
	}
}

// on_executed adds a commit, which execute runs after it submits the whole frame, in the order they were added. State
// that the frame's GPU work makes, such as a built structure or a baked table, changes in a commit, never while the
// passes are declared or recorded: a frame that fails runs no commit, so the next frame does the work again (see
// docs/gpu/render-graph.md#commits). data must live until execute returns, as frame memory does.
on_executed :: proc(g: ^Graph, commit: Commit_Proc, data: rawptr) {
	append(&g.commits, Commit{commit, data})
}

// import_texture adds a texture that outlives the frame. Between frames, the texture is in the layout of
// its resting use. The graph returns it to that layout at the end of the frame. The frame target rests as Color. With
// discard, the frame does not need the texture's contents, and it may be in any layout: its first barrier discards
// them, as for a texture that is new or that rests in another layout.
import_texture :: proc(
	g: ^Graph,
	texture: gpu.Texture,
	resting: Texture_Use,
	discard := false,
) -> Texture {
	layout := texture_state(resting, .Render).layout
	start := discard ? gpu.Texture_Layout.Undefined : layout
	for node, i in g.textures {
		if node.imported && node.texture == texture {
			assert(
				node.resting == layout,
				"render: a texture is imported twice with different resting uses",
			)
			assert(
				node.sharing.layout == start,
				"render: a texture is imported twice, with discard and without",
			)
			return Texture(i + 1)
		}
	}
	append(
		&g.textures,
		Texture_Node {
			texture = texture,
			imported = true,
			resting = layout,
			sharing = {
				layout = start,
				states = {.Graphics = {layout = start}, .Compute = {layout = start}},
			},
			needed = true,
		},
	)
	return Texture(len(g.textures))
}

// import_buffer adds a buffer that outlives the frame.
import_buffer :: proc(g: ^Graph, buffer: gpu.Buffer) -> Buffer {
	for node, i in g.buffers {
		if !node.accel && node.buffer == buffer {
			return Buffer(i + 1)
		}
	}
	append(&g.buffers, Buffer_Node{buffer = buffer, needed = true})
	return Buffer(len(g.buffers))
}

// import_accel adds an acceleration structure. Acceleration structures are always imported.
import_accel :: proc(g: ^Graph, accel: gpu.Accel_Struct) -> Accel {
	for node, i in g.buffers {
		if node.accel && node.buffer == gpu.Buffer(accel) {
			return Accel(i + 1)
		}
	}
	append(&g.buffers, Buffer_Node{buffer = gpu.Buffer(accel), accel = true, needed = true})
	return Accel(len(g.buffers))
}

// History is a history texture in one frame (see history_texture): current, which a pass writes this frame, and
// previous, which holds what current held in the last frame. previous holds nothing when valid is false.
History :: struct {
	current:  Texture,
	previous: Texture,
	valid:    bool,
}

// history_texture adds a pair of textures that the graph's cache keeps between frames and swaps every frame, as
// temporal passes need (see docs/gpu/render-graph.md#render-graph). A pass writes current in shaders, and the pass
// after it may read it; the next frame's previous is this frame's current. desc.usage gets Sampled and Storage. Both
// rest in the sampled layout, so the next frame reads previous on either queue with no barrier. previous is not valid
// in the first frame, after a frame that did not use the history or did not execute, or when desc changes, as when the
// view's size does, and then the frame discards both textures' contents. Each label is one history, used at most once a
// frame. It returns the zero History when the cache has no room or the backend cannot create the textures. The history
// is the graph's view's, so two views of a frame keep one each.
history_texture :: proc(g: ^Graph, desc: gpu.Texture_Desc) -> History {
	current, previous, valid, ok := cache_history(g.cache, g.histories, g.platform, desc)
	if !ok {
		return {}
	}
	return {
		current = import_texture(g, current, .Sampled, discard = !valid),
		previous = import_texture(g, previous, .Sampled, discard = !valid),
		valid = valid,
	}
}

// create_texture adds a transient texture. Its contents are undefined until a pass writes them.
// The graph adds the usages that the passes need to desc.usage.
create_texture :: proc(g: ^Graph, desc: gpu.Texture_Desc) -> Texture {
	append(&g.textures, Texture_Node{desc = desc})
	return Texture(len(g.textures))
}

// pieces splits a large pass across jobs. The pieces of a render pass are one render pass on the GPU: the first
// piece loads or clears the attachments, and the last one stores them (see docs/gpu/command-buffers.md#split-passes).
add_render_pass :: proc(
	g: ^Graph,
	name: string,
	execute: Pass_Proc,
	data: rawptr = nil,
	pieces := 1,
) -> Pass {
	return add_pass(g, name, .Render, execute, data, pieces, .Graphics)
}

// A compute pass on the Compute queue runs alongside graphics work (async compute). The graph orders it against
// the graphics passes that share its resources (see docs/gpu/queues-streaming-readback.md#queues).
add_compute_pass :: proc(
	g: ^Graph,
	name: string,
	execute: Pass_Proc,
	data: rawptr = nil,
	pieces := 1,
	queue := gpu.Queue.Graphics,
) -> Pass {
	return add_pass(g, name, .Compute, execute, data, pieces, queue)
}

// add_ray_tracing_pass adds a pass that dispatches rays. Its shader accesses synchronize with the ray tracing stage.
add_ray_tracing_pass :: proc(
	g: ^Graph,
	name: string,
	execute: Pass_Proc,
	data: rawptr = nil,
	queue := gpu.Queue.Graphics,
) -> Pass {
	return add_pass(g, name, .Ray_Tracing, execute, data, 1, queue)
}

// keep_pass stops the graph from culling a pass whose results it cannot see, for example a readback.
keep_pass :: proc(g: ^Graph, pass: Pass) {
	g.passes[pass - 1].keep = true
}

color :: proc(
	g: ^Graph,
	pass: Pass,
	texture: Texture,
	load: gpu.Load_Op,
	clear: [4]f32 = {},
	store := gpu.Store_Op.Store,
) {
	p := &g.passes[pass - 1]
	assert(p.kind == .Render, "render: color attachments need a render pass")
	assert(p.color_count < gpu.MAX_COLOR_ATTACHMENTS, "render: too many color attachments")
	use_texture(g, pass, texture, .Color, reads = load == .Load)
	p.colors[p.color_count] = {
		load  = load,
		store = store,
		clear = clear,
	}
	p.color_textures[p.color_count] = texture
	p.color_count += 1
}

// depth declares the pass's depth attachment. The clear is 0, the far end of reversed depth (see view_projection).
depth :: proc(
	g: ^Graph,
	pass: Pass,
	texture: Texture,
	load: gpu.Load_Op,
	clear: f32 = 0,
	store := gpu.Store_Op.Store,
) {
	p := &g.passes[pass - 1]
	assert(p.kind == .Render, "render: a depth attachment needs a render pass")
	assert(p.depth_texture == 0, "render: a pass has one depth attachment")
	use_texture(g, pass, texture, .Depth, reads = load == .Load)
	p.depth = {
		load  = load,
		store = store,
		clear = clear,
	}
	p.depth_texture = texture
}

// rasterize_size gives a render pass with no attachments the size that it rasterizes in. Its storage writes are its
// output.
rasterize_size :: proc(g: ^Graph, pass: Pass, size: [2]u32) {
	p := &g.passes[pass - 1]
	assert(p.kind == .Render, "render: a size needs a render pass")
	p.size = size
}

// read declares that the pass reads a resource in shaders.
read :: proc {
	read_texture,
	read_buffer,
}

// write declares that the pass writes a resource in shaders. It may also read it.
write :: proc {
	write_texture,
	write_buffer,
}

read_texture :: proc(g: ^Graph, pass: Pass, texture: Texture) {
	use_texture(g, pass, texture, .Sampled, reads = true)
}

write_texture :: proc(g: ^Graph, pass: Pass, texture: Texture) {
	use_texture(g, pass, texture, .Storage, reads = true)
	g.passes[pass - 1].storage_writes = true
}

read_buffer :: proc(g: ^Graph, pass: Pass, buffer: Buffer) {
	use_buffer(g, pass, buffer, .Read)
}

write_buffer :: proc(g: ^Graph, pass: Pass, buffer: Buffer) {
	use_buffer(g, pass, buffer, .Storage)
	g.passes[pass - 1].storage_writes = true
}

index_buffer :: proc(g: ^Graph, pass: Pass, buffer: Buffer) {
	assert(g.passes[pass - 1].kind == .Render, "render: index buffers need a render pass")
	use_buffer(g, pass, buffer, .Index)
}

// indirect_buffer declares that the pass reads indirect arguments or a count from a buffer.
indirect_buffer :: proc(g: ^Graph, pass: Pass, buffer: Buffer) {
	use_buffer(g, pass, buffer, .Indirect)
}

// build_accel declares that the pass builds or updates an acceleration structure.
build_accel :: proc(g: ^Graph, pass: Pass, accel: Accel) {
	use_accel(g, pass, accel, .Build)
}

// read_accel declares that shaders in the pass trace rays against an acceleration structure.
read_accel :: proc(g: ^Graph, pass: Pass, accel: Accel) {
	use_accel(g, pass, accel, .Read)
}

// build_input declares that a build in the pass reads a geometry buffer or a bottom-level structure.
build_input :: proc {
	build_input_buffer,
	build_input_accel,
}

// copy_source and copy_dest declare that the pass copies from or to a buffer with cmd_copy_buffer.
copy_source :: proc(g: ^Graph, pass: Pass, buffer: Buffer) {
	use_buffer(g, pass, buffer, .Copy_Source)
}

copy_dest :: proc {
	copy_dest_buffer,
	copy_dest_texture,
}

copy_dest_buffer :: proc(g: ^Graph, pass: Pass, buffer: Buffer) {
	use_buffer(g, pass, buffer, .Copy_Dest)
}

// copy_dest_texture declares that the pass copies into a texture with cmd_copy_buffer_to_texture, outside a render
// pass and on the graphics queue. The copy writes a region, so the rest of the texture keeps its contents, and the
// pass reads what earlier passes left.
copy_dest_texture :: proc(g: ^Graph, pass: Pass, texture: Texture) {
	p := &g.passes[pass - 1]
	assert(p.kind != .Render, "render: copies occur outside render passes")
	use_texture(g, pass, texture, .Copy_Dest, reads = true)
}

// accel_size_source declares that the pass writes an acceleration structure's compacted size with
// cmd_write_accel_size, and accel_size_dest the buffer that it writes the size into.
accel_size_source :: proc(g: ^Graph, pass: Pass, accel: Accel) {
	use_accel(g, pass, accel, .Size_Source)
}

accel_size_dest :: proc(g: ^Graph, pass: Pass, buffer: Buffer) {
	use_buffer(g, pass, buffer, .Accel_Size)
}

// compact_source and compact_dest declare that the pass copies a structure into its compaction's destination with
// cmd_compact_accel.
compact_source :: proc(g: ^Graph, pass: Pass, accel: Accel) {
	use_accel(g, pass, accel, .Compact_Source)
}

compact_dest :: proc(g: ^Graph, pass: Pass, accel: Accel) {
	use_accel(g, pass, accel, .Compact_Dest)
}

build_input_buffer :: proc(g: ^Graph, pass: Pass, buffer: Buffer) {
	use_buffer(g, pass, buffer, .Build_Input)
}

build_input_accel :: proc(g: ^Graph, pass: Pass, accel: Accel) {
	use_accel(g, pass, accel, .Build_Input)
}

// gpu_texture returns the texture behind a graph texture. Use it in a Pass_Proc: transient textures exist
// only after the graph starts recording.
gpu_texture :: proc(g: ^Graph, texture: Texture) -> gpu.Texture {
	return g.textures[texture - 1].texture
}

gpu_buffer :: proc(g: ^Graph, buffer: Buffer) -> gpu.Buffer {
	return g.buffers[buffer - 1].buffer
}

gpu_accel :: proc(g: ^Graph, accel: Accel) -> gpu.Accel_Struct {
	return gpu.Accel_Struct(g.buffers[accel - 1].buffer)
}

// Submission is one gpu_submit call: the command buffers of consecutive live passes on one queue.
Submission :: struct {
	buffers:  [dynamic]gpu.Command_Buffer,
	queue:    gpu.Queue,
	wait_for: gpu.Queues,
}

// execute records the graph and submits it, then runs the commits (see on_executed) and marks the histories this frame
// used as written. It returns false if recording or a submission failed, and then commits nothing, even when earlier
// submissions went to the GPU. Call it from the game's frame code or from a job: it waits for the recording jobs. It
// marks only the histories of the graph's own view, so a view that did not execute leaves its histories unwritten.
execute :: proc(g: ^Graph) -> bool {
	submissions := record(g) or_return
	profile.scope_text(&g.platform.profile, "Submit", .Render)
	started: gpu.Queues
	for s in submissions {
		wait_for := s.wait_for
		if g.extra && s.queue not_in started {
			wait_for += {.Graphics, .Compute}
		}
		started += {s.queue}
		g.platform.gpu_submit(s.buffers[:], s.queue, wait_for) or_return
	}
	for c in g.commits {
		c.commit(c.data)
	}
	cache_commit_frame(g.cache, g.histories)
	return true
}

// record culls passes that do not contribute to an imported resource, creates the transient textures and computes
// the barriers and queue waits in pass order. Then it records each live pass, with its barriers, into its own command
// buffer on a job, and groups consecutive passes on one queue into a submission. A last command buffer returns
// imported textures to their resting layouts.
record :: proc(g: ^Graph) -> (submissions: []Submission, ok: bool) {
	p := &g.platform.profile
	profile.begin(p, profile.name(p, "Compile graph", .Render))
	cull(g)
	order_queues(g)
	ok = create_transients(g) && compute_barriers(g)
	profile.end(p)
	if !ok {
		return
	}
	profile.scope_text(p, "Record passes", .Render)

	live := make([dynamic]^Pass_Node, g.allocator)
	pieces := make([dynamic]Piece, g.allocator)
	for &pass in g.passes {
		if !pass.live {
			continue
		}
		append(&live, &pass)
		pass.graph = g
		pass.cbs = make([]gpu.Command_Buffer, pass.piece_count, g.allocator)
		for i in 0 ..< pass.piece_count {
			append(&pieces, Piece{&pass, i})
		}
	}
	pass_jobs := make([]jobs.Job, len(pieces), g.allocator)
	for &piece, i in pieces {
		pass_jobs[i] = {record_piece, &piece}
	}
	counter: jobs.Counter
	g.platform.jobs_run(pass_jobs, &counter)

	// The next frame starts after this one ends, so only the layout has to change. The change is a use on the graphics
	// queue, which waits for the compute queue's reads and changes as any use does.
	final := gpu.command_buffer(g.allocator)
	final_wait: gpu.Queues
	textures := make([dynamic]gpu.Texture_Barrier, g.allocator)
	for &node in g.textures {
		s := &node.sharing
		if node.imported && s.layout != node.resting {
			step := share(s, .Graphics, node.resting, false)
			final_wait += step.waits
			own := &s.states[.Graphics]
			if step.fenced {
				own^ = {
					layout = step.found,
				}
			}
			append(
				&textures,
				gpu.Texture_Barrier {
					texture = node.texture,
					sync_before = own.sync,
					access_before = own.access,
					layout_before = own.layout,
					layout_after = node.resting,
				},
			)
		}
	}
	gpu.cmd_barriers(&final, nil, textures[:])

	g.platform.jobs_wait(&counter)
	result := make([dynamic]Submission, g.allocator)
	for pass in live {
		add_to_submission(g, &result, pass.cbs, pass.queue, pass.wait_for)
	}
	if len(textures) > 0 {
		add_to_submission(g, &result, {final}, .Graphics, final_wait)
	}
	return result[:], true
}

// add_to_submission appends command buffers to the last submission if it is on the same queue and waits for nothing
// more, and starts a new one otherwise. The waits of a submission apply at its start, so a pass that adds one starts
// its own, and the passes before it do not wait.
@(private = "file")
add_to_submission :: proc(
	g: ^Graph,
	submissions: ^[dynamic]Submission,
	buffers: []gpu.Command_Buffer,
	queue: gpu.Queue,
	wait_for: gpu.Queues,
) {
	n := len(submissions)
	if n == 0 ||
	   submissions[n - 1].queue != queue ||
	   wait_for - submissions[n - 1].wait_for != {} {
		append(
			submissions,
			Submission{buffers = make([dynamic]gpu.Command_Buffer, g.allocator), queue = queue},
		)
		n += 1
	}
	last := &submissions[n - 1]
	append(&last.buffers, ..buffers)
	last.wait_for += wait_for
}

// compute_barriers walks the live passes in order and gives each pass the barriers before it.
@(private = "file")
compute_barriers :: proc(g: ^Graph) -> bool {
	for &pass, pass_index in g.passes {
		if !pass.live {
			continue
		}
		pass.barriers = {
			make([dynamic]gpu.Buffer_Barrier, g.allocator),
			make([dynamic]gpu.Texture_Barrier, g.allocator),
			make([dynamic]gpu.Accel_Barrier, g.allocator),
		}
		for use in pass.uses {
			if use.buffer {
				node := &g.buffers[use.index]
				own := shared_use(&pass, pass_index, &node.sharing, use)
				if before, needed := transition(own, use.state); needed {
					if node.accel {
						barrier := gpu.Accel_Barrier {
							gpu.Accel_Struct(node.buffer),
							before.sync,
							use.state.sync,
							before.access,
							use.state.access,
						}
						append(&pass.barriers.accels, barrier)
					} else {
						append(
							&pass.barriers.buffers,
							gpu.Buffer_Barrier {
								node.buffer,
								before.sync,
								use.state.sync,
								before.access,
								use.state.access,
							},
						)
					}
				}
				continue
			}
			node := &g.textures[use.index]
			if !node.sharing.touched && !node.imported {
				if use.state.layout == .Shader_Resource {
					log.errorf(
						"render: pass %q samples texture %q before a pass writes it",
						pass.name,
						node.desc.label,
					)
					return false
				}
				// A texture that takes another's texture on the same queue starts where that one's last use left it,
				// so its first use, a write, waits for that one's accesses.
				if node.follows != 0 {
					node.sharing = g.textures[node.follows - 1].sharing
				}
			}
			s := &node.sharing
			if graphics_changes(s, pass.queue, use.state.layout, use.writes) {
				// The texture's last pass, on the graphics queue, changes the layout after its work (see share), and
				// the wait for that queue orders the change. After a read, the graphics queue's later reads in the new
				// layout wait for nothing and need no barrier (see transition), in the shaders of any kind of pass,
				// so the change holds back all of its later work. After a write, they wait for the compute queue. The
				// graphics queue has not accessed the texture since.
				last := &g.passes[s.last]
				if last.after == nil {
					last.after = make([dynamic]gpu.Texture_Barrier, g.allocator)
				}
				before := s.states[.Graphics]
				append(
					&last.after,
					gpu.Texture_Barrier {
						node.texture,
						before.sync,
						use.writes ? use.state.sync : {.All},
						before.access,
						use.state.access,
						before.layout,
						use.state.layout,
					},
				)
				s.states[.Graphics] = {
					layout = use.state.layout,
				}
			}
			own := shared_use(&pass, pass_index, s, use)
			if before, needed := transition(own, use.state); needed {
				append(
					&pass.barriers.textures,
					gpu.Texture_Barrier {
						node.texture,
						before.sync,
						use.state.sync,
						before.access,
						use.state.access,
						before.layout,
						use.state.layout,
					},
				)
			}
		}
	}
	return true
}

// record_piece records one piece of a pass. Only the first piece of a render pass loads or clears the attachments,
// and only the last one stores them. Commands between suspended and resumed pieces are not allowed, so a split
// render pass has its debug marker inside each piece. The markers are timed, so the profiler has each pass's GPU time.
// compute_layout is whether a compute-queue barrier may change a texture from or to a layout.
@(private = "file")
compute_layout :: proc(layout: gpu.Texture_Layout) -> bool {
	return layout == .Undefined || layout == .Shader_Resource || layout == .Unordered_Access
}

// Share_Step is what a use of a resource needs from the other queue (see share).
@(private = "file")
Share_Step :: struct {
	// The queues that the use waits for.
	waits:      gpu.Queues,
	// The use waits for the last change, whose fence leaves its queue's own accesses only the layout.
	fenced:     bool,
	// The layout that the use finds.
	found:      gpu.Texture_Layout,
	// The use reads beside reads on the other queue, which no wait orders.
	concurrent: bool,
}

// graphics_changes is whether the graphics queue changes a texture's layout for a use on the compute queue, after the
// texture's last pass, which is on the graphics queue: when the compute queue cannot leave the layout, as after a
// render pass, or when the use reads in a new layout what the graphics queue changed last and the compute queue has
// not used since. The use waits for the graphics queue's change either way. In the second case, the graphics queue's
// later reads in that layout then wait for nothing, where they would wait for the compute queue if it changed it.
@(private = "file")
graphics_changes :: proc(
	s: ^Sharing,
	queue: gpu.Queue,
	layout: gpu.Texture_Layout,
	writes: bool,
) -> bool {
	if !s.touched || queue != .Compute || layout == s.layout {
		return false
	}
	return(
		!compute_layout(s.layout) ||
		(!writes && s.changer == .Graphics && .Compute not_in s.readers) \
	)
}

// share moves a resource's sharing past a use on a queue, and gives what the use waits for. A use that changes the
// contents or the layout waits for the other queue's reads since the last change, and for the last change. A read in
// the same layout waits only for the last change, once, so reads on the two queues run side by side. A wait covers the
// other queue's work so far, its reads too. Before some uses on the compute queue, the graphics queue's last pass that
// used the texture changes its layout after its own work (see graphics_changes and compute_barriers): a change on the
// graphics queue, which the use waits for.
@(private)
share :: proc(
	s: ^Sharing,
	queue: gpu.Queue,
	layout: gpu.Texture_Layout,
	writes: bool,
) -> (
	step: Share_Step,
) {
	both := gpu.Queues{.Graphics, .Compute}
	if graphics_changes(s, queue, layout, writes) {
		s.layout, s.changer, s.unseen, s.readers = layout, .Graphics, {.Compute}, {}
	}
	step.found = s.layout
	step.fenced = queue in s.unseen
	if step.fenced {
		step.waits = {s.changer}
		s.readers -= step.waits
	}
	if writes || layout != s.layout {
		step.waits += s.readers - {queue}
		s.layout, s.changer, s.unseen, s.readers = layout, queue, both - {queue}, {}
	} else {
		step.concurrent = s.readers - {queue} != {}
		s.unseen -= {queue}
		s.readers += {queue}
	}
	s.touched = true
	return
}

// shared_use moves a resource's sharing past a pass's use (see share), and gives the state of the pass's queue for
// the use's barrier. order_queues gave the pass its waits with the same steps. After a wait for the last change, the
// other queue's accesses are complete and visible, and the queue's own earlier accesses came before that change, which
// waited for them, so only the layout is left.
@(private = "file")
shared_use :: proc(pass: ^Pass_Node, pass_index: int, s: ^Sharing, use: Use) -> ^State {
	step := share(s, pass.queue, use.state.layout, use.writes)
	assert(
		step.waits <= pass.wait_for,
		"render: a pass uses a resource from the other queue without a wait",
	)
	own := &s.states[pass.queue]
	if step.fenced {
		own^ = {
			layout = step.found,
		}
	}
	s.last = pass_index
	return own
}

@(private = "file")
record_piece :: proc(data: rawptr) {
	piece := (^Piece)(data)
	pass, i := piece.pass, piece.index
	g := pass.graph
	profile.scope(
		&g.platform.profile,
		profile.name(&g.platform.profile, pass.name, .Render),
		u16(i),
	)
	last := pass.piece_count - 1
	split_render := pass.kind == .Render && pass.piece_count > 1
	pass.cbs[i] = gpu.command_buffer(g.allocator)
	cb := &pass.cbs[i]
	if i == 0 {
		gpu.cmd_barriers(
			cb,
			pass.barriers.buffers[:],
			pass.barriers.textures[:],
			pass.barriers.accels[:],
		)
	}
	if !split_render {
		gpu.cmd_begin_marker(cb, pass.name, timed = true)
	}
	if pass.kind == .Render {
		colors := pass.colors
		depth := pass.depth
		flags: gpu.Pass_Flags
		if i > 0 {
			flags += {.Resuming}
			for &color in colors {
				color.load = .Load
			}
			depth.load = .Load
		}
		if i < last {
			flags += {.Suspending}
			for &color in colors {
				color.store = .Store
			}
			depth.store = .Store
		}
		if pass.storage_writes {
			flags += {.Storage_Writes}
		}
		for c in 0 ..< pass.color_count {
			colors[c].texture = gpu_texture(g, pass.color_textures[c])
		}
		if pass.depth_texture != 0 {
			depth.texture = gpu_texture(g, pass.depth_texture)
		}
		gpu.cmd_begin_pass(cb, colors[:pass.color_count], depth, flags, pass.size)
		if split_render {
			gpu.cmd_begin_marker(cb, pass.name, timed = true)
		}
	}
	ctx := Pass_Context{g, cb, pass.data, i, pass.piece_count}
	pass.execute(&ctx)
	if pass.kind == .Render {
		if split_render {
			gpu.cmd_end_marker(cb)
		}
		gpu.cmd_end_pass(cb)
	}
	if !split_render {
		gpu.cmd_end_marker(cb)
	}
	if i == last && len(pass.after) > 0 {
		gpu.cmd_barriers(cb, nil, pass.after[:])
	}
}

@(private = "file")
add_pass :: proc(
	g: ^Graph,
	name: string,
	kind: Pass_Kind,
	execute: Pass_Proc,
	data: rawptr,
	pieces: int,
	queue: gpu.Queue,
) -> Pass {
	assert(
		pieces >= 1 && pieces <= MAX_PASS_PIECES,
		"render: a pass has 1 to MAX_PASS_PIECES pieces",
	)
	append(
		&g.passes,
		Pass_Node {
			name = name,
			kind = kind,
			queue = queue,
			execute = execute,
			data = data,
			piece_count = pieces,
			uses = make([dynamic]Use, g.allocator),
		},
	)
	return Pass(len(g.passes))
}

@(private = "file")
use_texture :: proc(g: ^Graph, pass: Pass, texture: Texture, use: Texture_Use, reads: bool) {
	p := &g.passes[pass - 1]
	add_use(p, {index = u32(texture - 1), state = texture_state(use, p.kind), reads = reads})
}

@(private = "file")
use_accel :: proc(g: ^Graph, pass: Pass, accel: Accel, use: Accel_Use) {
	p := &g.passes[pass - 1]
	assert(
		p.kind != .Render,
		"render: acceleration structures are built and traced outside render passes",
	)
	add_use(
		p,
		{
			index = u32(accel - 1),
			buffer = true,
			state = accel_state(use, p.kind),
			reads = use != .Build && use != .Compact_Dest,
		},
	)
}

@(private = "file")
use_buffer :: proc(g: ^Graph, pass: Pass, buffer: Buffer, use: Buffer_Use) {
	p := &g.passes[pass - 1]
	assert(
		p.kind != .Render || (use != .Copy_Source && use != .Copy_Dest),
		"render: copies occur outside render passes",
	)
	// A copy destination is written without being read, so earlier writers are not needed for it.
	add_use(
		p,
		{
			index = u32(buffer - 1),
			buffer = true,
			state = buffer_state(use, p.kind),
			reads = use != .Copy_Dest,
		},
	)
}

// add_use merges two reads of a resource in one pass. Any other second use of the resource is an error.
@(private = "file")
add_use :: proc(pass: ^Pass_Node, use: Use) {
	use := use
	use.writes = use.state.access & gpu.WRITE_ACCESSES != {}
	for &u in pass.uses {
		if u.index != use.index || u.buffer != use.buffer {
			continue
		}
		if u.writes || use.writes || u.state.layout != use.state.layout {
			log.panicf("render: pass %q uses a resource in two conflicting ways", pass.name)
		}
		u.state.sync += use.state.sync
		u.state.access += use.state.access
		return
	}
	append(&pass.uses, use)
}

@(private = "file")
shading_sync :: proc(kind: Pass_Kind) -> gpu.Syncs {
	switch kind {
	case .Render:
		return {.Vertex_Shading, .Pixel_Shading}
	case .Compute:
		return {.Compute_Shading}
	case .Ray_Tracing:
		return {.Ray_Tracing}
	}
	return {}
}

@(private = "file")
accel_state :: proc(use: Accel_Use, kind: Pass_Kind) -> State {
	switch use {
	case .Build:
		return {sync = {.Build_Accel}, access = {.Accel_Write}}
	case .Read:
		return {sync = shading_sync(kind), access = {.Accel_Read}}
	case .Build_Input:
		return {sync = {.Build_Accel}, access = {.Accel_Read}}
	case .Size_Source:
		return {sync = {.Accel_Info}, access = {.Accel_Read}}
	case .Compact_Source:
		return {sync = {.Copy_Accel}, access = {.Accel_Read}}
	case .Compact_Dest:
		return {sync = {.Copy_Accel}, access = {.Accel_Write}}
	}
	return {}
}

@(private = "file")
texture_state :: proc(use: Texture_Use, kind: Pass_Kind) -> State {
	switch use {
	case .Sampled:
		return {shading_sync(kind), {.Shader_Resource}, .Shader_Resource}
	case .Storage:
		return {shading_sync(kind), {.Unordered_Access}, .Unordered_Access}
	case .Color:
		return {{.Render_Target}, {.Render_Target}, .Render_Target}
	case .Depth:
		return {{.Depth_Stencil}, {.Depth_Stencil_Write}, .Depth_Stencil_Write}
	case .Copy_Dest:
		return {{.Copy}, {.Copy_Dest}, .Copy_Dest}
	}
	return {}
}

@(private = "file")
buffer_state :: proc(use: Buffer_Use, kind: Pass_Kind) -> State {
	switch use {
	case .Read:
		return {sync = shading_sync(kind), access = {.Shader_Resource}}
	case .Storage:
		return {sync = shading_sync(kind), access = {.Unordered_Access}}
	case .Index:
		return {sync = {.Index_Input}, access = {.Index_Buffer}}
	case .Indirect:
		return {sync = {.Execute_Indirect}, access = {.Indirect_Argument}}
	case .Build_Input:
		return {sync = {.Build_Accel}, access = {.Shader_Resource}}
	case .Copy_Source:
		return {sync = {.Copy}, access = {.Copy_Source}}
	case .Copy_Dest:
		return {sync = {.Copy}, access = {.Copy_Dest}}
	case .Accel_Size:
		return {sync = {.Accel_Info}, access = {.Unordered_Access}}
	}
	return {}
}

// transition moves a resource to its next use. A use needs a barrier when it changes the layout, when it follows
// a write, or when it writes after any access. Reads in the same layout merge into one state without a barrier,
// so a later write waits for all of them.
@(private)
transition :: proc(state: ^State, next: State) -> (before: State, needed: bool) {
	hazard :=
		state.access & gpu.WRITE_ACCESSES != {} ||
		(next.access & gpu.WRITE_ACCESSES != {} && state.access != {})
	if state.layout == next.layout && !hazard {
		state.sync += next.sync
		state.access += next.access
		return {}, false
	}
	before = state^
	state^ = next
	return before, true
}

// cull walks the passes backward from the imported resources. A pass is live when it writes a resource that a
// later live pass reads, writes an imported resource, or is kept.
@(private = "file")
cull :: proc(g: ^Graph) {
	needed :: proc(g: ^Graph, use: Use) -> ^bool {
		return use.buffer ? &g.buffers[use.index].needed : &g.textures[use.index].needed
	}
	#reverse for &pass in g.passes {
		pass.live = pass.keep
		for use in pass.uses {
			if use.writes && needed(g, use)^ {
				pass.live = true
			}
		}
		if !pass.live {
			continue
		}
		// A write that does not read replaces the contents, so earlier writers are not needed for it.
		for use in pass.uses {
			if use.writes && !use.reads {
				needed(g, use)^ = false
			}
		}
		for use in pass.uses {
			if use.reads {
				needed(g, use)^ = true
			}
		}
	}
}

// order_queues gives each live pass the queues that it waits for (see share), and marks the textures that are read on
// both queues without a wait. It runs before create_transients, so the textures that the transients share add no
// wait, and an async compute pass keeps running beside the graphics work that it ran beside.
@(private = "file")
order_queues :: proc(g: ^Graph) {
	textures := make([]Sharing, len(g.textures), g.allocator)
	buffers := make([]Sharing, len(g.buffers), g.allocator)
	for node, i in g.textures {
		textures[i] = node.sharing
	}
	for node, i in g.buffers {
		buffers[i] = node.sharing
	}
	for &pass in g.passes {
		if !pass.live {
			continue
		}
		for use in pass.uses {
			s := use.buffer ? &buffers[use.index] : &textures[use.index]
			step := share(s, pass.queue, use.state.layout, use.writes)
			pass.wait_for += step.waits
			if step.concurrent && !use.buffer {
				g.textures[use.index].concurrent = true
			}
		}
	}
}

// Lifetime is the live passes that use a transient texture: the first, the last and the last one's queue.
@(private = "file")
Lifetime :: struct {
	node:  int,
	first: int,
	last:  int,
	queue: gpu.Queue,
}

// Shared_Texture is a texture that the cache gave to the frame, and the transient texture that took it last.
@(private = "file")
Shared_Texture :: struct {
	desc:     gpu.Texture_Desc,
	texture:  gpu.Texture,
	occupant: Lifetime,
}

// create_transients gives each transient texture that a live pass uses a texture from the cache. Transient textures of
// one description share a texture when one's last use comes before the other's first use (see free_after). Each texture
// is taken from the cache once, with the description and the label of the first transient texture that takes it.
@(private = "file")
create_transients :: proc(g: ^Graph) -> bool {
	lifetimes := make([]Lifetime, len(g.textures), g.allocator)
	order := make([dynamic]int, g.allocator)
	for pass, pass_index in g.passes {
		if !pass.live {
			continue
		}
		for use in pass.uses {
			if use.buffer {
				continue
			}
			node := &g.textures[use.index]
			if node.imported {
				node.used = true
				continue
			}
			if !node.used {
				node.used = true
				lifetimes[use.index].first = pass_index
				append(&order, int(use.index))
			}
			lifetimes[use.index] = {
				int(use.index),
				lifetimes[use.index].first,
				pass_index,
				pass.queue,
			}
			if usage, ok := gpu.layout_usage(use.state.layout); ok {
				node.desc.usage += {usage}
			}
		}
	}

	shared := make([dynamic]Shared_Texture, g.allocator)
	stats: Transient_Stats
	next: for index in order {
		node := &g.textures[index]
		life := lifetimes[index]
		queue := g.passes[life.first].queue
		key := node.desc
		key.label = ""
		bytes := texture_bytes(key)
		stats.textures += 1
		stats.bytes += bytes
		for &s in shared {
			if s.desc == key && free_after(g, s.occupant, life.first, queue) {
				if s.occupant.queue == queue {
					node.follows = Texture(s.occupant.node + 1)
				}
				s.occupant = life
				node.texture = s.texture
				continue next
			}
		}
		node.texture = cache_acquire(g.cache, g.platform, node.desc)
		if node.texture == {} {
			return false
		}
		append(&shared, Shared_Texture{key, node.texture, life})
		stats.taken += 1
		stats.taken_bytes += bytes
	}
	g.transients = stats
	return true
}

// free_after is whether a transient texture's texture is free for another whose first use is the live pass first, on
// queue. A texture read on both queues without a wait (see share) is never free: either queue may still read it. Every
// other texture's use on the other queue than the one before waits for that one, so its uses are ordered and only its
// last one matters. After a last use on the same queue, the other one starts from that
// use's state, and its first barrier waits for it. After a last use on the other queue, it waits until a pass on its
// queue, at its first use or before it, already waits for that one; it then starts Undefined, and its first barrier
// discards the contents, as at the start of a frame.
@(private = "file")
free_after :: proc(g: ^Graph, before: Lifetime, first: int, queue: gpu.Queue) -> bool {
	if g.textures[before.node].concurrent || before.last >= first {
		return false
	}
	if before.queue == queue {
		return true
	}
	for pass in g.passes[before.last + 1:first + 1] {
		if pass.live && pass.queue == queue && before.queue in pass.wait_for {
			return true
		}
	}
	return false
}

// texture_bytes is the memory of a texture of a description, without the backend's alignment.
@(private = "file")
texture_bytes :: proc(desc: gpu.Texture_Desc) -> int {
	return gpu.mip_chain_size(desc) * int(max(desc.depth, 1))
}
