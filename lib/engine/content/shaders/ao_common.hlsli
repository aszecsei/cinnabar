// What the ambient occlusion's searches share (see docs/rendering/ambient-occlusion.md#ambient-occlusion): gtao.hlsl, hbao.hlsl
// and ssao.hlsl each read gtao_depth.hlsl's depth levels and the prepass's normals, find a pixel's occlusion within
// the radius, and write it with the edges between surfaces for gtao_denoise.hlsl. Only the search between ao_begin
// and ao_end differs. Each search finds two occlusions from the same steps: the specular light's, by every occluder
// to the radius, and the diffuse light's, by the occluders that the global illumination's rays miss (see
// docs/rendering/ambient-occlusion.md#what-the-rays-trace). After XeGTAO's XeGTAO_MainPass and XeGTAO_CalculateEdges (Copyright (C) 2016-2021, Intel
// Corporation; SPDX-License-Identifier: MIT).
#ifndef AO_COMMON_HLSLI
#define AO_COMMON_HLSLI

#include "cinnabar.hlsli"
#include "view_projection.hlsli"
#include "blue_noise.hlsli"

// Matches Ao_Constants in lib/engine/render/ambient_occlusion.odin. The view's axes in the world turn the normals into
// view space. projection holds the camera's x and y scales and its near plane, and view_model the view model's, which
// a pixel whose depth level 0 holds negated uses. levels and level4 are the depth levels. jitter is the camera's, which
// the depth was drawn with. noise is the blue noise texture, and noise_slice its slice, which moves the noise from frame
// to frame and is 0 without temporal AA, which would average it. samples and steps are the level's search (see
// Ao_Params): GTAO's slices, HBAO's directions or SSAO's samples, and the steps of each slice or direction, which SSAO
// does not use. untraced and untraced4 are gtao_depth.hlsl's untraced levels, and reach_meters, reach_growth and
// reach_pixels are how far the occluders that the ray scene has count in the diffuse light's occlusion (see Ao_Reach).
// A reach_meters of the radius or more counts every occluder to the radius, and the untraced levels are not read.
struct Constants {
	float4 right;
	float4 up;
	float4 forward;
	float4 projection;
	float4 view_model;
	uint4 levels;
	uint level4;
	uint normals;
	uint output;
	uint edges;
	uint2 size;
	float2 jitter;
	float radius;
	float power;
	uint noise;
	uint noise_slice;
	uint samples;
	uint steps;
	uint untraced4;
	uint padding0;
	uint4 untraced;
	float reach_meters;
	float reach_growth;
	float reach_pixels;
	uint padding1;
};
CN_PASS_CONSTANTS(Constants, constants);

static const uint LEVELS = 5;
static const float PI = 3.14159265;
static const float HALF_PI = 1.5707963;
// The occluders' weight falls off over this share of the radius, toward its end.
static const float FALLOFF_SHARE = 0.615;
// The search starts this many pixels out, past the pixel's own surface.
static const float MIN_PIXELS = 1.3;
// The search reaches at most this many pixels, so a surface right at the camera does not read the whole screen.
static const float MAX_PIXELS = 256;
// A step this many pixels out reads level log2(pixels) - LEVEL_OFFSET, so each level's texel is a few times smaller
// than the gap between steps.
static const float LEVEL_OFFSET = 3.3;
// The shortest reach, in meters, for the occluders that the ray scene has.
static const float MIN_REACH = 1e-4;

float3 octahedral(float2 p) {
	float3 n = float3(p, 1 - abs(p.x) - abs(p.y));
	if (n.z < 0) {
		float2 sign_xy = float2(n.x >= 0 ? 1 : -1, n.y >= 0 ? 1 : -1);
		n.xy = (1 - abs(n.yx)) * sign_xy;
	}
	return normalize(n);
}

uint level_index(uint level) {
	return level < 4 ? constants.levels[level] : constants.level4;
}

uint untraced_index(uint level) {
	return level < 4 ? constants.untraced[level] : constants.untraced4;
}

// level_depth is a pixel's view depth from a depth level, negative for the view model. The level differs between the
// threads of a wave.
float level_depth(int2 pixel, uint level) {
	return cn_texture(NonUniformResourceIndex(level_index(level))).Load(int3(pixel >> level, 0)).r;
}

// level_at is the depth level that a step this many pixels out reads.
uint level_at(float pixels) {
	return uint(clamp(round(log2(pixels) - LEVEL_OFFSET), 0, LEVELS - 1));
}

// ao_projection is the projection that drew a pixel: the camera's, or the view model's (see view_projection.hlsli).
float4 ao_projection(bool view_model) {
	return view_model ? constants.view_model : constants.projection;
}

// view_position is the position in view space (x right, y up, z forward) of a point on the screen, in pixels, from its
// view depth and the projection that drew it.
float3 view_position(float2 point_pixels, float z, bool view_model) {
	// The depth is the surface's at the point moved by the jitter, so a slope does not seem to bend.
	float2 ndc = float2(point_pixels.x / constants.size.x * 2 - 1, 1 - point_pixels.y / constants.size.y * 2) - constants.jitter;
	return view_position(ao_projection(view_model), ndc, z);
}

// screen_pixels is where a position in view space is on the screen, in pixels: view_position's inverse.
float2 screen_pixels(float3 position, bool view_model) {
	float2 ndc = view_ndc(ao_projection(view_model), position) + constants.jitter;
	return float2((ndc.x + 1) * 0.5 * constants.size.x, (1 - ndc.y) * 0.5 * constants.size.y);
}

// edges is how much each neighbor, left, right, top and bottom, is on the pixel's surface, from 0 to 1. A neighbor
// counts by its depth's difference from the pixel's, or from the plane through the pixel and the opposite neighbor if
// that is smaller, so a slope is not an edge. The view model and the world are never on one surface.
float4 edges(int2 pixel, float center) {
	int2 last = int2(constants.size) - 1;
	float4 z = float4(
		level_depth(clamp(pixel + int2(-1, 0), 0, last), 0),
		level_depth(clamp(pixel + int2(1, 0), 0, last), 0),
		level_depth(clamp(pixel + int2(0, -1), 0, last), 0),
		level_depth(clamp(pixel + int2(0, 1), 0, last), 0));
	bool4 other = (z < 0) != (center < 0);
	float c = abs(center);
	float4 difference = abs(z) - c;
	float slope_x = (difference.y - difference.x) * 0.5;
	float slope_y = (difference.w - difference.z) * 0.5;
	float4 along_slope = difference + float4(slope_x, -slope_x, slope_y, -slope_y);
	float4 e = saturate(1.25 - min(abs(difference), abs(along_slope)) / (c * 0.011));
	return select(other, float4(0, 0, 0, 0), e);
}

// pack_edges matches unpack_edges in gtao_denoise.hlsl: two bits for each, in an R8_Unorm.
float pack_edges(float4 e) {
	uint4 q = uint4(round(saturate(e) * 2.9));
	return float((q.x << 6) | (q.y << 4) | (q.z << 2) | q.w) / 255.0;
}

// Ao_Pixel is what a search knows of its pixel, in view space.
struct Ao_Pixel {
	int2 pixel;
	bool view_model;
	float3 position;
	float3 normal;
	// Toward the camera.
	float3 view;
	// The search's reach in pixels, at most MAX_PIXELS, and the radius in meters, which shrinks with it: where
	// MAX_PIXELS cuts the search short, the occluders still fade out by the search's end, and the occlusion does not
	// stop at a hard edge.
	float pixels;
	float radius;
	// How far the occluders that the ray scene has count for the diffuse light, at most the radius (see Ao_Reach), and
	// whether that is the radius, when every occluder counts alike and the search finds one occlusion.
	float reach;
	bool full_reach;
	// The pixel's spatiotemporal blue noise, whose two dimensions are independent and spread evenly over the screen.
	// With temporal AA, every frame takes the next slice, and temporal AA averages the slices.
	float2 noise;
};

// ao_begin writes a pixel's edges, and readies its search. Where nothing can occlude it, the background or a surface
// so far that the radius is under MIN_PIXELS, it writes no occlusion and returns false.
bool ao_begin(uint3 id, out Ao_Pixel p) {
	p = (Ao_Pixel)0;
	if (any(id.xy >= constants.size)) {
		return false;
	}
	p.pixel = int2(id.xy);
	float center = level_depth(p.pixel, 0);
	cn_rw_texture(constants.edges)[p.pixel] = pack_edges(edges(p.pixel, center));
	p.view_model = center < 0;
	float z = abs(center);
	float4 projection = ao_projection(p.view_model);
	// The background is at the depth of a cleared pixel, near / 1e-7 or an orthographic view's far plane, and nothing
	// occludes it.
	if (is_orthographic(projection) ? z >= projection.w * 0.9999 : z >= projection.z * 1e7 * 0.5) {
		cn_rw_texture(constants.output)[p.pixel] = float4(1, 1, 0, 0);
		return false;
	}
	p.position = view_position(float2(p.pixel) + 0.5, z, p.view_model);
	float3 world_normal = octahedral(cn_texture(constants.normals).Load(int3(p.pixel, 0)).xy);
	p.normal = normalize(float3(dot(world_normal, constants.right.xyz), dot(world_normal, constants.up.xyz), dot(world_normal, constants.forward.xyz)));
	p.view = view_to_camera(projection, p.position);

	// The radius in pixels at this depth.
	float full_pixels = constants.radius / view_pixel_meters(projection, z, constants.size.y);
	p.pixels = min(full_pixels, MAX_PIXELS);
	if (p.pixels < MIN_PIXELS) {
		cn_rw_texture(constants.output)[p.pixel] = float4(1, 1, 0, 0);
		return false;
	}
	p.radius = constants.radius * p.pixels / full_pixels;
	// The view model's light is the light around the camera, which traces no contacts, so every occluder counts.
	float reach = max(max(constants.reach_meters, constants.reach_growth * z), constants.reach_pixels * view_pixel_meters(projection, z, constants.size.y));
	p.full_reach = constants.reach_meters >= constants.radius || p.view_model || reach >= p.radius;
	// A reach of 0 would make falloff divide 0 by 0; MIN_REACH counts no traced occluder either.
	p.reach = p.full_reach ? p.radius : max(reach, MIN_REACH);
	p.noise = blue_noise(constants.noise, uint2(p.pixel), constants.noise_slice);
	return true;
}

// Ao_Step is a step's surface in view space, and the share of it that the ray scene does not have.
struct Ao_Step {
	float3 position;
	float untraced;
};

// falloff is how much an occluder at a distance counts within a radius: whole within the radius's first share,
// falling to none at its end.
float falloff(float radius, float distance) {
	return saturate((radius - distance) / (FALLOFF_SHARE * radius));
}

// ao_falloff is how much an occluder at a distance counts for the specular light: every occluder, to the radius.
float ao_falloff(Ao_Pixel p, float distance) {
	return falloff(p.radius, distance);
}

// ao_diffuse_falloff is how much an occluder at a distance counts for the diffuse light: within the reach for the part
// of it that the ray scene has, whose occlusion the rays already trace beyond it, and within the radius for the rest.
float ao_diffuse_falloff(Ao_Pixel p, Ao_Step s, float distance) {
	return lerp(falloff(p.reach, distance), falloff(p.radius, distance), s.untraced);
}

// ao_sample is the surface at a pixel that a step reads, at a level, in view space, with apart its untraced share for
// the diffuse light's occlusion. apart is a literal in each copy of a search, so the copy without it reads no untraced
// level. It is false off the screen, and from the world onto the view model or back: the view model is not where it
// seems to be, so it occludes only itself.
bool ao_sample(Ao_Pixel p, int2 pixel, uint level, bool apart, out Ao_Step s) {
	s = (Ao_Step)0;
	if (any(pixel < 0) || any(pixel > int2(constants.size) - 1)) {
		return false;
	}
	float z = level_depth(pixel, level);
	if ((z < 0) != p.view_model) {
		return false;
	}
	s.position = view_position(float2(pixel) + 0.5, abs(z), p.view_model);
	if (apart) {
		s.untraced = cn_texture(NonUniformResourceIndex(untraced_index(level))).Load(int3(pixel >> level, 0)).r;
	}
	return true;
}

// ao_end writes a pixel's two visibilities, the diffuse light's and the specular light's, raised to the power. A
// pixel's estimate is noisy around the true value, above 1 too, so it is not clamped until the forward pass reads the
// denoised result; clamping each one first would darken every open surface.
void ao_end(Ao_Pixel p, float diffuse, float specular) {
	float2 visibility = max(pow(max(float2(diffuse, specular), 0), constants.power), 0.03);
	cn_rw_texture(constants.output)[p.pixel] = float4(visibility, 0, 0);
}

#endif
