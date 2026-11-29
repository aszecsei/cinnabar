package gpu

import "core:time"

// Vblanks is a display's grid of vblanks: one of them, and the refresh period. A zero period is no grid.
Vblanks :: struct {
	vblank: time.Tick,
	period: time.Duration,
}

// Frame_Schedule is when frames start (see docs/gpu/presentation.md#pacing): when the last one started, and when it
// would have started on a schedule of the limit's interval, which keeps the limit's rate exact when the frames start
// on vblanks that it does not divide.
Frame_Schedule :: struct {
	last:  time.Tick,
	ideal: time.Tick,
}

// schedule_frame is when the next frame starts, and the schedule once it has: start can be before now, and then the
// frame starts at once.
//
// On a grid of vblanks, frames start on vblanks, at most one a vblank. With a limit's interval, a frame starts on the
// first vblank from a quarter period before its time on the schedule. When the interval is a whole number of vblanks,
// to an eighth of a period, the schedule takes that vblank as its time, so a limit such as 60 on 240 Hz holds each
// frame for the same vblanks and never drifts across them; otherwise the schedule keeps the interval exactly, so a
// limit such as 60 on 144 Hz holds frames for two or three vblanks and averages the limit. Without a grid, frames start the interval apart, and
// at least fallback apart. A frame that starts late keeps the schedule, so the next one starts on time, but one that
// is a whole step behind starts a new schedule instead of rushing to catch up.
schedule_frame :: proc(
	s: Frame_Schedule,
	now: time.Tick,
	grid: Vblanks,
	interval, fallback: time.Duration,
) -> (
	start: time.Tick,
	next: Frame_Schedule,
) {
	step := interval if grid.period > 0 else max(interval, fallback)
	target := time.tick_add(s.ideal, step)
	start = target
	ideal := target
	if grid.period > 0 {
		start = next_vblank(grid, time.tick_add(target, -grid.period / 4))
		if earliest := next_vblank(grid, time.tick_add(s.last, grid.period / 2));
		   time.tick_diff(start, earliest) > 0 {
			start = earliest
		}
		// A step of whole vblanks follows the display's vblanks, not the clock: frames hold for the same vblanks, and
		// the schedule does not drift across them.
		if step == 0 || whole_vblanks(step, grid) > 0 {
			ideal = start
		}
	}
	actual := start
	if time.tick_diff(start, now) > 0 {
		actual = now
	}
	if time.tick_diff(ideal, actual) >= max(step, grid.period) {
		ideal = actual
	}
	return start, {last = actual, ideal = ideal}
}

// whole_vblanks is how many vblanks of a grid an interval is, when it is a whole number of them to an eighth of a
// period, and otherwise 0.
whole_vblanks :: proc(interval: time.Duration, grid: Vblanks) -> int {
	if grid.period <= 0 || interval <= 0 {
		return 0
	}
	vblanks := (interval + grid.period / 2) / grid.period
	if vblanks < 1 || abs(interval - vblanks * grid.period) >= grid.period / 8 {
		return 0
	}
	return int(vblanks)
}

// next_vblank is the first vblank of a grid at or after t.
next_vblank :: proc(grid: Vblanks, t: time.Tick) -> time.Tick {
	ahead := time.tick_diff(grid.vblank, t)
	// Integer division rounds towards zero, which is the ceiling for a negative ahead.
	periods := ahead / grid.period
	if periods * grid.period < ahead {
		periods += 1
	}
	return time.tick_add(grid.vblank, periods * grid.period)
}
