package render

import "base:runtime"
import "core:mem"
import "core:mem/virtual"
import "core:sync"
import "core:testing"

import "cinnabar:core"
import "cinnabar:core/gpu"
import null "cinnabar:core/gpu/null"
import "cinnabar:core/jobs"

@(test)
the_cull_stats_are_the_newest_copy_that_came_back :: proc(t: ^testing.T) {
	sync.guard(&backend_lock)
	testing.expect(t, null.init(nil, {64, 32}))
	defer null.shutdown()
	platform := core.Platform_API {
		heap_allocator       = runtime.heap_allocator(),
		gpu_create_buffer    = null.create_buffer,
		gpu_destroy_buffer   = null.destroy_buffer,
		gpu_read_buffer      = null.read_buffer,
		gpu_destroy_pipeline = null.destroy_pipeline,
	}
	r := new(Renderer)
	defer free(r)
	r.platform = &platform
	o := &r.view.occlusion
	testing.expect(t, ensure_cull_stats(r, &r.view))
	defer occlusion_state_destroy(o, &platform)

	// Nothing written, nothing read.
	read_cull_stats(r, &r.view)
	testing.expect_value(t, cull_stats(r), Cull_Stats{})

	// A frame's copy, as its commit leaves the ring (see a_readback_ring_shows_what_the_frames_that_executed_copied).
	tally :: proc(o: ^Occlusion_State, items: u32) {
		ring := &o.stats_ring
		data, _ := null.read_buffer(ring.copies[ring.next])
		mem.slice_data_cast([]u32, data)[0] = items
		mark_readback_copied(ring, ring.next)
	}
	tally(o, 7)
	read_cull_stats(r, &r.view)
	testing.expect_value(t, cull_stats(r).early_items, 7)
	// A frame copied, but its copy is not back: the stats stay.
	o.stats_ring.copied = true
	read_cull_stats(r, &r.view)
	testing.expect_value(t, cull_stats(r).early_items, 7)
	tally(o, 9)
	read_cull_stats(r, &r.view)
	testing.expect_value(t, cull_stats(r).early_items, 9)
	// A frame that tallied nothing, or did not execute, shows none.
	read_cull_stats(r, &r.view)
	testing.expect_value(t, cull_stats(r), Cull_Stats{})
}

@(private = "file")
fail_submit :: proc(
	buffers: []gpu.Command_Buffer,
	queue := gpu.Queue.Graphics,
	wait_for := gpu.Queues{},
) -> bool {
	return false
}

// A camera's frames build its two depth pyramids in turn, and test meshlets against the one that the last frame built:
// the first frame has none, a frame that does not execute leaves the last one built, and a new size makes both again,
// with neither built.
@(test)
a_cameras_frames_build_its_two_pyramids_in_turn :: proc(t: ^testing.T) {
	sync.guard(&backend_lock)
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	testing.expect(t, jobs.init(2))
	defer jobs.shutdown()
	testing.expect(t, null.init(nil, {64, 32}))
	defer null.shutdown()
	platform := core.Platform_API {
		frame_allocator             = virtual.arena_allocator(&arena),
		heap_allocator              = runtime.heap_allocator(),
		jobs_run                    = jobs.run,
		jobs_wait                   = jobs.wait,
		gpu_frame_target            = null.frame_target,
		gpu_submit                  = null.submit,
		gpu_upload                  = null.upload,
		gpu_create_texture          = null.create_texture,
		gpu_destroy_texture         = null.destroy_texture,
		gpu_create_buffer           = null.create_buffer,
		gpu_destroy_buffer          = null.destroy_buffer,
		gpu_create_compute_pipeline = null.create_compute_pipeline,
		gpu_destroy_pipeline        = null.destroy_pipeline,
	}
	r := new(Renderer)
	defer free(r)
	r.platform = &platform
	r.scene.occlusion.pipeline.pipeline = platform.gpu_create_compute_pipeline(
		{compute = []byte{1}, label = "test"},
	)
	defer platform.gpu_destroy_pipeline(r.scene.occlusion.pipeline.pipeline)
	defer occlusion_state_destroy(&r.view.occlusion, &platform)
	buffers: [5]gpu.Buffer
	for &b in buffers {
		b = platform.gpu_create_buffer(
			{size = 1024, usage = {.Storage, .Indirect}, label = "scene"},
			nil,
		)
	}
	defer for b in buffers {
		platform.gpu_destroy_buffer(b)
	}
	cache: Texture_Cache
	defer cache_destroy(&cache, &platform)

	// The pyramid that each frame builds, and the one that it tests against, -1 for none.
	Step :: struct {
		size:          [2]u32,
		fails:         bool,
		builds, tests: int,
	}
	steps := [?]Step {
		{{64, 32}, false, 0, -1},
		{{64, 32}, false, 1, 0},
		{{64, 32}, false, 0, 1},
		{{64, 32}, true, 1, 0},
		{{64, 32}, false, 1, 0},
		{{32, 16}, false, 0, -1},
		{{32, 16}, false, 1, 0},
	}
	o := &r.view.occlusion
	for step, i in steps {
		platform.gpu_submit = step.fails ? fail_submit : null.submit
		g := begin(&platform, &cache)
		f := new(Frame, platform.frame_allocator)
		f^ = {
			renderer = r,
			state = &r.view,
			graph = &g,
			size = step.size,
			view = {rotation = 1, projection = Perspective{1, 0.05}},
		}
		sf := new(Scene_Frame, platform.frame_allocator)
		f.scene_frame = sf
		sf.occluding = occlusion_ready(f, false)
		testing.expectf(
			t,
			sf.occluding && occlusion_constants(f),
			"frame %d: no occlusion culling",
			i,
		)
		building, has_building := sf.occlusion.pyramid.?
		testing.expectf(
			t,
			has_building && building.index == step.builds,
			"frame %d: builds pyramid %d, want %d",
			i,
			building.index,
			step.builds,
		)
		before, has_before := o.built.?
		testing.expectf(
			t,
			has_before == (step.tests >= 0) && (sf.occlusion.previous != nil) == has_before,
			"frame %d: tests against a pyramid %v, want %v",
			i,
			has_before,
			step.tests >= 0,
		)
		if has_before {
			testing.expectf(
				t,
				before.index == step.tests,
				"frame %d: tests against %d",
				i,
				before.index,
			)
		}

		// The prepass's targets, the scene's buffers, and a pass that keeps the pyramid.
		f.depth = create_texture(&g, {size = f.size, format = DEPTH_FORMAT, label = "depth"})
		f.normals = create_texture(&g, {size = f.size, format = NORMAL_FORMAT, label = "normals"})
		f.velocity = create_texture(
			&g,
			{size = f.size, format = VELOCITY_FORMAT, label = "velocity"},
		)
		f.roughness = create_texture(
			&g,
			{size = f.size, format = ROUGHNESS_FORMAT, label = "roughness"},
		)
		prepass := add_render_pass(&g, "prepass", proc(ctx: ^Pass_Context) {}, f)
		color(&g, prepass, f.normals, .Clear)
		color(&g, prepass, f.velocity, .Clear)
		color(&g, prepass, f.roughness, .Clear)
		depth(&g, prepass, f.depth, .Clear)
		sf.instances, sf.arguments, sf.mesh_arguments, sf.draws, sf.counts =
			import_buffer(&g, buffers[0]),
			import_buffer(&g, buffers[1]),
			import_buffer(&g, buffers[2]),
			import_buffer(&g, buffers[3]),
			import_buffer(&g, buffers[4])
		add_occlusion_passes(f)
		keep := add_compute_pass(&g, "keep", proc(ctx: ^Pass_Context) {}, f)
		for level in sf.occlusion.hzb[:o.hzb_levels] {
			read(&g, keep, level)
		}
		keep_pass(&g, keep)
		testing.expectf(t, execute(&g) == !step.fails, "frame %d: executed %v", i, !step.fails)

		after, has_after := o.built.?
		testing.expectf(t, has_after, "frame %d: no pyramid is built", i)
		want := step.fails ? step.tests : step.builds
		testing.expectf(
			t,
			after.index == want,
			"frame %d: pyramid %d is built, want %d",
			i,
			after.index,
			want,
		)
		testing.expectf(
			t,
			after.constants.hzb[0] == gpu.read_index(o.hzb[want][0]),
			"frame %d: the built pyramid's constants name another pyramid",
			i,
		)
	}
}
