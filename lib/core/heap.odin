package core

import "base:runtime"
import "core:sync"

// MEMORY_STATS counts the host's heap and the frame memory's call sites for the editor's resource monitor (see
// docs/core/jobs-and-memory.md#measuring-memory). A release builds with -define:MEMORY_STATS=false, and pays nothing.
MEMORY_STATS :: #config(MEMORY_STATS, true)

// Heap_User is who asks the host's heap for memory.
Heap_User :: enum u8 {
	// The context's allocator: the host, the jobs and the game's code.
	Other,
	// Platform_API.heap_allocator.
	Game,
	// Platform_API.asset_allocator.
	Assets,
	// The GPU backend.
	Gpu,
	// The physics backend.
	Physics,
}

// Heap_Counts is a user's operations on the heap, and the bytes that its allocations and resizes asked for.
Heap_Counts :: struct {
	ops:   u64,
	bytes: u64,
}

// counted_heap is the process's heap, counted for the user. It is host-only: the DLL's copy of core would give a
// procedure in the DLL's image, and counters that nothing reads. Without MEMORY_STATS, it is runtime.heap_allocator().
// Each is the same heap, so memory from one frees through the other.
counted_heap :: proc(user: Heap_User) -> runtime.Allocator {
	when MEMORY_STATS {
		return {counted_heap_proc, &platform.heap[user]}
	} else {
		return runtime.heap_allocator()
	}
}

// heap_take is each user's counts since the last call.
heap_take :: proc() -> (counts: [Heap_User]Heap_Counts) {
	for &c, user in platform.heap {
		counts[user] = {sync.atomic_exchange(&c.ops, 0), sync.atomic_exchange(&c.bytes, 0)}
	}
	return
}

@(private = "file")
counted_heap_proc :: proc(
	allocator_data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	runtime.Allocator_Error,
) {
	counts := (^Heap_Counts)(allocator_data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		sync.atomic_add_explicit(&counts.ops, 1, .Relaxed)
		sync.atomic_add_explicit(&counts.bytes, u64(max(size, 0)), .Relaxed)
	case .Free:
		// A free of nil does nothing in the heap.
		if old_memory != nil {
			sync.atomic_add_explicit(&counts.ops, 1, .Relaxed)
		}
	}
	return runtime.heap_allocator_proc(nil, mode, size, alignment, old_memory, old_size, loc)
}
