// What the fumes' passes share (see docs/rendering/fumes.md#the-march): a view's records and its tiles, which
// lib/engine/render/fumes.odin writes, and a frame's density in the pool, which the fume copy pass decompressed there
// (see docs/content/kinds/fumes.md#a-frames-data).
#ifndef FUME_COMMON_HLSLI
#define FUME_COMMON_HLSLI

#include "cinnabar.hlsli"

// Match FUME_TILE and FUME_TILE_WORDS in lib/engine/render/fumes.odin: a tile is FUME_TILE pixels a side, so an 8x8 group
// is in one tile, and it has a bit for each of a view's records in its FUME_TILE_WORDS words, x fastest.
static const uint FUME_TILE = 32;
static const uint FUME_TILE_WORDS = 2;
// Match lib/engine/asset/format/fume.odin: a brick is 4 voxels a side, with 5 samples a side of 4 bits in 64 bytes, and a
// group is 4 x 4 x 2 bricks.
static const uint FUME_BRICK_BYTES = 64;
static const float FUME_CODE_MAX = 15;
static const uint3 FUME_GROUP_VOXELS = uint3(16, 16, 8);

// Matches Fume_Record in lib/engine/render/fumes.odin: a renderer that the view draws, relative to its camera.
// to_grid's rows take a place relative to the camera to the shown frame's grid, in voxels from its corner lattice
// point. grid_min and grid_max are the frame's box in that grid. groups, bricks, ranges and occlusion are where its parts
// are in the pool, in bytes, and extent its groups on each axis. extinction is per meter of the world at a density of 1,
// and voxel the frame's voxel in meters of the world.
struct Fume_Record {
	float4 to_grid[3];
	float3 grid_min;
	uint groups;
	float3 grid_max;
	uint bricks;
	uint3 extent;
	uint ranges;
	uint occlusion;
	float density_max;
	float extinction;
	float voxel;
	float3 albedo;
	float anisotropy;
};

Fume_Record load_fume_record(uint records, uint offset, uint index) {
	return cn_buffer(records).Load<Fume_Record>(offset + index * sizeof(Fume_Record));
}

// fume_grid_point is a place relative to the camera in a record's grid.
float3 fume_grid_point(Fume_Record r, float3 p) {
	float4 q = float4(p, 1);
	return float3(dot(r.to_grid[0], q), dot(r.to_grid[1], q), dot(r.to_grid[2], q));
}

// fume_grid_direction is a direction in the world in a record's grid: how far a meter along it goes there.
float3 fume_grid_direction(Fume_Record r, float3 d) {
	return float3(dot(r.to_grid[0].xyz, d), dot(r.to_grid[1].xyz, d), dot(r.to_grid[2].xyz, d));
}

// fume_ray_box is where a ray, origin + t * direction in a record's grid, is inside the record's box: from x to y, and
// none when x >= y.
float2 fume_ray_box(Fume_Record r, float3 origin, float3 direction) {
	// A direction of 0 on an axis keeps its sign, so the slab of that axis is all of the ray or none of it.
	float3 inverse = 1 / select(abs(direction) > 1e-20, direction, select(direction < 0, -1e-20, 1e-20));
	float3 a = (r.grid_min - origin) * inverse;
	float3 b = (r.grid_max - origin) * inverse;
	float3 low = min(a, b);
	float3 high = max(a, b);
	return float2(max(max(low.x, low.y), low.z), min(min(high.x, high.y), high.z));
}

// brick_pair is the codes of a brick's sample first and of its neighbor along x, first + 1. The two are 8 bits, which
// cross a word when first is the last sample of its word, so they are a Load2. The brick starts at base.
float2 brick_pair(ByteAddressBuffer pool, uint base, uint first) {
	uint2 words = pool.Load2(base + (first >> 3) * 4);
	uint shift = (first & 7) * 4;
	uint bits = shift == 28 ? (words.x >> 28) | (words.y << 4) : words.x >> shift;
	return float2(bits & 0xf, (bits >> 4) & 0xf);
}

// brick_range is a brick's minimum and maximum, as shares of the sequence's largest density: 2 bytes at its index in the
// array beside the bricks, each on a square-root scale (as fume_range_value in lib/engine/asset/format/fume.odin).
float2 brick_range(ByteAddressBuffer pool, uint ranges, uint index) {
	uint pair = pool.Load(ranges + (index >> 1) * 4) >> ((index & 1) * 16);
	float2 b = float2(pair & 0xff, (pair >> 8) & 0xff) / 255;
	return b * b;
}

// fume_density is a record's frame's density at v, in voxels from the corner lattice point of its grid: 0 outside the
// grid and in a brick that the frame does not have, and otherwise a trilinear lookup inside one brick. One load for the
// group, four for the brick's pairs of samples, and one for its range, as fume_brick_at and fume_sample in
// lib/engine/asset/format/fume.odin read it.
float fume_density(ByteAddressBuffer pool, Fume_Record f, float3 v) {
	// Written so that a point that is not a number is outside.
	if (!(all(v >= 0) && all(v < float3(f.extent * FUME_GROUP_VOXELS)))) {
		return 0;
	}
	uint3 brick = uint3(v) >> 2;
	uint3 group = brick >> uint3(2, 2, 1);
	uint2 entry = pool.Load2(f.groups + 8 * (group.x + f.extent.x * (group.y + f.extent.y * group.z)));
	uint bit = (brick.x & 3) | (brick.y & 3) << 2 | (brick.z & 1) << 4;
	if ((entry.x >> bit & 1) == 0) {
		return 0;
	}
	uint index = entry.y + countbits(entry.x & ((1u << bit) - 1));
	uint base = f.bricks + FUME_BRICK_BYTES * index;
	// In [0, 4) on each axis of the brick, whose 5 samples a side reach the next brick's first.
	float3 p = v - float3(brick << 2);
	uint3 i = min(uint3(p), 3);
	uint first = i.x + 5 * i.y + 25 * i.z;
	float2 a = brick_pair(pool, base, first);
	float2 b = brick_pair(pool, base, first + 5);
	float2 c = brick_pair(pool, base, first + 25);
	float2 d = brick_pair(pool, base, first + 30);
	float3 t = p - float3(i);
	float code = lerp(lerp(lerp(a.x, a.y, t.x), lerp(b.x, b.y, t.x), t.y), lerp(lerp(c.x, c.y, t.x), lerp(d.x, d.y, t.x), t.y), t.z);
	float2 range = brick_range(pool, f.ranges, index);
	return lerp(range.x, range.y, code / FUME_CODE_MAX) * f.density_max;
}

#endif
