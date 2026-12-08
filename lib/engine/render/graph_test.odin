package render

import "core:fmt"
import "core:mem/virtual"
import "core:sync"
import "core:testing"

import "cinnabar:core"
import "cinnabar:core/gpu"
import "cinnabar:core/jobs"
// The tests submit to the null backend, which validates barriers against the layouts it tracks.
// Engine code itself never imports a backend.
import null "cinnabar:core/gpu/null"
import "cinnabar:core/testlog"

// The null backend and the job system are singletons, and the test runner runs tests on several threads. Every test
// in the package that starts either holds this lock.
@(private)
backend_lock: sync.Mutex

@(private = "file")
Fixture :: struct {
	arena:    virtual.Arena,
	platform: core.Platform_API,
	cache:    Texture_Cache,
}

@(private = "file")
setup :: proc(t: ^testing.T, f: ^Fixture) {
	testing.expect(t, virtual.arena_init_growing(&f.arena) == nil)
	testing.expect(t, jobs.init(2))
	testing.expect(t, null.init(nil, {64, 64}))
	f.platform = {
		frame_allocator     = virtual.arena_allocator(&f.arena),
		jobs_run            = jobs.run,
		jobs_wait           = jobs.wait,
		gpu_frame_target    = null.frame_target,
		gpu_submit          = null.submit,
		gpu_create_texture  = null.create_texture,
		gpu_destroy_texture = null.destroy_texture,
	}
}

@(private = "file")
teardown :: proc(f: ^Fixture) {
	cache_destroy(&f.cache, &f.platform)
	null.shutdown()
	jobs.shutdown()
	virtual.arena_destroy(&f.arena)
}

@(private = "file")
nothing :: proc(ctx: ^Pass_Context) {}

@(private = "file")
SIZE :: [2]u32{64, 64}

@(private = "file")
Recorded :: struct {
	buffers:  [dynamic]gpu.Buffer_Barrier,
	textures: [dynamic]gpu.Texture_Barrier,
	markers:  [dynamic]string,
}

@(private = "file")
inspect :: proc(cbs: []gpu.Command_Buffer, allocator := context.allocator) -> (r: Recorded) {
	r.buffers = make([dynamic]gpu.Buffer_Barrier, allocator)
	r.textures = make([dynamic]gpu.Texture_Barrier, allocator)
	r.markers = make([dynamic]string, allocator)
	for cb in cbs {
		it := gpu.packet_iterator(cb)
		for p in gpu.next_packet(&it) {
			#partial switch p.kind {
			case .Barriers:
				buffers, textures, _ := gpu.barrier_data(p)
				append(&r.buffers, ..buffers)
				append(&r.textures, ..textures)
			case .Begin_Marker:
				append(&r.markers, gpu.marker_label(p))
			}
		}
	}
	return
}

@(private = "file")
Transition :: struct {
	texture: gpu.Texture,
	before:  gpu.Texture_Layout,
	after:   gpu.Texture_Layout,
}

@(private = "file")
expect_transitions :: proc(
	t: ^testing.T,
	got: []gpu.Texture_Barrier,
	want: []Transition,
	loc := #caller_location,
) {
	testing.expect_value(t, len(got), len(want), loc = loc)
	for b, i in got[:min(len(got), len(want))] {
		testing.expectf(
			t,
			Transition{b.texture, b.layout_before, b.layout_after} == want[i],
			"barrier %d: got %v %v -> %v, want %v",
			i,
			b.texture,
			b.layout_before,
			b.layout_after,
			want[i],
			loc = loc,
		)
	}
}

@(test)
multi_pass_barriers :: proc(t: ^testing.T) {
	sync.guard(&backend_lock)
	f: Fixture
	setup(t, &f)
	defer teardown(&f)

	g := begin(&f.platform, &f.cache)
	target := import_texture(&g, null.frame_target(), .Color)
	scene := create_texture(&g, {size = SIZE, format = .RGBA16_Float, label = "scene"})
	scene_depth := create_texture(&g, {size = SIZE, format = .D32_Float, label = "depth"})
	post := create_texture(&g, {size = SIZE, format = .RGBA16_Float, label = "post"})

	p := add_render_pass(&g, "scene", nothing)
	color(&g, p, scene, .Clear)
	depth(&g, p, scene_depth, .Clear, store = .Discard)
	p = add_compute_pass(&g, "post", nothing)
	read(&g, p, scene)
	write(&g, p, post)
	p = add_render_pass(&g, "composite", nothing)
	read(&g, p, post)
	color(&g, p, target, .Discard)

	subs, ok := record(&g)
	cb := all_buffers(subs)
	testing.expect(t, ok)
	r := inspect(cb, f.platform.frame_allocator)
	s, d, o := gpu_texture(&g, scene), gpu_texture(&g, scene_depth), gpu_texture(&g, post)
	expect_transitions(
		t,
		r.textures[:],
		{
			{s, .Undefined, .Render_Target},
			{d, .Undefined, .Depth_Stencil_Write},
			{s, .Render_Target, .Shader_Resource},
			{o, .Undefined, .Unordered_Access},
			{o, .Unordered_Access, .Shader_Resource},
		},
	)
	if len(r.textures) == 5 {
		testing.expect_value(t, r.textures[2].sync_before, gpu.Syncs{.Render_Target})
		testing.expect_value(t, r.textures[2].sync_after, gpu.Syncs{.Compute_Shading})
		testing.expect_value(
			t,
			r.textures[4].sync_after,
			gpu.Syncs{.Vertex_Shading, .Pixel_Shading},
		)
	}
	testing.expect_value(t, len(r.markers), 3)
	for entry in f.cache.entries {
		switch entry.texture {
		case s:
			testing.expect_value(t, entry.desc.usage, gpu.Texture_Usages{.Render_Target, .Sampled})
		case o:
			testing.expect_value(t, entry.desc.usage, gpu.Texture_Usages{.Storage, .Sampled})
		}
	}
	testing.expect(t, null.submit(cb))
	null.end_frame()
}

@(test)
unused_passes_are_culled :: proc(t: ^testing.T) {
	sync.guard(&backend_lock)
	f: Fixture
	setup(t, &f)
	defer teardown(&f)

	g := begin(&f.platform, &f.cache)
	target := import_texture(&g, null.frame_target(), .Color)
	unused := create_texture(&g, {size = SIZE, format = .RGBA8_Unorm, label = "unused"})

	p := add_render_pass(&g, "unread", nothing)
	color(&g, p, unused, .Clear)
	p = add_render_pass(&g, "overwritten", nothing)
	color(&g, p, target, .Clear)
	p = add_render_pass(&g, "final", nothing)
	color(&g, p, target, .Clear)
	p = add_compute_pass(&g, "kept", nothing)
	keep_pass(&g, p)

	subs, ok := record(&g)
	cb := all_buffers(subs)
	testing.expect(t, ok)
	r := inspect(cb, f.platform.frame_allocator)
	testing.expect_value(t, len(r.markers), 2)
	if len(r.markers) == 2 {
		testing.expect_value(t, r.markers[0], "final")
		testing.expect_value(t, r.markers[1], "kept")
	}
	testing.expect_value(t, gpu_texture(&g, unused), gpu.Texture{})
	testing.expect_value(t, len(r.textures), 0)
	testing.expect(t, null.submit(cb))
}

@(test)
imported_textures_return_to_resting_layout :: proc(t: ^testing.T) {
	sync.guard(&backend_lock)
	f: Fixture
	setup(t, &f)
	defer teardown(&f)

	field := null.create_texture(
		{size = SIZE, format = .RGBA16_Float, usage = {.Sampled, .Storage}, label = "field"},
		nil,
	)
	defer null.destroy_texture(field)

	// The second frame checks that the first one left the texture in its resting layout.
	for _ in 0 ..< 2 {
		g := begin(&f.platform, &f.cache)
		target := import_texture(&g, null.frame_target(), .Color)
		imported := import_texture(&g, field, .Storage)
		p := add_compute_pass(&g, "simulate", nothing)
		write(&g, p, imported)
		p = add_render_pass(&g, "draw", nothing)
		read(&g, p, imported)
		color(&g, p, target, .Clear)

		subs, ok := record(&g)
		cb := all_buffers(subs)
		testing.expect(t, ok)
		r := inspect(cb, f.platform.frame_allocator)
		expect_transitions(
			t,
			r.textures[:],
			{
				{field, .Unordered_Access, .Shader_Resource},
				{field, .Shader_Resource, .Unordered_Access},
			},
		)
		testing.expect(t, null.submit(cb))
		null.end_frame()
		virtual.arena_free_all(&f.arena)
	}
}

@(test)
reads_merge_without_barriers :: proc(t: ^testing.T) {
	sync.guard(&backend_lock)
	f: Fixture
	setup(t, &f)
	defer teardown(&f)

	checker := null.create_texture({size = SIZE, format = .RGBA8_Unorm, usage = {.Sampled}}, nil)
	defer null.destroy_texture(checker)
	mesh := null.create_buffer({size = 64, usage = {.Index, .Storage}}, nil)
	defer null.destroy_buffer(mesh)

	g := begin(&f.platform, &f.cache)
	target := import_texture(&g, null.frame_target(), .Color)
	sampled := import_texture(&g, checker, .Sampled)
	buffer := import_buffer(&g, mesh)

	p := add_compute_pass(&g, "generate", nothing)
	read(&g, p, sampled)
	write(&g, p, buffer)
	p = add_render_pass(&g, "draw", nothing)
	read(&g, p, sampled)
	index_buffer(&g, p, buffer)
	read(&g, p, buffer)
	color(&g, p, target, .Clear)

	subs, ok := record(&g)
	cb := all_buffers(subs)
	testing.expect(t, ok)
	r := inspect(cb, f.platform.frame_allocator)
	testing.expect_value(t, len(r.textures), 0)
	testing.expect_value(t, len(r.buffers), 1)
	if len(r.buffers) == 1 {
		b := r.buffers[0]
		testing.expect_value(t, b.access_before, gpu.Accesses{.Unordered_Access})
		testing.expect_value(t, b.access_after, gpu.Accesses{.Index_Buffer, .Shader_Resource})
		testing.expect_value(
			t,
			b.sync_after,
			gpu.Syncs{.Index_Input, .Vertex_Shading, .Pixel_Shading},
		)
	}
	testing.expect(t, null.submit(cb))
}

@(test)
sampling_an_unwritten_texture_fails :: proc(t: ^testing.T) {
	sync.guard(&backend_lock)
	f: Fixture
	setup(t, &f)
	defer teardown(&f)

	g := begin(&f.platform, &f.cache)
	target := import_texture(&g, null.frame_target(), .Color)
	empty := create_texture(&g, {size = SIZE, format = .RGBA8_Unorm})
	p := add_render_pass(&g, "draw", nothing)
	read(&g, p, empty)
	color(&g, p, target, .Clear)

	// The test runner fails a test that logs an error, and this error is expected.
	context.logger = testlog.expected_errors()
	_, ok := record(&g)
	testing.expect(t, !ok)

	// A texture that would take the texture of one written before it is still unwritten.
	g = begin(&f.platform, &f.cache)
	target = import_texture(&g, null.frame_target(), .Color)
	written := create_texture(&g, {size = SIZE, format = .RGBA8_Unorm, label = "written"})
	empty = create_texture(&g, {size = SIZE, format = .RGBA8_Unorm, label = "empty"})
	p = add_render_pass(&g, "write", nothing)
	color(&g, p, written, .Clear)
	p = add_render_pass(&g, "read", nothing)
	read(&g, p, written)
	color(&g, p, target, .Clear)
	p = add_render_pass(&g, "draw", nothing)
	read(&g, p, empty)
	color(&g, p, target, .Load)
	_, ok = record(&g)
	testing.expect(t, !ok, "a texture took the contents of the one before it")
}

@(test)
textures_of_one_description_share_when_their_lifetimes_do_not_overlap :: proc(t: ^testing.T) {
	sync.guard(&backend_lock)
	f: Fixture
	setup(t, &f)
	defer teardown(&f)

	// A blur's shape: the first texture is dead once the blur reads it, so the second one takes its texture.
	g := begin(&f.platform, &f.cache)
	target := import_texture(&g, null.frame_target(), .Color)
	first := create_texture(&g, {size = SIZE, format = .RGBA16_Float, label = "first"})
	blurred := create_texture(&g, {size = SIZE, format = .R16_Float, label = "blurred"})
	second := create_texture(&g, {size = SIZE, format = .RGBA16_Float, label = "second"})
	p := add_render_pass(&g, "draw first", nothing)
	color(&g, p, first, .Clear)
	p = add_compute_pass(&g, "blur", nothing)
	read(&g, p, first)
	write(&g, p, blurred)
	p = add_render_pass(&g, "draw second", nothing)
	read(&g, p, blurred)
	color(&g, p, second, .Clear)
	p = add_render_pass(&g, "composite", nothing)
	read(&g, p, second)
	color(&g, p, target, .Clear)

	subs, ok := record(&g)
	testing.expect(t, ok)
	cb := all_buffers(subs)
	shared, b := gpu_texture(&g, first), gpu_texture(&g, blurred)
	testing.expect_value(t, gpu_texture(&g, second), shared)
	testing.expect_value(t, g.transients.textures, 3)
	testing.expect_value(t, g.transients.taken, 2)
	testing.expect_value(t, g.transients.taken_bytes, g.transients.bytes - 64 * 64 * 8)
	r := inspect(cb, f.platform.frame_allocator)
	// The second texture starts in the layout that the blur left, and its first barrier waits for the blur's read.
	expect_transitions(
		t,
		r.textures[:],
		{
			{shared, .Undefined, .Render_Target},
			{shared, .Render_Target, .Shader_Resource},
			{b, .Undefined, .Unordered_Access},
			{b, .Unordered_Access, .Shader_Resource},
			{shared, .Shader_Resource, .Render_Target},
			{shared, .Render_Target, .Shader_Resource},
		},
	)
	if len(r.textures) == 6 {
		testing.expect_value(t, r.textures[4].sync_before, gpu.Syncs{.Compute_Shading})
		testing.expect_value(t, r.textures[4].access_before, gpu.Accesses{.Shader_Resource})
	}
	testing.expect(t, null.submit(cb))
	null.end_frame()
}

@(test)
textures_whose_lifetimes_overlap_do_not_share :: proc(t: ^testing.T) {
	sync.guard(&backend_lock)
	f: Fixture
	setup(t, &f)
	defer teardown(&f)

	g := begin(&f.platform, &f.cache)
	target := import_texture(&g, null.frame_target(), .Color)
	desc := gpu.Texture_Desc {
		size   = SIZE,
		format = .RGBA16_Float,
	}
	first := create_texture(&g, desc)
	second := create_texture(&g, desc)
	p := add_render_pass(&g, "draw first", nothing)
	color(&g, p, first, .Clear)
	p = add_render_pass(&g, "draw second", nothing)
	color(&g, p, second, .Clear)
	p = add_render_pass(&g, "composite", nothing)
	read(&g, p, first)
	read(&g, p, second)
	color(&g, p, target, .Clear)

	subs, ok := record(&g)
	testing.expect(t, ok)
	testing.expect(
		t,
		gpu_texture(&g, first) != gpu_texture(&g, second),
		"two live textures share one",
	)
	testing.expect_value(t, g.transients.taken, 2)
	testing.expect(t, null.submit(all_buffers(subs)))
	null.end_frame()
}

@(test)
a_texture_on_the_compute_queue_lives_until_the_queues_sync :: proc(t: ^testing.T) {
	sync.guard(&backend_lock)
	f: Fixture
	setup(t, &f)
	defer teardown(&f)

	// The occlusion's texture is last read on the compute queue. A graphics pass before the graphics queue waits for
	// the compute queue again would add a wait to take it, so only a pass at or after that wait takes it.
	g := begin(&f.platform, &f.cache)
	target := import_texture(&g, null.frame_target(), .Color)
	desc := gpu.Texture_Desc {
		size   = SIZE,
		format = .RGBA16_Float,
	}
	occlusion := create_texture(&g, desc)
	blurred := create_texture(&g, {size = SIZE, format = .R16_Float})
	early := create_texture(&g, desc)
	simulated := create_texture(&g, {size = SIZE, format = .R32_Float})
	late := create_texture(&g, desc)

	p := add_compute_pass(&g, "occlusion", nothing, queue = .Compute)
	write(&g, p, occlusion)
	p = add_compute_pass(&g, "occlusion blur", nothing, queue = .Compute)
	read(&g, p, occlusion)
	write(&g, p, blurred)
	p = add_compute_pass(&g, "draw", nothing)
	write(&g, p, early)
	p = add_compute_pass(&g, "simulate", nothing, queue = .Compute)
	write(&g, p, simulated)
	p = add_compute_pass(&g, "light", nothing)
	read(&g, p, blurred)
	read(&g, p, simulated)
	read(&g, p, early)
	write(&g, p, late)
	p = add_render_pass(&g, "composite", nothing)
	read(&g, p, late)
	color(&g, p, target, .Clear)

	subs, ok := record(&g)
	testing.expect(t, ok)
	shared := gpu_texture(&g, occlusion)
	testing.expect(
		t,
		gpu_texture(&g, early) != shared,
		"a texture took one that the compute queue may still use",
	)
	testing.expect_value(t, gpu_texture(&g, late), shared)
	// The waits are the ones that the graph has without sharing: only the light pass waits for the compute queue.
	testing.expect_value(t, len(subs), 4)
	if len(subs) != 4 {
		return
	}
	queues := [4]gpu.Queue{.Compute, .Graphics, .Compute, .Graphics}
	waits := [4]gpu.Queues{{}, {}, {}, {.Compute}}
	for s, i in subs {
		testing.expect_value(t, s.queue, queues[i])
		testing.expect_value(t, s.wait_for, waits[i])
	}
	// The wait orders the queues, so the late texture starts Undefined, and its first barrier discards the contents.
	light := inspect(subs[3].buffers[:1], f.platform.frame_allocator)
	found := false
	for b in light.textures {
		if b.texture == shared && b.layout_after == .Unordered_Access {
			found = true
			testing.expect_value(t, b.layout_before, gpu.Texture_Layout.Undefined)
			testing.expect_value(t, b.sync_before, gpu.Syncs{})
		}
	}
	testing.expect(t, found, "the late texture has no first barrier")
	for s in subs {
		testing.expect(t, null.submit(s.buffers[:], s.queue, s.wait_for))
	}
	null.end_frame()
}

@(test)
cache_reuses_and_evicts :: proc(t: ^testing.T) {
	sync.guard(&backend_lock)
	f: Fixture
	setup(t, &f)
	defer teardown(&f)

	desc := gpu.Texture_Desc {
		size   = SIZE,
		format = .RGBA8_Unorm,
		usage  = {.Render_Target},
		label  = "cached",
	}
	cache_begin_frame(&f.cache, &f.platform)
	a := cache_acquire(&f.cache, &f.platform, desc)
	b := cache_acquire(&f.cache, &f.platform, desc)
	testing.expect(t, a != {} && b != {} && a != b, "one frame got the same texture twice")

	// The label picks among the textures of one description, and takes another one when its own is in use.
	cache_begin_frame(&f.cache, &f.platform)
	relabeled := desc
	relabeled.label = "other"
	testing.expect_value(t, cache_acquire(&f.cache, &f.platform, relabeled), a)
	testing.expect_value(t, cache_acquire(&f.cache, &f.platform, desc), b)
	cache_begin_frame(&f.cache, &f.platform)
	testing.expect_value(t, cache_acquire(&f.cache, &f.platform, desc), a)
	testing.expect_value(t, cache_acquire(&f.cache, &f.platform, desc), b)

	for _ in 0 ..< CACHE_LIFETIME + 1 {
		cache_begin_frame(&f.cache, &f.platform)
	}
	for entry in f.cache.entries {
		testing.expect_value(t, entry.texture, gpu.Texture{})
	}
}

@(private = "file")
mark_ran :: proc(ctx: ^Pass_Context) {
	sync.atomic_store((^bool)(ctx.data), true)
}

@(test)
parallel_passes_keep_their_order :: proc(t: ^testing.T) {
	sync.guard(&backend_lock)
	f: Fixture
	setup(t, &f)
	defer teardown(&f)

	COUNT :: 20
	names: [COUNT]string
	ran: [COUNT]bool
	g := begin(&f.platform, &f.cache)
	for i in 0 ..< COUNT {
		names[i] = fmt.aprintf("pass %d", i, allocator = f.platform.frame_allocator)
		keep_pass(&g, add_compute_pass(&g, names[i], mark_ran, &ran[i]))
	}
	subs, ok := record(&g)
	cbs := all_buffers(subs)
	testing.expect(t, ok)
	testing.expect_value(t, len(cbs), COUNT)
	r := inspect(cbs, f.platform.frame_allocator)
	testing.expect_value(t, len(r.markers), COUNT)
	for i in 0 ..< min(COUNT, len(r.markers)) {
		testing.expect_value(t, r.markers[i], names[i])
		testing.expect(t, ran[i])
	}
	testing.expect(t, null.submit(cbs))
}

@(private = "file")
mark_piece :: proc(ctx: ^Pass_Context) {
	ran := (^[4]bool)(ctx.data)
	assert(ctx.piece_count == len(ran))
	sync.atomic_store(&ran[ctx.piece], true)
}

@(test)
split_passes_form_a_chain :: proc(t: ^testing.T) {
	sync.guard(&backend_lock)
	f: Fixture
	setup(t, &f)
	defer teardown(&f)

	ran: [4]bool
	g := begin(&f.platform, &f.cache)
	target := import_texture(&g, null.frame_target(), .Color)
	scene_depth := create_texture(&g, {size = SIZE, format = .D32_Float, label = "depth"})
	p := add_render_pass(&g, "scene", mark_piece, &ran, pieces = len(ran))
	color(&g, p, target, .Clear)
	depth(&g, p, scene_depth, .Clear, store = .Discard)

	subs, ok := record(&g)
	cbs := all_buffers(subs)
	testing.expect(t, ok)
	testing.expect_value(t, len(cbs), len(ran))
	for cb, i in cbs[:min(len(cbs), len(ran))] {
		testing.expect(t, ran[i])
		r := inspect({cb}, f.platform.frame_allocator)
		// The depth texture's transition from Undefined is in the first piece only.
		testing.expect_value(t, len(r.textures), i == 0 ? 1 : 0)
		it := gpu.packet_iterator(cb)
		for packet in gpu.next_packet(&it) {
			if packet.kind != .Begin_Pass {
				continue
			}
			pass := gpu.payload(packet, gpu.Begin_Pass)
			want_flags: gpu.Pass_Flags
			if i > 0 {
				want_flags += {.Resuming}
			}
			if i < len(ran) - 1 {
				want_flags += {.Suspending}
			}
			testing.expect_value(t, pass.flags, want_flags)
			testing.expect_value(t, pass.colors[0].load, i == 0 ? gpu.Load_Op.Clear : .Load)
			testing.expect_value(
				t,
				pass.depth.store,
				i == len(ran) - 1 ? gpu.Store_Op.Discard : .Store,
			)
		}
	}
	testing.expect(t, null.submit(cbs))

	// The test runner fails a test that logs an error, and these rejections are expected.
	context.logger = testlog.expected_errors()
	testing.expect(t, !null.submit(cbs[1:]), "a submission started with a resumed piece")
	testing.expect(
		t,
		!null.submit(cbs[:len(cbs) - 1]),
		"a submission ended with a suspended piece",
	)
}

@(private = "file")
all_buffers :: proc(subs: []Submission) -> []gpu.Command_Buffer {
	if len(subs) == 0 {
		return nil
	}
	result := make([dynamic]gpu.Command_Buffer, subs[0].buffers.allocator)
	for s in subs {
		append(&result, ..s.buffers[:])
	}
	return result[:]
}

@(test)
async_compute_waits_across_queues :: proc(t: ^testing.T) {
	sync.guard(&backend_lock)
	f: Fixture
	setup(t, &f)
	defer teardown(&f)

	args := null.create_buffer({size = 256, usage = {.Storage, .Indirect}}, nil)
	defer null.destroy_buffer(args)

	g := begin(&f.platform, &f.cache)
	target := import_texture(&g, null.frame_target(), .Color)
	arguments := import_buffer(&g, args)
	field := create_texture(&g, {size = SIZE, format = .RGBA16_Float, label = "field"})

	p := add_compute_pass(&g, "clear", nothing, queue = .Compute)
	write(&g, p, arguments)
	p = add_compute_pass(&g, "cull", nothing, queue = .Compute)
	write(&g, p, arguments)
	write(&g, p, field)
	p = add_render_pass(&g, "draw", nothing)
	indirect_buffer(&g, p, arguments)
	read(&g, p, field)
	color(&g, p, target, .Clear)

	subs, ok := record(&g)
	testing.expect(t, ok)
	testing.expect_value(t, len(subs), 2)
	if len(subs) != 2 {
		return
	}
	testing.expect_value(t, subs[0].queue, gpu.Queue.Compute)
	testing.expect_value(t, len(subs[0].buffers), 2)
	testing.expect_value(t, subs[1].queue, gpu.Queue.Graphics)
	testing.expect_value(t, subs[1].wait_for, gpu.Queues{.Compute})

	compute := inspect(subs[0].buffers[:], f.platform.frame_allocator)
	// The two writes on the compute queue need a barrier between them, with compute stages only.
	testing.expect_value(t, len(compute.buffers), 1)
	if len(compute.buffers) == 1 {
		testing.expect_value(t, compute.buffers[0].sync_before, gpu.Syncs{.Compute_Shading})
		testing.expect_value(t, compute.buffers[0].access_after, gpu.Accesses{.Unordered_Access})
	}
	expect_transitions(
		t,
		compute.textures[:],
		{{gpu_texture(&g, field), .Undefined, .Unordered_Access}},
	)

	// The wait orders the queues, so the graphics side changes only the texture's layout.
	graphics := inspect(subs[1].buffers[:], f.platform.frame_allocator)
	testing.expect_value(t, len(graphics.buffers), 0)
	expect_transitions(
		t,
		graphics.textures[:],
		{{gpu_texture(&g, field), .Unordered_Access, .Shader_Resource}},
	)
	if len(graphics.textures) == 1 {
		testing.expect_value(t, graphics.textures[0].access_before, gpu.Accesses{})
	}

	for s in subs {
		testing.expect(t, null.submit(s.buffers[:], s.queue, s.wait_for))
	}
}

@(test)
accel_builds_order_before_traces :: proc(t: ^testing.T) {
	sync.guard(&backend_lock)
	f: Fixture
	setup(t, &f)
	defer teardown(&f)

	vertices := null.create_buffer({size = 96}, nil)
	defer null.destroy_buffer(vertices)
	instances := null.create_buffer({size = 64}, nil)
	defer null.destroy_buffer(instances)
	blas := null.create_accel(
		{
			kind = .Bottom,
			geometries = {{vertices = vertices, vertex_stride = 32, vertex_count = 3}},
		},
	)
	defer null.destroy_accel(blas)
	tlas := null.create_accel({kind = .Top, max_instances = 1})
	defer null.destroy_accel(tlas)
	testing.expect(t, blas != {} && tlas != {})

	g := begin(&f.platform, &f.cache)
	geometry := import_buffer(&g, vertices)
	bottom := import_accel(&g, blas)
	top := import_accel(&g, tlas)
	shadows := create_texture(&g, {size = SIZE, format = .R16_Float, label = "shadows"})

	p := add_compute_pass(&g, "build bottom", nothing)
	build_input(&g, p, geometry)
	build_accel(&g, p, bottom)
	p = add_compute_pass(&g, "build top", nothing)
	build_input(&g, p, bottom)
	build_accel(&g, p, top)
	p = add_compute_pass(&g, "trace", nothing)
	read_accel(&g, p, top)
	write(&g, p, shadows)
	keep_pass(&g, p)

	subs, ok := record(&g)
	testing.expect(t, ok)
	r := inspect(all_buffers(subs), f.platform.frame_allocator)
	accels := make([dynamic]gpu.Accel_Barrier, f.platform.frame_allocator)
	for s in subs {
		for cb in s.buffers {
			it := gpu.packet_iterator(cb)
			for p in gpu.next_packet(&it) {
				if p.kind == .Barriers {
					_, _, a := gpu.barrier_data(p)
					append(&accels, ..a)
				}
			}
		}
	}
	// The bottom structure's build finishes before the top build reads it, and the top build before the trace.
	testing.expect_value(t, len(accels), 2)
	if len(accels) == 2 {
		testing.expect_value(t, accels[0].accel, blas)
		testing.expect_value(t, accels[0].access_before, gpu.Accesses{.Accel_Write})
		testing.expect_value(t, accels[0].sync_after, gpu.Syncs{.Build_Accel})
		testing.expect_value(t, accels[0].access_after, gpu.Accesses{.Accel_Read})
		testing.expect_value(t, accels[1].accel, tlas)
		testing.expect_value(t, accels[1].sync_after, gpu.Syncs{.Compute_Shading})
	}
	testing.expect_value(t, len(r.buffers), 0)
	testing.expect_value(t, gpu_accel(&g, top), tlas)
	testing.expect(t, null.submit(all_buffers(subs)))
}

// A structure's compacted size is written after its build, and copied after it is written; the compaction reads the
// structure as the size's write does, so it needs no barrier of its own.
@(test)
accel_sizes_order_after_builds :: proc(t: ^testing.T) {
	sync.guard(&backend_lock)
	f: Fixture
	setup(t, &f)
	defer teardown(&f)

	vertices := null.create_buffer({size = 96}, nil)
	defer null.destroy_buffer(vertices)
	sizes := null.create_buffer({size = 8, usage = {.Storage}}, nil)
	defer null.destroy_buffer(sizes)
	readback := null.create_buffer({size = 8, usage = {.Readback}}, nil)
	defer null.destroy_buffer(readback)
	blas := null.create_accel(
		{
			kind = .Bottom,
			flags = {.Allow_Compaction},
			geometries = {{vertices = vertices, vertex_stride = 32, vertex_count = 3}},
		},
	)
	defer null.destroy_accel(blas)
	compacted := null.create_accel({kind = .Bottom, compact = blas, compacted_size = 64})
	defer null.destroy_accel(compacted)
	testing.expect(t, blas != {} && compacted != {})

	g := begin(&f.platform, &f.cache)
	bottom := import_accel(&g, blas)
	size := import_buffer(&g, sizes)
	p := add_compute_pass(&g, "build", nothing)
	build_input(&g, p, import_buffer(&g, vertices))
	build_accel(&g, p, bottom)
	p = add_compute_pass(&g, "size", nothing)
	accel_size_source(&g, p, bottom)
	accel_size_dest(&g, p, size)
	p = add_compute_pass(&g, "copy size", nothing)
	copy_source(&g, p, size)
	copy_dest(&g, p, import_buffer(&g, readback))
	p = add_compute_pass(&g, "compact", nothing)
	compact_source(&g, p, bottom)
	compact_dest(&g, p, import_accel(&g, compacted))

	subs, ok := record(&g)
	testing.expect(t, ok)
	accels := make([dynamic]gpu.Accel_Barrier, f.platform.frame_allocator)
	buffers := make([dynamic]gpu.Buffer_Barrier, f.platform.frame_allocator)
	for s in subs {
		for cb in s.buffers {
			it := gpu.packet_iterator(cb)
			for p in gpu.next_packet(&it) {
				if p.kind == .Barriers {
					b, _, a := gpu.barrier_data(p)
					append(&accels, ..a)
					append(&buffers, ..b)
				}
			}
		}
	}
	testing.expect_value(t, len(accels), 1)
	if len(accels) == 1 {
		testing.expect_value(t, accels[0].accel, blas)
		testing.expect_value(t, accels[0].sync_before, gpu.Syncs{.Build_Accel})
		testing.expect_value(t, accels[0].access_before, gpu.Accesses{.Accel_Write})
		testing.expect_value(t, accels[0].sync_after, gpu.Syncs{.Accel_Info})
		testing.expect_value(t, accels[0].access_after, gpu.Accesses{.Accel_Read})
	}
	testing.expect_value(t, len(buffers), 1)
	if len(buffers) == 1 {
		testing.expect_value(t, buffers[0].buffer, sizes)
		testing.expect_value(t, buffers[0].sync_before, gpu.Syncs{.Accel_Info})
		testing.expect_value(t, buffers[0].access_before, gpu.Accesses{.Unordered_Access})
		testing.expect_value(t, buffers[0].sync_after, gpu.Syncs{.Copy})
		testing.expect_value(t, buffers[0].access_after, gpu.Accesses{.Copy_Source})
	}
	testing.expect(t, null.submit(all_buffers(subs)))
}

@(test)
copies_order_with_their_readers :: proc(t: ^testing.T) {
	sync.guard(&backend_lock)
	f: Fixture
	setup(t, &f)
	defer teardown(&f)

	staging := null.create_buffer({size = 64}, nil)
	defer null.destroy_buffer(staging)
	counts := null.create_buffer({size = 64, usage = {.Storage}}, nil)
	defer null.destroy_buffer(counts)

	g := begin(&f.platform, &f.cache)
	source := import_buffer(&g, staging)
	dest := import_buffer(&g, counts)
	p := add_compute_pass(&g, "reset", nothing, queue = .Compute)
	copy_source(&g, p, source)
	copy_dest(&g, p, dest)
	p = add_compute_pass(&g, "count", nothing, queue = .Compute)
	write(&g, p, dest)
	keep_pass(&g, p)

	subs, ok := record(&g)
	testing.expect(t, ok)
	r := inspect(all_buffers(subs), f.platform.frame_allocator)
	// The copy writes the counts, so the compute pass waits for it.
	testing.expect_value(t, len(r.buffers), 1)
	if len(r.buffers) == 1 {
		testing.expect_value(t, r.buffers[0].buffer, counts)
		testing.expect_value(t, r.buffers[0].sync_before, gpu.Syncs{.Copy})
		testing.expect_value(t, r.buffers[0].access_before, gpu.Accesses{.Copy_Dest})
		testing.expect_value(t, r.buffers[0].access_after, gpu.Accesses{.Unordered_Access})
	}
	for s in subs {
		testing.expect(t, null.submit(s.buffers[:], s.queue, s.wait_for))
	}
}

@(test)
compute_queue_reads_change_layouts_on_the_other_queue :: proc(t: ^testing.T) {
	sync.guard(&backend_lock)
	f: Fixture
	setup(t, &f)
	defer teardown(&f)

	// Ambient occlusion's shape: the compute queue reads the prepass's depth, which the world pass then tests against.
	g := begin(&f.platform, &f.cache)
	target := import_texture(&g, null.frame_target(), .Color)
	scene_depth := create_texture(&g, {size = SIZE, format = .D32_Float, label = "depth"})
	occlusion := create_texture(&g, {size = SIZE, format = .R16_Float, label = "occlusion"})
	p := add_render_pass(&g, "prepass", nothing)
	depth(&g, p, scene_depth, .Clear)
	p = add_compute_pass(&g, "occlusion", nothing, queue = .Compute)
	read(&g, p, scene_depth)
	write(&g, p, occlusion)
	p = add_render_pass(&g, "world", nothing)
	depth(&g, p, scene_depth, .Load, store = .Discard)
	read(&g, p, occlusion)
	color(&g, p, target, .Clear)

	subs, ok := record(&g)
	testing.expect(t, ok)
	testing.expect_value(t, len(subs), 3)
	if len(subs) != 3 {
		return
	}
	// The prepass leaves the depth readable after its work, since the compute queue cannot leave the depth layout.
	prepass := inspect(subs[0].buffers[:], f.platform.frame_allocator)
	testing.expect_value(t, len(prepass.textures), 2)
	if len(prepass.textures) == 2 {
		after := prepass.textures[1]
		testing.expect_value(t, after.layout_before, gpu.Texture_Layout.Depth_Stencil_Write)
		testing.expect_value(t, after.layout_after, gpu.Texture_Layout.Shader_Resource)
	}
	testing.expect_value(t, subs[1].wait_for, gpu.Queues{.Graphics})
	testing.expect_value(t, subs[2].wait_for, gpu.Queues{.Compute})
	for s in subs {
		testing.expect(t, null.submit(s.buffers[:], s.queue, s.wait_for))
	}
}

@(test)
reads_on_both_queues_run_side_by_side :: proc(t: ^testing.T) {
	sync.guard(&backend_lock)
	f: Fixture
	setup(t, &f)
	defer teardown(&f)

	// The global illumination's shape: the compute queue reads the prepass's normals, and so does a graphics pass
	// before the world pass, which reads the compute queue's light.
	g := begin(&f.platform, &f.cache)
	target := import_texture(&g, null.frame_target(), .Color)
	normals := create_texture(&g, {size = SIZE, format = .RGBA16_Float, label = "normals"})
	light := create_texture(&g, {size = SIZE, format = .R16_Float, label = "light"})
	shadows := create_texture(&g, {size = SIZE, format = .R16_Float, label = "shadows"})
	blurred := create_texture(&g, {size = SIZE, format = .RGBA16_Float, label = "blurred"})
	p := add_render_pass(&g, "prepass", nothing)
	color(&g, p, normals, .Clear)
	p = add_compute_pass(&g, "light", nothing, queue = .Compute)
	read(&g, p, normals)
	write(&g, p, light)
	p = add_compute_pass(&g, "shadow", nothing)
	read(&g, p, normals)
	write(&g, p, shadows)
	p = add_render_pass(&g, "blur", nothing)
	read(&g, p, shadows)
	color(&g, p, blurred, .Clear)
	p = add_render_pass(&g, "world", nothing)
	read(&g, p, light)
	read(&g, p, blurred)
	color(&g, p, target, .Clear)

	subs, ok := record(&g)
	testing.expect(t, ok)
	// The shadow pass does not wait for the compute queue's read, and the world pass starts its own submission, so only
	// it waits for the light.
	testing.expect_value(t, len(subs), 4)
	if len(subs) != 4 {
		return
	}
	queues := [4]gpu.Queue{.Graphics, .Compute, .Graphics, .Graphics}
	waits := [4]gpu.Queues{{}, {.Graphics}, {}, {.Compute}}
	for s, i in subs {
		testing.expect_value(t, s.queue, queues[i])
		testing.expect_value(t, s.wait_for, waits[i])
	}
	// The prepass leaves the normals readable after its work, so the shadow pass needs no barrier for them.
	shadow := inspect(subs[2].buffers[:1], f.platform.frame_allocator)
	for b in shadow.textures {
		testing.expect(
			t,
			b.texture != gpu_texture(&g, normals),
			"the shadow pass has a barrier for the normals",
		)
	}
	// The blurred texture could take the normals' texture after the shadow pass, but the compute queue may still read
	// them.
	testing.expect(
		t,
		gpu_texture(&g, blurred) != gpu_texture(&g, normals),
		"a texture took one that the compute queue may still read",
	)
	for s in subs {
		testing.expect(t, null.submit(s.buffers[:], s.queue, s.wait_for))
	}
	null.end_frame()
}

@(test)
a_change_for_a_compute_queue_read_covers_the_graphics_queues_later_reads :: proc(t: ^testing.T) {
	sync.guard(&backend_lock)
	f: Fixture
	setup(t, &f)
	defer teardown(&f)

	// The compute queue reads the prepass's normals and velocity. A render pass then reads the normals beside it, with
	// no wait and no barrier, and an overlay draws into the velocity, which no graphics pass read since the prepass.
	g := begin(&f.platform, &f.cache)
	target := import_texture(&g, null.frame_target(), .Color)
	normals := create_texture(&g, {size = SIZE, format = .RGBA16_Float, label = "normals"})
	velocity := create_texture(&g, {size = SIZE, format = .RG16_Float, label = "velocity"})
	light := create_texture(&g, {size = SIZE, format = .R16_Float, label = "light"})
	shaded := create_texture(&g, {size = SIZE, format = .RGBA16_Float, label = "shaded"})
	p := add_render_pass(&g, "prepass", nothing)
	color(&g, p, normals, .Clear)
	color(&g, p, velocity, .Clear)
	p = add_compute_pass(&g, "light", nothing, queue = .Compute)
	read(&g, p, normals)
	read(&g, p, velocity)
	write(&g, p, light)
	p = add_render_pass(&g, "shade", nothing)
	read(&g, p, normals)
	color(&g, p, shaded, .Clear)
	p = add_render_pass(&g, "overlay", nothing)
	color(&g, p, velocity, .Load)
	p = add_render_pass(&g, "world", nothing)
	read(&g, p, light)
	read(&g, p, shaded)
	read(&g, p, velocity)
	color(&g, p, target, .Clear)

	subs, ok := record(&g)
	testing.expect(t, ok)
	testing.expect_value(t, len(subs), 4)
	if len(subs) != 4 {
		return
	}
	queues := [4]gpu.Queue{.Graphics, .Compute, .Graphics, .Graphics}
	waits := [4]gpu.Queues{{}, {.Graphics}, {}, {.Compute}}
	for s, i in subs {
		testing.expect_value(t, s.queue, queues[i])
		testing.expect_value(t, s.wait_for, waits[i])
	}
	// The prepass's change for the compute queue is the last barrier before the shade pass's pixel shaders read the
	// normals, so it holds them back too.
	prepass := inspect(subs[0].buffers[:], f.platform.frame_allocator)
	found := false
	for b in prepass.textures {
		if b.texture == gpu_texture(&g, normals) && b.layout_after == .Shader_Resource {
			found = true
			testing.expectf(
				t,
				.All in b.sync_after || gpu.Syncs{.Vertex_Shading, .Pixel_Shading} <= b.sync_after,
				"the normals' change does not hold back the graphics queue's render passes: %v",
				b.sync_after,
			)
		}
	}
	testing.expect(t, found, "the prepass does not change the normals for the compute queue")
	shade := inspect(subs[2].buffers[:1], f.platform.frame_allocator)
	for b in shade.textures {
		testing.expect(
			t,
			b.texture != gpu_texture(&g, normals),
			"the shade pass has a barrier for the normals",
		)
	}
	// The overlay waits for the compute queue's read of the velocity, and no graphics pass accessed it since the
	// prepass's change, so its barrier waits for no work on its own queue.
	overlay := inspect(subs[3].buffers[:1], f.platform.frame_allocator)
	found = false
	for b in overlay.textures {
		if b.texture == gpu_texture(&g, velocity) {
			found = true
			testing.expect_value(t, b.layout_before, gpu.Texture_Layout.Shader_Resource)
			testing.expect_value(t, b.sync_before, gpu.Syncs{})
			testing.expect_value(t, b.access_before, gpu.Accesses{})
		}
	}
	testing.expect(t, found, "the overlay has no barrier for the velocity")
	for s in subs {
		testing.expect(t, null.submit(s.buffers[:], s.queue, s.wait_for))
	}
	null.end_frame()
}

@(test)
a_compute_read_of_a_graphics_write_leaves_later_graphics_reads_alone :: proc(t: ^testing.T) {
	sync.guard(&backend_lock)
	f: Fixture
	setup(t, &f)
	defer teardown(&f)

	// The compute queue's depth: a graphics pass writes the copy in the storage layout, the compute queue reads it, and
	// so does a graphics pass after, before the world pass, which reads nothing of the compute queue's. A pass after the
	// world pass reads the compute queue's light.
	g := begin(&f.platform, &f.cache)
	target := import_texture(&g, null.frame_target(), .Color)
	copy := create_texture(&g, {size = SIZE, format = .R32_Float, label = "copy"})
	light := create_texture(&g, {size = SIZE, format = .R16_Float, label = "light"})
	occlusion := create_texture(&g, {size = SIZE, format = .R16_Float, label = "occlusion"})
	p := add_compute_pass(&g, "copy", nothing)
	write(&g, p, copy)
	p = add_compute_pass(&g, "light", nothing, queue = .Compute)
	read(&g, p, copy)
	write(&g, p, light)
	p = add_compute_pass(&g, "occlusion", nothing)
	read(&g, p, copy)
	write(&g, p, occlusion)
	p = add_render_pass(&g, "world", nothing)
	read(&g, p, occlusion)
	color(&g, p, target, .Clear)
	p = add_render_pass(&g, "composite", nothing)
	read(&g, p, light)
	color(&g, p, target, .Load)

	subs, ok := record(&g)
	testing.expect(t, ok)
	// The copy's pass changes the layout after its work, so the compute queue's read waits for it, the occlusion and
	// the world pass wait for nothing, and the composite waits for the light. Before, the compute queue changed the
	// layout, and the occlusion waited for it.
	testing.expect_value(t, len(subs), 4)
	if len(subs) != 4 {
		return
	}
	queues := [4]gpu.Queue{.Graphics, .Compute, .Graphics, .Graphics}
	waits := [4]gpu.Queues{{}, {.Graphics}, {}, {.Compute}}
	for s, i in subs {
		testing.expect_value(t, s.queue, queues[i])
		testing.expect_value(t, s.wait_for, waits[i])
	}
	for s in subs {
		testing.expect(t, null.submit(s.buffers[:], s.queue, s.wait_for))
	}
	null.end_frame()
}

@(test)
a_change_waits_for_reads_on_the_other_queue :: proc(t: ^testing.T) {
	sync.guard(&backend_lock)
	f: Fixture
	setup(t, &f)
	defer teardown(&f)

	g := begin(&f.platform, &f.cache)
	target := import_texture(&g, null.frame_target(), .Color)
	normals := create_texture(&g, {size = SIZE, format = .RGBA16_Float, label = "normals"})
	light := create_texture(&g, {size = SIZE, format = .R16_Float, label = "light"})
	shadows := create_texture(&g, {size = SIZE, format = .R16_Float, label = "shadows"})
	p := add_render_pass(&g, "prepass", nothing)
	color(&g, p, normals, .Clear)
	p = add_compute_pass(&g, "light", nothing, queue = .Compute)
	read(&g, p, normals)
	write(&g, p, light)
	p = add_compute_pass(&g, "shadow", nothing)
	read(&g, p, normals)
	write(&g, p, shadows)
	p = add_render_pass(&g, "decals", nothing)
	read(&g, p, shadows)
	color(&g, p, normals, .Load)
	p = add_render_pass(&g, "world", nothing)
	read(&g, p, light)
	read(&g, p, normals)
	color(&g, p, target, .Clear)

	subs, ok := record(&g)
	testing.expect(t, ok)
	// The decals write the normals, so they wait for the compute queue's read of them.
	testing.expect_value(t, len(subs), 4)
	if len(subs) != 4 {
		return
	}
	waits := [4]gpu.Queues{{}, {.Graphics}, {}, {.Compute}}
	for s, i in subs {
		testing.expect_value(t, s.wait_for, waits[i])
	}
	for s in subs {
		testing.expect(t, null.submit(s.buffers[:], s.queue, s.wait_for))
	}
	null.end_frame()
}

@(test)
a_queue_keeps_its_own_barriers_beside_the_other_queues_reads :: proc(t: ^testing.T) {
	sync.guard(&backend_lock)
	f: Fixture
	setup(t, &f)
	defer teardown(&f)

	counts := null.create_buffer({size = 64, usage = {.Storage}}, nil)
	defer null.destroy_buffer(counts)
	g := begin(&f.platform, &f.cache)
	target := import_texture(&g, null.frame_target(), .Color)
	buffer := import_buffer(&g, counts)
	light := create_texture(&g, {size = SIZE, format = .R16_Float, label = "light"})
	p := add_compute_pass(&g, "count", nothing)
	write(&g, p, buffer)
	p = add_compute_pass(&g, "light", nothing, queue = .Compute)
	read(&g, p, buffer)
	write(&g, p, light)
	p = add_compute_pass(&g, "compact", nothing)
	read(&g, p, buffer)
	keep_pass(&g, p)
	p = add_render_pass(&g, "world", nothing)
	read(&g, p, light)
	color(&g, p, target, .Clear)

	subs, ok := record(&g)
	testing.expect(t, ok)
	testing.expect_value(t, len(subs), 4)
	if len(subs) != 4 {
		return
	}
	// The compact pass does not wait for the compute queue's read, but it waits for its own queue's write.
	testing.expect_value(t, subs[2].wait_for, gpu.Queues{})
	compact := inspect(subs[2].buffers[:1], f.platform.frame_allocator)
	found := false
	for b in compact.buffers {
		if b.buffer == counts {
			found = true
			testing.expect(
				t,
				b.access_before & gpu.WRITE_ACCESSES != {},
				"the barrier does not wait for the write",
			)
		}
	}
	testing.expect(t, found, "the compact pass has no barrier after the count pass's write")
	for s in subs {
		testing.expect(t, null.submit(s.buffers[:], s.queue, s.wait_for))
	}
	null.end_frame()
}

@(test)
the_last_barriers_wait_alone_for_the_compute_queue :: proc(t: ^testing.T) {
	sync.guard(&backend_lock)
	f: Fixture
	setup(t, &f)
	defer teardown(&f)

	field := null.create_texture(
		{size = SIZE, format = .RGBA16_Float, usage = {.Sampled, .Storage}, label = "field"},
		nil,
	)
	defer null.destroy_texture(field)
	g := begin(&f.platform, &f.cache)
	target := import_texture(&g, null.frame_target(), .Color)
	imported := import_texture(&g, field, .Storage)
	p := add_compute_pass(&g, "sample", nothing, queue = .Compute)
	read(&g, p, imported)
	keep_pass(&g, p)
	p = add_render_pass(&g, "draw", nothing)
	color(&g, p, target, .Clear)

	subs, ok := record(&g)
	testing.expect(t, ok)
	// The field returns to its resting layout after the compute queue's read, in a submission of its own, so the draw
	// does not wait for the compute queue.
	testing.expect_value(t, len(subs), 3)
	if len(subs) != 3 {
		return
	}
	queues := [3]gpu.Queue{.Compute, .Graphics, .Graphics}
	waits := [3]gpu.Queues{{}, {}, {.Compute}}
	for s, i in subs {
		testing.expect_value(t, s.queue, queues[i])
		testing.expect_value(t, s.wait_for, waits[i])
	}
	for s in subs {
		testing.expect(t, null.submit(s.buffers[:], s.queue, s.wait_for))
	}
	null.end_frame()
}

@(test)
last_frames_history_is_read_on_both_queues_side_by_side :: proc(t: ^testing.T) {
	sync.guard(&backend_lock)
	f: Fixture
	setup(t, &f)
	defer teardown(&f)

	// The compute queue reads last frame's history and writes this frame's, and the world pass reads last frame's too.
	frame :: proc(f: ^Fixture) -> (g: Graph, h: History, temporal: Pass) {
		g = begin(&f.platform, &f.cache)
		target := import_texture(&g, null.frame_target(), .Color)
		h = history_texture(&g, {size = SIZE, format = .RGBA16_Float, label = "light"})
		temporal = add_compute_pass(&g, "temporal", nothing, queue = .Compute)
		read(&g, temporal, h.previous)
		write(&g, temporal, h.current)
		p := add_render_pass(&g, "world", nothing)
		read(&g, p, h.previous)
		color(&g, p, target, .Clear)
		return
	}

	g, h, _ := frame(&f)
	testing.expect(t, !h.valid)
	subs, ok := record(&g)
	testing.expect(t, ok)
	// Without a valid history, the first barriers discard the textures, which may be new.
	if len(subs) > 0 && subs[0].queue == .Compute {
		temporal := inspect(subs[0].buffers[:1], f.platform.frame_allocator)
		found := 0
		for b in temporal.textures {
			if b.texture == gpu_texture(&g, h.previous) ||
			   b.texture == gpu_texture(&g, h.current) {
				testing.expect_value(t, b.layout_before, gpu.Texture_Layout.Undefined)
				found += 1
			}
		}
		testing.expect_value(t, found, 2)
	} else {
		testing.fail_now(t, "the compute queue's pass comes first")
	}
	for s in subs {
		testing.expect(t, null.submit(s.buffers[:], s.queue, s.wait_for))
	}
	null.end_frame()
	virtual.arena_free_all(&f.arena)
	// A frame that executes writes the history, which the frame after it reads.
	g, h, _ = frame(&f)
	testing.expect(t, execute(&g))
	null.end_frame()
	virtual.arena_free_all(&f.arena)

	g, h, _ = frame(&f)
	testing.expect(t, h.valid)
	subs, ok = record(&g)
	testing.expect(t, ok)
	// Last frame's history rests in the sampled layout, so neither read changes it, and the world pass does not wait.
	// Only the last barriers, which return this frame's to the sampled layout, wait for the compute queue.
	testing.expect_value(t, len(subs), 3)
	if len(subs) != 3 {
		return
	}
	queues := [3]gpu.Queue{.Compute, .Graphics, .Graphics}
	waits := [3]gpu.Queues{{}, {}, {.Compute}}
	for s, i in subs {
		testing.expect_value(t, s.queue, queues[i])
		testing.expect_value(t, s.wait_for, waits[i])
	}
	for i in 0 ..< 2 {
		pass := inspect(subs[i].buffers[:1], f.platform.frame_allocator)
		for b in pass.textures {
			testing.expect(
				t,
				b.texture != gpu_texture(&g, h.previous),
				"a pass has a barrier for last frame's history",
			)
		}
	}
	for s in subs {
		testing.expect(t, null.submit(s.buffers[:], s.queue, s.wait_for))
	}
	null.end_frame()
	virtual.arena_free_all(&f.arena)
}

@(test)
history_textures_swap_every_frame_and_start_over_when_skipped_or_resized :: proc(t: ^testing.T) {
	sync.guard(&backend_lock)
	f: Fixture
	setup(t, &f)
	defer teardown(&f)

	// One frame of a temporal pass: it reads last frame's history and writes this frame's, which the output reads.
	frame :: proc(
		t: ^testing.T,
		f: ^Fixture,
		size: [2]u32,
	) -> (
		current, previous: gpu.Texture,
		valid: bool,
	) {
		g := begin(&f.platform, &f.cache)
		target := import_texture(&g, null.frame_target(), .Color)
		h := history_texture(&g, {size = size, format = .RGBA16_Float, label = "taa"})
		testing.expect(t, h.current != 0 && h.previous != 0)
		p := add_compute_pass(&g, "temporal", nothing)
		read(&g, p, h.previous)
		write(&g, p, h.current)
		p = add_render_pass(&g, "output", nothing)
		read(&g, p, h.current)
		color(&g, p, target, .Clear)
		ok := execute(&g)
		testing.expect(
			t,
			ok == (f.platform.gpu_submit == null.submit),
			"a frame executed, or did not, against its submit",
		)
		null.end_frame()
		current, previous, valid = gpu_texture(&g, h.current), gpu_texture(&g, h.previous), h.valid
		virtual.arena_free_all(&f.arena)
		return
	}
	skip :: proc(f: ^Fixture) {
		_ = begin(&f.platform, &f.cache)
		virtual.arena_free_all(&f.arena)
	}

	a, b, valid := frame(t, &f, SIZE)
	testing.expect(t, !valid, "the first frame has no history")
	c, d, valid2 := frame(t, &f, SIZE)
	testing.expect(t, valid2)
	testing.expect_value(t, c, b)
	testing.expect_value(t, d, a)
	// A frame without the history leaves it stale.
	skip(&f)
	_, _, valid3 := frame(t, &f, SIZE)
	testing.expect(t, !valid3, "a skipped frame clears the history")
	_, _, valid4 := frame(t, &f, SIZE)
	testing.expect(t, valid4)
	// A new size makes the pair again.
	_, _, valid5 := frame(t, &f, {32, 32})
	testing.expect(t, !valid5, "a new size clears the history")
	_, _, valid6 := frame(t, &f, {32, 32})
	testing.expect(t, valid6)
	// A frame that does not execute wrote nothing, so the frame after it has no history.
	f.platform.gpu_submit = fail_submit
	_, _, valid7 := frame(t, &f, {32, 32})
	testing.expect(t, valid7, "the failed frame read a valid history")
	f.platform.gpu_submit = null.submit
	_, _, valid8 := frame(t, &f, {32, 32})
	testing.expect(t, !valid8, "a frame after one that failed read its history")
	_, _, valid9 := frame(t, &f, {32, 32})
	testing.expect(t, valid9)
}

// fail_submit stands in for a submission that fails, as a lost device's does.
@(private)
fail_submit :: proc(
	buffers: []gpu.Command_Buffer,
	queue := gpu.Queue.Graphics,
	wait_for := gpu.Queues{},
) -> bool {
	return false
}

@(test)
commits_run_only_when_the_frame_executes :: proc(t: ^testing.T) {
	sync.guard(&backend_lock)
	f: Fixture
	setup(t, &f)
	defer teardown(&f)

	count := 0
	submits := []type_of(f.platform.gpu_submit){null.submit, fail_submit, null.submit}
	expected := []int{1, 1, 2}
	for submit, i in submits {
		f.platform.gpu_submit = submit
		g := begin(&f.platform, &f.cache)
		target := import_texture(&g, null.frame_target(), .Color)
		p := add_render_pass(&g, "output", nothing)
		color(&g, p, target, .Clear)
		on_executed(&g, proc(data: rawptr) {(^int)(data)^ += 1}, &count)
		testing.expect_value(t, execute(&g), submit == null.submit)
		testing.expectf(t, count == expected[i], "frame %d: %d commits ran", i, count)
		null.end_frame()
		virtual.arena_free_all(&f.arena)
	}
}
