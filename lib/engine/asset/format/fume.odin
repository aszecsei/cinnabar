package asset_format

import "core:math/bits"
import "core:mem"

import "cinnabar:core/layout"

// A fume is a .fume text file: a sequence of frames of density, simulated or made by the cooker, and how it plays and
// looks. The cooker packs each frame into sparse bricks of 4-bit density (see docs/content/kinds/fumes.md#fumes).
FUME_EXTENSION :: ".fume"

// A brick covers FUME_BRICK_VOXELS voxels on each axis, and stores FUME_BRICK_SAMPLES samples on each. Its last sample
// on each positive axis repeats the next brick's first, so a trilinear lookup reads one brick.
FUME_BRICK_VOXELS :: 4
FUME_BRICK_SAMPLES :: 5
// A brick's codes, 4 bits each: the sample at x + 5y + 25z is in the bits from 4 × (x + 5y + 25z). The last 12 bits of
// its FUME_BRICK_BYTES are 0.
FUME_BRICK_CODES :: FUME_BRICK_SAMPLES * FUME_BRICK_SAMPLES * FUME_BRICK_SAMPLES
FUME_BRICK_BYTES :: 64
// The highest code, which is a brick's maximum.
FUME_CODE_MAX :: 15
// A group is 4 × 4 × 2 bricks, with a bit for each in its mask: x | y << 2 | z << 4.
FUME_GROUP_BRICKS :: [3]u32{4, 4, 2}
FUME_GROUP_VOXELS :: [3]u32{16, 16, 8}
// A byte of occlusion covers a block of 2 × 2 × 4 groups, which is 8 × 8 × 8 bricks.
FUME_BLOCK_GROUPS :: [3]u32{2, 2, 4}
// A fume has its frames at full resolution, and with mips = 2 a copy at half the resolution as well.
FUME_MAX_MIPS :: 2
// The most groups that a frame has on an axis, which keeps its sizes far inside 64 bits.
FUME_MAX_GROUPS :: 1 << 16
// A fume's emission curve is baked to this many evenly spaced samples over its emission grid's values, from 0 to the
// sequence's largest.
FUME_EMISSION_SAMPLES :: 64

// Fume_Emission_Row is a fume's emission curve, baked: the light that a sample emits for each unit of its opacity, in
// rgb, at FUME_EMISSION_SAMPLES evenly spaced shares of the sequence's largest emission value, from 0 to 1. w is 0.
Fume_Emission_Row :: [FUME_EMISSION_SAMPLES][4]f32

// Fume_End is what a sequence shows after its last frame: the first frame again, the last frame, or nothing, as at the
// end of a burst.
Fume_End :: enum u32 {
	Loop,
	Hold,
	Clear,
}

// Fume_Group is a group's entry: a bit for each of its bricks that has density, and the index of its first brick among
// the frame's. The brick of a bit is first + count_ones(mask & ((1 << bit) - 1)), so a frame has no index for each
// brick.
Fume_Group :: struct {
	mask:  u32,
	first: u32,
}

// Fume_Brick is a brick's FUME_BRICK_CODES codes.
Fume_Brick :: [FUME_BRICK_BYTES]u8

// Fume_Range is a brick's minimum and maximum, a byte each on a square-root scale of the sequence's density_max (see
// fume_range_value). A sample is lerp(minimum, maximum, code / FUME_CODE_MAX).
Fume_Range :: [2]u8

// Fume_Frame is one frame of one mip in a fume's table: where its LZ4 block is in the blob, and what it holds.
// Decompressed, the block is its groups, its bricks, their ranges and its occlusion, and in a fume with emission its
// emission's bricks and their ranges, at the offsets that fume_frame_layout gives. A frame without density has no
// groups, no bricks and no block.
Fume_Frame :: struct {
	// From the blob's start.
	offset:          u64,
	compressed_size: u32,
	// Before compression, a multiple of 4.
	size:            u32,
	// fnv32a of the compressed bytes, which tells a frame of this blob from bytes of a blob cooked over it.
	checksum:        u32,
	brick_count:     u32,
	// The lattice point at the corner of the frame's grid, in the mip's voxels. Lattice point n of mip k is at
	// n × voxel × 2^k in the fume's space. It is a whole number of groups.
	origin:          [3]i32,
	// The groups of the grid on each axis, x fastest in the table of groups.
	extent:          [3]u32,
	// The box where the frame's density can be above 0, in meters in the fume's space, which a ray is tested against.
	bounds_min:      [3]f32,
	bounds_max:      [3]f32,
	// Where each part is in the decompressed block, in bytes.
	groups:          u32,
	bricks:          u32,
	ranges:          u32,
	occlusion:       u32,
	// The emission's bricks and their ranges, at each brick's index, as the density's are. A frame with emission has
	// both after its occlusion, and a frame without has 0 for each: a frame emits when emission is not 0.
	emission:        u32,
	emission_ranges: u32,
}

// Fume_Blob is the start of a fume blob (see docs/content/kinds/fumes.md#the-blob).
Fume_Blob :: struct {
	header:      Blob_Header,
	frame_count: u32,
	// 1, or 2 with the copy at half the resolution.
	mip_count:   u32,
	// Frames a second.
	rate:        f32,
	end:         Fume_End,
	// The size of mip 0's voxel in meters. Mip k's is voxel × 2^k.
	voxel:       f32,
	// The largest density of the sequence, which the bricks' ranges are shares of.
	density_max: f32,
	// The optical depth of a meter at a density of 1.
	extinction:  f32,
	albedo:      [3]f32,
	// Henyey-Greenstein's g.
	anisotropy:  f32,
	// The box of every frame of every mip, in meters in the fume's space, which does not change as the sequence plays.
	bounds_min:  [3]f32,
	bounds_max:  [3]f32,
	// Fume_Frame records: mip 0's frames, then mip 1's.
	frames:      Slice,
	// The path relative to the content root, prefixed with the root's name, such as "game/fumes/smoke.fume".
	source_path: Slice,
	// The emission curve, baked, in the head: one Fume_Emission_Row for a fume with emission, whose frames with density
	// each have the emission's bricks, and empty for one without. Each brick's emission is a share of the sequence's
	// largest emission value, which indexes the row.
	emission:    Slice,
	// The blob's first head_size bytes are all that a reader needs before a frame: the blob without the frames' blocks,
	// which follow it. The asset runtime loads only these, and the renderer reads each block from the file when it
	// streams the frame. file_size is the whole blob.
	head_size:   u64,
	file_size:   u64,
}

fume_layout :: proc() -> u64 {
	return layout.hash(Fume_Blob) ~ layout.hash(Fume_Frame) * 31 ~ layout.hash(Fume_Group) * 961
}

// Fume_Frame_Layout is where each part of a frame is in its decompressed block, in bytes, and the block's size. The
// groups start it, the bricks are 16-aligned, their ranges follow them, and the occlusion and the size are 4-aligned.
// A frame with emission then has its emission's bricks, 16-aligned, and their ranges, and 0 for each otherwise.
Fume_Frame_Layout :: struct {
	groups, bricks, ranges, occlusion, emission, emission_ranges, size: u64,
}

// fume_group_count is how many groups a frame of this extent has.
fume_group_count :: proc "contextless" (extent: [3]u32) -> u64 {
	return u64(extent.x) * u64(extent.y) * u64(extent.z)
}

// fume_block_extent is how many blocks of occlusion a frame of this extent has on each axis.
fume_block_extent :: proc "contextless" (extent: [3]u32) -> [3]u32 {
	return (extent + FUME_BLOCK_GROUPS - 1) / FUME_BLOCK_GROUPS
}

// fume_frame_layout is the layout of a frame's block with this extent and this many bricks, and with emission when
// emissive. A frame without bricks has no emission.
fume_frame_layout :: proc "contextless" (
	extent: [3]u32,
	brick_count: u32,
	emissive: bool,
) -> (
	l: Fume_Frame_Layout,
) {
	align :: proc "contextless" (x, to: u64) -> u64 {
		return (x + to - 1) &~ (to - 1)
	}
	blocks := fume_group_count(fume_block_extent(extent))
	l.bricks = align(fume_group_count(extent) * size_of(Fume_Group), 16)
	l.ranges = l.bricks + u64(brick_count) * FUME_BRICK_BYTES
	l.occlusion = align(l.ranges + u64(brick_count) * size_of(Fume_Range), 4)
	l.size = align(l.occlusion + blocks, 4)
	if emissive && brick_count > 0 {
		l.emission = align(l.size, 16)
		l.emission_ranges = l.emission + u64(brick_count) * FUME_BRICK_BYTES
		l.size = align(l.emission_ranges + u64(brick_count) * size_of(Fume_Range), 4)
	}
	return
}

// fume_view checks a fume blob: its header, its layout, its counts, and that each frame's block is inside it with parts
// that fit the frame's counts, with emission in each frame with density when the blob is emissive and in none when it
// is not. data is the whole blob or its head alone: the blocks are checked against the blob's file_size, and each
// block's contents by fume_frame_parts when it is read.
fume_view :: proc(data: []byte) -> (blob: ^Fume_Blob, ok: bool) {
	blob = blob_open(data, .Fume, fume_layout(), Fume_Blob) or_return
	if blob.head_size < size_of(Fume_Blob) ||
	   blob.head_size > blob.file_size ||
	   blob.head_size > u64(len(data)) {
		return nil, false
	}
	head := data[:blob.head_size]
	if !slice_fits(head, blob.frames, size_of(Fume_Frame), align_of(Fume_Frame)) ||
	   !slice_fits(head, blob.source_path, 1, 1) ||
	   !slice_fits(head, blob.emission, size_of(Fume_Emission_Row), align_of(Fume_Emission_Row)) ||
	   blob.emission.size > size_of(Fume_Emission_Row) {
		return nil, false
	}
	if blob.frame_count == 0 ||
	   blob.mip_count == 0 ||
	   blob.mip_count > FUME_MAX_MIPS ||
	   blob.end > .Clear ||
	   !(blob.rate > 0) ||
	   !(blob.voxel > 0) ||
	   !(blob.density_max >= 0) {
		return nil, false
	}
	frames := fume_frames(data, blob)
	if u64(len(frames)) != u64(blob.frame_count) * u64(blob.mip_count) {
		return nil, false
	}
	emissive := fume_emission(data, blob) != nil
	for f in frames {
		if !fume_frame_fits(blob, f) || (f.brick_count > 0 && emissive != fume_frame_emits(f)) {
			return nil, false
		}
	}
	return blob, true
}

// fume_emission is a fume's emission curve, baked, in its head, which fume_view has checked: nil for a fume without
// emission.
fume_emission :: proc "contextless" (data: []byte, blob: ^Fume_Blob) -> ^Fume_Emission_Row {
	rows := blob_records(data, blob.emission, Fume_Emission_Row)
	return len(rows) > 0 ? &rows[0] : nil
}

// fume_head_size is how many of a blob's first bytes a reader needs, from at least its first size_of(Fume_Blob) bytes:
// a fume's head. It is false for any other blob.
fume_head_size :: proc(start: []byte) -> (size: u64, ok: bool) {
	blob := blob_open(start, .Fume, fume_layout(), Fume_Blob) or_return
	if blob.head_size < size_of(Fume_Blob) || blob.head_size > blob.file_size {
		return
	}
	return blob.head_size, true
}

// fume_has_blocks is whether data holds the whole blob, and so the frames' blocks, and not its head alone.
fume_has_blocks :: proc "contextless" (data: []byte, blob: ^Fume_Blob) -> bool {
	return u64(len(data)) >= blob.file_size
}

// fume_frame_fits is whether a frame's block is past the head and inside the blob, and its record fits its counts.
@(private = "file")
fume_frame_fits :: proc "contextless" (blob: ^Fume_Blob, f: Fume_Frame) -> bool {
	if f.compressed_size > 0 &&
	   (f.offset < blob.head_size ||
			   f.offset > blob.file_size ||
			   u64(f.compressed_size) > blob.file_size - f.offset) {
		return false
	}
	return fume_frame_counts_fit(f) && (f.size == 0) == (f.compressed_size == 0)
}

// fume_frame_emits is whether a frame has emission: its emission's bricks are after its occlusion, never at 0.
fume_frame_emits :: proc "contextless" (f: Fume_Frame) -> bool {
	return f.emission != 0
}

// fume_frame_counts_fit is whether a frame's record holds counts that a block can have, and the sizes and offsets that
// fume_frame_layout gives for them, with emission when its record has it. A frame without bricks has no groups on any
// axis, and no emission.
@(private = "file")
fume_frame_counts_fit :: proc "contextless" (f: Fume_Frame) -> bool {
	if f.extent.x > FUME_MAX_GROUPS ||
	   f.extent.y > FUME_MAX_GROUPS ||
	   f.extent.z > FUME_MAX_GROUPS {
		return false
	}
	groups := fume_group_count(f.extent)
	if f.brick_count == 0 && f.extent != {} {
		return false
	}
	if f.brick_count > 0 && (groups == 0 || u64(f.brick_count) > groups * 32) {
		return false
	}
	l := fume_frame_layout(f.extent, f.brick_count, fume_frame_emits(f))
	return(
		l.size <= u64(max(u32)) &&
		u64(f.size) == l.size &&
		u64(f.groups) == l.groups &&
		u64(f.bricks) == l.bricks &&
		u64(f.ranges) == l.ranges &&
		u64(f.occlusion) == l.occlusion &&
		u64(f.emission) == l.emission &&
		u64(f.emission_ranges) == l.emission_ranges \
	)
}

fume_frames :: proc "contextless" (data: []byte, blob: ^Fume_Blob) -> []Fume_Frame {
	return blob_records(data, blob.frames, Fume_Frame)
}

// fume_frame is the record of a frame of a mip.
fume_frame :: proc "contextless" (data: []byte, blob: ^Fume_Blob, mip, index: u32) -> Fume_Frame {
	return fume_frames(data, blob)[mip * blob.frame_count + index]
}

// fume_frame_block is a frame's LZ4 block, which fume_view has checked is inside the blob, from data that holds the
// whole blob (fume_has_blocks). It is empty for a frame without density.
fume_frame_block :: proc "contextless" (data: []byte, f: Fume_Frame) -> []byte {
	return data[f.offset:][:f.compressed_size]
}

// Fume_Frame_Parts is a frame's decompressed block, as its parts.
Fume_Frame_Parts :: struct {
	// x fastest, over the frame's extent.
	groups:          []Fume_Group,
	bricks:          []Fume_Brick,
	// At each brick's index.
	ranges:          []Fume_Range,
	// A byte for each block of FUME_BLOCK_GROUPS, x fastest: the mean transmittance from the block to the outside of
	// the frame, at the fume's extinction, from 0 to 255.
	occlusion:       []u8,
	// The emission's bricks and their ranges at each brick's index, empty for a frame without emission. Its samples are
	// shares of the sequence's largest emission value.
	emission:        []Fume_Brick,
	emission_ranges: []Fume_Range,
}

// fume_frame_parts gives the parts of a frame's decompressed block, which is the record's size and 4-aligned. It checks
// the record's counts as fume_view does, so it needs no view first, that each group's first counts the bricks of the
// groups before it, and that they add up to the frame's bricks.
fume_frame_parts :: proc "contextless" (
	f: Fume_Frame,
	block: []byte,
) -> (
	parts: Fume_Frame_Parts,
	ok: bool,
) {
	if !fume_frame_counts_fit(f) || len(block) != int(f.size) {
		return
	}
	if f.size == 0 {
		return {}, true
	}
	if uintptr(raw_data(block)) % align_of(Fume_Group) != 0 {
		return
	}
	l := fume_frame_layout(f.extent, f.brick_count, fume_frame_emits(f))
	groups := ([^]Fume_Group)(raw_data(block))[:fume_group_count(f.extent)]
	// In 64 bits, as a frame's groups can hold more bits than a u32 counts.
	running: u64
	for g in groups {
		if u64(g.first) != running {
			return
		}
		running += u64(bits.count_ones(g.mask))
	}
	if running != u64(f.brick_count) {
		return
	}
	parts.groups = groups
	parts.bricks = ([^]Fume_Brick)(&block[l.bricks])[:f.brick_count]
	parts.ranges = ([^]Fume_Range)(&block[l.ranges])[:f.brick_count]
	parts.occlusion = block[l.occlusion:][:fume_group_count(fume_block_extent(f.extent))]
	if fume_frame_emits(f) {
		parts.emission = ([^]Fume_Brick)(&block[l.emission])[:f.brick_count]
		parts.emission_ranges = ([^]Fume_Range)(&block[l.emission_ranges])[:f.brick_count]
	}
	return parts, true
}

// fume_brick_at is the index of the brick at a place in a frame's grid, in bricks from its corner, as the march finds
// it. It is false where the frame has no brick.
fume_brick_at :: proc "contextless" (
	parts: Fume_Frame_Parts,
	f: Fume_Frame,
	brick: [3]u32,
) -> (
	index: u32,
	ok: bool,
) {
	group := brick / FUME_GROUP_BRICKS
	if group.x >= f.extent.x || group.y >= f.extent.y || group.z >= f.extent.z {
		return
	}
	entry := parts.groups[group.x + f.extent.x * (group.y + f.extent.y * group.z)]
	local := brick % FUME_GROUP_BRICKS
	bit := local.x | local.y << 2 | local.z << 4
	if (entry.mask >> bit) & 1 == 0 {
		return
	}
	return entry.first + u32(bits.count_ones(entry.mask & ((u32(1) << bit) - 1))), true
}

// fume_code is the code of a brick's sample i, from 0 to FUME_CODE_MAX.
fume_code :: proc "contextless" (brick: Fume_Brick, i: int) -> u8 {
	return (brick[i >> 1] >> (u8(i & 1) * 4)) & 0xf
}

// fume_range_value is the share of density_max that a byte of a range holds: its square, on a scale to 255.
fume_range_value :: proc "contextless" (b: u8) -> f32 {
	v := f32(b) / 255
	return v * v
}

// fume_sample is a brick's sample at x, y and z, each from 0 to FUME_BRICK_VOXELS, as a share of density_max, or for an
// emission brick, of the sequence's largest emission value.
fume_sample :: proc "contextless" (brick: Fume_Brick, range: Fume_Range, x, y, z: int) -> f32 {
	low, high := fume_range_value(range[0]), fume_range_value(range[1])
	code := fume_code(
		brick,
		x + FUME_BRICK_SAMPLES * y + FUME_BRICK_SAMPLES * FUME_BRICK_SAMPLES * z,
	)
	return low + (high - low) * f32(code) / FUME_CODE_MAX
}

// fume_occlusion_at is a frame's baked occlusion at v, in voxels from the corner lattice point of its grid, from 0 to 1,
// as the march blends it before it raises it to the renderer's density: each block's byte stands at the block's middle,
// and the lookup is trilinear between the 8 around v, which the blocks at the grid's edges are held at. A frame without
// density has no blocks and occludes nothing, so it is 1, and so are parts with fewer bytes than the frame's blocks.
fume_occlusion_at :: proc "contextless" (
	parts: Fume_Frame_Parts,
	f: Fume_Frame,
	v: [3]f32,
) -> f32 {
	blocks := fume_block_extent(f.extent)
	if blocks.x == 0 ||
	   blocks.y == 0 ||
	   blocks.z == 0 ||
	   u64(len(parts.occlusion)) < fume_group_count(blocks) {
		return 1
	}
	size := FUME_BLOCK_GROUPS * FUME_GROUP_VOXELS
	low, high: [3]u32
	t: [3]f32
	for k in 0 ..< 3 {
		last := f32(blocks[k]) - 1
		u := clamp(v[k] / f32(size[k]) - 0.5, 0, last)
		low[k] = min(u32(u), u32(max(last - 1, 0)))
		high[k] = min(low[k] + 1, blocks[k] - 1)
		t[k] = u - f32(low[k])
	}
	at :: proc "contextless" (parts: Fume_Frame_Parts, blocks: [3]u32, x, y, z: u32) -> f32 {
		return f32(parts.occlusion[x + blocks.x * (y + blocks.y * z)]) / 255
	}
	lerp :: proc "contextless" (a, b, t: f32) -> f32 {
		return a + (b - a) * t
	}
	result: [2]f32
	for z, k in ([2]u32{low.z, high.z}) {
		a := lerp(at(parts, blocks, low.x, low.y, z), at(parts, blocks, high.x, low.y, z), t.x)
		b := lerp(at(parts, blocks, low.x, high.y, z), at(parts, blocks, high.x, high.y, z), t.x)
		result[k] = lerp(a, b, t.y)
	}
	return lerp(result[0], result[1], t.z)
}

// Fume_Frame_Entry is a frame as fume_write takes it: its record, whose offset and compressed size come from its
// block.
Fume_Frame_Entry :: struct {
	record:     Fume_Frame,
	compressed: []byte,
}

Fume_Contents :: struct {
	guid:        Guid,
	key:         u64,
	frame_count: u32,
	mip_count:   u32,
	rate:        f32,
	end:         Fume_End,
	voxel:       f32,
	density_max: f32,
	extinction:  f32,
	albedo:      [3]f32,
	anisotropy:  f32,
	bounds_min:  [3]f32,
	bounds_max:  [3]f32,
	// Mip 0's frames, then mip 1's.
	frames:      []Fume_Frame_Entry,
	source_path: string,
	// The emission curve, baked, for a fume whose frames with density each have emission, and nil for one without.
	emission:    Maybe(Fume_Emission_Row),
}

// fume_write builds a fume blob: its head, which is its header, its table of frames and its source path, and then the
// frames' blocks, so the slices stay near the start whatever the blocks' size, and a reader can load the head alone.
fume_write :: proc(contents: Fume_Contents, allocator := context.allocator) -> []byte {
	buffer := make([dynamic]byte, size_of(Fume_Blob), allocator)
	frames := reserve_records(&buffer, Fume_Frame, len(contents.frames))
	emission: Slice
	if row, emits := contents.emission.?; emits {
		emission = reserve_records(&buffer, Fume_Emission_Row, 1)
		put_record(&buffer, emission, 0, &row)
	}
	source_path := append_bytes(&buffer, transmute([]byte)contents.source_path)
	head_size := u64(len(buffer))
	for e, i in contents.frames {
		record := e.record
		record.offset = 0
		record.compressed_size = u32(len(e.compressed))
		if len(e.compressed) > 0 {
			record.offset = u64(len(buffer))
			resize(&buffer, len(buffer) + len(e.compressed))
			copy(buffer[record.offset:], e.compressed)
		}
		put_record(&buffer, frames, i, &record)
	}
	blob := Fume_Blob {
		header = {
			magic = BLOB_MAGIC,
			kind = .Fume,
			layout = fume_layout(),
			key = contents.key,
			guid = contents.guid,
		},
		frame_count = contents.frame_count,
		mip_count = contents.mip_count,
		rate = contents.rate,
		end = contents.end,
		voxel = contents.voxel,
		density_max = contents.density_max,
		extinction = contents.extinction,
		albedo = contents.albedo,
		anisotropy = contents.anisotropy,
		bounds_min = contents.bounds_min,
		bounds_max = contents.bounds_max,
		frames = frames,
		source_path = source_path,
		emission = emission,
		head_size = head_size,
		file_size = u64(len(buffer)),
	}
	mem.copy(raw_data(buffer), &blob, size_of(blob))
	return buffer[:]
}
