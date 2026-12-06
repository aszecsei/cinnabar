package core

import "core:mem"
import "core:mem/virtual"

// Retired memory faults (see docs/core/jobs-and-memory.md#retired-memory). Frame memory is freed whole, so a pointer
// kept past its frame reads zeros, and then another frame's data, with no error. With RETIRED_MEMORY_FAULTS, the memory
// of the frames before the last two is no-access, so such a pointer faults where it is used.

// RETIRED_MEMORY_FAULTS makes retired frame memory fault. It is off by default. CINNABAR_RETIRED_MEMORY=true
// turns it on for the development builds.
RETIRED_MEMORY_FAULTS :: #config(RETIRED_MEMORY_FAULTS, false)

// The frame arenas that begin_frame cycles through: frame N uses arena N mod FRAME_ARENAS. Frames N and N-1 stay
// readable. With RETIRED_MEMORY_FAULTS, a pointer 2 to FRAME_ARENAS-1 frames stale faults.
FRAME_ARENAS :: 8 when RETIRED_MEMORY_FAULTS else 2

// frame_arena_reuse frees the frame arena at index for the frame that starts. With RETIRED_MEMORY_FAULTS, it first makes
// the arena of two frames ago fault, and this one readable and writable again.
@(private)
frame_arena_reuse :: proc(arenas: ^[FRAME_ARENAS]virtual.Arena, index: int) {
	when RETIRED_MEMORY_FAULTS {
		arena_retire(&arenas[(index + FRAME_ARENAS - 2) % FRAME_ARENAS])
		arena_revive(&arenas[index])
	}
	virtual.arena_free_all(&arenas[index])
}

// arena_pages is a static arena's committed pages: the first, which holds the block's header and the start of its
// data, and the rest. Odin puts the header at the start of the arena's reservation.
@(private)
arena_pages :: proc(arena: ^virtual.Arena) -> (first, rest: []byte) {
	block := arena.curr_block
	if block == nil {
		return
	}
	page := uintptr(mem.PAGE_SIZE)
	start := uintptr(block)
	assert(start % page == 0, "core: a static arena's header is not at the start of its reservation")
	end := mem.align_forward_uintptr(uintptr(block.base) + uintptr(block.committed), page)
	first = ([^]byte)(block)[:page]
	if end > start + page {
		rest = ([^]byte)(rawptr(start + page))[:end - start - page]
	}
	return
}

// arena_retire makes a static arena's pages fault: the first read-only, because memory_stats and arena_destroy read the
// header in it, and the rest no-access.
@(private)
arena_retire :: proc(arena: ^virtual.Arena) {
	first, rest := arena_pages(arena)
	if len(rest) > 0 {
		ok := virtual.protect(raw_data(rest), uint(len(rest)), virtual.Protect_No_Access)
		ensure(ok, "core: cannot make a retired arena's pages no-access")
	}
	if len(first) > 0 {
		ok := virtual.protect(raw_data(first), uint(len(first)), {.Read})
		ensure(ok, "core: cannot make a retired arena's first page read-only")
	}
}

// arena_revive makes a static arena's committed pages readable and writable again.
@(private)
arena_revive :: proc(arena: ^virtual.Arena) {
	first, rest := arena_pages(arena)
	if len(first) > 0 {
		ok := virtual.protect(raw_data(first), uint(len(first) + len(rest)), {.Read, .Write})
		ensure(ok, "core: cannot make an arena's pages writable again")
	}
}
