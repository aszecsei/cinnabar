// The world probes' grid (see docs/rendering/global-illumination.md#world-probes): camera-following clipmap levels of
// probes in world space, each level a box of PROBE_GRID probes, twice as far apart as the level before. A probe keeps
// an octahedral tile of the radiance that reaches it from each direction, the cosine-weighted mean of that radiance
// around each direction, and the mean distance and squared distance to what its rays hit, for visibility. A probe's
// storage is its world cell modulo the grid, so a level that follows the camera keeps every probe where it was, and a
// render-origin rebase moves nothing. sample_probes reads them at a point.
#ifndef GI_PROBES_HLSLI
#define GI_PROBES_HLSLI

#include "ambient.hlsli"
#include "cinnabar.hlsli"

// Match GI_PROBE_GRID, GI_PROBE_INTERIOR, GI_PROBE_TILE and MAX_PROBE_LEVELS in lib/engine/render/gi_probes.odin.
static const int3 PROBE_GRID = int3(32, 16, 32);
static const uint PROBE_COUNT = 32 * 16 * 32;
static const uint PROBE_INTERIOR = 6;
static const uint PROBE_TILE = 8;
static const uint MAX_PROBE_LEVELS = 4;
// A probe's state: how many updates it has had, at most 255, 0 for none since it was reset, and above
// PROBE_BACKFACES_SHIFT the share of its rays that hit back faces, over its updates, as 16 bits.
static const uint PROBE_UPDATES_MASK = 0xff;
static const uint PROBE_BACKFACES_SHIFT = 16;
// A probe counts fully while at most PROBE_OPEN_BACKFACES of its rays hit back faces, and not at all from
// PROBE_SHUT_BACKFACES, where it is inside geometry. Between them it fades, as a probe on a wall's corner has a quarter
// of its rays in the wall: a limit there would turn it on and off from update to update, and the light around it with it.
static const float PROBE_OPEN_BACKFACES = 0.2;
static const float PROBE_SHUT_BACKFACES = 0.3;

// Matches Probe_Level in lib/engine/render/gi_probes.odin: the level's first probe relative to the camera in xyz and
// its spacing in w, the storage of its first probe, and how far its box moved this frame, in probes.
struct Probe_Level {
	float4 min;
	int4 phase;
	int4 delta;
};

// Matches Probe_Grid in lib/engine/render/gi_probes.odin: the levels, the rays' rotation this frame, and the probes'
// textures and states, for reading and, in the update and the reset, for writing, with the frame's updated probes in
// jobs, each its level above 24 bits and its storage below. radiance_max is the most pre-exposed luminance that a
// ray's light keeps in the update. irradiance_hit is the irradiance without the light of the GI's listed emitters,
// which the hits read, since they sample those emitters themselves (see gi_hit_light.hlsli).
struct Probe_Grid {
	Probe_Level levels[MAX_PROBE_LEVELS];
	float4 rotation[3];
	uint level_count;
	uint radiance;
	uint irradiance;
	uint states;
	uint radiance_out;
	uint irradiance_out;
	uint states_out;
	uint sampler_index;
	uint rays;
	uint jobs;
	uint jobs_offset;
	uint job_count;
	float hysteresis;
	float bias;
	float radiance_max;
	uint irradiance_hit;
	uint irradiance_hit_out;
	uint3 padding;
};

Probe_Grid load_probe_grid(uint buffer, uint offset) {
	return cn_buffer(buffer).Load<Probe_Grid>(offset);
}

int3 probe_wrap(int3 v) {
	return ((v % PROBE_GRID) + PROBE_GRID) % PROBE_GRID;
}

// probe_storage is the storage of the probe at a place in a level's box.
uint probe_storage(Probe_Level level, int3 cell) {
	int3 s = probe_wrap(cell + level.phase.xyz);
	return uint(s.x + s.y * PROBE_GRID.x + s.z * PROBE_GRID.x * PROBE_GRID.y);
}

// probe_cell is the place in a level's box of the probe at a storage.
int3 probe_cell(Probe_Level level, uint storage) {
	int3 s = int3(storage % PROBE_GRID.x, (storage / PROBE_GRID.x) % PROBE_GRID.y, storage / (PROBE_GRID.x * PROBE_GRID.y));
	return probe_wrap(s - level.phase.xyz);
}

float3 probe_position(Probe_Level level, int3 cell) {
	return level.min.xyz + float3(cell) * level.min.w;
}

// A probe's rays reach this far: twice its level's box.
float probe_distance(Probe_Level level) {
	return level.min.w * PROBE_GRID.x * 2;
}

// The first texel of a probe's tile in the atlas, whose border is a texel wide.
uint2 probe_tile(uint level, uint storage) {
	uint x = storage % PROBE_GRID.x;
	uint y = (storage / PROBE_GRID.x) % PROBE_GRID.y;
	uint z = storage / (PROBE_GRID.x * PROBE_GRID.y);
	return uint2(x + y * PROBE_GRID.x, z + level * PROBE_GRID.z) * PROBE_TILE;
}

uint probe_state_index(uint level, uint storage) {
	return (level * PROBE_COUNT + storage) * 4;
}

// probe_backfaces is the share of a probe's rays that hit back faces, over its updates.
float probe_backfaces(uint state) {
	return float(state >> PROBE_BACKFACES_SHIFT) / 65535.0;
}

// probe_openness is how much a probe counts by its state, from 0 to 1: nothing before its first update, or inside
// geometry.
float probe_openness(uint state) {
	if ((state & PROBE_UPDATES_MASK) == 0) {
		return 0;
	}
	return saturate((PROBE_SHUT_BACKFACES - probe_backfaces(state)) / (PROBE_SHUT_BACKFACES - PROBE_OPEN_BACKFACES));
}

float2 probe_octahedral(float3 n) {
	n /= abs(n.x) + abs(n.y) + abs(n.z);
	float2 p = n.xy;
	if (n.z < 0) {
		float2 sign_xy = float2(p.x >= 0 ? 1 : -1, p.y >= 0 ? 1 : -1);
		p = (1 - abs(p.yx)) * sign_xy;
	}
	return p;
}

float3 probe_unfold(float2 p) {
	float3 n = float3(p, 1 - abs(p.x) - abs(p.y));
	if (n.z < 0) {
		float2 sign_xy = float2(n.x >= 0 ? 1 : -1, n.y >= 0 ? 1 : -1);
		n.xy = (1 - abs(n.yx)) * sign_xy;
	}
	return normalize(n);
}

// probe_ray_direction is a probe's ray: a spherical Fibonacci point, turned by the frame's rotation, so each update
// sees new directions.
float3 probe_ray_direction(Probe_Grid grid, uint ray) {
	float golden = 2.39996323;
	float z = 1 - (2 * ray + 1) / float(grid.rays);
	float r = sqrt(saturate(1 - z * z));
	float phi = ray * golden;
	float3 d = float3(r * cos(phi), r * sin(phi), z);
	return normalize(float3(dot(grid.rotation[0].xyz, d), dot(grid.rotation[1].xyz, d), dot(grid.rotation[2].xyz, d)));
}

// interior_of is the interior texel that a texel of a tile shows: itself, or for the border, the interior texel
// across the octahedron's fold.
int2 interior_of(int2 t) {
	int last = PROBE_INTERIOR - 1;
	int2 i = t - 1;
	if (i.x < 0 || i.x > last) {
		i.y = last - i.y;
		i.x = clamp(i.x, 0, last);
	}
	if (i.y < 0 || i.y > last) {
		i.x = last - i.x;
		i.y = clamp(i.y, 0, last);
	}
	return clamp(i, 0, last);
}

// probe_uv is where a direction is in a probe's tile, in the atlas's UV, for a bilinear sample within its interior.
float2 probe_uv(Probe_Grid grid, uint level, uint storage, float3 direction) {
	uint width, height;
	cn_texture(grid.radiance).GetDimensions(width, height);
	float2 texel = float2(probe_tile(level, storage)) + 1 + (probe_octahedral(direction) * 0.5 + 0.5) * PROBE_INTERIOR;
	return texel / float2(width, height);
}

// Probe_Corner is one of the eight probes around a point in a level, as sample_level weighs it: where it is kept, the
// direction from it to the point, and its weight without the facing term, which is the normal's: its trilinear weight
// times its openness and whether it can see the point. near is whether the point is at the probe, where the facing term
// takes the normal for the direction. The visibility there does not depend on the direction: the point is nearer the
// probe than its rays' mean distance along any direction.
struct Probe_Corner {
	uint storage;
	float3 toward;
	float weight;
	bool near;
};

// probe_corner is corner c, 0 to 7, of the probes around a point in level l: base is the first corner's place in the
// level's box, and f the point's place between the corners. A probe counts by its trilinear weight, by its openness, and
// by whether it can see the point, from the mean and the variance of its rays' distances toward it (Chebyshev). It is
// false for a probe that was never updated, or is inside geometry, which does not count.
bool probe_corner(Probe_Grid grid, uint l, int3 base, float3 f, uint c, float3 p, out Probe_Corner corner) {
	Probe_Level level = grid.levels[l];
	int3 offset = int3(c & 1, (c >> 1) & 1, c >> 2);
	int3 cell = base + offset;
	corner.storage = probe_storage(level, cell);
	corner.toward = 0;
	corner.weight = 0;
	corner.near = false;
	float openness = probe_openness(cn_buffer(grid.states).Load(probe_state_index(l, corner.storage)));
	if (openness <= 0) {
		return false;
	}
	float3 to_point = p - probe_position(level, cell);
	float distance = length(to_point);
	corner.near = distance <= 1e-4;
	corner.toward = corner.near ? float3(0, 0, 1) : to_point / distance;
	float3 w3 = lerp(1 - f, f, float3(offset));
	corner.weight = w3.x * w3.y * w3.z * openness;
	SamplerState s = cn_sampler(grid.sampler_index);
	float2 moments_uv = probe_uv(grid, l, corner.storage, corner.toward);
	float mean = cn_texture(grid.radiance).SampleLevel(s, moments_uv, 0).a;
	float square = cn_texture(grid.irradiance).SampleLevel(s, moments_uv, 0).a;
	if (distance > mean) {
		float variance = abs(square - mean * mean);
		float d = distance - mean;
		float chebyshev = variance / max(variance + d * d, 1e-6);
		corner.weight *= max(chebyshev * chebyshev * chebyshev, 0.02);
	}
	return true;
}

// probe_facing is how much a corner counts for a surface with a normal n: less where the probe is behind the surface.
float probe_facing(Probe_Corner corner, float3 n) {
	float3 toward = corner.near ? n : corner.toward;
	float facing = (dot(-toward, n) + 1) * 0.5;
	return facing * facing + 0.05;
}

// sample_level is one level's light at a point p relative to the camera with a normal n: the radiance arriving from
// direction, or the cosine-weighted mean radiance around n. The eight probes around p each count as probe_corner and
// probe_facing weigh them. It is false when no probe counts.
bool sample_level(Probe_Grid grid, uint l, float3 p, float3 n, float3 direction, bool radiance, out float3 light) {
	light = 0;
	Probe_Level level = grid.levels[l];
	float spacing = level.min.w;
	// The point moves off its surface, so the probes behind it on the surface do not see it in their own shadow.
	float3 biased = p + n * grid.bias * spacing;
	float3 u = (biased - level.min.xyz) / spacing;
	if (any(u < 0) || any(u > float3(PROBE_GRID - 1))) {
		return false;
	}
	int3 base = min(int3(floor(u)), PROBE_GRID - 2);
	float3 f = saturate(u - float3(base));
	Texture2D<float4> values = cn_texture(radiance ? grid.radiance : grid.irradiance);
	SamplerState s = cn_sampler(grid.sampler_index);
	float3 sum = 0;
	float total = 0;
	[unroll] for (uint c = 0; c < 8; c++) {
		Probe_Corner corner;
		if (!probe_corner(grid, l, base, f, c, biased, corner)) {
			continue;
		}
		float weight = max(corner.weight * probe_facing(corner, n), 1e-6);
		sum += values.SampleLevel(s, probe_uv(grid, l, corner.storage, radiance ? direction : n), 0).rgb * weight;
		total += weight;
	}
	if (total < 1e-5) {
		return false;
	}
	light = sum / total;
	return true;
}

// sample_probes is the probes' light at a point relative to the camera: the finest level whose box holds it, blended
// into the next one over its outermost probe, so the levels meet without a seam. It is false outside every level, or
// where no probe counts; the caller then takes the ambient light.
bool sample_probes(Probe_Grid grid, float3 p, float3 n, float3 direction, bool radiance, out float3 light) {
	light = 0;
	for (uint l = 0; l < grid.level_count; l++) {
		Probe_Level level = grid.levels[l];
		float3 u = (p - level.min.xyz) / level.min.w;
		float3 inside = min(u, float3(PROBE_GRID - 1) - u);
		float edge = min(inside.x, min(inside.y, inside.z));
		if (edge < 0) {
			continue;
		}
		float3 here;
		if (!sample_level(grid, l, p, n, direction, radiance, here)) {
			continue;
		}
		float fade = saturate(edge - 1);
		float3 next;
		if (fade < 1 && l + 1 < grid.level_count && sample_level(grid, l + 1, p, n, direction, radiance, next)) {
			here = lerp(next, here, fade);
		}
		light = here;
		return true;
	}
	return false;
}

// The six axes along which a point in a medium takes the probes' irradiance: +x, -x, +y, -y, +z and -z, the order of
// ambient_fit.
static const float3 PROBE_AXES[6] = {float3(1, 0, 0), float3(-1, 0, 0), float3(0, 1, 0), float3(0, -1, 0), float3(0, 0, 1), float3(0, 0, -1)};

// sample_level_axes is sample_level's irradiance along the six axes at a point p that is on no surface, so without the
// bias, with one walk of the level's eight probes: their states, places and visibility are the same for every axis, and
// only the facing term and the texel are each axis's. It gives the axes that the level answers, as bits in the order
// of PROBE_AXES; light along any other is 0.
uint sample_level_axes(Probe_Grid grid, uint l, float3 p, out float3 light[6]) {
	// Each axis's weighted irradiance, with its total weight in w.
	float4 sum[6];
	[unroll] for (uint a = 0; a < 6; a++) {
		sum[a] = 0;
	}
	Probe_Level level = grid.levels[l];
	float3 u = (p - level.min.xyz) / level.min.w;
	if (all(u >= 0) && all(u <= float3(PROBE_GRID - 1))) {
		int3 base = min(int3(floor(u)), PROBE_GRID - 2);
		float3 f = saturate(u - float3(base));
		Texture2D<float4> irradiance = cn_texture(grid.irradiance);
		SamplerState s = cn_sampler(grid.sampler_index);
		[unroll] for (uint c = 0; c < 8; c++) {
			Probe_Corner corner;
			if (!probe_corner(grid, l, base, f, c, p, corner)) {
				continue;
			}
			[unroll] for (uint a = 0; a < 6; a++) {
				float weight = max(corner.weight * probe_facing(corner, PROBE_AXES[a]), 1e-6);
				sum[a] += float4(irradiance.SampleLevel(s, probe_uv(grid, l, corner.storage, PROBE_AXES[a]), 0).rgb, 1) * weight;
			}
		}
	}
	uint answered = 0;
	[unroll] for (uint b = 0; b < 6; b++) {
		bool here = sum[b].w >= 1e-5;
		answered |= here ? 1u << b : 0;
		light[b] = here ? sum[b].rgb / sum[b].w : 0;
	}
	return answered;
}

// sample_probes_axes is sample_probes' irradiance along the six axes at a point that is on no surface, without the bias.
// Each axis takes the levels as sample_probes does, the finest that answers it blended into the next, and each level's
// probes are walked once for all six. It gives the axes that are answered, as sample_level_axes does.
uint sample_probes_axes(Probe_Grid grid, float3 p, out float3 light[6]) {
	[unroll] for (uint a = 0; a < 6; a++) {
		light[a] = 0;
	}
	uint answered = 0;
	for (uint l = 0; l < grid.level_count && answered != 0x3f; l++) {
		Probe_Level level = grid.levels[l];
		float3 u = (p - level.min.xyz) / level.min.w;
		float3 inside = min(u, float3(PROBE_GRID - 1) - u);
		float edge = min(inside.x, min(inside.y, inside.z));
		if (edge < 0) {
			continue;
		}
		float3 here[6];
		uint fresh = sample_level_axes(grid, l, p, here) & ~answered;
		if (fresh == 0) {
			continue;
		}
		[unroll] for (uint b = 0; b < 6; b++) {
			if ((fresh & (1u << b)) != 0) {
				light[b] = here[b];
			}
		}
		answered |= fresh;
		float fade = saturate(edge - 1);
		if (fade < 1 && l + 1 < grid.level_count) {
			float3 next[6];
			uint blend = sample_level_axes(grid, l + 1, p, next) & fresh;
			[unroll] for (uint c = 0; c < 6; c++) {
				if ((blend & (1u << c)) != 0) {
					light[c] = lerp(next[c], light[c], fade);
				}
			}
		}
	}
	return answered;
}

// probe_ambient is the world probes' light at a point that is on no surface, such as a point in the fog, as the linear
// form that ambient_light takes: their irradiance along the six axes, fitted by least squares (ambient_fit). An axis that
// no probe answers takes fallback's light along it. It is false where no axis is answered, and fit is then fallback.
bool probe_ambient(Probe_Grid grid, float3 p, float4 fallback[4], out float4 fit[4]) {
	float3 light[6];
	uint answered = sample_probes_axes(grid, p, light);
	if (answered == 0) {
		fit = fallback;
		return false;
	}
	[unroll] for (uint a = 0; a < 6; a++) {
		if ((answered & (1u << a)) == 0) {
			light[a] = ambient_light(fallback, PROBE_AXES[a]);
		}
	}
	ambient_fit(light, fit);
	return true;
}

#endif
