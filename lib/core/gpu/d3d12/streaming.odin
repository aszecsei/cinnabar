package gpu_d3d12

import "core:log"
import "core:mem"
import "core:sync"
import win "core:sys/windows"

import d3d "vendor:directx/d3d12"

import "cinnabar:core/gpu"
import "cinnabar:core/profile"

// A stream's data waits for its copy in the staging ring when it is at most STAGING_RING_PAYLOAD bytes and the ring has
// room. Otherwise it takes a committed upload buffer of its own, whose creation, mapping and release cost far more than
// the copy into the ring (see docs/gpu/queues-streaming-readback.md#streaming).
STAGING_RING_SIZE :: 256 * mem.Megabyte
STAGING_RING_PAYLOAD :: 1 * mem.Megabyte

// Streaming copies data on a copy queue, beside the frame's work. Each stream call adds copies to the open batch, and
// end_frame executes the batch and signals the copy fence. A transfer's id is the fence value of its batch.
//
// Copy queues cannot change texture layouts, so a streamed texture is created in the common layout. When its batch is
// complete, begin_frame moves it to the sampled layout in the frame's first command list, and only then reports the
// transfer done. Buffers have no layout: a buffer transfer is done when its batch is complete.
@(private)
Streaming :: struct {
	copy_queue:    ^d3d.ICommandQueue,
	copy_fence:    ^d3d.IFence,
	// The value of the last executed batch.
	copy_value:    u64,
	copy_batches:  [UPLOAD_BATCHES]Upload_Batch,
	copy_batch:    int,
	copy_list:     ^d3d.IGraphicsCommandList7,
	copy_open:     bool,
	// The copy fence value that covers all copies recorded so far: the open batch's value, or the last one.
	// Releases wait for it. Read and write it atomically.
	copy_horizon:  u64,
	// Transfers up to this value are done. Read and write it atomically.
	copy_done:     u64,
	// Streamed textures whose batches have not been seen complete yet.
	copy_textures: [dynamic]Streamed_Texture,
	// An upload buffer, mapped for its whole life, whose ring hands out ranges to streams. A ring frame is a copy batch,
	// so a range comes back when the batch that copies from it is complete.
	staging:       ^d3d.IResource,
	staging_bytes: []byte,
	staging_ring:  gpu.Fence_Ring,
	// Guards the open batch, copy_textures and the staging ring. Taken before releases_mutex, never after.
	stream_mutex:  sync.Mutex,
}

// Staging is where a stream's data waits for its copy: a range of the staging ring, or a committed buffer of its own.
@(private = "file")
Staging :: struct {
	resource: ^d3d.IResource,
	offset:   u64,
	mapped:   []byte,
	// The stream's own buffer, which is released after its batch.
	own:      bool,
}

@(private)
Streamed_Texture :: struct {
	texture: gpu.Texture,
	value:   u64,
}

@(private)
init_streaming :: proc() -> bool {
	desc := d3d.COMMAND_QUEUE_DESC {
		Type = .COPY,
	}
	check(
		dev.device->CreateCommandQueue(&desc, d3d.ICommandQueue_UUID, (^rawptr)(&dev.copy_queue)),
		"CreateCommandQueue(copy)",
	) or_return
	dev.copy_queue->SetName(win.L("copy"))
	check(
		dev.device->CreateFence(0, {}, d3d.IFence_UUID, (^rawptr)(&dev.copy_fence)),
		"CreateFence(copy)",
	) or_return
	for &batch in dev.copy_batches {
		check(
			dev.device->CreateCommandAllocator(
				.COPY,
				d3d.ICommandAllocator_UUID,
				(^rawptr)(&batch.allocator),
			),
			"CreateCommandAllocator(copy)",
		) or_return
	}
	dev.copy_list = create_command_list(dev.copy_batches[0].allocator, .COPY) or_return
	dev.copy_textures = make([dynamic]Streamed_Texture, dev.allocator)
	dev.staging = create_buffer_resource(
		{size = STAGING_RING_SIZE, label = "staging ring"},
		.UPLOAD,
	) or_return
	// An empty read range means the CPU never reads.
	mapped: [^]byte
	check(dev.staging->Map(0, &d3d.RANGE{}, (^rawptr)(&mapped)), "Map(staging ring)") or_return
	dev.staging_bytes = mapped[:STAGING_RING_SIZE]
	dev.staging_ring = {
		capacity = STAGING_RING_SIZE,
	}
	return true
}

// shutdown_streaming waits for the copy queue and drops an unsubmitted batch.
@(private)
shutdown_streaming :: proc() {
	if dev.copy_fence != nil {
		wait_copy(dev.copy_value)
	}
	if dev.copy_open {
		dev.copy_list->Close()
	}
	release(&dev.copy_list)
	for &batch in dev.copy_batches {
		release(&batch.allocator)
	}
	delete(dev.copy_textures)
	release(&dev.staging)
	release(&dev.copy_fence)
	release(&dev.copy_queue)
}

stream_buffer :: proc(buffer: gpu.Buffer, offset: u32, data: []byte) -> gpu.Transfer {
	entry := gpu.pool_get(&dev.buffers, buffer)
	if entry == nil {
		log.error("gpu: stream to an invalid buffer")
		return {}
	}
	if err := gpu.validate_stream_buffer(entry.desc, offset, data); err != .None {
		log.errorf("gpu: buffer stream: %v", err)
		return {}
	}
	staging, ok := take_staging(len(data))
	if !ok {
		return {}
	}
	copy(staging.mapped, data)
	// A range of the ring comes with the lock, and a buffer of the stream's own without it.
	if staging.own {
		sync.mutex_lock(&dev.stream_mutex)
	}
	defer sync.mutex_unlock(&dev.stream_mutex)
	list := open_copy_list()
	list->CopyBufferRegion(
		entry.resource,
		u64(offset),
		staging.resource,
		staging.offset,
		u64(len(data)),
	)
	return end_staging(staging)
}

stream_texture :: proc(texture: gpu.Texture, data: []byte) -> gpu.Transfer {
	entry := gpu.pool_get(&dev.textures, texture)
	if entry == nil {
		log.error("gpu: stream to an invalid texture")
		return {}
	}
	if err := gpu.validate_stream_texture(entry.desc, entry.streamed, data); err != .None {
		log.errorf("gpu: texture stream: %v", err)
		return {}
	}
	entry.streamed = true

	resource_desc: d3d.RESOURCE_DESC
	entry.resource->GetDesc(&resource_desc)
	// Subresources go mip by mip within a layer, and layer by layer, which is the order of the data. An array can have
	// thousands of them, so each is asked for on its own, at the offset that the last one ended at.
	subresources := entry.desc.mip_count * max(entry.desc.layers, 1)
	total: u64
	dev.device->GetCopyableFootprints(&resource_desc, 0, subresources, 0, nil, nil, nil, &total)

	staging, ok := take_staging(int(total))
	if !ok {
		return {}
	}
	fill_texture_staging(staging.mapped, &resource_desc, subresources, data)
	// A range of the ring comes with the lock, and a buffer of the stream's own without it.
	if staging.own {
		sync.mutex_lock(&dev.stream_mutex)
	}
	defer sync.mutex_unlock(&dev.stream_mutex)
	list := open_copy_list()
	offset: u64
	for subresource in 0 ..< subresources {
		f, _, _, next := subresource_footprint(&resource_desc, subresource, offset)
		dst := d3d.TEXTURE_COPY_LOCATION {
			pResource = entry.resource,
			Type      = .SUBRESOURCE_INDEX,
		}
		dst.SubresourceIndex = subresource
		src := d3d.TEXTURE_COPY_LOCATION {
			pResource = staging.resource,
			Type      = .PLACED_FOOTPRINT,
		}
		// The footprints start at 0, and the staging at a multiple of the placement alignment.
		src.PlacedFootprint = f
		src.PlacedFootprint.Offset += staging.offset
		list->CopyTextureRegion(&dst, 0, 0, 0, &src, nil)
		offset = next
	}
	append(&dev.copy_textures, Streamed_Texture{texture, dev.copy_value + 1})
	return end_staging(staging)
}

// fill_texture_staging copies a texture's data, its subresources in order and each tightly packed, into staging in the
// layout of its footprints.
@(private = "file")
fill_texture_staging :: proc(
	mapped: []byte,
	desc: ^d3d.RESOURCE_DESC,
	subresources: u32,
	data: []byte,
) {
	source := 0
	offset: u64
	for subresource in 0 ..< subresources {
		f, rows, row_size, next := subresource_footprint(desc, subresource, offset)
		for row in 0 ..< int(rows) {
			copy(
				mapped[int(f.Offset) + row * int(f.Footprint.RowPitch):],
				data[source:][:row_size],
			)
			source += int(row_size)
		}
		offset = next
	}
}

// subresource_footprint gives where a subresource goes in a staging buffer when it starts at offset, and where the next
// one starts: after its last row, at the next multiple of the placement alignment.
@(private = "file")
subresource_footprint :: proc(
	desc: ^d3d.RESOURCE_DESC,
	subresource: u32,
	offset: u64,
) -> (
	f: d3d.PLACED_SUBRESOURCE_FOOTPRINT,
	rows: u32,
	row_size, next: u64,
) {
	dev.device->GetCopyableFootprints(desc, subresource, 1, offset, &f, &rows, &row_size, nil)
	end := f.Offset + u64(f.Footprint.RowPitch) * u64(rows - 1) + row_size
	next =
		(end + d3d.TEXTURE_DATA_PLACEMENT_ALIGNMENT - 1) &~
		u64(d3d.TEXTURE_DATA_PLACEMENT_ALIGNMENT - 1)
	return
}

transfer_done :: proc(transfer: gpu.Transfer) -> bool {
	return u64(transfer) <= sync.atomic_load(&dev.copy_done)
}

// flush_streams executes the open batch on the copy queue after the graphics fence value of the upload batch that
// flush_uploads executed, if any. end_frame calls it.
@(private)
flush_streams :: proc(uploads: u64) {
	sync.guard(&dev.stream_mutex)
	if !dev.copy_open {
		return
	}
	check(dev.copy_list->Close(), "ICommandList.Close")
	// A stream can write a buffer that the upload batches zero or fill on the graphics queue, so the copies go after them.
	if uploads > dev.fence->GetCompletedValue() {
		check(dev.copy_queue->Wait(dev.fence, uploads), "ICommandQueue.Wait(copy)")
	}
	lists := [?]^d3d.ICommandList{(^d3d.ICommandList)(dev.copy_list)}
	dev.copy_queue->ExecuteCommandLists(len(lists), &lists[0])
	dev.copy_value += 1
	check(dev.copy_queue->Signal(dev.copy_fence, dev.copy_value), "ICommandQueue.Signal(copy)")
	// A batch waits for the one that last used its allocator, so at most UPLOAD_BATCHES ring frames stay in flight.
	gpu.ring_retire(&dev.staging_ring, dev.copy_fence->GetCompletedValue())
	ended := gpu.ring_end_frame(&dev.staging_ring, dev.copy_value)
	assert(ended, "d3d12: more copy batches are in flight than the staging ring holds")
	dev.copy_batches[dev.copy_batch].fence_value = dev.copy_value
	dev.copy_batch = (dev.copy_batch + 1) % UPLOAD_BATCHES
	dev.copy_open = false
}

// finish_streams records the sampled-layout transition of each streamed texture whose batch is complete, in the
// frame's first command list, and then marks the completed transfers done. begin_frame calls it while recording.
@(private)
finish_streams :: proc(list: ^d3d.IGraphicsCommandList7) {
	completed := dev.copy_fence->GetCompletedValue()
	sync.guard(&dev.stream_mutex)
	for i := 0; i < len(dev.copy_textures); {
		streamed := dev.copy_textures[i]
		if streamed.value > completed {
			i += 1
			continue
		}
		// A texture destroyed before its transfer finished is skipped.
		if entry := gpu.pool_get(&dev.textures, streamed.texture); entry != nil {
			texture_barrier(
				list,
				entry.resource,
				{.NO_ACCESS},
				{.SHADER_RESOURCE},
				{},
				{.ALL_SHADING},
				.COMMON,
				.SHADER_RESOURCE,
			)
		}
		unordered_remove(&dev.copy_textures, i)
	}
	sync.atomic_store(&dev.copy_done, completed)
}

// copy_completed is the copy fence's completed value. Releases wait for it too.
@(private)
copy_completed :: proc() -> u64 {
	return dev.copy_fence != nil ? dev.copy_fence->GetCompletedValue() : max(u64)
}

// open_copy_list returns the open batch's command list. The caller holds stream_mutex.
@(private = "file")
open_copy_list :: proc() -> ^d3d.IGraphicsCommandList7 {
	if !dev.copy_open {
		batch := &dev.copy_batches[dev.copy_batch]
		wait_copy(batch.fence_value)
		check(batch.allocator->Reset(), "ICommandAllocator.Reset")
		check(dev.copy_list->Reset(batch.allocator, nil), "ICommandList.Reset")
		dev.copy_open = true
		sync.atomic_store(&dev.copy_horizon, dev.copy_value + 1)
	}
	return dev.copy_list
}

@(private)
wait_copy :: proc(value: u64) {
	if dev.copy_fence->GetCompletedValue() < value {
		event := win.CreateEventW(nil, false, false, nil)
		defer win.CloseHandle(event)
		check(dev.copy_fence->SetEventOnCompletion(value, event), "SetEventOnCompletion(copy)")
		win.WaitForSingleObject(event, win.INFINITE)
	}
}

// take_staging returns where size bytes of a stream wait for their copy. A range of the staging ring comes with
// stream_mutex held: the stream fills it and records its copies before it lets go, so the range belongs to the batch that
// copies from it. A buffer of the stream's own comes without the lock, because its creation and its fill are slow and
// need none.
@(private = "file")
take_staging :: proc(size: int) -> (staging: Staging, ok: bool) {
	if size <= STAGING_RING_PAYLOAD {
		sync.mutex_lock(&dev.stream_mutex)
		if staging, ok = ring_staging(size); ok {
			return
		}
		sync.mutex_unlock(&dev.stream_mutex)
	}
	return own_staging(size)
}

// ring_staging takes size bytes of the staging ring for the open batch, or the batch that the stream opens. It returns
// false when the ring has no room after the complete batches give theirs back. The caller holds stream_mutex.
@(private = "file")
ring_staging :: proc(size: int) -> (staging: Staging, ok: bool) {
	align :: d3d.TEXTURE_DATA_PLACEMENT_ALIGNMENT
	offset: u64
	offset, ok = gpu.ring_alloc(&dev.staging_ring, u64(size), align)
	if !ok {
		gpu.ring_retire(&dev.staging_ring, dev.copy_fence->GetCompletedValue())
		offset, ok = gpu.ring_alloc(&dev.staging_ring, u64(size), align)
	}
	if !ok && !dev.copy_open {
		// Opening a batch waits for the batch that last used its allocator, the oldest in flight, so a stream that opens
		// one loses nothing when it waits for that batch first and takes back its ranges.
		wait_copy(dev.copy_batches[dev.copy_batch].fence_value)
		gpu.ring_retire(&dev.staging_ring, dev.copy_fence->GetCompletedValue())
		offset, ok = gpu.ring_alloc(&dev.staging_ring, u64(size), align)
	}
	if !ok {
		return
	}
	return {resource = dev.staging, offset = offset, mapped = dev.staging_bytes[offset:][:size]},
		true
}

// own_staging creates a mapped upload buffer for one stream. end_staging releases it after its batch.
@(private = "file")
own_staging :: proc(size: int) -> (staging: Staging, ok: bool) {
	profile.zone_text("Create staging", .Render)
	resource := create_buffer_resource(
		{size = u32(size), label = "streaming staging"},
		.UPLOAD,
	) or_return
	ptr: [^]byte
	if !check(resource->Map(0, &d3d.RANGE{}, (^rawptr)(&ptr)), "Map(streaming staging)") {
		resource->Release()
		return {}, false
	}
	return {resource = resource, mapped = ptr[:size], own = true}, true
}

// end_staging releases a stream's own buffer once the open batch is complete, and returns the stream's transfer. The
// caller holds stream_mutex and has recorded the stream's copies.
@(private = "file")
end_staging :: proc(staging: Staging) -> gpu.Transfer {
	if staging.own {
		defer_release(staging.resource, .None, 0)
	}
	return gpu.Transfer(dev.copy_value + 1)
}
