package cook

import "base:runtime"
import "core:fmt"
import "core:hash"
import "core:math"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"

import "cinnabar:core/lz4"
import core_math "cinnabar:core/math"
import format "cinnabar:engine/asset/format"
import "cinnabar:engine/random"

// Fumes are .fume text files: a sequence of frames of density, from OpenVDB files or a puff of noise that the cooker
// makes, with how they play and look (see docs/content/kinds/fumes.md#fumes). The cooker cuts each frame into sparse
// bricks of 4-bit density, and of a second grid's emission when the fume has one, bakes its occlusion, makes a copy at
// half the resolution, and writes a Fume blob with an LZ4 block for each frame of each mip.
FUME_COOK_VERSION :: "fumes 4"

// FUME_TEMPLATE is the text of a new fume, with %s for its frames, which New Fume finds from the files that the author
// picks (see docs/content/kinds/fumes.md#new-fume).
FUME_TEMPLATE :: `fume 1
# OpenVDB frames, how they play and how they look (see docs/content/kinds/fumes.md).
frames = %s
grid = density
rate = 30
end = loop
# Houdini exports Y up, and Blender Z up: set up = z for its files. EmberGen exports either, as its export sets.
up = y
# A fire's glow: its second grid, such as flames, and the light at its values, as <value>:<r>,<g>,<b> ...
# emission_grid = flames
# emission = 0:0,0,0 0.2:2,0.5,0.1 1:20,8,2
# Or a blackbody at a temperature grid's values: kelvins for each unit of the grid, and an intensity. The mask keeps the
# glow to the fire, where flames is above 0, so smoke that is still warm stays smoke.
# emission_grid = temperature
# emission = blackbody 0.3 50
# emission_mask = flames
`

// A puff's voxel, when its fume sets none, is its radius over this.
PUFF_VOXELS_PER_RADIUS :: 32
// The most lattice points that a frame's grid has on an axis as it cooks: 512³ floats are half a gigabyte.
FUME_MAX_GRID :: 512
// The most frames that a sequence names.
FUME_MAX_FRAMES :: 10000
// The rays that bake each block's occlusion.
FUME_OCCLUSION_RAYS :: 64
// The optical depth past which a ray of the occlusion stops, as its transmittance is below a step of a byte.
FUME_OCCLUSION_DEPTH :: 8

// Fume_Problem is an error in a fume's text, or with warning a warning, at a line from 1.
Fume_Problem :: struct {
	line:    int,
	message: string,
	warning: bool,
}

// Fume_Up is the up axis of a fume's files.
Fume_Up :: enum {
	Y,
	Z,
}

// Fume_Puff is `source = puff <radius> <seed>`: a ball of noise from the seed, of the radius in meters, which the
// cooker makes as one frame.
Fume_Puff :: struct {
	radius: f32,
	seed:   u32,
}

// Fume_Frames is `frames = <path> [<first> <last>]`: a path beside the .fume file, with a run of # for the digits of the
// frame's number, and the first and the last number. A path without # is one still frame.
Fume_Frames :: struct {
	pattern:     string,
	first, last: int,
}

Fume_Source :: union {
	Fume_Puff,
	Fume_Frames,
}

// Fume_Blackbody is `emission = blackbody <kelvin> [<intensity>]`: the light of a blackbody whose temperature is the
// grid's value times kelvin, times intensity (see blackbody_light).
Fume_Blackbody :: struct {
	kelvin:    f32,
	intensity: f32,
}

// Fume_Emission is the light at the values of a fume's emission grid: a curve's keys, in the effects' form, or a
// blackbody.
Fume_Emission :: union {
	[]Curve_Key,
	Fume_Blackbody,
}

// Fume_Text is a fume's text, parsed.
Fume_Text :: struct {
	source:                  Fume_Source,
	// The line that gave the source, which a problem with it names.
	source_line:             int,
	// The name of the float grid that the frames' files hold, and the line that set it, or 0.
	grid:                    string,
	grid_line:               int,
	rate:                    f32,
	end:                     format.Fume_End,
	// Meters for each unit of the files, and their up axis.
	scale:                   f32,
	up:                      Fume_Up,
	// The voxel in meters, or 0 for the source's own.
	voxel:                   f32,
	// The share of the sequence's largest density below which a sample is empty.
	threshold:               f32,
	mips:                    int,
	extinction:              f32,
	albedo:                  [3]f32,
	anisotropy:              f32,
	// The name of the frames' grid that the emission reads, the light at its values, and the lines that set each, or
	// "", nil and 0. A fume with frames has both or neither.
	emission_grid:           string,
	emission_grid_line:      int,
	emission:                Fume_Emission,
	emission_line:           int,
	// The name of the frames' grid that masks the emission, the value that a sample's mask is above where it glows,
	// and the line that sets them, or "", 0 and 0 for no mask.
	emission_mask:           string,
	emission_mask_threshold: f32,
	emission_mask_line:      int,
}

// What a fume's emission curve spans: its grid's values, which are 0 or more.
@(private = "file")
EMISSION_VALUES :: Curve_Span{0, max(f32), "a value of the grid, 0 or more"}

// fume_emits is whether a fume's frames have emission: a fume with frames that names its emission grid. A puff has
// none.
fume_emits :: proc(text: Fume_Text) -> bool {
	_, frames := text.source.(Fume_Frames)
	return frames && text.emission_grid != ""
}

// A fume's settings when its text does not give them.
FUME_DEFAULTS :: Fume_Text {
	grid       = "density",
	rate       = 30,
	end        = .Loop,
	scale      = 1,
	up         = .Y,
	threshold  = 0.004,
	mips       = 2,
	extinction = 8,
	albedo     = {0.8, 0.8, 0.8},
	anisotropy = 0.2,
}

cook_fumes :: proc(options: Cook_Options, pass: ^Pass) -> bool {
	c := fume_text_cook()
	out_dir := config_dir(options)
	indices := carry_kind(pass, {.Fume})
	if len(indices) > 0 && !make_output_dir(pass, out_dir, {.Fume}) {
		return false
	}
	ok := true
	work := Fume_Work {
		pass  = pass,
		cooks = make([dynamic]Fume_Cook, context.temp_allocator),
	}
	for i in indices {
		asset_source(pass, i)
		a := &pass.assets[i]
		settings_ok := check_settings(a^, &pass.problems)
		text, problems := fume_parse(string(source_of(a^)), context.temp_allocator)
		errors := 0
		for p in problems {
			if p.warning {
				report_warning(&pass.problems, a.path, p.line, 0, "%s", p.message)
			} else {
				report_error(&pass.problems, a.path, p.line, 0, "%s", p.message)
				errors += 1
			}
		}
		voxel: f32
		plan_problem := ""
		if errors == 0 {
			voxel, plan_problem = fume_plan(text)
			if plan_problem != "" {
				report_error(&pass.problems, a.path, text.source_line, 0, "%s", plan_problem)
			}
		}
		// A fume with an error keeps its old blob, so the running game keeps the last good version.
		if errors > 0 || plan_problem != "" || !settings_ok {
			settle(pass, i, .Failed)
			ok = false
			continue
		}
		key := text_key(c, a^)
		// The frames' files go into the key, and become the asset's inputs, which a daemon's pass looks at, before any
		// is opened: a fume that is current opens none.
		frame_paths: []string
		if frames, is_frames := text.source.(Fume_Frames); is_frames {
			frame_paths = fume_frame_files(a.path, frames)
			frames_ok: bool
			key, frames_ok = fume_frames_key(key, a, frame_paths, text.source_line, &pass.problems)
			if !frames_ok {
				settle(pass, i, .Failed)
				ok = false
				continue
			}
		}
		output := fmt.tprintf("%s/%s.blob", out_dir, guid_text(a.meta.guid))
		if cooked_key(output, .Fume, c.layout) == key && !pass.force[a.meta.guid] {
			settle(pass, i, .Current)
			continue
		}
		if len(frame_paths) > 0 {
			problem: Maybe(Vdb_Problem)
			voxel, problem = vdb_frame_voxel(frame_paths[0], text)
			if p, failed := problem.?; failed {
				report_error(
					&pass.problems,
					a.path,
					fume_problem_line(text, p),
					0,
					"%s",
					p.message,
				)
				settle(pass, i, .Failed)
				ok = false
				continue
			}
		}
		append(
			&work.cooks,
			Fume_Cook {
				asset = i,
				text = text,
				key = key,
				output = output,
				voxel = voxel,
				frame_paths = frame_paths,
			},
		)
	}
	if len(work.cooks) == 0 {
		return ok
	}

	// The jobs measure each fume's largest density first, which the threshold and the ranges are shares of, and then
	// encode each frame of each mip. Each job is one frame, which counts itself done for the progress.
	measures := make([dynamic]Fume_Job, context.temp_allocator)
	encodes := make([dynamic]Fume_Job, context.temp_allocator)
	for cook, i in work.cooks {
		frames := fume_frame_count(cook.text)
		for frame in 0 ..< frames {
			append(&measures, Fume_Job{cook = i, frame = frame})
			for mip in 0 ..< cook.text.mips {
				append(&encodes, Fume_Job{cook = i, frame = frame, mip = mip})
			}
		}
	}
	defer for job in encodes {
		delete(job.entry.compressed, runtime.heap_allocator())
	}
	// The costliest first, as parallel_for asks: a mip has an eighth of the voxels of the one before.
	slice.stable_sort_by(encodes[:], proc(x, y: Fume_Job) -> bool {
		return x.mip < y.mip
	})
	step_begin(pass, .Fume, "", len(measures) + len(encodes))
	work.jobs = measures[:]
	parallel_for(len(work.jobs), &work, fume_measure_job)
	for job in measures {
		cook := &work.cooks[job.cook]
		cook.density_max = max(cook.density_max, job.largest)
		cook.emission_max = max(cook.emission_max, job.largest_emission)
		fume_job_failed(pass, cook, job)
	}
	// The emission bakes once its largest value is known, before the encodes, which skip a fume whose light is too
	// large for its row.
	for &cook in work.cooks {
		if cook.failed || !fume_emits(cook.text) {
			continue
		}
		row := fume_bake_emission(cook.text.emission, cook.emission_max)
		if !fume_row_finite(row) {
			report_error(
				&pass.problems,
				pass.assets[cook.asset].path,
				cook.text.emission_line,
				0,
				"emission: the light at the grid's largest value, %g, is past an f32: lower the kelvins or the intensity",
				cook.emission_max,
			)
			cook.failed = true
			continue
		}
		cook.emission = row
	}
	work.jobs = encodes[:]
	parallel_for(len(work.jobs), &work, fume_encode_job)
	for job in encodes {
		fume_job_failed(pass, &work.cooks[job.cook], job)
	}

	for &cook, i in work.cooks {
		if cook.failed {
			settle(pass, cook.asset, .Failed)
			ok = false
			continue
		}
		frame_count := fume_frame_count(cook.text)
		entries := make(
			[]format.Fume_Frame_Entry,
			frame_count * cook.text.mips,
			context.temp_allocator,
		)
		cooked := true
		for job in encodes {
			if job.cook == i {
				entries[job.mip * frame_count + job.frame] = job.entry
				cooked &&= job.ok
			}
		}
		a := &pass.assets[cook.asset]
		if !cooked {
			report_error(&pass.problems, a.path, 0, 0, "a frame failed to compress")
			settle(pass, cook.asset, .Failed)
			ok = false
			continue
		}
		bounds_min, bounds_max := fume_sequence_bounds(entries)
		t := cook.text
		blob := format.fume_write(
			{
				guid = a.meta.guid,
				key = cook.key,
				frame_count = u32(frame_count),
				mip_count = u32(t.mips),
				rate = t.rate,
				end = t.end,
				voxel = cook.voxel,
				density_max = cook.density_max,
				extinction = t.extinction,
				albedo = t.albedo,
				anisotropy = t.anisotropy,
				bounds_min = bounds_min,
				bounds_max = bounds_max,
				frames = entries,
				source_path = a.name,
				emission = cook.emission,
			},
			context.temp_allocator,
		)
		result: Asset_Result = .Cooked if write_blob(cook.output, blob) else .Failed
		settle(pass, cook.asset, result)
		ok &&= !asset_failed(result)
	}
	return ok
}

fume_text_cook :: proc() -> Text_Cook {
	return {.Fume, FUME_COOK_VERSION, format.fume_layout()}
}

// Fume_Cook is a fume that cooks in this pass: its asset's index, its text, its key and blob, its voxel at mip 0, the
// largest density and emission value of its sequence once the jobs have measured them, and its baked emission.
@(private = "file")
Fume_Cook :: struct {
	asset:        int,
	text:         Fume_Text,
	key:          u64,
	output:       string,
	voxel:        f32,
	density_max:  f32,
	emission_max: f32,
	emission:     Maybe(format.Fume_Emission_Row),
	// The path of each frame's file, for frames.
	frame_paths:  []string,
	// Whether a job found a problem with a frame's file, which the encodes then skip.
	failed:       bool,
}

// Fume_Job is one frame of one mip of a fume. An encode keeps its block on the heap, as parallel_for frees each call's
// temp allocator, until the pass has written the fume's blob and frees it. A problem with the frame's file is on the
// heap too.
@(private = "file")
Fume_Job :: struct {
	cook:             int,
	frame:            int,
	mip:              int,
	largest:          f32,
	largest_emission: f32,
	entry:            format.Fume_Frame_Entry,
	ok:               bool,
	problem:          Maybe(Vdb_Problem),
}

// fume_job_failed reports the problem that a job found with its frame's file, the first of a fume's only, as one
// broken export is likely to break each of its frames alike.
@(private = "file")
fume_job_failed :: proc(pass: ^Pass, cook: ^Fume_Cook, job: Fume_Job) {
	p, failed := job.problem.?
	if !failed {
		return
	}
	if !cook.failed {
		a := pass.assets[cook.asset]
		report_error(&pass.problems, a.path, fume_problem_line(cook.text, p), 0, "%s", p.message)
	}
	cook.failed = true
	delete(p.message, runtime.heap_allocator())
}

// fume_problem_line is the line that a problem with a frame's file names: the grid's for a grid that the file lacks,
// when the text sets it, the emission grid's for an emission grid that it lacks, and the frames' otherwise.
fume_problem_line :: proc(text: Fume_Text, p: Vdb_Problem) -> int {
	switch p.missing {
	case .Grid:
		if text.grid_line > 0 {
			return text.grid_line
		}
	case .Emission_Grid:
		if text.emission_grid_line > 0 {
			return text.emission_grid_line
		}
	case .Emission_Mask:
		if text.emission_mask_line > 0 {
			return text.emission_mask_line
		}
	case .None:
	}
	return text.source_line
}

// fume_frame_files is the path of each of a fume's frames' files, beside the fume's. Each is clean, with forward
// slashes, as the scan's paths are, so that the daemon's watch finds a frame that the text names with backslashes or
// through `..`.
fume_frame_files :: proc(fume_path: string, frames: Fume_Frames) -> []string {
	paths := fume_frame_paths(frames, context.temp_allocator)
	for &p in paths {
		joined := fmt.tprintf("%s/%s", filepath.dir(fume_path), forward_slashes(p))
		p = forward_slashes(filepath.clean(joined, context.temp_allocator) or_else joined)
	}
	return paths
}

// fume_frames_key adds OpenVDB's version and each frame file's bytes to a fume's key, and makes each file one of the
// asset's inputs. A file that cannot be read, or that is a Git LFS pointer, is a problem on the frames' line.
fume_frames_key :: proc(
	text_key: u64,
	a: ^Asset_Source,
	paths: []string,
	line: int,
	problems: ^Problems,
) -> (
	u64,
	bool,
) {
	key := hash.fnv64a(transmute([]byte)fmt.tprintf("openvdb %s\x00", OPENVDB_VERSION), text_key)
	clear(&a.inputs)
	for path in paths {
		if size, modified, stamped := file_stamp(path); stamped {
			append(&a.inputs, Input_Stamp{path, size, modified})
		}
		bytes, err := os.read_entire_file(path, context.allocator)
		defer delete(bytes)
		if err != nil {
			report_error(problems, a.path, line, 0, "cannot read the frame %s: %v", path, err)
			return key, false
		}
		if strings.has_prefix(string(bytes), LFS_POINTER) {
			report_error(
				problems,
				a.path,
				line,
				0,
				"the frame %s is a Git LFS pointer, not its file: run `git lfs pull`",
				path,
			)
			return key, false
		}
		key = hash.fnv64a(bytes, key)
	}
	return key, true
}

// Fume_Work is the jobs of one of parallel_for's calls. They change only their own jobs and the pass's progress.
@(private = "file")
Fume_Work :: struct {
	pass:  ^Pass,
	cooks: [dynamic]Fume_Cook,
	jobs:  []Fume_Job,
}

@(private = "file")
fume_measure_job :: proc(data: rawptr, index: int) {
	w := (^Fume_Work)(data)
	job := &w.jobs[index]
	defer step_advance(w.pass)
	cook := w.cooks[job.cook]
	grid: Fume_Grid
	grid, job.problem = fume_source_grid(cook, cook.voxel, job.frame, context.temp_allocator)
	// An infinite sample would put every other one under the cutoff, and a NaN fails the comparison.
	for s in grid.samples {
		if s > job.largest && !math.is_inf(s) {
			job.largest = s
		}
	}
	for s in grid.emission {
		if s > job.largest_emission && !math.is_inf(s) {
			job.largest_emission = s
		}
	}
}

@(private = "file")
fume_encode_job :: proc(data: rawptr, index: int) {
	w := (^Fume_Work)(data)
	job := &w.jobs[index]
	defer step_advance(w.pass)
	cook := w.cooks[job.cook]
	if cook.failed {
		return
	}
	voxel := cook.voxel * f32(u32(1) << u32(job.mip))
	grid: Fume_Grid
	grid, job.problem = fume_source_grid(cook, voxel, job.frame, context.temp_allocator)
	if job.problem != nil {
		return
	}
	seed := u64(job.frame) << 8 | u64(job.mip)
	job.entry, job.ok = fume_encode_frame(
		grid,
		cook.density_max,
		cook.emission_max,
		cook.text.threshold,
		cook.text.extinction,
		seed,
		runtime.heap_allocator(),
	)
}

// fume_mask_emission takes the light out of each emission sample whose mask is not above the threshold, or is not a
// number: smoke that is still warm, outside a fire's flames, glows no more. The two are samples of one box.
fume_mask_emission :: proc(emission, mask: []f32, threshold: f32) {
	assert(len(emission) == len(mask))
	for &e, i in emission {
		if !(mask[i] > threshold) {
			e = 0
		}
	}
}

// fume_frame_count is how many frames a fume's source has.
fume_frame_count :: proc(text: Fume_Text) -> int {
	switch s in text.source {
	case Fume_Puff:
		return 1
	case Fume_Frames:
		return strings.index_byte(s.pattern, '#') < 0 ? 1 : s.last - s.first + 1
	}
	return 0
}

// fume_plan checks what a good fume's text asks of the cook before its jobs start, and gives a puff's voxel at mip 0.
// Its problem is on the line of the source.
fume_plan :: proc(text: Fume_Text) -> (voxel: f32, problem: string) {
	switch s in text.source {
	case Fume_Puff:
		voxel = text.voxel > 0 ? text.voxel : s.radius / PUFF_VOXELS_PER_RADIUS
		if !(voxel > 0) {
			return voxel, "the puff is too small for a voxel: make its radius larger, or set voxel"
		}
		// In 64 bits, as a large radius over a small voxel is past what an f32 or an int holds.
		across := 2 * math.ceil(f64(s.radius) / f64(voxel)) + 1
		if !(across <= FUME_MAX_GRID) {
			return voxel, fmt.tprintf(
				"the puff is %.0f voxels across, more than %d: make voxel larger",
				across,
				FUME_MAX_GRID,
			)
		}
		return voxel, ""
	case Fume_Frames:
		// The frames' voxel comes from their files, which the cook opens only once the key says that it must.
		return 0, OPENVDB_VERSION == "" ? VDB_NOT_BUILT : ""
	}
	return 0, "a fume names its frames or a source"
}

// fume_source_grid is a frame of a fume's source at a voxel, or the problem with the frame's file. The problem's
// message is on the heap, as parallel_for frees each call's temp allocator.
@(private = "file")
fume_source_grid :: proc(
	cook: Fume_Cook,
	voxel: f32,
	frame: int,
	allocator := context.allocator,
) -> (
	Fume_Grid,
	Maybe(Vdb_Problem),
) {
	switch s in cook.text.source {
	case Fume_Puff:
		return puff_grid(s, voxel, allocator), nil
	case Fume_Frames:
		g, problem := vdb_frame_grid(cook.frame_paths[frame], cook.text, voxel, allocator)
		if p, failed := problem.?; failed {
			p.message = strings.clone(p.message, runtime.heap_allocator())
			return g, p
		}
		return g, nil
	}
	return {voxel = voxel}, nil
}

// fume_bake_emission samples a fume's emission at FUME_EMISSION_SAMPLES evenly spaced values of its grid, from 0 to the
// sequence's largest, emission_max: the march finds a sample's light at its share of the largest. A curve is linear
// between its keys and held beyond them. A blackbody's temperature is the value times its kelvins, and its light can be
// too large for an f32, which fume_row_finite finds.
fume_bake_emission :: proc(
	emission: Fume_Emission,
	emission_max: f32,
) -> (
	row: format.Fume_Emission_Row,
) {
	for &sample, i in row {
		switch e in emission {
		case []Curve_Key:
			if len(e) == 0 {
				return
			}
			v := core_math.linear_value(
				e,
				emission_max * f32(i) / (format.FUME_EMISSION_SAMPLES - 1),
			)
			sample = {v.x, v.y, v.z, 0}
		case Fume_Blackbody:
			kelvin :=
				f64(e.kelvin) * f64(emission_max) * f64(i) / (format.FUME_EMISSION_SAMPLES - 1)
			light := blackbody_light(kelvin, f64(e.intensity))
			sample = {f32(light.r), f32(light.g), f32(light.b), 0}
		}
	}
	return
}

// fume_row_finite is whether each light of an emission row is finite.
fume_row_finite :: proc(row: format.Fume_Emission_Row) -> bool {
	for sample in row {
		for c in sample {
			if math.is_nan(c) || math.is_inf(c) {
				return false
			}
		}
	}
	return true
}

// fume_sequence_bounds is the box of every frame of every mip that has density, or a box of zero for none.
@(private = "file")
fume_sequence_bounds :: proc(entries: []format.Fume_Frame_Entry) -> (low, high: [3]f32) {
	any := false
	for e in entries {
		if e.record.brick_count == 0 {
			continue
		}
		if !any {
			low, high = e.record.bounds_min, e.record.bounds_max
			any = true
			continue
		}
		low = {
			min(low.x, e.record.bounds_min.x),
			min(low.y, e.record.bounds_min.y),
			min(low.z, e.record.bounds_min.z),
		}
		high = {
			max(high.x, e.record.bounds_max.x),
			max(high.y, e.record.bounds_max.y),
			max(high.z, e.record.bounds_max.z),
		}
	}
	return
}

// fume_parse parses a fume's text: the first line `fume 1`, then lines of `<setting> = <value>` (see fume_uncomment for
// its comments). It gives every problem that it finds, and the fume is good only without errors. Settings that the
// source does not use are warnings.
fume_parse :: proc(
	text: string,
	allocator := context.allocator,
) -> (
	fume: Fume_Text,
	problems: []Fume_Problem,
) {
	context.allocator = allocator
	found := make([dynamic]Fume_Problem)
	problem :: proc(found: ^[dynamic]Fume_Problem, line: int, f: string, args: ..any) {
		append(found, Fume_Problem{line = line, message = fmt.aprintf(f, ..args)})
	}
	fume = FUME_DEFAULTS
	header := false
	// Whether a line gave frames or a source, good or not, so that a bad one is not also a missing one.
	named := false
	// The line of each setting that has been given.
	given := make(map[string]int)
	lines := strings.split_lines(text)
	for raw, index in lines {
		line := index + 1
		trimmed := strings.trim_space(fume_uncomment(raw))
		if trimmed == "" {
			continue
		}
		if !header {
			fields := strings.fields(trimmed)
			if len(fields) != 2 || fields[0] != "fume" || fields[1] != "1" {
				problem(&found, line, "a fume starts with `fume 1`")
				return fume, found[:]
			}
			header = true
			continue
		}
		equals := strings.index_byte(trimmed, '=')
		if equals < 0 {
			problem(&found, line, "expected `<setting> = <value>`")
			continue
		}
		key := strings.trim_space(trimmed[:equals])
		named ||= key == "frames" || key == "source"
		if earlier, twice := given[key]; twice {
			problem(&found, line, "%s is set on line %d already", key, earlier)
			continue
		}
		// The emission's two lines count good or not, so that a bad one is not also a missing one.
		switch key {
		case "emission_grid":
			fume.emission_grid_line = line
		case "emission":
			fume.emission_line = line
		}
		if message := fume_setting(&fume, key, strings.fields(trimmed[equals + 1:]));
		   message != "" {
			problem(&found, line, "%s", message)
			continue
		}
		given[key] = line
		if key == "grid" {
			fume.grid_line = line
		}
		if key == "emission_mask" {
			fume.emission_mask_line = line
		}
		if key == "frames" || key == "source" {
			other := key == "frames" ? "source" : "frames"
			if earlier, both := given[other]; both {
				problem(
					&found,
					line,
					"a fume has frames or a source, not both: %s is on line %d",
					other,
					earlier,
				)
			}
			fume.source_line = line
		}
	}
	if !header {
		problem(&found, 1, "a fume starts with `fume 1`")
	} else if !named {
		problem(&found, 1, "a fume names its frames or a source")
	}
	_, is_puff := fume.source.(Fume_Puff)
	if !is_puff && (fume.emission_grid_line > 0) != (fume.emission_line > 0) {
		if fume.emission_grid_line > 0 {
			problem(
				&found,
				fume.emission_grid_line,
				"emission_grid needs emission, the light at its values",
			)
		} else {
			problem(
				&found,
				fume.emission_line,
				"emission needs emission_grid, the grid that it reads",
			)
		}
	}
	if !is_puff && fume.emission_mask_line > 0 && fume.emission_grid_line == 0 {
		problem(
			&found,
			fume.emission_mask_line,
			"emission_mask needs emission_grid and emission, the glow that it masks",
		)
	}
	if is_puff {
		for key in ([]string{"grid", "scale", "up", "emission_grid", "emission", "emission_mask"}) {
			if line, set := given[key]; set {
				append(
					&found,
					Fume_Problem {
						line,
						fmt.aprintf("%s is for the frames' files, so a puff does not use it", key),
						true,
					},
				)
			}
		}
	}
	return fume, found[:]
}

// fume_uncomment is a line without its comment, which a # starts at the start of the line or after a space or a tab.
// The first word after the = is a value, so `frames = ####.vdb 1 120` keeps its #s, as a # inside a word does.
@(private = "file")
fume_uncomment :: proc(line: string) -> string {
	value := -1
	if equals := strings.index_byte(line, '='); equals >= 0 {
		value = equals + 1
		for value < len(line) && (line[value] == ' ' || line[value] == '\t') {
			value += 1
		}
	}
	for i in 0 ..< len(line) {
		if line[i] == '#' && i != value && (i == 0 || line[i - 1] == ' ' || line[i - 1] == '\t') {
			return line[:i]
		}
	}
	return line
}

// fume_number parses one value as a finite number.
@(private = "file")
fume_number :: proc(values: []string) -> (n: f32, ok: bool) {
	if len(values) != 1 {
		return
	}
	n, ok = strconv.parse_f32(values[0])
	return n, ok && !math.is_nan(n) && !math.is_inf(n)
}

@(private = "file")
fume_setting :: proc(fume: ^Fume_Text, key: string, values: []string) -> string {
	switch key {
	case "frames":
		if len(values) != 1 && len(values) != 3 {
			return(
				"frames is a path, and with #s for the frame's number the first and the last number" \
			)
		}
		frames := Fume_Frames {
			pattern = values[0],
		}
		if len(values) == 3 {
			first, first_ok := strconv.parse_int(values[1], 10)
			last, last_ok := strconv.parse_int(values[2], 10)
			if !first_ok || !last_ok {
				return "frames: the first and the last number are whole numbers"
			}
			frames.first, frames.last = first, last
		}
		if message := fume_frames_check(frames, len(values) == 3); message != "" {
			return message
		}
		fume.source = frames
	case "source":
		if len(values) != 3 || values[0] != "puff" {
			return "source is `puff <radius> <seed>`"
		}
		radius, radius_ok := fume_number(values[1:2])
		seed, seed_ok := strconv.parse_u64(values[2], 10)
		if !radius_ok || radius <= 0 {
			return "source: a puff's radius is meters above 0"
		}
		if !seed_ok || seed > u64(max(u32)) {
			return fmt.tprintf("source: a puff's seed is a whole number from 0 to %d", max(u32))
		}
		fume.source = Fume_Puff{radius, u32(seed)}
	case "grid":
		if len(values) != 1 {
			return "grid is the name of the frames' float grid"
		}
		fume.grid = values[0]
	case "rate":
		n, ok := fume_number(values)
		if !ok || n <= 0 {
			return "rate is frames a second, above 0"
		}
		fume.rate = n
	case "end":
		switch len(values) == 1 ? values[0] : "" {
		case "loop":
			fume.end = .Loop
		case "hold":
			fume.end = .Hold
		case "clear":
			fume.end = .Clear
		case:
			return "end is loop, hold or clear"
		}
	case "scale":
		n, ok := fume_number(values)
		if !ok || n <= 0 {
			return "scale is meters for each unit of the files, above 0"
		}
		fume.scale = n
	case "up":
		switch len(values) == 1 ? values[0] : "" {
		case "y":
			fume.up = .Y
		case "z":
			fume.up = .Z
		case:
			return "up is y or z"
		}
	case "voxel":
		n, ok := fume_number(values)
		if !ok || n < 0 {
			return "voxel is meters, or 0 to keep the source's"
		}
		fume.voxel = n
	case "threshold":
		n, ok := fume_number(values)
		if !ok || n < 0 || n >= 1 {
			return "threshold is a share of the largest density, from 0 to below 1"
		}
		fume.threshold = n
	case "mips":
		switch len(values) == 1 ? values[0] : "" {
		case "1":
			fume.mips = 1
		case "2":
			fume.mips = 2
		case:
			return "mips is 1, or 2 for a copy at half the resolution as well"
		}
	case "extinction":
		n, ok := fume_number(values)
		if !ok || n < 0 {
			return "extinction is the optical depth of a meter at a density of 1, 0 or more"
		}
		fume.extinction = n
	case "albedo":
		if len(values) != 1 && len(values) != 3 {
			return "albedo is one share for every channel, or one for each of red, green and blue"
		}
		for v, i in values {
			n, ok := fume_number([]string{v})
			if !ok || n < 0 || n > 1 {
				return "albedo: each share is from 0 to 1"
			}
			fume.albedo[i] = n
		}
		if len(values) == 1 {
			fume.albedo = fume.albedo[0]
		}
	case "anisotropy":
		n, ok := fume_number(values)
		if !ok || n < -0.95 || n > 0.95 {
			return "anisotropy is Henyey-Greenstein's g, from -0.95 to 0.95"
		}
		fume.anisotropy = n
	case "emission_grid":
		if len(values) != 1 {
			return "emission_grid is the name of the frames' float grid that the emission reads"
		}
		fume.emission_grid = values[0]
	case "emission":
		if len(values) > 0 && values[0] == "blackbody" {
			return fume_blackbody(fume, values[1:])
		}
		keys := make([dynamic]Curve_Key)
		if message := parse_curve(values, 3, EMISSION_VALUES, &keys); message != "" {
			return fmt.tprintf("emission: %s", message)
		}
		for k in keys {
			if k.value.x < 0 || k.value.y < 0 || k.value.z < 0 {
				return "emission: each key's light is 0 or more"
			}
		}
		fume.emission = keys[:]
	case "emission_mask":
		if len(values) != 1 && len(values) != 2 {
			return "emission_mask is `<grid> [<threshold>]`: the medium glows above the threshold"
		}
		threshold: f32
		if len(values) == 2 {
			n, ok := fume_number(values[1:])
			if !ok || n < 0 {
				return "emission_mask: the threshold is 0 or more"
			}
			threshold = n
		}
		fume.emission_mask = values[0]
		fume.emission_mask_threshold = threshold
	case:
		return fmt.tprintf("unknown setting %q", key)
	}
	return ""
}

// fume_blackbody parses the numbers of `emission = blackbody <kelvin> [<intensity>]`: kelvins for each unit of the
// grid, above 0, and an intensity, 0 or more, which is 1 when the text leaves it out.
@(private = "file")
fume_blackbody :: proc(fume: ^Fume_Text, values: []string) -> string {
	if len(values) < 1 || len(values) > 2 {
		return "emission is `blackbody <kelvins for each unit of the grid> [<intensity>]`"
	}
	kelvin, kelvin_ok := fume_number(values[:1])
	if !kelvin_ok || kelvin <= 0 {
		return "emission: a blackbody's kelvins for each unit of the grid are above 0"
	}
	blackbody := Fume_Blackbody{kelvin, 1}
	if len(values) == 2 {
		ok: bool
		blackbody.intensity, ok = fume_number(values[1:])
		if !ok || blackbody.intensity < 0 {
			return "emission: a blackbody's intensity is 0 or more"
		}
	}
	fume.emission = blackbody
	return ""
}

// fume_frames_check checks a frames setting: one run of #s with the first and the last number, from 0 and in order,
// whose digits the run holds, or a path without #s and without numbers.
@(private = "file")
fume_frames_check :: proc(frames: Fume_Frames, numbered: bool) -> string {
	start := strings.index_byte(frames.pattern, '#')
	if start < 0 {
		return numbered ? "frames: a path without #s is one still frame, with no numbers" : ""
	}
	end := start
	for end < len(frames.pattern) && frames.pattern[end] == '#' {
		end += 1
	}
	if strings.index_byte(frames.pattern[end:], '#') >= 0 {
		return "frames: a path has one run of #s, for the digits of the frame's number"
	}
	if !numbered {
		return "frames: a path with #s takes the first and the last number"
	}
	if frames.first < 0 || frames.last < frames.first {
		return "frames: the first number is 0 or more, and the last is not below it"
	}
	// first and last are in order from 0, so their difference cannot overflow.
	if frames.last - frames.first >= FUME_MAX_FRAMES {
		return fmt.tprintf("frames: a fume has at most %d frames", FUME_MAX_FRAMES)
	}
	if digits := len(fmt.tprintf("%d", frames.last)); digits > end - start {
		return fmt.tprintf(
			"frames: %d has more digits than the path's %d #s",
			frames.last,
			end - start,
		)
	}
	return ""
}

// fume_frame_paths is the path of each frame that a good frames setting names, beside the .fume file: each number from
// the first to the last in place of the #s, with zeros in front to their width. A path without #s is one still frame.
fume_frame_paths :: proc(frames: Fume_Frames, allocator := context.allocator) -> []string {
	start := strings.index_byte(frames.pattern, '#')
	if start < 0 {
		paths := make([]string, 1, allocator)
		paths[0] = strings.clone(frames.pattern, allocator)
		return paths
	}
	end := start
	for end < len(frames.pattern) && frames.pattern[end] == '#' {
		end += 1
	}
	paths := make([]string, frames.last - frames.first + 1, allocator)
	for &path, i in paths {
		number := fmt.tprintf("%d", frames.first + i)
		path = strings.concatenate(
			{
				frames.pattern[:start],
				strings.repeat("0", end - start - len(number), context.temp_allocator),
				number,
				frames.pattern[end:],
			},
			allocator,
		)
	}
	return paths
}

// Fume_Grid is a frame's density on a lattice as the cooker builds it: the samples of size points from the lattice
// point origin, x fastest. Lattice point n is at n × voxel in the fume's space, in meters. emission is the emission
// grid's samples at the same points, or empty for a fume without emission.
Fume_Grid :: struct {
	origin:   [3]i32,
	size:     [3]int,
	voxel:    f32,
	samples:  []f32,
	emission: []f32,
}

// fume_grid_at is a grid's sample at a point counted from its origin, or 0 outside it.
fume_grid_at :: proc(g: Fume_Grid, p: [3]int) -> f32 {
	if p.x < 0 || p.y < 0 || p.z < 0 || p.x >= g.size.x || p.y >= g.size.y || p.z >= g.size.z {
		return 0
	}
	return g.samples[p.x + g.size.x * (p.y + g.size.y * p.z)]
}

// fume_grid_lookup is a grid's density at a place counted in voxels from its origin, between its samples.
@(private = "file")
fume_grid_lookup :: proc(g: Fume_Grid, p: [3]f32) -> f32 {
	cell := [3]f32{math.floor(p.x), math.floor(p.y), math.floor(p.z)}
	t := p - cell
	i := [3]int{int(cell.x), int(cell.y), int(cell.z)}
	result: f32
	for corner in 0 ..< 8 {
		o := [3]int{corner & 1, corner >> 1 & 1, corner >> 2}
		w := (o.x == 1 ? t.x : 1 - t.x) * (o.y == 1 ? t.y : 1 - t.y) * (o.z == 1 ? t.z : 1 - t.z)
		if w > 0 {
			result += w * fume_grid_at(g, i + o)
		}
	}
	return result
}

// puff_reach is how many voxels a puff reaches from its center on each axis.
puff_reach :: proc(radius, voxel: f32) -> int {
	return int(math.ceil(radius / voxel))
}

// puff_grid fills a ball of the puff's radius with noise from its seed, falling off toward its edge, at the lattice
// points of a voxel. The noise is a function of the place in meters, so a puff at twice the voxel has the samples of
// every other lattice point of the first.
puff_grid :: proc(puff: Fume_Puff, voxel: f32, allocator := context.allocator) -> Fume_Grid {
	reach := puff_reach(puff.radius, voxel)
	side := 2 * reach + 1
	g := Fume_Grid {
		origin  = -i32(reach),
		size    = side,
		voxel   = voxel,
		samples = make([]f32, side * side * side, allocator),
	}
	// About two features across the radius at the first octave.
	frequency := 2 / puff.radius
	for z in 0 ..< side {
		for y in 0 ..< side {
			for x in 0 ..< side {
				n := [3]int{x, y, z} - reach
				p := [3]f32{f32(n.x) * voxel, f32(n.y) * voxel, f32(n.z) * voxel}
				r := math.sqrt(p.x * p.x + p.y * p.y + p.z * p.z) / puff.radius
				if r >= 1 {
					continue
				}
				falloff := 1 - math.smoothstep(f32(0.2), 1, r)
				noise := puff_fbm(p * frequency, puff.seed)
				g.samples[x + side * (y + side * z)] = clamp(
					falloff * (0.25 + 0.75 * noise) * 1.2 - 0.1,
					0,
					1,
				)
			}
		}
	}
	return g
}

// puff_fbm is four octaves of value noise, from 0 to 1.
@(private = "file")
puff_fbm :: proc(p: [3]f32, seed: u32) -> f32 {
	sum, weight, amplitude, frequency: f32 = 0, 0, 0.5, 1
	for octave in u32(0) ..< 4 {
		sum += amplitude * puff_value_noise(p * frequency, seed + octave * 0x9e3779b9)
		weight += amplitude
		amplitude *= 0.5
		frequency *= 2.03
	}
	return sum / weight
}

// puff_value_noise is smooth noise from 0 to 1, between random values at the whole points.
@(private = "file")
puff_value_noise :: proc(p: [3]f32, seed: u32) -> f32 {
	cell := [3]f32{math.floor(p.x), math.floor(p.y), math.floor(p.z)}
	f := p - cell
	u := f * f * (3 - 2 * f)
	i := [3]i64{i64(cell.x), i64(cell.y), i64(cell.z)}
	result: f32
	for corner in 0 ..< 8 {
		o := [3]i64{i64(corner & 1), i64(corner >> 1 & 1), i64(corner >> 2)}
		w := (o.x == 1 ? u.x : 1 - u.x) * (o.y == 1 ? u.y : 1 - u.y) * (o.z == 1 ? u.z : 1 - u.z)
		q := i + o
		state :=
			u64(seed) ~
			u64(q.x) * 0x9e3779b97f4a7c15 ~
			u64(q.y) * 0xc2b2ae3d27d4eb4f ~
			u64(q.z) * 0x165667b19e3779f9
		result += w * f32(random.splitmix64(&state) >> 40) / (1 << 24)
	}
	return result
}

// fume_cut_brick is the samples of the brick at a place in bricks of the lattice: each of its FUME_BRICK_SAMPLES on
// each axis, from its corner, so its last on each positive axis is the next brick's first. Outside the grid they are 0.
fume_cut_brick :: proc(g: Fume_Grid, brick: [3]i32) -> (samples: [format.FUME_BRICK_CODES]f32) {
	corner := brick * format.FUME_BRICK_VOXELS - g.origin
	for z in 0 ..< format.FUME_BRICK_SAMPLES {
		for y in 0 ..< format.FUME_BRICK_SAMPLES {
			for x in 0 ..< format.FUME_BRICK_SAMPLES {
				p := [3]int{int(corner.x) + x, int(corner.y) + y, int(corner.z) + z}
				samples[x + format.FUME_BRICK_SAMPLES * (y + format.FUME_BRICK_SAMPLES * z)] =
					fume_grid_at(g, p)
			}
		}
	}
	return
}

// fume_encode_brick encodes a brick's samples, each from 0 to density_max. Its range is a byte each on the square-root
// scale, the minimum rounded down and the maximum rounded up, so it holds every sample, and each sample is its nearest
// code in the range. A sample of 0 in a brick is 0 again.
fume_encode_brick :: proc(
	samples: [format.FUME_BRICK_CODES]f32,
	density_max: f32,
) -> (
	brick: format.Fume_Brick,
	range: format.Fume_Range,
) {
	scale := density_max > 0 ? 1 / density_max : 0
	low, high: f32 = 1, 0
	for s in samples {
		share := clamp(s * scale, 0, 1)
		low, high = min(low, share), max(high, share)
	}
	range[0] = u8(clamp(math.floor(math.sqrt(low) * 255), 0, 255))
	range[1] = u8(clamp(math.ceil(math.sqrt(high) * 255), 0, 255))
	// The square of a rounded root can land a hair on the wrong side of the share.
	for range[0] > 0 && format.fume_range_value(range[0]) > low {
		range[0] -= 1
	}
	for range[1] < 255 && format.fume_range_value(range[1]) < high {
		range[1] += 1
	}
	base := format.fume_range_value(range[0])
	span := format.fume_range_value(range[1]) - base
	for s, i in samples {
		share := clamp(s * scale, 0, 1)
		code :=
			span > 0 ? u8(clamp(math.round((share - base) / span * format.FUME_CODE_MAX), 0, format.FUME_CODE_MAX)) : 0
		brick[i >> 1] |= code << (u8(i & 1) * 4)
	}
	return
}

// floor_div is a / b rounded down, for each axis.
@(private = "file")
floor_div :: proc(a: [3]i32, b: [3]i32) -> (q: [3]i32) {
	for i in 0 ..< 3 {
		q[i] = a[i] / b[i]
		if a[i] % b[i] != 0 && (a[i] < 0) != (b[i] < 0) {
			q[i] -= 1
		}
	}
	return
}

// fume_encode_frame packs a frame's grid into its record and its LZ4 block, in allocator:
//   1. Every sample under threshold × density_max is 0, and the others are clamped to density_max. Every emission
//      sample below 0, or that is not a number, is 0, and the others are clamped to emission_max. This changes g's
//      samples, which the steps after it read.
//   2. The grid covers the groups of the bricks that hold a sample above 0. A sample on a brick's face is in both of
//      the bricks that share it.
//   3. Each group's bricks that hold a sample above 0 are kept, in the order of their bits, with their ranges and codes,
//      and with the emission's bricks, ranges and codes at the same places. An empty brick's border is then 0 in the
//      kept brick beside it as well.
//   4. Each block's occlusion is the mean transmittance of FUME_OCCLUSION_RAYS rays from random points in it, in random
//      directions, to the edge of the grid, at the fume's extinction. The rays' randomness comes from seed, so a cook
//      gives the same blob.
// A frame without a sample above 0 has no bricks and no block. It is false only when LZ4 fails.
fume_encode_frame :: proc(
	g: Fume_Grid,
	density_max, emission_max, threshold, extinction: f32,
	seed: u64,
	allocator := context.allocator,
) -> (
	entry: format.Fume_Frame_Entry,
	ok: bool,
) {
	emissive := len(g.emission) > 0
	for &s in g.emission {
		s = !(s > 0) ? 0 : min(s, emission_max)
	}
	// The emission's samples as a grid of their own, on the same lattice, which bricks are cut from as the density's.
	emission_grid := g
	emission_grid.samples = g.emission
	cutoff := threshold * density_max
	low := [3]int{max(int), max(int), max(int)}
	high := [3]int{min(int), min(int), min(int)}
	for &s, i in g.samples {
		s = s < cutoff || !(s > 0) ? 0 : min(s, density_max)
		if s > 0 {
			p := [3]int{i % g.size.x, i / g.size.x % g.size.y, i / (g.size.x * g.size.y)}
			low = {min(low.x, p.x), min(low.y, p.y), min(low.z, p.z)}
			high = {max(high.x, p.x), max(high.y, p.y), max(high.z, p.z)}
		}
	}
	if low.x > high.x {
		return {}, true
	}
	origin := g.origin
	low_point := [3]i32{i32(low.x), i32(low.y), i32(low.z)} + origin
	high_point := [3]i32{i32(high.x), i32(high.y), i32(high.z)} + origin
	brick_voxels := [3]i32 {
		format.FUME_BRICK_VOXELS,
		format.FUME_BRICK_VOXELS,
		format.FUME_BRICK_VOXELS,
	}
	group_bricks := [3]i32 {
		i32(format.FUME_GROUP_BRICKS.x),
		i32(format.FUME_GROUP_BRICKS.y),
		i32(format.FUME_GROUP_BRICKS.z),
	}
	first_group := floor_div(floor_div(low_point - 1, brick_voxels), group_bricks)
	last_group := floor_div(floor_div(high_point, brick_voxels), group_bricks)
	extent_i := last_group - first_group + 1
	extent := [3]u32{u32(extent_i.x), u32(extent_i.y), u32(extent_i.z)}
	first_brick := first_group * group_bricks

	groups := make([]format.Fume_Group, format.fume_group_count(extent), context.temp_allocator)
	bricks := make([dynamic]format.Fume_Brick, context.temp_allocator)
	ranges := make([dynamic]format.Fume_Range, context.temp_allocator)
	emission_bricks := make([dynamic]format.Fume_Brick, context.temp_allocator)
	emission_ranges := make([dynamic]format.Fume_Range, context.temp_allocator)
	for gz in 0 ..< extent_i.z {
		for gy in 0 ..< extent_i.y {
			for gx in 0 ..< extent_i.x {
				group := &groups[gx + extent_i.x * (gy + extent_i.y * gz)]
				group.first = u32(len(bricks))
				for bit in u32(0) ..< 32 {
					local := [3]i32{i32(bit & 3), i32(bit >> 2 & 3), i32(bit >> 4)}
					brick := first_brick + [3]i32{gx, gy, gz} * group_bricks + local
					samples := fume_cut_brick(g, brick)
					if !slice.any_of_proc(samples[:], proc(s: f32) -> bool {return s > 0}) {
						continue
					}
					encoded, range := fume_encode_brick(samples, density_max)
					append(&bricks, encoded)
					append(&ranges, range)
					if emissive {
						encoded, range = fume_encode_brick(
							fume_cut_brick(emission_grid, brick),
							emission_max,
						)
						append(&emission_bricks, encoded)
						append(&emission_ranges, range)
					}
					group.mask |= u32(1) << bit
				}
			}
		}
	}

	// The grid's box and the samples in it, counted in voxels from g's origin.
	group_voxels := [3]f32 {
		f32(format.FUME_GROUP_VOXELS.x),
		f32(format.FUME_GROUP_VOXELS.y),
		f32(format.FUME_GROUP_VOXELS.z),
	}
	corner := first_group * group_bricks * brick_voxels - origin
	box_low := [3]f32{f32(corner.x), f32(corner.y), f32(corner.z)}
	box_high := box_low + [3]f32{f32(extent.x), f32(extent.y), f32(extent.z)} * group_voxels
	block_extent := format.fume_block_extent(extent)
	occlusion := make([]u8, format.fume_group_count(block_extent), context.temp_allocator)
	block_voxels :=
		[3]f32 {
			f32(format.FUME_BLOCK_GROUPS.x),
			f32(format.FUME_BLOCK_GROUPS.y),
			f32(format.FUME_BLOCK_GROUPS.z),
		} *
		group_voxels
	for &o, i in occlusion {
		b := [3]u32 {
			u32(i) % block_extent.x,
			u32(i) / block_extent.x % block_extent.y,
			u32(i) / (block_extent.x * block_extent.y),
		}
		start := box_low + [3]f32{f32(b.x), f32(b.y), f32(b.z)} * block_voxels
		end := [3]f32 {
			min(start.x + block_voxels.x, box_high.x),
			min(start.y + block_voxels.y, box_high.y),
			min(start.z + block_voxels.z, box_high.z),
		}
		state: random.State
		random.seed(&state, seed * 0x9e3779b97f4a7c15 ~ u64(i))
		o = fume_block_occlusion(g, &state, start, end, box_low, box_high, extinction)
	}

	l := format.fume_frame_layout(extent, u32(len(bricks)), emissive)
	block := make([]byte, l.size, context.temp_allocator)
	copy(block[l.groups:], slice.to_bytes(groups))
	copy(block[l.bricks:], slice.to_bytes(bricks[:]))
	copy(block[l.ranges:], slice.to_bytes(ranges[:]))
	copy(block[l.occlusion:], occlusion)
	if emissive {
		copy(block[l.emission:], slice.to_bytes(emission_bricks[:]))
		copy(block[l.emission_ranges:], slice.to_bytes(emission_ranges[:]))
	}
	scratch := make([]byte, lz4.bound(len(block)), context.temp_allocator)
	compressed := lz4.compress(block, scratch)
	if len(compressed) == 0 {
		return {}, false
	}
	density_low :=
		[3]f32{f32(low_point.x - 1), f32(low_point.y - 1), f32(low_point.z - 1)} * g.voxel
	density_high :=
		[3]f32{f32(high_point.x + 1), f32(high_point.y + 1), f32(high_point.z + 1)} * g.voxel
	entry = {
		record = {
			size = u32(l.size),
			checksum = hash.fnv32a(compressed),
			brick_count = u32(len(bricks)),
			origin = first_group * group_bricks * brick_voxels,
			extent = extent,
			bounds_min = density_low,
			bounds_max = density_high,
			groups = u32(l.groups),
			bricks = u32(l.bricks),
			ranges = u32(l.ranges),
			occlusion = u32(l.occlusion),
			emission = u32(l.emission),
			emission_ranges = u32(l.emission_ranges),
		},
		compressed = slice.clone(compressed, allocator),
	}
	return entry, true
}

// fume_block_occlusion is a block's mean transmittance to the edge of the grid's box, as a byte: FUME_OCCLUSION_RAYS
// rays from uniform points in [start, end) in uniform directions, a voxel a step. Places are in voxels from g's origin.
@(private = "file")
fume_block_occlusion :: proc(
	g: Fume_Grid,
	state: ^random.State,
	start, end, box_low, box_high: [3]f32,
	extinction: f32,
) -> u8 {
	sum: f32
	for _ in 0 ..< FUME_OCCLUSION_RAYS {
		u := [3]f32{random.float32(state), random.float32(state), random.float32(state)}
		from := start + (end - start) * u
		z := 2 * random.float32(state) - 1
		phi := 2 * math.PI * random.float32(state)
		r := math.sqrt(max(0, 1 - z * z))
		direction := [3]f32{r * math.cos(phi), r * math.sin(phi), z}
		// Where the ray leaves the box.
		leave: f32 = math.F32_MAX
		for axis in 0 ..< 3 {
			if direction[axis] > 0 {
				leave = min(leave, (box_high[axis] - from[axis]) / direction[axis])
			} else if direction[axis] < 0 {
				leave = min(leave, (box_low[axis] - from[axis]) / direction[axis])
			}
		}
		depth: f32
		for t: f32 = 0.5; t < leave && depth < FUME_OCCLUSION_DEPTH; t += 1 {
			depth += fume_grid_lookup(g, from + direction * t) * extinction * g.voxel
		}
		sum += math.exp(-depth)
	}
	return u8(math.round(clamp(sum / FUME_OCCLUSION_RAYS, 0, 1) * 255))
}

// FUME_GRID_MAGIC starts the file of `cook fume-grid <fume> <out> [frame]`: then the frame's grid at mip 0 as the cook
// reads it, before its threshold, as little-endian origin ([3]i32, in lattice points), size ([3]i32), voxel (f32, in
// meters) and the samples (f32, x fastest), on the engine's axes. A path tracer's scene reads it, as
// samples/mygame/reference/fumes/build_reference.py does, so it shows the volume that the cooker cooks.
FUME_GRID_MAGIC :: "CNFUMEGRID1\x00"

// fume_grid_dump is `cook fume-grid <fume> <out> [frame]`, with the frame from 0.
fume_grid_dump :: proc(args: []string) -> bool {
	path, out := args[0], args[1]
	frame := 0
	if len(args) > 2 {
		n, n_ok := strconv.parse_int(args[2])
		if !n_ok || n < 0 {
			fmt.eprintfln("cook: fume-grid: %q is not a frame", args[2])
			return false
		}
		frame = n
	}
	source, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {
		fmt.eprintfln("cook: fume-grid: cannot read %s: %v", path, err)
		return false
	}
	text, problems := fume_parse(string(source), context.temp_allocator)
	for p in problems {
		if !p.warning {
			fmt.eprintfln("%s:%d: %s", path, p.line, p.message)
			return false
		}
	}
	voxel, problem := fume_plan(text)
	if problem != "" {
		fmt.eprintfln("%s:%d: %s", path, text.source_line, problem)
		return false
	}
	cook := Fume_Cook {
		text = text,
	}
	if frames, is_frames := text.source.(Fume_Frames); is_frames {
		cook.frame_paths = fume_frame_files(path, frames)
		vdb_problem: Maybe(Vdb_Problem)
		if voxel, vdb_problem = vdb_frame_voxel(cook.frame_paths[0], text); vdb_problem != nil {
			fmt.eprintfln("%s: %s", path, vdb_problem.?.message)
			return false
		}
	}
	if frame >= fume_frame_count(text) {
		fmt.eprintfln("cook: fume-grid: %s has %d frames", path, fume_frame_count(text))
		return false
	}
	g, grid_problem := fume_source_grid(cook, voxel, frame, context.temp_allocator)
	if p, failed := grid_problem.?; failed {
		fmt.eprintfln("%s: %s", path, p.message)
		return false
	}
	b := make([dynamic]byte, context.temp_allocator)
	append(&b, FUME_GRID_MAGIC)
	header := struct {
		origin: [3]i32,
		size:   [3]i32,
		voxel:  f32,
	}{g.origin, {i32(g.size.x), i32(g.size.y), i32(g.size.z)}, g.voxel}
	append(&b, ..mem.ptr_to_bytes(&header))
	append(&b, ..slice.to_bytes(g.samples))
	if werr := os.write_entire_file(out, b[:]); werr != nil {
		fmt.eprintfln("cook: fume-grid: cannot write %s: %v", out, werr)
		return false
	}
	fmt.printfln(
		"%s: frame %d, %v points from %v, voxel %v m",
		out,
		frame,
		g.size,
		g.origin,
		g.voxel,
	)
	return true
}
