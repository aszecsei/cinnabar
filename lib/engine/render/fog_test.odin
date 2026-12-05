package render

import "base:runtime"
import "core:mem/virtual"
import "core:sync"
import "core:testing"

import "cinnabar:core"
import "cinnabar:core/gpu"
import null "cinnabar:core/gpu/null"
import "cinnabar:core/jobs"

// The injection takes the world probes' light in a frame where they ran, by the probes' pipeline, and reads them after
// their update on the compute queue. Otherwise it takes the traced pipeline in a frame with a light in the shadow
// mask, or the plain one, each once it is ready. The traced and the probes' pipelines trace the lights in the mask, so
// they read the ray scene in a frame with a mask: the probes' one even while the traced one is not ready.
@(test)
the_fog_injection_reads_the_world_probes_when_they_ran :: proc(t: ^testing.T) {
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
		gpu_create_accel            = null.create_accel,
		gpu_destroy_accel           = null.destroy_accel,
	}
	r := new(Renderer)
	defer free(r)
	r.platform = &platform
	r.materials.defaults[.White] = platform.gpu_create_texture(
		{size = {1, 1}, format = .RGBA8_Unorm, usage = {.Sampled}, label = "white"},
		{255, 255, 255, 255},
	)
	defer platform.gpu_destroy_texture(r.materials.defaults[.White])
	v := &r.fog
	for p in ([]^Shader_Pipeline{&v.inject, &v.integrate}) {
		p.pipeline = platform.gpu_create_compute_pipeline({compute = {1}, label = "test"})
	}
	defer fog_destroy(v, &platform)
	states := platform.gpu_create_buffer(
		{size = 64, usage = {.Storage}, label = "probe states"},
		nil,
	)
	defer platform.gpu_destroy_buffer(states)
	accel := platform.gpu_create_accel({kind = .Top, max_instances = 4, label = "test scene"})
	defer platform.gpu_destroy_accel(accel)

	Case :: struct {
		probes, probes_ready, traced_ready, mask: bool,
		want:                                     Fog_Injection,
	}
	cases := []Case {
		{probes = true, probes_ready = true, want = .Probes},
		{probes = true, probes_ready = true, mask = true, want = .Probes},
		{probes = true, probes_ready = true, traced_ready = true, mask = true, want = .Probes},
		{probes_ready = true, want = .Plain},
		{probes = true, want = .Plain},
		{probes_ready = true, traced_ready = true, mask = true, want = .Traced},
		{probes = true, traced_ready = true, mask = true, want = .Traced},
		{probes_ready = true, mask = true, want = .Plain},
	}
	cache: Texture_Cache
	defer cache_destroy(&cache, &platform)
	for c in cases {
		defer {
			free_all(platform.frame_allocator)
			null.begin_frame({64, 32})
		}
		set_test_pipeline(&v.inject_probes, c.probes_ready, &platform)
		set_test_pipeline(&v.inject_traced, c.traced_ready, &platform)
		g := begin(&platform, &cache)
		f := new(Frame, platform.frame_allocator)
		f^ = {
			renderer = r,
			state    = &r.view,
			graph    = &g,
			size     = {64, 32},
		}
		f.lights = new(Light_Frame, platform.frame_allocator)
		f.shadows = new(Shadow_Frame, platform.frame_allocator)
		// A light in the shadow mask, and the ray scene that tracing it reads.
		if c.mask {
			f.shadows.mask_count = 1
			f.ray_scene = new(Ray_Scene_Frame, platform.frame_allocator)
			f.ray_scene.accel = import_accel(&g, accel)
		}
		sf := new(Scene_Frame, platform.frame_allocator)
		f.scene_frame = sf
		sf.view_constants = make([]gpu.Upload, 1, platform.frame_allocator)
		sf.view_constants[VIEW_CAMERA], _ = platform.gpu_upload(
			size_of(Frame_Constants),
			gpu.PASS_CONSTANTS_ALIGN,
		)
		// The world probes, which their update writes on the compute queue.
		probes: ^Gi_Probe_Frame
		if c.probes {
			probes = new(Gi_Probe_Frame, platform.frame_allocator)
			probes.radiance = create_texture(
				&g,
				{size = {8, 8}, format = .RGBA16_Float, label = "probe radiance"},
			)
			probes.irradiance = create_texture(
				&g,
				{size = {8, 8}, format = .RGBA16_Float, label = "probe irradiance"},
			)
			probes.states = import_buffer(&g, states)
			p := add_compute_pass(
				&g,
				"gi probe update",
				proc(_: ^Pass_Context) {},
				nil,
				queue = .Compute,
			)
			write(&g, p, probes.radiance)
			write(&g, p, probes.irradiance)
			write(&g, p, probes.states)
			f.gi = new(Gi_Frame, platform.frame_allocator)
			f.gi.probes = probes
		}

		begin_fog(f, {density = 0.1, level = .High})
		testing.expectf(t, f.fog != nil, "%v: no fog", c)
		if f.fog == nil {
			continue
		}
		add_fog_passes(f)
		testing.expectf(
			t,
			f.fog.injection == c.want,
			"%v: the injection is %v",
			c,
			f.fog.injection,
		)
		testing.expectf(
			t,
			(f.fog.accel != 0) == (c.want != .Plain && c.mask),
			"%v: the injection reads the ray scene: %v",
			c,
			f.fog.accel,
		)
		// By its index: the passes added below may move the graph's passes.
		inject := -1
		for node, i in g.passes {
			if node.name == "fog inject" {
				inject = i
			}
		}
		testing.expectf(t, inject >= 0, "%v: no injection", c)
		if inject < 0 {
			continue
		}
		reads := false
		for use in g.passes[inject].uses {
			reads ||=
				probes != nil &&
				!use.buffer &&
				use.reads &&
				use.index == u32(probes.irradiance - 1)
		}
		testing.expectf(
			t,
			reads == (c.want == .Probes),
			"%v: the injection reads the probes: %v",
			c,
			reads,
		)
		p := add_compute_pass(&g, "fog read", proc(_: ^Pass_Context) {}, nil)
		read(&g, p, f.fog_volume)
		keep_pass(&g, p)
		testing.expectf(t, execute(&g), "%v: the frame did not execute", c)
		// It waits for the probes' update on the compute queue.
		wait_for := g.passes[inject].wait_for
		testing.expectf(
			t,
			(.Compute in wait_for) == (c.want == .Probes),
			"%v: the injection waits for the compute queue: %v",
			c,
			wait_for,
		)
	}
}

// set_test_pipeline gives a fog test's pipeline a null one, or none, so that it is ready or not.
@(private = "file")
set_test_pipeline :: proc(p: ^Shader_Pipeline, ready: bool, platform: ^core.Platform_API) {
	if ready && p.pipeline == {} {
		p.pipeline = platform.gpu_create_compute_pipeline({compute = {1}, label = "test"})
	} else if !ready {
		destroy_shader_pipeline(p, platform)
	}
}
