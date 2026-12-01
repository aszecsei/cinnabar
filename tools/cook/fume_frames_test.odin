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

	testing.expect_value(t, pass.cooked[.Fume], 5)
	// The frame that is not there, the corrupt file, the LFS pointer and a voxel that would resample the file far past
	// FUME_MAX_GRID, which is refused before the resample, are problems on the frames' line, and the grid that the file
	// lacks on the grid's, or the frames' when the text does not set it.
	for c in ([]struct {
			name: string,
			line: int,
		}{{"missing.fume", 2}, {"no_grid.fume", 4}, {"vector.fume", 2}, {"corrupt.fume", 2}, {"lfs.fume", 2}, {"fine.fume", 2}}) {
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

	// A second cook finds them up to date, without opening a file.
	pass = cook(options, {.Fume}, log_problems = false)
	testing.expect_value(t, pass.current[.Fume], 5)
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
