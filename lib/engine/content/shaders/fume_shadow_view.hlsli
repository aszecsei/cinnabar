// A light's shadow view of the fumes (see docs/rendering/fumes.md#shadows): where a point is in the view's slot of the
// fumes' shadow atlas and at what depth, and each texel's ray from the light, which the shadow march and the lookup
// share. It includes nothing but cinnabar.hlsli.
#ifndef FUME_SHADOW_VIEW_HLSLI
#define FUME_SHADOW_VIEW_HLSLI

#include "cinnabar.hlsli"

// Match Fume_Shadow_Kind in lib/engine/render/fume_shadows.odin.
static const uint FUME_SHADOW_DIRECTIONAL = 0;
static const uint FUME_SHADOW_SPOT = 1;
static const uint FUME_SHADOW_POINT = 2;

// Matches Fume_Shadow_View in lib/engine/render/fume_shadows.odin: a view relative to the camera. A directional view
// is a square across right and up, scale over its half side, whose depth runs along forward from its near side at
// origin. A spot view is a square perspective view from the light at origin along forward, with scale over the tangent
// of the cone's half angle. A point view is an octahedral map of every direction from origin. depth is the depth that
// the moments span: a directional view's from its near side to its far side, and the light's range for the others.
// rect is the UV of the slot's first texel's middle and the UV from it to the last's, and size the slot's texels on a
// side: a texel's middle is on the slot's edge, so a bilinear tap stays inside the slot.
struct Fume_Shadow_View {
	float3 origin;
	uint kind;
	float3 right;
	float scale;
	float3 up;
	float depth;
	float3 forward;
	uint size;
	float4 rect;
};

Fume_Shadow_View load_fume_shadow_view(uint views, uint offset, uint index) {
	return cn_buffer(views).Load<Fume_Shadow_View>(offset + index * sizeof(Fume_Shadow_View));
}

// fume_shadow_square is a direction's place in a point view's octahedral square, in [0, 1] on each axis. The square's
// edges fold onto themselves, so a direction on an edge has two places that hold the same.
float2 fume_shadow_square(float3 d) {
	d /= abs(d.x) + abs(d.y) + abs(d.z);
	float2 p = d.xy;
	if (d.z < 0) {
		p = (1 - abs(p.yx)) * float2(p.x >= 0 ? 1 : -1, p.y >= 0 ? 1 : -1);
	}
	return p * 0.5 + 0.5;
}

// fume_shadow_direction is the direction at a place in a point view's octahedral square.
float3 fume_shadow_direction(float2 q) {
	float2 p = q * 2 - 1;
	float3 d = float3(p, 1 - abs(p.x) - abs(p.y));
	if (d.z < 0) {
		d.xy = (1 - abs(d.yx)) * float2(d.x >= 0 ? 1 : -1, d.y >= 0 ? 1 : -1);
	}
	return normalize(d);
}

// fume_shadow_place is where a point relative to the camera is in a view: its place in the slot in [0, 1] on each
// axis, outside it when it is not in the view, and its depth, -1 at the view's near end and 1 at its far end.
float3 fume_shadow_place(Fume_Shadow_View v, float3 p) {
	float3 d = p - v.origin;
	if (v.kind == FUME_SHADOW_DIRECTIONAL) {
		float2 xy = float2(dot(d, v.right), dot(d, v.up)) * v.scale;
		return float3(xy * 0.5 + 0.5, dot(d, v.forward) / v.depth * 2 - 1);
	}
	float distance = length(d);
	float z = distance / v.depth * 2 - 1;
	if (v.kind == FUME_SHADOW_SPOT) {
		float ahead = dot(d, v.forward);
		if (!(ahead > 0)) {
			return float3(-1, -1, z);
		}
		float2 xy = float2(dot(d, v.right), dot(d, v.up)) / ahead * v.scale;
		return float3(xy * 0.5 + 0.5, z);
	}
	return float3(fume_shadow_square(d / distance), z);
}

// fume_shadow_ray is the ray of a texel at place q of a view: from the view's near side, or from the light, along
// direction, whose t is in meters, 0 at origin and v.depth at the view's far end.
void fume_shadow_ray(Fume_Shadow_View v, float2 q, out float3 origin, out float3 direction) {
	float2 xy = q * 2 - 1;
	if (v.kind == FUME_SHADOW_DIRECTIONAL) {
		origin = v.origin + (v.right * xy.x + v.up * xy.y) / v.scale;
		direction = v.forward;
	} else if (v.kind == FUME_SHADOW_SPOT) {
		origin = v.origin;
		direction = normalize(v.forward + (v.right * xy.x + v.up * xy.y) / v.scale);
	} else {
		origin = v.origin;
		direction = fume_shadow_direction(q);
	}
}

#endif
