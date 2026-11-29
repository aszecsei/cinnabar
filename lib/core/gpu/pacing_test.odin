package gpu

import "core:testing"
import "core:time"

@(private = "file")
at :: proc(ms: f64) -> time.Tick {
	return {_nsec = i64(ms * f64(time.Millisecond))}
}

// A display's grid, at a rate as displays report it, a little off the nominal one, so that a schedule that does not
// lock to the vblanks drifts across them. Its known vblank is ahead of the frames, as DWM's can be.
@(private = "file")
grid_of :: proc(hz: f64) -> Vblanks {
	return {vblank = at(10_000.3), period = time.Duration(f64(time.Second) / hz)}
}

// run_frames starts frames on a schedule, each taking work after its start, and gives the vblanks between their
// starts. A frame whose start has passed starts at once.
@(private = "file")
run_frames :: proc(
	grid: Vblanks,
	interval, fallback: time.Duration,
	work: []time.Duration,
	allocator := context.temp_allocator,
) -> []f64 {
	s := Frame_Schedule {
		last  = at(0),
		ideal = at(0),
	}
	now := at(0)
	prev_begin: time.Tick
	gaps := make([]f64, len(work), allocator)
	for w, i in work {
		start: time.Tick
		start, s = schedule_frame(s, now, grid, interval, fallback)
		begin := start if time.tick_diff(now, start) > 0 else now
		if i > 0 {
			gaps[i] = f64(time.tick_diff(prev_begin, begin)) / f64(max(grid.period, 1))
		}
		prev_begin = begin
		now = time.tick_add(begin, w)
	}
	return gaps[1:]
}

@(private = "file")
same_work :: proc(n: int, w: time.Duration) -> []time.Duration {
	work := make([]time.Duration, n, context.temp_allocator)
	for &x in work {
		x = w
	}
	return work
}

@(private = "file")
vblanks_between :: proc(gaps: []f64) -> map[int]int {
	counts := make(map[int]int, context.temp_allocator)
	for g in gaps {
		counts[int(g + 0.5)] += 1
	}
	return counts
}

@(test)
next_vblank_is_on_the_grid_at_or_after_the_time :: proc(t: ^testing.T) {
	grid := Vblanks {
		vblank = at(1000),
		period = 4 * time.Millisecond,
	}
	testing.expect_value(t, next_vblank(grid, at(12)), at(12))
	testing.expect_value(t, next_vblank(grid, at(12.5)), at(16))
	testing.expect_value(t, next_vblank(grid, at(1003)), at(1004))
	testing.expect_value(t, next_vblank(grid, at(-2)), at(0))
}

@(test)
whole_vblanks_are_a_limits_vblanks_to_an_eighth_of_a_period :: proc(t: ^testing.T) {
	testing.expect_value(t, whole_vblanks(time.Second / 60, grid_of(239.96)), 4)
	testing.expect_value(t, whole_vblanks(time.Second / 60, grid_of(240.04)), 4)
	testing.expect_value(t, whole_vblanks(time.Second / 120, grid_of(239.96)), 2)
	testing.expect_value(t, whole_vblanks(time.Second / 30, grid_of(120)), 4)
	testing.expect_value(t, whole_vblanks(time.Second / 60, grid_of(59.94)), 1)
	// 60 on 144 Hz is 2.4 vblanks, and 60 on 165 Hz 2.75.
	testing.expect_value(t, whole_vblanks(time.Second / 60, grid_of(143.98)), 0)
	testing.expect_value(t, whole_vblanks(time.Second / 60, grid_of(165)), 0)
	// No limit, no grid, and a limit above the display's rate.
	testing.expect_value(t, whole_vblanks(0, grid_of(240)), 0)
	testing.expect_value(t, whole_vblanks(time.Second / 60, {}), 0)
	testing.expect_value(t, whole_vblanks(time.Second / 500, grid_of(240)), 0)
}

@(test)
without_a_limit_frames_start_on_every_vblank_that_they_fit :: proc(t: ^testing.T) {
	// 3 ms frames on 240 Hz: every vblank.
	counts := vblanks_between(
		run_frames(grid_of(239.96), 0, 0, same_work(240, 3 * time.Millisecond)),
	)
	testing.expect_value(t, counts[1], 239)
	// 5 ms frames miss each vblank and start at once, never two in one vblank.
	gaps := run_frames(grid_of(239.96), 0, 0, same_work(240, 5 * time.Millisecond))
	for g in gaps {
		testing.expectf(t, g >= 1, "a gap of %v vblanks", g)
	}
}

@(test)
a_limit_that_whole_vblanks_give_holds_each_frame_for_them :: proc(t: ^testing.T) {
	// A display a little slower than 240 Hz, and one a little faster, whose whole vblanks end just after and just
	// before the limit's interval: 4 vblanks of 239.96 Hz are 2.8 us longer than a 60th of a second.
	for hz in ([]f64{239.96, 240.04}) do for limit in ([]struct {
			fps, vblanks: int,
		}{{60, 4}, {120, 2}, {30, 8}, {80, 3}}) {
		// Frames of different lengths, late in their vblank but within the limit's interval, for long enough that a
		// schedule that does not lock to the vblanks drifts across one.
		work := same_work(6000, 2 * time.Millisecond)
		for &w, i in work {
			if i % 7 == 3 {
				w = time.Second / time.Duration(limit.fps) - 2 * time.Millisecond
			}
		}
		gaps := run_frames(grid_of(hz), time.Second / time.Duration(limit.fps), 0, work)
		// The schedule starts off the grid, and locks to it within the first two frames.
		counts := vblanks_between(gaps[2:])
		testing.expectf(t, counts[limit.vblanks] == len(gaps) - 2, "%d fps on %v Hz: %v", limit.fps, hz, counts)
	}
}

@(test)
a_frame_that_starts_late_keeps_the_cadence :: proc(t: ^testing.T) {
	// At 60 on 240 Hz, a frame that overruns its 16.7 ms by 1.9 ms starts the next one late, and the one after that
	// starts on its vblank, 8 vblanks after the long frame's start, so the frames after it keep their vblanks.
	work := same_work(40, 2 * time.Millisecond)
	work[10] = 18_600 * time.Microsecond
	gaps := run_frames(grid_of(239.96), time.Second / 60, 0, work)
	counts := vblanks_between(gaps)
	testing.expect_value(t, counts[4], 39)
	testing.expectf(t, abs(gaps[10] + gaps[11] - 8) < 1e-6, "%v + %v vblanks", gaps[10], gaps[11])
}

@(test)
a_stall_starts_a_new_schedule :: proc(t: ^testing.T) {
	// A 100 ms stall: the frames after it do not rush to catch up.
	work := same_work(40, 2 * time.Millisecond)
	work[10] = 100 * time.Millisecond
	gaps := run_frames(grid_of(239.96), time.Second / 60, 0, work)
	for g, i in gaps {
		if i != 10 {
			testing.expectf(t, int(g + 0.5) == 4, "gap %d is %v vblanks", i, g)
		}
	}
}

@(test)
a_limit_that_whole_vblanks_do_not_give_averages_the_limit :: proc(t: ^testing.T) {
	// 60 on 144 Hz: two or three vblanks, and 60 frames a second over ten seconds.
	grid := grid_of(143.98)
	gaps := run_frames(grid, time.Second / 60, 0, same_work(601, 2 * time.Millisecond))
	total: f64
	for g in gaps {
		n := int(g + 0.5)
		testing.expectf(t, n == 2 || n == 3, "a gap of %v vblanks", g)
		total += g
	}
	// 600 frames in 10 s, to a vblank.
	seconds := total * f64(grid.period) / f64(time.Second)
	testing.expectf(t, abs(seconds - 10) * 143.98 <= 1, "600 frames took %v s", seconds)
}

@(test)
without_a_grid_frames_start_the_interval_apart :: proc(t: ^testing.T) {
	sixty := time.Second / 60
	s := Frame_Schedule {
		last  = at(100),
		ideal = at(100),
	}
	start, _ := schedule_frame(s, at(102), {}, sixty, 0)
	testing.expect_value(t, start, time.tick_add(at(100), sixty))
	// The fallback is the least time between frames: shared mode's 60 Hz without a limit.
	start, _ = schedule_frame(s, at(102), {}, 0, sixty)
	testing.expect_value(t, start, time.tick_add(at(100), sixty))
	start, _ = schedule_frame(s, at(102), {}, time.Second / 30, sixty)
	testing.expect_value(t, start, time.tick_add(at(100), time.Second / 30))
}
