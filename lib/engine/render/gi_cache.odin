package render

import "core:math"
import "core:strings"

import "cinnabar:core"
import "cinnabar:core/gpu"
import "cinnabar:engine/ecs"

// The radiance cache at the GI's hits (see docs/rendering/global-illumination.md#radiance-cache): a hash table of cells,
// each keyed by a hit's cell of World_Position, at a level that its distance from the camera picks, and by its normal's
// major axis. A cell keeps a surface that a shaded hit gave it, and the light that the hits' light pass gives a white
// diffuse surface at its point: its direct light over π and the world probes' hit irradiance. A hit that reads the cell
// takes that light times the cell's albedo, and times its specular albedo at its own angle as if its lobe were diffuse,
// with the cell's emission.
//
// A client's hits look the cache up before hit shading (add_cache_lookup). A hit that the screen pass would accept,
// that the screen does not show, and whose cell's light is fresh takes that light, and its shading and its light are
// skipped. A miss or a stale cell lights the hit as before and asks for the cell, and the cell takes the shaded hit's
// surface (add_cache_capture). Once a frame, after the world probes' update, a budget of the cells that hits used is
// lit again through the hits' light pass, new cells first, then the oldest (add_cache_refresh). The keys come from
// whole units, so a render-origin rebase moves nothing.

// The cache's levels, by a hit's distance from the camera.
GI_CACHE_LEVELS :: 4
// The first level's cells are 2^GI_CACHE_SPACING meters, 0.25 m, and each level's twice the one before's.
GI_CACHE_SPACING :: -2
// The first level holds the hits within this many meters of the camera, and each level after it twice as far; the last
// holds the rest within its reach.
GI_CACHE_NEAR :: 16
// A key keeps this many low bits of each axis of its cell, so a level reaches GI_CACHE_REACH cells either way of the
// camera's cell. Match gi_cache.hlsli.
GI_CACHE_KEY_BITS :: 9
GI_CACHE_REACH :: 1 << (GI_CACHE_KEY_BITS - 1)
// A slot's bytes. Match CACHE_SLOT_SIZE in gi_cache.hlsli.
GI_CACHE_SLOT_SIZE :: 48
// A hit reads a cell whose light is at most this many frames old, and otherwise lights itself.
GI_CACHE_MAX_AGE :: 30
// A cell takes a new surface from a shaded hit once its surface is this many frames old, so that a material's change
// reaches it.
GI_CACHE_SURFACE_AGE :: 240
// A slot that no hit has used for this many frames can go to another cell.
GI_CACHE_EVICT_AGE :: 120
// A key's slot is found within this many slots of its hash. Match CACHE_PROBE_STEPS in gi_cache.hlsli.
GI_CACHE_PROBE_STEPS :: 16
// The refresh takes the cells that hits used in this frame or the frame before: the world probes' this frame, and the
// other clients' last frame, whose hits come after it.
GI_CACHE_USED_AGE :: 1
// A cell's light is the mean of its first refreshes, this many, then a 1 / GI_CACHE_MEAN share of each new one.
GI_CACHE_MEAN :: 4
// The refresh's priorities: 0 is a slot that is not a candidate, 1 to GI_CACHE_NEW - 1 a cell's age in frames, and
// GI_CACHE_NEW a cell whose surface has no light yet.
GI_CACHE_BUCKETS :: 32
GI_CACHE_NEW :: GI_CACHE_BUCKETS - 1
// The threads of each group of the passes over slots and cells.
GI_CACHE_GROUP :: 64
// The counters: a count for each bucket, then the threshold bucket, its remainder, the list's count and how many the
// threshold bucket gave.
GI_CACHE_COUNTERS_SIZE :: GI_CACHE_BUCKETS * 4 + 16

// Gi_Cache_Params are the cache at a level: its slots, a power of two, or 0 for a level without the cache, and the cells
// that a frame lights again.
Gi_Cache_Params :: struct {
	slots:  u32,
	budget: u32,
}

// Below Ultra, the cache saved at most what it cost in Sponza's nave (see
// docs/rendering/global-illumination.md#measured), so only Ultra has it.
@(rodata)
GI_CACHE_PARAMS := [Quality_Level]Gi_Cache_Params {
	.Low = {},
	.Medium = {},
	.High = {},
	.Ultra = {slots = 1 << 19, budget = 32768},
}

GI_CACHE_SHADER :: #load("../content/shaders/gi_cache.hlsl.meta", string)

// Gi_Cache is the cache's pipeline and the refresh's batch, which every view's cache shares, in Gi_Passes: a hit record,
// a surface and a light for each cell that a frame lights again.
Gi_Cache :: struct {
	pipeline: Shader_Pipeline,
	hits:     gpu.Buffer,
	surfaces: gpu.Buffer,
	rays:     gpu.Buffer,
	capacity: int,
}

// Gi_Cache_State is one view's cache between frames, in Gi_State: its slots, made for its level, the refresh's counters
// and list, and the frames, which stamp the slots.
Gi_Cache_State :: struct {
	slots:    gpu.Buffer,
	counters: gpu.Buffer,
	list:     gpu.Buffer,
	params:   Gi_Cache_Params,
	// Whether the slots are new since the last frame that executed, so they must be emptied.
	fresh:    bool,
	// Counts the frames that ran the cache, from 1, so a stamp of 0 is never.
	frame:    u32,
}

// Cache_Level matches Cache_Level in gi_cache.hlsli: the camera's cell at a level, its corner relative to the camera in
// xyz and the cell's size in w, from whole units, its key's low bits on each axis, and the rest of it.
Cache_Level :: struct {
	corner: [4]f32,
	low:    [4]i32,
	high:   [4]i32,
}

// Cache_Grid matches Cache_Grid in gi_cache.hlsli: the levels, the slots, their count less 1, the frame, which stamps
// them, the first level's reach, the ages, the refresh's budget, list and counters.
Cache_Grid :: struct {
	levels:      [GI_CACHE_LEVELS]Cache_Level,
	slots:       u32,
	mask:        u32,
	frame:       u32,
	near:        f32,
	max_age:     u32,
	surface_age: u32,
	evict_age:   u32,
	used_age:    u32,
	budget:      u32,
	list:        u32,
	counters:    u32,
	padding:     [5]u32,
}

#assert(size_of(Cache_Grid) % 16 == 0)

// Cache_Push matches Cache_Push in gi_cache.hlsli.
@(private = "file")
Cache_Push :: struct {
	phase:          u32,
	grid:           u32,
	grid_offset:    u32,
	ray_count:      u32,
	hits:           u32,
	surfaces:       u32,
	rays:           u32,
	transmit:       u32,
	transmit_valid: u32,
	cache_rays:     u32,
	depth:          u32,
	lit_valid:      u32,
	translucency:   Translucency,
	normals:        u32,
}

#assert(size_of(Cache_Push) <= 128)
// HLSL starts a nested struct of a constant buffer on 16 bytes.
#assert(offset_of(Cache_Push, translucency) % 16 == 0)

// Gi_Cache_Frame is one frame's cache, in frame memory, beside the world probes that light it.
@(private)
Gi_Cache_Frame :: struct {
	frame:    ^Frame,
	grid:     Cache_Grid,
	upload:   gpu.Upload,
	fresh:    bool,
	slots:    Buffer,
	counters: Buffer,
	list:     Buffer,
	// The refresh's batch.
	hits:     Buffer,
	surfaces: Buffer,
	rays:     Buffer,
}

// Cache_Phase matches the phases of gi_cache.hlsl.
@(private = "file")
Cache_Phase :: enum u32 {
	Clear,
	Lookup,
	Capture,
	Scan,
	Select,
	Emit,
	Build,
	Store,
}

// Cache_Step is one cache pass's data, in frame memory: for the lookup and the capture, a client's rays.
@(private = "file")
Cache_Step :: struct {
	cache:      ^Gi_Cache_Frame,
	phase:      Cache_Phase,
	ray_count:  u32,
	hits:       Buffer,
	surfaces:   Buffer,
	rays:       Buffer,
	transmit:   Buffer,
	cache_rays: Buffer,
	lit_valid:  bool,
}

gi_cache_init :: proc(c: ^Gi_Cache) {
	c.pipeline = shader_pipeline(GI_CACHE_SHADER)
}

gi_cache_destroy :: proc(c: ^Gi_Cache, platform: ^core.Platform_API) {
	destroy_shader_pipeline(&c.pipeline, platform)
	gi_cache_destroy_batch(c, platform)
}

@(private)
gi_cache_state_destroy :: proc(s: ^Gi_Cache_State, platform: ^core.Platform_API) {
	for b in ([]gpu.Buffer{s.slots, s.counters, s.list}) {
		platform.gpu_destroy_buffer(b)
	}
	s.slots, s.counters, s.list = {}, {}, {}
}

// sync_gi_cache_pipeline makes the cache's pipeline, with Ray_Query only.
@(private)
sync_gi_cache_pipeline :: proc(r: ^Renderer, force: bool) {
	if !r.caps.ray_query {
		return
	}
	sync_compute_pipeline(
		&r.gi.cache.pipeline,
		r.platform,
		r.residency.assets,
		{label = "gi cache"},
		force,
	)
}

// cache_cell is the cell of a position at a level, whose cells are 2^(GI_CACHE_SPACING + level) meters. The shift is
// arithmetic, so a negative position floors.
cache_cell :: proc(p: ecs.World_Position, level: int) -> [3]i64 {
	shift := u64(i64(ecs.POSITION_FRACTION_BITS) + GI_CACHE_SPACING + i64(level))
	return {p.raw.x >> shift, p.raw.y >> shift, p.raw.z >> shift}
}

// cache_level is the camera's cell at a level, as Cache_Level gives it: its corner relative to the camera, from whole
// units, so it is exact wherever the camera is, and its key's low bits and the rest.
cache_level :: proc(camera: ecs.World_Position, level: int) -> Cache_Level {
	cell := cache_cell(camera, level)
	shift := u64(i64(ecs.POSITION_FRACTION_BITS) + GI_CACHE_SPACING + i64(level))
	scale := f64(1) / f64(i64(1) << ecs.POSITION_FRACTION_BITS)
	size := math.pow(f32(2), f32(GI_CACHE_SPACING + level))
	mask := i64(1 << GI_CACHE_KEY_BITS - 1)
	l: Cache_Level
	for axis in 0 ..< 3 {
		l.corner[axis] = f32(f64((cell[axis] << shift) - camera.raw[axis]) * scale)
		l.low[axis] = i32(cell[axis] & mask)
		l.high[axis] = i32(cell[axis] >> GI_CACHE_KEY_BITS)
	}
	l.corner.w = size
	return l
}

// cache_level_of matches cache_level_of in gi_cache.hlsli: the level of a hit at a distance from the camera.
cache_level_of :: proc(distance: f32) -> int {
	if distance <= GI_CACHE_NEAR {
		return 0
	}
	return min(int(math.ceil(math.log2(distance / GI_CACHE_NEAR))), GI_CACHE_LEVELS - 1)
}

// cache_place matches the lookup's in gi_cache.hlsl: a point's cell relative to the camera's at a level, from the point
// relative to the camera. It is false past the level's reach.
cache_place :: proc(p: [3]f32, l: Cache_Level) -> (c: [3]i32, ok: bool) {
	for axis in 0 ..< 3 {
		c[axis] = i32(math.floor((p[axis] - l.corner[axis]) / l.corner.w))
		if c[axis] < -GI_CACHE_REACH || c[axis] >= GI_CACHE_REACH {
			return c, false
		}
	}
	return c, true
}

// cache_normal_bin matches cache_normal_bin in gi_cache.hlsli: a normal's major axis and its sign, 1 to 6, so no key
// is 0.
cache_normal_bin :: proc(n: [3]f32) -> u32 {
	a := [3]f32{abs(n.x), abs(n.y), abs(n.z)}
	axis: u32 = a.x >= a.y && a.x >= a.z ? 0 : (a.y >= a.z ? 1 : 2)
	return 1 + axis * 2 + (n[axis] < 0 ? 1 : 0)
}

// cache_key matches cache_key in gi_cache.hlsli: a cell's level, its normal's bin and the low bits of its cell, in 32
// bits. The bin is never 0, so neither is a key.
cache_key :: proc(level, bin: u32, low: [3]u32) -> u32 {
	m := u32(1 << GI_CACHE_KEY_BITS - 1)
	return(
		level << 30 |
		bin << 27 |
		(low.x & m) << (2 * GI_CACHE_KEY_BITS) |
		(low.y & m) << GI_CACHE_KEY_BITS |
		(low.z & m) \
	)
}

// cache_check matches cache_check in gi_cache.hlsli: a hash of a cell's whole coordinates, its level and its bin, never
// 0, which tells apart the cells whose keys are alike, those GI_CACHE_REACH * 2 cells apart.
cache_check :: proc(level, bin: u32, cell: [3]i32) -> u32 {
	h := split_hash(u32(cell.z) ~ (level << 3 | bin))
	h = split_hash(u32(cell.y) ~ h)
	h = split_hash(u32(cell.x) ~ h)
	return h | 1
}

// cache_cell_of matches the lookup's in gi_cache.hlsl: the whole cell, as 32 bits on each axis, of a cell relative to the
// camera's at a level, and its key's low bits.
cache_cell_of :: proc(l: Cache_Level, c: [3]i32) -> (cell: [3]i32, low: [3]u32) {
	m := i32(1 << GI_CACHE_KEY_BITS - 1)
	for axis in 0 ..< 3 {
		cell[axis] = l.high[axis] * (1 << GI_CACHE_KEY_BITS) + l.low[axis] + c[axis]
		low[axis] = u32((l.low[axis] + c[axis]) & m)
	}
	return
}

// cache_unwrap matches cache_unwrap in gi_cache.hlsli: the cell relative to the camera's at a level that a key's low bits
// name, the nearest of those GI_CACHE_REACH * 2 cells apart.
cache_unwrap :: proc(l: Cache_Level, low: [3]u32) -> (c: [3]i32) {
	m := i32(1 << GI_CACHE_KEY_BITS - 1)
	for axis in 0 ..< 3 {
		c[axis] = ((i32(low[axis]) - l.low[axis] + GI_CACHE_REACH) & m) - GI_CACHE_REACH
	}
	return
}

// Cache_Take is how a lookup comes to its key's slot: the slot holds the key, it is empty, or no hit has used it for
// longer than GI_CACHE_EVICT_AGE.
Cache_Take :: enum {
	None,
	Found,
	Empty,
	Expired,
}

// cache_probe matches the lookup's probing in gi_cache.hlsl, for one hit alone: from the key's hash, within
// GI_CACHE_PROBE_STEPS slots, the slot that holds the key, before the first empty slot; or else the first slot on the
// way that no hit has used for long, or else that empty slot. A key leaves a slot only for another key, so no slot after
// an empty one holds it. A slot whose frame of use is 0 was just taken, and is not expired.
cache_probe :: proc(keys, used: []u32, key, frame: u32) -> (at: u32, take: Cache_Take) {
	mask := u32(len(keys) - 1)
	at = split_hash(key) & mask
	expired: Maybe(u32)
	for _ in 0 ..< GI_CACHE_PROBE_STEPS {
		if keys[at] == key {
			return at, .Found
		}
		if keys[at] == 0 {
			if e, ok := expired.?; ok {
				return e, .Expired
			}
			return at, .Empty
		}
		if expired == nil && used[at] != 0 && frame - used[at] > GI_CACHE_EVICT_AGE {
			expired = at
		}
		at = (at + 1) & mask
	}
	if e, ok := expired.?; ok {
		return e, .Expired
	}
	return 0, .None
}

// Cache_Candidate is what the refresh's scan reads of a slot.
Cache_Candidate :: struct {
	key, check, used, lit: u32,
	emissive:              bool,
}

// cache_bucket matches cache_bucket in gi_cache.hlsl: a slot's priority for the refresh. It is 0 for a slot that is no
// candidate: empty, without a surface, emissive, unused since the frame before, or lit this frame. It is GI_CACHE_NEW
// for a cell whose surface has no light yet, and otherwise the age of its light in frames, at most GI_CACHE_NEW - 1.
cache_bucket :: proc(c: Cache_Candidate, frame: u32) -> u32 {
	if c.key == 0 ||
	   c.check == 0 ||
	   c.emissive ||
	   frame - c.used > GI_CACHE_USED_AGE ||
	   c.lit == frame {
		return 0
	}
	if c.lit == 0 {
		return GI_CACHE_NEW
	}
	return min(frame - c.lit, GI_CACHE_NEW - 1)
}

// cache_threshold matches the select phase of gi_cache.hlsl: the lowest bucket that the refresh takes from, and how many
// of its cells it takes, so it takes at most budget cells, from the highest bucket down. A threshold of 0 takes every
// candidate.
cache_threshold :: proc(
	counts: [GI_CACHE_BUCKETS]u32,
	budget: u32,
) -> (
	threshold, remainder: u32,
) {
	taken: u32
	for b := GI_CACHE_NEW; b >= 1; b -= 1 {
		if taken + counts[b] >= budget {
			return u32(b), budget - taken
		}
		taken += counts[b]
	}
	return 0, budget
}

// cache_takes matches the emit phase of gi_cache.hlsl: whether the refresh takes a cell of a bucket, given the
// threshold, its remainder and how many the threshold's bucket gave so far, which it counts.
cache_takes :: proc(bucket, threshold, remainder: u32, at_threshold: ^u32) -> bool {
	if bucket == 0 || bucket < threshold {
		return false
	}
	if bucket > threshold {
		return true
	}
	at_threshold^ += 1
	return at_threshold^ <= remainder
}

// ensure_cache_storage makes a view's slots for its level's count, and the refresh's list and batch for its budget.
// New slots must be emptied, which fresh says. It is false when a buffer cannot be made.
@(private = "file")
ensure_cache_storage :: proc(r: ^Renderer, s: ^Gi_Cache_State, params: Gi_Cache_Params) -> bool {
	platform := r.platform
	if s.slots == {} || s.params != params {
		gi_cache_state_destroy(s, platform)
		s.slots = platform.gpu_create_buffer(
			{
				size = params.slots * GI_CACHE_SLOT_SIZE,
				usage = {.Storage},
				label = "gi cache slots",
			},
			nil,
		)
		s.counters = platform.gpu_create_buffer(
			{size = GI_CACHE_COUNTERS_SIZE, usage = {.Storage}, label = "gi cache counters"},
			nil,
		)
		s.list = platform.gpu_create_buffer(
			{size = params.budget * 4, usage = {.Storage}, label = "gi cache list"},
			nil,
		)
		if s.slots == {} || s.counters == {} || s.list == {} {
			gi_cache_state_destroy(s, platform)
			return false
		}
		s.params = params
		s.fresh = true
	}
	shared := &r.gi.cache
	if int(params.budget) > shared.capacity {
		for b in ([]gpu.Buffer{shared.hits, shared.surfaces, shared.rays}) {
			platform.gpu_destroy_buffer(b)
		}
		capacity := params.budget
		shared.hits = platform.gpu_create_buffer(
			{size = capacity * size_of(Hit_Record), usage = {.Storage}, label = "gi cache hits"},
			nil,
		)
		shared.surfaces = platform.gpu_create_buffer(
			{
				size = capacity * size_of(Hit_Surface),
				usage = {.Storage},
				label = "gi cache surfaces",
			},
			nil,
		)
		shared.rays = platform.gpu_create_buffer(
			{size = capacity * 16, usage = {.Storage}, label = "gi cache light"},
			nil,
		)
		shared.capacity = int(capacity)
		if shared.hits == {} || shared.surfaces == {} || shared.rays == {} {
			gi_cache_destroy_batch(shared, platform)
			return false
		}
	}
	return true
}

@(private = "file")
gi_cache_destroy_batch :: proc(c: ^Gi_Cache, platform: ^core.Platform_API) {
	for b in ([]gpu.Buffer{c.hits, c.surfaces, c.rays}) {
		platform.gpu_destroy_buffer(b)
	}
	c.hits, c.surfaces, c.rays, c.capacity = {}, {}, {}, 0
}

// begin_gi_cache places the frame's cache around the camera, after the world probes took their turn at hit shading. It
// is nil at a level without the cache, without the cache's pipeline, or when an upload or the storage cannot be made;
// then no hit reads it, and no cell is lit. New slots are emptied first.
@(private)
begin_gi_cache :: proc(f: ^Frame, level: Quality_Level) -> ^Gi_Cache_Frame {
	r := f.renderer
	platform := r.platform
	shared := &r.gi.cache
	params := GI_CACHE_PARAMS[level]
	s := &f.state.gi.cache
	// A level without the cache keeps no slots, so a level with it starts from empty ones: cells kept while the frames
	// stood still would read as fresh.
	if params.slots == 0 {
		gi_cache_state_destroy(s, platform)
		return nil
	}
	if !pipeline_ready(platform, &shared.pipeline) {
		return nil
	}
	upload, ok := platform.gpu_upload(size_of(Cache_Grid), 16)
	if !ok {
		return nil
	}
	if !ensure_cache_storage(r, s, params) {
		return nil
	}
	s.frame += 1
	g := f.graph
	c := new(Gi_Cache_Frame, platform.frame_allocator)
	c.frame, c.upload, c.fresh = f, upload, s.fresh
	c.slots = import_buffer(g, s.slots)
	c.counters = import_buffer(g, s.counters)
	c.list = import_buffer(g, s.list)
	c.hits = import_buffer(g, shared.hits)
	c.surfaces = import_buffer(g, shared.surfaces)
	c.rays = import_buffer(g, shared.rays)
	for &l, i in c.grid.levels {
		l = cache_level(f.view.position, i)
	}
	c.grid.slots = gpu.write_index(s.slots)
	c.grid.mask = params.slots - 1
	c.grid.frame = s.frame
	c.grid.near = GI_CACHE_NEAR
	c.grid.max_age = GI_CACHE_MAX_AGE
	c.grid.surface_age = GI_CACHE_SURFACE_AGE
	c.grid.evict_age = GI_CACHE_EVICT_AGE
	c.grid.used_age = GI_CACHE_USED_AGE
	c.grid.budget = params.budget
	c.grid.list = gpu.write_index(s.list)
	c.grid.counters = gpu.write_index(s.counters)
	(^Cache_Grid)(raw_data(upload.data))^ = c.grid
	on_executed(g, commit_gi_cache, c)
	if c.fresh {
		p := add_compute_pass(
			g,
			"gi cache clear",
			run_cache_pass,
			cache_step(c, .Clear),
			queue = .Compute,
		)
		write(g, p, c.slots)
		write(g, p, c.counters)
	}
	return c
}

// commit_gi_cache keeps what the frame's cache passes did: the slots are emptied.
@(private = "file")
commit_gi_cache :: proc(data: rawptr) {
	c := (^Gi_Cache_Frame)(data)
	if c.fresh {
		c.frame.state.gi.cache.fresh = false
	}
}

@(private = "file")
cache_step :: proc(c: ^Gi_Cache_Frame, phase: Cache_Phase) -> ^Cache_Step {
	return new_clone(
		Cache_Step{cache = c, phase = phase},
		c.frame.renderer.platform.frame_allocator,
	)
}

// add_cache_lookup looks a client's hits up in the cache, after the client's trace and before its hit shading: a hit
// that reads its cell gets its light in rays, a surface of its position and normal, and a mark that the binning and the
// light passes skip; a hit that asks for its cell gets the cell's slot in its batch's cache words. It adds nothing
// without the frame's cache, which inputs carries.
@(private)
add_cache_lookup :: proc(
	f: ^Frame,
	inputs: ^Hit_Light_Inputs,
	reservation: Hit_Reservation,
	batch: Hit_Batch,
	rays: Buffer,
	name: string,
) {
	c := inputs.cache
	if c == nil ||
	   batch.count == 0 ||
	   !ensure_cache_words(f.renderer.platform, reservation.scratch) {
		return
	}
	g := f.graph
	allocator := f.renderer.platform.frame_allocator
	step := cache_step(c, .Lookup)
	step.ray_count = batch.count
	step.hits, step.surfaces, step.rays, step.transmit =
		batch.hits, batch.surfaces, rays, batch.transmit
	step.cache_rays = import_buffer(g, reservation.scratch.cache)
	step.lit_valid = inputs.lit.valid
	p := add_compute_pass(
		g,
		strings.concatenate({name, " cache lookup"}, allocator),
		run_cache_pass,
		step,
		queue = .Compute,
	)
	write(g, p, batch.hits)
	write(g, p, batch.surfaces)
	write(g, p, rays)
	write(g, p, step.cache_rays)
	write(g, p, c.slots)
	if batch.transmit != 0 {
		read(g, p, batch.transmit)
	}
	if step.lit_valid {
		read(g, p, f.depth)
		read(g, p, f.normals)
	}
	read(g, p, f.scene_frame.instances)
	declare_skinned_reads(f, p)
	declare_translucency_reads(f, p)
}

// ensure_cache_words makes a batch's cache words for its capacity, 8 bytes a ray. It is false when they cannot be made.
@(private = "file")
ensure_cache_words :: proc(platform: ^core.Platform_API, s: ^Hit_Scratch) -> bool {
	if s.cache == {} {
		s.cache = platform.gpu_create_buffer(
			{size = u32(s.capacity * 8), usage = {.Storage}, label = "hit cache words"},
			nil,
		)
	}
	return s.cache != {}
}

// add_cache_capture gives each cell that a client's hit asked for that hit's shaded surface, after its hit shading.
@(private)
add_cache_capture :: proc(
	f: ^Frame,
	inputs: ^Hit_Light_Inputs,
	reservation: Hit_Reservation,
	shaded: Hit_Shaded,
	name: string,
) {
	// Without its words, the batch's lookup did not run.
	c := inputs.cache
	if c == nil || shaded.count == 0 || reservation.scratch.cache == {} {
		return
	}
	g := f.graph
	allocator := f.renderer.platform.frame_allocator
	step := cache_step(c, .Capture)
	step.ray_count = shaded.count
	step.hits, step.surfaces = shaded.hits, shaded.surfaces
	step.cache_rays = import_buffer(g, reservation.scratch.cache)
	p := add_compute_pass(
		g,
		strings.concatenate({name, " cache capture"}, allocator),
		run_cache_pass,
		step,
		queue = .Compute,
	)
	read(g, p, shaded.hits)
	read(g, p, shaded.surfaces)
	read(g, p, step.cache_rays)
	write(g, p, c.slots)
}

// add_cache_refresh lights a budget of the cache's cells again, after the world probes' update, whose hit irradiance
// their light takes: the scan counts the candidates by priority, the select finds the threshold, the emit lists the
// cells, the build gives each a hit record and a surface without a specular part, the hits' light pass lights them
// without the screen, and the store blends the light into the cells.
@(private)
add_cache_refresh :: proc(f: ^Frame, inputs: ^Hit_Light_Inputs) {
	c := inputs.cache
	if c == nil {
		return
	}
	g := f.graph
	allocator := f.renderer.platform.frame_allocator
	p := add_compute_pass(
		g,
		"gi cache scan",
		run_cache_pass,
		cache_step(c, .Scan),
		queue = .Compute,
	)
	write(g, p, c.slots)
	write(g, p, c.counters)
	p = add_compute_pass(
		g,
		"gi cache select",
		run_cache_pass,
		cache_step(c, .Select),
		queue = .Compute,
	)
	write(g, p, c.counters)
	p = add_compute_pass(
		g,
		"gi cache emit",
		run_cache_pass,
		cache_step(c, .Emit),
		queue = .Compute,
	)
	write(g, p, c.slots)
	write(g, p, c.counters)
	write(g, p, c.list)
	step := cache_step(c, .Build)
	step.ray_count = c.grid.budget
	step.hits, step.surfaces = c.hits, c.surfaces
	p = add_compute_pass(g, "gi cache build", run_cache_pass, step, queue = .Compute)
	write(g, p, c.slots)
	write(g, p, c.counters)
	write(g, p, c.list)
	write(g, p, c.hits)
	write(g, p, c.surfaces)
	// The cells are lit as diffuse hits, without the screen's light, which is toward the camera, and with choices of
	// lights that change each frame, which the cells' means gather.
	refresh := new_clone(inputs^, allocator)
	refresh.lit = {}
	refresh.cache = nil
	refresh.seed = c.grid.frame
	add_hit_light_passes(
		f,
		refresh,
		"gi cache",
		{hits = c.hits, surfaces = c.surfaces, count = c.grid.budget},
		c.rays,
	)
	step = cache_step(c, .Store)
	step.ray_count = c.grid.budget
	step.hits, step.rays = c.hits, c.rays
	p = add_compute_pass(g, "gi cache store", run_cache_pass, step, queue = .Compute)
	read(g, p, c.hits)
	read(g, p, c.rays)
	write(g, p, c.slots)
	write(g, p, c.counters)
	write(g, p, c.list)
}

// run_cache_pass dispatches a cache pass: a thread for each slot, for each of a client's rays, or for each cell of the
// budget, or one group for the select.
@(private = "file")
run_cache_pass :: proc(ctx: ^Pass_Context) {
	step := (^Cache_Step)(ctx.data)
	c := step.cache
	f := c.frame
	g := ctx.graph
	push := Cache_Push {
		phase        = u32(step.phase),
		grid         = gpu.read_index(c.upload.buffer),
		grid_offset  = c.upload.offset,
		ray_count    = step.ray_count,
		translucency = translucency_constants(f, g),
	}
	count: u32
	switch step.phase {
	case .Clear, .Scan, .Emit:
		count = c.grid.mask + 1
	case .Select:
		count = 1
	case .Lookup:
		count = step.ray_count
		push.hits = gpu.write_index(gpu_buffer(g, step.hits))
		push.surfaces = gpu.write_index(gpu_buffer(g, step.surfaces))
		push.rays = gpu.write_index(gpu_buffer(g, step.rays))
		push.cache_rays = gpu.write_index(gpu_buffer(g, step.cache_rays))
		if step.transmit != 0 {
			push.transmit = gpu.read_index(gpu_buffer(g, step.transmit))
			push.transmit_valid = 1
		}
		if step.lit_valid {
			push.depth = gpu.read_index(gpu_texture(g, f.depth))
			push.normals = gpu.read_index(gpu_texture(g, f.normals))
			push.lit_valid = 1
		}
	case .Capture:
		count = step.ray_count
		push.hits = gpu.read_index(gpu_buffer(g, step.hits))
		push.surfaces = gpu.read_index(gpu_buffer(g, step.surfaces))
		push.cache_rays = gpu.read_index(gpu_buffer(g, step.cache_rays))
	case .Build:
		count = step.ray_count
		push.hits = gpu.write_index(gpu_buffer(g, step.hits))
		push.surfaces = gpu.write_index(gpu_buffer(g, step.surfaces))
	case .Store:
		count = step.ray_count
		push.hits = gpu.read_index(gpu_buffer(g, step.hits))
		push.rays = gpu.read_index(gpu_buffer(g, step.rays))
	}
	groups := (count + GI_CACHE_GROUP - 1) / GI_CACHE_GROUP
	if groups == 0 {
		return
	}
	gpu.cmd_set_pipeline(ctx.cb, f.renderer.gi.cache.pipeline.pipeline)
	gpu.cmd_set_pass_constants(ctx.cb, f.scene_frame.view_constants[VIEW_CAMERA])
	gpu.cmd_push_constants(ctx.cb, &push)
	gpu.cmd_dispatch(ctx.cb, {groups, 1, 1})
}
