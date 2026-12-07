package gpu

import "core:math/rand"
import "core:testing"

// An allocation that does not fit before the end starts again at 0 and counts the skipped tail, and the ring refuses
// what would overlap a frame in flight until that frame's fence passes.
@(test)
fence_ring_wraps_and_waits_for_fences :: proc(t: ^testing.T) {
	r := Fence_Ring {
		capacity = 4096,
	}
	a, a_ok := ring_alloc(&r, 3000, 512)
	testing.expect(t, ring_end_frame(&r, 1))
	b, b_ok := ring_alloc(&r, 600, 512)
	testing.expect(t, ring_end_frame(&r, 2))
	testing.expect(t, a_ok && b_ok)
	testing.expect_value(t, a, 0)
	testing.expect_value(t, b, 3072)

	_, ok := ring_alloc(&r, 1000, 512)
	testing.expect(t, !ok)
	ring_retire(&r, 1)
	// The 424 bytes after b are too short, so c wraps to the start that a gave back.
	c: u64
	c, ok = ring_alloc(&r, 1000, 512)
	testing.expect(t, ok)
	testing.expect_value(t, c, 0)
	// d would reach into b, whose fence has not passed.
	_, ok = ring_alloc(&r, 2500, 512)
	testing.expect(t, !ok)
	ring_retire(&r, 2)
	d: u64
	d, ok = ring_alloc(&r, 2500, 512)
	testing.expect(t, ok)
	testing.expect_value(t, d, 1024)
}

// An empty allocation, and one larger than the ring, even one whose sums would overflow, are refused.
@(test)
fence_ring_refuses_empty_and_oversized :: proc(t: ^testing.T) {
	r := Fence_Ring {
		capacity = 4096,
	}
	_, ok := ring_alloc(&r, 0, 1)
	testing.expect(t, !ok)
	_, ok = ring_alloc(&r, 4097, 1)
	testing.expect(t, !ok)
	_, ok = ring_alloc(&r, max(u64), 1)
	testing.expect(t, !ok)
	testing.expect_value(t, r.used, 0)

	// A full ring, whose head is at its end, refuses an empty allocation there, and a size whose sum with the head
	// overflows.
	_, ok = ring_alloc(&r, 4096, 1)
	testing.expect(t, ok)
	_, ok = ring_alloc(&r, 0, 1)
	testing.expect(t, !ok)
	_, ok = ring_alloc(&r, max(u64) - 4095, 1)
	testing.expect(t, !ok)
	testing.expect_value(t, r.used, 4096)
}

@(private = "file")
Live_Allocation :: struct {
	offset: u64,
	size:   u64,
	// The fence that covers it, or 0 while its frame is open.
	fence:  u64,
}

// Random allocations, frame ends and retirements never hand out bytes that a frame in flight holds, and a ring whose
// frames have all passed takes any allocation that fits its capacity.
@(test)
fence_ring_survives_random_use :: proc(t: ^testing.T) {
	r := Fence_Ring {
		capacity = 1 << 20,
	}
	live := make([dynamic]Live_Allocation)
	defer delete(live)
	state := rand.create(763)
	context.random_generator = rand.default_random_generator(&state)
	ended, completed: u64
	for _ in 0 ..< 20000 {
		switch rand.int_max(8) {
		case 0:
			if ring_end_frame(&r, ended + 1) {
				ended += 1
				for &l in live {
					if l.fence == 0 {
						l.fence = ended
					}
				}
			}
		case 1:
			completed += u64(rand.int_max(int(ended - completed) + 1))
			ring_retire(&r, completed)
			for i := 0; i < len(live); {
				if live[i].fence != 0 && live[i].fence <= completed {
					unordered_remove(&live, i)
				} else {
					i += 1
				}
			}
		case:
			size := u64(rand.int_max(64 << 10) + 1)
			align := u64(1) << uint(rand.int_max(10))
			empty := r.used == 0
			offset, ok := ring_alloc(&r, size, align)
			testing.expect(t, ok || !empty, "an empty ring refused an allocation")
			if !ok {
				continue
			}
			testing.expect_value(t, offset % align, 0)
			testing.expect(t, offset + size <= r.capacity, "an allocation passes the end")
			for l in live {
				testing.expect(
					t,
					offset + size <= l.offset || l.offset + l.size <= offset,
					"an allocation overlaps one in flight",
				)
			}
			append(&live, Live_Allocation{offset, size, 0})
		}
	}

	// When every frame has passed, the counts are back to an empty ring's.
	ring_retire(&r, ended)
	testing.expect(t, ring_end_frame(&r, ended + 1))
	ring_retire(&r, ended + 1)
	testing.expect_value(t, r.used, 0)
	testing.expect_value(t, r.open, 0)
	testing.expect_value(t, r.head, 0)
	testing.expect_value(t, r.count, 0)
}
