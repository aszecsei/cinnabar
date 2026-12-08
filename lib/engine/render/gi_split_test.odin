package render

import "base:runtime"
import "core:math"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:sync"
import "core:testing"

import "cinnabar:core"
import "cinnabar:core/gpu"
import null "cinnabar:core/gpu/null"
import "cinnabar:core/jobs"
import "cinnabar:engine/ecs"

@(private = "file")
meters :: proc(x, y, z: f64) -> ecs.World_Position {
	scale :: f64(1 << ecs.POSITION_FRACTION_BITS)
	return {raw = {i64(x * scale), i64(y * scale), i64(z * scale)}}
}

@(test)
split_keys_round_trip_and_are_never_empty :: proc(t: ^testing.T) {
	for level in u32(0) ..< MAX_SPLIT_LEVELS {
		for u in ([][3]u32{{0, 0, 0}, {511, 511, 511}, {3, 400, 17}}) {
			key := split_key(level, u)
			testing.expect(t, key != 0)
			testing.expect_value(t, (key >> 27) & 7, level)
			testing.expect_value(t, [3]u32{key & 511, (key >> 9) & 511, (key >> 18) & 511}, u)
		}
	}
	testing.expect(t, split_key(0, {1, 0, 0}) != split_key(0, {0, 1, 0}))
	testing.expect(t, split_key(0, {5, 5, 5}) != split_key(1, {5, 5, 5}))
	testing.expect_value(t, size_of(Split_Grid), 512)
}

@(test)
a_split_window_follows_the_camera_in_steps_of_whole_snaps :: proc(t: ^testing.T) {
	w: Split_Window
	// The first placement moves the window a whole window, which frees every probe of its level.
	delta := place_split_window(&w, meters(0.3, -0.3, 0), -2)
	testing.expect_value(t, delta, [3]i64{SPLIT_WINDOW, SPLIT_WINDOW, SPLIT_WINDOW})
	for axis in 0 ..< 3 {
		testing.expect_value(t, w.anchor[axis] % SPLIT_SNAP, 0)
	}
	// The camera's cell is in the window's middle, within a snap.
	cell := split_cell(meters(0.3, -0.3, 0), -2)
	testing.expect_value(t, cell, [3]i64{1, -2, 0})
	for axis in 0 ..< 3 {
		offset := cell[axis] - w.anchor[axis]
		testing.expectf(
			t,
			offset >= SPLIT_WINDOW / 2 && offset < SPLIT_WINDOW / 2 + SPLIT_SNAP,
			"axis %d: %d",
			axis,
			offset,
		)
	}
	// Within a snap, the window stays; past it, it moves by whole snaps.
	testing.expect_value(t, place_split_window(&w, meters(0.6, -0.3, 0), -2), [3]i64{})
	delta = place_split_window(&w, meters(6.3, -0.3, 0), -2)
	testing.expect_value(t, delta, [3]i64{SPLIT_SNAP, 0, 0})
	// A teleport moves it past itself, which frees every probe.
	delta = place_split_window(&w, meters(5000, 0, 0), -2)
	testing.expect(t, delta.x >= SPLIT_WINDOW)
}

@(private = "file")
shift_cell :: proc(u: [3]i64, k: u32) -> [3]i64 {
	return {u.x >> k, u.y >> k, u.z >> k}
}

@(test)
a_moved_window_keeps_each_probe_where_it_is_or_frees_it :: proc(t: ^testing.T) {
	// A probe's key after any moves is its cell less the window's first cell, at each cascade, while it is inside.
	w: Split_Window
	exponent := i32(-2)
	camera := meters(0, 0, 0)
	place_split_window(&w, camera, exponent)
	probe := split_cell(meters(1.1, 0.4, -2.2), exponent)
	keys: [MAX_SPLIT_CASCADES]u32
	present: [MAX_SPLIT_CASCADES]bool
	for k in u32(0) ..< MAX_SPLIT_CASCADES {
		u := shift_cell(probe - w.anchor, k)
		keys[k], present[k] = split_key(0, {u32(u.x), u32(u.y), u32(u.z)}), true
	}
	for step in 0 ..< 200 {
		camera = meters(f64(step) * 0.37, f64(step % 7) * 0.5, -f64(step) * 0.21)
		delta := place_split_window(&w, camera, exponent)
		d := [3]i32{i32(delta.x), i32(delta.y), i32(delta.z)}
		for k in u32(0) ..< MAX_SPLIT_CASCADES {
			if !present[k] {
				continue
			}
			keys[k], present[k] = split_rekey(keys[k], k, d)
			u := shift_cell(probe - w.anchor, k)
			limit := i64(SPLIT_WINDOW >> k)
			inside := u.x >= 0 && u.y >= 0 && u.z >= 0 && u.x < limit && u.y < limit && u.z < limit
			testing.expect_value(t, present[k], inside)
			if present[k] {
				testing.expect_value(t, keys[k], split_key(0, {u32(u.x), u32(u.y), u32(u.z)}))
			}
		}
	}
}

@(test)
every_probe_that_a_level_allocates_is_inside_its_window :: proc(t: ^testing.T) {
	// A pixel allocates a level's probes only where the level holds it, within 2 distance cells of the camera, and the
	// gather and the merge look a cell further; the window holds them all wherever the camera is in its snap.
	for params, level in GI_SPLIT_PARAMS {
		reach := i64(2 * params.distance + 2)
		testing.expectf(
			t,
			reach + SPLIT_SNAP < SPLIT_WINDOW / 2,
			"%v reaches %d cells",
			level,
			reach,
		)
		testing.expect(
			t,
			params.levels <= MAX_SPLIT_LEVELS && params.cascades <= MAX_SPLIT_CASCADES,
		)
		testing.expect(
			t,
			params.directions <= 8,
			"the first cascade's probe is one group of the merge",
		)
		for l in 0 ..< i32(params.levels) {
			w: Split_Window
			for x in 0 ..< 40 {
				camera := meters(f64(x) * 1.37 - 20, 3.5, f64(x) * -0.61)
				place_split_window(&w, camera, params.voxel + l)
				cell := split_cell(camera, params.voxel + l)
				for axis in 0 ..< 3 {
					low, high :=
						cell[axis] - reach - w.anchor[axis], cell[axis] + reach - w.anchor[axis]
					testing.expect(t, low >= 0 && high < SPLIT_WINDOW)
				}
			}
		}
	}
}

@(test)
a_render_origin_rebase_moves_no_split_probe :: proc(t: ^testing.T) {
	// The windows follow the camera's world position, not the render origin, which a rebase moves to the camera's
	// 1024 m cell. Across that cell's edge, a window's first cell relative to the camera is exact: it moves by the
	// camera's motion and the window's own, here a snap of 0.25 m cells.
	w: Split_Window
	before, after := meters(1023.75, 3.25, -7.5), meters(1024.25, 3.25, -7.5)
	place_split_window(&w, before, -2)
	min_before := split_window_min(w.anchor, before, -2)
	delta := place_split_window(&w, after, -2)
	testing.expect_value(t, delta, [3]i64{SPLIT_SNAP, 0, 0})
	min_after := split_window_min(w.anchor, after, -2)
	testing.expect_value(t, min_after.x - min_before.x, -0.5 + f32(delta.x) * 0.25)
	testing.expect_value(t, min_before.yz, min_after.yz)
}

@(test)
split_levels_blend_continuously :: proc(t: ^testing.T) {
	distance := f32(4)
	// Nearer than the first level's distance is the first level alone.
	level, blend := split_lod(0, distance, SPLIT_BAND)
	testing.expect_value(t, level, 0)
	testing.expect_value(t, blend, 0)
	// Each level blends into the next over the last half of its distances, so the weights meet at every boundary.
	previous := f32(0)
	previous_level := u32(0)
	for i in 0 ..< 400 {
		r := f32(i) * 0.25
		level, blend = split_lod(r, distance, SPLIT_BAND)
		// The next level's weight, counted from the first.
		weight := f32(level) + blend
		testing.expectf(
			t,
			weight >= previous - 1e-4 && weight - previous < 0.2,
			"at %f: %f after %f",
			r,
			weight,
			previous,
		)
		testing.expect(t, level >= previous_level)
		previous, previous_level = weight, level
	}
	level, blend = split_lod(distance * 1.25, distance, SPLIT_BAND)
	testing.expect_value(t, level, 0)
	testing.expect_value(t, blend, 0)
	level, blend = split_lod(distance * 1.75, distance, SPLIT_BAND)
	testing.expect_value(t, level, 0)
	testing.expect(t, blend > 0 && blend < 1)
}

@(test)
a_hit_splits_into_the_cascade_whose_interval_holds_it :: proc(t: ^testing.T) {
	for directions in ([]u32{4, 6, 8}) {
		first := split_interval(directions) * 0.25
		testing.expect(
			t,
			abs(split_interval(directions) - f32(directions) / math.sqrt(f32(4 * math.PI))) < 1e-6,
		)
		testing.expect_value(t, split_hit_cascade(first * 0.01, first), 0)
		testing.expect_value(t, split_hit_cascade(first * 0.99, first), 0)
		for k in u32(1) ..< 6 {
			end := first * math.pow(4, f32(k))
			testing.expect_value(t, split_hit_cascade(end * 0.98, first), k)
			testing.expect_value(t, split_hit_cascade(end * 1.02, first), k + 1)
		}
	}
}

@(test)
the_split_layout_fits_its_buffers_and_dispatches :: proc(t: ^testing.T) {
	budget := [Quality_Level]int {
		.Low    = 32 << 20,
		.Medium = 64 << 20,
		.High   = 128 << 20,
		.Ultra  = 448 << 20,
	}
	for params, level in GI_SPLIT_PARAMS {
		l := split_layout(params)
		for k in 0 ..< params.cascades {
			c := l.cascades[k]
			testing.expect(t, c.entries >= 2 * c.slots && c.entries & (c.entries - 1) == 0)
			testing.expect_value(t, c.side, params.directions << k)
			// The merge's groups for a full cascade fit one dispatch's rows.
			groups := c.slots * c.chunks
			testing.expect(t, groups <= 65535 * 65535)
		}
		testing.expect_value(t, l.cascades[0].chunks, 1)
		testing.expect(t, u64(l.bins) * SPLIT_ACCUM_SIZE < 1 << 32)
		testing.expect(t, split_groups(max(l.bins, l.slots)).y <= 65535)
		bytes := split_bytes(params)
		testing.expectf(t, bytes <= budget[level], "%v takes %d MB", level, bytes >> 20)
	}
}

@(test)
each_pixel_of_a_tile_traces_in_turn :: proc(t: ^testing.T) {
	for tile in ([][2]u32{{1, 1}, {2, 1}, {2, 2}, {4, 4}}) {
		count := tile.x * tile.y
		seen := make([]bool, count, context.temp_allocator)
		for frame in u32(7) ..< 7 + count {
			r := split_rotation(frame, tile)
			testing.expect(t, r.x < tile.x && r.y < tile.y)
			seen[r.y * tile.x + r.x] = true
		}
		for s in seen {
			testing.expect(t, s)
		}
	}
	// Ultra's ray for each pixel at 4K is more than hit shading takes, so its tile widens.
	tile, tiles := split_tile({3840, 2160}, GI_SPLIT_PARAMS[.Ultra])
	testing.expect_value(t, tile, [2]u32{2, 1})
	testing.expect(t, tiles.x * tiles.y <= MAX_HIT_RAYS)
	tile, _ = split_tile({2560, 1440}, GI_SPLIT_PARAMS[.Ultra])
	testing.expect_value(t, tile, [2]u32{1, 1})
	free_all(context.temp_allocator)
}

@(test)
a_split_table_finds_every_key_within_its_probing :: proc(t: ^testing.T) {
	// The cells of a floor and a wall, as a level's probes are, at half the table's entries.
	l := split_layout(GI_SPLIT_PARAMS[.High])
	c := l.cascades[0]
	entries := make([]u32, c.entries, context.temp_allocator)
	inserted, longest := u32(0), 0
	outer: for z in u32(100) ..< 400 {
		for x in u32(100) ..< 400 {
			for y in ([]u32{256, 256 + (x + z) % 3}) {
				if inserted == c.slots {
					break outer
				}
				key := split_key(0, {x, y, z})
				at := split_hash(key) & (c.entries - 1)
				steps := 0
				for entries[at] != 0 && entries[at] != key {
					at = (at + 1) & (c.entries - 1)
					steps += 1
				}
				if entries[at] == 0 {
					entries[at] = key
					inserted += 1
				}
				longest = max(longest, steps)
			}
		}
	}
	testing.expect_value(t, inserted, c.slots)
	testing.expectf(t, longest < 32, "a key needs %d steps", longest)
	free_all(context.temp_allocator)
}

@(test)
the_split_cascades_run_on_the_compute_queue_and_pass_validation :: proc(t: ^testing.T) {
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
		gpu_create_accel            = null.create_accel,
		gpu_destroy_accel           = null.destroy_accel,
		gpu_create_compute_pipeline = null.create_compute_pipeline,
		gpu_destroy_pipeline        = null.destroy_pipeline,
		gpu_create_sampler          = null.create_sampler,
		gpu_destroy_sampler         = null.destroy_sampler,
	}
	r := new(Renderer)
	defer free(r)
	r.platform = &platform
	r.caps.ray_query = true
	code := []byte{1}
	gi := &r.gi
	split := &gi.split
	pipelines := []^Shader_Pipeline {
		&r.ray_scene.bin_pipeline,
		&r.ray_scene.fallback,
		&gi.trace,
		&gi.merge,
		&gi.gather,
		&gi.lit,
		&gi.probes.reset,
		&gi.probes.trace,
		&gi.probes.light,
		&gi.probes.screen,
		&gi.probes.update,
		&split.table,
		&split.trace,
		&split.deposit,
		&split.merge,
		&split.gather,
		&r.ao.depth,
		&r.ao.searches[.Gtao],
		&r.ao.denoise,
	}
	for p in pipelines {
		p.pipeline = platform.gpu_create_compute_pipeline({compute = code, label = "test"})
	}
	defer for p in ([]^Shader_Pipeline{&r.ao.depth, &r.ao.searches[.Gtao], &r.ao.denoise}) {
		destroy_shader_pipeline(p, &platform)
	}
	r.blue_noise.texture = platform.gpu_create_texture(
		{
			size = {BLUE_NOISE_SIZE, BLUE_NOISE_SIZE},
			layers = BLUE_NOISE_SLICES,
			format = .RGBA8_Unorm,
			usage = {.Sampled, .Storage},
			label = "noise",
		},
		nil,
	)
	defer platform.gpu_destroy_texture(r.blue_noise.texture)
	r.ray_scene.accel = platform.gpu_create_accel(
		{kind = .Top, max_instances = 4, label = "test scene"},
	)
	defer ray_scene_destroy(&r.ray_scene, &platform)
	defer gi_destroy(gi, &platform)
	instances := platform.gpu_create_buffer(
		{size = 1024, usage = {.Storage}, label = "instances"},
		nil,
	)
	defer platform.gpu_destroy_buffer(instances)
	exposure := platform.gpu_create_buffer(
		{size = 16, usage = {.Storage}, label = "exposure"},
		nil,
	)
	defer platform.gpu_destroy_buffer(exposure)
	cache: Texture_Cache
	defer cache_destroy(&cache, &platform)

	run_frame :: proc(
		t: ^testing.T,
		r: ^Renderer,
		cache: ^Texture_Cache,
		instances, exposure: gpu.Buffer,
		settings: Gi_Settings,
		camera: ecs.World_Position,
		view := Debug_View.Lit,
	) -> (
		passes: map[string]int,
	) {
		platform := r.platform
		g := begin(platform, cache)
		f := new(Frame, platform.frame_allocator)
		f^ = {
			renderer = r,
			state = &r.view,
			graph = &g,
			size = {64, 32},
			view = {position = camera},
			debug_view = view,
		}
		f.lights = new(Light_Frame, platform.frame_allocator)
		f.post = new(Post_Frame, platform.frame_allocator)
		f.depth = create_texture(&g, {size = f.size, format = DEPTH_FORMAT, label = "depth"})
		f.normals = create_texture(&g, {size = f.size, format = .RG16_Float, label = "normals"})
		f.velocity = create_texture(&g, {size = f.size, format = .RG16_Float, label = "velocity"})
		f.roughness = create_texture(
			&g,
			{size = f.size, format = ROUGHNESS_FORMAT, label = "roughness"},
		)
		prepass := add_render_pass(&g, "prepass", proc(_: ^Pass_Context) {}, nil)
		depth(&g, prepass, f.depth, .Clear)
		color(&g, prepass, f.normals, .Clear)
		color(&g, prepass, f.velocity, .Clear)
		color(&g, prepass, f.roughness, .Clear)
		f.exposure = import_buffer(&g, exposure)
		sf := new(Scene_Frame, platform.frame_allocator)
		f.scene_frame = sf
		// The camera's views: the camera's, the view model's and the late view's, with the prepasses' copies of the
		// camera's (see camera_constants).
		sf.view_constants = make([]gpu.Upload, 3, platform.frame_allocator)
		sf.occluding, sf.late_view = true, 2
		for &c in sf.view_constants {
			c, _ = platform.gpu_upload(size_of(Frame_Constants), gpu.PASS_CONSTANTS_ALIGN)
			(^Frame_Constants)(raw_data(c.data))^ = {}
		}
		for pass in ([]Camera_Pass{.Early, .Late}) {
			sf.camera_passes[pass], _ = platform.gpu_upload(
				size_of(Frame_Constants),
				gpu.PASS_CONSTANTS_ALIGN,
			)
			(^Frame_Constants)(raw_data(sf.camera_passes[pass].data))^ = {}
		}
		sf.camera_passes[.Forward] = sf.view_constants[sf.late_view]
		sf.instances = import_buffer(&g, instances)
		sf.hit_instances, _ = platform.gpu_upload(size_of(Hit_Instance), 16)
		sf.hit_submeshes, _ = platform.gpu_upload(size_of(Hit_Submesh), 16)
		sf.hit_instance_count = 1
		sf.hit_bins = {0}
		begin_gi(f, settings, {})
		testing.expect(t, f.gi != nil)
		if f.gi == nil {
			return
		}
		// The ambient occlusion takes the prepass's marks, and makes its untraced levels, only for a technique whose
		// reach is short of the radius: the split cascades, even in a frame that gives way to the screen cascades.
		add_ao_passes(f, {technique = .Gtao, level = .Low})
		testing.expect(t, f.ao != nil)
		if f.ao == nil {
			return
		}
		marked := settings.technique == .Split_Cascades
		testing.expect_value(t, f.ao.marks, marked ? f.roughness : 0)
		for level in f.ao.untraced {
			testing.expect_value(t, level != 0, marked)
		}
		// The screen cascades trace no world, so their frame requests no ray scene.
		if f.ray_scene != nil {
			f.ray_scene.accel = import_accel(&g, r.ray_scene.accel)
		}
		add_gi_world_probes(f)
		// The camera's views take the world probes that the frame updates, whose irradiance their transparent surfaces'
		// reflection probes take, and so does each copy of the camera's.
		for c in ([]gpu.Upload{sf.view_constants[0], sf.view_constants[1], sf.view_constants[2], sf.camera_passes[.Early], sf.camera_passes[.Late]}) {
			constants := (^Frame_Constants)(raw_data(c.data))
			testing.expect_value(t, constants.world_probes, u32(f.gi.probes != nil))
			if f.gi.probes != nil {
				testing.expect_value(
					t,
					constants.world_probe_grid,
					gpu.read_index(f.gi.probes.upload.buffer),
				)
				testing.expect_value(
					t,
					constants.world_probe_grid_offset,
					f.gi.probes.upload.offset,
				)
			}
		}
		set_ao_reach(f, add_gi_passes(f))
		// The ambient occlusion's reach follows the technique that ran: the split cascades' cells, or the radius in a
		// frame that took the screen cascades, whose rays trace no contacts.
		full := Ao_Reach {
			meters = DEFAULT_AO_RADIUS,
		}
		if passes_split(&g) {
			testing.expect_value(
				t,
				f.ao.constants.reach,
				ao_reach(.Split_Cascades, settings.level, DEFAULT_AO_RADIUS),
			)
			testing.expect(t, f.ao.constants.reach != full)
		} else {
			testing.expect_value(t, f.ao.constants.reach, full)
		}
		// The forward pass reads the light on the graphics queue.
		p := add_compute_pass(&g, "forward", proc(_: ^Pass_Context) {}, nil)
		read(&g, p, f.gi_diffuse)
		read(&g, p, f.gi_specular)
		read(&g, p, f.ambient_occlusion)
		keep_pass(&g, p)
		// The debug view reads the probes' view, which the gather draws only while the view is on.
		testing.expect_value(t, f.gi.probe_view != 0, view == .Gi_Probes && passes_split(&g))
		if f.gi.probe_view != 0 {
			p = add_compute_pass(&g, "debug view", proc(_: ^Pass_Context) {}, nil)
			read(&g, p, f.gi.probe_view)
			keep_pass(&g, p)
		}
		passes = make(map[string]int, platform.frame_allocator)
		for node in g.passes {
			passes[node.name] += 1
		}
		testing.expect(t, execute(&g), "the frame did not execute")
		return
	}

	settings := Gi_Settings {
		technique = .Split_Cascades,
		level     = .Low,
	}
	for frame in 0 ..< 3 {
		camera := meters(10.5 + 3 * f64(frame), 2, -3)
		passes := run_frame(t, r, &cache, instances, exposure, settings, camera)
		testing.expectf(
			t,
			passes["gi split gather"] == 1,
			"frame %d did not run the split cascades",
			frame,
		)
		// New storage is cleared once.
		testing.expect_value(t, passes["gi split clear"], frame == 0 ? 1 : 0)
		testing.expect_value(t, passes["gi split merge"], int(GI_SPLIT_PARAMS[.Low].cascades))
		testing.expect_value(t, passes["gi split light"], 1)
		testing.expect_value(t, passes["gi split stats"], 1)
		// The world probes update with them, which the camera's views take.
		testing.expect_value(t, passes["gi probe update"], 1)
		testing.expect_value(t, passes["gi trace"], 0)
		testing.expect_value(t, passes["gtao depth"], 1)
		free_all(platform.frame_allocator)
	}
	testing.expect_value(t, r.view.gi.split.stats_ring.next, 3 % READBACK_COPIES)
	// New storage starts each cascade at the longest lifetime.
	testing.expect_value(t, r.view.gi.split.lifetimes[0], SPLIT_LIFETIME)

	// With the Gi_Probes debug view, the gather draws the probes too.
	passes := run_frame(t, r, &cache, instances, exposure, settings, meters(16, 2, -3), .Gi_Probes)
	testing.expect_value(t, passes["gi split gather"], 1)
	free_all(platform.frame_allocator)
	testing.expect_value(t, r.view.gi.split.params, GI_SPLIT_PARAMS[.Low])

	// Another level makes its own storage, which is cleared.
	settings.level = .High
	passes = run_frame(t, r, &cache, instances, exposure, settings, meters(0, 0, 0))
	testing.expect_value(t, passes["gi split gather"], 1)
	testing.expect_value(t, passes["gi split clear"], 1)
	testing.expect_value(t, r.view.gi.split.params, GI_SPLIT_PARAMS[.High])
	free_all(platform.frame_allocator)

	// The screen cascades count every occluder to the radius, so the frame makes no untraced levels.
	passes = run_frame(
		t,
		r,
		&cache,
		instances,
		exposure,
		{technique = .Screen_Cascades, level = .Low},
		meters(0, 0, 0),
	)
	testing.expect_value(t, passes["gi trace"], 1)
	testing.expect_value(t, passes["gtao depth"], 1)
	free_all(platform.frame_allocator)

	// Without the split's pipelines, the frame takes the screen cascades.
	destroy_shader_pipeline(&split.gather, &platform)
	passes = run_frame(t, r, &cache, instances, exposure, settings, meters(0, 0, 0))
	testing.expect_value(t, passes["gi split gather"], 0)
	testing.expect_value(t, passes["gi trace"], 1)
	free_all(platform.frame_allocator)
}

// passes_split is whether a graph has the split cascades' gather.
@(private = "file")
passes_split :: proc(g: ^Graph) -> bool {
	for node in g.passes {
		if node.name == "gi split gather" {
			return true
		}
	}
	return false
}

@(test)
the_split_stats_are_the_newest_copy_that_came_back :: proc(t: ^testing.T) {
	sync.guard(&backend_lock)
	testing.expect(t, null.init(nil, {64, 32}))
	defer null.shutdown()
	platform := core.Platform_API {
		heap_allocator       = runtime.heap_allocator(),
		gpu_create_buffer    = null.create_buffer,
		gpu_destroy_buffer   = null.destroy_buffer,
		gpu_destroy_texture  = null.destroy_texture,
		gpu_read_buffer      = null.read_buffer,
		gpu_destroy_pipeline = null.destroy_pipeline,
		gpu_create_sampler   = null.create_sampler,
		gpu_destroy_sampler  = null.destroy_sampler,
	}
	r := new(Renderer)
	defer free(r)
	r.platform = &platform
	s := &r.view.gi.split
	defer gi_split_state_destroy(s, &platform)
	s.layout = split_layout(GI_SPLIT_PARAMS[.High])
	testing.expect(
		t,
		ensure_readback_ring(
			&s.stats_ring,
			&platform,
			MAX_SPLIT_CASCADES * SPLIT_COUNTERS_SIZE,
			"test",
		),
	)

	// Each cascade's counters: free slots, slots taken, active slots and dropped keys, in a frame's copy, as its commit
	// leaves the ring (see a_readback_ring_shows_what_the_frames_that_executed_copied).
	tally :: proc(s: ^Gi_Split_State, active, dropped: u32) {
		ring := &s.stats_ring
		data, _ := null.read_buffer(ring.copies[ring.next])
		counters := mem.slice_data_cast([]u32, data)
		for c in 0 ..< MAX_SPLIT_CASCADES {
			counters[c * 4 + 2], counters[c * 4 + 3] = active + u32(c), dropped
		}
		mark_readback_copied(ring, ring.next)
	}
	// The newest copy is kept, with each cascade's slots.
	tally(s, 70, 3)
	read_gi_split_stats(r, &r.view)
	stats := gi_split_stats(r)
	testing.expect_value(t, stats.count, 4)
	testing.expect_value(
		t,
		stats.cascades[0],
		Split_Cascade_Stats{active = 70, slots = 16384, dropped = 3},
	)
	testing.expect_value(
		t,
		stats.cascades[3],
		Split_Cascade_Stats{active = 73, slots = 256, dropped = 3},
	)

	// A frame without the split cascades empties them, even when an older copy comes back then.
	tally(s, 90, 0)
	s.stats_ring.copied = false
	read_gi_split_stats(r, &r.view)
	testing.expect_value(t, gi_split_stats(r), Gi_Split_Stats{})
}

@(test)
a_split_cascade_keeps_its_probes_until_its_slots_run_short :: proc(t: ^testing.T) {
	roomy := Split_Cascade_Stats {
		active = 100,
		slots  = 1024,
	}
	between := Split_Cascade_Stats {
		active = 800,
		slots  = 1024,
	}
	full := Split_Cascade_Stats {
		active = 1000,
		slots  = 1024,
	}
	dropping := Split_Cascade_Stats {
		active  = 100,
		slots   = 1024,
		dropped = 1,
	}

	// With room, it stays at its longest. A key that found no room, however few, halves it.
	testing.expect_value(t, split_lifetime(SPLIT_LIFETIME, roomy), SPLIT_LIFETIME)
	testing.expect_value(t, split_lifetime(400, dropping), 200)
	// A table that is nearly full, or between that and room, holds it: it frees nothing early, and does not grow into
	// dropping.
	testing.expect_value(t, split_lifetime(400, full), 400)
	testing.expect_value(t, split_lifetime(400, between), 400)
	// Without stats, as when the split did not run last frame, it holds too.
	testing.expect_value(t, split_lifetime(400, {}), 400)

	// It grows no faster than a probe ages, so growing frees no probe that was alive.
	testing.expect_value(t, split_lifetime(400, roomy), 401)

	// One that drops keys after a turn frees the probes behind the camera within a few frames, and ends at the
	// shortest; one with room again returns to the longest.
	lifetime := u32(SPLIT_LIFETIME)
	frames := 0
	for lifetime > SPLIT_MIN_LIFETIME {
		lifetime = split_lifetime(lifetime, dropping)
		frames += 1
	}
	testing.expect(t, frames <= 8)
	testing.expect_value(t, split_lifetime(lifetime, dropping), SPLIT_MIN_LIFETIME)
	for _ in 0 ..< SPLIT_LIFETIME {
		lifetime = split_lifetime(lifetime, roomy)
	}
	testing.expect_value(t, lifetime, SPLIT_LIFETIME)
}

@(test)
a_frame_that_loses_the_split_cascades_warns_once :: proc(t: ^testing.T) {
	Warnings :: struct {
		count: int,
		text:  string,
	}
	warnings: Warnings
	defer delete(warnings.text)
	runner := context.logger
	context.logger = {
		procedure = proc(
			data: rawptr,
			level: runtime.Logger_Level,
			text: string,
			_: runtime.Logger_Options,
			_ := #caller_location,
		) {
			w := (^Warnings)(data)
			if level == .Warning {
				w.count += 1
				// The text is in the logger's temporary buffer, which the test's own formatting reuses.
				delete(w.text)
				w.text = strings.clone(text)
			}
		},
		data = &warnings,
		lowest_level = .Warning,
	}
	r := new(Renderer)
	defer free(r)
	f := Frame {
		renderer = r,
		state    = &r.view,
		gi       = &Gi_Frame{settings = {technique = .Split_Cascades}},
	}
	// Waiting for its first frame is not losing it.
	note_split_fallback(&f, false)
	count_while_waiting := warnings.count
	note_split_fallback(&f, true)
	note_split_fallback(&f, false)
	count_after_loss := warnings.count
	reason := warnings.text
	note_split_fallback(&f, false)
	count_later := warnings.count
	// A frame that asks for the screen cascades has not lost anything.
	note_split_fallback(&f, true)
	f.gi.settings.technique = .Screen_Cascades
	note_split_fallback(&f, false)
	count_by_choice := warnings.count
	context.logger = runner
	testing.expect_value(t, count_while_waiting, 0)
	testing.expect_value(t, count_after_loss, 1)
	testing.expect_value(
		t,
		reason,
		"gi: the split cascades gave way to the screen cascades: the world probes did not run",
	)
	testing.expect_value(t, count_later, 1)
	testing.expect_value(t, count_by_choice, 1)
}
