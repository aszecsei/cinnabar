package core

import win "core:sys/windows"
import "core:testing"
// Only the tests with RETIRED_MEMORY_FAULTS use them.
@(require) import "core:mem"
@(require) import "core:mem/virtual"

// A pointer into frame memory faults from two frames after its frame on, at every page but the first, which holds the
// arena's header and is read-only. The last frame's memory stays readable. A fault says which frame the memory was, and
// how long ago. When the arena's turn comes again, the memory is readable and zero.
@(test)
retired_frame_memory_faults_from_two_frames_on :: proc(t: ^testing.T) {
	when RETIRED_MEMORY_FAULTS {
		arenas: [FRAME_ARENAS]virtual.Arena
		for &a in arenas {
			_ = virtual.arena_init_static(&a, 4 * mem.Megabyte)
		}
		defer for &a in arenas {
			virtual.arena_destroy(&a)
		}

		frame_arena_reuse(&arenas, 1)
		data := make([]byte, 2 * mem.PAGE_SIZE, virtual.arena_allocator(&arenas[1]))
		stale := &data[len(data) - 1]
		stale^ = 7
		for frame in 2 ..= 4 {
			frame_arena_reuse(&arenas, frame % FRAME_ARENAS)
		}
		testing.expect_value(t, page_of(stale).Protect, win.PAGE_NOACCESS)
		testing.expect_value(t, page_of(arenas[1].curr_block).Protect, win.PAGE_READONLY)
		testing.expect_value(t, page_of(arenas[3].curr_block.base).Protect, win.PAGE_READWRITE)
		levels: Retired_Levels
		fault, is_frame := retired_fault(&arenas, 4, &levels, 0, uintptr(stale)).(Retired_Frame)
		testing.expect(t, is_frame)
		testing.expect_value(t, fault, Retired_Frame{frame = 1, age = 3})
		last := retired_fault(&arenas, 4, &levels, 0, uintptr(arenas[3].curr_block.base))
		testing.expect(t, last == nil, "the last frame's memory is not retired")

		for frame in 5 ..= FRAME_ARENAS + 1 {
			frame_arena_reuse(&arenas, frame % FRAME_ARENAS)
		}
		testing.expect_value(t, stale^, 0)
	}
}

// level_retire leaves the old Level arena with no pages, its header included, and the level goes on in a new arena. A
// fault says which generation the memory held. The retired arenas' addresses stay taken until RETIRED_LEVELS later
// retirements.
@(test)
a_retired_level_arena_has_no_pages :: proc(t: ^testing.T) {
	when RETIRED_MEMORY_FAULTS {
		levels: Retired_Levels
		defer retired_levels_release(&levels)
		level: virtual.Arena
		_ = virtual.arena_init_static(&level, 4 * mem.Megabyte)
		defer virtual.arena_destroy(&level)

		old := make([]int, 1000, virtual.arena_allocator(&level))
		header := level.curr_block
		level_retire(&levels, &level, 5)
		testing.expect_value(t, page_of(raw_data(old)).State, win.MEM_RESERVE)
		testing.expect_value(t, page_of(header).State, win.MEM_RESERVE)
		testing.expect_value(t, rawptr(raw_data(levels.ranges[0])), rawptr(header))
		frames: [FRAME_ARENAS]virtual.Arena
		fault, is_level := retired_fault(
			&frames,
			0,
			&levels,
			6,
			uintptr(raw_data(old)),
		).(Retired_Level)
		testing.expect(t, is_level)
		testing.expect_value(t, fault, Retired_Level{generation = 5, unloads = 1})

		fresh := make([]int, 1000, virtual.arena_allocator(&level))
		fresh[len(fresh) - 1] = 1
		testing.expect(t, uintptr(raw_data(fresh)) != uintptr(raw_data(old)))

		for generation in 6 ..< 6 + RETIRED_LEVELS {
			level_retire(&levels, &level, u64(generation))
		}
		for r in levels.ranges {
			testing.expect(
				t,
				raw_data(r) != rawptr(header),
				"the oldest retired arena is released",
			)
		}
	}
}

// page_of is what Windows says of the page that holds p.
@(private = "file")
page_of :: proc(p: rawptr) -> (info: win.MEMORY_BASIC_INFORMATION) {
	win.VirtualQuery(p, &info, size_of(info))
	return
}
