// What the fumes' passes share (see docs/rendering/fumes.md#the-march): a view's records and its tiles, which
// lib/engine/render/fumes.odin writes, and a frame's density in the pool, which the fume stream pass decompressed there
// (see docs/content/kinds/fumes.md#a-frames-data).
#ifndef FUME_COMMON_HLSLI
#define FUME_COMMON_HLSLI

#include "cinnabar.hlsli"

// Match FUME_TILE and FUME_TILE_WORDS in lib/engine/render/fumes.odin: a tile is FUME_TILE pixels a side, so an 8x8 group
// is in one tile, and it has a bit for each of a view's records in its FUME_TILE_WORDS words, x fastest.
static const uint FUME_TILE = 32;
static const uint FUME_TILE_WORDS = 2;
// Match lib/engine/asset/format/fume.odin: a brick is 4 voxels a side, with 5 samples a side of 4 bits in 64 bytes, a
// group is 4 x 4 x 2 bricks, and a byte of occlusion covers a block of 2 x 2 x 4 groups, 32 voxels a side.
static const uint FUME_BRICK_BYTES = 64;
static const float FUME_CODE_MAX = 15;
static const uint3 FUME_GROUP_VOXELS = uint3(16, 16, 8);
static const float FUME_BLOCK_VOXELS = 32;
// Match FUME_EMISSION_SAMPLES in lib/engine/asset/format/fume.odin: an emission curve's row has this many samples, a
// float4 each.
static const uint FUME_EMISSION_SAMPLES = 64;
// Farther than any ray goes.
static const float FAR_AWAY = 3.0e38;

// Matches Fume_Record in lib/engine/render/fumes.odin: a renderer that the view draws, relative to its camera.
// to_grid's rows take a place relative to the camera to the shown frame's grid, in voxels from its corner lattice
// point. grid_min and grid_max are the frame's box in that grid. groups, bricks, ranges and occlusion are where its parts
// are in the pool, in bytes, and extent its groups on each axis. extinction is per meter of the world at a density of 1,
// and voxel the frame's voxel in meters of the world. blocks is the occlusion's blocks on each axis, and density the
// renderer's, which the occlusion is raised to. A frame with emission has its emission's bricks and their ranges in the
// pool at emission and emission_ranges, and its curve's row in the records' buffer at emission_curve, which is 0 for a
// record without emission.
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
	uint3 blocks;
	float density;
	uint emission;
	uint emission_ranges;
	uint emission_curve;
	uint padding;
};

// Fume_Ambient is a record's ambient light where it is, as ambient_light takes it, which fume_ambient.hlsl writes for each
// of a view's records. Matches FUME_AMBIENT_BYTES in lib/engine/render/fumes.odin.
struct Fume_Ambient {
	float4 light[4];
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

// fume_world_point is the place relative to the camera of a point of a record's grid, the inverse of fume_grid_point:
// to_grid's rows are at right angles, each an axis of the renderer's over its scale and the voxel.
float3 fume_world_point(Fume_Record r, float3 v) {
	float3 p = 0;
	[unroll] for (uint k = 0; k < 3; k++) {
		float3 row = r.to_grid[k].xyz;
		p += row * ((v[k] - r.to_grid[k].w) / dot(row, row));
	}
	return p;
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

// Fume_Brick_Place is where a point of a record's grid is in its frame's bricks: the brick's index among the frame's,
// the first of the 8 samples around the point, and the point's place between them. found is false outside the grid and
// in a brick that the frame does not have.
struct Fume_Brick_Place {
	bool found;
	uint index;
	uint first;
	float3 t;
};

// fume_brick_place finds the brick of a record's frame at v, in voxels from the corner lattice point of its grid, as
// fume_brick_at in lib/engine/asset/format/fume.odin finds it: one load for the group.
Fume_Brick_Place fume_brick_place(ByteAddressBuffer pool, Fume_Record f, float3 v) {
	Fume_Brick_Place b = (Fume_Brick_Place)0;
	// Written so that a point that is not a number is outside.
	if (!(all(v >= 0) && all(v < float3(f.extent * FUME_GROUP_VOXELS)))) {
		return b;
	}
	uint3 brick = uint3(v) >> 2;
	uint3 group = brick >> uint3(2, 2, 1);
	uint2 entry = pool.Load2(f.groups + 8 * (group.x + f.extent.x * (group.y + f.extent.y * group.z)));
	uint bit = (brick.x & 3) | (brick.y & 3) << 2 | (brick.z & 1) << 4;
	if ((entry.x >> bit & 1) == 0) {
		return b;
	}
	b.found = true;
	b.index = entry.y + countbits(entry.x & ((1u << bit) - 1));
	// In [0, 4) on each axis of the brick, whose 5 samples a side reach the next brick's first.
	float3 p = v - float3(brick << 2);
	uint3 i = min(uint3(p), 3);
	b.first = i.x + 5 * i.y + 25 * i.z;
	b.t = p - float3(i);
	return b;
}

// fume_brick_share is a channel's trilinear lookup inside the brick at a place, as a share of the channel's largest
// value: the density's with the record's bricks and ranges, or the emission's with its own. Four loads for the brick's
// pairs of samples, and one for its range, as fume_sample in lib/engine/asset/format/fume.odin reads it.
float fume_brick_share(ByteAddressBuffer pool, uint bricks, uint ranges, Fume_Brick_Place b) {
	uint base = bricks + FUME_BRICK_BYTES * b.index;
	float2 p = brick_pair(pool, base, b.first);
	float2 q = brick_pair(pool, base, b.first + 5);
	float2 r = brick_pair(pool, base, b.first + 25);
	float2 s = brick_pair(pool, base, b.first + 30);
	float3 t = b.t;
	float code = lerp(lerp(lerp(p.x, p.y, t.x), lerp(q.x, q.y, t.x), t.y), lerp(lerp(r.x, r.y, t.x), lerp(s.x, s.y, t.x), t.y), t.z);
	float2 range = brick_range(pool, ranges, b.index);
	return lerp(range.x, range.y, code / FUME_CODE_MAX);
}

// fume_density is a record's frame's density at v, in voxels from the corner lattice point of its grid: 0 outside the
// grid and in a brick that the frame does not have, and otherwise a trilinear lookup inside one brick.
float fume_density(ByteAddressBuffer pool, Fume_Record f, float3 v) {
	Fume_Brick_Place b = fume_brick_place(pool, f, v);
	return b.found ? fume_brick_share(pool, f.bricks, f.ranges, b) * f.density_max : 0;
}

// fume_emission is the light that a record's frame emits at a place for each unit of its opacity: its curve's row, in
// records, at the emission's share there, linear between the row's samples. The record has emission, and the place is
// in one of its bricks.
float3 fume_emission(ByteAddressBuffer pool, ByteAddressBuffer records, Fume_Record f, Fume_Brick_Place b) {
	float x = saturate(fume_brick_share(pool, f.emission, f.emission_ranges, b)) * (FUME_EMISSION_SAMPLES - 1);
	uint i = min(uint(x), FUME_EMISSION_SAMPLES - 2);
	float3 low = asfloat(records.Load3(f.emission_curve + i * 16));
	float3 high = asfloat(records.Load3(f.emission_curve + (i + 1) * 16));
	return lerp(low, high, x - float(i));
}

// fume_group_occupied is whether a record's frame has a brick in group g of its grid.
bool fume_group_occupied(ByteAddressBuffer pool, Fume_Record f, int3 g) {
	return pool.Load(f.groups + 8 * (g.x + f.extent.x * (g.y + f.extent.y * g.z))) != 0;
}

// fume_walk is how far a ray, from start along direction in a record's grid, goes before it enters a group of the
// frame's that has a brick, by Amanatides and Woo's traversal of the groups: 0 when the group at start has one, and
// length or more when no group within length of start has one. A meter along direction is a meter along the ray, so the
// distance is the ray's. The traversal does not look inside a group, so a group with a brick anywhere stops it, and no
// density is past where it stops. As fume_walk in lib/engine/render/fumes.odin has it.
float fume_walk(ByteAddressBuffer pool, Fume_Record f, float3 start, float3 direction, float length) {
	float3 size = float3(FUME_GROUP_VOXELS);
	int3 last = int3(f.extent) - 1;
	// Held inside the grid, as a start on its face is in the group inside it.
	int3 g = clamp(int3(floor(start / size)), 0, last);
	// A direction of 0 on an axis never crosses that axis's faces.
	bool3 moves = abs(direction) > 1e-20;
	int3 step = select(direction < 0, -1, 1);
	float3 inverse = 1 / select(moves, abs(direction), 1);
	float3 next_face = (float3(g) + select(direction < 0, 0, 1)) * size;
	float3 cross_at = select(moves, (next_face - start) * select(direction < 0, -1, 1) * inverse, FAR_AWAY);
	float3 delta = select(moves, size * inverse, FAR_AWAY);
	float s = 0;
	uint most = f.extent.x + f.extent.y + f.extent.z;
	for (uint i = 0; i < most && s < length; i++) {
		if (fume_group_occupied(pool, f, g)) {
			return s;
		}
		// The axis whose face the ray crosses first, x on a tie and then y. It is a mask, not an index, since DXC puts a
		// vector that a variable indexes in memory.
		bool x_first = cross_at.x <= cross_at.y && cross_at.x <= cross_at.z;
		bool y_first = !x_first && cross_at.y <= cross_at.z;
		bool3 move = bool3(x_first, y_first, !x_first && !y_first);
		s = x_first ? cross_at.x : (y_first ? cross_at.y : cross_at.z);
		g += select(move, step, 0);
		cross_at += select(move, delta, 0);
		if (any(g < 0) || any(g > last)) {
			break;
		}
	}
	return FAR_AWAY;
}

// fume_occupied_hit is a ray's hit with a record's box, from x to y, tightened to the groups that have bricks: from the
// front until the first such group, and from the back until the last. A hit with no such group is none, x >= y. Holes
// between the first and the last stay in.
float2 fume_occupied_hit(ByteAddressBuffer pool, Fume_Record f, float3 origin, float3 direction, float2 hit) {
	if (hit.x >= hit.y) {
		return hit;
	}
	float length = hit.y - hit.x;
	float front = fume_walk(pool, f, origin + direction * hit.x, direction, length);
	if (front >= length) {
		return float2(hit.y, hit.y);
	}
	// The back's walk finds the front's group at the latest, and a walk that rounds past it keeps the whole back.
	float back = fume_walk(pool, f, origin + direction * hit.y, -direction, length - front);
	return float2(hit.x + front, back < length - front ? hit.y - back : hit.y);
}

// occlusion_byte is a record's occlusion of block b, from 0 to 1: a byte in the array at f.occlusion, x fastest.
float occlusion_byte(ByteAddressBuffer pool, Fume_Record f, uint3 b) {
	uint at = f.occlusion + b.x + f.blocks.x * (b.y + f.blocks.y * b.z);
	return float((pool.Load(at & ~3u) >> ((at & 3) * 8)) & 0xff) / 255;
}

// fume_occlusion is a record's baked occlusion at v, in voxels from the corner lattice point of its grid: the mean share
// of light that gets from there to the outside of the frame's grid. Each block's byte stands at the block's middle, and
// the lookup blends the 8 around v, which the blocks at the grid's edges are held at, as fume_occlusion_at in
// lib/engine/asset/format/fume.odin does. The cooker baked it at the asset's extinction, so the blend is raised to the
// renderer's density, which the record's extinction is multiplied by.
float fume_occlusion(ByteAddressBuffer pool, Fume_Record f, float3 v) {
	float3 last = float3(f.blocks) - 1;
	float3 u = clamp(v / FUME_BLOCK_VOXELS - 0.5, 0, last);
	uint3 i = min(uint3(u), uint3(max(last - 1, 0)));
	uint3 j = min(i + 1, f.blocks - 1);
	float3 t = u - float3(i);
	float a = lerp(occlusion_byte(pool, f, i), occlusion_byte(pool, f, uint3(j.x, i.y, i.z)), t.x);
	float b = lerp(occlusion_byte(pool, f, uint3(i.x, j.y, i.z)), occlusion_byte(pool, f, uint3(j.x, j.y, i.z)), t.x);
	float c = lerp(occlusion_byte(pool, f, uint3(i.x, i.y, j.z)), occlusion_byte(pool, f, uint3(j.x, i.y, j.z)), t.x);
	float d = lerp(occlusion_byte(pool, f, uint3(i.x, j.y, j.z)), occlusion_byte(pool, f, j), t.x);
	return pow(lerp(lerp(a, b, t.y), lerp(c, d, t.y), t.z), f.density);
}

#endif
