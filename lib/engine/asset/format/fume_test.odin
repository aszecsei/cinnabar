package asset_format

import "core:mem"
import "core:slice"
import "core:testing"

// fume_test_block is a decompressed block of a frame of one group whose bricks 0 and 2 have density, with emission when
// emissive.
@(private = "file")
fume_test_block :: proc(emissive := false) -> (record: Fume_Frame, block: []byte) {
	record = {
		brick_count = 2,
		origin      = {-16, 0, 8},
		extent      = {1, 1, 1},
		bounds_min  = {-1, 0, 0.5},
		bounds_max  = {0.5, 1, 1},
	}
	l := fume_frame_layout(record.extent, record.brick_count, emissive)
	record.size = u32(l.size)
	record.groups, record.bricks = u32(l.groups), u32(l.bricks)
	record.ranges, record.occlusion = u32(l.ranges), u32(l.occlusion)
	record.emission, record.emission_ranges = u32(l.emission), u32(l.emission_ranges)
	block, _ = mem.alloc_bytes(int(l.size), BLOB_ALIGN, context.temp_allocator)
	group := Fume_Group{0b101, 0}
	mem.copy(&block[l.groups], &group, size_of(group))
	// The second brick's sample (1, 0, 0) has code 15, its maximum.
	block[l.bricks + FUME_BRICK_BYTES] = 0xf0
	ranges := [2]Fume_Range{{0, 255}, {0, 128}}
	mem.copy(&block[l.ranges], &ranges, size_of(ranges))
	block[l.occlusion] = 200
	if emissive {
		// The first brick's emission sample (0, 0, 0) has code 15, and its range is the whole scale.
		block[l.emission] = 0x0f
		emission_ranges := [2]Fume_Range{{0, 255}, {64, 64}}
		mem.copy(&block[l.emission_ranges], &emission_ranges, size_of(emission_ranges))
	}
	return
}

@(test)
fume_blobs_round_trip :: proc(t: ^testing.T) {
	guid, _ := guid_parse(TEST_GUID)
	full, decompressed := fume_test_block()
	// The format does not decompress, so any bytes stand for the block here.
	compressed := []byte{1, 2, 3, 4, 5}
	// Two frames of two mips: the second mip's first frame has no density.
	second, second_half := full, full
	second.origin, second_half.origin = {0, 16, 0}, {32, 0, 0}
	empty := Fume_Frame{}
	data := aligned(
		fume_write(
			{
				guid = guid,
				key = 42,
				frame_count = 2,
				mip_count = 2,
				rate = 24,
				end = .Clear,
				voxel = 0.0625,
				density_max = 3,
				extinction = 8,
				albedo = {0.8, 0.7, 0.6},
				anisotropy = 0.3,
				bounds_min = full.bounds_min,
				bounds_max = full.bounds_max,
				frames = {
					{full, compressed},
					{second, {6, 7}},
					{empty, nil},
					{second_half, {8, 9, 10}},
				},
				source_path = "game/fumes/puff.fume",
			},
			context.temp_allocator,
		),
	)
	blob, ok := fume_view(data)
	testing.expect(t, ok)
	if !ok {
		return
	}
	testing.expect_value(t, blob.header.key, 42)
	testing.expect_value(t, blob.end, Fume_End.Clear)
	testing.expect_value(t, blob.mip_count, 2)
	testing.expect_value(t, blob.albedo, [3]f32{0.8, 0.7, 0.6})
	testing.expect_value(t, blob_string(data, blob.source_path), "game/fumes/puff.fume")
	testing.expect_value(t, len(fume_frames(data, blob)), 4)
	// The head is everything before the frames' blocks, which follow it to the blob's end.
	testing.expect_value(t, blob.file_size, u64(len(data)))
	testing.expect_value(t, blob.head_size, u64(len(data) - 10))
	testing.expect(t, fume_has_blocks(data, blob))
	head_size, is_fume := fume_head_size(data)
	testing.expect(t, is_fume && head_size == blob.head_size)
	head := aligned(data[:head_size])
	head_blob, head_ok := fume_view(head)
	testing.expect(t, head_ok, "the head alone checks")
	if head_ok {
		testing.expect(t, !fume_has_blocks(head, head_blob))
		testing.expect_value(t, fume_frame(head, head_blob, 1, 1).origin, [3]i32{32, 0, 0})
	}
	_, head_ok = fume_view(aligned(data[:head_size - 1]))
	testing.expect(t, !head_ok, "a head cut short")
	f := fume_frame(data, blob, 0, 0)
	testing.expect_value(t, f.compressed_size, 5)
	testing.expect_value(t, f.origin, [3]i32{-16, 0, 8})
	testing.expect(t, slice.equal(fume_frame_block(data, f), compressed))
	// Each mip's frames follow the mip before.
	testing.expect_value(t, fume_frame(data, blob, 0, 1).origin, [3]i32{0, 16, 0})
	testing.expect(
		t,
		slice.equal(fume_frame_block(data, fume_frame(data, blob, 0, 1)), []byte{6, 7}),
	)
	testing.expect_value(t, fume_frame(data, blob, 1, 1).origin, [3]i32{32, 0, 0})
	testing.expect(
		t,
		slice.equal(fume_frame_block(data, fume_frame(data, blob, 1, 1)), []byte{8, 9, 10}),
	)
	// The half-resolution copy's first frame has no density, so it has no block.
	half := fume_frame(data, blob, 1, 0)
	testing.expect_value(t, half.brick_count, 0)
	testing.expect_value(t, len(fume_frame_block(data, half)), 0)
	_, half_ok := fume_frame_parts(half, nil)
	testing.expect(t, half_ok)

	// The decompressed block's parts, and the march's lookup of its bricks by the group's bits.
	parts, parts_ok := fume_frame_parts(f, decompressed)
	testing.expect(t, parts_ok)
	testing.expect_value(t, len(parts.groups), 1)
	testing.expect_value(t, len(parts.bricks), 2)
	testing.expect_value(t, len(parts.occlusion), 1)
	testing.expect_value(t, parts.occlusion[0], 200)
	index, found := fume_brick_at(parts, f, {0, 0, 0})
	testing.expect(t, found && index == 0)
	index, found = fume_brick_at(parts, f, {2, 0, 0})
	testing.expect(t, found && index == 1)
	_, found = fume_brick_at(parts, f, {1, 0, 0})
	testing.expect(t, !found)
	_, found = fume_brick_at(parts, f, {4, 0, 0})
	testing.expect(t, !found, "a brick past the grid is not found")
	testing.expect_value(t, fume_code(parts.bricks[1], 1), 15)
	testing.expect_value(
		t,
		fume_sample(parts.bricks[1], parts.ranges[1], 1, 0, 0),
		fume_range_value(128),
	)
	testing.expect_value(t, fume_sample(parts.bricks[1], parts.ranges[1], 0, 0, 0), 0)
	testing.expect_value(t, fume_range_value(255), 1)
}

@(test)
a_fume_blob_that_is_wrong_is_refused :: proc(t: ^testing.T) {
	full, decompressed := fume_test_block()
	write :: proc(frame: Fume_Frame) -> []byte {
		return aligned(
			fume_write(
				{
					frame_count = 1,
					mip_count = 1,
					rate = 30,
					voxel = 0.1,
					frames = {{frame, {1, 2, 3}}},
				},
				context.temp_allocator,
			),
		)
	}
	data := write(full)
	_, ok := fume_view(data)
	testing.expect(t, ok)
	_, ok = blob_open(data, .Fume, fume_layout() + 1, Fume_Blob)
	testing.expect(t, !ok, "a blob of another layout")
	short := aligned(data)
	(^Fume_Blob)(raw_data(short)).file_size -= 1
	_, ok = fume_view(short)
	testing.expect(t, !ok, "a frame's block past the blob's end")
	inside := aligned(data)
	(^Fume_Blob)(raw_data(inside)).head_size += 1
	_, ok = fume_view(inside)
	testing.expect(t, !ok, "a frame's block inside the head")
	_, ok = fume_view(data[:size_of(Fume_Blob) - 1])
	testing.expect(t, !ok, "a blob cut short")

	wrong_size := full
	wrong_size.size += 4
	_, ok = fume_view(write(wrong_size))
	testing.expect(t, !ok, "a size that is not the layout's")
	wrong_part := full
	wrong_part.ranges += 2
	_, ok = fume_view(write(wrong_part))
	testing.expect(t, !ok, "a part where the layout does not put it")
	no_bricks := full
	no_bricks.brick_count = 0
	_, ok = fume_view(write(no_bricks))
	testing.expect(t, !ok, "groups without bricks")
	_, ok = fume_view(write({extent = {0, 5, 1}}))
	testing.expect(t, !ok, "a frame without bricks that has groups on an axis")

	// The parts check the record's counts without a view first.
	huge := full
	huge.extent = {max(u32), 1, 1}
	_, ok = fume_frame_parts(huge, decompressed)
	testing.expect(t, !ok)

	// A group whose first does not count the bricks before it.
	wrong_first := decompressed
	(^Fume_Group)(raw_data(wrong_first)).first = 1
	_, ok = fume_frame_parts(full, wrong_first)
	testing.expect(t, !ok)
	// Masks whose bits do not add up to the frame's bricks.
	(^Fume_Group)(raw_data(wrong_first))^ = {0b111, 0}
	_, ok = fume_frame_parts(full, wrong_first)
	testing.expect(t, !ok)
	_, ok = fume_frame_parts(full, decompressed[:len(decompressed) - 4])
	testing.expect(t, !ok)
}

// A frame's occlusion is each block's byte at the block's middle, blends between the middles, and holds the edge
// blocks' bytes out to the grid's sides. A frame without density is 1.
@(test)
a_frames_occlusion_blends_between_its_blocks_middles :: proc(t: ^testing.T) {
	// 4 x 4 x 4 groups, 64 x 64 x 32 voxels, are 2 x 2 x 1 blocks of 32 voxels a side.
	f := Fume_Frame {
		extent = {4, 4, 4},
	}
	occlusion := []u8{255, 51, 0, 0}
	parts := Fume_Frame_Parts {
		occlusion = occlusion,
	}
	near :: proc(a, b: f32) -> bool {
		return abs(a - b) < 1e-6
	}
	testing.expect(t, near(fume_occlusion_at(parts, f, {16, 16, 16}), 1))
	testing.expect(t, near(fume_occlusion_at(parts, f, {48, 16, 16}), 0.2))
	testing.expect(t, near(fume_occlusion_at(parts, f, {32, 16, 16}), 0.6))
	testing.expect(t, near(fume_occlusion_at(parts, f, {32, 32, 16}), 0.3))
	// Past the middles of the edge blocks, and on the one block along z, the bytes hold.
	testing.expect(t, near(fume_occlusion_at(parts, f, {0, 0, 0}), 1))
	testing.expect(t, near(fume_occlusion_at(parts, f, {64, 0, 31}), 0.2))
	testing.expect(t, near(fume_occlusion_at(parts, f, {64, 64, 0}), 0))
	// A frame without density has no blocks, and occludes nothing.
	testing.expect_value(t, fume_occlusion_at({}, {}, {16, 16, 16}), 1)
}

// A frame of a fume with emission has its emission's bricks and their ranges after its occlusion, at each brick's index,
// and a blob's frames with density emit exactly when the blob does.
@(test)
an_emissive_frame_holds_its_emission_after_its_occlusion :: proc(t: ^testing.T) {
	plain, _ := fume_test_block()
	f, decompressed := fume_test_block(emissive = true)
	testing.expect(t, fume_frame_emits(f))
	testing.expect(t, !fume_frame_emits(plain))
	// The parts before the emission are where a frame without emission has them.
	testing.expect_value(t, f.occlusion, plain.occlusion)
	testing.expect_value(t, f.emission % 16, 0)
	testing.expect(t, f.emission >= plain.size)
	testing.expect_value(t, f.size % 4, 0)

	parts, ok := fume_frame_parts(f, decompressed)
	testing.expect(t, ok)
	testing.expect_value(t, len(parts.emission), 2)
	testing.expect_value(t, len(parts.emission_ranges), 2)
	testing.expect_value(t, parts.occlusion[0], 200)
	testing.expect_value(t, fume_sample(parts.emission[0], parts.emission_ranges[0], 0, 0, 0), 1)
	testing.expect_value(t, fume_sample(parts.emission[0], parts.emission_ranges[0], 1, 0, 0), 0)
	testing.expect_value(
		t,
		fume_sample(parts.emission[1], parts.emission_ranges[1], 2, 3, 4),
		fume_range_value(64),
	)
	plain_parts, plain_ok := fume_frame_parts(plain, decompressed[:plain.size])
	testing.expect(t, plain_ok)
	testing.expect_value(t, len(plain_parts.emission), 0)

	write :: proc(frame: Fume_Frame, emissive: bool) -> []byte {
		emission: Maybe(Fume_Emission_Row)
		if emissive {
			row: Fume_Emission_Row
			row[FUME_EMISSION_SAMPLES - 1] = {4, 2, 1, 0}
			emission = row
		}
		return aligned(
			fume_write(
				{
					frame_count = 2,
					mip_count = 1,
					rate = 30,
					voxel = 0.1,
					frames = {{frame, {1, 2, 3}}, {}},
					emission = emission,
				},
				context.temp_allocator,
			),
		)
	}
	emissive_data := write(f, true)
	emissive_blob: ^Fume_Blob
	emissive_blob, ok = fume_view(emissive_data)
	testing.expect(
		t,
		ok,
		"an emissive blob whose frame emits, and whose other frame has no density",
	)
	if ok {
		row := fume_emission(emissive_data, emissive_blob)
		testing.expect(t, row != nil && row[FUME_EMISSION_SAMPLES - 1] == {4, 2, 1, 0})
		// The row is in the head, which is all that the renderer loads.
		testing.expect(
			t,
			u64(emissive_blob.emission.offset) + size_of(Fume_Emission_Row) <=
			emissive_blob.head_size,
		)
		half := emissive_data
		(^Fume_Blob)(raw_data(half)).emission.size /= 2
		_, ok = fume_view(half)
		testing.expect(t, !ok, "an emission that is not a whole row")
	}
	_, ok = fume_view(write(plain, false))
	testing.expect(t, ok)
	_, ok = fume_view(write(plain, true))
	testing.expect(t, !ok, "an emissive blob with a frame that does not emit")
	_, ok = fume_view(write(f, false))
	testing.expect(t, !ok, "a blob without emission with a frame that emits")
	wrong := f
	wrong.emission_ranges += 2
	_, ok = fume_view(write(wrong, true))
	testing.expect(t, !ok, "emission ranges where the layout does not put them")
	empty_emits := Fume_Frame {
		emission = 16,
	}
	_, ok = fume_frame_parts(empty_emits, nil)
	testing.expect(t, !ok, "a frame without density that says it emits")
}
