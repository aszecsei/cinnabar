package core

import win "core:sys/windows"
import "core:testing"
// Only the tests with RETIRED_MEMORY_FAULTS use them.
@(require) import "core:mem"
@(require) import "core:mem/virtual"

// A pointer into frame memory faults from two frames after its frame on, at every page but the first, which holds the
// arena's header and is read-only. The last frame's memory stays readable. When the arena's turn comes again, the
// memory is readable and zero.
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

		for frame in 5 ..= FRAME_ARENAS + 1 {
			frame_arena_reuse(&arenas, frame % FRAME_ARENAS)
		}
		testing.expect_value(t, stale^, 0)
	}
}

// page_of is what Windows says of the page that holds p.
@(private = "file")
page_of :: proc(p: rawptr) -> (info: win.MEMORY_BASIC_INFORMATION) {
	win.VirtualQuery(p, &info, size_of(info))
	return
}
