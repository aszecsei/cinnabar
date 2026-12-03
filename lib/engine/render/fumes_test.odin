package render

import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:testing"

import "cinnabar:core"
import format "cinnabar:engine/asset/format"
import "cinnabar:engine/ecs"

// A sequence of 4 frames at 2 frames a second, so each frame shows for half a second and the sequence lasts 2.
@(test)
a_sequence_shows_the_frame_of_its_time_by_its_end_rule :: proc(t: ^testing.T) {
	Case :: struct {
		end:     format.Fume_End,
		seconds: f64,
		frame:   u32,
		shown:   bool,
	}
	cases := []Case {
		{.Loop, 0, 0, true},
		{.Loop, 0.49, 0, true},
		{.Loop, 0.5, 1, true},
		{.Loop, 1.99, 3, true},
		{.Loop, 2, 0, true},
		{.Loop, 5.25, 2, true},
		{.Hold, 1.5, 3, true},
		{.Hold, 100, 3, true},
		{.Clear, 1.99, 3, true},
		{.Clear, 2, 0, false},
		// A time before the start, or that is not a number, is the start.
		{.Loop, -3, 0, true},
		{.Clear, math.nan_f64(), 0, true},
	}
	for c in cases {
		frame, shown := fume_frame_at(c.seconds, 2, 4, c.end)
		testing.expectf(
			t,
			frame == c.frame && shown == c.shown,
			"%v at %v s: frame %d (%v), not %d (%v)",
			c.end,
			c.seconds,
			frame,
			shown,
			c.frame,
			c.shown,
		)
	}
}

@(test)
a_fumes_clock_steps_in_play_and_for_a_selected_renderer_in_edit :: proc(t: ^testing.T) {
	// In Edit the world's time is 0: only the renderer that the editor plays steps, by the host's time. In Play every
	// renderer steps by the world's.
	testing.expect_value(t, fume_step_delta(0, 0.016, false), 0)
	testing.expect_value(t, fume_step_delta(0, 0.016, true), 0.016)
	testing.expect_value(t, fume_step_delta(0.02, 0.016, false), 0.02)
	testing.expect_value(t, fume_step_delta(0.02, 0.016, true), 0.02)

	guid := format.Guid {
		0 = 7,
	}
	renderer := Fume_Renderer {
		fume       = guid,
		time       = 0.25,
		rate_scale = 2,
	}
	slot: Fume_Slot
	// A sequence of 2 seconds that loops: it shows its time plus what it played, at twice the rate.
	testing.expect_value(t, step_fume_slot(&slot, renderer, 1, 2, .Loop, 0), 0.25)
	testing.expect_value(t, step_fume_slot(&slot, renderer, 1, 2, .Loop, 0.5), 1.25)
	// It keeps its time within a turn.
	testing.expect_value(t, step_fume_slot(&slot, renderer, 1, 2, .Loop, 0.5), 0.25)
	testing.expect_value(t, slot.played, 0)
	step_fume_slot(&slot, renderer, 1, 2, .Loop, 0.25)
	// A new version of the blob, or a new time, starts it again.
	testing.expect_value(t, step_fume_slot(&slot, renderer, 2, 2, .Loop, 0), 0.25)
	step_fume_slot(&slot, renderer, 2, 2, .Loop, 0.25)
	renderer.time = 1
	testing.expect_value(t, step_fume_slot(&slot, renderer, 2, 2, .Loop, 0), 1)
	// Paused, it shows its time, and plays from it again.
	step_fume_slot(&slot, renderer, 2, 2, .Loop, 0.25)
	renderer.paused = true
	testing.expect_value(t, step_fume_slot(&slot, renderer, 2, 2, .Loop, 0.25), 1)
	renderer.paused = false
	testing.expect_value(t, step_fume_slot(&slot, renderer, 2, 2, .Loop, 0.25), 1.5)
	// A sequence that ends stops counting at its end, and a rate scale of 0 is 1.
	renderer.rate_scale = 0
	renderer.time = 0
	testing.expect_value(t, step_fume_slot(&slot, renderer, 2, 2, .Clear, 5), 2)
	testing.expect_value(t, step_fume_slot(&slot, renderer, 2, 2, .Clear, 5), 2)
	// A clock that stops at the end of a sequence that clears shows no frame there, though 123 / 30 × 30 rounds to
	// below 123.
	seconds := step_fume_slot(&slot, renderer, 2, fume_duration(123, 30), .Clear, 10)
	_, shown := fume_frame_at(seconds, 30, 123, .Clear)
	testing.expect(t, !shown, "the sequence did not clear at its end")
	// A preview's clock stays at the end for its rest, and then plays the sequence again.
	testing.expect_value(t, step_fume_slot(&slot, renderer, 3, 2, .Clear, 1.5, 1), 1.5)
	testing.expect_value(t, step_fume_slot(&slot, renderer, 3, 2, .Clear, 0.75, 1), 2)
	testing.expect_value(t, step_fume_slot(&slot, renderer, 3, 2, .Hold, 1, 1), 0.25)
}

@(test)
a_box_sets_the_tiles_that_it_covers :: proc(t: ^testing.T) {
	// A view of 256 x 128 pixels, 8 x 4 tiles, along +z with a field of view of 90 degrees.
	view := View {
		rotation   = 1,
		projection = Perspective{math.PI / 2, 0.05},
	}
	size := [2]u32{256, 128}
	deep := view_projection(view, 2)
	projection := projection_constants(view, 2)
	box :: proc(center: [3]f32) -> (corners: [8][3]f32) {
		for &c, i in corners {
			c = center + {(i & 1) != 0 ? 1 : -1, (i & 2) != 0 ? 1 : -1, (i & 4) != 0 ? 1 : -1}
		}
		return
	}
	tiles :: proc(
		view_projection: matrix[4, 4]f32,
		projection: View_Projection,
		size: [2]u32,
		center: [3]f32,
	) -> Fume_Tiles {
		return fume_box_tiles(view_projection, 1, projection, size, box(center))
	}
	// A box of 2 m at 10 m covers the pixels from about 121 to 135 across and 57 to 71 down, and a pixel more.
	testing.expect_value(
		t,
		tiles(deep, projection, size, {0, 0, 10}),
		Fume_Tiles(Fume_Tile_Rect{{3, 1}, {4, 2}}),
	)
	// Across the near plane, every tile; behind it, or to a side of the view, none.
	testing.expect_value(
		t,
		tiles(deep, projection, size, {0, 0, 0.5}),
		Fume_Tiles(Fume_Every_Tile{}),
	)
	testing.expect(t, tiles(deep, projection, size, {0, 0, -5}) == nil)
	testing.expect(t, tiles(deep, projection, size, {100, 0, 10}) == nil)
	// An orthographic view 4 m high projects a box across its near plane as any other: x from -1 to 1 m is pixels 96 to
	// 160, and y pixels 32 to 96, and a pixel more.
	flat := View {
		rotation = 1,
		projection = Orthographic{height = 4, near = 0.05, far = 100},
	}
	testing.expect_value(
		t,
		tiles(view_projection(flat, 2), projection_constants(flat, 2), size, {0, 0, 0.5}),
		Fume_Tiles(Fume_Tile_Rect{{2, 0}, {5, 3}}),
	)

	// Record 33's bit is the second of its tiles' second words.
	bits := make([]u32, 8 * 4 * FUME_TILE_WORDS, context.temp_allocator)
	set_fume_tile_bits(bits, {8, 4}, Fume_Tile_Rect{{3, 1}, {4, 2}}, 33)
	set := 0
	for word, i in bits {
		if word != 0 {
			set += 1
			tile := u32(i / FUME_TILE_WORDS)
			testing.expect(t, i % FUME_TILE_WORDS == 1 && word == 2)
			testing.expect(t, tile % 8 >= 3 && tile % 8 <= 4 && tile / 8 >= 1 && tile / 8 <= 2)
		}
	}
	testing.expect_value(t, set, 4)
	set_fume_tile_bits(bits, {8, 4}, Fume_Every_Tile{}, 0)
	for i := 0; i < len(bits); i += FUME_TILE_WORDS {
		testing.expect(t, bits[i] & 1 == 1)
	}
}

// A record maps the corner lattice point of its frame's grid to 0, and a voxel along the fume's x to 1 along the grid's
// x, under a pose that is turned and scaled unevenly, relative to a camera elsewhere.
@(test)
a_fume_record_maps_the_world_to_its_frames_grid :: proc(t: ^testing.T) {
	camera := ecs.position_offset({}, {10, -3, 7})
	pose := ecs.Transform {
		position = ecs.position_offset({}, {1, 2, 3}),
		rotation = linalg.quaternion_angle_axis_f32(math.PI / 2, {0, 1, 0}),
		scale    = {2, 1, 0.5},
	}
	s := Fume_Shown {
		pose = pose,
		frame = {origin = {4, -8, 16}, bounds_min = {1, -2, 4}, bounds_max = {2, 0, 5}},
		voxel = 0.25,
	}
	record, ok := fume_record(s, camera)
	testing.expect(t, ok)
	// A place in the fume's space, in meters, relative to the camera, and that place in the frame's grid.
	world :: proc(pose: ecs.Transform, camera: ecs.World_Position, local: [3]f32) -> [3]f32 {
		return(
			ecs.position_sub(pose.position, camera) +
			linalg.quaternion128_mul_vector3(pose.rotation, local * pose.scale) \
		)
	}
	grid :: proc(record: Fume_Record, p: [3]f32) -> (v: [3]f32) {
		for k in 0 ..< 3 {
			v[k] = linalg.dot(record.to_grid[k].xyz, p) + record.to_grid[k].w
		}
		return
	}
	corner := [3]f32{4, -8, 16} * 0.25
	near :: proc(a, b: [3]f32) -> bool {
		return linalg.length(a - b) < 1e-4
	}
	testing.expectf(
		t,
		near(grid(record, world(pose, camera, corner)), 0),
		"%v",
		grid(record, world(pose, camera, corner)),
	)
	testing.expect(t, near(grid(record, world(pose, camera, corner + {0.25, 0, 0})), {1, 0, 0}))
	testing.expect(t, near(grid(record, world(pose, camera, corner + {0, 0, 0.25})), {0, 0, 1}))
	testing.expect(t, near(record.grid_min, {0, 0, 0}) && near(record.grid_max, {4, 8, 4}))
	// The march steps by the voxel along the smallest scale, in meters of the world.
	testing.expect_value(t, record.voxel, 0.125)
}

// A click on smoke picks the volume at the step where the march's coverage reaches TRANSPARENT_ID_CUTOFF, as a glass's
// opacity does: a thin volume in front of a dense one picks the dense one, at the step where it starts; a ray whose
// coverage stays under the cutoff picks nothing, so the click goes to what is behind; and glass in front, which dims
// every step's weight, moves the pick deeper.
@(test)
a_pick_is_the_volume_where_the_coverage_reaches_the_cutoff :: proc(t: ^testing.T) {
	// A ray's steps of one meter, each the extinction of the four volumes there, with the other surfaces'
	// transmittance in front of every step at others, as the march takes them where they are even.
	march :: proc(steps: [][4]f32, others: f32) -> (Fume_March, Fume_Pick) {
		m := FUME_MARCH_START
		pick: Fume_Pick
		for sigmas, i in steps {
			tau := sigmas[0] + sigmas[1] + sigmas[2] + sigmas[3]
			fume_march_step(&m, tau, 0, f32(i), others, {1, 1, 1})
			fume_pick_step(&pick, m, fume_dominant(sigmas), f32(i))
		}
		fume_march_flush(&m, {0, 0, 0, 1}, 1)
		return m, pick
	}
	thin := [4]f32{0.0002, 0, 0, 0}
	dense := [4]f32{0.0001, 0.5, 0, 0}
	m, pick := march({thin, thin, thin, dense, dense}, 1)
	testing.expect(t, fume_pick_kept(pick, m))
	testing.expect_value(t, pick, Fume_Pick{record = 2, t = 3})

	m, pick = march({thin, thin, thin, thin}, 1)
	testing.expectf(t, m.coverage < TRANSPARENT_ID_CUTOFF, "thin smoke covers %v", m.coverage)
	testing.expect(t, !fume_pick_kept(pick, m))
	testing.expect_value(t, pick.record, 0)

	// Even smoke reaches the cutoff at its second step alone, and at its fourth behind glass that lets half through.
	even := [4]f32{0, 0, 0.002, 0}
	m, pick = march({even, even, even, even, even}, 1)
	testing.expect(t, fume_pick_kept(pick, m))
	testing.expect_value(t, pick, Fume_Pick{record = 3, t = 1})
	m, pick = march({even, even, even, even, even}, 0.5)
	testing.expect(t, fume_pick_kept(pick, m))
	testing.expect_value(t, pick, Fume_Pick{record = 3, t = 3})

	// The volume with the most of a sample's extinction, and the first where they tie.
	testing.expect_value(t, fume_dominant({0.1, 0.3, 0, 0.2}), 1)
	testing.expect_value(t, fume_dominant({0.2, 0.2, 0, 0}), 0)
	testing.expect_value(t, fume_dominant({0, 0, 0, 0.4}), 3)
}

// The march's weights add up to its coverage, one minus the volume's own transmittance for the optical depth that it adds
// to b0, also when it stops behind most of the volume. So the composite gives the scene through the volume plus the
// volume's light, and with a glass in front, the glass over the volume over the scene, with no error from the moments.
@(test)
the_marchs_weights_add_up_to_one_minus_its_transmittance :: proc(t: ^testing.T) {
	// The composite, as transparency_composite.hlsl has it: the scene dimmed by b0, and the sum's light over its coverage
	// in the rest.
	composite :: proc(scene: [3]f32, b0: f32, sum: [4]f32) -> [3]f32 {
		through := math.exp(-b0)
		return scene * through + sum.rgb / sum.a * (1 - through)
	}
	// A ray's steps, which stop as fume_march.hlsl's do behind FUME_MIN_TRANSMITTANCE of the volume, with the other
	// surfaces' transmittance in front of every step at others, and no air or fog.
	march :: proc(taus: []f32, others: f32) -> Fume_March {
		m := FUME_MARCH_START
		for tau, i in taus {
			if m.own <= 0.01 {
				break
			}
			fume_march_step(&m, tau, -0.5 + 0.1 * f32(i), f32(i), others, {0.8, 0.6, 0.4})
		}
		fume_march_flush(&m, {0, 0, 0, 1}, 1)
		return m
	}
	near :: proc(a, b: [3]f32) -> bool {
		return linalg.length(a - b) < 1e-5
	}
	scene := [3]f32{0.2, 0.5, 0.9}
	runs := [][]f32 {
		// Thin smoke, then dense smoke with a step in a gap, then smoke that the march stops in after two steps.
		{0.01, 0.02, 0.005},
		{0.5, 1.5, 0, 2, 0.25},
		{3, 3, 3, 3},
	}
	for taus in runs {
		alone := march(taus, 1)
		testing.expectf(
			t,
			abs(alone.coverage - (1 - math.exp(-alone.b0))) < 1e-5 &&
			abs(alone.coverage - (1 - alone.own)) < 1e-5,
			"%v: a coverage of %v for b0 %v",
			taus,
			alone.coverage,
			alone.b0,
		)
		behind := scene * math.exp(-alone.b0) + alone.light
		testing.expect(
			t,
			near(
				composite(
					scene,
					alone.b0,
					{alone.light.r, alone.light.g, alone.light.b, alone.coverage},
				),
				behind,
			),
		)

		// A glass of opacity a and color c in front: every step takes its transmittance from the moments, and the glass
		// adds its light and opacity to the sum, and its optical depth to b0.
		a, c := f32(0.4), [3]f32{1, 0.1, 0}
		glass := march(taus, 1 - a)
		sum := [4]f32 {
			c.r * a + glass.light.r,
			c.g * a + glass.light.g,
			c.b * a + glass.light.b,
			a + glass.coverage,
		}
		testing.expectf(
			t,
			near(composite(scene, -math.ln(1 - a) + glass.b0, sum), c * a + (1 - a) * behind),
			"%v: the glass over the smoke",
			taus,
		)
	}
}

// A glow counts by its volume's opacity, as the scattered light does: a slab of even density whose light for each unit of
// opacity is its emission E alone gives E times its opacity, 1 - e^-b0, at any count of steps, and a slab without
// density gives nothing, however bright its emission.
@(test)
a_glow_gives_its_light_by_its_opacity_at_any_step_count :: proc(t: ^testing.T) {
	glow := [3]f32{4, 2, 0.5}
	for depth in ([]f32{0, 0.05, 1, 6}) {
		for steps in ([]int{1, 4, 32}) {
			m := FUME_MARCH_START
			for i in 0 ..< steps {
				fume_march_step(&m, depth / f32(steps), 0, f32(i), 1, glow)
			}
			fume_march_flush(&m, {0, 0, 0, 1}, 1)
			expected := glow * (1 - math.exp(-depth))
			testing.expectf(
				t,
				linalg.length(m.light - expected) < 1e-5,
				"a depth of %v in %d steps: %v, not %v",
				depth,
				steps,
				m.light,
				expected,
			)
		}
	}
}

// The march reads a fume's emission curve at the decoded share of its largest emission value, linear between the row's
// samples, held at its ends.
@(test)
the_emission_curve_is_read_between_its_samples :: proc(t: ^testing.T) {
	row: format.Fume_Emission_Row
	for &sample, i in row {
		sample = {f32(i), 2 * f32(i), f32(i * i), 0}
	}
	last := f32(format.FUME_EMISSION_SAMPLES - 1)
	testing.expect_value(t, fume_emission_light(&row, 0), [3]f32{0, 0, 0})
	testing.expect_value(t, fume_emission_light(&row, 1), [3]f32{last, 2 * last, last * last})
	// Halfway between samples 10 and 11.
	testing.expect_value(t, fume_emission_light(&row, 10.5 / last), [3]f32{10.5, 21, 110.5})
	testing.expect_value(t, fume_emission_light(&row, 2), [3]f32{last, 2 * last, last * last})
	testing.expect_value(t, fume_emission_light(&row, -1), [3]f32{0, 0, 0})
	testing.expect_value(t, fume_emission_light(&row, math.nan_f32()), [3]f32{0, 0, 0})
}

// A view's records upload holds its records, their entity IDs, and the emission curves of those that emit, each record
// pointing at its curve in the buffer and one without emission at 0. A record's emission bricks and ranges are its
// frame's in the pool, and 0 for a frame without emission.
@(test)
a_views_records_point_at_their_emission_curves :: proc(t: ^testing.T) {
	plain := Fume_Shown {
		pose = {scale = 1},
		frame = {bricks = 16, ranges = 80, occlusion = 84, size = 88},
		voxel = 0.1,
		base = 4096,
	}
	glowing := plain
	glowing.frame.emission, glowing.frame.emission_ranges = 96, 160
	first, second: format.Fume_Emission_Row
	first[0], second[format.FUME_EMISSION_SAMPLES - 1] = {1, 2, 3, 0}, {4, 5, 6, 0}
	glowing.emission = &first
	plain_record, plain_ok := fume_record(plain, {})
	glowing_record, glowing_ok := fume_record(glowing, {})
	testing.expect(t, plain_ok && glowing_ok)
	testing.expect_value(t, plain_record.emission, 0)
	testing.expect_value(t, plain_record.emission_ranges, 0)
	testing.expect_value(t, glowing_record.emission, 4096 + 96)
	testing.expect_value(t, glowing_record.emission_ranges, 4096 + 160)

	records := []Fume_Record{glowing_record, plain_record, glowing_record}
	ids := []u32{7, 8, 9}
	rows := []^format.Fume_Emission_Row{&first, nil, &second}
	size := fume_records_size(records, rows)
	rows_start := 496 // 3 records and 3 IDs, 492 bytes, to a multiple of 16
	testing.expect_value(t, size, rows_start + 2 * size_of(format.Fume_Emission_Row))
	data := make([]u8, size, context.temp_allocator)
	OFFSET :: 65536
	fume_pack_records(records, ids, rows, OFFSET, data)
	packed := slice.reinterpret([]Fume_Record, data[:3 * size_of(Fume_Record)])
	testing.expect_value(t, packed[0].emission_curve, u32(OFFSET + rows_start))
	testing.expect_value(t, packed[1].emission_curve, 0)
	testing.expect_value(
		t,
		packed[2].emission_curve,
		u32(OFFSET + rows_start + size_of(format.Fume_Emission_Row)),
	)
	testing.expect_value(t, packed[2].emission, glowing_record.emission)
	testing.expect(
		t,
		slice.equal(slice.reinterpret([]u32, data[3 * size_of(Fume_Record):][:12]), ids),
	)
	for record, i in packed {
		if record.emission_curve == 0 {
			continue
		}
		at := int(record.emission_curve - OFFSET)
		row := (^format.Fume_Emission_Row)(&data[at])
		testing.expectf(t, row^ == rows[i]^, "record %d's curve", i)
	}
}

// A volume in fog composites as the fog and the volume would, front to back: the fog in front of each step dims the
// step and adds its own light once, and the fog behind the volume is in the scene, which the volume dims. Each step is a
// span of its own here, so the result is exact.
@(test)
a_volume_in_fog_composites_as_the_fog_over_it_over_the_fogged_scene :: proc(t: ^testing.T) {
	// A fog of extinction SIGMA whose light is GLOW for each unit of its opacity, from the camera to a depth x, as
	// air_and_fog_at gives it: the light that it adds, and the share that it lets through.
	SIGMA :: 0.08
	GLOW :: [3]f32{0.3, 0.35, 0.4}
	fog_to :: proc(x: f32) -> [4]f32 {
		through := math.exp(-SIGMA * x)
		return {GLOW.r * (1 - through), GLOW.g * (1 - through), GLOW.b * (1 - through), through}
	}
	opaque, behind := f32(30), [3]f32{0.9, 0.2, 0.1}
	depths := []f32{2, 3, 5, 9, 17}
	taus := []f32{0.2, 0.6, 0.1, 1.2, 0.4}
	lights := [][3]f32{{1, 0.8, 0.6}, {0.5, 0.5, 0.5}, {2, 1, 0}, {0.1, 0.2, 0.3}, {0.7, 0.7, 0.9}}

	m := FUME_MARCH_START
	for x, i in depths {
		fume_march_step(&m, taus[i], 0, x, 1, lights[i])
		fume_march_flush(&m, fog_to(x), 1)
	}
	testing.expect(t, abs(m.coverage - (1 - math.exp(-m.b0))) < 1e-5)
	// The scene holds the fog up to the opaque surface, and the composite dims it by the volume and adds the sum.
	fogged := fog_to(opaque)
	through := math.exp(-m.b0)
	composited := (behind * fogged.a + fogged.rgb) * through + m.light / m.coverage * (1 - through)

	// Front to back: each stretch of fog, dimmed by the steps in front of it, then each step, dimmed by the fog and the
	// steps in front of it, and at the end the fog behind the volume and the opaque surface.
	expected: [3]f32
	front, last := f32(1), f32(0)
	for x, i in depths {
		expected += front * (fog_to(x).rgb - fog_to(last).rgb)
		opacity := 1 - math.exp(-taus[i])
		expected += front * opacity * lights[i] * fog_to(x).a
		front *= 1 - opacity
		last = x
	}
	expected += front * (fogged.rgb - fog_to(last).rgb + behind * fogged.a)
	testing.expectf(
		t,
		linalg.length(composited - expected) < 1e-5,
		"%v, not %v",
		composited,
		expected,
	)
}

// Where the other surfaces' transmittance is the same at every step of a span, as it is with no surface near the span,
// a span that reads it once gives what steps that each read it give.
@(test)
the_spans_take_the_other_surfaces_as_each_step_does_where_they_are_even :: proc(t: ^testing.T) {
	taus := []f32{0.3, 0.05, 1.1, 0.6}
	fog := [4]f32{0.05, 0.06, 0.08, 0.85}
	others := f32(0.55)
	each_step, each_span := FUME_MARCH_START, FUME_MARCH_START
	for tau, i in taus {
		light := [3]f32{0.4, 0.5 + 0.1 * f32(i), 0.6}
		fume_march_step(&each_step, tau, 0.1 * f32(i), f32(i), others, light)
		fume_march_step(&each_span, tau, 0.1 * f32(i), f32(i), 1, light)
	}
	fume_march_flush(&each_step, fog, 1)
	fume_march_flush(&each_span, fog, others)
	testing.expectf(
		t,
		linalg.length(each_span.light - each_step.light) < 1e-6 &&
		abs(each_span.coverage - each_step.coverage) < 1e-6,
		"%v and %v, not %v and %v",
		each_span.light,
		each_span.coverage,
		each_step.light,
		each_step.coverage,
	)
	testing.expect(t, each_span.b0 == each_step.b0 && each_span.moments == each_step.moments)
}

// The segments of four intervals are their 8 ends in order, and each segment holds the intervals that hold its middle:
// four intervals apart, touching, nested and crossing, two that are the same, and two with the other two not marched,
// each in every order of the four volumes.
@(test)
the_segments_of_four_intervals_are_their_sorted_ends_with_the_intervals_inside :: proc(
	t: ^testing.T,
) {
	FAR :: f32(3.0e38)
	Case :: struct {
		name:   string,
		ranges: [4][2]f32,
	}
	cases := []Case {
		{"apart", {{0, 1}, {2, 3}, {4, 5}, {6, 7}}},
		{"touching", {{0, 1}, {1, 2}, {2, 3}, {3, 4}}},
		{"nested", {{0, 8}, {1, 7}, {2, 6}, {3, 5}}},
		{"crossing", {{0, 3}, {1, 4}, {2, 5}, {3.5, 6}}},
		{"the same", {{1, 2}, {1, 2}, {0, 3}, {2, 4}}},
		{"two marched", {{0, 2}, {1, 3}, {FAR, FAR}, {FAR, FAR}}},
	}
	// Every order of the four, by Heap's algorithm's swaps over 24 orders.
	orders: [24][4]int
	{
		o := [4]int{0, 1, 2, 3}
		c: [4]int
		orders[0] = o
		n, i := 1, 0
		for i < 4 {
			if c[i] < i {
				j := i % 2 == 0 ? 0 : c[i]
				o[j], o[i] = o[i], o[j]
				orders[n] = o
				n += 1
				c[i] += 1
				i = 0
			} else {
				c[i] = 0
				i += 1
			}
		}
		testing.expect_value(t, n, 24)
	}
	for c in cases {
		for order in orders {
			entries, exits: [4]f32
			for k in 0 ..< 4 {
				entries[k], exits[k] = c.ranges[order[k]][0], c.ranges[order[k]][1]
			}
			s := fume_segments(entries, exits)
			ends := [8]f32 {
				entries[0],
				entries[1],
				entries[2],
				entries[3],
				exits[0],
				exits[1],
				exits[2],
				exits[3],
			}
			slice.sort(ends[:])
			testing.expectf(t, s.bounds == ends, "%s %v: bounds %v", c.name, order, s.bounds)
			for j in 0 ..< FUME_SEGMENTS {
				low, high := s.bounds[j], s.bounds[j + 1]
				want: u32
				if low < high {
					middle := low + (high - low) / 2
					for k in 0 ..< 4 {
						if entries[k] < exits[k] && entries[k] <= middle && middle < exits[k] {
							want |= 1 << u32(k)
						}
					}
				}
				testing.expectf(
					t,
					s.masks[j] == want,
					"%s %v: segment %v from %v to %v has %b, not %b",
					c.name,
					order,
					j,
					low,
					high,
					s.masks[j],
					want,
				)
			}
		}
	}
}

// The segments' steps cover each segment exactly and add up to at most the level's steps, also where their base steps
// would take many more, and a segment shorter than its step takes one.
@(test)
the_segments_steps_cover_them_within_the_levels_steps :: proc(t: ^testing.T) {
	Run :: struct {
		lengths: []f32,
		bases:   []f32,
	}
	runs := []Run {
		{{0.5, 0.25, 1}, {0.01, 0.005, 0.01}},
		{{0.001, 3, 0.2, 0.7, 0.01, 2, 0.4}, {0.02, 0.02, 0.01, 0.03, 0.01, 0.02, 0.05}},
		{{0.03}, {0.1}},
		{{10, 10, 10, 10, 10, 10, 10}, {0.001, 0.001, 0.001, 0.001, 0.001, 0.001, 0.001}},
	}
	for steps in ([]u32{128, 16, 8}) {
		for run in runs {
			total: f32
			for l, i in run.lengths {
				total += l / run.bases[i]
			}
			ratio := fume_step_ratio(total, u32(len(run.lengths)), steps)
			taken: u32
			for l, i in run.lengths {
				n := fume_segment_steps(l, run.bases[i], ratio)
				testing.expect(t, n >= 1)
				// Its steps are no longer than its base step times the ratio, and n of them are the segment.
				testing.expect(t, l / f32(n) <= run.bases[i] * ratio * (1 + 1e-5))
				taken += n
			}
			testing.expectf(t, taken <= steps, "%v steps of %v for %v", taken, steps, run.lengths)
			if total + f32(len(run.lengths)) <= f32(steps) {
				testing.expect_value(t, ratio, 1)
			}
		}
	}
}

// The occupancy walk tightens a ray's hit with a frame's box to the groups that have bricks, from the front and from
// the back: no point of such a group along the ray is outside it, and its ends are at such groups. A ray through no
// such group has no hit.
@(test)
the_occupancy_walk_keeps_every_group_with_bricks_along_a_ray :: proc(t: ^testing.T) {
	extent := [3]u32{5, 4, 3}
	groups := make([]format.Fume_Group, extent.x * extent.y * extent.z, context.temp_allocator)
	occupied := [][3]u32{{1, 1, 1}, {3, 2, 1}, {4, 3, 2}, {0, 0, 0}}
	for g in occupied {
		groups[g.x + extent.x * (g.y + extent.y * g.z)].mask = 1
	}
	size := [3]f32{16, 16, 8}
	box := [3]f32{5 * 16, 4 * 16, 3 * 8}
	group_of :: proc(groups: []format.Fume_Group, extent: [3]u32, size, v: [3]f32) -> bool {
		for k in 0 ..< 3 {
			if v[k] < 0 || v[k] >= f32(extent[k]) * size[k] {
				return false
			}
		}
		g := [3]u32{u32(v.x / size.x), u32(v.y / size.y), u32(v.z / size.z)}
		return groups[g.x + extent.x * (g.y + extent.y * g.z)].mask != 0
	}
	// A ray, and where its opaque surface stops it, along it: 0 for none.
	Ray :: struct {
		origin, direction: [3]f32,
		t_far:             f32,
	}
	rays := []Ray {
		// Along x through the middle of group (1, 1, 1) and (3, 1, 1), which has none.
		{{-10, 24, 12}, {8, 0, 0}, 0},
		// Diagonal, through several.
		{{-5, -3, -2}, {7, 5, 2}, 0},
		{{90, 70, 30}, {-6, -4.5, -2.2}, 0},
		// Through no group with bricks.
		{{-10, 40, 4}, {8, 0, 0}, 0},
		// Straight down z through (4, 3, *).
		{{70, 50, 40}, {0, 0, -3}, 0},
		// From inside the box.
		{{20, 20, 10}, {-2, -2, -1}, 0},
		// The first ray, stopped by a surface in the empty group behind (1, 1, 1), at x = 40, and in the empty group in
		// front of it, at x = 12, where it has no hit.
		{{-10, 24, 12}, {8, 0, 0}, 6.25},
		{{-10, 24, 12}, {8, 0, 0}, 2.75},
	}
	for ray in rays {
		// The ray's hit with the box, as fume_ray_box gives it.
		low, high := f32(-3e38), f32(3e38)
		for k in 0 ..< 3 {
			if ray.direction[k] == 0 {
				continue
			}
			a := (0 - ray.origin[k]) / ray.direction[k]
			b := (box[k] - ray.origin[k]) / ray.direction[k]
			low, high = max(low, min(a, b)), min(high, max(a, b))
		}
		low = max(low, 0)
		if ray.t_far > 0 {
			high = min(high, ray.t_far)
		}
		tight := fume_occupied_hit(groups, extent, ray.origin, ray.direction, {low, high})
		// Each point along the ray at a fine step: the first and the last in a group with bricks.
		first, last := f32(3e38), f32(-3e38)
		N :: 20000
		for i in 0 ..< N {
			s := low + (high - low) * (f32(i) + 0.5) / N
			if group_of(groups, extent, size, ray.origin + ray.direction * s) {
				first, last = min(first, s), max(last, s)
			}
		}
		fine := (high - low) / N
		if first > last {
			testing.expectf(t, tight.x >= tight.y, "%v: a hit of %v with no group", ray, tight)
			continue
		}
		testing.expectf(
			t,
			tight.x <= first &&
			tight.y >= last &&
			tight.x >= first - fine * 1.01 &&
			tight.y <= last + fine * 1.01,
			"%v: %v for groups from %v to %v",
			ray,
			tight,
			first,
			last,
		)
	}
}

// A wave's rate drops when the largest transmittance of its lanes falls under a threshold of its level, and never rises
// again. It never drops past the deepest rate whose blocks the wave holds whole. The reference, with thresholds of 0,
// stays at full rate.
@(test)
a_waves_rate_drops_under_its_thresholds_never_rises_and_stops_at_its_deepest :: proc(
	t: ^testing.T,
) {
	Run :: struct {
		first:         Fume_Rate,
		half_under:    f32,
		quarter_under: f32,
		deepest:       Fume_Rate,
		rates:         [8]Fume_Rate,
	}
	// The largest transmittance at each round's start: it falls, and then rises, as when the lanes in the thick smoke
	// stop and those that have not entered it count again.
	mosts := [8]f32{1, 0.7, 0.55, 0.45, 0.3, 0.15, 0.6, 1}
	runs := []Run {
		// High.
		{
			.Full,
			0.5,
			0.2,
			.Quarter,
			{.Full, .Full, .Full, .Half, .Half, .Quarter, .Quarter, .Quarter},
		},
		// Low starts at half rate, and has no threshold for it.
		{
			.Half,
			0,
			0.5,
			.Quarter,
			{.Half, .Half, .Half, .Quarter, .Quarter, .Quarter, .Quarter, .Quarter},
		},
		// Medium and Ultra.
		{
			.Full,
			0.6,
			0.3,
			.Quarter,
			{.Full, .Full, .Half, .Half, .Half, .Quarter, .Quarter, .Quarter},
		},
		{.Full, 0.35, 0.12, .Quarter, {.Full, .Full, .Full, .Full, .Half, .Half, .Half, .Half}},
		// The reference.
		{.Full, 0, 0, .Quarter, {}},
		// A wave of 16 lanes holds whole blocks of 2 x 2, and one of 8 none.
		{.Full, 0.5, 0.2, .Half, {.Full, .Full, .Full, .Half, .Half, .Half, .Half, .Half}},
		{.Half, 0, 0.5, .Full, {}},
	}
	for run in runs {
		rate := min(run.first, run.deepest)
		for most, i in mosts {
			rate = fume_rate_next(rate, run.deepest, most, run.half_under, run.quarter_under)
			testing.expectf(
				t,
				rate == run.rates[i],
				"%v at %v: %v, not %v",
				run,
				most,
				rate,
				run.rates[i],
			)
		}
	}
}

// In each frame, each step of a round has one pixel of the block that lights it, and every pixel of the block reads it
// from the same one. Over a round's frames, each pixel lights each step once.
@(test)
each_pixel_of_a_block_lights_each_step_of_a_round_in_turn :: proc(t: ^testing.T) {
	for rate in ([]Fume_Rate{.Half, .Quarter}) {
		steps := fume_round_steps(rate)
		side := fume_block_side(rate)
		lit: [8][8][16]int
		for turn in u32(0) ..< steps {
			for y in u32(0) ..< 8 {
				for x in u32(0) ..< 8 {
					local := [2]u32{x, y}
					place := fume_place(local, rate, turn)
					testing.expect(t, place < steps)
					lit[y][x][place] += 1
					for k in u32(0) ..< steps {
						source := fume_place_source(local, rate, turn, k)
						// The source is in the pixel's block, lights step k, and is the same for every pixel of the block.
						testing.expectf(
							t,
							source / side == local / side,
							"%v %v: %v of %v",
							rate,
							k,
							source,
							local,
						)
						testing.expect_value(t, fume_place(source, rate, turn), k)
						testing.expect_value(
							t,
							source,
							fume_place_source(local / side * side, rate, turn, k),
						)
					}
				}
			}
		}
		for y in 0 ..< 8 {
			for x in 0 ..< 8 {
				for k in 0 ..< int(steps) {
					testing.expectf(
						t,
						lit[y][x][k] == 1,
						"%v: (%v, %v) lit step %v %v times",
						rate,
						x,
						y,
						k,
						lit[y][x][k],
					)
				}
			}
		}
	}
}

// The blend takes the round's lit samples as at their steps' middles, and interpolates them at the lane's own sample,
// which is jitter of a step in. So a light that changes evenly with depth is exact between the first middle and the last,
// and holds its ends' values before and past them. The two steps are neighbors, and where the second has no weight, as at
// the round's ends and for a sample at a step's middle, they are the same one.
@(test)
the_blend_follows_a_light_that_changes_evenly_with_depth :: proc(t: ^testing.T) {
	light :: proc(depth: f32) -> f32 {return 0.3 + 0.7 * depth}
	for count in ([]u32{1, 3, 4, 16}) {
		for j in u32(0) ..< count {
			// Sixteenths, so that some samples are exactly at their step's middle.
			for i in 0 ..< 16 {
				jitter := f32(i) / 16
				a, b, w := fume_blend(j, jitter, count)
				testing.expect(
					t,
					a < count && b < count && b == (w > 0 ? a + 1 : a) && w >= 0 && w < 1,
				)
				blended := light(f32(a) + 0.5) * (1 - w) + light(f32(b) + 0.5) * w
				depth := clamp(f32(j) + jitter, 0.5, f32(count) - 0.5)
				testing.expectf(
					t,
					abs(blended - light(depth)) < 1e-5,
					"%v steps, step %v at %v: %v, not %v",
					count,
					j,
					jitter,
					blended,
					light(depth),
				)
			}
		}
	}
}

// The fit of the light around the six axes gives a light that is linear in the direction back, as ambient_at takes it.
@(test)
the_ambient_fit_gives_back_a_light_that_is_linear_in_the_direction :: proc(t: ^testing.T) {
	want := [4][3]f32{{0.5, 0.4, 0.3}, {0.2, 0.1, -0.1}, {0.05, 0.25, 0.1}, {-0.15, 0, 0.2}}
	axes: [6][3]f32
	for k in 0 ..< 3 {
		axes[2 * k] = want[0] + want[k + 1]
		axes[2 * k + 1] = want[0] - want[k + 1]
	}
	fit := fume_ambient_fit(axes)
	for c, i in fit {
		testing.expectf(t, linalg.length(c - want[i]) < 1e-6, "%v: %v, not %v", i, c, want[i])
	}
}

// fume_test_platform is a platform for the pool's tests: frame memory is temporary memory, and each read that ends
// counts in the int at the context's user pointer.
@(private = "file")
fume_test_platform :: proc() -> core.Platform_API {
	return {
		frame_allocator = context.temp_allocator,
		heap_allocator = context.allocator,
		file_read_end = proc(read: core.File_Read) {
			(^int)(context.user_ptr)^ += 1
		},
	}
}

// fume_test_pool gives fs a made pool of units, all free.
@(private = "file")
fume_test_pool :: proc(fs: ^Fumes, units: u32) -> ^Fume_Pool_Made {
	free := make([dynamic]Pool_Range)
	append(&free, Pool_Range{0, units})
	fs.pool = Fume_Pool_Made {
		bytes = u64(units) * FUME_POOL_ALIGN,
		free  = free,
	}
	made, _ := &fs.pool.(Fume_Pool_Made)
	return made
}

// Each state of a frame takes only its events. A read begins only for an absent frame, and a frame takes a range when
// absent, or with its read. A copy commits only a frame that copies, and when its frame did not execute, the frame
// keeps its read's block for the next copy. A frame without density is resident in no range. A frame leaves from any
// state but absent, and gives its range back and ends its read.
@(test)
a_fume_frames_state_changes_only_as_change_fume_frame_allows :: proc(t: ^testing.T) {
	ended := 0
	context.user_ptr = &ended
	platform := fume_test_platform()
	fs := new(Fumes)
	defer free(fs)
	pool := fume_test_pool(fs, 64)
	defer delete(pool.free)

	State :: enum {
		Absent,
		Reading,
		Copying_Read,
		Copying_Data,
		Resident,
		Empty,
	}
	Event :: enum {
		Read_Began,
		Took_Range,
		Copied,
		Not_Copied,
		Without_Density,
		Drawn,
		Left,
	}
	takes := [State]bit_set[Event] {
		.Absent       = {.Read_Began, .Took_Range, .Without_Density},
		.Reading      = {.Took_Range, .Left},
		.Copying_Read = {.Copied, .Not_Copied, .Left},
		.Copying_Data = {.Copied, .Not_Copied, .Left},
		.Resident     = {.Drawn, .Left},
		.Empty        = {.Left},
	}
	take_range :: proc(pool: ^Fume_Pool_Made) -> Pool_Range {
		first, _ := pool_allocate(&pool.free, 4)
		return {first, 4}
	}
	reads := 0
	for state in State {
		for event in Event {
			frame: Fume_Stream_Frame
			if state == .Reading || state == .Copying_Read {
				testing.expect(t, change_fume_frame(fs, &platform, &frame, Frame_Read_Began{7}))
				reads += 1
			}
			if state >= .Copying_Read && state <= .Resident {
				testing.expect(
					t,
					change_fume_frame(fs, &platform, &frame, Frame_Took_Range{take_range(pool)}),
				)
			}
			if state == .Resident {
				testing.expect(t, change_fume_frame(fs, &platform, &frame, Frame_Copied{3}))
			}
			if state == .Empty {
				testing.expect(
					t,
					change_fume_frame(fs, &platform, &frame, Frame_Without_Density{}),
				)
			}
			e: Fume_Frame_Event
			switch event {
			case .Read_Began:
				e = Frame_Read_Began{8}
				reads += int(state == .Absent)
			case .Took_Range:
				// A range that the frame does not take goes back, as stream_fume_frames gives it back.
				range := take_range(pool)
				if state != .Absent && state != .Reading {
					pool_free(&pool.free, range.first, range.count)
				}
				e = Frame_Took_Range{range}
			case .Copied:
				e = Frame_Copied{5}
			case .Not_Copied:
				e = Frame_Not_Copied{}
			case .Without_Density:
				e = Frame_Without_Density{}
			case .Drawn:
				e = Frame_Drawn{9}
			case .Left:
				e = Frame_Left{}
			}
			before := frame.state
			taken := change_fume_frame(fs, &platform, &frame, e)
			testing.expectf(
				t,
				taken == (event in takes[state]),
				"%v took %v: %v",
				state,
				event,
				taken,
			)
			if !taken {
				testing.expectf(t, frame.state == before, "%v changed on %v", state, event)
			}
			#partial switch event {
			case .Not_Copied:
				// The read's block stays for the next copy. A block in the data needs no read.
				if taken {
					reading, is_reading := frame.state.(Frame_Reading)
					testing.expect(
						t,
						(state == .Copying_Read) == (is_reading && reading.read == 7),
					)
					testing.expect(t, (state == .Copying_Data) == (frame.state == nil))
				}
			case .Copied:
				if taken {
					testing.expect_value(t, frame.state.(Frame_Resident).shown, 5)
				}
			case .Drawn:
				if taken {
					testing.expect_value(t, frame.state.(Frame_Resident).shown, 9)
				}
			case .Without_Density:
				if taken {
					_, empty := frame.state.(Frame_Empty)
					testing.expect(t, empty)
				}
			}
			if frame.state != nil {
				testing.expect(t, change_fume_frame(fs, &platform, &frame, Frame_Left{}))
			}
			// Every read that began has ended, and every range has gone back.
			testing.expect_value(t, fs.open_reads, 0)
			testing.expect_value(t, ended, reads)
			testing.expect(t, slice.equal(pool.free[:], []Pool_Range{{0, 64}}))
		}
	}
}

@(test)
a_renderer_asks_for_its_frame_and_the_frames_ahead_by_its_clock :: proc(t: ^testing.T) {
	Case :: struct {
		index, count: u32,
		end:          format.Fume_End,
		paused:       bool,
		asked:        []u32,
	}
	cases := []Case {
		{2, 10, .Loop, false, {2, 3, 4, 5, 6}},
		{8, 10, .Loop, false, {8, 9, 0, 1, 2}},
		{8, 10, .Hold, false, {8, 9}},
		{9, 10, .Clear, false, {9}},
		// A loop of fewer frames than those ahead asks for each of its frames once.
		{1, 3, .Loop, false, {1, 2, 0}},
		{5, 10, .Loop, true, {5}},
	}
	for c in cases {
		frames, n := fume_frames_asked(c.index, c.count, c.end, c.paused)
		testing.expectf(
			t,
			slice.equal(frames[:n], c.asked),
			"%d of %d, %v: %v, not %v",
			c.index,
			c.count,
			c.end,
			frames[:n],
			c.asked,
		)
	}
}

// A renderer draws its clock's frame once it is resident, or else the nearest earlier one that is: a loop looks back
// past its first frame to its last, and a hold or a clear does not. An empty frame is its own clock's frame, which draws
// nothing, but no earlier frame for a late renderer, which looks past it.
@(test)
a_late_renderer_draws_the_nearest_earlier_resident_frame :: proc(t: ^testing.T) {
	frames := make([]Fume_Stream_Frame, 6, context.temp_allocator)
	frames[1].state, frames[4].state = Frame_Resident{}, Frame_Resident{}
	frames[2].state = Frame_Empty{}
	Case :: struct {
		index: u32,
		end:   format.Fume_End,
		drawn: u32,
		found: bool,
	}
	cases := []Case {
		{4, .Loop, 4, true},
		{3, .Loop, 1, true},
		{2, .Loop, 2, true},
		{5, .Hold, 4, true},
		{0, .Loop, 4, true},
		{0, .Hold, 0, false},
		{0, .Clear, 0, false},
	}
	for c in cases {
		drawn, found := fume_frame_drawn(frames, c.index, c.end)
		testing.expectf(
			t,
			drawn == c.drawn && found == c.found,
			"%d, %v: %d (%v)",
			c.index,
			c.end,
			drawn,
			found,
		)
	}
	_, found := fume_frame_drawn(make([]Fume_Stream_Frame, 6, context.temp_allocator), 3, .Loop)
	testing.expect(t, !found, "a frame was drawn with none resident")
}

// A frame that needs a range of a full pool takes the place of the resident frames that no renderer asks for, the one
// drawn longest ago first, and then of those that a renderer asks for farther ahead of the frame that it shows than the
// frame that needs the range, the farthest first. A frame that a renderer draws this frame never leaves, and a range
// that would not fit even then evicts nothing.
@(test)
the_frames_that_nothing_asks_for_leave_a_full_pool_first_the_one_drawn_longest_ago_first :: proc(
	t: ^testing.T,
) {
	ended := 0
	context.user_ptr = &ended
	platform := fume_test_platform()
	fs := new(Fumes)
	defer free(fs)
	pool := fume_test_pool(fs, 8)
	defer delete(pool.free)
	fs.frame = 10
	// Eight frames of a unit each fill the pool. Frame 3 is drawn this frame, and frames 4, 5 and 6 are asked for, 1, 3
	// and 2 frames ahead.
	stream := Fume_Stream {
		frames = make([]Fume_Stream_Frame, 8, context.temp_allocator),
	}
	shown := [8]u64{3, 1, 2, 10, 5, 6, 7, 8}
	for &frame, i in stream.frames {
		first, _ := pool_allocate(&pool.free, 1)
		frame.state = Frame_Resident{{first, 1}, shown[i]}
		frame.asked = 9
	}
	for ahead, i in ([3]u32{1, 3, 2}) {
		stream.frames[4 + i].asked, stream.frames[4 + i].ahead = 10, ahead
	}
	fs.sequences[0] = Fume_Sequence {
		state = Sequence_Streaming{current = stream},
	}
	eviction: Fume_Eviction
	Take :: struct {
		units: u32,
		ahead: u32,
		left:  int,
	}
	// -1 is a range that finds no room. A range larger than the frames that may leave evicts none of them.
	takes := []Take {
		{9, 0, -1},
		{1, 0, 1},
		{1, 0, 2},
		{1, 0, 0},
		{1, 0, 7},
		{1, 2, 5},
		{1, 2, -1},
		{1, 0, 6},
		{1, 0, 4},
		{1, 0, -1},
	}
	for take in takes {
		absent_before: [8]bool
		for frame, i in stream.frames {
			absent_before[i] = frame.state == nil
		}
		_, took := take_fume_range(fs, &platform, &eviction, take.units, take.ahead)
		testing.expectf(
			t,
			(took == .Taken) == (take.left >= 0),
			"%d units %d ahead: %v",
			take.units,
			take.ahead,
			took,
		)
		for frame, i in stream.frames {
			left := frame.state == nil && !absent_before[i]
			testing.expectf(t, left == (i == take.left), "frame %d left: %v", i, left)
		}
	}
	_, drawn := stream.frames[3].state.(Frame_Resident)
	testing.expect(t, drawn, "the frame that is drawn left")
}
