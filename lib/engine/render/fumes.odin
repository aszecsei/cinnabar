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
// The editor's pass that writes the march's pick into the IDs and the depth (see add_fume_id_pass).
FUME_IDS_SHADER :: #load("../content/shaders/fume_ids.hlsl.meta", string)

// FUME_IDS_PIPELINE writes a pick where it is nearer than the IDs' depth and not on the view model, as the transparent
// IDs do (see the Transparent_Ids pipeline in materials.odin).
@(private = "file")
FUME_IDS_PIPELINE :: gpu.Graphics_Pipeline_Desc {
	colors = {{format = ID_FORMAT}},
	depth_format = DEPTH_FORMAT,
	depth_compare = .Greater,
	depth_write = true,
	stencil = {compare = .Equal, read_mask = VIEW_MODEL_STENCIL},
	label = "fume ids",
}

// The most renderers that play at once, which is also the most sequences that they ask for.
MAX_FUMES :: 256
// The most renderers that a view draws, the nearest first: a bit each in its tiles' FUME_TILE_WORDS words.
MAX_FRAME_FUMES :: 64
// A tile is FUME_TILE pixels a side, as a sprite's is.
FUME_TILE :: 32
FUME_TILE_WORDS :: MAX_FRAME_FUMES / 32
// A record's ambient light, which the ambient pass writes: Fume_Ambient in fume_common.hlsli.
FUME_AMBIENT_BYTES :: 4 * size_of([4]f32)
// The pool's unit, to which each frame's range rounds up. The pool's size is the quality's fume_pool.
FUME_POOL_ALIGN :: 16
// The decompressed bytes that a frame copies into the pool at most. A frame larger than this copies alone.
FUME_COPY_BYTES :: 4 * mem.Megabyte
// The largest frame, decompressed, that a sequence may have. A frame copies through the upload ring, which is 16 MiB a
// frame on D3D12 and which the rest of the frame shares, so a sequence with a larger frame is refused.
MAX_FUME_FRAME_BYTES :: 8 * mem.Megabyte
// The frames after the one that it shows that a playing renderer asks for, by its clock, so that they are resident by
// the time that it shows them.
FUME_AHEAD :: 4
// The most reads of frames' blocks that are open at once. The host's MAX_FILE_READS are for every reader.
FUME_READS :: 16
// The frames that a read stays open while nothing asks for its frame, so that a frame that a renderer asks for again
// soon is not read again.
FUME_FORGET_FRAMES :: 30
// The most host time that a renderer that the editor plays steps by in a frame, in seconds.
MAX_FUME_DELTA :: 0.1
// A sequence's time is at most this many seconds, so that its frame's number is exact.
@(private = "file")
MAX_FUME_SECONDS :: 1e12

// Fume_Settings are a frame's fumes, in Frame_Settings: the quality's level, whose FUME_PARAMS and FUME_SHADOW_PARAMS
// the frame takes (see docs/rendering/fumes.md#levels), and off, which only the viewport's Fumes toggle sets (see
// apply_debug): the view draws no volume and its lights read no shadow view of them, while the other views do. No level
// is off.
Fume_Settings :: struct {
	level: Quality_Level,
	off:   bool,
}

// Fume_Params are a level's: the copy of each fume that streams, the march's step, in voxels of that copy, the most
// steps that a ray takes, which the step grows past for a longer ray, where a sample reads the other surfaces'
// transmittance, and the rates of its light (see docs/rendering/fumes.md#the-shared-light): the rate that a wave starts
// at, and the largest transmittance of its lanes under which it drops to half and to quarter rate. A threshold of 0
// never drops.
Fume_Params :: struct {
	copy:          Fume_Copy,
	step:          f32,
	steps:         u32,
	others:        Fume_Others,
	first_rate:    Fume_Rate,
	half_under:    f32,
	quarter_under: f32,
}

// Fume_Copy is which of a fume's copies a level streams: its frames at full resolution, or the copy at half the
// resolution, where the asset has one.
Fume_Copy :: enum u32 {
	Full,
	Half,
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

// Each level's parameters. Every level reads the other surfaces at each step: once a span measured no faster, and
// differs where glass is inside the smoke (see docs/rendering/fumes.md#the-other-surfaces).
@(rodata)
FUME_PARAMS := [Quality_Level]Fume_Params {
	.Low = {
		copy = .Half,
		step = 1.5,
		steps = 64,
		others = .Each_Step,
		first_rate = .Half,
		half_under = 0,
		quarter_under = 0.5,
	},
	.Medium = {
		copy = .Half,
		step = 1,
		steps = 96,
		others = .Each_Step,
		first_rate = .Full,
		half_under = 0.6,
		quarter_under = 0.3,
	},
	.High = {
		copy = .Full,
		step = 1,
		steps = 128,
		others = .Each_Step,
		first_rate = .Full,
		half_under = 0.5,
		quarter_under = 0.2,
	},
	.Ultra = {
		copy = .Full,
		step = 0.75,
		steps = 192,
		others = .Each_Step,
		first_rate = .Full,
		half_under = 0.35,
		quarter_under = 0.12,
	},
}

// Fumes is the fume renderers' state between frames, in the Renderer: their slots, the sequences that they ask for,
// the pool that their frames stream into, the march's pipeline, and the lights' shadow views of the volumes.
Fumes :: struct {
	march:         Shader_Pipeline,
	march_traced:  Shader_Pipeline,
	ambient:       Shader_Pipeline,
	ids:           Shader_Pipeline,
	// The ambient pass's output, which each view's pass writes before its march reads it: an extra view's first submission
	// on each queue waits for the views before it (see begin_extra). Made when a view first runs it.
	ambient_light: gpu.Buffer,
	shadows:       Fume_Shadows,
	// A registration, made again in renderer_reload.
	renderers:     Extractor,
	// The pool of the frames that stream, made when a frame first wants a range, and made again at a new size.
	pool:          Fume_Pool,
	// The pool's size that the quality asks for, in bytes (fumes_set_pool), 0 giving DEFAULT_FUME_POOL.
	pool_wanted:   u64,
	// The reads of frames' blocks that are open, at most FUME_READS.
	open_reads:    int,
	slots:         [MAX_FUMES]Maybe(Fume_Slot),
	sequences:     [MAX_FUMES]Maybe(Fume_Sequence),
	// Each asset preview's fume, by the preview's id, whose slot's fume is the asset: open from the first frame that
	// draws it until preview_release (see set_fume_preview).
	previews:      [gpu.MAX_PREVIEW_TARGETS]Maybe(Fume_Slot),
	frame:         u64,
	// The renderers that drew another frame than their clock's, or none, in the last frame, the bytes that the last
	// frame copied into the pool, once it executed, and the bytes that every frame has copied.
	late:          u32,
	copied:        u64,
	streamed:      u64,
	// The views whose march ran in the last frame: each adds itself once its graph executes (see draw_view), and
	// draw_frame starts the count again.
	views:         u32,
	// The host's time at the last frame, and the time since then, which the renderers that the editor plays step by.
	last_wall:     f64,
	wall_delta:    f32,
	// Logged once: a renderer that found no slot or no sequence, and a view with more renderers than it draws.
	full_logged:   bool,
	view_logged:   bool,
}

// Fume_Pool is the pool's state: not made yet (nil), made at a size with its free ranges, or failed at a size, which is
// tried again RESIDENT_RETRY_FRAMES after it failed or at another size. change_fume_pool is its one writer.
@(private)
Fume_Pool :: union {
	Fume_Pool_Made,
	Fume_Pool_Failed,
}

// Fume_Pool_Made is the pool's buffer, its size in bytes, and its free ranges in FUME_POOL_ALIGN units, in the heap
// allocator.
@(private)
Fume_Pool_Made :: struct {
	buffer: gpu.Buffer,
	bytes:  u64,
	free:   [dynamic]Pool_Range,
}

@(private)
Fume_Pool_Failed :: struct {
	bytes: u64,
	tried: u64,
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

// Fume_Sequence is a fume that the renderers ask for: its asset, which it keeps loaded, and its frames' states. It
// leaves in the first frame that no renderer asks for it.
@(private)
Fume_Sequence :: struct {
	guid:   format.Guid,
	handle: asset.Handle,
	seen:   u64,
	state:  Fume_Sequence_State,
}

// Fume_Sequence_State is where a sequence is: nil before its blob is read, then unloaded, streaming or refused.
// change_fume_sequence is its one writer.
@(private)
Fume_Sequence_State :: union {
	Sequence_Unloaded,
	Sequence_Streaming,
	Sequence_Refused,
}

// Sequence_Unloaded is a sequence whose blob did not load, which is tried again RESIDENT_RETRY_FRAMES after tried.
@(private)
Sequence_Unloaded :: struct {
	tried: u64,
}

// Sequence_Streaming is a sequence whose frames stream into the pool: the current stream, of its blob's version at the
// level's copy, and after the blob or the copy changed, the old stream, whose resident frames draw until no renderer
// draws from it (see begin_fume_stream).
@(private)
Sequence_Streaming :: struct {
	current: Fume_Stream,
	old:     Maybe(Fume_Stream),
}

// Sequence_Refused is a version of a blob that cannot be used as it is, which was logged once: it is not a fume's, its
// frames cannot be read from its file, or a frame of one copy is larger than MAX_FUME_FRAME_BYTES or is not the one that
// its table names. mip is that copy's, which the other copy is tried at, or nil for the whole blob. mip_count is the
// blob's, which says the copy that a level takes. Only a new version, or a level that takes the other copy, tries it
// again.
@(private)
Sequence_Refused :: struct {
	version:   u32,
	mip:       Maybe(u32),
	mip_count: u32,
}

// Fume_Stream is one version of a sequence's blob at one copy: what its frames need of the blob's head, kept in the heap
// so that they draw after the asset's data changes, and each frame's state.
@(private)
Fume_Stream :: struct {
	version:  u32,
	// The copy's mip: 0 at full resolution, 1 at half.
	mip:      u32,
	// The blob's file's time when the stream began. A read of a block begins only while the file has it.
	modified: i64,
	// Whether the asset's data holds the whole blob, which the blocks are copied from, rather than its head alone.
	whole:    bool,
	// The blob's start, whose slices are not used: its frame count, rate and end rule, mip 0's voxel, its look and its box.
	blob:     format.Fume_Blob,
	// The blob's emission curve, nil for a fume without emission.
	emission: Maybe(format.Fume_Emission_Row),
	// In the heap allocator: the mip's records, and its frames.
	records:  []format.Fume_Frame,
	frames:   []Fume_Stream_Frame,
}

// Fume_Stream_Frame is a frame of a stream: its state, the last frame that a renderer asked for it in, and in that frame
// the fewest frames ahead of a renderer's shown frame that it was, 0 for a frame that a renderer shows.
@(private)
Fume_Stream_Frame :: struct {
	state: Fume_Frame_State,
	asked: u64,
	ahead: u32,
}

// Fume_Frame_State is where a frame is. nil is absent: not resident, and not on its way. change_fume_frame is its one
// writer.
@(private)
Fume_Frame_State :: union {
	// The host reads its block from the blob's file.
	Frame_Reading,
	// This frame copies it into its range. It is resident once the frame executes, and reading again if it does not.
	Frame_Copying,
	Frame_Resident,
	// A frame without density, which draws nothing and needs no range, from its stream's start.
	Frame_Empty,
}

@(private)
Frame_Reading :: struct {
	read: core.File_Read,
}

@(private)
Frame_Copying :: struct {
	range: Pool_Range,
	// 0 for a block that the asset's data holds.
	read:  core.File_Read,
}

// Frame_Resident is a frame in its range of the pool, with the last frame that a renderer drew it in, which eviction
// goes by.
@(private)
Frame_Resident :: struct {
	range: Pool_Range,
	shown: u64,
}

@(private)
Frame_Empty :: struct {}

// Fume_Frame_Event is what happens to a frame, which change_fume_frame takes.
@(private)
Fume_Frame_Event :: union #no_nil {
	// A read of its block began.
	Frame_Read_Began,
	// It took a range, which this frame copies it into.
	Frame_Took_Range,
	// The frame that copied it executed.
	Frame_Copied,
	// The frame that should have copied it did not execute.
	Frame_Not_Copied,
	// It has no density, so it is empty.
	Frame_Without_Density,
	// A renderer draws it this frame.
	Frame_Drawn,
	// It leaves: evicted, its read ended, or its stream gone.
	Frame_Left,
}

@(private)
Frame_Read_Began :: struct {
	read: core.File_Read,
}

@(private)
Frame_Took_Range :: struct {
	range: Pool_Range,
}

@(private)
Frame_Copied :: struct {
	frame: u64,
}

@(private)
Frame_Not_Copied :: struct {}

@(private)
Frame_Without_Density :: struct {}

@(private)
Frame_Drawn :: struct {
	frame: u64,
}

@(private)
Frame_Left :: struct {}

// Fume_Shown is a renderer that the frame shows, in frame memory: its pose, the frame that it draws and where that frame
// is in the pool, its sequence's box, and its look with the renderer's density and tint, and that density, which the
// baked occlusion is raised to. The frame's own view finds them, and every view culls and bins them for its camera. The
// shadow views key what they hold by the renderer's asset, the frame's index, the blob's version and the copy's mip, and
// march the renderers that cast. emission is a copy of the blob's emission curve in frame memory, nil for a frame
// without emission, so that a blob that streams in later in the frame does not change what the views draw.
@(private)
Fume_Shown :: struct {
	entity:       ecs.Entity,
	pose:         ecs.Transform,
	frame:        format.Fume_Frame,
	fume:         format.Guid,
	index:        u32,
	version:      u32,
	mip:          u32,
	cast_shadows: bool,
	// Where the frame's block starts in the pool, in bytes.
	base:         u32,
	// The frame's voxel at its mip, in meters of the fume's space.
	voxel:        f32,
	bounds_min:   [3]f32,
	bounds_max:   [3]f32,
	density_max:  f32,
	extinction:   f32,
	albedo:       [3]f32,
	anisotropy:   f32,
	density:      f32,
	emission:     ^format.Fume_Emission_Row,
}

// Fume_Record is a renderer that a view draws this frame, relative to its camera, as the march reads it.
Fume_Record :: struct {
	// The world relative to the camera, to the shown frame's grid, in voxels from its corner lattice point, as rows.
	to_grid:         [3][4]f32,
	// The shown frame's box in its grid, where its density can be above 0. Each part's offset is in bytes from the
	// pool's start.
	grid_min:        [3]f32,
	groups:          u32,
	grid_max:        [3]f32,
	bricks:          u32,
	// The frame's groups on each axis, x fastest in its table of groups.
	extent:          [3]u32,
	ranges:          u32,
	occlusion:       u32,
	// The sequence's largest density, which the bricks' ranges are shares of.
	density_max:     f32,
	// The asset's extinction times the renderer's density: the optical depth of a meter of the world at a density of 1.
	extinction:      f32,
	// The frame's voxel in meters of the world, along the entity's smallest scale, which the march steps by.
	voxel:           f32,
	// The asset's albedo times the renderer's tint, and Henyey-Greenstein's g.
	albedo:          [3]f32,
	anisotropy:      f32,
	// The frame's blocks of occlusion on each axis, and the renderer's density, which the occlusion is raised to: the
	// cooker baked it at the asset's extinction, and the record's is that times the density.
	blocks:          [3]u32,
	density:         f32,
	// A frame with emission: its emission's bricks and ranges in the pool, and its curve's row, in bytes from the start
	// of the records' buffer. Each is 0 without emission, and the curve also in a shadow view, which does not read it.
	emission:        u32,
	emission_ranges: u32,
	emission_curve:  u32,
	_:               u32,
}

#assert(size_of(Fume_Record) == 160)

// Fume_Draws is what a view draws of the fumes this frame, in frame memory: its records, the nearest first, and its
// tiles' bits, FUME_TILE_WORDS words for each tile with a bit for each record, x fastest, with the pool that the
// records point into, and each record's ambient light, 0 in a view without the ambient pass. marched is whether the
// view added the march.
Fume_Draws :: struct {
	records:    gpu.Upload,
	count:      int,
	tiles:      gpu.Upload,
	tile_count: [2]u32,
	pool:       Buffer,
	ambient:    Buffer,
	marched:    bool,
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

// Fume_Stats is what the Resource Monitor shows of the pool: the frames that are resident in it, the bytes that their
// ranges take, and the pool's bytes, 0 before a frame makes it; the frames that the renderers ask for that are not
// resident; the renderers that drew another frame than their clock's, or none, in the last frame; the bytes that the
// last frame copied into the pool, and that every frame has, which a rate is taken from; and the views whose march ran
// in the last frame.
Fume_Stats :: struct {
	frames:   u32,
	bytes:    u64,
	capacity: u64,
	wanted:   u32,
	late:     u32,
	copied:   u64,
	streamed: u64,
	views:    u32,
}

// Fume_Ask is a frame that a renderer asks for this frame: which frame of which sequence's current stream, and how many
// frames ahead of the one that the renderer shows it is, 0 for that one.
@(private)
Fume_Ask :: struct {
	sequence: int,
	frame:    u32,
	ahead:    u32,
}

// Fume_Victim is a resident frame that may leave the pool this frame: its sequence, its stream, its index, its range,
// the last frame that drew it, and whether a renderer asks for it this frame, and how far ahead.
@(private)
Fume_Victim :: struct {
	sequence: int,
	old:      bool,
	frame:    u32,
	range:    Pool_Range,
	shown:    u64,
	asked:    bool,
	ahead:    u32,
}

// Fume_Take is what take_fume_range found: no pool, of which no frame can take a range in this frame, no room for this
// frame, which a smaller one may still find, or a range.
@(private)
Fume_Take :: enum {
	No_Pool,
	No_Room,
	Taken,
}

// Fume_Eviction is the frames that may leave the pool this frame, in their order (see fume_victims), nil until a range
// first does not fit, and how many of them have left.
@(private)
Fume_Eviction :: struct {
	victims: Maybe([]Fume_Victim),
	next:    int,
}

// Fume_Load is a frame that this frame copies into the pool: which frame of which sequence's stream, its range, its
// block, the frame memory that it decompresses into, and the upload that it is copied to from there. ok once it
// decompresses into the frame that its record names.
@(private = "file")
Fume_Load :: struct {
	sequence:  int,
	guid:      format.Guid,
	version:   u32,
	mip:       u32,
	frame:     u32,
	range:     Pool_Range,
	record:    format.Fume_Frame,
	block:     []byte,
	// Whether the block was read from the blob's file, rather than taken from the asset's data.
	from_file: bool,
	scratch:   []byte,
	upload:    gpu.Upload,
	ok:        bool,
}

// Fume_Stream_Pass is the stream pass's data, in frame memory.
@(private = "file")
Fume_Stream_Pass :: struct {
	fumes:    ^Fumes,
	platform: ^core.Platform_API,
	pool:     Buffer,
	loads:    []Fume_Load,
}

fumes_init :: proc(fs: ^Fumes, platform: ^core.Platform_API, w: ^ecs.World) {
	fs.march = shader_pipeline(FUME_MARCH_SHADER)
	fs.march_traced = shader_pipeline(FUME_MARCH_TRACED_SHADER)
	fs.ambient = shader_pipeline(FUME_AMBIENT_SHADER)
	fs.ids = shader_pipeline(FUME_IDS_SHADER)
	fume_shadows_init(&fs.shadows)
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
	change_fume_pool(fs, platform, nil)
	if fs.ambient_light != {} {
		platform.gpu_destroy_buffer(fs.ambient_light)
	}
	for p in ([]^Shader_Pipeline{&fs.march, &fs.march_traced, &fs.ambient, &fs.ids}) {
		destroy_shader_pipeline(p, platform)
	}
	fume_shadows_destroy(&fs.shadows, platform)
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
	sync_graphics_pipeline(
		&r.fumes.ids,
		r.platform,
		r.residency.assets,
		{.Vertex, .Pixel},
		FUME_IDS_PIPELINE,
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

// begin_fumes steps the renderers' and the open previews' clocks and asks for their sequences, in the frame's own view,
// after begin_clouds and before the lights are uploaded. Each renderer asks for the frame that its clock shows and the
// FUME_AHEAD after it, and draws that frame once it is resident, or the nearest earlier one that is (see
// fume_frame_drawn). A preview plays the same way, by the host's time (see docs/rendering/fumes.md#previews). It
// streams the frames that are asked for into the pool, within the budget, and finds the renderers that the frame shows,
// which each view's begin_fumes_draw writes into its records and tiles. delta is the frame's simulation time, in
// seconds; a renderer in playing steps by the host's time instead while delta is 0, as the editor plays its selection.
@(private)
begin_fumes :: proc(
	f: ^Frame,
	w: ^ecs.World,
	delta: f32,
	hidden: []u32,
	playing: []ecs.Entity,
	previews: []Preview_Desc,
) {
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
	fs.late, fs.copied = 0, 0
	params := FUME_PARAMS[f.fume_settings.level]
	// A frame that copied and did not execute left its frames copying: they go back to their reads, and copy again.
	for &entry in fs.sequences {
		seq := (&entry.?) or_continue
		streaming := (&seq.state.(Sequence_Streaming)) or_continue
		for &frame in streaming.current.frames {
			if _, copying := frame.state.(Frame_Copying); copying {
				change_fume_frame(fs, platform, &frame, Frame_Not_Copied{})
			}
		}
	}
	fume_pool_follow_budget(fs, platform)
	// An asset preview of a fume in this frame starts its clock, or starts it again for another fume.
	for desc in previews {
		if desc.fume && desc.id >= 0 && desc.id < gpu.MAX_PREVIEW_TARGETS {
			set_fume_preview(fs, desc.id, desc.material)
		}
	}
	// What stays first: each renderer with a fume keeps its slot and its fume's sequence, and each preview that is open
	// its sequence. What goes gives back its slot and its frames before a new renderer or a new sequence takes any.
	for entry in fs.previews {
		if slot, open := entry.?; open {
			if seq := find_fume_sequence(fs, slot.fume); seq != nil {
				seq.seen = fs.frame
			}
		}
	}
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
	asks := make([dynamic]Fume_Ask, platform.frame_allocator)
	// The sequences whose old stream a renderer drew from this frame. The others' old streams leave.
	drew_old: [MAX_FUMES]bool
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
			seq, s := ask_fume_sequence(fs, platform, assets, renderer.fume)
			if seq == nil {
				log_fumes_full(fs, "fumes")
				continue
			}
			streaming := fume_sequence_stream(fs, platform, assets, seq, params.copy)
			if streaming == nil {
				continue
			}
			// A hidden renderer keeps its slot and its sequence, stands still, and asks for no frame.
			pose, visible := light_pose(w, view, i, hidden, e)
			if !visible {
				continue
			}
			step := fume_step_delta(delta, fs.wall_delta, slice_has(playing, e))
			played := play_fume(fs, slot, renderer, streaming, s, step, 0, &asks, &drew_old)
			if played.late {
				fs.late += 1
			}
			// An empty frame draws nothing.
			if range, drawn := fume_draw_played(fs, platform, played); drawn {
				append(
					&shown,
					fume_shown(
						e,
						pose,
						renderer,
						played.stream,
						played.index,
						range,
						platform.frame_allocator,
					),
				)
			}
		}
	}
	// The previews' fumes play by the host's time in every frame, also one in which their preview does not draw, and are
	// not late renderers, so a render out does not wait for one. Only a preview that draws in this frame marks its frame
	// drawn, which keeps it from eviction (see docs/rendering/fumes.md#previews).
	for &entry, id in fs.previews {
		slot := (&entry.?) or_continue
		seq, s := ask_fume_sequence(fs, platform, assets, slot.fume)
		if seq == nil {
			log_fumes_full(fs, "fumes")
			continue
		}
		streaming := fume_sequence_stream(fs, platform, assets, seq, params.copy)
		if streaming == nil {
			continue
		}
		renderer := DEFAULT_FUME_RENDERER
		renderer.fume = slot.fume
		played := play_fume(
			fs,
			slot,
			renderer,
			streaming,
			s,
			fs.wall_delta,
			FUME_PREVIEW_REST,
			&asks,
			&drew_old,
		)
		if !fume_preview_drawn(previews, id) {
			continue
		}
		// While a new blob streams, the old stream's frame stands and is framed by its own box.
		blob := played.found ? played.stream.blob : streaming.current.blob
		view := Fume_Preview_View {
			bounds_min = blob.bounds_min,
			bounds_max = blob.bounds_max,
		}
		if range, drawn := fume_draw_played(fs, platform, played); drawn {
			view.shown = fume_shown(
				{},
				fume_preview_pose(blob.bounds_min, blob.bounds_max),
				renderer,
				played.stream,
				played.index,
				range,
				platform.frame_allocator,
			)
		}
		if f.fume_previews == nil {
			f.fume_previews = make(
				[]Maybe(Fume_Preview_View),
				gpu.MAX_PREVIEW_TARGETS,
				platform.frame_allocator,
			)
		}
		f.fume_previews[id] = view
	}
	for &entry, s in fs.sequences {
		seq := (&entry.?) or_continue
		streaming := (&seq.state.(Sequence_Streaming)) or_continue
		if !drew_old[s] {
			end_old_fume_stream(fs, platform, streaming)
		}
	}
	stream_fume_frames(f, assets, asks[:])
	if f.world != nil {
		f.world.fumes = shown[:]
	}
}

// Fume_Played is what a clock plays this frame (see play_fume): the stream and the frame that it draws, if it found one,
// and whether that is late, another frame than its clock's or none.
@(private = "file")
Fume_Played :: struct {
	stream: ^Fume_Stream,
	index:  u32,
	found:  bool,
	late:   bool,
}

// play_fume steps a clock, a renderer's or a preview's, by step and asks for the frame that it shows and the frames
// ahead of it. rest is a preview's pause at the end of a sequence that ends, after which it plays again (see
// step_fume_slot); a renderer's is 0. It plays the frame of its clock, or the nearest earlier one that is resident, or
// the old stream's at the same time, which marks the sequence's old stream as drawn from in drew_old so it stays. A
// sequence that ends by clearing plays nothing after its end, and is not late.
@(private = "file")
play_fume :: proc(
	fs: ^Fumes,
	slot: ^Fume_Slot,
	renderer: Fume_Renderer,
	streaming: ^Sequence_Streaming,
	s: int,
	step: f32,
	rest: f64,
	asks: ^[dynamic]Fume_Ask,
	drew_old: ^[MAX_FUMES]bool,
) -> (
	played: Fume_Played,
) {
	stream := &streaming.current
	seconds := step_fume_slot(
		slot,
		renderer,
		stream.version,
		fume_duration(stream.blob.frame_count, stream.blob.rate),
		stream.blob.end,
		step,
		rest,
	)
	index, shown := fume_frame_at(
		seconds,
		stream.blob.rate,
		stream.blob.frame_count,
		stream.blob.end,
	)
	if !shown {
		return
	}
	asked, count := fume_frames_asked(
		index,
		stream.blob.frame_count,
		stream.blob.end,
		renderer.paused,
	)
	for k in 0 ..< count {
		append(asks, Fume_Ask{s, asked[k], u32(k)})
		frame := &stream.frames[asked[k]]
		if frame.asked != fs.frame {
			frame.asked, frame.ahead = fs.frame, u32(k)
		} else {
			frame.ahead = min(frame.ahead, u32(k))
		}
	}
	drawn, found := fume_frame_drawn(stream.frames, index, stream.blob.end)
	if old, has_old := &streaming.old.?; has_old && !found {
		if old_index, old_shown := fume_frame_at(
			seconds,
			old.blob.rate,
			old.blob.frame_count,
			old.blob.end,
		); old_shown {
			drawn, found = fume_frame_drawn(old.frames, old_index, old.blob.end)
			if found {
				stream = old
				drew_old[s] = true
			}
		}
	}
	played.late = !found || stream != &streaming.current || drawn != index
	if found {
		played.stream, played.index, played.found = stream, drawn, true
	}
	return
}

// fume_draw_played marks the frame that a clock played as drawn in this frame, so it is not evicted, and gives its
// range of the pool. An empty frame, or none, draws nothing.
@(private = "file")
fume_draw_played :: proc(
	fs: ^Fumes,
	platform: ^core.Platform_API,
	played: Fume_Played,
) -> (
	range: Pool_Range,
	drawn: bool,
) {
	if !played.found {
		return
	}
	frame := &played.stream.frames[played.index]
	resident := frame.state.(Frame_Resident) or_return
	change_fume_frame(fs, platform, frame, Frame_Drawn{fs.frame})
	return resident.range, true
}

// Fume_Preview_View is an asset preview's fume as the frame's preview of it draws it (see
// docs/rendering/fumes.md#previews), in frame memory: its sequence's box, and its frame, none while no frame is resident.
@(private)
Fume_Preview_View :: struct {
	bounds_min: [3]f32,
	bounds_max: [3]f32,
	shown:      Maybe(Fume_Shown),
}

// set_fume_preview is the one writer of a preview's fume, besides fumes_destroy, which clears every field: a fume
// preview in a frame sets it, which starts its clock, or starts it again for another fume, and nil, which
// preview_release gives, closes it, so its sequence leaves in the next frame that nothing else asks for it.
@(private)
set_fume_preview :: proc(fs: ^Fumes, id: int, fume: Maybe(format.Guid)) {
	guid, open := fume.?
	if !open {
		fs.previews[id] = nil
		return
	}
	if slot, was_open := fs.previews[id].?; was_open && slot.fume == guid {
		return
	}
	fs.previews[id] = Fume_Slot {
		fume = guid,
	}
}

// fume_preview_drawn is whether a fume preview with this id draws in this frame.
@(private = "file")
fume_preview_drawn :: proc(previews: []Preview_Desc, id: int) -> bool {
	for desc in previews {
		if desc.fume && desc.id == id {
			return true
		}
	}
	return false
}

// fume_preview_pose is where a preview stands its fume: its sequence's box on the ground, its middle over the ground's
// middle, unscaled and unturned.
@(private)
fume_preview_pose :: proc(bounds_min, bounds_max: [3]f32) -> ecs.Transform {
	middle := (bounds_min + bounds_max) * 0.5
	return {
		position = ecs.position_from_meters({f64(-middle.x), f64(-bounds_min.y), f64(-middle.z)}),
		rotation = 1,
		scale = 1,
	}
}

// begin_fumes_draw gives a view the renderers that the frame's own view found, culled and binned for this view's camera:
// the frame's own view after begin_fumes, and each other view. It steps no clock and asks for no sequence. A view whose
// Fumes toggle is off does not call it, so it draws no volume, while begin_fumes still streams them for the others.
@(private)
begin_fumes_draw :: proc(f: ^Frame) {
	if f.world != nil {
		fume_view_draws(f, f.world.fumes, f.view.position)
	}
}

// fumes_set_pool sets the pool's size from the quality's budget, in MiB, which the next frame makes it at.
fumes_set_pool :: proc(fs: ^Fumes, megabytes: u32) {
	fs.pool_wanted = u64(megabytes) * mem.Megabyte
}

// fume_stats is the pool's stats now.
fume_stats :: proc(r: ^Renderer) -> (stats: Fume_Stats) {
	fs := &r.fumes
	stats.late, stats.copied, stats.streamed, stats.views =
		fs.late, fs.copied, fs.streamed, fs.views
	if made, ok := fs.pool.(Fume_Pool_Made); ok {
		stats.capacity = made.bytes
	}
	count :: proc(stats: ^Fume_Stats, stream: Fume_Stream, frame: u64, current: bool) {
		for f in stream.frames {
			resident: bool
			switch s in f.state {
			case Frame_Reading:
			case Frame_Copying:
				stats.bytes += u64(s.range.count) * FUME_POOL_ALIGN
			case Frame_Resident:
				stats.frames += 1
				stats.bytes += u64(s.range.count) * FUME_POOL_ALIGN
				resident = true
			case Frame_Empty:
				resident = true
			}
			if current && f.asked == frame && !resident {
				stats.wanted += 1
			}
		}
	}
	for entry in fs.sequences {
		seq := entry.? or_continue
		streaming := seq.state.(Sequence_Streaming) or_continue
		count(&stats, streaming.current, fs.frame, true)
		if old, has_old := streaming.old.?; has_old {
			count(&stats, old, fs.frame, false)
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

// fume_frames_asked is the frames that a renderer asks for: the one that its clock shows, index, and the FUME_AHEAD after
// it by its clock, which a loop takes from its start again, and a hold or a clear does not take past its last frame. A
// paused renderer asks for its frame alone. n is how many of frames it asks for, each once.
@(private)
fume_frames_asked :: proc(
	index, count: u32,
	end: format.Fume_End,
	paused: bool,
) -> (
	frames: [FUME_AHEAD + 1]u32,
	n: int,
) {
	frames[0], n = index, 1
	if paused {
		return
	}
	for k in 1 ..= u32(FUME_AHEAD) {
		next := index + k
		if next >= count {
			if end != .Loop {
				break
			}
			next %= count
			// A loop of fewer frames than those ahead asks for each of its frames once.
			if next == index {
				break
			}
		}
		frames[n] = next
		n += 1
	}
	return
}

// fume_frame_drawn is the frame of a stream that a renderer whose clock is at index draws: that frame once it is
// resident, or else the nearest earlier one that is, in the order that the sequence plays, so a loop looks back past its
// first frame to its last. It is false where no frame is resident.
@(private)
fume_frame_drawn :: proc(
	frames: []Fume_Stream_Frame,
	index: u32,
	end: format.Fume_End,
) -> (
	drawn: u32,
	ok: bool,
) {
	count := u32(len(frames))
	if index >= count {
		return
	}
	for k in 0 ..< count {
		i: u32
		switch {
		case k <= index:
			i = index - k
		case end == .Loop:
			i = count + index - k
		case:
			return
		}
		// An empty frame counts as the clock's own frame, which draws nothing, and not as an earlier one, so that the
		// old stream's frame draws in its place.
		switch _ in frames[i].state {
		case Frame_Resident:
			return i, true
		case Frame_Empty:
			if k == 0 {
				return i, true
			}
		case Frame_Reading, Frame_Copying:
		}
	}
	return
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
// frame. A sequence that holds or clears stops counting at its end, unless rest is above 0, as a preview's is: then it
// stays at its end for rest seconds, holding or cleared, and plays again.
@(private)
step_fume_slot :: proc(
	slot: ^Fume_Slot,
	renderer: Fume_Renderer,
	version: u32,
	duration: f64,
	end: format.Fume_End,
	dt: f32,
	rest: f64 = 0,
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
		if rest > 0 && duration > 0 {
			slot.played = math.mod(slot.played, duration + rest)
			return f64(start) + min(slot.played, duration)
		}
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

// ask_fume_sequence is the sequence of a fume and its index, which the first renderer to ask for it loads, or nil when
// every sequence is in use. It counts as asked for this frame.
@(private = "file")
ask_fume_sequence :: proc(
	fs: ^Fumes,
	platform: ^core.Platform_API,
	assets: ^asset.Assets,
	guid: format.Guid,
) -> (
	^Fume_Sequence,
	int,
) {
	empty := -1
	for &entry, i in fs.sequences {
		if seq, ok := &entry.?; ok {
			if seq.guid == guid {
				seq.seen = fs.frame
				return seq, i
			}
		} else if empty < 0 {
			empty = i
		}
	}
	if empty < 0 {
		return nil, -1
	}
	fs.sequences[empty] = Fume_Sequence {
		guid = guid,
		seen = fs.frame,
	}
	seq, _ := &fs.sequences[empty].?
	loaded: bool
	if seq.handle, loaded = asset.load(assets, guid); !loaded {
		change_fume_sequence(fs, platform, seq, Sequence_Unloaded{fs.frame})
	}
	return seq, empty
}

// fume_sequence_stream gives a sequence's streams once its blob loads, and keeps them up to date: a new version of the
// blob, or another copy for the level, begins a new stream (see begin_fume_stream). It is nil while the blob is not
// loaded, and for a version that is refused.
@(private = "file")
fume_sequence_stream :: proc(
	fs: ^Fumes,
	platform: ^core.Platform_API,
	assets: ^asset.Assets,
	seq: ^Fume_Sequence,
	copy: Fume_Copy,
) -> ^Sequence_Streaming {
	if unloaded, is_unloaded := seq.state.(Sequence_Unloaded); is_unloaded {
		if fs.frame - unloaded.tried < RESIDENT_RETRY_FRAMES {
			return nil
		}
		handle, loaded := asset.load(assets, seq.guid)
		if !loaded {
			change_fume_sequence(fs, platform, seq, Sequence_Unloaded{fs.frame})
			return nil
		}
		seq.handle = handle
		change_fume_sequence(fs, platform, seq, nil)
	}
	data, loaded := asset.data(assets, seq.handle)
	if !loaded {
		return nil
	}
	version := asset.version(assets, seq.handle)
	streaming: ^Sequence_Streaming
	switch &s in seq.state {
	case Sequence_Streaming:
		if s.current.version == version &&
		   s.current.mip == fume_mip(s.current.blob.mip_count, copy) {
			streaming = &s
		}
	case Sequence_Refused:
		if s.version == version {
			mip, one_copy := s.mip.?
			if !one_copy || mip == fume_mip(s.mip_count, copy) {
				return nil
			}
		}
	case Sequence_Unloaded:
		return nil
	}
	if streaming == nil {
		begin_fume_stream(fs, platform, assets, seq, data, version, copy)
		began, is_streaming := &seq.state.(Sequence_Streaming)
		if !is_streaming {
			return nil
		}
		streaming = began
	}
	// A head alone whose blocks cannot be read from its file would never draw, so its version is refused. That happens
	// here, before any renderer of the sequence draws in this frame: a refusal frees the ranges of both streams, which
	// the frame's copy may take at once.
	if !fume_stream_readable(platform, assets, seq.guid, streaming.current) {
		blob, is_fume := format.fume_view(data)
		reason := "has its frames in its file, which cannot be read a part at a time here"
		refused := Sequence_Refused {
			version = version,
		}
		refuse_fume_sequence(fs, platform, seq, refused, data, is_fume ? blob : nil, reason)
		return nil
	}
	return streaming
}

// fume_stream_readable is whether a stream's frames can come in: from the asset's data, which holds the whole blob, or
// from the blob's file, a part at a time.
@(private = "file")
fume_stream_readable :: proc(
	platform: ^core.Platform_API,
	assets: ^asset.Assets,
	guid: format.Guid,
	stream: Fume_Stream,
) -> bool {
	if stream.whole {
		return true
	}
	location, found := asset.blob_location(assets, guid)
	return platform.file_read_begin != nil && found && location.raw
}

// fume_mip is the mip of a fume's copy, of a blob of mip_count mips: the copy at half the resolution where the asset
// has one, and mip 0 otherwise.
@(private = "file")
fume_mip :: proc(mip_count: u32, copy: Fume_Copy) -> u32 {
	return copy == .Half && mip_count > 1 ? 1 : 0
}

// begin_fume_stream begins a new stream of a sequence's blob, at the copy's mip. The current stream, if there is one,
// becomes the old one: its frames that are not resident leave, and its resident frames draw until the renderers draw
// from the new stream (see end_old_fume_stream). A stream older than that leaves at once. A blob that is not a fume's
// refuses its version, and a copy with a frame larger than MAX_FUME_FRAME_BYTES refuses that copy of it.
@(private = "file")
begin_fume_stream :: proc(
	fs: ^Fumes,
	platform: ^core.Platform_API,
	assets: ^asset.Assets,
	seq: ^Fume_Sequence,
	data: []byte,
	version: u32,
	copy: Fume_Copy,
) {
	blob, is_fume := format.fume_view(data)
	if !is_fume {
		refuse_fume_sequence(
			fs,
			platform,
			seq,
			{version = version},
			data,
			nil,
			"is not a fume's blob",
		)
		return
	}
	mip := fume_mip(blob.mip_count, copy)
	records := format.fume_frames(data, blob)[mip * blob.frame_count:][:blob.frame_count]
	for record, i in records {
		if record.size > MAX_FUME_FRAME_BYTES {
			reason := fmt.tprintf(
				"has a frame, %d, of %.1f MiB, which is more than the %d MiB that a frame may have",
				i,
				f64(record.size) / mem.Megabyte,
				MAX_FUME_FRAME_BYTES / mem.Megabyte,
			)
			refused := Sequence_Refused{version, mip, blob.mip_count}
			refuse_fume_sequence(fs, platform, seq, refused, data, blob, reason)
			return
		}
	}
	emission: Maybe(format.Fume_Emission_Row)
	if row := format.fume_emission(data, blob); row != nil {
		emission = row^
	}
	stream := Fume_Stream {
		version  = version,
		mip      = mip,
		modified = asset.modified(assets, seq.handle),
		whole    = format.fume_has_blocks(data, blob),
		blob     = blob^,
		emission = emission,
		records  = slice.clone(records, platform.heap_allocator),
		frames   = make([]Fume_Stream_Frame, blob.frame_count, platform.heap_allocator),
	}
	// A frame without density is empty at once.
	for record, i in stream.records {
		if record.size == 0 {
			change_fume_frame(fs, platform, &stream.frames[i], Frame_Without_Density{})
		}
	}
	streaming, is_streaming := &seq.state.(Sequence_Streaming)
	if !is_streaming {
		change_fume_sequence(fs, platform, seq, Sequence_Streaming{current = stream})
		return
	}
	if old, has_old := &streaming.old.?; has_old {
		end_fume_stream(fs, platform, old)
	}
	for &frame in streaming.current.frames {
		#partial switch _ in frame.state {
		case Frame_Reading, Frame_Copying:
			change_fume_frame(fs, platform, &frame, Frame_Left{})
		}
	}
	streaming.old = streaming.current
	streaming.current = stream
}

// end_old_fume_stream ends a sequence's old stream, in the first frame that no renderer draws from it.
@(private = "file")
end_old_fume_stream :: proc(
	fs: ^Fumes,
	platform: ^core.Platform_API,
	streaming: ^Sequence_Streaming,
) {
	if old, has_old := &streaming.old.?; has_old {
		end_fume_stream(fs, platform, old)
		streaming.old = nil
	}
}

// end_fume_stream gives back a stream's frames and its memory.
@(private = "file")
end_fume_stream :: proc(fs: ^Fumes, platform: ^core.Platform_API, stream: ^Fume_Stream) {
	for &frame in stream.frames {
		if frame.state != nil {
			change_fume_frame(fs, platform, &frame, Frame_Left{})
		}
	}
	delete(stream.records, platform.heap_allocator)
	delete(stream.frames, platform.heap_allocator)
	stream^ = {}
}

// refuse_fume_sequence refuses a version of a sequence's blob, or one copy of it, which logs it with reason. blob is nil
// for a blob that is not a fume's.
@(private = "file")
refuse_fume_sequence :: proc(
	fs: ^Fumes,
	platform: ^core.Platform_API,
	seq: ^Fume_Sequence,
	refused: Sequence_Refused,
	data: []byte,
	blob: ^format.Fume_Blob,
	reason: string,
) {
	change_fume_sequence(fs, platform, seq, refused)
	buffer: [32]u8
	name := format.guid_format(seq.guid, &buffer)
	if blob != nil {
		name = format.blob_string(data, blob.source_path)
	}
	log.warnf("render: the fume %s %s, so it does not draw", name, reason)
}

// change_fume_sequence is the one writer of a sequence's state. A streaming sequence that changes ends its streams: its
// frames leave, and their ranges go back to the pool, which the next frame's copy may write at once. That is safe on
// either queue: a frame's work starts after the previous frame's work on both queues ends (see
// docs/gpu/command-buffers.md#barriers), so the shadow march on the compute queue is done with a range before the next
// frame's copy writes it, and in a frame, the graph orders the copy and the passes that read the pool by their uses.
@(private = "file")
change_fume_sequence :: proc(
	fs: ^Fumes,
	platform: ^core.Platform_API,
	seq: ^Fume_Sequence,
	state: Fume_Sequence_State,
) {
	if streaming, was_streaming := &seq.state.(Sequence_Streaming); was_streaming {
		end_fume_stream(fs, platform, &streaming.current)
		end_old_fume_stream(fs, platform, streaming)
	}
	seq.state = state
}

// leave_fume_sequence gives a sequence's frames back and lets its asset go.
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

// change_fume_frame is the one writer of a frame's state (see docs/overview/conventions.md#state-with-a-lifecycle). It
// keeps with the state what follows from it: the pool's free ranges and the count of open reads. It gives false for an
// event that the state does not take.
@(private)
change_fume_frame :: proc(
	fs: ^Fumes,
	platform: ^core.Platform_API,
	frame: ^Fume_Stream_Frame,
	event: Fume_Frame_Event,
) -> bool {
	end_read :: proc(fs: ^Fumes, platform: ^core.Platform_API, read: core.File_Read) {
		if read != 0 {
			platform.file_read_end(read)
			fs.open_reads -= 1
		}
	}
	switch e in event {
	case Frame_Read_Began:
		if frame.state != nil || e.read == 0 {
			return false
		}
		fs.open_reads += 1
		frame.state = Frame_Reading{e.read}
	case Frame_Took_Range:
		read: core.File_Read
		if reading, is_reading := frame.state.(Frame_Reading); is_reading {
			read = reading.read
		} else if frame.state != nil {
			return false
		}
		frame.state = Frame_Copying{e.range, read}
	case Frame_Copied:
		copying := frame.state.(Frame_Copying) or_return
		end_read(fs, platform, copying.read)
		frame.state = Frame_Resident{copying.range, e.frame}
	case Frame_Not_Copied:
		copying := frame.state.(Frame_Copying) or_return
		give_fume_range(fs, copying.range)
		// Its read is still open, with its block.
		frame.state = copying.read != 0 ? Frame_Reading{copying.read} : nil
	case Frame_Without_Density:
		if frame.state != nil {
			return false
		}
		frame.state = Frame_Empty{}
	case Frame_Drawn:
		resident := (&frame.state.(Frame_Resident)) or_return
		resident.shown = e.frame
	case Frame_Left:
		switch s in frame.state {
		case Frame_Reading:
			end_read(fs, platform, s.read)
		case Frame_Copying:
			end_read(fs, platform, s.read)
			give_fume_range(fs, s.range)
		case Frame_Resident:
			give_fume_range(fs, s.range)
		case Frame_Empty:
		case:
			return false
		}
		frame.state = nil
	}
	return true
}

// give_fume_range gives a range back to the pool.
@(private = "file")
give_fume_range :: proc(fs: ^Fumes, range: Pool_Range) {
	if made, ok := &fs.pool.(Fume_Pool_Made); ok && range.count > 0 {
		pool_free(&made.free, range.first, range.count)
	}
}

// fume_pool_buffer is the pool's buffer, which a shown renderer's frame is in, or none before the pool is made.
@(private)
fume_pool_buffer :: proc(fs: ^Fumes) -> gpu.Buffer {
	made, is_made := fs.pool.(Fume_Pool_Made)
	return is_made ? made.buffer : {}
}

// fume_pool_bytes is the pool's size that the quality asks for.
@(private = "file")
fume_pool_bytes :: proc(fs: ^Fumes) -> u64 {
	return fs.pool_wanted > 0 ? fs.pool_wanted : DEFAULT_FUME_POOL * mem.Megabyte
}

// change_fume_pool is the one writer of the pool's state. A made pool that changes destroys its buffer, which the GPU
// releases once it is done with it, and its free ranges. Its frames have left first.
@(private = "file")
change_fume_pool :: proc(fs: ^Fumes, platform: ^core.Platform_API, state: Fume_Pool) {
	if made, was_made := &fs.pool.(Fume_Pool_Made); was_made {
		platform.gpu_destroy_buffer(made.buffer)
		delete(made.free)
	}
	fs.pool = state
}

// fume_pool_follow_budget makes the pool again when the quality's budget changes: every frame in it leaves first, and
// streams in again into the new pool. A pool that failed at another size is tried again at once.
@(private = "file")
fume_pool_follow_budget :: proc(fs: ^Fumes, platform: ^core.Platform_API) {
	bytes := fume_pool_bytes(fs)
	switch p in fs.pool {
	case Fume_Pool_Made:
		if p.bytes == bytes {
			return
		}
		leave :: proc(fs: ^Fumes, platform: ^core.Platform_API, stream: ^Fume_Stream) {
			for &frame in stream.frames {
				if fume_frame_range(frame.state).count > 0 {
					change_fume_frame(fs, platform, &frame, Frame_Left{})
				}
			}
		}
		for &entry in fs.sequences {
			seq := (&entry.?) or_continue
			streaming := (&seq.state.(Sequence_Streaming)) or_continue
			leave(fs, platform, &streaming.current)
			if old, has_old := &streaming.old.?; has_old {
				leave(fs, platform, old)
			}
		}
		change_fume_pool(fs, platform, nil)
	case Fume_Pool_Failed:
		if p.bytes != bytes {
			change_fume_pool(fs, platform, nil)
		}
	}
}

// fume_frame_range is a frame's range of the pool, empty for a frame that has none.
@(private = "file")
fume_frame_range :: proc(state: Fume_Frame_State) -> Pool_Range {
	#partial switch s in state {
	case Frame_Copying:
		return s.range
	case Frame_Resident:
		return s.range
	}
	return {}
}

// fume_pool_made is the pool, which it makes at the quality's size when a frame first wants a range. It is nil while
// the pool cannot be made, which is tried again RESIDENT_RETRY_FRAMES after it failed, and logged once for each size.
@(private = "file")
fume_pool_made :: proc(fs: ^Fumes, platform: ^core.Platform_API) -> ^Fume_Pool_Made {
	switch &p in fs.pool {
	case Fume_Pool_Made:
		return &p
	case Fume_Pool_Failed:
		if fs.frame - p.tried < RESIDENT_RETRY_FRAMES {
			return nil
		}
	}
	bytes := fume_pool_bytes(fs)
	buffer := platform.gpu_create_buffer(
		{size = u32(bytes), usage = {.Storage}, label = "fume pool"},
		nil,
	)
	if buffer == {} {
		// A pool that fails again at the same size is not logged again.
		if failed, was_failed := fs.pool.(Fume_Pool_Failed); !was_failed || failed.bytes != bytes {
			log.warnf(
				"render: the fume pool of %d MiB could not be made, so no fume draws",
				bytes / mem.Megabyte,
			)
		}
		change_fume_pool(fs, platform, Fume_Pool_Failed{bytes, fs.frame})
		return nil
	}
	free := make([dynamic]Pool_Range, platform.heap_allocator)
	append(&free, Pool_Range{0, u32(bytes / FUME_POOL_ALIGN)})
	change_fume_pool(fs, platform, Fume_Pool_Made{buffer, bytes, free})
	made, _ := &fs.pool.(Fume_Pool_Made)
	return made
}

// take_fume_range is a free range of the pool of units for a frame that a renderer asks for ahead frames ahead of the
// one that it shows. When none fits, the frames of eviction leave in their order until one does: those that nothing
// asks for, and then those that are asked for farther ahead than this one. They leave only when the range then fits,
// which a copy of the free ranges finds first, so a frame that cannot fit evicts nothing.
@(private)
take_fume_range :: proc(
	fs: ^Fumes,
	platform: ^core.Platform_API,
	eviction: ^Fume_Eviction,
	units: u32,
	ahead: u32,
) -> (
	range: Pool_Range,
	take: Fume_Take,
) {
	pool := fume_pool_made(fs, platform)
	if pool == nil {
		return {}, .No_Pool
	}
	if first, fits := pool_allocate(&pool.free, units); fits {
		return {first, units}, .Taken
	}
	victims, listed := eviction.victims.?
	if !listed {
		victims = fume_victims(fs, platform.frame_allocator)
		eviction.victims = victims
	}
	free := make([dynamic]Pool_Range, len(pool.free), platform.frame_allocator)
	copy(free[:], pool.free[:])
	last := eviction.next
	for {
		if _, fits := pool_allocate(&free, units); fits {
			break
		}
		// The victims that are asked for come last, the farthest ahead first, so none after this one is farther ahead.
		if last == len(victims) || (victims[last].asked && victims[last].ahead <= ahead) {
			return {}, .No_Room
		}
		pool_free(&free, victims[last].range.first, victims[last].range.count)
		last += 1
	}
	for v in victims[eviction.next:last] {
		if frame := fume_victim_frame(fs, v); frame != nil {
			change_fume_frame(fs, platform, frame, Frame_Left{})
		}
	}
	eviction.next = last
	first, fits := pool_allocate(&pool.free, units)
	assert(fits, "render: a fume frame's range did not fit where its victims' ranges left room")
	return {first, units}, .Taken
}

// fume_victims is the resident frames that may leave the pool this frame, of either stream of each sequence: those that
// hold a range and that no renderer draws this frame, so nothing that a view reads this frame leaves. Those that no
// renderer asks for come first, the one drawn longest ago first, and then those that a renderer asks for ahead of the
// frame that it shows, the farthest ahead first.
@(private)
fume_victims :: proc(fs: ^Fumes, allocator: mem.Allocator) -> []Fume_Victim {
	victims := make([dynamic]Fume_Victim, allocator)
	add :: proc(
		victims: ^[dynamic]Fume_Victim,
		frame: u64,
		s: int,
		old: bool,
		stream: Fume_Stream,
	) {
		for f, i in stream.frames {
			resident := f.state.(Frame_Resident) or_continue
			if resident.shown != frame {
				asked := f.asked == frame
				append(
					victims,
					Fume_Victim {
						s,
						old,
						u32(i),
						resident.range,
						resident.shown,
						asked,
						asked ? f.ahead : 0,
					},
				)
			}
		}
	}
	for entry, s in fs.sequences {
		seq := entry.? or_continue
		streaming := seq.state.(Sequence_Streaming) or_continue
		add(&victims, fs.frame, s, false, streaming.current)
		if old, has_old := streaming.old.?; has_old {
			add(&victims, fs.frame, s, true, old)
		}
	}
	slice.stable_sort_by(victims[:], proc(a, b: Fume_Victim) -> bool {
		if a.asked != b.asked {
			return !a.asked
		}
		if a.asked && a.ahead != b.ahead {
			return a.ahead > b.ahead
		}
		return a.shown < b.shown
	})
	return victims[:]
}

// fume_victim_frame is the frame of a victim, or nil if its stream is gone.
@(private = "file")
fume_victim_frame :: proc(fs: ^Fumes, v: Fume_Victim) -> ^Fume_Stream_Frame {
	seq, has_seq := &fs.sequences[v.sequence].?
	if !has_seq {
		return nil
	}
	streaming, is_streaming := &seq.state.(Sequence_Streaming)
	if !is_streaming {
		return nil
	}
	stream := &streaming.current
	if v.old {
		old, has_old := &streaming.old.?
		if !has_old {
			return nil
		}
		stream = old
	}
	return &stream.frames[v.frame] if v.frame < u32(len(stream.frames)) else nil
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

// fume_shown is a renderer's frame of a stream as the views draw it, with its emission curve copied into frame memory.
@(private = "file")
fume_shown :: proc(
	e: ecs.Entity,
	pose: ecs.Transform,
	renderer: Fume_Renderer,
	stream: ^Fume_Stream,
	index: u32,
	range: Pool_Range,
	allocator: mem.Allocator,
) -> Fume_Shown {
	density := renderer.density > 0 ? renderer.density : 1
	tint := [3]f32{1, 1, 1}
	if renderer.tint != {} {
		tint = linalg.max(renderer.tint, 0)
	}
	blob := stream.blob
	frame := stream.records[index]
	emission: ^format.Fume_Emission_Row
	if row, emits := stream.emission.?; emits && format.fume_frame_emits(frame) {
		emission = new_clone(row, allocator)
	}
	return {
		entity = e,
		pose = pose,
		frame = frame,
		fume = renderer.fume,
		index = index,
		version = stream.version,
		mip = stream.mip,
		cast_shadows = renderer.cast_shadows,
		base = range.first * FUME_POOL_ALIGN,
		voxel = blob.voxel * f32(u32(1) << stream.mip),
		bounds_min = blob.bounds_min,
		bounds_max = blob.bounds_max,
		density_max = blob.density_max,
		extinction = blob.extinction * density,
		albedo = blob.albedo * tint,
		anisotropy = blob.anisotropy,
		density = density,
		emission = emission,
	}
}

// stream_fume_frames brings the frames that the renderers ask for toward the pool, the most wanted first: every
// renderer's shown frame before any frame ahead, and nearer frames ahead before farther ones. It begins the reads of
// their blocks from the blob's file, at most FUME_READS open at once, and ends a read whose frame nothing asked for in
// FUME_FORGET_FRAMES. The frames whose blocks are at hand, read or in the asset's data, copy into ranges of the pool in
// the `fume stream` pass, up to FUME_COPY_BYTES and as much as the upload ring has room for. Each decompresses on the
// job threads into the upload ring, and is checked there: its block's checksum, and its groups against its record. A
// frame that fails refuses its sequence. A frame is resident once the frame that copies it executes.
@(private = "file")
stream_fume_frames :: proc(f: ^Frame, assets: ^asset.Assets, asks: []Fume_Ask) {
	r := f.renderer
	fs := &r.fumes
	platform := r.platform
	slice.stable_sort_by(asks, proc(a, b: Fume_Ask) -> bool {
		return a.ahead < b.ahead
	})
	// The reads whose frames nothing asked for in FUME_FORGET_FRAMES end. The others that nothing asks for this frame
	// keep their blocks while the slots allow, and give their slots to frames that are asked for when they do not, the
	// one asked for longest ago first.
	unasked := make([dynamic]^Fume_Stream_Frame, platform.frame_allocator)
	for &entry in fs.sequences {
		seq := (&entry.?) or_continue
		streaming := (&seq.state.(Sequence_Streaming)) or_continue
		for &frame in streaming.current.frames {
			if _, reading := frame.state.(Frame_Reading); !reading || frame.asked == fs.frame {
				continue
			}
			if fs.frame - frame.asked > FUME_FORGET_FRAMES {
				change_fume_frame(fs, platform, &frame, Frame_Left{})
			} else {
				append(&unasked, &frame)
			}
		}
	}
	slice.stable_sort_by(unasked[:], proc(a, b: ^Fume_Stream_Frame) -> bool {
		return a.asked < b.asked
	})
	given := 0
	for ask in asks {
		seq := (&fs.sequences[ask.sequence].?) or_continue
		streaming := (&seq.state.(Sequence_Streaming)) or_continue
		stream := &streaming.current
		frame := &stream.frames[ask.frame]
		if frame.state != nil || stream.whole {
			continue
		}
		// fume_sequence_stream refused a stream whose file cannot be read a part at a time.
		location, found := asset.blob_location(assets, seq.guid)
		if !found || !location.raw {
			continue
		}
		// A read begins only while the file is the one that the stream's head came from: a blob cooked over it is the
		// next version's.
		if platform.file_modified(location.path) != stream.modified {
			continue
		}
		if fs.open_reads >= FUME_READS {
			if given == len(unasked) {
				break
			}
			change_fume_frame(fs, platform, unasked[given], Frame_Left{})
			given += 1
		}
		record := stream.records[ask.frame]
		read := platform.file_read_begin(
			location.path,
			location.offset + i64(record.offset),
			int(record.compressed_size),
		)
		if read == 0 {
			break
		}
		change_fume_frame(fs, platform, frame, Frame_Read_Began{read})
	}
	loads := make([dynamic]Fume_Load, platform.frame_allocator)
	eviction: Fume_Eviction
	bytes := 0
	plan: for ask in asks {
		seq := (&fs.sequences[ask.sequence].?) or_continue
		streaming := (&seq.state.(Sequence_Streaming)) or_continue
		stream := &streaming.current
		frame := &stream.frames[ask.frame]
		record := stream.records[ask.frame]
		block: []byte
		from_file: bool
		switch s in frame.state {
		case Frame_Reading:
			from_file = true
			result, state := platform.file_read_result(s.read)
			switch state {
			case .Pending:
				continue plan
			case .Failed:
				change_fume_frame(fs, platform, frame, Frame_Left{})
				continue plan
			case .Done:
				block = result
			}
		case Frame_Copying, Frame_Resident, Frame_Empty:
			continue plan
		case:
			data, loaded := asset.data(assets, seq.handle)
			if !stream.whole || !loaded || asset.version(assets, seq.handle) != stream.version {
				continue plan
			}
			block = format.fume_frame_block(data, record)
		}
		if bytes > 0 && bytes + int(record.size) > FUME_COPY_BYTES {
			break plan
		}
		range, take := take_fume_range(
			fs,
			platform,
			&eviction,
			(record.size + FUME_POOL_ALIGN - 1) / FUME_POOL_ALIGN,
			ask.ahead,
		)
		switch take {
		case .No_Pool:
			break plan
		case .No_Room:
			// A smaller frame behind it may still fit.
			continue plan
		case .Taken:
		}
		upload, uploaded := platform.gpu_upload(int(record.size), FUME_POOL_ALIGN)
		// LZ4 reads back what it wrote for each match, and the upload ring is write-combined memory, which is slow to
		// read: so a frame decompresses into frame memory, and is checked there, before it is copied to the ring.
		scratch, err := mem.alloc_bytes_non_zeroed(
			int(record.size),
			FUME_POOL_ALIGN,
			platform.frame_allocator,
		)
		if !uploaded || err != nil {
			give_fume_range(fs, range)
			break plan
		}
		change_fume_frame(fs, platform, frame, Frame_Took_Range{range})
		bytes += int(record.size)
		append(
			&loads,
			Fume_Load {
				sequence = ask.sequence,
				guid = seq.guid,
				version = stream.version,
				mip = stream.mip,
				frame = ask.frame,
				range = range,
				record = record,
				block = block,
				from_file = from_file,
				scratch = scratch,
				upload = upload,
			},
		)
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
		if load.ok || !fume_load_current(fs, load) {
			continue
		}
		seq := (&fs.sequences[load.sequence].?) or_continue
		// A block read from a file that the cooker wrote over since the stream began is the next version's, not a wrong
		// one: the frame leaves, and the next version streams.
		if load.from_file {
			streaming := &seq.state.(Sequence_Streaming)
			location, found := asset.blob_location(assets, seq.guid)
			if found && platform.file_modified(location.path) != streaming.current.modified {
				change_fume_frame(
					fs,
					platform,
					&streaming.current.frames[load.frame],
					Frame_Left{},
				)
				continue
			}
		}
		data, _ := asset.data(assets, seq.handle)
		blob, is_fume := format.fume_view(data)
		reason := fmt.tprintf(
			"has a frame, %d, that is not the one that its table names",
			load.frame,
		)
		refused := Sequence_Refused{load.version, load.mip, is_fume ? blob.mip_count : 1}
		refuse_fume_sequence(fs, platform, seq, refused, data, is_fume ? blob : nil, reason)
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
	made, _ := &fs.pool.(Fume_Pool_Made)
	c := new(Fume_Stream_Pass, platform.frame_allocator)
	c^ = {
		fumes    = fs,
		platform = platform,
		pool     = import_buffer(f.graph, made.buffer),
		loads    = loads[:kept],
	}
	pass := add_compute_pass(f.graph, "fume stream", run_fume_stream, c)
	copy_dest(f.graph, pass, c.pool)
	on_executed(f.graph, commit_fume_stream, c)
}

@(private = "file")
decompress_fume_frame :: proc(data: rawptr) {
	load := (^Fume_Load)(data)
	if hash.fnv32a(load.block) != load.record.checksum {
		return
	}
	if lz4.decompress(load.block, load.scratch) {
		_, load.ok = format.fume_frame_parts(load.record, load.scratch)
	}
	if load.ok {
		copy(load.upload.data[:load.record.size], load.scratch)
	}
}

@(private = "file")
run_fume_stream :: proc(ctx: ^Pass_Context) {
	c := (^Fume_Stream_Pass)(ctx.data)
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

// fume_load_current is whether a load's frame still waits in its range: its sequence is the same, its current stream
// is the load's version and mip, and the frame copies into the same range.
@(private = "file")
fume_load_current :: proc(fs: ^Fumes, load: Fume_Load) -> bool {
	seq := fs.sequences[load.sequence].? or_return
	streaming := seq.state.(Sequence_Streaming) or_return
	stream := streaming.current
	if seq.guid != load.guid || stream.version != load.version || stream.mip != load.mip {
		return false
	}
	copying := stream.frames[load.frame].state.(Frame_Copying) or_return
	return copying.range == load.range
}

// commit_fume_stream is what a frame that executed leaves: the frames that it copied are resident, unless their
// sequence changed since.
@(private = "file")
commit_fume_stream :: proc(data: rawptr) {
	c := (^Fume_Stream_Pass)(data)
	fs := c.fumes
	for load in c.loads {
		if !fume_load_current(fs, load) {
			continue
		}
		seq, _ := &fs.sequences[load.sequence].?
		streaming, _ := &seq.state.(Sequence_Streaming)
		frame := &streaming.current.frames[load.frame]
		change_fume_frame(fs, c.platform, frame, Frame_Copied{fs.frame})
		fs.copied += u64(load.record.size)
		fs.streamed += u64(load.record.size)
	}
}

// fume_view_draws writes a view's records and tiles, relative to its camera: of the renderers whose sequence's box the
// view sees, the nearest MAX_FRAME_FUMES, each whose shown frame's box covers a tile. After the records, their entities'
// IDs, a u32 for each, which the march's pick reads. A view without any draws no fumes.
@(private)
fume_view_draws :: proc(f: ^Frame, shown: []Fume_Shown, camera: ecs.World_Position) {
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
		center, half := fume_view_box(s, s.bounds_min, s.bounds_max, camera)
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
	ids := make([dynamic]u32, platform.frame_allocator)
	rows := make([dynamic]^format.Fume_Emission_Row, platform.frame_allocator)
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
		record := fume_record(s, camera) or_continue
		center, half := fume_view_box(s, s.frame.bounds_min, s.frame.bounds_max, camera)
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
		append(&ids, entity_id(s.entity))
		append(&rows, s.emission)
	}
	if len(records) == 0 {
		return
	}
	draws := new(Fume_Draws, platform.frame_allocator)
	ok: bool
	if draws.records, ok = platform.gpu_upload(fume_records_size(records[:], rows[:]), 16); !ok {
		return
	}
	fume_pack_records(records[:], ids[:], rows[:], draws.records.offset, draws.records.data)
	if draws.tiles, ok = upload_bytes(platform, slice.to_bytes(bits)); !ok {
		return
	}
	draws.count, draws.tile_count = len(records), tiles
	draws.pool = import_buffer(f.graph, fume_pool_buffer(fs))
	f.fumes = draws
}

// fume_records_size is the bytes of a view's records upload: its records, each record's entity ID, and then, from a
// multiple of 16 bytes, the emission curves' rows of the records that have one, in rows, which is beside records.
@(private)
fume_records_size :: proc(records: []Fume_Record, rows: []^format.Fume_Emission_Row) -> int {
	size := mem.align_forward_int(len(records) * (size_of(Fume_Record) + 4), 16)
	for row in rows {
		if row != nil {
			size += size_of(format.Fume_Emission_Row)
		}
	}
	return size
}

// fume_pack_records writes a view's records upload into data, fume_records_size bytes at offset in its buffer, and
// sets each record's emission_curve to its row's place in that buffer, or 0 for a record without a row.
@(private)
fume_pack_records :: proc(
	records: []Fume_Record,
	ids: []u32,
	rows: []^format.Fume_Emission_Row,
	offset: u32,
	data: []u8,
) {
	at := mem.align_forward_int(len(records) * (size_of(Fume_Record) + 4), 16)
	for &record, i in records {
		record.emission_curve = 0
		if rows[i] != nil {
			record.emission_curve = offset + u32(at)
			at += copy(data[at:], mem.ptr_to_bytes(rows[i]))
		}
	}
	records_bytes := slice.to_bytes(records)
	copy(data, records_bytes)
	copy(data[len(records_bytes):], slice.to_bytes(ids))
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
	if format.fume_frame_emits(s.frame) {
		record.emission = s.base + s.frame.emission
		record.emission_ranges = s.base + s.frame.emission_ranges
	}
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
	// Under keep_ids, the pick's write indices plus 1, and the records' entity IDs' offset in their buffer. 0 without.
	pick_ids:       u32,
	pick_depth:     u32,
	ids_offset:     u32,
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
// the least squares fit of it to the six, which ambient_fit in ambient.hlsli finds for the fumes' ambient pass, the fog
// and the sprites.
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
	f.fumes.marched = true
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
		// The pick, for the fume IDs pass, which is ready to draw it.
		if f.keep_ids && pipeline_ready(r.platform, &r.fumes.ids) {
			f.fume_ids = create_texture(g, {size = f.size, format = ID_FORMAT, label = "fume ids"})
			f.fume_id_depth = create_texture(
				g,
				{size = f.size, format = .R32_Float, label = "fume id depth"},
			)
			write(g, p, f.fume_ids)
			write(g, p, f.fume_id_depth)
		}
	}
	return m.light
}

// add_fume_id_pass writes the march's pick into the IDs and the depth, under keep_ids, after the transparent IDs: each
// pixel's entity ID and its depth where its coverage reaches TRANSPARENT_ID_CUTOFF, where that depth is nearer than what
// the pixel holds and not on the view model, as glass's IDs are (see docs/rendering/fumes.md#picking). A frame whose
// march wrote no pick, as in the overdraw view, adds nothing.
@(private)
add_fume_id_pass :: proc(f: ^Frame) {
	if f.fume_ids == 0 {
		return
	}
	g := f.graph
	p := add_render_pass(g, "fume ids", proc(ctx: ^Pass_Context) {
			f := (^Frame)(ctx.data)
			g := ctx.graph
			push := Fume_Ids_Push {
				ids   = gpu.read_index(gpu_texture(g, f.fume_ids)),
				depth = gpu.read_index(gpu_texture(g, f.fume_id_depth)),
			}
			gpu.cmd_set_pipeline(ctx.cb, f.renderer.fumes.ids.pipeline)
			gpu.cmd_set_stencil_reference(ctx.cb, 0)
			gpu.cmd_push_constants(ctx.cb, &push)
			gpu.cmd_draw(ctx.cb, 3)
		}, f)
	read(g, p, f.fume_ids)
	read(g, p, f.fume_id_depth)
	color(g, p, f.ids, .Load)
	depth(g, p, f.depth, .Load)
}

// Fume_Ids_Push matches Push in fume_ids.hlsl.
@(private = "file")
Fume_Ids_Push :: struct {
	ids:   u32,
	depth: u32,
}

@(private = "file")
run_fume_march :: proc(ctx: ^Pass_Context) {
	m := (^Fume_March_Frame)(ctx.data)
	f := m.frame
	g := ctx.graph
	draws := f.fumes
	temporal := f.post != nil && (f.post.temporal || f.post.upscaler != {})
	white := gpu.read_index(f.renderer.materials.defaults[.White])
	// Each view marches at its own level: the parameters are constants of the push, so a level costs no pipeline.
	params := FUME_PARAMS[f.fume_settings.level]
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
		step           = params.step,
		steps          = params.steps,
		others         = params.others,
		first_rate     = params.first_rate,
		half_under     = params.half_under,
		quarter_under  = params.quarter_under,
		turn           = temporal ? u32(f.state.frames) : 0,
	}
	if f.fume_ids != 0 {
		push.pick_ids = gpu.write_index(gpu_texture(g, f.fume_ids)) + 1
		push.pick_depth = gpu.write_index(gpu_texture(g, f.fume_id_depth)) + 1
		push.ids_offset = draws.records.offset + u32(draws.count * size_of(Fume_Record))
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

// Fume_Pick is what a click on a ray's pixel picks (see docs/rendering/fumes.md#picking): the record whose volume took
// most of the extinction at the step where the march's coverage first reached TRANSPARENT_ID_CUTOFF, plus 1, 0 before
// then, and that step's t. Matches Fume_Pick in fume_march.hlsli.
Fume_Pick :: struct {
	record: u32,
	t:      f32,
}

// fume_pick_step takes a step after fume_march_step added it: its record, its t, and the march's coverage so far, with
// its span's, as fume_pick_step in fume_march.hlsli has it. The march keeps the pick only where its coverage at its end
// reaches the cutoff too (see fume_pick_kept).
fume_pick_step :: proc(p: ^Fume_Pick, m: Fume_March, record: u32, t: f32) {
	if p.record == 0 && m.coverage + m.span_coverage >= TRANSPARENT_ID_CUTOFF {
		p.record, p.t = record + 1, t
	}
}

// fume_pick_kept is whether the march writes its pick: it has one, and its coverage at its end, which the composite
// takes, reaches the cutoff, as the end of the march in fume_march_pass.hlsli has it.
fume_pick_kept :: proc(p: Fume_Pick, m: Fume_March) -> bool {
	return p.record != 0 && m.coverage >= TRANSPARENT_ID_CUTOFF
}

// fume_emission_light is the light at a share of a fume's largest emission value from its baked curve, linear between
// the row's samples, with a share outside 0 to 1 held at the row's ends and one that is not a number at 0, as
// fume_emission in fume_common.hlsli has it.
fume_emission_light :: proc(row: ^format.Fume_Emission_Row, share: f32) -> [3]f32 {
	x := (share > 0 ? min(share, 1) : 0) * (format.FUME_EMISSION_SAMPLES - 1)
	i := min(int(x), format.FUME_EMISSION_SAMPLES - 2)
	return linalg.lerp(row[i].rgb, row[i + 1].rgb, x - f32(i))
}

// fume_dominant is which of a sample's four volumes has the most of its extinction, the first of those that tie, as
// fume_dominant in fume_march.hlsli has it.
fume_dominant :: proc(sigmas: [4]f32) -> u32 {
	most := max(sigmas[0], sigmas[1], sigmas[2], sigmas[3])
	for k in 0 ..< 3 {
		if sigmas[k] == most {
			return u32(k)
		}
	}
	return 3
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
