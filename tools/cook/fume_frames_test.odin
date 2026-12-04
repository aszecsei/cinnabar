package cook

import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

import format "cinnabar:engine/asset/format"

// The fixtures of tools/cook/testdata/fumes, made in Blender (see docs/content/kinds/fumes.md#openvdb): a sequence of
// four float frames, a still in half floats, and a frame of Blender's own cache, with five grids, zip and an index map.
@(private = "file")
FUME_FRAME_FILES := [?]struct {
	path, text: string,
} {
	{"content/fumes/tiny/tiny_0001.vdb", #load("testdata/fumes/tiny/tiny_0001.vdb", string)},
	{"content/fumes/tiny/tiny_0002.vdb", #load("testdata/fumes/tiny/tiny_0002.vdb", string)},
	{"content/fumes/tiny/tiny_0003.vdb", #load("testdata/fumes/tiny/tiny_0003.vdb", string)},
	{"content/fumes/tiny/tiny_0004.vdb", #load("testdata/fumes/tiny/tiny_0004.vdb", string)},
	{"content/fumes/tiny.vdb", #load("testdata/fumes/tiny.vdb", string)},
	{"content/fumes/blender_raw.vdb", #load("testdata/fumes/blender_raw.vdb", string)},
	{"content/fumes/corrupt.vdb", "not an OpenVDB file"},
	{
		"content/fumes/lfs.vdb",
		"version https://git-lfs.github.com/spec/v1\noid sha256:00\nsize 1\n",
	},
}

@(private = "file")
fume_frames_tree :: proc(t: ^testing.T, fumes: []struct {
		path, text: string,
	}) -> Tree {
	files := make([dynamic]struct {
			path, text: string,
		}, context.temp_allocator)
	append(&files, ..FUME_FRAME_FILES[:])
	append(&files, ..fumes)
	return make_tree(t, files[:])
}

@(private = "file")
fume_frames_problem_lines :: proc(pass: Pass, name: string) -> []int {
	lines := make([dynamic]int, context.temp_allocator)
	for p in pass.problems.list {
		if strings.has_suffix(p.file, name) {
			append(&lines, p.line)
		}
	}
	return lines[:]
}

@(test)
a_frames_pattern_names_a_file_for_each_number :: proc(t: ^testing.T) {
	paths := fume_frame_files("C:/game/fumes/smoke.fume", {"tiny/tiny_####.vdb", 1, 4})
	testing.expect(
		t,
		slice.equal(
			paths,
			[]string {
				"C:/game/fumes/tiny/tiny_0001.vdb",
				"C:/game/fumes/tiny/tiny_0002.vdb",
				"C:/game/fumes/tiny/tiny_0003.vdb",
				"C:/game/fumes/tiny/tiny_0004.vdb",
			},
		),
		fmt.tprint(paths),
	)
	still := fume_frame_files("C:/game/fumes/still.fume", {"tiny.vdb", 0, 0})
	testing.expect(t, slice.equal(still, []string{"C:/game/fumes/tiny.vdb"}), fmt.tprint(still))
	// Backslashes and .. become the scan's clean paths, which the daemon's watch compares.
	shared := fume_frame_files("C:/game/fumes/still.fume", {"..\\shared\\./tiny_##.vdb", 1, 1})
	testing.expect(
		t,
		slice.equal(shared, []string{"C:/game/shared/tiny_01.vdb"}),
		fmt.tprint(shared),
	)
}

// A Z-up file's lattice point (x, y, z) is the fume's (-x, z, -y), and a Y-up file's is (-x, y, z), as a stage's axes
// are: a box with a different size on each axis and one sample set tells a turn from a mirror.
@(test)
a_files_axes_become_the_fumes :: proc(t: ^testing.T) {
	size := [3]int{2, 3, 4}
	samples := make([]f32, 24, context.temp_allocator)
	low := [3]i32{10, 20, 30}
	// Lattice point (11, 22, 33) of the file.
	samples[1 + 2 * (2 + 3 * 3)] = 7
	cases := []struct {
		up:    Fume_Up,
		size:  [3]int,
		point: [3]i32,
	}{{.Y, {2, 3, 4}, {-11, 22, 33}}, {.Z, {2, 4, 3}, {-11, 33, -22}}}
	for c in cases {
		g := vdb_to_fume(samples, low, size, 0.5, c.up, context.temp_allocator)
		testing.expectf(t, g.size == c.size, "%v: %v", c.up, g.size)
		at := c.point - g.origin
		inside := at.x >= 0 && at.y >= 0 && at.z >= 0
		testing.expectf(
			t,
			inside && fume_grid_at(g, {int(at.x), int(at.y), int(at.z)}) == 7,
			"%v: origin %v",
			c.up,
			g.origin,
		)
		total: f32
		for s in g.samples {
			total += s
		}
		testing.expect_value(t, total, 7)
	}
}

@(test)
fumes_cook_from_openvdb_frames :: proc(t: ^testing.T) {
	tree := fume_frames_tree(
		t,
		{
			{
				"content/fumes/sequence.fume",
				"fume 1\nframes = tiny/tiny_####.vdb 1 4\nup = z\nend = clear\n",
			},
			{"content/fumes/still.fume", "fume 1\nframes = tiny.vdb\nup = z\n"},
			{"content/fumes/coarse.fume", "fume 1\nframes = tiny.vdb\nup = z\nvoxel = 0.08\n"},
			{
				"content/fumes/scaled.fume",
				"fume 1\nframes = tiny.vdb\nup = z\nscale = 2\nmips = 1\n",
			},
			{
				"content/fumes/raw.fume",
				"fume 1\nframes = blender_raw.vdb\nup = z\ngrid = density\n",
			},
			{"content/fumes/missing.fume", "fume 1\nframes = tiny/tiny_####.vdb 1 5\n"},
			{"content/fumes/no_grid.fume", "fume 1\nframes = tiny.vdb\nup = z\ngrid = smoke\n"},
			{"content/fumes/vector.fume", "fume 1\ngrid = velocity\nframes = blender_raw.vdb\n"},
			{"content/fumes/corrupt.fume", "fume 1\nframes = corrupt.vdb\n"},
			{"content/fumes/lfs.fume", "fume 1\nframes = lfs.vdb\n"},
			{"content/fumes/fine.fume", "fume 1\nframes = tiny.vdb\nup = z\nvoxel = 0.00001\n"},
			{
				"content/fumes/glow.fume",
				"fume 1\nframes = blender_raw.vdb\nup = z\nemission_grid = temperature\nemission = 0:0,0,0 1:4,2,1\n",
			},
			{
				"content/fumes/self_glow.fume",
				"fume 1\nframes = blender_raw.vdb\nup = z\nthreshold = 0\nemission_grid = density\nemission = 0:1,1,1\n",
			},
			{
				"content/fumes/blackbody.fume",
				"fume 1\nframes = blender_raw.vdb\nup = z\nemission_grid = temperature\nemission = blackbody 1000\n",
			},
			{
				"content/fumes/too_hot.fume",
				"fume 1\nframes = blender_raw.vdb\nup = z\nemission_grid = temperature\nemission = blackbody 1e30\n",
			},
			{
				"content/fumes/no_glow.fume",
				"fume 1\nframes = tiny.vdb\nup = z\nemission_grid = flames\nemission = 0:1,1,1\n",
			},
			{
				"content/fumes/masked.fume",
				"fume 1\nframes = blender_raw.vdb\nup = z\nemission_grid = temperature\nemission = blackbody 1000\nemission_mask = density 0.1\n",
			},
			{
				"content/fumes/unlit.fume",
				"fume 1\nframes = blender_raw.vdb\nup = z\nemission_grid = temperature\nemission = blackbody 1000\nemission_mask = flame\n",
			},
			{
				"content/fumes/no_mask.fume",
				"fume 1\nframes = blender_raw.vdb\nup = z\nemission_grid = temperature\nemission = blackbody 1000\nemission_mask = flames\n",
			},
		},
	)
	defer remove_tree(tree)
	options := tree_options(tree)
	pass := cook(options, {.Fume}, log_problems = false)
	testing.expect(t, !pass.ok)

	when OPENVDB_VERSION == "" {
		// A cooker built without OpenVDB reports each fume's frames, and cooks none.
		testing.expect_value(t, pass.cooked[.Fume], 0)
		at := fume_frames_problem_lines(pass, "sequence.fume")
		testing.expect(t, slice.equal(at, []int{2}), fmt.tprint(at))
		return
	}

	testing.expect_value(t, pass.cooked[.Fume], 10)
	// The frame that is not there, the corrupt file, the LFS pointer and a voxel that would resample the file far past
	// FUME_MAX_GRID, which is refused before the resample, are problems on the frames' line, and the grid that the file
	// lacks on the grid's, or the frames' when the text does not set it. An emission grid or a mask that it lacks is on its
	// own line, and a blackbody too hot for an f32 at the grid's largest value is on the emission's.
	for c in ([]struct {
			name: string,
			line: int,
		}{{"missing.fume", 2}, {"no_grid.fume", 4}, {"vector.fume", 2}, {"corrupt.fume", 2}, {"lfs.fume", 2}, {"fine.fume", 2}, {"no_glow.fume", 4}, {"too_hot.fume", 5}, {"no_mask.fume", 6}}) {
		lines := fume_frames_problem_lines(pass, c.name)
		testing.expectf(t, slice.equal(lines, []int{c.line}), "%s: %v", c.name, lines)
	}

	file_voxel, voxel_problem := vdb_frame_voxel(
		fmt.tprintf("%s/content/fumes/tiny.vdb", tree.dir),
		FUME_DEFAULTS,
	)
	testing.expect(t, voxel_problem == nil && file_voxel > 0, fmt.tprint(voxel_problem))

	sequence, sequence_ok := format.fume_view(
		tree_blob(t, tree, tree_guid(t, tree, "fumes/sequence.fume")),
	)
	testing.expect(t, sequence_ok)
	if sequence_ok {
		testing.expect_value(t, sequence.frame_count, 4)
		testing.expect_value(t, sequence.mip_count, 2)
		testing.expect_value(t, sequence.end, format.Fume_End.Clear)
		testing.expect(t, sequence.density_max > 0)
	}

	still_data := tree_blob(t, tree, tree_guid(t, tree, "fumes/still.fume"))
	still, still_ok := format.fume_view(still_data)
	testing.expect(t, still_ok)
	if !still_ok {
		return
	}
	// At the file's own voxel, the fume's voxel is the file's.
	testing.expect_value(t, still.voxel, file_voxel)
	testing.expect_value(t, still.frame_count, 1)
	mip0 := format.fume_frame(still_data, still, 0, 0)
	mip1 := format.fume_frame(still_data, still, 1, 0)
	// OpenVDB's resample makes the half-resolution copy, with fewer bricks in about the same box.
	testing.expect(
		t,
		mip0.brick_count > 0 && mip1.brick_count > 0 && mip1.brick_count < mip0.brick_count,
	)
	for axis in 0 ..< 3 {
		testing.expectf(
			t,
			math.abs(mip1.bounds_min[axis] - mip0.bounds_min[axis]) <= 4 * file_voxel,
			"axis %d: %v and %v",
			axis,
			mip0.bounds_min,
			mip1.bounds_min,
		)
	}

	// voxel resamples, which keeps the box and has fewer bricks.
	coarse_data := tree_blob(t, tree, tree_guid(t, tree, "fumes/coarse.fume"))
	coarse, coarse_ok := format.fume_view(coarse_data)
	testing.expect(t, coarse_ok && coarse.voxel == 0.08)
	if coarse_ok {
		testing.expect(
			t,
			format.fume_frame(coarse_data, coarse, 0, 0).brick_count < mip0.brick_count,
		)
		for axis in 0 ..< 3 {
			testing.expect(t, math.abs(coarse.bounds_min[axis] - still.bounds_min[axis]) <= 0.25)
		}
	}

	// scale makes each voxel and the box twice as large, from the same samples.
	scaled_data := tree_blob(t, tree, tree_guid(t, tree, "fumes/scaled.fume"))
	scaled, scaled_ok := format.fume_view(scaled_data)
	testing.expect(t, scaled_ok && scaled.voxel == 2 * file_voxel)
	if scaled_ok {
		testing.expect_value(
			t,
			format.fume_frame(scaled_data, scaled, 0, 0).brick_count,
			mip0.brick_count,
		)
		testing.expect_value(t, scaled.bounds_max, 2 * mip0.bounds_max)
	}

	fume_frames_check_emission(t, tree)

	// A second cook finds them up to date, without opening a file.
	pass = cook(options, {.Fume}, log_problems = false)
	testing.expect_value(t, pass.current[.Fume], 10)
	testing.expect_value(t, pass.cooked[.Fume], 0)

	// A frame's new bytes cook its fume again.
	frame := fmt.tprintf("%s/content/fumes/tiny/tiny_0002.vdb", tree.dir)
	testing.expect(
		t,
		os.write_entire_file(frame, transmute([]byte)FUME_FRAME_FILES[2].text) == nil,
	)
	pass = cook(options, {.Fume}, log_problems = false)
	testing.expect_value(t, pass.cooked[.Fume], 1)
}

// fume_frames_check_emission checks the emission that fumes_cook_from_openvdb_frames cooked from Blender's frame:
// glow.fume's is its temperature grid on the density's lattice, within a code. self_glow.fume reads its density grid
// as its emission too, with no threshold, so at each mip its emission's bricks and ranges are its density's, which they
// are only where both grids are read onto the same lattice points: as they are at mip 0, and through
// cn_vdb_resample_like onto the density's resample at mip 1.
@(private = "file")
fume_frames_check_emission :: proc(t: ^testing.T, tree: Tree) {
	data := tree_blob(t, tree, tree_guid(t, tree, "fumes/glow.fume"))
	glow, ok := format.fume_view(data)
	row := ok ? format.fume_emission(data, glow) : nil
	testing.expect(t, row != nil)
	if row == nil {
		return
	}
	testing.expect(t, row[format.FUME_EMISSION_SAMPLES - 1].x > 0)
	text, _ := fume_parse(
		"fume 1\nframes = blender_raw.vdb\nup = z\nemission_grid = temperature\nemission = 0:1,1,1\n",
		context.temp_allocator,
	)
	g, problem := vdb_frame_grid(
		fmt.tprintf("%s/content/fumes/blender_raw.vdb", tree.dir),
		text,
		glow.voxel,
		context.temp_allocator,
	)
	testing.expect(t, problem == nil && len(g.emission) == len(g.samples), fmt.tprint(problem))
	emission_max := slice.max(g.emission)
	testing.expect(t, emission_max > 0)
	// blackbody.fume reads the same grid, and its row is a blackbody's at 1,000 K for each unit of it, over its values.
	hot_data := tree_blob(t, tree, tree_guid(t, tree, "fumes/blackbody.fume"))
	hot, hot_ok := format.fume_view(hot_data)
	hot_row := hot_ok ? format.fume_emission(hot_data, hot) : nil
	testing.expect(t, hot_row != nil)
	if hot_row != nil {
		want := fume_bake_emission(Fume_Blackbody{1000, 1}, emission_max)
		testing.expectf(
			t,
			hot_row^ == want,
			"the last sample is %v against %v",
			hot_row[format.FUME_EMISSION_SAMPLES - 1],
			want[format.FUME_EMISSION_SAMPLES - 1],
		)
	}
	fume_frames_check_decoded(t, "glow.fume", data, glow, g, emission_max)

	// Blender's frame is smoke with no flame: its flame grid is 0 at every point, and its temperature is above 0 at
	// thousands. unlit.fume masks its glow by the flame, so it has none, and its row is 0.
	unlit_data := tree_blob(t, tree, tree_guid(t, tree, "fumes/unlit.fume"))
	unlit, unlit_ok := format.fume_view(unlit_data)
	unlit_row := unlit_ok ? format.fume_emission(unlit_data, unlit) : nil
	testing.expect(t, unlit_row != nil && unlit_row^ == format.Fume_Emission_Row{})

	// masked.fume masks the same grid by the density, where it is above 0.1, and has no glow elsewhere: the warm, thin
	// smoke. Its row spans the kept samples' temperatures alone.
	masked_text, _ := fume_parse(
		"fume 1\nframes = blender_raw.vdb\nup = z\nemission_grid = temperature\nemission = 0:1,1,1\nemission_mask = density 0.1\n",
		context.temp_allocator,
	)
	masked_grid, masked_problem := vdb_frame_grid(
		fmt.tprintf("%s/content/fumes/blender_raw.vdb", tree.dir),
		masked_text,
		glow.voxel,
		context.temp_allocator,
	)
	testing.expect(
		t,
		masked_problem == nil && len(masked_grid.emission) == len(g.emission),
		fmt.tprint(masked_problem),
	)
	if len(masked_grid.emission) != len(g.emission) {
		return
	}
	wrong, kept, cut: int
	for e, i in masked_grid.emission {
		if g.samples[i] > 0.1 {
			wrong += e != g.emission[i] ? 1 : 0
			kept += g.emission[i] > 0 ? 1 : 0
		} else {
			wrong += e != 0 ? 1 : 0
			cut += g.emission[i] > 0 ? 1 : 0
		}
	}
	testing.expectf(
		t,
		wrong == 0 && kept > 0 && cut > 0,
		"%d samples are wrong, of %d warm in the mask and %d warm outside it",
		wrong,
		kept,
		cut,
	)
	masked_max := slice.max(masked_grid.emission)
	testing.expect(t, masked_max > 0 && masked_max <= emission_max)
	masked_data := tree_blob(t, tree, tree_guid(t, tree, "fumes/masked.fume"))
	masked, masked_ok := format.fume_view(masked_data)
	masked_row := masked_ok ? format.fume_emission(masked_data, masked) : nil
	testing.expect(t, masked_row != nil)
	if masked_row != nil {
		testing.expect(t, masked_row^ == fume_bake_emission(Fume_Blackbody{1000, 1}, masked_max))
		fume_frames_check_decoded(t, "masked.fume", masked_data, masked, masked_grid, masked_max)
	}

	self_data := tree_blob(t, tree, tree_guid(t, tree, "fumes/self_glow.fume"))
	self, self_ok := format.fume_view(self_data)
	testing.expect(t, self_ok && self.mip_count == 2)
	if !self_ok {
		return
	}
	for mip in u32(0) ..< self.mip_count {
		frame := format.fume_frame(self_data, self, mip, 0)
		self_parts, self_parts_ok := fume_test_decompress(
			t,
			{record = frame, compressed = format.fume_frame_block(self_data, frame)},
		)
		testing.expect(t, self_parts_ok && frame.brick_count > 0)
		testing.expectf(
			t,
			slice.equal(self_parts.emission, self_parts.bricks) &&
			slice.equal(self_parts.emission_ranges, self_parts.ranges),
			"mip %d: the density's own emission is on another lattice",
			mip,
		)
	}
}

// fume_frames_check_decoded checks that each emission sample of a blob's first frame, decoded, is within a code of the
// grid's that the frame was cooked from, on the density's lattice.
@(private = "file")
fume_frames_check_decoded :: proc(
	t: ^testing.T,
	name: string,
	data: []byte,
	blob: ^format.Fume_Blob,
	g: Fume_Grid,
	emission_max: f32,
) {
	f := format.fume_frame(data, blob, 0, 0)
	parts, parts_ok := fume_test_decompress(
		t,
		{record = f, compressed = format.fume_frame_block(data, f)},
	)
	testing.expectf(t, parts_ok && len(parts.emission) == int(f.brick_count), "%s", name)
	if !parts_ok {
		return
	}
	source := Fume_Grid {
		origin  = g.origin,
		size    = g.size,
		samples = g.emission,
	}
	worst: f32
	bricks := f.extent * format.FUME_GROUP_BRICKS
	for z in 0 ..< bricks.z {
		for y in 0 ..< bricks.y {
			for x in 0 ..< bricks.x {
				index := format.fume_brick_at(parts, f, {x, y, z}) or_continue
				want := fume_cut_brick(source, f.origin / 4 + [3]i32{i32(x), i32(y), i32(z)})
				low := format.fume_range_value(parts.emission_ranges[index][0])
				high := format.fume_range_value(parts.emission_ranges[index][1])
				code := (high - low) / format.FUME_CODE_MAX * emission_max
				for s, i in want {
					decoded :=
						format.fume_sample(
							parts.emission[index],
							parts.emission_ranges[index],
							i % 5,
							i / 5 % 5,
							i / 25,
						) *
						emission_max
					worst = max(worst, abs(decoded - max(s, 0)) - code)
				}
			}
		}
	}
	testing.expectf(t, worst <= 1e-5, "%s: an emission sample is %v past its code", name, worst)
}

// A .vdb file is not an asset: the scan gives it no .meta file, and the saved index keeps no source for it.
@(test)
a_frames_file_is_not_an_asset :: proc(t: ^testing.T) {
	tree := fume_frames_tree(t, {{"content/fumes/still.fume", "fume 1\nsource = puff 0.5 1\n"}})
	defer remove_tree(tree)
	options := tree_options(tree)
	pass := cook(options, {.Fume}, log_problems = false)
	for a in pass.assets {
		testing.expectf(t, !strings.has_suffix(a.path, ".vdb"), "%s is an asset", a.path)
	}
	for f in FUME_FRAME_FILES {
		testing.expectf(
			t,
			!os.exists(fmt.tprintf("%s/%s.meta", tree.dir, f.path)),
			"%s has a .meta file",
			f.path,
		)
	}
	testing.expect(t, os.exists(fmt.tprintf("%s/content/fumes/still.fume.meta", tree.dir)))
}
