// Ambient occlusion's depth (see docs/rendering/ambient-occlusion.md#ambient-occlusion): the prepass's depth as view depth, and four
// levels below it, each half the size of the one above. gtao.hlsl reads a step far from its pixel from a smaller
// level, where one texel stands for the area around it. With the prepass's marks, each level has an untraced level
// beside it: the share of each texel whose surface the ray scene does not have (see
// docs/rendering/ambient-occlusion.md#what-the-rays-trace). After XeGTAO's XeGTAO_PrefilterDepths16x16 (Copyright (C)
// 2016-2021, Intel Corporation; SPDX-License-Identifier: MIT).
#include "cinnabar.hlsli"
#include "view_projection.hlsli"
#include "queue_depth.hlsli"

// Matches Ao_Depth_Constants in lib/engine/render/ambient_occlusion.odin. levels and level4 are the five levels'
// storage views. A view model's pixel stores its depth negated, from the view model's near plane. marks is the
// prepass's roughness target plus 1, whose g is 1 where the ray scene does not have the surface, or 0 for a view
// without the untraced levels, and untraced and untraced4 are those levels' storage views.
struct Depth_Constants {
	uint4 levels;
	uint level4;
	uint depth;
	uint stencil;
	float radius;
	uint2 size;
	// The near and the far plane of the camera's projection, and of the view model's: a far plane of 0 is a perspective
	// projection's.
	float near;
	float view_model_near;
	float far;
	float view_model_far;
	uint marks;
	uint untraced4;
	uint4 untraced;
};
CN_PASS_CONSTANTS(Depth_Constants, constants);

// Matches VIEW_MODEL_STENCIL in lib/engine/render/renderer.odin.
static const uint VIEW_MODEL_STENCIL = 1;
// A level's texel weighs the depths below it within this share of the radius of the farthest of them.
static const float FILTER_FALLOFF_SHARE = 0.75;

groupshared float level_scratch[8][8];
groupshared float untraced_scratch[8][8];

// view_depth is a pixel's view depth, negated for the view model. Off the screen it is the edge's.
float view_depth(int2 pixel) {
	pixel = clamp(pixel, 0, int2(constants.size) - 1);
	float depth = cn_texture(constants.depth).Load(int3(pixel, 0)).r;
	bool view_model = (load_stencil(constants.stencil, pixel) & VIEW_MODEL_STENCIL) != 0;
	float4 projection = view_model ? float4(0, 0, constants.view_model_near, constants.view_model_far) : float4(0, 0, constants.near, constants.far);
	float z = view_z(projection, depth);
	return view_model ? -z : z;
}

// untraced_at is whether the ray scene does not have a pixel's surface, from 0 to 1. Off the screen it is the edge's.
float untraced_at(int2 pixel) {
	pixel = clamp(pixel, 0, int2(constants.size) - 1);
	return cn_texture(constants.marks - 1).Load(int3(pixel, 0)).g;
}

// A level's texel: its view depth, negated for the view model, and the share of it that the ray scene does not have.
struct Level_Texel {
	float z;
	float untraced;
};

// filter is one texel of a level from the four below it. Each weighs by how near it is to the farthest of them, so a
// texel takes the surface behind rather than a thin one in front, which would occlude more than it does. The world's
// depths count over the view model's, which is negative, unless all four are the view model's. The untraced share is
// the four's, weighed alike, so it is the share of the surface that the depth stands for.
Level_Texel filter(float4 z, float4 untraced) {
	bool4 world = z > 0;
	bool any_world = any(world);
	float4 depth = abs(z);
	float4 counts = any_world ? float4(world) : float4(1, 1, 1, 1);
	float farthest = max(max(depth.x * counts.x, depth.y * counts.y), max(depth.z * counts.z, depth.w * counts.w));
	float falloff_range = FILTER_FALLOFF_SHARE * constants.radius;
	float falloff_from = constants.radius * (1 - FILTER_FALLOFF_SHARE);
	float falloff_mul = -1 / falloff_range;
	float falloff_add = falloff_from / falloff_range + 1;
	float4 weights = saturate((farthest - depth) * falloff_mul + falloff_add) * counts;
	float total = max(dot(weights, float4(1, 1, 1, 1)), 1e-5);
	float result = dot(weights, depth) / total;
	Level_Texel t;
	t.z = any_world ? result : -result;
	t.untraced = dot(weights, untraced) / total;
	return t;
}

// store writes a texel of a level, and with marked, of its untraced level.
void store(uint index, uint untraced_index, uint level, uint2 texel, Level_Texel t, bool marked) {
	uint2 size = (constants.size + (1u << level) - 1) >> level;
	if (all(texel < size)) {
		cn_rw_texture(index)[texel] = t.z;
		if (marked) {
			cn_rw_texture(untraced_index)[texel] = t.untraced;
		}
	}
}

// build_levels writes a group's texels of each level, and with marked, of each untraced level. Each group covers 16x16
// pixels and each thread a 2x2 quad: the thread writes level 0's four texels and level 1's one, and every second
// thread, then every fourth and every eighth, combines four of the level above from the group's scratch.
void build_levels(uint3 id, uint3 group_thread, bool marked) {
	int2 base = int2(id.xy) * 2;
	int2 corners[4] = {base, base + int2(1, 0), base + int2(0, 1), base + int2(1, 1)};
	float4 z;
	float4 untraced = 0;
	[unroll] for (uint k = 0; k < 4; k++) {
		z[k] = view_depth(corners[k]);
		if (marked) {
			untraced[k] = untraced_at(corners[k]);
		}
		Level_Texel t = {z[k], untraced[k]};
		store(constants.levels.x, constants.untraced.x, 0, uint2(corners[k]), t, marked);
	}

	Level_Texel level1 = filter(z, untraced);
	store(constants.levels.y, constants.untraced.y, 1, id.xy, level1, marked);
	level_scratch[group_thread.x][group_thread.y] = level1.z;
	if (marked) {
		untraced_scratch[group_thread.x][group_thread.y] = level1.untraced;
	}
	GroupMemoryBarrierWithGroupSync();

	uint4 indices = uint4(constants.levels.zw, constants.level4, 0);
	uint4 untraced_indices = uint4(constants.untraced.zw, constants.untraced4, 0);
	[unroll] for (uint level = 2; level <= 4; level++) {
		// The level above's texels are this many threads apart in the scratch: level 1's are at every thread.
		uint stride = 1u << (level - 2);
		bool active = all(group_thread.xy % (stride * 2) == 0);
		Level_Texel result = (Level_Texel)0;
		if (active) {
			uint2 t = group_thread.xy;
			float4 above = float4(level_scratch[t.x][t.y], level_scratch[t.x + stride][t.y], level_scratch[t.x][t.y + stride], level_scratch[t.x + stride][t.y + stride]);
			float4 above_untraced = 0;
			if (marked) {
				above_untraced = float4(untraced_scratch[t.x][t.y], untraced_scratch[t.x + stride][t.y], untraced_scratch[t.x][t.y + stride], untraced_scratch[t.x + stride][t.y + stride]);
			}
			result = filter(above, above_untraced);
			store(indices[level - 2], untraced_indices[level - 2], level, id.xy / (stride * 2), result, marked);
		}
		GroupMemoryBarrierWithGroupSync();
		if (active) {
			level_scratch[group_thread.x][group_thread.y] = result.z;
			if (marked) {
				untraced_scratch[group_thread.x][group_thread.y] = result.untraced;
			}
		}
		GroupMemoryBarrierWithGroupSync();
	}
}

[numthreads(8, 8, 1)]
void cs_main(uint3 id : SV_DispatchThreadID, uint3 group_thread : SV_GroupThreadID) {
	// The marks are the same for the whole dispatch, so every thread takes the same path to the barriers.
	[branch] if (constants.marks != 0) {
		build_levels(id, group_thread, true);
	} else {
		build_levels(id, group_thread, false);
	}
}
