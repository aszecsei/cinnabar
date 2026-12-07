// The radiance cache at the GI's hits (see docs/rendering/global-illumination.md#radiance-cache): what its phases share.
// A cell is a hit's cell of World_Position at a level by its distance from the camera, with its normal's major axis. Its
// slot keeps the cell's key, a check of its whole coordinates, the frames of its last use, its last surface and its
// last light, the surface that a shaded hit gave it, and its light: what the hits' light pass gives a white diffuse
// surface at its point, its direct light over π and the world probes' hit irradiance, which a hit's albedo takes.
#ifndef GI_CACHE_HLSLI
#define GI_CACHE_HLSLI

#include "hash.hlsli"
#include "gi_translucency.hlsli"

// Matches Cache_Push in lib/engine/render/gi_cache.odin: the phase, the grid in a buffer at an offset, and for the lookup
// and the capture, a client's rays: their hits, surfaces, light and cache words, the glass that each crossed when
// transmit_valid is 1, and this frame's depth and normals, when the client's screen pass runs, which lit_valid says.
// translucency is the frame's hit table and the GI's emitters' table, which say a hit's submesh and whether it is
// listed.
struct Cache_Push {
	uint phase;
	uint grid;
	uint grid_offset;
	uint ray_count;
	uint hits;
	uint surfaces;
	uint rays;
	uint transmit;
	uint transmit_valid;
	uint cache_rays;
	uint depth;
	uint lit_valid;
	// A nested struct starts on 16 bytes in a constant buffer: this one is at 48.
	Translucency translucency;
	uint normals;
};

// Match GI_CACHE_LEVELS, GI_CACHE_KEY_BITS, GI_CACHE_REACH, GI_CACHE_SLOT_SIZE, GI_CACHE_MEAN, GI_CACHE_BUCKETS,
// GI_CACHE_NEW and GI_CACHE_PROBE_STEPS in lib/engine/render/gi_cache.odin.
static const uint CACHE_LEVELS = 4;
static const uint CACHE_KEY_BITS = 9;
static const uint CACHE_KEY_MASK = (1u << CACHE_KEY_BITS) - 1;
static const int CACHE_REACH = int(1u << (CACHE_KEY_BITS - 1));
static const uint CACHE_SLOT_SIZE = 48;
static const uint CACHE_MEAN = 4;
static const uint CACHE_BUCKETS = 32;
static const uint CACHE_NEW = CACHE_BUCKETS - 1;
// A key's slot is found within this many slots of its hash.
static const uint CACHE_PROBE_STEPS = 16;

// The words of a slot, by their byte offsets: its key, 0 for an empty slot; the check of its cell's whole coordinates,
// 0 until a hit gives it a surface; the frame that a hit last used it; the frame that a hit last took its surface for it;
// the frame of its light, 0 for none; its light for a white diffuse surface as RGB9E5; its surface's place in the cell,
// three unorm8, with its specular albedo's F0 in the high byte; its normal, folded into the octahedron as snorm16; its
// albedo as unorm8, with the roughness in the high byte; its emission as RGB9E5; how many refreshes its light's mean
// holds; and its flags.
static const uint CACHE_KEY = 0;
static const uint CACHE_CHECK = 4;
static const uint CACHE_USED = 8;
static const uint CACHE_CLAIM = 12;
static const uint CACHE_LIT = 16;
static const uint CACHE_LIGHT = 20;
static const uint CACHE_PLACE = 24;
static const uint CACHE_NORMAL = 28;
static const uint CACHE_ALBEDO = 32;
static const uint CACHE_EMISSION = 36;
static const uint CACHE_COUNT = 40;
static const uint CACHE_FLAGS = 44;
// A surface without a specular part, as a model without lighting has, which the screen pass also takes as diffuse.
static const uint CACHE_NO_SPECULAR = 1;

// A ray's cache words: the slot of the cell that it asked for, with CACHE_CAPTURE when its shaded surface goes to the
// cell, or CACHE_NONE, and the cell's check.
static const uint CACHE_NONE = ~0u;
static const uint CACHE_CAPTURE = 1u << 31;
static const uint CACHE_SLOT_MASK = CACHE_CAPTURE - 1;

// The counters, by their byte offsets: a count for each bucket, then the threshold bucket, its remainder, the list's
// count and how many the threshold's bucket gave.
static const uint CACHE_THRESHOLD = CACHE_BUCKETS * 4;
static const uint CACHE_REMAINDER = CACHE_THRESHOLD + 4;
static const uint CACHE_LISTED = CACHE_THRESHOLD + 8;
static const uint CACHE_AT_THRESHOLD = CACHE_THRESHOLD + 12;

static const float3 CACHE_LUMA = float3(0.2126, 0.7152, 0.0722);
// Matches EMITTER_MIN_LUMINANCE in lib/engine/render/gi_emitters.odin: a surface that emits as much as the emitters'
// discovery lists may be listed, so its cell is never read.
static const float CACHE_EMITTER_LUMINANCE = 1e-3;

// Matches Cache_Level in lib/engine/render/gi_cache.odin: the camera's cell at a level, its corner relative to the camera
// in xyz and the cell's size in w, its key's low bits on each axis, and the rest of it.
struct Cache_Level {
	float4 corner;
	int4 low;
	int4 high;
};

// Matches Cache_Grid in lib/engine/render/gi_cache.odin.
struct Cache_Grid {
	Cache_Level levels[CACHE_LEVELS];
	uint slots;
	uint mask;
	uint frame;
	float near;
	uint max_age;
	uint surface_age;
	uint evict_age;
	uint used_age;
	uint budget;
	uint list;
	uint counters;
	uint padding[5];
};

// cache_level_of matches cache_level_of in lib/engine/render/gi_cache.odin: the level of a hit at a distance from the
// camera.
uint cache_level_of(float distance, float near) {
	if (distance <= near) {
		return 0;
	}
	return min(uint(ceil(log2(distance / near))), CACHE_LEVELS - 1);
}

// cache_normal_bin matches cache_normal_bin in lib/engine/render/gi_cache.odin: a normal's major axis and its sign, 1 to
// 6.
uint cache_normal_bin(float3 n) {
	float3 a = abs(n);
	uint axis = a.x >= a.y && a.x >= a.z ? 0 : (a.y >= a.z ? 1 : 2);
	return 1 + axis * 2 + (n[axis] < 0 ? 1 : 0);
}

// cache_key matches cache_key in lib/engine/render/gi_cache.odin.
uint cache_key(uint level, uint bin, uint3 low) {
	low &= CACHE_KEY_MASK;
	return (level << 30) | (bin << 27) | (low.x << (2 * CACHE_KEY_BITS)) | (low.y << CACHE_KEY_BITS) | low.z;
}

uint cache_key_level(uint key) {
	return key >> 30;
}

uint cache_key_bin(uint key) {
	return (key >> 27) & 7;
}

uint3 cache_key_low(uint key) {
	return uint3(key >> (2 * CACHE_KEY_BITS), key >> CACHE_KEY_BITS, key) & CACHE_KEY_MASK;
}

// cache_check matches cache_check in lib/engine/render/gi_cache.odin.
uint cache_check(uint level, uint bin, int3 cell) {
	uint h = lowbias32(uint(cell.z) ^ ((level << 3) | bin));
	h = lowbias32(uint(cell.y) ^ h);
	h = lowbias32(uint(cell.x) ^ h);
	return h | 1;
}

// cache_cell_of matches cache_cell_of in lib/engine/render/gi_cache.odin: the whole cell of a cell relative to the
// camera's at a level, as 32 bits on each axis.
int3 cache_cell_of(Cache_Level l, int3 c) {
	return l.high.xyz * int(1u << CACHE_KEY_BITS) + l.low.xyz + c;
}

// cache_unwrap matches cache_unwrap in lib/engine/render/gi_cache.odin: the cell relative to the camera's that a key's
// low bits name, the nearest of those 2 * CACHE_REACH apart.
int3 cache_unwrap(Cache_Level l, uint3 low) {
	return ((int3(low) - l.low.xyz + CACHE_REACH) & int(CACHE_KEY_MASK)) - CACHE_REACH;
}

// cache_specular is the luminance of a cell's specular albedo along a view at n·v: its F0 by the environment BRDF's
// scale, plus its bias, as the Lit model's shade_indirect gives it (see hit_environment), or 0 for a surface without a
// specular part. The fit's bias is below 0 for a rough surface, as hit shading's saturated specular albedo is not.
float cache_specular(float f0, float roughness, float n_v, bool none) {
	if (none) {
		return 0;
	}
	float2 environment = hit_environment(roughness, n_v);
	return max(f0 * environment.x + environment.y, 0);
}

#endif
