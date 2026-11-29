package gpu_d3d12

import "core:log"
import win "core:sys/windows"
import "core:time"

import "cinnabar:core/gpu"
import "cinnabar:core/profile"

// The pacing of the frames' starts (see docs/gpu/presentation.md#pacing). Frames start on the vblanks of DWM's
// composition clock, which the display shows them on, at most one a vblank, and no sooner than the frame rate limit
// allows. In shared mode nothing presents, so this alone sets the rate. A standalone window presents with vsync, which
// paces it to the display, so it waits here only for a limit.

// Pacing is the frames' schedule and the timer that waits for it.
@(private)
Pacing :: struct {
	schedule:          gpu.Frame_Schedule,
	// A high-resolution timer. time.sleep has the resolution of the system tick, 15.6 ms by default, so a 16.7 ms frame
	// would sleep for two ticks.
	timer:             win.HANDLE,
	// The most frames a second, or 0 for no limit (set_frame_rate_limit).
	limit:             int,
	// The refresh rate of the display that shows most of the window, in whole hertz, or 0 when unknown (find_display).
	window_refresh_hz: u32,
	// The frame's sync interval in a window: the limit's vblanks, from 1 to 4, when it is a whole number of them, so
	// the swapchain holds each frame for them, and 1 otherwise.
	sync_interval:     u32,
}

@(private)
init_pacing :: proc() -> bool {
	dev.pacing.timer = win.CreateWaitableTimerExW(
		nil,
		nil,
		win.CREATE_WAITABLE_TIMER_HIGH_RESOLUTION,
		win.TIMER_ALL_ACCESS,
	)
	if dev.pacing.timer == nil {
		log.errorf("d3d12: CreateWaitableTimerExW failed: %d", win.GetLastError())
		return false
	}
	now := time.tick_now()
	dev.pacing.schedule = {
		last  = now,
		ideal = now,
	}
	dev.pacing.sync_interval = 1
	return true
}

@(private)
shutdown_pacing :: proc() {
	if dev.pacing.timer != nil {
		win.CloseHandle(dev.pacing.timer)
		dev.pacing.timer = nil
	}
}

// set_frame_rate_limit makes fps the most frames a second from the next frame on, or lifts the limit with 0.
set_frame_rate_limit :: proc(fps: int) {
	dev.pacing.limit = max(fps, 0)
}

// pace_window_frame paces a standalone window's frame, after the swapchain's latency wait. Vsync paces it to the
// display. A limit of a whole number of vblanks from 1 to 4 is the frame's sync interval, which makes the swapchain
// hold each frame for exactly that many: a schedule alone holds a frame until the first vblank after it is ready,
// which a few milliseconds of difference in when frames finish moves by a vblank. The vblanks are those of the
// window's display, which the sync interval counts, not DWM's, which can be another display's. Another limit waits on
// the schedule.
@(private)
pace_window_frame :: proc() {
	p := &dev.pacing
	p.sync_interval = 1
	if p.limit <= 0 {
		return
	}
	interval := time.Second / time.Duration(p.limit)
	window: gpu.Vblanks
	if p.window_refresh_hz > 0 {
		window.period = time.Second / time.Duration(p.window_refresh_hz)
	}
	if n := gpu.whole_vblanks(interval, window); n >= 1 && n <= 4 {
		p.sync_interval = u32(n)
		return
	}
	pace_frame(0)
}

// pace_frame waits for the frame's start on gpu.schedule_frame's schedule, on DWM's vblanks, or without them at least
// fallback after the last frame's start.
@(private)
pace_frame :: proc(fallback: time.Duration) {
	p := &dev.pacing
	interval: time.Duration
	if p.limit > 0 {
		interval = time.Second / time.Duration(p.limit)
	}
	now := time.tick_now()
	start: time.Tick
	start, p.schedule = gpu.schedule_frame(p.schedule, now, display_vblanks(), interval, fallback)
	if wait := time.tick_diff(now, start); wait > 0 {
		// A negative due time is relative, in 100 ns units.
		due := win.LARGE_INTEGER(-i64(wait / 100))
		if win.SetWaitableTimerEx(p.timer, &due, 0, nil, nil, nil, 0) {
			begin_wait("Frame pacing")
			win.WaitForSingleObject(p.timer, win.INFINITE)
			profile.end_zone()
		}
	}
}

// DWM's composition timing: the vblank that it composes on and the refresh period, on the QPC clock that time.tick_now
// reads.

// The start of DWM_TIMING_INFO, which dwmapi.h packs to 1 byte, padded to the size that cbSize must give.
@(private = "file")
Dwm_Timing_Info :: struct #packed {
	size:           u32,
	rate_refresh:   [2]u32,
	refresh_period: u64,
	rate_compose:   [2]u32,
	vblank:         u64,
	refresh_count:  u64,
	_:              [292 - 44]u8,
}
#assert(size_of(Dwm_Timing_Info) == 292)

foreign import dwmapi "system:Dwmapi.lib"

@(private = "file", default_calling_convention = "system")
foreign dwmapi {
	DwmGetCompositionTimingInfo :: proc(hwnd: rawptr, info: ^Dwm_Timing_Info) -> i32 ---
}

// display_vblanks is DWM's grid of vblanks, or no grid when DWM gives none or gives a period outside 1 to 50 ms. Its
// vblank can be a little ahead of now.
@(private)
display_vblanks :: proc() -> gpu.Vblanks {
	info := Dwm_Timing_Info {
		size = size_of(Dwm_Timing_Info),
	}
	if DwmGetCompositionTimingInfo(nil, &info) != 0 {
		return {}
	}
	frequency := qpc_frequency()
	period := time.Duration(qpc_to_ns(i64(info.refresh_period), frequency))
	if period < time.Millisecond || period > 50 * time.Millisecond {
		return {}
	}
	return {vblank = {_nsec = qpc_to_ns(i64(info.vblank), frequency)}, period = period}
}

@(private = "file")
qpc_frequency :: proc() -> i64 {
	@(static) frequency: i64
	if frequency == 0 {
		value: win.LARGE_INTEGER
		win.QueryPerformanceFrequency(&value)
		frequency = i64(value)
	}
	return frequency
}

// qpc_to_ns converts as time.tick_now does, so the two agree to the nanosecond.
@(private = "file")
qpc_to_ns :: proc(value, frequency: i64) -> i64 {
	return value / frequency * 1e9 + value % frequency * 1e9 / frequency
}
