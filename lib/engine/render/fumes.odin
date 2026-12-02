package render

import "core:fmt"
import "core:hash"
import "core:log"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:slice"

import "cinnabar:core"
import "cinnabar:core/gpu"
import "cinnabar:core/jobs"
import "cinnabar:core/lz4"
import "cinnabar:engine/asset"
import format "cinnabar:engine/asset/format"
import "cinnabar:engine/ecs"

// Fumes (see docs/rendering/fumes.md#fumes): a Fume_Renderer places a fume asset, a sequence of frames of density in
// sparse bricks, at its entity's Transform. Each renderer has a slot, keyed by its entity, whose clock chooses the frame
// that it shows. The frames of the sequences that the renderers ask for take ranges of one pool, which a pass copies
// them into from their blobs. Each view writes a record for each renderer that it draws, relative to its camera, and
// sets the record's bit in the screen tiles that the shown frame's box covers. Between the moments pass and the
// transparent pass, a compute pass marches each pixel's ray through up to 4 volumes of its tile, lights each sample,
// adds the volumes' optical depth and moments to the moments, and gives their light to the transparency composite (see
// docs/rendering/fumes.md#the-march).

// The traced march traces the lights that have a channel of the shadow mask, and the ambient pass reads the world probes,
// so both need Ray_Query.
FUME_MARCH_SHADER :: #load("../content/shaders/fume_march.hlsl.meta", string)
FUME_MARCH_TRACED_SHADER :: #load("../content/shaders/fume_march_traced.hlsl.meta", string)
FUME_AMBIENT_SHADER :: #load("../content/shaders/fume_ambient.hlsl.meta", string)

// The most renderers that play at once, which is also the most sequences that they ask for.
MAX_FUMES :: 256
// The most renderers that a view draws, the nearest first: a bit each in its tiles' FUME_TILE_WORDS words.
MAX_FRAME_FUMES :: 64
// A tile is FUME_TILE pixels a side, as a sprite's is.
FUME_TILE :: 32
FUME_TILE_WORDS :: MAX_FRAME_FUMES / 32
// A record's ambient light, which the ambient pass writes: Fume_Ambient in fume_common.hlsli.
FUME_AMBIENT_BYTES :: 4 * size_of([4]f32)
// The pool's size, and its unit, to which each frame's range rounds up.
FUME_POOL_BYTES :: 256 * mem.Megabyte
FUME_POOL_ALIGN :: 16
// The decompressed bytes that a frame copies into the pool at most. A frame larger than this copies alone.
FUME_COPY_BYTES :: 4 * mem.Megabyte
// The largest frame, decompressed, that a sequence may have. A frame copies through the upload ring, which is 16 MiB a
// frame on D3D12 and which the rest of the frame shares, so a sequence with a larger frame is refused.
MAX_FUME_FRAME_BYTES :: 8 * mem.Megabyte
// The most host time that a renderer that the editor plays steps by in a frame, in seconds.
MAX_FUME_DELTA :: 0.1
// A sequence's time is at most this many seconds, so that its frame's number is exact.
@(private = "file")
MAX_FUME_SECONDS :: 1e12

// Fume_Params are the march's: its step, in voxels of the volume, the most steps that a ray takes, which the step grows
// past for a longer ray, where a sample reads the other surfaces' transmittance, and the rates of its light (see
// docs/rendering/fumes.md#the-shared-light): the rate that a wave starts at, and the largest transmittance of its lanes
// under which it drops to half and to quarter rate. A threshold of 0 never drops.
Fume_Params :: struct {
	step:          f32,
	steps:         u32,
	others:        Fume_Others,
	first_rate:    Fume_Rate,
	half_under:    f32,
	quarter_under: f32,
}

// Fume_Others is where the march reads the other transparent surfaces' and the sprites' transmittance from the moments:
// at each step's depth, or once for each span of the fog's at the span's mean depth, which is cheaper and gives the same
// where the transmittance does not change along the span, as where no surface is near it. Matches FUME_OTHERS_EACH_STEP
// and FUME_OTHERS_EACH_SPAN in fume_march.hlsli.
Fume_Others :: enum u32 {
	Each_Step,
	Each_Span,
}

// Fume_Rate is how many of a wave's samples light themselves: each, one in a round of 4 steps for a block of 2 x 2
// pixels, or one in a round of 16 for a block of 4 x 4, which the block's lanes share. Matches FUME_RATE_* in
// fume_march.hlsli.
Fume_Rate :: enum u32 {
	Full,
	Half,
	Quarter,
}

// The one level of the march until the quality chooses it: High's.
FUME_PARAMS :: Fume_Params {
	step          = 1,
	steps         = 128,
	others        = .Each_Step,
	first_rate    = .Full,
	half_under    = 0.5,
	quarter_under = 0.2,
}

// Fumes is the fume renderers' state between frames, in the Renderer: their slots, the sequences that they ask for,
// the pool that holds the sequences' frames, the march's pipeline, and the lights' shadow views of the volumes.
Fumes :: struct {
	march:         Shader_Pipeline,
	march_traced:  Shader_Pipeline,
	ambient:       Shader_Pipeline,
	// The ambient pass's output, which each view's pass writes before its march reads it: an extra view's first submission
	// on each queue waits for the views before it (see begin_extra). Made when a view first runs it.
	ambient_light: gpu.Buffer,
	shadows:       Fume_Shadows,
	// A registration, made again in renderer_reload.
	renderers:     Extractor,
	// The pool, made when a sequence first takes a place in it, and its free ranges, in FUME_POOL_ALIGN units.
	pool:          gpu.Buffer,
	free:          [dynamic]Pool_Range,
	// How many times a placed sequence has given its ranges back, which a sequence that did not fit waits for.
	frees:         u64,
	slots:         [MAX_FUMES]Maybe(Fume_Slot),
	sequences:     [MAX_FUMES]Maybe(Fume_Sequence),
	frame:         u64,
	// The host's time at the last frame, and the time since then, which the renderers that the editor plays step by.
	last_wall:     f64,
	wall_delta:    f32,
	// Logged once: a renderer that found no slot or no sequence, and a view with more renderers than it draws.
	full_logged:   bool,
	view_logged:   bool,
}

// Fume_Slot is a renderer's clock: what it started from, and the time that it has played since then.
@(private)
Fume_Slot :: struct {
	entity:  ecs.Entity,
	// The renderer's asset and time, and the asset's version, when the slot started. A change of any starts it again.
	fume:    format.Guid,
	time:    f32,
	version: u32,
	// Seconds of the sequence that it has played since it started, before its end rule.
	played:  f64,
	seen:    u64,
}

// Fume_Sequence is a fume that the renderers ask for: its asset, which it keeps loaded, and its frames' places in the
// pool. It leaves in the first frame that no renderer asks for it.
@(private)
Fume_Sequence :: struct {
	guid:   format.Guid,
	handle: asset.Handle,
	seen:   u64,
	state:  Fume_Sequence_State,
}

// Fume_Sequence_State is where a sequence is: nil before its blob is read, then unloaded, placed or refused.
// change_fume_sequence is its one writer.
@(private)
Fume_Sequence_State :: union {
	Sequence_Unloaded,
	Sequence_Placed,
	Sequence_Refused,
}

// Sequence_Unloaded is a sequence whose blob did not load, which is tried again RESIDENT_RETRY_FRAMES after tried.
@(private)
Sequence_Unloaded :: struct {
	tried: u64,
}

// Sequence_Placed is a sequence whose blob's version has a range of the pool for each frame of its first mip that has
// density.
@(private)
Sequence_Placed :: struct {
	version: u32,
	// In the heap allocator, a state for each frame.
	frames:  []Fume_Frame_State,
}

// Sequence_Refused is a sequence that does not draw, which was logged once. It is tried again when its blob's version
// changes, or when its reason says (see fume_refusal_lapsed).
@(private)
Sequence_Refused :: struct {
	version: u32,
	reason:  Fume_Refusal,
}

// Fume_Refusal is why a sequence was refused, which decides what else tries it again.
@(private)
Fume_Refusal :: union #no_nil {
	Refused_Blob,
	Refused_Not_Fitting,
	Refused_Without_Pool,
}

// Refused_Blob is a blob that cannot be used as it is: it is not a fume's, a frame is larger than MAX_FUME_FRAME_BYTES,
// or a frame's block is not the one that its table names. Only a new version can mend it.
@(private)
Refused_Blob :: struct {}

// Refused_Not_Fitting is a sequence whose frames did not fit the pool's free ranges when Fumes.frees was frees. It is
// tried again when a placed sequence gives back its ranges.
@(private)
Refused_Not_Fitting :: struct {
	frees: u64,
}

// Refused_Without_Pool is a sequence for which the pool could not be made. It is tried again RESIDENT_RETRY_FRAMES after
// tried, or as soon as the pool is made for another.
@(private)
Refused_Without_Pool :: struct {
	tried: u64,
}

// Fume_Frame_State is a frame of a placed sequence: copying into its range until a frame that copies it executes, and
// then resident. A frame without density is resident in no range. Only commit_fume_copies changes it after the
// sequence is placed.
@(private)
Fume_Frame_State :: union {
	Frame_Copying,
	Frame_Resident,
}

@(private)
Frame_Copying :: struct {
	range: Pool_Range,
}

@(private)
Frame_Resident :: struct {
	range: Pool_Range,
}

// Fume_Shown is a renderer that the frame shows, in frame memory: its pose, the frame that its clock is at and where
// that frame is in the pool, its sequence's box, and its look with the renderer's density and tint, and that density,
// which the baked occlusion is raised to. The frame's own view finds them, and every view culls and bins them for its
// camera. The shadow views key what they hold by the renderer's asset, the frame's index and the blob's version, and
// march the renderers that cast.
@(private)
Fume_Shown :: struct {
	entity:       ecs.Entity,
	pose:         ecs.Transform,
	frame:        format.Fume_Frame,
	fume:         format.Guid,
	index:        u32,
	version:      u32,
	cast_shadows: bool,
	// Where the frame's block starts in the pool, in bytes.
	base:         u32,
	// The frame's voxel, in meters of the fume's space.
	voxel:        f32,
	bounds_min:   [3]f32,
	bounds_max:   [3]f32,
	density_max:  f32,
	extinction:   f32,
	albedo:       [3]f32,
	anisotropy:   f32,
	density:      f32,
}

// Fume_Record is a renderer that a view draws this frame, relative to its camera, as the march reads it.
Fume_Record :: struct {
	// The world relative to the camera, to the shown frame's grid, in voxels from its corner lattice point, as rows.
	to_grid:     [3][4]f32,
	// The shown frame's box in its grid, where its density can be above 0. Each part's offset is in bytes from the
	// pool's start.
	grid_min:    [3]f32,
	groups:      u32,
	grid_max:    [3]f32,
	bricks:      u32,
	// The frame's groups on each axis, x fastest in its table of groups.
	extent:      [3]u32,
	ranges:      u32,
	occlusion:   u32,
	// The sequence's largest density, which the bricks' ranges are shares of.
	density_max: f32,
	// The asset's extinction times the renderer's density: the optical depth of a meter of the world at a density of 1.
	extinction:  f32,
	// The frame's voxel in meters of the world, along the entity's smallest scale, which the march steps by.
	voxel:       f32,
	// The asset's albedo times the renderer's tint, and Henyey-Greenstein's g.
	albedo:      [3]f32,
	anisotropy:  f32,
	// The frame's blocks of occlusion on each axis, and the renderer's density, which the occlusion is raised to: the
	// cooker baked it at the asset's extinction, and the record's is that times the density.
	blocks:      [3]u32,
	density:     f32,
}

#assert(size_of(Fume_Record) == 144)

// Fume_Draws is what a view draws of the fumes this frame, in frame memory: its records, the nearest first, and its
// tiles' bits, FUME_TILE_WORDS words for each tile with a bit for each record, x fastest, with the pool that the
// records point into, and each record's ambient light, 0 in a view without the ambient pass.
Fume_Draws :: struct {
	records:    gpu.Upload,
	count:      int,
	tiles:      gpu.Upload,
	tile_count: [2]u32,
	pool:       Buffer,
	ambient:    Buffer,
}

// Fume_Tiles is what a box covers of a view's tiles: nothing (nil), a rect of them, or every tile for a box across the
// near plane.
Fume_Tiles :: union {
	Fume_Tile_Rect,
	Fume_Every_Tile,
}

// Fume_Tile_Rect is the tiles from min to max, both included.
Fume_Tile_Rect :: struct {
	min, max: [2]u32,
}

Fume_Every_Tile :: struct {}

// Fume_Stats is what the Resource Monitor shows of the pool: the frames that are resident in it, the bytes that the
// sequences' ranges take, and the pool's bytes, 0 before a sequence makes it.
Fume_Stats :: struct {
	frames:   u32,
	bytes:    u64,
	capacity: u64,
}

// Fume_Load is a frame that this frame copies into the pool: which frame of which sequence, its range, its block, and
// the upload that it decompresses into. ok once it decompresses into the frame that its record names.
@(private = "file")
Fume_Load :: struct {
	sequence: int,
	guid:     format.Guid,
	version:  u32,
	frame:    u32,
	range:    Pool_Range,
	record:   format.Fume_Frame,
	block:    []byte,
	upload:   gpu.Upload,
	ok:       bool,
}

// Fume_Copy is the copy pass's data, in frame memory.
@(private = "file")
Fume_Copy :: struct {
	fumes: ^Fumes,
	pool:  Buffer,
	loads: []Fume_Load,
}

fumes_init :: proc(fs: ^Fumes, platform: ^core.Platform_API, w: ^ecs.World) {
	fs.march = shader_pipeline(FUME_MARCH_SHADER)
	fs.march_traced = shader_pipeline(FUME_MARCH_TRACED_SHADER)
	fs.ambient = shader_pipeline(FUME_AMBIENT_SHADER)
	fume_shadows_init(&fs.shadows)
	fs.free = make([dynamic]Pool_Range, platform.heap_allocator)
	fumes_register(fs, w)
}

// fumes_register makes the renderers' extractor, in init and after a code reload.
fumes_register :: proc(fs: ^Fumes, w: ^ecs.World) {
	fs.renderers = extractor(w, {ecs.read(w, Fume_Renderer)})
}

fumes_destroy :: proc(fs: ^Fumes, platform: ^core.Platform_API, assets: ^asset.Assets) {
	for &entry in fs.sequences {
		if seq, ok := &entry.?; ok {
			leave_fume_sequence(fs, platform, assets, seq)
		}
		entry = nil
	}
	if fs.pool != {} {
		platform.gpu_destroy_buffer(fs.pool)
	}
	if fs.ambient_light != {} {
		platform.gpu_destroy_buffer(fs.ambient_light)
	}
	for p in ([]^Shader_Pipeline{&fs.march, &fs.march_traced, &fs.ambient}) {
		destroy_shader_pipeline(p, platform)
	}
	fume_shadows_destroy(&fs.shadows, platform)
	delete(fs.free)
	fs^ = {}
}

@(private)
sync_fume_pipelines :: proc(r: ^Renderer, force: bool) {
	sync_compute_pipeline(
		&r.fumes.march,
		r.platform,
		r.residency.assets,
		{label = "fume march"},
		force,
	)
	sync_compute_pipeline(
		&r.fumes.shadows.march,
		r.platform,
		r.residency.assets,
		{label = "fume shadows"},
		force,
	)
	// A device without Ray_Query cannot create the traced march, and has neither a shadow mask nor world probes.
	if r.caps.ray_query {
		sync_compute_pipeline(
			&r.fumes.march_traced,
			r.platform,
			r.residency.assets,
			{label = "fume march (traced)"},
			force,
		)
		sync_compute_pipeline(
			&r.fumes.ambient,
			r.platform,
			r.residency.assets,
			{label = "fume ambient"},
			force,
		)
	}
}

// begin_fumes steps the renderers' clocks and asks for their sequences, in the frame's own view, after begin_clouds and
// before the lights are uploaded. It copies the frames that wait for the pool, within the budget, and writes the view's
// records and tiles. A renderer draws the frame that its clock is at once that frame is resident. delta is the frame's
// simulation time, in seconds; a renderer in playing steps by the host's time instead while delta is 0, as the editor
// plays its selection.
@(private)
begin_fumes :: proc(f: ^Frame, w: ^ecs.World, delta: f32, hidden: []u32, playing: []ecs.Entity) {
	r := f.renderer
	fs := &r.fumes
	platform := r.platform
	if platform.time_seconds != nil || r.clock != nil {
		now := clock_seconds(r)
		fs.wall_delta = fs.last_wall > 0 ? f32(clamp(now - fs.last_wall, 0, MAX_FUME_DELTA)) : 0
		fs.last_wall = now
	}
	assets := r.residency.assets
	if assets == nil || fs.renderers.query == {} {
		return
	}
	fs.frame += 1
	// What stays first: each renderer with a fume keeps its slot and its fume's sequence. What goes gives back its slot
	// and its ranges before a new renderer or a new sequence takes any.
	keep := ecs.query_iter(w, fs.renderers.query)
	for view in ecs.query_next(&keep) {
		for e, i in ecs.entities(view) {
			renderer := ecs.column(view, EXTRACT_TERMS, Fume_Renderer)[i]
			if renderer.fume == {} {
				continue
			}
			if slot := find_fume_slot(fs, e); slot != nil {
				slot.seen = fs.frame
			}
			if seq := find_fume_sequence(fs, renderer.fume); seq != nil {
				seq.seen = fs.frame
			}
		}
	}
	for &entry in fs.slots {
		if slot, ok := entry.?; ok && slot.seen != fs.frame {
			entry = nil
		}
	}
	for &entry in fs.sequences {
		if seq, ok := &entry.?; ok && seq.seen != fs.frame {
			leave_fume_sequence(fs, platform, assets, seq)
			entry = nil
		}
	}
	shown := make([dynamic]Fume_Shown, platform.frame_allocator)
	it := ecs.query_iter(w, fs.renderers.query)
	for view in ecs.query_next(&it) {
		for e, i in ecs.entities(view) {
			renderer := ecs.column(view, EXTRACT_TERMS, Fume_Renderer)[i]
			// A renderer without a fume has no slot, so one that gets a fume starts from its time.
			if renderer.fume == {} {
				continue
			}
			slot := fume_slot(fs, e)
			if slot == nil {
				log_fumes_full(fs, "fume renderers")
				continue
			}
			slot.seen = fs.frame
			seq := ask_fume_sequence(fs, platform, assets, renderer.fume)
			if seq == nil {
				log_fumes_full(fs, "fumes")
				continue
			}
			data, blob, version, readable := fume_sequence_blob(fs, platform, assets, seq)
			if !readable {
				continue
			}
			// A hidden renderer keeps its slot and its sequence, and stands still.
			pose, visible := light_pose(w, view, i, hidden, e)
			if !visible {
				continue
			}
			seconds := step_fume_slot(
				slot,
				renderer,
				version,
				fume_duration(blob.frame_count, blob.rate),
				blob.end,
				fume_step_delta(delta, fs.wall_delta, slice_has(playing, e)),
			)
			index := fume_frame_at(seconds, blob.rate, blob.frame_count, blob.end) or_continue
			placed := seq.state.(Sequence_Placed) or_continue
			resident := placed.frames[index].(Frame_Resident) or_continue
			if resident.range.count > 0 {
				append(
					&shown,
					fume_shown(e, pose, renderer, data, blob, version, index, resident.range),
				)
			}
		}
	}
	add_fume_copy_pass(f, assets)
	if f.world != nil {
		f.world.fumes = shown[:]
	}
	fume_view_draws(f, shown[:])
}

// begin_fumes_draw gives a view other than the frame's own the renderers that the frame's own view found, culled and
// binned for this view's camera. It steps no clock and asks for no sequence.
@(private)
begin_fumes_draw :: proc(f: ^Frame) {
	if f.world != nil {
		fume_view_draws(f, f.world.fumes)
	}
}

// fume_stats is the pool's stats now.
fume_stats :: proc(r: ^Renderer) -> (stats: Fume_Stats) {
	fs := &r.fumes
	if fs.pool == {} {
		return
	}
	stats.capacity = FUME_POOL_BYTES
	for entry in fs.sequences {
		seq := entry.? or_continue
		placed := seq.state.(Sequence_Placed) or_continue
		for frame in placed.frames {
			switch s in frame {
			case Frame_Copying:
				stats.bytes += u64(s.range.count) * FUME_POOL_ALIGN
			case Frame_Resident:
				// A frame without density holds nothing in the pool.
				stats.frames += u32(s.range.count > 0)
				stats.bytes += u64(s.range.count) * FUME_POOL_ALIGN
			}
		}
	}
	return
}

// fume_frame_at is the frame of a sequence of count frames at rate frames a second that a time shows by its end rule:
// the first frame again after the last for Loop, the last for Hold, and none for Clear. A time below 0, or that is not a
// number, is 0.
fume_frame_at :: proc(
	seconds: f64,
	rate: f32,
	count: u32,
	end: format.Fume_End,
) -> (
	frame: u32,
	shown: bool,
) {
	if count == 0 || !(rate > 0) {
		return
	}
	s := seconds >= 0 ? min(seconds, MAX_FUME_SECONDS) : 0
	n := math.floor(s * f64(rate))
	switch end {
	case .Loop:
		return u32(math.mod(n, f64(count))), true
	case .Hold:
		return u32(min(n, f64(count - 1))), true
	case .Clear:
		// The end by the duration as well: count / rate times rate can round to below count, as 123 / 30 does, and
		// step_fume_slot stops a clock at exactly the duration.
		if n >= f64(count) || s >= fume_duration(count, rate) {
			return
		}
		return u32(n), true
	}
	return
}

// fume_duration is how long a sequence of count frames at rate frames a second lasts, in seconds. The clock and the
// frame that it shows take it from here, so they agree on where the sequence ends.
fume_duration :: proc(count: u32, rate: f32) -> f64 {
	return f64(count) / f64(rate)
}

// fume_step_delta is the time that a renderer's clock steps by this frame: the frame's simulation time, or while that
// is 0, the host's time for a renderer that the editor plays.
fume_step_delta :: proc(delta, wall_delta: f32, playing: bool) -> f32 {
	if delta > 0 {
		return delta
	}
	return playing ? wall_delta : 0
}

// step_fume_slot steps a slot's clock by dt and gives the time in the sequence that it shows: the renderer's time plus
// what the slot has played. A new asset, time or version starts it again. A paused renderer shows its time, and plays
// from it again when it is no longer paused. duration is the sequence's, in seconds, and end its rule after its last
// frame.
@(private)
step_fume_slot :: proc(
	slot: ^Fume_Slot,
	renderer: Fume_Renderer,
	version: u32,
	duration: f64,
	end: format.Fume_End,
	dt: f32,
) -> f64 {
	start := renderer.time >= 0 ? renderer.time : 0
	if renderer.fume != slot.fume || start != slot.time || version != slot.version {
		slot.fume, slot.time, slot.version, slot.played = renderer.fume, start, version, 0
	}
	if renderer.paused {
		slot.played = 0
		return f64(start)
	}
	scale := renderer.rate_scale > 0 ? renderer.rate_scale : 1
	if dt > 0 {
		slot.played += f64(dt) * f64(scale)
	}
	// A loop keeps its time within one turn, and a sequence that ends stops counting at its end.
	switch end {
	case .Loop:
		if duration > 0 {
			slot.played = math.mod(slot.played, duration)
		}
	case .Hold, .Clear:
		slot.played = min(slot.played, duration)
	}
	return f64(start) + slot.played
}

// fume_box is the box of every frame of a fume in the world at a pose: its center, and its half size along the pose's
// axes, which turn with its rotation. It is false for a blob that is not a fume's.
fume_box :: proc(
	data: []byte,
	pose: ecs.Transform,
) -> (
	center: ecs.World_Position,
	half: [3]f32,
	ok: bool,
) {
	blob := format.fume_view(data) or_return
	local: [3]f32
	local, half = fume_local_box(blob.bounds_min, blob.bounds_max, pose.scale)
	return ecs.position_offset(
			pose.position,
			linalg.quaternion128_mul_vector3(pose.rotation, local),
		),
		half,
		true
}

// fume_box_tiles is what a box covers of a view's tiles, from its corners relative to the camera. It is nothing for a
// box that is wholly behind the near plane, beyond an orthographic view's far plane or outside a side of the view, and
// every tile for a box that crosses a perspective view's near plane. Otherwise it is the tiles under the corners' rect
// on the screen, with a pixel more on each side for the jitter. An orthographic view projects a corner behind its near
// plane as it does any other. projection is the view's, as the shaders take it, and size its pixels.
fume_box_tiles :: proc(
	view_projection: matrix[4, 4]f32,
	rotation: quaternion128,
	projection: View_Projection,
	size: [2]u32,
	corners: [8][3]f32,
) -> Fume_Tiles {
	if size.x == 0 || size.y == 0 {
		return nil
	}
	to_view := conj(rotation)
	// A far plane of 0 is a perspective projection (see View_Projection).
	near, far := projection.z, projection.w
	behind, beyond: int
	// Outside the left, right, bottom and top sides.
	outside: [4]int
	clips: [8][4]f32
	for c, i in corners {
		z := linalg.quaternion128_mul_vector3(to_view, c).z
		behind += int(z < near)
		beyond += int(far != 0 && z > far)
		clip := view_projection * [4]f32{c.x, c.y, c.z, 1}
		outside[0] += int(clip.x < -clip.w)
		outside[1] += int(clip.x > clip.w)
		outside[2] += int(clip.y < -clip.w)
		outside[3] += int(clip.y > clip.w)
		clips[i] = clip
	}
	if behind == 8 || beyond == 8 || slice.contains(outside[:], 8) {
		return nil
	}
	if behind > 0 && far == 0 {
		return Fume_Every_Tile{}
	}
	pixels := [2]f32{f32(size.x), f32(size.y)}
	low, high := pixels, [2]f32{}
	for clip in clips {
		// As sprite_bin.hlsl places a sprite: y down.
		p := (clip.xy / clip.w * [2]f32{0.5, -0.5} + 0.5) * pixels
		low, high = linalg.min(low, p), linalg.max(high, p)
	}
	low = linalg.clamp(low - 1, 0, pixels - 1)
	high = linalg.clamp(high + 1, 0, pixels - 1)
	return Fume_Tile_Rect {
		{u32(low.x) / FUME_TILE, u32(low.y) / FUME_TILE},
		{u32(high.x) / FUME_TILE, u32(high.y) / FUME_TILE},
	}
}

// set_fume_tile_bits sets a record's bit in the tiles that it covers, of a view of tiles tiles.
set_fume_tile_bits :: proc(bits: []u32, tiles: [2]u32, covered: Fume_Tiles, record: int) {
	low, high: [2]u32
	switch c in covered {
	case Fume_Tile_Rect:
		low, high = c.min, linalg.min(c.max, tiles - 1)
	case Fume_Every_Tile:
		low, high = {0, 0}, tiles - 1
	case:
		return
	}
	word, bit := u32(record / 32), u32(1) << u32(record % 32)
	for y in low.y ..= high.y {
		for x in low.x ..= high.x {
			bits[(y * tiles.x + x) * FUME_TILE_WORDS + word] |= bit
		}
	}
}

// find_fume_slot is a renderer's slot, or nil when it has none.
@(private = "file")
find_fume_slot :: proc(fs: ^Fumes, e: ecs.Entity) -> ^Fume_Slot {
	for &entry in fs.slots {
		if slot, ok := &entry.?; ok && slot.entity == e {
			return slot
		}
	}
	return nil
}

// find_fume_sequence is a fume's sequence, or nil when no renderer has asked for it.
@(private = "file")
find_fume_sequence :: proc(fs: ^Fumes, guid: format.Guid) -> ^Fume_Sequence {
	for &entry in fs.sequences {
		if seq, ok := &entry.?; ok && seq.guid == guid {
			return seq
		}
	}
	return nil
}

// fume_slot is a renderer's slot, or a new one the first time that it is seen, or nil when every slot is in use.
@(private = "file")
fume_slot :: proc(fs: ^Fumes, e: ecs.Entity) -> ^Fume_Slot {
	empty: ^Maybe(Fume_Slot)
	for &entry in fs.slots {
		if slot, ok := &entry.?; ok {
			if slot.entity == e {
				return slot
			}
		} else if empty == nil {
			empty = &entry
		}
	}
	if empty == nil {
		return nil
	}
	empty^ = Fume_Slot {
		entity = e,
	}
	slot, _ := &empty.?
	return slot
}

// ask_fume_sequence is the sequence of a fume, which the first renderer to ask for it loads, or nil when every
// sequence is in use. It counts as asked for this frame.
@(private = "file")
ask_fume_sequence :: proc(
	fs: ^Fumes,
	platform: ^core.Platform_API,
	assets: ^asset.Assets,
	guid: format.Guid,
) -> ^Fume_Sequence {
	empty: ^Maybe(Fume_Sequence)
	for &entry in fs.sequences {
		if seq, ok := &entry.?; ok {
			if seq.guid == guid {
				seq.seen = fs.frame
				return seq
			}
		} else if empty == nil {
			empty = &entry
		}
	}
	if empty == nil {
		return nil
	}
	empty^ = Fume_Sequence {
		guid = guid,
		seen = fs.frame,
	}
	seq, _ := &empty.?
	loaded: bool
	if seq.handle, loaded = asset.load(assets, guid); !loaded {
		change_fume_sequence(fs, platform, seq, Sequence_Unloaded{fs.frame})
	}
	return seq
}

// fume_sequence_blob gives a sequence's blob and its version once it loads, and keeps the sequence's places in the
// pool up to date with them: a new version places it again, and so does a refusal that lapsed. It is false while the
// blob is not loaded, or is not a fume's.
@(private = "file")
fume_sequence_blob :: proc(
	fs: ^Fumes,
	platform: ^core.Platform_API,
	assets: ^asset.Assets,
	seq: ^Fume_Sequence,
) -> (
	data: []byte,
	blob: ^format.Fume_Blob,
	version: u32,
	ok: bool,
) {
	if unloaded, is_unloaded := seq.state.(Sequence_Unloaded); is_unloaded {
		if fs.frame - unloaded.tried < RESIDENT_RETRY_FRAMES {
			return
		}
		handle, loaded := asset.load(assets, seq.guid)
		if !loaded {
			change_fume_sequence(fs, platform, seq, Sequence_Unloaded{fs.frame})
			return
		}
		seq.handle = handle
		change_fume_sequence(fs, platform, seq, nil)
	}
	data = asset.data(assets, seq.handle) or_return
	version = asset.version(assets, seq.handle)
	// fume_view gives nil for a blob that is not a fume's.
	blob, ok = format.fume_view(data)
	switch s in seq.state {
	case Sequence_Placed:
		if s.version != version {
			place_fume_sequence(fs, platform, seq, data, blob, version)
		}
	case Sequence_Refused:
		if s.version != version || fume_refusal_lapsed(fs, s.reason) {
			place_fume_sequence(fs, platform, seq, data, blob, version)
		}
	case Sequence_Unloaded:
	case:
		place_fume_sequence(fs, platform, seq, data, blob, version)
	}
	return
}

// fume_refusal_lapsed is whether what refused a sequence may have changed for the same version of its blob.
@(private = "file")
fume_refusal_lapsed :: proc(fs: ^Fumes, reason: Fume_Refusal) -> bool {
	switch r in reason {
	case Refused_Blob:
		return false
	case Refused_Not_Fitting:
		return r.frees != fs.frees
	case Refused_Without_Pool:
		return fs.pool != {} || fs.frame - r.tried >= RESIDENT_RETRY_FRAMES
	}
	return false
}

// place_fume_sequence gives each frame of a sequence's first mip that has density a range of the pool, which it copies
// into from then on. A sequence whose frames do not all fit takes none, and is refused. blob is nil for a blob that is
// not a fume's.
@(private = "file")
place_fume_sequence :: proc(
	fs: ^Fumes,
	platform: ^core.Platform_API,
	seq: ^Fume_Sequence,
	data: []byte,
	blob: ^format.Fume_Blob,
	version: u32,
) {
	// A version that was refused before is not logged again when it is tried again.
	before, was_refused := seq.state.(Sequence_Refused)
	quiet := was_refused && before.version == version
	change_fume_sequence(fs, platform, seq, nil)
	if blob == nil {
		refuse_fume_sequence(
			fs,
			platform,
			seq,
			{version, Refused_Blob{}},
			quiet,
			data,
			nil,
			"is not a fume's blob",
		)
		return
	}
	for i in 0 ..< blob.frame_count {
		size := format.fume_frame(data, blob, 0, i).size
		if size > MAX_FUME_FRAME_BYTES {
			reason := fmt.tprintf(
				"has a frame, %d, of %.1f MiB, which is more than the %d MiB that a frame may have",
				i,
				f64(size) / mem.Megabyte,
				MAX_FUME_FRAME_BYTES / mem.Megabyte,
			)
			refused := Sequence_Refused{version, Refused_Blob{}}
			refuse_fume_sequence(fs, platform, seq, refused, quiet, data, blob, reason)
			return
		}
	}
	if fs.pool == {} {
		fs.pool = platform.gpu_create_buffer(
			{size = FUME_POOL_BYTES, usage = {.Storage}, label = "fume pool"},
			nil,
		)
		if fs.pool == {} {
			refuse_fume_sequence(
				fs,
				platform,
				seq,
				{version, Refused_Without_Pool{fs.frame}},
				quiet,
				data,
				blob,
				"has no pool",
			)
			return
		}
		clear(&fs.free)
		append(&fs.free, Pool_Range{0, FUME_POOL_BYTES / FUME_POOL_ALIGN})
	}
	frames := make([]Fume_Frame_State, blob.frame_count, platform.heap_allocator)
	for &frame, i in frames {
		record := format.fume_frame(data, blob, 0, u32(i))
		if record.size == 0 {
			frame = Frame_Resident{}
			continue
		}
		units := (record.size + FUME_POOL_ALIGN - 1) / FUME_POOL_ALIGN
		first, fits := pool_allocate(&fs.free, units)
		if !fits {
			// The ranges that it took go back. They were never placed, so no sequence that waits tries again for them.
			for taken in frames[:i] {
				if copying, is_copying := taken.(Frame_Copying); is_copying {
					pool_free(&fs.free, copying.range.first, copying.range.count)
				}
			}
			delete(frames, platform.heap_allocator)
			needed: u64
			for k in 0 ..< blob.frame_count {
				needed += u64(format.fume_frame(data, blob, 0, k).size)
			}
			reason := fmt.tprintf(
				"needs %.1f MiB for its frames, which do not fit the free ranges of the pool of %d MiB",
				f64(needed) / mem.Megabyte,
				FUME_POOL_BYTES / mem.Megabyte,
			)
			// The sequence gave back what it held at the start, so frees already counts its own ranges.
			refused := Sequence_Refused{version, Refused_Not_Fitting{fs.frees}}
			refuse_fume_sequence(fs, platform, seq, refused, quiet, data, blob, reason)
			return
		}
		frame = Frame_Copying{{first, units}}
	}
	change_fume_sequence(fs, platform, seq, Sequence_Placed{version, frames})
}

// refuse_fume_sequence refuses a sequence's version, which logs it with reason unless quiet.
@(private = "file")
refuse_fume_sequence :: proc(
	fs: ^Fumes,
	platform: ^core.Platform_API,
	seq: ^Fume_Sequence,
	refused: Sequence_Refused,
	quiet: bool,
	data: []byte,
	blob: ^format.Fume_Blob,
	reason: string,
) {
	change_fume_sequence(fs, platform, seq, refused)
	if quiet {
		return
	}
	buffer: [32]u8
	name := format.guid_format(seq.guid, &buffer)
	if blob != nil {
		name = format.blob_string(data, blob.source_path)
	}
	log.warnf("render: the fume %s %s, so it does not draw", name, reason)
}

// change_fume_sequence is the one writer of a sequence's state. A placed sequence that changes gives its ranges back to
// the pool, which the next frame's copy may write at once. That is safe on either queue: a frame's work starts after
// the previous frame's work on both queues ends (see docs/gpu/command-buffers.md#barriers), so the shadow march on the
// compute queue is done with a range before the next frame's copy writes it, and in a frame, the graph orders the
// copy and the passes that read the pool by their uses.
@(private = "file")
change_fume_sequence :: proc(
	fs: ^Fumes,
	platform: ^core.Platform_API,
	seq: ^Fume_Sequence,
	state: Fume_Sequence_State,
) {
	if placed, was_placed := seq.state.(Sequence_Placed); was_placed {
		for frame in placed.frames {
			range: Pool_Range
			switch s in frame {
			case Frame_Copying:
				range = s.range
			case Frame_Resident:
				range = s.range
			}
			if range.count > 0 {
				pool_free(&fs.free, range.first, range.count)
			}
		}
		delete(placed.frames, platform.heap_allocator)
		fs.frees += 1
	}
	seq.state = state
}

// leave_fume_sequence gives a sequence's ranges back and lets its asset go.
@(private = "file")
leave_fume_sequence :: proc(
	fs: ^Fumes,
	platform: ^core.Platform_API,
	assets: ^asset.Assets,
	seq: ^Fume_Sequence,
) {
	change_fume_sequence(fs, platform, seq, nil)
	if seq.handle != {} && assets != nil {
		asset.unload(assets, seq.handle)
	}
	seq.handle = {}
}

@(private = "file")
log_fumes_full :: proc(fs: ^Fumes, what: string) {
	if !fs.full_logged {
		log.warnf(
			"render: more than %d %s play at once, so some renderers do not play",
			MAX_FUMES,
			what,
		)
		fs.full_logged = true
	}
}

// fume_shown is a renderer's frame as the views draw it.
@(private = "file")
fume_shown :: proc(
	e: ecs.Entity,
	pose: ecs.Transform,
	renderer: Fume_Renderer,
	data: []byte,
	blob: ^format.Fume_Blob,
	version: u32,
	index: u32,
	range: Pool_Range,
) -> Fume_Shown {
	density := renderer.density > 0 ? renderer.density : 1
	tint := [3]f32{1, 1, 1}
	if renderer.tint != {} {
		tint = linalg.max(renderer.tint, 0)
	}
	return {
		entity = e,
		pose = pose,
		frame = format.fume_frame(data, blob, 0, index),
		fume = renderer.fume,
		index = index,
		version = version,
		cast_shadows = renderer.cast_shadows,
		base = range.first * FUME_POOL_ALIGN,
		voxel = blob.voxel,
		bounds_min = blob.bounds_min,
		bounds_max = blob.bounds_max,
		density_max = blob.density_max,
		extinction = blob.extinction * density,
		albedo = blob.albedo * tint,
		anisotropy = blob.anisotropy,
		density = density,
	}
}

// add_fume_copy_pass copies the frames that wait for the pool, in the sequences' order and each sequence's frames' order,
// up to FUME_COPY_BYTES and as much as the upload ring has room for. Each frame decompresses on the job threads into the
// upload ring, and is checked there: its block's checksum, and its groups against its record. A frame that fails refuses
// its sequence. A frame is resident once the frame that copies it executes.
@(private = "file")
add_fume_copy_pass :: proc(f: ^Frame, assets: ^asset.Assets) {
	r := f.renderer
	fs := &r.fumes
	platform := r.platform
	if fs.pool == {} {
		return
	}
	loads := make([dynamic]Fume_Load, platform.frame_allocator)
	bytes := 0
	plan: for &entry, s in fs.sequences {
		seq := (&entry.?) or_continue
		placed := (&seq.state.(Sequence_Placed)) or_continue
		data, loaded := asset.data(assets, seq.handle)
		if !loaded || asset.version(assets, seq.handle) != placed.version {
			continue
		}
		blob := format.fume_view(data) or_continue
		for state, i in placed.frames {
			copying := state.(Frame_Copying) or_continue
			record := format.fume_frame(data, blob, 0, u32(i))
			if bytes > 0 && bytes + int(record.size) > FUME_COPY_BYTES {
				break plan
			}
			upload, uploaded := platform.gpu_upload(int(record.size), FUME_POOL_ALIGN)
			if !uploaded {
				break plan
			}
			bytes += int(record.size)
			append(
				&loads,
				Fume_Load {
					sequence = s,
					guid = seq.guid,
					version = placed.version,
					frame = u32(i),
					range = copying.range,
					record = record,
					block = format.fume_frame_block(data, record),
					upload = upload,
				},
			)
		}
	}
	if len(loads) == 0 {
		return
	}
	if platform.jobs_run != nil {
		list := make([]jobs.Job, len(loads), platform.frame_allocator)
		for &load, i in loads {
			list[i] = {decompress_fume_frame, &load}
		}
		counter: jobs.Counter
		platform.jobs_run(list, &counter)
		platform.jobs_wait(&counter)
	} else {
		for &load in loads {
			decompress_fume_frame(&load)
		}
	}
	for load in loads {
		if load.ok {
			continue
		}
		seq := (&fs.sequences[load.sequence].?) or_continue
		placed := seq.state.(Sequence_Placed) or_continue
		if placed.version != load.version {
			continue
		}
		data, _ := asset.data(assets, seq.handle)
		blob, _ := format.fume_view(data)
		reason := fmt.tprintf(
			"has a frame, %d, that is not the one that its table names",
			load.frame,
		)
		refused := Sequence_Refused{load.version, Refused_Blob{}}
		refuse_fume_sequence(fs, platform, seq, refused, false, data, blob, reason)
	}
	// A refused sequence's other frames have no ranges to copy into any more.
	kept := 0
	for load in loads {
		if load.ok && fume_load_current(fs, load) {
			loads[kept] = load
			kept += 1
		}
	}
	if kept == 0 {
		return
	}
	c := new(Fume_Copy, platform.frame_allocator)
	c^ = {
		fumes = fs,
		pool  = import_buffer(f.graph, fs.pool),
		loads = loads[:kept],
	}
	pass := add_compute_pass(f.graph, "fume copy", run_fume_copy, c)
	copy_dest(f.graph, pass, c.pool)
	on_executed(f.graph, commit_fume_copies, c)
}

@(private = "file")
decompress_fume_frame :: proc(data: rawptr) {
	load := (^Fume_Load)(data)
	if hash.fnv32a(load.block) != load.record.checksum {
		return
	}
	out := load.upload.data[:load.record.size]
	if lz4.decompress(load.block, out) {
		_, load.ok = format.fume_frame_parts(load.record, out)
	}
}

@(private = "file")
run_fume_copy :: proc(ctx: ^Pass_Context) {
	c := (^Fume_Copy)(ctx.data)
	pool := gpu_buffer(ctx.graph, c.pool)
	for load in c.loads {
		gpu.cmd_copy_buffer(
			ctx.cb,
			load.upload.buffer,
			load.upload.offset,
			pool,
			load.range.first * FUME_POOL_ALIGN,
			load.record.size,
		)
	}
}

// fume_load_current is whether a load's frame still waits in its range: its sequence is the same and placed at the
// same version, and the frame copies into the same range.
@(private = "file")
fume_load_current :: proc(fs: ^Fumes, load: Fume_Load) -> bool {
	seq := fs.sequences[load.sequence].? or_return
	placed := seq.state.(Sequence_Placed) or_return
	if seq.guid != load.guid || placed.version != load.version {
		return false
	}
	copying := placed.frames[load.frame].(Frame_Copying) or_return
	return copying.range == load.range
}

// commit_fume_copies is what a frame that executed leaves: the frames that it copied are resident, unless their
// sequence changed since.
@(private = "file")
commit_fume_copies :: proc(data: rawptr) {
	c := (^Fume_Copy)(data)
	fs := c.fumes
	for load in c.loads {
		if !fume_load_current(fs, load) {
			continue
		}
		seq, _ := &fs.sequences[load.sequence].?
		placed, _ := &seq.state.(Sequence_Placed)
		placed.frames[load.frame] = Frame_Resident{load.range}
	}
}

// fume_view_draws writes a view's records and tiles: of the renderers whose sequence's box the view sees, the nearest
// MAX_FRAME_FUMES, each whose shown frame's box covers a tile. A view without any draws no fumes.
@(private = "file")
fume_view_draws :: proc(f: ^Frame, shown: []Fume_Shown) {
	if len(shown) == 0 {
		return
	}
	r := f.renderer
	fs := &r.fumes
	platform := r.platform
	Candidate :: struct {
		index:    int,
		distance: f32,
		entity:   ecs.Entity,
	}
	candidates := make([dynamic]Candidate, platform.frame_allocator)
	for s, i in shown {
		center, half := fume_view_box(s, s.bounds_min, s.bounds_max, f.view.position)
		corners := fume_box_corners(center, half, s.pose.rotation)
		if fume_box_tiles(f.view_projection, f.view.rotation, f.projection, f.size, corners) ==
		   nil {
			continue
		}
		append(
			&candidates,
			Candidate{i, fume_box_distance(center, half, s.pose.rotation), s.entity},
		)
	}
	if len(candidates) == 0 {
		return
	}
	slice.sort_by(candidates[:], proc(a, b: Candidate) -> bool {
		return a.distance < b.distance || (a.distance == b.distance && a.entity < b.entity)
	})
	tiles := (f.size + FUME_TILE - 1) / FUME_TILE
	bits := make([]u32, int(tiles.x * tiles.y) * FUME_TILE_WORDS, platform.frame_allocator)
	records := make([dynamic]Fume_Record, platform.frame_allocator)
	for c in candidates {
		if len(records) == MAX_FRAME_FUMES {
			if !fs.view_logged {
				log.warnf(
					"render: a view sees more than %d fume renderers, so the farthest do not draw",
					MAX_FRAME_FUMES,
				)
				fs.view_logged = true
			}
			break
		}
		s := shown[c.index]
		record := fume_record(s, f.view.position) or_continue
		center, half := fume_view_box(s, s.frame.bounds_min, s.frame.bounds_max, f.view.position)
		covered := fume_box_tiles(
			f.view_projection,
			f.view.rotation,
			f.projection,
			f.size,
			fume_box_corners(center, half, s.pose.rotation),
		)
		if covered == nil {
			continue
		}
		set_fume_tile_bits(bits, tiles, covered, len(records))
		append(&records, record)
	}
	if len(records) == 0 {
		return
	}
	draws := new(Fume_Draws, platform.frame_allocator)
	ok: bool
	if draws.records, ok = upload_bytes(platform, slice.to_bytes(records[:])); !ok {
		return
	}
	if draws.tiles, ok = upload_bytes(platform, slice.to_bytes(bits)); !ok {
		return
	}
	draws.count, draws.tile_count = len(records), tiles
	draws.pool = import_buffer(f.graph, fs.pool)
	f.fumes = draws
}

// fume_shown_drawable is whether a shown renderer has a volume to draw or to cast: a scale that is not about 0 on any
// axis, and a voxel above 0. Written so that a scale or a voxel that is not a number has none either.
@(private)
fume_shown_drawable :: proc(s: Fume_Shown) -> bool {
	scale := s.pose.scale
	return abs(scale.x) >= 1e-6 && abs(scale.y) >= 1e-6 && abs(scale.z) >= 1e-6 && s.voxel > 0
}

// fume_record is a shown renderer's record relative to a camera. A renderer whose scale is about 0 on an axis has none.
@(private)
fume_record :: proc(s: Fume_Shown, camera: ecs.World_Position) -> (record: Fume_Record, ok: bool) {
	if !fume_shown_drawable(s) {
		return
	}
	scale := s.pose.scale
	at := ecs.position_sub(s.pose.position, camera)
	origin := [3]f32{f32(s.frame.origin.x), f32(s.frame.origin.y), f32(s.frame.origin.z)}
	// The fume's space is the pose's axes, scaled: a place in it is the dot of each axis with the place from the pose,
	// over the axis's scale, and in the grid, that over the voxel, from the grid's corner.
	for k in 0 ..< 3 {
		axis: [3]f32
		axis[k] = 1
		m := linalg.quaternion128_mul_vector3(s.pose.rotation, axis) / (scale[k] * s.voxel)
		record.to_grid[k] = {m.x, m.y, m.z, -linalg.dot(m, at) - origin[k]}
	}
	record.grid_min = s.frame.bounds_min / s.voxel - origin
	record.grid_max = s.frame.bounds_max / s.voxel - origin
	record.groups = s.base + s.frame.groups
	record.bricks = s.base + s.frame.bricks
	record.ranges = s.base + s.frame.ranges
	record.occlusion = s.base + s.frame.occlusion
	record.extent = s.frame.extent
	record.density_max = s.density_max
	record.extinction = s.extinction
	record.voxel = s.voxel * min(abs(scale.x), abs(scale.y), abs(scale.z))
	record.albedo, record.anisotropy = s.albedo, s.anisotropy
	record.blocks = format.fume_block_extent(s.frame.extent)
	record.density = s.density
	return record, true
}

// fume_local_box is a box in a fume's space, scaled: its center from the pose, and its half size, along the pose's axes.
@(private)
fume_local_box :: proc(bounds_min, bounds_max, scale: [3]f32) -> (center, half: [3]f32) {
	return (bounds_min +
		bounds_max) * 0.5 * scale, linalg.abs((bounds_max - bounds_min) * 0.5 * scale)
}

// fume_view_box is a box in a shown renderer's fume space, relative to a camera: its center, and its half size along
// the pose's axes.
@(private = "file")
fume_view_box :: proc(
	s: Fume_Shown,
	bounds_min, bounds_max: [3]f32,
	camera: ecs.World_Position,
) -> (
	center, half: [3]f32,
) {
	local: [3]f32
	local, half = fume_local_box(bounds_min, bounds_max, s.pose.scale)
	center =
		ecs.position_sub(s.pose.position, camera) +
		linalg.quaternion128_mul_vector3(s.pose.rotation, local)
	return
}

@(private)
fume_box_corners :: proc(center, half: [3]f32, rotation: quaternion128) -> (corners: [8][3]f32) {
	for &c, i in corners {
		sign := [3]f32{(i & 1) != 0 ? 1 : -1, (i & 2) != 0 ? 1 : -1, (i & 4) != 0 ? 1 : -1}
		c = center + linalg.quaternion128_mul_vector3(rotation, sign * half)
	}
	return
}

// fume_box_distance is how far the camera, at the origin, is from the nearest point of a box: 0 inside it.
@(private)
fume_box_distance :: proc(center, half: [3]f32, rotation: quaternion128) -> f32 {
	local := linalg.quaternion128_mul_vector3(conj(rotation), -center)
	return linalg.length(local - linalg.clamp(local, -half, half))
}

// Fume_March_Push matches Fume_March_Push in fume_march.hlsli.
@(private = "file")
Fume_March_Push :: struct {
	shadow_atlas:   u32,
	shadow_mask:    u32,
	fog:            u32,
	aerial:         u32,
	gi_diffuse:     u32,
	depth:          u32,
	pool:           u32,
	records:        u32,
	records_offset: u32,
	tiles:          u32,
	tiles_offset:   u32,
	tile_columns:   u32,
	noise:          u32,
	noise_slice:    u32,
	moments_zeroth: u32,
	moments:        u32,
	size:           [2]u32,
	light:          u32,
	step:           f32,
	steps:          u32,
	others:         Fume_Others,
	first_rate:     Fume_Rate,
	half_under:     f32,
	quarter_under:  f32,
	// The frame's number with temporal AA or an upscaler, and 0 without: it turns the places in the blocks.
	turn:           u32,
	// The ambient light's read index plus 1, and 0 without the ambient pass, since 0 is a buffer's index too.
	ambient:        u32,
	accel:          u32,
}

#assert(size_of(Fume_March_Push) <= gpu.MAX_PUSH_CONSTANTS_SIZE)
// HLSL moves a uint2 that would cross a 16-byte register to the next one, and Odin does not, so size stays on 8 bytes.
#assert(offset_of(Fume_March_Push, size) % 8 == 0)

// Fume_March_Frame is the march's data, in frame memory: the frame, the light that it writes, 0 in the overdraw view, the
// blue noise, 0 until it is resident, and the ray scene of the traced march, 0 for the plain one.
@(private = "file")
Fume_March_Frame :: struct {
	frame: ^Frame,
	light: Texture,
	noise: gpu.Texture,
	accel: Accel,
}

// Fume_Ambient_Push matches Fume_Ambient_Push in fume_ambient.hlsl.
@(private = "file")
Fume_Ambient_Push :: struct {
	shadow_atlas:   u32,
	shadow_mask:    u32,
	records:        u32,
	records_offset: u32,
	grid:           u32,
	grid_offset:    u32,
	output:         u32,
}

// has_fumes is whether the frame marches fumes: its view draws some, and the march's pipeline is compiled.
@(private)
has_fumes :: proc(f: ^Frame) -> bool {
	r := f.renderer
	return(
		f.fumes != nil &&
		f.scene_frame != nil &&
		len(f.scene_frame.view_constants) > 0 &&
		pipeline_ready(r.platform, &r.fumes.march) \
	)
}

// add_fume_ambient_pass finds each of the view's volumes' ambient light in the view's own world probes, after they are
// updated, on the compute queue. Without the probes or the pass's pipeline, and in the overdraw view, which lights
// nothing, the march takes the light that it takes without it.
@(private)
add_fume_ambient_pass :: proc(f: ^Frame) {
	r := f.renderer
	platform := r.platform
	if f.gi == nil ||
	   f.gi.probes == nil ||
	   f.debug_view == .Transparent_Overdraw ||
	   !has_fumes(f) ||
	   !pipeline_ready(platform, &r.fumes.ambient) {
		return
	}
	if r.fumes.ambient_light == {} {
		r.fumes.ambient_light = platform.gpu_create_buffer(
			{
				size = MAX_FRAME_FUMES * FUME_AMBIENT_BYTES,
				usage = {.Storage},
				label = "fume ambient light",
			},
			nil,
		)
		if r.fumes.ambient_light == {} {
			return
		}
	}
	g := f.graph
	f.fumes.ambient = import_buffer(g, r.fumes.ambient_light)
	p := add_compute_pass(g, "fume ambient", run_fume_ambient, f, queue = .Compute)
	declare_probe_reads(f, p)
	write(g, p, f.fumes.ambient)
}

@(private = "file")
run_fume_ambient :: proc(ctx: ^Pass_Context) {
	f := (^Frame)(ctx.data)
	draws := f.fumes
	white := gpu.read_index(f.renderer.materials.defaults[.White])
	push := Fume_Ambient_Push {
		shadow_atlas   = white,
		shadow_mask    = white,
		records        = gpu.read_index(draws.records.buffer),
		records_offset = draws.records.offset,
		grid           = gpu.read_index(f.gi.probes.upload.buffer),
		grid_offset    = f.gi.probes.upload.offset,
		output         = gpu.write_index(gpu_buffer(ctx.graph, draws.ambient)),
	}
	gpu.cmd_set_pipeline(ctx.cb, f.renderer.fumes.ambient.pipeline)
	gpu.cmd_set_pass_constants(ctx.cb, f.scene_frame.view_constants[VIEW_CAMERA])
	gpu.cmd_push_constants(ctx.cb, &push)
	gpu.cmd_dispatch(ctx.cb, {u32(draws.count), 1, 1})
}

// fume_ambient_fit is the linear form, as ambient_at takes it, of the light around six axes, +x, -x, +y, -y, +z and -z:
// the least squares fit of it to the six, which fume_ambient.hlsl finds.
fume_ambient_fit :: proc(axes: [6][3]f32) -> (fit: [4][3]f32) {
	for k in 0 ..< 3 {
		fit[0] += (axes[2 * k] + axes[2 * k + 1]) / 6
		fit[k + 1] = (axes[2 * k] - axes[2 * k + 1]) * 0.5
	}
	return
}

// add_fume_march_pass adds the march of the view's fumes, after the moments pass and the sprites' moments, which it
// adds the volumes' optical depth and moments to. It gives the texture of their light and coverage, which the composite
// adds to the transparent pass's, or 0 in the overdraw view, where the march counts the volumes instead and reads
// nothing that lights them. Where lights have a channel of the shadow mask, it is the traced march, once its pipeline is
// ready. It runs on the graphics queue, between the moments pass and the transparent pass.
@(private)
add_fume_march_pass :: proc(f: ^Frame, overdraw: bool) -> (light: Texture) {
	r := f.renderer
	g := f.graph
	m := new(Fume_March_Frame, r.platform.frame_allocator)
	m^ = {
		frame = f,
		noise = blue_noise(r),
	}
	if !overdraw {
		m.light = create_texture(
			g,
			{size = f.size, format = ACCUMULATED_FORMAT, label = "fume light"},
		)
	}
	if !overdraw &&
	   f.shadows != nil &&
	   f.shadows.mask_count > 0 &&
	   pipeline_ready(r.platform, &r.fumes.march_traced) {
		m.accel = ray_scene_accel(f)
	}
	p := add_compute_pass(g, "fume march", run_fume_march, m)
	read(g, p, f.depth)
	read(g, p, f.fumes.pool)
	write(g, p, f.moments_zeroth)
	write(g, p, f.moments)
	if m.light != 0 {
		declare_lighting(f, p, opaque = false)
		if f.fumes.ambient != 0 {
			read(g, p, f.fumes.ambient)
		}
		if m.accel != 0 {
			read_accel(g, p, m.accel)
		}
		write(g, p, m.light)
	}
	return m.light
}

@(private = "file")
run_fume_march :: proc(ctx: ^Pass_Context) {
	m := (^Fume_March_Frame)(ctx.data)
	f := m.frame
	g := ctx.graph
	draws := f.fumes
	temporal := f.post != nil && (f.post.temporal || f.post.upscaler != {})
	white := gpu.read_index(f.renderer.materials.defaults[.White])
	push := Fume_March_Push {
		shadow_atlas   = white,
		shadow_mask    = white,
		fog            = white,
		aerial         = white,
		gi_diffuse     = white,
		depth          = gpu.read_index(gpu_texture(g, f.depth)),
		pool           = gpu.read_index(gpu_buffer(g, draws.pool)),
		records        = gpu.read_index(draws.records.buffer),
		records_offset = draws.records.offset,
		tiles          = gpu.read_index(draws.tiles.buffer),
		tiles_offset   = draws.tiles.offset,
		tile_columns   = draws.tile_count.x,
		moments_zeroth = gpu.write_index(gpu_texture(g, f.moments_zeroth)),
		moments        = gpu.write_index(gpu_texture(g, f.moments)),
		size           = f.size,
		step           = FUME_PARAMS.step,
		steps          = FUME_PARAMS.steps,
		others         = FUME_PARAMS.others,
		first_rate     = FUME_PARAMS.first_rate,
		half_under     = FUME_PARAMS.half_under,
		quarter_under  = FUME_PARAMS.quarter_under,
		turn           = temporal ? u32(f.state.frames) : 0,
	}
	if m.noise != {} {
		push.noise = gpu.read_index(m.noise)
		push.noise_slice = temporal ? u32(f.state.frames % BLUE_NOISE_SLICES) : 0
	}
	// What lights the samples, which the overdraw view does not read or declare.
	if m.light != 0 {
		push.light = gpu.write_index(gpu_texture(g, m.light))
		if f.shadows.atlas != 0 {
			push.shadow_atlas = gpu.read_index(gpu_texture(g, f.shadows.atlas))
		}
		if f.fog_volume != 0 {
			push.fog = gpu.read_index(gpu_texture(g, f.fog_volume))
		}
		if f.aerial != 0 {
			push.aerial = gpu.read_index(gpu_texture(g, f.aerial))
		}
		if f.gi_diffuse != 0 {
			push.gi_diffuse = gpu.read_index(gpu_texture(g, f.gi_diffuse))
		}
		if draws.ambient != 0 {
			push.ambient = gpu.read_index(gpu_buffer(g, draws.ambient)) + 1
		}
		if m.accel != 0 {
			push.accel = gpu.read_index(gpu_accel(g, m.accel))
		}
	}
	fumes := &f.renderer.fumes
	gpu.cmd_set_pipeline(ctx.cb, m.accel != 0 ? fumes.march_traced.pipeline : fumes.march.pipeline)
	gpu.cmd_set_pass_constants(ctx.cb, f.scene_frame.view_constants[VIEW_CAMERA])
	gpu.cmd_push_constants(ctx.cb, &push)
	gpu.cmd_dispatch(ctx.cb, groups(f.size, 8))
}

// Fume_March is what a ray's march has added up: the volumes' own transmittance up to here, their light and coverage,
// each premultiplied by the transmittance in front of it, and their optical depth and its moments, with the span that
// the steps since the last flush added: their light and coverage before the air and the fog, and their t weighted by
// their coverage. Matches Fume_March in fume_march.hlsli.
Fume_March :: struct {
	own:           f32,
	light:         [3]f32,
	coverage:      f32,
	b0:            f32,
	moments:       [4]f32,
	span_light:    [3]f32,
	span_coverage: f32,
	span_t:        f32,
}

FUME_MARCH_START :: Fume_March {
	own = 1,
}

// fume_march_step adds one step of optical depth tau at warped depth z and at t along the ray to the span, where others
// is the transmittance of the other surfaces in front of it, or 1 when its span takes it, and light its light for each
// unit of its opacity, as fume_march_step in fume_march.hlsli has it. Its weight is the transmittance before it less the
// transmittance after it, times others.
fume_march_step :: proc(m: ^Fume_March, tau, z, t, others: f32, light: [3]f32) {
	through := math.exp(-tau)
	weight := (1 - through) * m.own * others
	m.span_light += weight * light
	m.span_coverage += weight
	m.span_t += weight * t
	m.b0 += tau
	z2 := z * z
	m.moments += [4]f32{z, z2, z2 * z, z2 * z2} * tau
	m.own *= through
}

// fume_march_flush adds the span to the march through the air and the fog in front of it, fog as air_and_fog_at gives
// it, and the other surfaces' transmittance others, or 1 when the span's steps took it, as fume_march_flush in
// fume_march.hlsli has it. The fog dims the span's light and adds its own for each unit of coverage, and the coverage
// does not change.
fume_march_flush :: proc(m: ^Fume_March, fog: [4]f32, others: f32) {
	m.light += others * (m.span_light * fog.a + m.span_coverage * fog.rgb)
	m.coverage += others * m.span_coverage
	m.span_light, m.span_coverage, m.span_t = 0, 0, 0
}

// A wave marches at most FUME_WAVE_VOLUMES volumes, and lights its samples with at most FUME_LIGHTS lights of the
// clusters that its rays cross, besides the directional lights. Match FUME_WAVE_VOLUMES and FUME_LIGHTS in
// fume_march.hlsli.
FUME_WAVE_VOLUMES :: 4
FUME_LIGHTS :: 16
FUME_SEGMENTS :: 2 * FUME_WAVE_VOLUMES - 1

// Fume_Segments cut a wave's ray at its volumes' entries and exits: segment i is from bounds[i] to bounds[i + 1], and
// inside the volumes of the bits of masks[i]. A segment whose mask is 0 is a gap, and one whose ends are equal has no
// length. Fume_Segments in fume_march.hlsli holds the same, with the bounds in two vectors and the masks 4 bits each of
// one word, which fume_segment_bound and fume_segment_mask read.
Fume_Segments :: struct {
	bounds: [FUME_SEGMENTS + 1]f32,
	masks:  [FUME_SEGMENTS]u32,
}

// The exchanges of Batcher's odd-even merge sort of 8, as fume_segments in fume_march.hlsli has them.
@(private = "file")
FUME_SORT :: [19][2]int {
	{0, 1},
	{2, 3},
	{4, 5},
	{6, 7},
	{0, 2},
	{1, 3},
	{4, 6},
	{5, 7},
	{1, 2},
	{5, 6},
	{0, 4},
	{1, 5},
	{2, 6},
	{3, 7},
	{2, 4},
	{3, 5},
	{1, 2},
	{3, 4},
	{5, 6},
}

// fume_segments sorts a wave's 4 entries and 4 exits with 19 exchanges, and gives each segment the volumes whose entry
// is at or before its start and whose exit is at or after its end, as fume_segments in fume_march.hlsli does. A volume
// that the wave does not march has an entry and an exit that are equal, such as both FAR_AWAY.
fume_segments :: proc(entries, exits: [FUME_WAVE_VOLUMES]f32) -> (s: Fume_Segments) {
	v := [8]f32 {
		entries[0],
		entries[1],
		entries[2],
		entries[3],
		exits[0],
		exits[1],
		exits[2],
		exits[3],
	}
	for e in FUME_SORT {
		low := min(v[e[0]], v[e[1]])
		v[e[1]] = max(v[e[0]], v[e[1]])
		v[e[0]] = low
	}
	s.bounds = v
	for j in 0 ..< FUME_SEGMENTS {
		if !(v[j] < v[j + 1]) {
			continue
		}
		for k in 0 ..< FUME_WAVE_VOLUMES {
			if entries[k] < exits[k] && entries[k] <= v[j] && exits[k] >= v[j + 1] {
				s.masks[j] |= 1 << u32(k)
			}
		}
	}
	return
}

// fume_step_ratio is how much every step grows so that count segments that are not gaps, whose length in base steps is
// total, take at most steps. Each segment rounds its count up, by less than 1, so the ratio leaves one step for each.
// As fume_step_ratio in fume_march.hlsli has it.
fume_step_ratio :: proc(total: f32, count, steps: u32) -> f32 {
	return max(1, total / f32(max(steps, count + 1) - count))
}

// fume_segment_steps is how many steps a segment of length length takes at a base step of base grown by ratio: at least
// 1, and whole, so that its steps of length / n cover it exactly. As fume_segment_steps in fume_march.hlsli has it.
fume_segment_steps :: proc(length, base, ratio: f32) -> u32 {
	return max(1, u32(math.ceil(length / (base * ratio))))
}

// fume_rate_next is a wave's rate for its next round, from its rate and the largest transmittance of its lanes that still
// march, most: deeper under a threshold, never higher than rate, and at most deepest, the deepest rate whose blocks the
// wave holds whole. As fume_rate_next in fume_march.hlsli has it.
fume_rate_next :: proc(
	rate, deepest: Fume_Rate,
	most, half_under, quarter_under: f32,
) -> Fume_Rate {
	wanted := most < quarter_under ? Fume_Rate.Quarter : (most < half_under ? .Half : .Full)
	return min(max(rate, wanted), deepest)
}

// fume_round_steps is the steps of a round at a rate, and fume_block_side the pixels on a side of the block that shares
// them.
fume_round_steps :: proc(rate: Fume_Rate) -> u32 {
	return 1 << (2 * u32(rate))
}

fume_block_side :: proc(rate: Fume_Rate) -> u32 {
	return 1 << u32(rate)
}

// fume_place is the step of a round that the pixel at local in its 8 x 8 group lights at rate: its place in its block,
// x fastest, turned by turn. As fume_place in fume_march.hlsli has it.
fume_place :: proc(local: [2]u32, rate: Fume_Rate, turn: u32) -> u32 {
	side := fume_block_side(rate)
	in_block := local & (side - 1)
	return (in_block.x + side * in_block.y + turn) & (side * side - 1)
}

// fume_place_source is the pixel of local's block, in its group, that lights step k of a round at rate. As
// fume_place_source in fume_march.hlsli has it.
fume_place_source :: proc(local: [2]u32, rate: Fume_Rate, turn, k: u32) -> [2]u32 {
	side := fume_block_side(rate)
	in_block := (k - turn) & (side * side - 1)
	return (local & ~(side - 1)) + {in_block & (side - 1), in_block >> u32(rate)}
}

// fume_blend is the two steps of a round of count steps whose lit samples step j takes, and the second's weight, for a
// lane whose samples are jitter of a step in: the lit samples, each taken as at the middle of its step, interpolated at
// the lane's own sample, and held before the first middle and past the last. Where the second has no weight, it is the
// first. As fume_blend in fume_march.hlsli has it.
fume_blend :: proc(j: u32, jitter: f32, count: u32) -> (a, b: u32, w: f32) {
	y := clamp(f32(j) + jitter - 0.5, 0, f32(count - 1))
	a = min(u32(y), count - 1)
	w = y - f32(a)
	b = w > 0 ? a + 1 : a
	return
}

// fume_walk is how far a ray, from start along direction in a frame's grid, goes before it enters a group of the frame's
// that has a brick, by Amanatides and Woo's traversal of the groups, as fume_walk in fume_common.hlsli has it: 0 when
// the group at start has one, and max(f32) when none within reach does. groups and extent are the frame's.
fume_walk :: proc(
	groups: []format.Fume_Group,
	extent: [3]u32,
	start, direction: [3]f32,
	reach: f32,
) -> f32 {
	size := [3]f32 {
		f32(format.FUME_GROUP_VOXELS.x),
		f32(format.FUME_GROUP_VOXELS.y),
		f32(format.FUME_GROUP_VOXELS.z),
	}
	last := [3]i32{i32(extent.x), i32(extent.y), i32(extent.z)} - 1
	g, step: [3]i32
	cross_at, delta: [3]f32
	for k in 0 ..< 3 {
		g[k] = clamp(i32(math.floor(start[k] / size[k])), 0, last[k])
		negative := direction[k] < 0
		step[k] = negative ? -1 : 1
		if abs(direction[k]) > 1e-20 {
			face := (f32(g[k]) + (negative ? 0 : 1)) * size[k]
			cross_at[k] = (face - start[k]) * f32(step[k]) / abs(direction[k])
			delta[k] = size[k] / abs(direction[k])
		} else {
			cross_at[k], delta[k] = max(f32), max(f32)
		}
	}
	s: f32
	most := extent.x + extent.y + extent.z
	for i: u32 = 0; i < most && s < reach; i += 1 {
		if groups[g.x + i32(extent.x) * (g.y + i32(extent.y) * g.z)].mask != 0 {
			return s
		}
		axis :=
			cross_at.x <= cross_at.y ? (cross_at.x <= cross_at.z ? 0 : 2) : (cross_at.y <= cross_at.z ? 1 : 2)
		s = cross_at[axis]
		g[axis] += step[axis]
		cross_at[axis] += delta[axis]
		if g[axis] < 0 || g[axis] > last[axis] {
			break
		}
	}
	return max(f32)
}

// fume_occupied_hit is a ray's hit with a frame's box, from x to y, tightened to the groups that have bricks, as
// fume_occupied_hit in fume_common.hlsli has it: from the front to the first such group, and from the back to the last.
// A hit with no such group is none, x >= y.
fume_occupied_hit :: proc(
	groups: []format.Fume_Group,
	extent: [3]u32,
	origin, direction: [3]f32,
	hit: [2]f32,
) -> [2]f32 {
	if hit.x >= hit.y {
		return hit
	}
	full := hit.y - hit.x
	front := fume_walk(groups, extent, origin + direction * hit.x, direction, full)
	if front >= full {
		return {hit.y, hit.y}
	}
	back := fume_walk(groups, extent, origin + direction * hit.y, -direction, full - front)
	return {hit.x + front, back < full - front ? hit.y - back : hit.y}
}
