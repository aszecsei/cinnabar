package cook

import "core:fmt"
import "core:hash"
import "core:math"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

import "cinnabar:core/lz4"
import core_math "cinnabar:core/math"
import format "cinnabar:engine/asset/format"
import "cinnabar:engine/random"

// fume_test_grid is a grid with an origin that is not a whole number of groups, holding balls of density over noise
// that is under 0.05 of the largest.
@(private = "file")
fume_test_grid :: proc(seed: u64) -> Fume_Grid {
	g := Fume_Grid {
		origin = {-7, 3, -5},
		size   = {40, 36, 20},
		voxel  = 0.1,
	}
	g.samples = make([]f32, g.size.x * g.size.y * g.size.z, context.temp_allocator)
	state: random.State
	random.seed(&state, seed)
	Ball :: struct {
		center:  [3]f32,
		radius:  f32,
		density: f32,
	}
	balls: [6]Ball
	for &b in balls {
		b.center = {
			random.float32(&state) * f32(g.size.x),
			random.float32(&state) * f32(g.size.y),
			random.float32(&state) * f32(g.size.z),
		}
		b.radius = 2 + random.float32(&state) * 4
		b.density = 0.5 + random.float32(&state) * 1.5
	}
	for &s, i in g.samples {
		p := [3]f32 {
			f32(i % g.size.x),
			f32(i / g.size.x % g.size.y),
			f32(i / (g.size.x * g.size.y)),
		}
		s = random.float32(&state) * 0.04
		for b in balls {
			d := p - b.center
			if d.x * d.x + d.y * d.y + d.z * d.z < b.radius * b.radius {
				s = max(s, b.density * (0.5 + 0.5 * random.float32(&state)))
			}
		}
	}
	return g
}

// fume_test_one_code is a brick's code in densities.
@(private = "file")
fume_test_one_code :: proc(range: format.Fume_Range, density_max: f32) -> f32 {
	low, high := format.fume_range_value(range[0]), format.fume_range_value(range[1])
	return (high - low) / format.FUME_CODE_MAX * density_max
}

@(test)
a_brick_holds_its_samples_within_a_code :: proc(t: ^testing.T) {
	state: random.State
	random.seed(&state, 3)
	density_max: f32 = 2.5
	for b in 0 ..< 200 {
		samples: [format.FUME_BRICK_CODES]f32
		// Some bricks have empty samples, some a narrow range, some the whole of it.
		spread := random.float32(&state)
		base := random.float32(&state) * (1 - spread)
		for &s in samples {
			s = (base + spread * random.float32(&state)) * density_max
			if b % 3 == 0 && random.float32(&state) < 0.3 {
				s = 0
			}
		}
		brick, range := fume_encode_brick(samples, density_max)
		low := format.fume_range_value(range[0]) * density_max
		high := format.fume_range_value(range[1]) * density_max
		code := fume_test_one_code(range, density_max)
		for s, i in samples {
			x, y, z := i % 5, i / 5 % 5, i / 25
			decoded := format.fume_sample(brick, range, x, y, z) * density_max
			testing.expectf(
				t,
				low <= s && s <= high,
				"brick %d: %v is outside its range [%v, %v]",
				b,
				s,
				low,
				high,
			)
			testing.expectf(
				t,
				abs(decoded - s) <= code + 1e-6,
				"brick %d: %v decodes to %v",
				b,
				s,
				decoded,
			)
			if s == 0 {
				testing.expect_value(t, decoded, 0)
			}
		}
		// The 12 bits after the last code are 0.
		testing.expect_value(t, brick[63], 0)
		testing.expect_value(t, brick[62] & 0xf0, 0)
	}
}

@(test)
a_bricks_last_samples_are_the_next_bricks_first :: proc(t: ^testing.T) {
	g := fume_test_grid(5)
	for z in i32(-2) ..< 4 {
		for y in i32(0) ..< 10 {
			for x in i32(-2) ..< 9 {
				brick := fume_cut_brick(g, {x, y, z})
				next := [3][format.FUME_BRICK_CODES]f32 {
					fume_cut_brick(g, {x + 1, y, z}),
					fume_cut_brick(g, {x, y + 1, z}),
					fume_cut_brick(g, {x, y, z + 1}),
				}
				for a in 0 ..< 5 {
					for b in 0 ..< 5 {
						testing.expect_value(
							t,
							brick[4 + 5 * a + 25 * b],
							next[0][0 + 5 * a + 25 * b],
						)
						testing.expect_value(
							t,
							brick[a + 5 * 4 + 25 * b],
							next[1][a + 5 * 0 + 25 * b],
						)
						testing.expect_value(
							t,
							brick[a + 5 * b + 25 * 4],
							next[2][a + 5 * b + 25 * 0],
						)
					}
				}
			}
		}
	}
}

// fume_test_decompress decompresses a frame's block and gives its parts.
fume_test_decompress :: proc(
	t: ^testing.T,
	entry: format.Fume_Frame_Entry,
) -> (
	format.Fume_Frame_Parts,
	bool,
) {
	testing.expect_value(t, entry.record.checksum, hash.fnv32a(entry.compressed))
	// The runtime decompresses into memory that is aligned for the groups' words.
	block, _ := mem.alloc_bytes(int(entry.record.size), format.BLOB_ALIGN, context.temp_allocator)
	if !lz4.decompress(entry.compressed, block) {
		testing.fail_now(t, "the frame's block does not decompress")
	}
	return format.fume_frame_parts(entry.record, block)
}

@(test)
the_groups_find_every_brick_of_a_frame_and_no_other :: proc(t: ^testing.T) {
	g := fume_test_grid(11)
	original := slice.clone(g.samples, context.temp_allocator)
	density_max := slice.max(g.samples)
	threshold: f32 = 0.05
	entry, ok := fume_encode_frame(g, density_max, 0, threshold, 8, 1, context.temp_allocator)
	testing.expect(t, ok)
	f := entry.record
	parts, parts_ok := fume_test_decompress(t, entry)
	testing.expect(t, parts_ok)
	if !parts_ok {
		return
	}
	testing.expect(t, f.brick_count > 0)
	testing.expect_value(t, f.origin % [3]i32{16, 16, 8}, [3]i32{})
	testing.expect_value(
		t,
		len(parts.occlusion),
		int(format.fume_group_count(format.fume_block_extent(f.extent))),
	)
	cutoff := threshold * density_max
	seen := make([]bool, f.brick_count, context.temp_allocator)
	bricks := f.extent * format.FUME_GROUP_BRICKS
	for z in 0 ..< bricks.z {
		for y in 0 ..< bricks.y {
			for x in 0 ..< bricks.x {
				place := f.origin / 4 + [3]i32{i32(x), i32(y), i32(z)}
				// What the encoder kept: the samples with those under the threshold set to 0.
				cut := fume_cut_brick(g, place)
				index, found := format.fume_brick_at(parts, f, {x, y, z})
				testing.expectf(t, found == (slice.max(cut[:]) > 0), "brick %v", place)
				if !found {
					continue
				}
				testing.expectf(t, !seen[index], "brick %v has the index of another", place)
				seen[index] = true
				source := Fume_Grid {
					origin  = g.origin,
					size    = g.size,
					samples = original,
				}
				before := fume_cut_brick(source, place)
				code := fume_test_one_code(parts.ranges[index], density_max)
				for s, i in cut {
					decoded :=
						format.fume_sample(
							parts.bricks[index],
							parts.ranges[index],
							i % 5,
							i / 5 % 5,
							i / 25,
						) *
						density_max
					testing.expect(t, abs(decoded - s) <= code + 1e-6)
					if before[i] < cutoff {
						testing.expect_value(t, decoded, 0)
					}
				}
			}
		}
	}
	testing.expect(t, !slice.contains(seen, false), "every brick is found")
	// The frame's box holds every sample above 0.
	for s, i in g.samples {
		if s > 0 {
			p := [3]f32 {
				f32(i % g.size.x),
				f32(i / g.size.x % g.size.y),
				f32(i / (g.size.x * g.size.y)),
			}
			p = (p + [3]f32{f32(g.origin.x), f32(g.origin.y), f32(g.origin.z)}) * g.voxel
			testing.expect(
				t,
				p.x >= f.bounds_min.x && p.y >= f.bounds_min.y && p.z >= f.bounds_min.z,
			)
			testing.expect(
				t,
				p.x <= f.bounds_max.x && p.y <= f.bounds_max.y && p.z <= f.bounds_max.z,
			)
		}
	}
}

@(test)
a_puffs_half_resolution_samples_every_other_point :: proc(t: ^testing.T) {
	puff := Fume_Puff{1.5, 7}
	voxel: f32 = 1.5 / 16
	full := puff_grid(puff, voxel, context.temp_allocator)
	half := puff_grid(puff, 2 * voxel, context.temp_allocator)
	testing.expect(t, slice.max(full.samples) > 0)
	for s, i in half.samples {
		m := [3]int {
			i % half.size.x,
			i / half.size.x % half.size.y,
			i / (half.size.x * half.size.y),
		}
		n := (m + [3]int{int(half.origin.x), int(half.origin.y), int(half.origin.z)}) * 2
		n -= [3]int{int(full.origin.x), int(full.origin.y), int(full.origin.z)}
		testing.expect_value(t, s, fume_grid_at(full, n))
	}
}

@(test)
fume_text_parses_into_its_settings :: proc(t: ^testing.T) {
	text := `fume 1
source = puff 1.5 7     # a radius in meters and a seed
rate = 24
end = clear
extinction = 6
albedo = 0.85 0.8 0.75
anisotropy = 0.3
mips = 1
`
	fume, problems := fume_parse(text, context.temp_allocator)
	testing.expectf(t, len(problems) == 0, "problems: %v", problems)
	testing.expect_value(t, fume.source.(Fume_Puff), Fume_Puff{1.5, 7})
	testing.expect_value(t, fume.source_line, 2)
	testing.expect_value(t, fume.rate, 24)
	testing.expect_value(t, fume.end, format.Fume_End.Clear)
	testing.expect_value(t, fume.albedo, [3]f32{0.85, 0.8, 0.75})
	testing.expect_value(t, fume.mips, 1)
	// What the text leaves out has its default.
	testing.expect_value(t, fume.threshold, FUME_DEFAULTS.threshold)
	testing.expect_value(t, fume.grid, "density")
	gray, _ := fume_parse("fume 1\nsource = puff 1 1\nalbedo = 0.5\n", context.temp_allocator)
	testing.expect_value(t, gray.albedo, [3]f32{0.5, 0.5, 0.5})

	// A frames pattern keeps its #s, which a comment does not start inside a word.
	frames, frames_problems := fume_parse(
		"fume 1\nframes = smoke/smoke_####.vdb 8 11 # the export\n",
		context.temp_allocator,
	)
	testing.expectf(t, len(frames_problems) == 0, "problems: %v", frames_problems)
	paths := fume_frame_paths(frames.source.(Fume_Frames), context.temp_allocator)
	testing.expect(
		t,
		slice.equal(
			paths,
			[]string {
				"smoke/smoke_0008.vdb",
				"smoke/smoke_0009.vdb",
				"smoke/smoke_0010.vdb",
				"smoke/smoke_0011.vdb",
			},
		),
		fmt.tprint(paths),
	)
	still, _ := fume_parse("fume 1\nframes = steam.vdb\n", context.temp_allocator)
	testing.expect(
		t,
		slice.equal(
			fume_frame_paths(still.source.(Fume_Frames), context.temp_allocator),
			[]string{"steam.vdb"},
		),
	)
	testing.expect_value(t, fume_frame_count(frames), 4)
	testing.expect_value(t, fume_frame_count(still), 1)
	// A value's first word is never a comment, so a pattern may start with its #s.
	bare, bare_problems := fume_parse(
		"fume 1\nframes = ####.vdb 1 2 # the export\n",
		context.temp_allocator,
	)
	testing.expectf(t, len(bare_problems) == 0, "problems: %v", bare_problems)
	testing.expect_value(t, bare.source.(Fume_Frames).pattern, "####.vdb")

	// A setting for the frames' files is a warning on a puff, which does not use it, and nothing on frames.
	_, warned := fume_parse("fume 1\nsource = puff 1 1\nscale = 2\n", context.temp_allocator)
	testing.expect(
		t,
		len(warned) == 1 && warned[0].warning && warned[0].line == 3,
		fmt.tprint(warned),
	)
	_, quiet := fume_parse("fume 1\nframes = steam.vdb\nscale = 2\n", context.temp_allocator)
	testing.expect_value(t, len(quiet), 0)

	// A fire's glow: its grid and the light at its values, in the effects' form.
	fire, fire_problems := fume_parse(
		"fume 1\nframes = fire.vdb\nemission_grid = flames\nemission = 0:0,0,0 0.5:2,1,0.25 4:20,8,2\n",
		context.temp_allocator,
	)
	testing.expectf(t, len(fire_problems) == 0, "problems: %v", fire_problems)
	testing.expect(t, fume_emits(fire))
	testing.expect_value(t, fire.emission_grid, "flames")
	testing.expect_value(t, fire.emission_grid_line, 3)
	testing.expect_value(t, fire.emission_line, 4)
	fire_keys, fire_curve := fire.emission.([]Curve_Key)
	testing.expect(t, fire_curve && len(fire_keys) == 3)
	if fire_curve && len(fire_keys) == 3 {
		testing.expect_value(t, fire_keys[2], Curve_Key{4, {20, 8, 2, 0}})
	}
	testing.expect(t, !fume_emits(frames))
	// Or a blackbody at the grid's values times its kelvins, at an intensity of 1 unless the text gives one.
	hot, hot_problems := fume_parse(
		"fume 1\nframes = fire.vdb\nemission_grid = temperature\nemission = blackbody 0.3 # EmberGen's\n",
		context.temp_allocator,
	)
	testing.expectf(t, len(hot_problems) == 0, "problems: %v", hot_problems)
	testing.expect(t, fume_emits(hot))
	testing.expect_value(t, hot.emission_line, 4)
	testing.expect_value(t, hot.emission.(Fume_Blackbody) or_else {}, Fume_Blackbody{0.3, 1})
	bright, _ := fume_parse(
		"fume 1\nframes = fire.vdb\nemission_grid = temperature\nemission = blackbody 1000 2.5\n",
		context.temp_allocator,
	)
	testing.expect_value(t, bright.emission.(Fume_Blackbody) or_else {}, Fume_Blackbody{1000, 2.5})
	// An intensity of 0 is allowed, and gives no light.
	dark, dark_problems := fume_parse(
		"fume 1\nframes = fire.vdb\nemission_grid = temperature\nemission = blackbody 1000 0\n",
		context.temp_allocator,
	)
	testing.expectf(t, len(dark_problems) == 0, "problems: %v", dark_problems)
	testing.expect_value(t, dark.emission.(Fume_Blackbody) or_else {}, Fume_Blackbody{1000, 0})
	// A mask keeps the glow to where another grid is above a threshold, 0 unless the text gives one.
	masked, masked_problems := fume_parse(
		"fume 1\nframes = fire.vdb\nemission_grid = temperature\nemission = blackbody 0.3\nemission_mask = flames\n",
		context.temp_allocator,
	)
	testing.expectf(t, len(masked_problems) == 0, "problems: %v", masked_problems)
	testing.expect_value(t, masked.emission_mask, "flames")
	testing.expect_value(t, masked.emission_mask_threshold, 0)
	testing.expect_value(t, masked.emission_mask_line, 5)
	edged, _ := fume_parse(
		"fume 1\nframes = fire.vdb\nemission_grid = temperature\nemission = blackbody 0.3\nemission_mask = flames 0.05\n",
		context.temp_allocator,
	)
	testing.expect_value(t, edged.emission_mask_threshold, 0.05)
	// A puff has no second grid, so each is a warning on it.
	puff_fire, warnings := fume_parse(
		"fume 1\nsource = puff 1 1\nemission = 0:1,1,1\n",
		context.temp_allocator,
	)
	testing.expect(
		t,
		len(warnings) == 1 && warnings[0].warning && warnings[0].line == 3,
		fmt.tprint(warnings),
	)
	testing.expect(t, !fume_emits(puff_fire))
	_, mask_warnings := fume_parse(
		"fume 1\nsource = puff 1 1\nemission_mask = flames\n",
		context.temp_allocator,
	)
	testing.expect(
		t,
		len(mask_warnings) == 1 && mask_warnings[0].warning && mask_warnings[0].line == 3,
		fmt.tprint(mask_warnings),
	)
}

@(test)
a_puff_over_the_grids_limit_is_a_problem :: proc(t: ^testing.T) {
	cases := []struct {
		text: string,
		good: bool,
	} {
		{"source = puff 1 1\n", true},
		{"source = puff 1 1\nvoxel = 0.001\n", false},
		// Ratios past an f32 and an int, and a voxel too small for an f32.
		{"source = puff 10000 1\nvoxel = 1e-35\n", false},
		{"source = puff 1e-44 1\n", false},
	}
	for c in cases {
		text, problems := fume_parse(
			strings.concatenate({"fume 1\n", c.text}, context.temp_allocator),
			context.temp_allocator,
		)
		testing.expectf(t, len(problems) == 0, "%q: %v", c.text, problems)
		voxel, problem := fume_plan(text)
		testing.expectf(t, (problem == "") == c.good, "%q: %q", c.text, problem)
		if c.good {
			testing.expect_value(t, voxel, f32(1) / PUFF_VOXELS_PER_RADIUS)
		}
	}
}

@(test)
a_frames_occlusion_is_its_transmittance :: proc(t: ^testing.T) {
	dense :: proc() -> Fume_Grid {
		g := Fume_Grid {
			size  = {40, 40, 40},
			voxel = 0.1,
		}
		g.samples = make([]f32, 40 * 40 * 40, context.temp_allocator)
		slice.fill(g.samples, 1)
		return g
	}
	occlusion :: proc(t: ^testing.T, extinction: f32) -> (format.Fume_Frame_Entry, []u8) {
		entry, ok := fume_encode_frame(dense(), 1, 0, 0, extinction, 3, context.temp_allocator)
		testing.expect(t, ok)
		parts, parts_ok := fume_test_decompress(t, entry)
		testing.expect(t, parts_ok && len(parts.occlusion) > 0)
		return entry, parts.occlusion
	}
	// Without extinction, every ray leaves whole.
	_, clear := occlusion(t, 0)
	testing.expect(t, slice.all_of(clear, 255), fmt.tprint(clear))
	// Inside a dense volume, less of it leaves.
	thick_entry, thick := occlusion(t, 8)
	for o in thick {
		testing.expect(t, o < 255)
	}
	// The same frame and seed give the same bytes.
	again, _ := occlusion(t, 8)
	testing.expect(t, slice.equal(again.compressed, thick_entry.compressed))
}

@(test)
a_frame_under_the_threshold_has_no_block :: proc(t: ^testing.T) {
	g := fume_test_grid(2)
	for &s in g.samples {
		s = min(s, 0.04)
	}
	entry, ok := fume_encode_frame(g, 1, 0, 0.05, 8, 0, context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, entry.record, format.Fume_Frame{})
	testing.expect_value(t, len(entry.compressed), 0)
}

// A frame's emission is in the bricks that its density keeps, each sample within a code of the grid's, with those below
// 0 or not a number at 0. The density's parts are as in the same frame without emission.
@(test)
a_frames_emission_is_in_the_bricks_of_its_density :: proc(t: ^testing.T) {
	density_max: f32
	plain := fume_test_grid(5)
	density_max = slice.max(plain.samples)
	g := fume_test_grid(5)
	g.emission = make([]f32, len(g.samples), context.temp_allocator)
	state: random.State
	random.seed(&state, 9)
	for &e, i in g.emission {
		e = 3 * g.samples[i] + random.float32(&state) - 0.2
	}
	g.emission[0] = transmute(f32)u32(0x7fc00000)
	emission := slice.clone(g.emission, context.temp_allocator)
	emission_max := slice.max(g.emission[1:])
	entry, ok := fume_encode_frame(
		g,
		density_max,
		emission_max,
		0.05,
		8,
		1,
		context.temp_allocator,
	)
	plain_entry, plain_ok := fume_encode_frame(
		plain,
		density_max,
		0,
		0.05,
		8,
		1,
		context.temp_allocator,
	)
	testing.expect(t, ok && plain_ok)
	parts, parts_ok := fume_test_decompress(t, entry)
	plain_parts, plain_parts_ok := fume_test_decompress(t, plain_entry)
	testing.expect(t, parts_ok && plain_parts_ok)
	if !parts_ok || !plain_parts_ok {
		return
	}
	f := entry.record
	testing.expect(t, format.fume_frame_emits(f))
	testing.expect(t, !format.fume_frame_emits(plain_entry.record))
	testing.expect_value(t, len(parts.emission), int(f.brick_count))
	testing.expect_value(t, f.brick_count, plain_entry.record.brick_count)
	testing.expect_value(t, f.occlusion, plain_entry.record.occlusion)
	testing.expect(t, slice.equal(parts.groups, plain_parts.groups))
	testing.expect(t, slice.equal(parts.bricks, plain_parts.bricks))
	testing.expect(t, slice.equal(parts.ranges, plain_parts.ranges))
	testing.expect(t, slice.equal(parts.occlusion, plain_parts.occlusion))
	source := Fume_Grid {
		origin  = g.origin,
		size    = g.size,
		samples = emission,
	}
	bricks := f.extent * format.FUME_GROUP_BRICKS
	for z in 0 ..< bricks.z {
		for y in 0 ..< bricks.y {
			for x in 0 ..< bricks.x {
				index := format.fume_brick_at(parts, f, {x, y, z}) or_continue
				place := f.origin / 4 + [3]i32{i32(x), i32(y), i32(z)}
				want := fume_cut_brick(source, place)
				code := fume_test_one_code(parts.emission_ranges[index], emission_max)
				for s, i in want {
					expected := !(s > 0) ? 0 : min(s, emission_max)
					decoded :=
						format.fume_sample(
							parts.emission[index],
							parts.emission_ranges[index],
							i % 5,
							i / 5 % 5,
							i / 25,
						) *
						emission_max
					testing.expectf(
						t,
						abs(decoded - expected) <= code + 1e-5,
						"brick %v sample %d: %v against %v",
						place,
						i,
						decoded,
						expected,
					)
				}
			}
		}
	}
}

// The emission curve bakes over its grid's values from 0 to the sequence's largest, linear between its keys and held
// beyond them.
@(test)
the_emission_curve_bakes_over_its_grids_values :: proc(t: ^testing.T) {
	keys := []Curve_Key{{0.5, {0, 0, 0, 0}}, {1.5, {2, 4, 6, 0}}}
	row := fume_bake_emission(keys, 3)
	last := format.FUME_EMISSION_SAMPLES - 1
	for sample, i in row {
		v := 3 * f32(i) / f32(last)
		testing.expect(t, abs(sample.x - core_math.linear_value(keys, v).x) < 1e-5)
		testing.expect_value(t, sample.w, 0)
	}
	testing.expect_value(t, row[0], [4]f32{0, 0, 0, 0})
	testing.expect_value(t, row[last], [4]f32{2, 4, 6, 0})
	// A sequence without emission bakes the curve's value at 0 everywhere.
	flat := fume_bake_emission([]Curve_Key{{0, {1, 2, 3, 0}}, {1, {9, 9, 9, 0}}}, 0)
	testing.expect_value(t, flat[last], [4]f32{1, 2, 3, 0})
}

// A blackbody bakes Blender's Principled Volume's light at each sample's temperature, the value times its kelvins: 0 at
// 0 K, and a luminance of its intensity times BLACKBODY_SIGMA × T⁴ where no channel is clamped.
// A mask takes the glow out where it is not above its threshold, or is not a number, and leaves it elsewhere.
@(test)
a_mask_keeps_the_glow_where_it_is_above_its_threshold :: proc(t: ^testing.T) {
	mask := []f32{0, 0.05, 0.1, 0.5, -1, math.nan_f32(), math.inf_f32(1)}
	emission := []f32{1, 2, 3, 4, 5, 6, 7}
	fume_mask_emission(emission, mask, 0.05)
	testing.expect(t, slice.equal(emission, []f32{0, 0, 3, 4, 0, 0, 7}), fmt.tprint(emission))
	at_zero := []f32{1, 2, 3, 4, 5, 6, 7}
	fume_mask_emission(at_zero, mask, 0)
	testing.expect(t, slice.equal(at_zero, []f32{0, 2, 3, 4, 0, 0, 7}), fmt.tprint(at_zero))
}

@(test)
a_blackbody_bakes_by_the_fourth_power_of_its_temperature :: proc(t: ^testing.T) {
	// 100 K a sample, to 6,300 K.
	row := fume_bake_emission(Fume_Blackbody{kelvin = 2, intensity = 1}, 3150)
	bright := fume_bake_emission(Fume_Blackbody{kelvin = 2, intensity = 3}, 3150)
	testing.expect_value(t, row[0], [4]f32{})
	testing.expect(t, fume_row_finite(row))
	for sample, i in row {
		kelvin := 100 * f64(i)
		testing.expectf(
			t,
			sample.r >= 0 && sample.g >= 0 && sample.b >= 0 && sample.w == 0,
			"%v K: %v",
			kelvin,
			sample,
		)
		for c in 0 ..< 3 {
			testing.expectf(
				t,
				abs(bright[i][c] - 3 * sample[c]) <= 1e-6 * bright[i][c],
				"%v K: %v and %v",
				kelvin,
				sample,
				bright[i],
			)
		}
		// Blue is clamped up to about 2,000 K.
		if kelvin >= 2500 {
			luminance := 0.2126 * f64(sample.r) + 0.7152 * f64(sample.g) + 0.0722 * f64(sample.b)
			want := BLACKBODY_SIGMA * kelvin * kelvin * kelvin * kelvin
			testing.expectf(
				t,
				abs(luminance / want - 1) < 0.01,
				"%v K: a luminance of %v against %v",
				kelvin,
				luminance,
				want,
			)
		}
	}
	testing.expect(t, row[40].r > row[20].r && row[20].r > row[10].r)
	// A sequence without emission bakes none, and nor does an intensity of 0.
	testing.expect_value(
		t,
		fume_bake_emission(Fume_Blackbody{2, 1}, 0)[format.FUME_EMISSION_SAMPLES - 1],
		[4]f32{},
	)
	testing.expect_value(
		t,
		fume_bake_emission(Fume_Blackbody{2, 0}, 3150),
		format.Fume_Emission_Row{},
	)
	// A light too large for an f32 is not finite.
	testing.expect(t, !fume_row_finite(fume_bake_emission(Fume_Blackbody{1e30, 1}, 1)))
}

@(test)
fume_mistakes_are_problems_at_their_lines :: proc(t: ^testing.T) {
	PUFF :: "fume 1\nsource = puff 1 1\n"
	FRAMES :: "fume 1\nframes = a.vdb\n"
	cases := []struct {
		text: string,
		line: int,
	} {
		{"source = puff 1 1\n", 1},
		{"fume 2\n", 1},
		{"fume 1\n", 1},
		{"fume 1\nrate = 30\n", 1},
		{PUFF + "colour = 1\n", 3},
		{PUFF + "rate\n", 3},
		{PUFF + "rate = 0\n", 3},
		{PUFF + "rate = 30\nrate = 60\n", 4},
		{PUFF + "end = bounce\n", 3},
		{PUFF + "scale = -1\n", 3},
		{PUFF + "up = x\n", 3},
		{PUFF + "voxel = -0.1\n", 3},
		{PUFF + "threshold = 1\n", 3},
		{PUFF + "mips = 3\n", 3},
		{PUFF + "extinction = -1\n", 3},
		{PUFF + "albedo = 0.5 0.5\n", 3},
		{PUFF + "albedo = 0.5 2 0.5\n", 3},
		{PUFF + "anisotropy = 1\n", 3},
		{PUFF + "frames = a.vdb\n", 3},
		{"fume 1\nsource = puff 0 1\n", 2},
		{"fume 1\nsource = puff 1\n", 2},
		{"fume 1\nsource = puff 1 -1\n", 2},
		{"fume 1\nsource = cloud 1 1\n", 2},
		{"fume 1\nframes = smoke_####.vdb\n", 2},
		{"fume 1\nframes = smoke.vdb 1 2\n", 2},
		{"fume 1\nframes = s_##_##.vdb 1 2\n", 2},
		{"fume 1\nframes = s_##.vdb 5 2\n", 2},
		{"fume 1\nframes = s_##.vdb -1 2\n", 2},
		{"fume 1\nframes = s_##.vdb 1 100\n", 2},
		{"fume 1\nframes = s_##.vdb 1 x\n", 2},
		{"fume 1\nframes = s_###################.vdb 0 9223372036854775807\n", 2},
		{FRAMES + "emission_grid = flames\n", 3},
		{FRAMES + "emission = 0:1,1,1\n", 3},
		{FRAMES + "emission_grid = a b\nemission = 0:1,1,1\n", 3},
		{FRAMES + "emission_grid = flames\nemission = 0.5:1,1,1 0.2:1,1,1\n", 4},
		{FRAMES + "emission_grid = flames\nemission = -1:1,1,1\n", 4},
		{FRAMES + "emission_grid = flames\nemission = 0:1,-1,1\n", 4},
		{FRAMES + "emission_grid = flames\nemission = 0:1,1\n", 4},
		{FRAMES + "emission_grid = flames\nemission =\n", 4},
		{FRAMES + "emission_grid = temperature\nemission = blackbody\n", 4},
		{FRAMES + "emission_grid = temperature\nemission = blackbody 0\n", 4},
		{FRAMES + "emission_grid = temperature\nemission = blackbody -1\n", 4},
		{FRAMES + "emission_grid = temperature\nemission = blackbody inf\n", 4},
		{FRAMES + "emission_grid = temperature\nemission = blackbody hot\n", 4},
		{FRAMES + "emission_grid = temperature\nemission = blackbody 1 -2\n", 4},
		{FRAMES + "emission_grid = temperature\nemission = blackbody 1 nan\n", 4},
		{FRAMES + "emission_grid = temperature\nemission = blackbody 1 2 3\n", 4},
		{FRAMES + "emission_mask = flames\n", 3},
		{FRAMES + "emission_grid = temperature\nemission = blackbody 1\nemission_mask =\n", 5},
		{
			FRAMES +
			"emission_grid = temperature\nemission = blackbody 1\nemission_mask = flames 1 2\n",
			5,
		},
		{
			FRAMES +
			"emission_grid = temperature\nemission = blackbody 1\nemission_mask = flames -1\n",
			5,
		},
		{
			FRAMES +
			"emission_grid = temperature\nemission = blackbody 1\nemission_mask = flames nan\n",
			5,
		},
		{
			FRAMES +
			"emission_grid = temperature\nemission = blackbody 1\nemission_mask = flames hot\n",
			5,
		},
	}
	for c in cases {
		_, problems := fume_parse(c.text, context.temp_allocator)
		testing.expectf(
			t,
			len(problems) == 1 && problems[0].line == c.line,
			"%q: %v",
			c.text,
			problems,
		)
	}
}

@(test)
fumes_cook_to_fume_blobs :: proc(t: ^testing.T) {
	PUFF :: "fume 1\nsource = puff 0.5 7\nextinction = 6\nalbedo = 0.85\n"
	tree := make_tree(
		t,
		{
			{"content/fumes/puff.fume", PUFF},
			{"content/fumes/broken.fume", "fume 1\nsource = puff 1 1\nrate = fast\n"},
			{"content/fumes/smoke.fume", "fume 1\nframes = smoke/smoke_##.vdb 1 10\n"},
		},
	)
	defer remove_tree(tree)
	options := tree_options(tree)
	pass := cook(options, {.Fume}, log_problems = false)
	// The puff cooks; the broken fume fails at its line; and a fume's frames fail at theirs, as the cooker reads no
	// OpenVDB yet.
	testing.expect(t, !pass.ok)
	testing.expect_value(t, pass.cooked[.Fume], 1)
	at := fume_problem_lines(pass, "broken.fume")
	testing.expect(t, slice.equal(at, []int{3}), fmt.tprint(at))
	at = fume_problem_lines(pass, "smoke.fume")
	testing.expect(t, slice.equal(at, []int{2}), fmt.tprint(at))

	guid := tree_guid(t, tree, "fumes/puff.fume")
	data := tree_blob(t, tree, guid)
	blob, ok := format.fume_view(data)
	testing.expect(t, ok)
	if !ok {
		return
	}
	testing.expect_value(t, blob.frame_count, 1)
	testing.expect_value(t, blob.mip_count, 2)
	testing.expect_value(t, blob.extinction, 6)
	testing.expect_value(t, blob.albedo, [3]f32{0.85, 0.85, 0.85})
	testing.expect_value(t, blob.voxel, f32(0.5) / PUFF_VOXELS_PER_RADIUS)
	testing.expect(t, blob.density_max > 0)
	testing.expect_value(t, format.blob_string(data, blob.source_path), "game/fumes/puff.fume")
	for mip in u32(0) ..< 2 {
		f := format.fume_frame(data, blob, mip, 0)
		parts, parts_ok := fume_test_decompress(t, {f, format.fume_frame_block(data, f)})
		testing.expectf(t, parts_ok && f.brick_count > 0, "mip %d", mip)
		testing.expect(t, len(parts.occlusion) > 0)
		for axis in 0 ..< 3 {
			testing.expect(t, blob.bounds_min[axis] <= f.bounds_min[axis])
			testing.expect(t, f.bounds_max[axis] <= blob.bounds_max[axis])
		}
	}
	// The half-resolution copy has fewer bricks.
	testing.expect(
		t,
		format.fume_frame(data, blob, 1, 0).brick_count <
		format.fume_frame(data, blob, 0, 0).brick_count,
	)

	// A second cook finds it up to date.
	pass = cook(options, {.Fume}, log_problems = false)
	testing.expect_value(t, pass.current[.Fume], 1)

	// A fume with a problem keeps its old blob.
	key := blob.header.key
	testing.expect(
		t,
		os.write_entire_file(
			fmt.tprintf("%s/content/fumes/puff.fume", tree.dir),
			PUFF + "mips = 4\n",
		) ==
		nil,
	)
	pass = cook(options, {.Fume}, log_problems = false)
	testing.expect_value(t, pass.cooked[.Fume], 0)
	kept, kept_ok := format.fume_view(tree_blob(t, tree, guid))
	testing.expect(t, kept_ok && kept.header.key == key)
}

// fume_problem_lines is the lines of the problems that a pass found in a file of this name.
@(private = "file")
fume_problem_lines :: proc(pass: Pass, name: string) -> []int {
	lines := make([dynamic]int, context.temp_allocator)
	for p in pass.problems.list {
		if strings.has_suffix(p.file, name) {
			append(&lines, p.line)
		}
	}
	return lines[:]
}
