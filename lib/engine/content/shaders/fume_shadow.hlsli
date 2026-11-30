// The fumes' shadows at a point (see docs/rendering/fumes.md#shadows): how much of a light gets through the volumes
// between it and the point, from the light's view in the fumes' shadow atlas. Each texel holds the optical depth of the
// volumes along its ray from the light, and four power moments of where along the ray that depth is, so a lookup at any
// depth solves for the transmittance as the transparency does at each pixel (see moments.hlsli).
// material_lighting.hlsli includes it after material_common.hlsli, whose frame constants it reads, and light_falloff
// takes it, so every pass with the light loop does: the forward pass, the transparent surfaces, the sprites, the fog's
// injection, the fumes' march, the global illumination's hit light and the voxel cones' injection.
#ifndef FUME_SHADOW_HLSLI
#define FUME_SHADOW_HLSLI

#include "fume_shadow_view.hlsli"
#include "moments.hlsli"

// Match FUME_SHADOW_VIEW_SHIFT in lib/engine/render/fume_shadows.odin: a light with a view has the view's index plus 1
// in these 8 bits of its flags, above the flags that light_record.hlsli names.
static const uint FUME_SHADOW_VIEW_SHIFT = 16;
// Below this optical depth, a point's ray from the light meets no smoke: that of an opacity of 0.001, as
// MOMENT_MIN_DEPTH.
static const float FUME_SHADOW_MIN = 0.00100050033;
// How far the shadows' moments are pulled toward an even spread of depths, and the share of the weight at the point's
// own depth that dims it. These are the screen's moments' constants for now (see moments.hlsli). Match
// FUME_SHADOW_BIAS, FUME_SHADOW_BIAS_VECTOR and FUME_SHADOW_OVERESTIMATION in fume_shadows.odin.
static const float FUME_SHADOW_BIAS = 5e-7;
static const float4 FUME_SHADOW_BIAS_VECTOR = float4(0, 0.375, 0, 0.375);
static const float FUME_SHADOW_OVERESTIMATION = 0.25;

// fume_shadow is the share of a light that reaches a point relative to the camera through the volumes: 1 for a light
// without a view, outside the view's slot, in front of a directional view's near side, where no caster is, and where
// the point's ray from the light meets no smoke. Otherwise it takes one bilinear sample of the moments too, and solves
// for the transmittance at the point's depth. A point past the view's far end takes the whole optical depth, so the
// ground behind a column of smoke is in its shadow at any distance inside the view.
float fume_shadow(Light_Record l, float3 p) {
	uint index = (l.flags >> FUME_SHADOW_VIEW_SHIFT) & 0xff;
	if (index == 0 || frame.fume_shadow_zeroth == 0) {
		return 1;
	}
	Fume_Shadow_View view = load_fume_shadow_view(frame.fume_shadow_views, frame.fume_shadow_views_offset, index - 1);
	float3 q = fume_shadow_place(view, p);
	// Written so that a place that is not a number is outside. The moments' bound at the near end is not quite 1 behind
	// a thin, dense volume, so a point in front of a directional view would otherwise take a faint shadow at any distance
	// toward the light.
	if (!(all(q.xy >= 0) && all(q.xy <= 1) && q.z > -1)) {
		return 1;
	}
	float2 uv = view.rect.xy + q.xy * view.rect.zw;
	SamplerState s = cn_sampler(frame.fume_shadow_sampler);
	float b0 = cn_texture(frame.fume_shadow_zeroth).SampleLevel(s, uv, 0).r;
	if (b0 < FUME_SHADOW_MIN) {
		return 1;
	}
	float4 moments = cn_texture(frame.fume_shadow_moments).SampleLevel(s, uv, 0);
	return transmittance_from(b0, moments, clamp(q.z, -1, 1), FUME_SHADOW_BIAS, FUME_SHADOW_BIAS_VECTOR, FUME_SHADOW_OVERESTIMATION);
}

#endif
