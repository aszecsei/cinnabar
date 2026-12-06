package core

import "core:mem"
import "core:testing"

// A user's allocation, resize and free each count once, a free of nil does not, the bytes count what the allocation
// and the resize asked for, and a take starts the next interval at 0.
@(test)
the_heap_counts_each_users_operations :: proc(t: ^testing.T) {
	when !MEMORY_STATS {
		return
	}
	heap_take()
	physics := counted_heap(.Physics)
	data, err := mem.alloc_bytes(100, allocator = physics)
	testing.expect_value(t, err, nil)
	data, err = mem.resize_bytes(data, 300, allocator = physics)
	testing.expect_value(t, err, nil)
	mem.free_bytes(data, physics)
	// mem.free skips nil before the allocator sees it, so call the procedure.
	_, err = physics.procedure(physics.data, .Free, 0, 0, nil, 0)
	testing.expect_value(t, err, nil)
	counts := heap_take()
	testing.expect_value(t, counts[.Physics], Heap_Counts{ops = 3, bytes = 400})
	testing.expect_value(t, counts[.Gpu], Heap_Counts{})
	testing.expect_value(t, heap_take()[.Physics], Heap_Counts{})
}
