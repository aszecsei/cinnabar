package gpu

// MAX_RING_FRAMES is the most frames that a Fence_Ring holds in flight.
MAX_RING_FRAMES :: 8

// Ring_Frame is a closed frame of a Fence_Ring: its bytes, and the fence value that its work signals.
Ring_Frame :: struct {
	fence: u64,
	size:  u64,
}

// Fence_Ring hands out offsets in one region, such as a backend's mapped staging buffer, for work that the GPU finishes
// later (see docs/gpu/queues-streaming-readback.md#streaming). A frame is the allocations that one fence value covers,
// such as a copy batch. A free does nothing: a frame's bytes come back when its fence has passed. The ring does not
// lock: its owner guards it.
Fence_Ring :: struct {
	capacity: u64,
	// Where the next allocation starts.
	head:     u64,
	// The bytes of every frame that is not retired, with the open frame's.
	used:     u64,
	// The bytes of the open frame.
	open:     u64,
	frames:   [MAX_RING_FRAMES]Ring_Frame,
	first:    int,
	count:    int,
}

// ring_alloc returns the offset of size bytes aligned to align, a power of two, or false when size is 0 or the ring has
// no room.
ring_alloc :: proc(r: ^Fence_Ring, size, align: u64) -> (offset: u64, ok: bool) {
	assert(align > 0 && align & (align - 1) == 0, "gpu: a ring's alignment is a power of two")
	if size == 0 || size > r.capacity {
		return 0, false
	}
	// The comparisons subtract instead of adding, so a large size cannot overflow them.
	pos := (r.head + align - 1) &~ (align - 1)
	need: u64
	if pos <= r.capacity - size {
		need = pos - r.head + size
	} else {
		// The tail is too short. Start again at 0, and count the skipped tail as this frame's.
		pos = 0
		need = r.capacity - r.head + size
	}
	if need > r.capacity - r.used {
		return 0, false
	}
	r.used += need
	r.open += need
	r.head = pos + size
	return pos, true
}

// ring_end_frame closes the open frame under the fence value that its work signals. It returns false when
// MAX_RING_FRAMES frames are already in flight.
ring_end_frame :: proc(r: ^Fence_Ring, fence: u64) -> bool {
	if r.count == MAX_RING_FRAMES {
		return false
	}
	r.frames[(r.first + r.count) % MAX_RING_FRAMES] = {fence, r.open}
	r.count += 1
	r.open = 0
	return true
}

// ring_retire gives back the bytes of every closed frame whose fence has passed.
ring_retire :: proc(r: ^Fence_Ring, completed: u64) {
	for r.count > 0 && r.frames[r.first].fence <= completed {
		r.used -= r.frames[r.first].size
		r.first = (r.first + 1) % MAX_RING_FRAMES
		r.count -= 1
	}
	if r.used == 0 {
		r.head = 0
	}
}
