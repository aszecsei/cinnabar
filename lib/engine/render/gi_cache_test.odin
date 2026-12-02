package render

import "core:math/linalg"
import "core:math/rand"
import "core:testing"

import "cinnabar:engine/ecs"

@(private = "file")
meters :: proc(x, y, z: f64) -> ecs.World_Position {
	scale :: f64(1 << ecs.POSITION_FRACTION_BITS)
	return {raw = {i64(x * scale), i64(y * scale), i64(z * scale)}}
}

@(test)
cache_keys_are_never_empty_and_hold_their_level_bin_and_cell :: proc(t: ^testing.T) {
	for level in u32(0) ..< GI_CACHE_LEVELS {
		for bin in u32(1) ..= 6 {
			for low in ([][3]u32{{0, 0, 0}, {511, 511, 511}, {1, 300, 77}}) {
				key := cache_key(level, bin, low)
				testing.expect(t, key != 0, "a key is never an empty slot's")
				testing.expect_value(t, key >> 30, level)
				testing.expect_value(t, (key >> 27) & 7, bin)
				testing.expect_value(t, key & 511, low.z)
				testing.expect_value(t, (key >> 9) & 511, low.y)
				testing.expect_value(t, (key >> 18) & 511, low.x)
			}
		}
	}
	// A normal's bin is its major axis and its sign.
	testing.expect_value(t, cache_normal_bin({0.9, 0.3, -0.3}), 1)
	testing.expect_value(t, cache_normal_bin({-0.9, 0.3, -0.3}), 2)
	testing.expect_value(t, cache_normal_bin({0.1, 1, 0}), 3)
	testing.expect_value(t, cache_normal_bin({0, 0, -1}), 6)
	// A hit's level grows with its distance, a level for each doubling past the first's reach.
	testing.expect_value(t, cache_level_of(3), 0)
	testing.expect_value(t, cache_level_of(GI_CACHE_NEAR), 0)
	testing.expect_value(t, cache_level_of(GI_CACHE_NEAR * 1.5), 1)
	testing.expect_value(t, cache_level_of(GI_CACHE_NEAR * 3), 2)
	testing.expect_value(t, cache_level_of(10_000), GI_CACHE_LEVELS - 1)
}

@(test)
a_hits_cell_is_its_cell_of_world_position_wherever_the_camera_is :: proc(t: ^testing.T) {
	// The lookup finds a point's cell from the point relative to the camera and the camera's cell relative to it, which
	// come from whole units. So far from the world's origin, and on either side of a render-origin rebase, which moves
	// neither, the cell is the point's own cell of World_Position, but where a float's rounding puts it across an edge.
	state := rand.create(739)
	context.random_generator = rand.default_random_generator(&state)
	scale :: f64(1 << ecs.POSITION_FRACTION_BITS)
	for camera in ([]ecs.World_Position{meters(0.3, 1.7, -2.2), meters(1023.9, 5, 120_000.6), meters(-50_000.25, -3, 7)}) {
		for _ in 0 ..< 2000 {
			offset := [3]f64 {
				rand.float64_range(-200, 200),
				rand.float64_range(-30, 30),
				rand.float64_range(-200, 200),
			}
			point := ecs.World_Position {
				raw = camera.raw + {i64(offset.x * scale), i64(offset.y * scale), i64(offset.z * scale)},
			}
			p := [3]f32 {
				f32(f64(point.raw.x - camera.raw.x) / scale),
				f32(f64(point.raw.y - camera.raw.y) / scale),
				f32(f64(point.raw.z - camera.raw.z) / scale),
			}
			level := cache_level_of(f32(linalg.length(offset)))
			l := cache_level(camera, level)
			c, ok := cache_place(p, l)
			if !ok {
				continue
			}
			exact := cache_cell(point, level)
			cell, low := cache_cell_of(l, c)
			near_edge := false
			size := f64(l.corner.w)
			for axis in 0 ..< 3 {
				within := f64(point.raw[axis]) / scale / size - f64(exact[axis])
				near_edge |= within < 1e-4 || within > 1 - 1e-4
			}
			if near_edge {
				continue
			}
			for axis in 0 ..< 3 {
				testing.expect_value(t, cell[axis], i32(exact[axis]))
				testing.expect_value(t, low[axis], u32(exact[axis] & 511))
			}
		}
	}
}

@(test)
a_cell_unwraps_to_itself_within_reach_and_its_check_tells_an_alias :: proc(t: ^testing.T) {
	// The refresh places a cell from its key's low bits, which name the nearest of the cells 2 * GI_CACHE_REACH apart.
	l := cache_level(meters(-731.4, 12.2, 9000.9), 1)
	for c in ([][3]i32{{0, 0, 0}, {-GI_CACHE_REACH, 17, GI_CACHE_REACH - 1}, {255, -256, -1}}) {
		cell, low := cache_cell_of(l, c)
		testing.expect_value(t, cache_unwrap(l, low), c)
		check := cache_check(1, 3, cell)
		testing.expect(t, check != 0, "a check is never a slot's without a surface")
		// The cell as far again unwraps here too, and its check is another.
		far := c + {2 * GI_CACHE_REACH, 0, 0}
		far_cell, far_low := cache_cell_of(l, far)
		testing.expect_value(t, far_low, low)
		testing.expect_value(t, cache_unwrap(l, far_low), c)
		testing.expect(t, cache_check(1, 3, far_cell) != check, "an alias's check differs")
	}
}

@(test)
the_refresh_takes_new_cells_first_then_the_oldest_within_its_budget :: proc(t: ^testing.T) {
	state := rand.create(250)
	context.random_generator = rand.default_random_generator(&state)
	frame := u32(1000)
	candidates := make([]Cache_Candidate, 5000)
	defer delete(candidates)
	for &c in candidates {
		c = {
			key   = 1 + rand.uint32() % 1000,
			check = 1 + rand.uint32() % 7,
			used  = frame - rand.uint32() % 3,
			lit   = rand.float32() < 0.1 ? 0 : frame - rand.uint32() % 50,
		}
		c.emissive = rand.float32() < 0.02
	}
	// A slot that is empty, has no surface, was last used two frames ago, was lit this frame or emits is no candidate.
	testing.expect_value(t, cache_bucket({key = 0, check = 1, used = frame, lit = 1}, frame), 0)
	testing.expect_value(t, cache_bucket({key = 1, check = 0, used = frame, lit = 1}, frame), 0)
	testing.expect_value(
		t,
		cache_bucket({key = 1, check = 1, used = frame - 2, lit = 1}, frame),
		0,
	)
	testing.expect_value(
		t,
		cache_bucket({key = 1, check = 1, used = frame, lit = frame}, frame),
		0,
	)
	testing.expect_value(
		t,
		cache_bucket({key = 1, check = 1, used = frame, lit = 1, emissive = true}, frame),
		0,
	)
	testing.expect_value(
		t,
		cache_bucket({key = 1, check = 1, used = frame - 1, lit = 0}, frame),
		GI_CACHE_NEW,
	)
	testing.expect_value(
		t,
		cache_bucket({key = 1, check = 1, used = frame, lit = frame - 3}, frame),
		3,
	)
	for budget in ([]u32{1, 37, 400, 1000, 100_000}) {
		counts: [GI_CACHE_BUCKETS]u32
		total: u32
		for c in candidates {
			if b := cache_bucket(c, frame); b != 0 {
				counts[b] += 1
				total += 1
			}
		}
		threshold, remainder := cache_threshold(counts, budget)
		at_threshold: u32
		taken: u32
		lowest_taken := u32(GI_CACHE_BUCKETS)
		highest_left: u32
		for c in candidates {
			b := cache_bucket(c, frame)
			if cache_takes(b, threshold, remainder, &at_threshold) {
				taken += 1
				lowest_taken = min(lowest_taken, b)
			} else if b != 0 {
				highest_left = max(highest_left, b)
			}
		}
		testing.expect_value(t, taken, min(budget, total))
		// Every cell taken is at least as new or as old as every cell left.
		testing.expectf(
			t,
			highest_left <= lowest_taken,
			"budget %d: left a cell of priority %d, took one of %d",
			budget,
			highest_left,
			lowest_taken,
		)
	}
}

@(test)
a_lookup_finds_its_key_past_an_expired_slot_and_takes_an_expired_slot_before_an_empty_one :: proc(
	t: ^testing.T,
) {
	SLOTS :: 64
	keys, used: [SLOTS]u32
	frame := u32(1000)
	old := frame - GI_CACHE_EVICT_AGE - 1
	// Four keys whose probing starts at the same slot.
	start := split_hash(cache_key(0, 1, {})) & (SLOTS - 1)
	alike: [4]u32
	n := 0
	for low := u32(0); n < len(alike); low += 1 {
		key := cache_key(0, 1, {0, 0, low})
		if split_hash(key) & (SLOTS - 1) == start {
			alike[n] = key
			n += 1
		}
	}
	a, b, c, d := alike[0], alike[1], alike[2], alike[3]
	at, take := cache_probe(keys[:], used[:], a, frame)
	testing.expect_value(t, take, Cache_Take.Empty)
	testing.expect_value(t, at, start)
	// A at the start, unused for longer than the eviction's age, and B after it, in use.
	next := (start + 1) & (SLOTS - 1)
	keys[start], used[start] = a, old
	keys[next], used[next] = b, frame - 1
	// B's lookup finds B, and does not take A's slot for a second B.
	at, take = cache_probe(keys[:], used[:], b, frame)
	testing.expect_value(t, take, Cache_Take.Found)
	testing.expect_value(t, at, next)
	// A's lookup finds A, however old.
	at, take = cache_probe(keys[:], used[:], a, frame)
	testing.expect_value(t, take, Cache_Take.Found)
	testing.expect_value(t, at, start)
	// C's lookup takes A's slot, the first expired one, before the empty one after B.
	at, take = cache_probe(keys[:], used[:], c, frame)
	testing.expect_value(t, take, Cache_Take.Expired)
	testing.expect_value(t, at, start)
	// A slot that a key just took, whose frame of use is not stored yet, is not expired: D takes the empty one.
	used[start] = 0
	at, take = cache_probe(keys[:], used[:], d, frame)
	testing.expect_value(t, take, Cache_Take.Empty)
	testing.expect_value(t, at, (start + 2) & (SLOTS - 1))
	// A full run of slots in use has no slot for D.
	for i in u32(0) ..< GI_CACHE_PROBE_STEPS {
		s := (start + i) & (SLOTS - 1)
		keys[s], used[s] = cache_key(1, 1, {0, 0, i}), frame
	}
	at, take = cache_probe(keys[:], used[:], d, frame)
	testing.expect_value(t, take, Cache_Take.None)
}
