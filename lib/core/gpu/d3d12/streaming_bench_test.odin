package gpu_d3d12

import "core:log"
import "core:sync"
import "core:testing"
import "core:time"

import "cinnabar:core/gpu"

// Each round streams BENCH_STREAMS payloads of each size, in batches of BENCH_BATCH that go to the copy queue between
// the timed parts.
@(private = "file")
BENCH_STREAMS :: 512
@(private = "file")
BENCH_BATCH :: 64

// stream_staging times streams whose data waits in the staging ring against streams that make a committed buffer of
// their own, which they take when the ring is full (see docs/gpu/queues-streaming-readback.md#streaming). It needs a GPU
// and the Agility SDK beside the executable, so it is not part of just test: just gpu-bench runs it. Without a device it
// logs and passes.
@(test)
stream_staging :: proc(t: ^testing.T) {
	if !init(nil, {64, 64}, "cinnabar-gpu-bench") {
		log.warn("gpu-bench: no D3D12 device, skipped")
		shutdown()
		return
	}
	defer shutdown()
	log.infof("gpu-bench: %s", cstring(&dev.adapter_info.name[0]))

	sizes := [?]int{16 << 10, 128 << 10, 512 << 10, STAGING_RING_PAYLOAD}
	destination := create_buffer({size = u32(BENCH_BATCH * STAGING_RING_PAYLOAD)}, nil)
	defer destroy_buffer(destination)
	data := make([]byte, STAGING_RING_PAYLOAD)
	defer delete(data)
	for &b, i in data {
		b = u8(i)
	}
	for size in sizes {
		ring := time_streams(t, destination, data[:size], false)
		own := time_streams(t, destination, data[:size], true)
		start := time.tick_now()
		release_streamed()
		release_time := time.tick_since(start)
		log.infof(
			"gpu-bench: %7d bytes: %.1f us a stream through the ring; %.1f us through a buffer of its own, and %.1f us to release that buffer",
			size,
			time.duration_microseconds(ring) / BENCH_STREAMS,
			time.duration_microseconds(own) / BENCH_STREAMS,
			time.duration_microseconds(release_time) / BENCH_STREAMS,
		)
	}
}

// time_streams times BENCH_STREAMS streams of data into destination. With own, it fills the ring before each batch, so
// that every stream makes a buffer of its own.
@(private = "file")
time_streams :: proc(
	t: ^testing.T,
	destination: gpu.Buffer,
	data: []byte,
	own: bool,
) -> (
	total: time.Duration,
) {
	for batch := 0; batch < BENCH_STREAMS; batch += BENCH_BATCH {
		if own {
			sync.guard(&dev.stream_mutex)
			gpu.ring_retire(&dev.staging_ring, dev.copy_fence->GetCompletedValue())
			_, full := gpu.ring_alloc(
				&dev.staging_ring,
				dev.staging_ring.capacity - dev.staging_ring.used,
				1,
			)
			testing.expect(t, full, "the ring could not be filled")
		}
		start := time.tick_now()
		for i in 0 ..< BENCH_BATCH {
			transfer := stream_buffer(destination, u32(i * len(data)), data)
			testing.expect(t, transfer != 0)
		}
		total += time.tick_since(start)
		flush_streams(flush_uploads())
		wait_copy(dev.copy_value)
	}
	return
}

// release_streamed releases the buffers that streams made, as begin_frame would once the frame and the copies are done.
@(private = "file")
release_streamed :: proc() {
	wait_idle()
	stamp_releases(dev.fence_value)
	collect_releases()
}
