package core

import "core:log"
import "core:mem"
import "core:mem/virtual"

// Retired memory faults (see docs/core/jobs-and-memory.md#retired-memory). Frame and Level memory are freed whole, so a
// pointer kept past its arena's lifetime reads zeros, and then another frame's or level's data, with no error. With
// RETIRED_MEMORY_FAULTS, the memory of the frames before the last two is no-access, and a retired Level arena keeps its
// addresses with no pages, so such a pointer faults where it is used.

// RETIRED_MEMORY_FAULTS makes retired frame and level memory fault. It is off by default. CINNABAR_RETIRED_MEMORY=true
// turns it on for the development builds.
RETIRED_MEMORY_FAULTS :: #config(RETIRED_MEMORY_FAULTS, false)

// The frame arenas that begin_frame cycles through: frame N uses arena N mod FRAME_ARENAS. Frames N and N-1 stay
// readable. With RETIRED_MEMORY_FAULTS, a pointer 2 to FRAME_ARENAS-1 frames stale faults.
FRAME_ARENAS :: 8 when RETIRED_MEMORY_FAULTS else 2

// The retired Level arenas whose addresses stay taken, so that no later reservation makes a stale pointer valid again.
RETIRED_LEVELS :: 8

// Retired_Levels is the Level arenas that level_retire retired, with no pages committed. next is the slot that the next
// retirement takes, and releases first.
@(private)
Retired_Levels :: struct {
	ranges:      [RETIRED_LEVELS][]byte,
	// The level generation that each range held.
	generations: [RETIRED_LEVELS]u64,
	next:        int,
}

// Retired_Fault is the retired memory that an address is in: the frame that used it and how many frames ago, or the
// level generation that held it and how many unloads ago.
@(private)
Retired_Fault :: union {
	Retired_Frame,
	Retired_Level,
}

@(private)
Retired_Frame :: struct {
	frame, age: u64,
}

@(private)
Retired_Level :: struct {
	generation, unloads: u64,
}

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
	assert(
		start % page == 0,
		"core: a static arena's header is not at the start of its reservation",
	)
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

// level_retire replaces the Level arena with a new one, and keeps the old one's addresses with no pages, so a pointer
// into it faults. generation is the level generation that the old arena held. When RETIRED_LEVELS are kept, it releases
// the oldest. When it cannot reserve a new arena, it frees the old one, which the level uses again.
@(private)
level_retire :: proc(levels: ^Retired_Levels, level: ^virtual.Arena, generation: u64) {
	fresh: virtual.Arena
	if err := virtual.arena_init_static(&fresh, LEVEL_RESERVE); err != nil {
		log.errorf(
			"core: cannot reserve a new Level arena, so the old one is freed and used again: %v",
			err,
		)
		virtual.arena_free_all(level)
		return
	}
	// The reservation, from the header, which the decommit takes away.
	block := level.curr_block
	size := uintptr(block.base) - uintptr(block) + uintptr(block.reserved)
	reservation := ([^]byte)(block)[:size]
	first, rest := arena_pages(level)
	virtual.decommit(raw_data(first), uint(len(first) + len(rest)))
	slot := &levels.ranges[levels.next]
	if len(slot^) > 0 {
		virtual.release(raw_data(slot^), uint(len(slot^)))
	}
	slot^ = reservation
	levels.generations[levels.next] = generation
	levels.next = (levels.next + 1) % RETIRED_LEVELS
	level^ = fresh
}

// retired_levels_release releases the retired Level arenas' addresses.
@(private)
retired_levels_release :: proc(levels: ^Retired_Levels) {
	for r in levels.ranges {
		if len(r) > 0 {
			virtual.release(raw_data(r), uint(len(r)))
		}
	}
	levels^ = {}
}

// retired_fault is the retired memory that address is in, or nil. At frame_index, a frame arena is retired when its
// frame is 2 frames old or more. level_generation is the level generation now.
@(private)
retired_fault :: proc(
	frames: ^[FRAME_ARENAS]virtual.Arena,
	frame_index: u64,
	levels: ^Retired_Levels,
	level_generation: u64,
	address: uintptr,
) -> Retired_Fault {
	for &arena, i in frames {
		block := arena.curr_block
		if block == nil ||
		   address < uintptr(block) ||
		   address >= uintptr(block.base) + uintptr(block.reserved) {
			continue
		}
		age := (frame_index + FRAME_ARENAS - u64(i)) % FRAME_ARENAS
		// An arena that no frame used yet holds no pointer's memory.
		if age < 2 || age > frame_index {
			return nil
		}
		return Retired_Frame{frame = frame_index - age, age = age}
	}
	for r, i in levels.ranges {
		start := uintptr(raw_data(r))
		if len(r) > 0 && address >= start && address < start + uintptr(len(r)) {
			return Retired_Level {
				generation = levels.generations[i],
				unloads = level_generation - levels.generations[i],
			}
		}
	}
	return nil
}
