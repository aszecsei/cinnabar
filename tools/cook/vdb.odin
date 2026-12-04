package cook

// Only the build with OpenVDB uses these.
@(require) import "core:c"
@(require) import "core:fmt"
@(require) import "core:math"
@(require) import "core:strings"

// The justfile passes vendor/openvdb's tag, so an OpenVDB update cooks every fume that reads frames again. It is empty
// when vendor/openvdb is not checked out: the cooker is then built without OpenVDB, cooks a fume's source and reports
// a problem for its frames (see docs/content/kinds/fumes.md#openvdb).
OPENVDB_VERSION :: #config(OPENVDB_VERSION, "")

// What a frame file that Git LFS has not fetched starts with.
LFS_POINTER :: "version https://git-lfs"

// Vdb_Missing is which of a fume's grids a frame's file lacks, if any, which a problem on that grid's line names.
Vdb_Missing :: enum {
	None,
	Grid,
	Emission_Grid,
	Emission_Mask,
}

// Vdb_Problem is what went wrong with a frame's file, and which grid the file lacks, if that is it.
Vdb_Problem :: struct {
	message: string,
	missing: Vdb_Missing,
}

// VDB_VOXEL_TOLERANCE is how far, as a share, a voxel may be from another and count as the same: a file's voxel sizes
// on its axes, and its voxel against the cook's.
VDB_VOXEL_TOLERANCE :: 1e-4

// vdb_same is whether two voxel sizes are the same within VDB_VOXEL_TOLERANCE.
vdb_same :: proc(a, b: f64) -> bool {
	return abs(a - b) <= VDB_VOXEL_TOLERANCE * max(abs(a), abs(b))
}

// Vdb_Native is how a file's grid lies on the fume's lattice without a resample, or ok false when it does not: an
// axis-aligned linear map of cubic voxels. Index i is lattice point i + offset, where the offset is the map's
// translation in whole voxels, taken down after a quarter voxel is added: exports put a voxel's middle at half a voxel,
// where rounding would turn on the float's last bit, so the cut is a quarter voxel from both 0 and 0.5. The volume moves
// by under three quarters of a voxel, by the same for every frame on one lattice.
Vdb_Native :: struct {
	voxel:  f64,
	offset: [3]i32,
	ok:     bool,
}

when OPENVDB_VERSION != "" {
	// vendor/openvdb, oneTBB and zlib, which `just openvdb` builds with cn_vdb.cpp, their C interface (see vdb/cn_vdb.h).
	// Only the cooker links them.
	foreign import openvdb {"../../build/obj/openvdb/out/cn_vdb.lib", "../../build/obj/openvdb/prefix/lib/libopenvdb.lib", "../../build/obj/openvdb/prefix/lib/tbb12.lib", "../../build/obj/openvdb/prefix/lib/zlibstatic.lib"}

	Cn_Vdb :: struct {}
	Cn_Vdb_Grid :: struct {}

	Cn_Vdb_String :: struct {
		ptr: [^]u8,
		len: c.size_t,
	}

	Cn_Vdb_Grid_Status :: enum i32 {
		Found,
		Missing,
		Not_Scalar,
		Failed,
	}

	Cn_Vdb_Transform :: struct {
		index_to_file: [16]f64,
		voxel:         [3]f64,
		linear:        i32,
	}

	@(default_calling_convention = "c")
	foreign openvdb {
		cn_vdb_open :: proc(path: cstring) -> ^Cn_Vdb ---
		cn_vdb_close :: proc(vdb: ^Cn_Vdb) ---
		cn_vdb_error :: proc(vdb: ^Cn_Vdb) -> Cn_Vdb_String ---
		cn_vdb_grid :: proc(vdb: ^Cn_Vdb, name: cstring, status: ^Cn_Vdb_Grid_Status) -> ^Cn_Vdb_Grid ---
		cn_vdb_transform :: proc(grid: ^Cn_Vdb_Grid, transform: ^Cn_Vdb_Transform) ---
		cn_vdb_active_box :: proc(grid: ^Cn_Vdb_Grid, min, max: ^[3]i32) -> i32 ---
		cn_vdb_read :: proc(vdb: ^Cn_Vdb, grid: ^Cn_Vdb_Grid, min, max: ^[3]i32, out: [^]f32) ---
		cn_vdb_resample :: proc(vdb: ^Cn_Vdb, grid: ^Cn_Vdb_Grid, voxel: f64) -> ^Cn_Vdb_Grid ---
		cn_vdb_resample_like :: proc(vdb: ^Cn_Vdb, grid, like: ^Cn_Vdb_Grid) -> ^Cn_Vdb_Grid ---
	}

	vdb_string :: proc(s: Cn_Vdb_String) -> string {
		return string(s.ptr[:s.len]) if s.len > 0 else ""
	}

	// vdb_open opens a frame's file and takes its grid, or gives the problem with them. The caller closes the handle,
	// also on a problem.
	@(private = "file")
	vdb_open :: proc(
		path, grid_name: string,
	) -> (
		vdb: ^Cn_Vdb,
		grid: ^Cn_Vdb_Grid,
		problem: Maybe(Vdb_Problem),
	) {
		vdb = cn_vdb_open(strings.clone_to_cstring(path, context.temp_allocator))
		if err := vdb_string(cn_vdb_error(vdb)); err != "" {
			return vdb, nil, Vdb_Problem{fmt.tprintf("cannot read %s: %s", path, err), .None}
		}
		grid, problem = vdb_take(vdb, path, grid_name, .Grid)
		return
	}

	// vdb_take takes an open file's float grid of that name, or gives the problem with it, as the grid that missing names.
	@(private = "file")
	vdb_take :: proc(
		vdb: ^Cn_Vdb,
		path, grid_name: string,
		missing: Vdb_Missing,
	) -> (
		grid: ^Cn_Vdb_Grid,
		problem: Maybe(Vdb_Problem),
	) {
		status: Cn_Vdb_Grid_Status
		grid = cn_vdb_grid(
			vdb,
			strings.clone_to_cstring(grid_name, context.temp_allocator),
			&status,
		)
		err := vdb_string(cn_vdb_error(vdb))
		switch status {
		case .Found:
		case .Missing, .Not_Scalar:
			return nil, Vdb_Problem {
				fmt.tprintf("%s has no float grid %q: %s", path, grid_name, err),
				missing,
			}
		case .Failed:
			return nil, Vdb_Problem {
				fmt.tprintf("cannot read the grid %q of %s: %s", grid_name, path, err),
				.None,
			}
		}
		return grid, nil
	}

	// vdb_native is how a grid's map lies on the fume's lattice without a resample.
	vdb_native :: proc(t: Cn_Vdb_Transform) -> (n: Vdb_Native) {
		if t.linear == 0 ||
		   !vdb_same(t.voxel.x, t.voxel.y) ||
		   !vdb_same(t.voxel.x, t.voxel.z) ||
		   !(t.voxel.x > 0) {
			return
		}
		m := t.index_to_file
		for r in 0 ..< 3 {
			for col in 0 ..< 4 {
				want := r == col ? t.voxel.x : 0
				if col == 3 {
					// The fourth column is the perspective's, 0 for an affine map.
					want = 0
				}
				if abs(m[r * 4 + col] - want) > VDB_VOXEL_TOLERANCE * t.voxel.x {
					return
				}
			}
		}
		for i in 0 ..< 3 {
			n.offset[i] = i32(math.floor(m[12 + i] / t.voxel.x + 0.25))
		}
		return {voxel = t.voxel.x, offset = n.offset, ok = true}
	}

	// vdb_frame_voxel is a sequence's voxel at mip 0 in meters from its first frame's file, when its text sets none.
	vdb_frame_voxel :: proc(
		path: string,
		text: Fume_Text,
	) -> (
		voxel: f32,
		problem: Maybe(Vdb_Problem),
	) {
		vdb, grid, opened := vdb_open(path, text.grid)
		defer cn_vdb_close(vdb)
		if opened != nil {
			return 0, opened
		}
		if text.voxel > 0 {
			return text.voxel, nil
		}
		t: Cn_Vdb_Transform
		cn_vdb_transform(grid, &t)
		if t.linear == 0 {
			return 0, Vdb_Problem {
				fmt.tprintf("%s's grid %q is not on a linear map: set voxel", path, text.grid),
				.None,
			}
		}
		if !vdb_same(t.voxel.x, t.voxel.y) || !vdb_same(t.voxel.x, t.voxel.z) {
			return 0, Vdb_Problem {
				fmt.tprintf("%s's voxels are %v, not cubes: set voxel", path, t.voxel),
				.None,
			}
		}
		voxel = f32(t.voxel.x * f64(text.scale))
		if !(voxel > 0) || math.is_inf(voxel) {
			return 0, Vdb_Problem {
				fmt.tprintf(
					"%s's voxels are %v, which make no voxel at a scale of %v: set voxel",
					path,
					t.voxel,
					text.scale,
				),
				.None,
			}
		}
		return voxel, nil
	}

	// vdb_frame_grid is a frame's grid in the fume's space at a voxel in meters: the file's own samples when its map lies
	// on the lattice at that voxel (Vdb_Native), and OpenVDB's resample otherwise, as for the half-resolution copy. With
	// an emission grid, its samples are over the same box of the same lattice (vdb_emission_samples), and with a mask,
	// they are 0 where the mask's are not above its threshold (fume_mask_emission).
	vdb_frame_grid :: proc(
		path: string,
		text: Fume_Text,
		voxel: f32,
		allocator := context.allocator,
	) -> (
		g: Fume_Grid,
		problem: Maybe(Vdb_Problem),
	) {
		vdb, grid, opened := vdb_open(path, text.grid)
		defer cn_vdb_close(vdb)
		if opened != nil {
			return {voxel = voxel}, opened
		}
		t: Cn_Vdb_Transform
		cn_vdb_transform(grid, &t)
		file_voxel := f64(voxel) / f64(text.scale)
		native := vdb_native(t)
		if !native.ok || !vdb_same(native.voxel, file_voxel) {
			// The resample makes the whole grid before the check below, so a voxel far too small for the file is
			// refused from the file's box first.
			if across, known := vdb_resampled_across(grid, t, file_voxel);
			   known && across > FUME_MAX_GRID {
				return {voxel = voxel}, vdb_too_large(path, across, voxel)
			}
			grid = cn_vdb_resample(vdb, grid, file_voxel)
			if grid == nil {
				return {
					voxel = voxel,
				}, Vdb_Problem{fmt.tprintf("cannot resample %s: %s", path, vdb_string(cn_vdb_error(vdb))), .None}
			}
			native = {
				voxel = file_voxel,
				ok    = true,
			}
		}
		low, high: [3]i32
		if cn_vdb_active_box(grid, &low, &high) == 0 {
			return {voxel = voxel}, nil
		}
		// Widened before the subtraction, which a box at the ends of i32 would overflow.
		size := [3]int {
			int(high.x) - int(low.x) + 1,
			int(high.y) - int(low.y) + 1,
			int(high.z) - int(low.z) + 1,
		}
		if across := max(size.x, size.y, size.z); across > FUME_MAX_GRID {
			return {voxel = voxel}, vdb_too_large(path, across, voxel)
		}
		file_samples := make([]f32, size.x * size.y * size.z, context.temp_allocator)
		cn_vdb_read(vdb, grid, &low, &high, raw_data(file_samples))
		if err := vdb_string(cn_vdb_error(vdb)); err != "" {
			return {
				voxel = voxel,
			}, Vdb_Problem{fmt.tprintf("cannot read %s: %s", path, err), .None}
		}
		g = vdb_to_fume(file_samples, low + native.offset, size, voxel, text.up, allocator)
		if text.emission_grid != "" {
			emission, emission_problem := vdb_emission_samples(
				vdb,
				path,
				text.emission_grid,
				.Emission_Grid,
				grid,
				low,
				high,
			)
			if emission_problem != nil {
				return {voxel = voxel}, emission_problem
			}
			if text.emission_mask != "" {
				mask, mask_problem := vdb_emission_samples(
					vdb,
					path,
					text.emission_mask,
					.Emission_Mask,
					grid,
					low,
					high,
				)
				if mask_problem != nil {
					return {voxel = voxel}, mask_problem
				}
				fume_mask_emission(emission, mask, text.emission_mask_threshold)
			}
			g.emission =
				vdb_to_fume(emission, low + native.offset, size, voxel, text.up, allocator).samples
		}
		return g, nil
	}

	// vdb_emission_samples reads one of the file's grids for the emission, its own or its mask, over the box from low
	// to high of the density grid's index space, x fastest: as it is where the two grids have the same map, and
	// resampled onto the density's map otherwise (cn_vdb_resample_like), so each sample is at the density's lattice
	// point. A file without the grid is a problem that names it as missing.
	@(private = "file")
	vdb_emission_samples :: proc(
		vdb: ^Cn_Vdb,
		path, name: string,
		missing: Vdb_Missing,
		density: ^Cn_Vdb_Grid,
		low, high: [3]i32,
	) -> (
		samples: []f32,
		problem: Maybe(Vdb_Problem),
	) {
		grid := vdb_take(vdb, path, name, missing) or_return
		dt, et: Cn_Vdb_Transform
		cn_vdb_transform(density, &dt)
		cn_vdb_transform(grid, &et)
		if !vdb_same_map(dt, et) {
			grid = cn_vdb_resample_like(vdb, grid, density)
			if grid == nil {
				return nil, Vdb_Problem {
					fmt.tprintf(
						"cannot resample the grid %q of %s: %s",
						name,
						path,
						vdb_string(cn_vdb_error(vdb)),
					),
					.None,
				}
			}
		}
		low, high := low, high
		size := [3]int {
			int(high.x) - int(low.x) + 1,
			int(high.y) - int(low.y) + 1,
			int(high.z) - int(low.z) + 1,
		}
		samples = make([]f32, size.x * size.y * size.z, context.temp_allocator)
		cn_vdb_read(vdb, grid, &low, &high, raw_data(samples))
		if err := vdb_string(cn_vdb_error(vdb)); err != "" {
			return nil, Vdb_Problem {
				fmt.tprintf("cannot read the grid %q of %s: %s", name, path, err),
				.None,
			}
		}
		return samples, nil
	}

	// vdb_same_map is whether two grids have one linear map, entry by entry within VDB_VOXEL_TOLERANCE of a voxel.
	@(private = "file")
	vdb_same_map :: proc(a, b: Cn_Vdb_Transform) -> bool {
		if a.linear == 0 || b.linear == 0 {
			return false
		}
		tolerance := VDB_VOXEL_TOLERANCE * max(abs(a.voxel.x), abs(b.voxel.x))
		for i in 0 ..< 16 {
			if abs(a.index_to_file[i] - b.index_to_file[i]) > tolerance {
				return false
			}
		}
		return true
	}

	// vdb_resampled_across is about how many voxels across a grid's active box is at a voxel in the file's units, from
	// the box's corners on a linear map, or known false on another map, whose resample the later check catches.
	@(private = "file")
	vdb_resampled_across :: proc(
		grid: ^Cn_Vdb_Grid,
		t: Cn_Vdb_Transform,
		file_voxel: f64,
	) -> (
		across: int,
		known: bool,
	) {
		low, high: [3]i32
		if t.linear == 0 || cn_vdb_active_box(grid, &low, &high) == 0 {
			return
		}
		m := t.index_to_file
		lowest := [3]f64{max(f64), max(f64), max(f64)}
		highest := [3]f64{min(f64), min(f64), min(f64)}
		for corner in 0 ..< 8 {
			index: [3]f64
			for r in 0 ..< 3 {
				index[r] = corner & (1 << uint(r)) != 0 ? f64(high[r]) + 1 : f64(low[r])
			}
			for col in 0 ..< 3 {
				p :=
					index[0] * m[col] + index[1] * m[4 + col] + index[2] * m[8 + col] + m[12 + col]
				lowest[col] = min(lowest[col], p)
				highest[col] = max(highest[col], p)
			}
		}
		widest :=
			max(highest.x - lowest.x, highest.y - lowest.y, highest.z - lowest.z) / file_voxel
		if !(widest < f64(max(i32))) {
			return int(max(i32)), true
		}
		return int(math.ceil(widest)), true
	}

	@(private = "file")
	vdb_too_large :: proc(path: string, across: int, voxel: f32) -> Vdb_Problem {
		return {
			fmt.tprintf(
				"%s is %d voxels across at a voxel of %v m, more than %d: make voxel larger",
				path,
				across,
				voxel,
				FUME_MAX_GRID,
			),
			.None,
		}
	}
} else {
	vdb_frame_voxel :: proc(
		path: string,
		text: Fume_Text,
	) -> (
		voxel: f32,
		problem: Maybe(Vdb_Problem),
	) {
		return 0, Vdb_Problem{VDB_NOT_BUILT, .None}
	}

	vdb_frame_grid :: proc(
		path: string,
		text: Fume_Text,
		voxel: f32,
		allocator := context.allocator,
	) -> (
		g: Fume_Grid,
		problem: Maybe(Vdb_Problem),
	) {
		return {voxel = voxel}, Vdb_Problem{VDB_NOT_BUILT, .None}
	}
}

// The problem with a fume's frames in a cooker built without OpenVDB.
VDB_NOT_BUILT :: "this cooker was built without OpenVDB, so it reads no frames: check out vendor/openvdb and run `just cook`, or use `source = puff <radius> <seed>`"

// vdb_to_fume turns a box of a file's samples, x fastest, whose first is at lattice point low of the file's axes, into a
// Fume_Grid on the engine's axes, which stage_basis gives: a Y-up file's x mirrors, and a Z-up file's z turns up to y
// first. Each lattice point goes to a lattice point, so no sample moves between them.
vdb_to_fume :: proc(
	samples: []f32,
	low: [3]i32,
	size: [3]int,
	voxel: f32,
	up: Fume_Up,
	allocator := context.allocator,
) -> Fume_Grid {
	high := low + [3]i32{i32(size.x), i32(size.y), i32(size.z)} - 1
	g := Fume_Grid {
		voxel = voxel,
	}
	switch up {
	case .Y:
		g.origin = {-high.x, low.y, low.z}
		g.size = size
	case .Z:
		g.origin = {-high.x, low.z, -high.y}
		g.size = {size.x, size.z, size.y}
	}
	g.samples = make([]f32, len(samples), allocator)
	for k in 0 ..< size.z {
		for j in 0 ..< size.y {
			for i in 0 ..< size.x {
				n := low + [3]i32{i32(i), i32(j), i32(k)}
				m: [3]i32
				switch up {
				case .Y:
					m = {-n.x, n.y, n.z}
				case .Z:
					m = {-n.x, n.z, -n.y}
				}
				at := m - g.origin
				g.samples[int(at.x) + g.size.x * (int(at.y) + g.size.y * int(at.z))] =
					samples[i + size.x * (j + size.y * k)]
			}
		}
	}
	return g
}
