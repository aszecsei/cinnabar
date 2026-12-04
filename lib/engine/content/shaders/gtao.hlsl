// Ambient occlusion (see docs/rendering/ambient-occlusion.md#ambient-occlusion): ground-truth ambient occlusion (GTAO, after Jimenez et
// al.) from gtao_depth.hlsl's depth levels and the prepass's normals. Each pixel searches a few slices around the view
// direction for the highest horizon on each side, and integrates the cosine-weighted visible arc between them. Where
// the reach is not the radius, it keeps two pairs of horizons from the same steps: every occluder's, for the specular
// light, and the diffuse light's, whose occluders count by ao_diffuse_falloff. After XeGTAO's XeGTAO_MainPass (Copyright (C) 2016-2021, Intel Corporation; SPDX-License-Identifier: MIT).
#include "ao_common.hlsli"

// arc is the cosine-weighted visible arc of a slice between its two horizons, each a cosine from the view direction and
// at most a quarter turn from the normal, whose angle in the slice is n.
float arc(float horizon0, float horizon1, float n, float cos_n, float projected_length) {
	float h0 = -acos(clamp(horizon1, -1, 1));
	float h1 = acos(clamp(horizon0, -1, 1));
	h0 = n + clamp(h0 - n, -HALF_PI, HALF_PI);
	h1 = n + clamp(h1 - n, -HALF_PI, HALF_PI);
	float arc0 = (cos_n + 2 * h0 * sin(n) - cos(2 * h0 - n)) / 4;
	float arc1 = (cos_n + 2 * h1 * sin(n) - cos(2 * h1 - n)) / 4;
	return projected_length * (arc0 + arc1);
}

// search is a pixel's visibility, the diffuse light's in x and the specular light's in y. With apart, it keeps the
// diffuse light's horizons apart; without it, the two are the same, and it finds one.
float2 search(Ao_Pixel p, bool apart) {
	float min_step = MIN_PIXELS / p.pixels;
	// The noise gives the slices' angle and the steps' offset.
	float slice_noise = p.noise.x;
	float step_noise = p.noise.y;

	float2 visibility = 0;
	// The slices turn evenly around the view direction, not around the screen's axis, which off the screen's center
	// would weigh some directions more and make an open plane look occluded or brighter than open.
	float3 across = normalize(cross(float3(0, 1, 0), p.view));
	float3 along = cross(p.view, across);
	float4 projection = ao_projection(p.view_model);
	uint slices = constants.samples;
	uint steps = constants.steps;
	[loop] for (uint slice = 0; slice < slices; slice++) {
		float phi = (slice + slice_noise) / slices * PI;
		float3 ortho = cos(phi) * across + sin(phi) * along;
		// The slice's direction on the screen: how its direction moves the point's projection. The screen's y goes
		// down, view space's up.
		float2 moved = projection.xy * (is_orthographic(projection) ? ortho.xy : ortho.xy * p.position.z - p.position.xy * ortho.z);
		float2 omega = normalize(float2(moved.x * constants.size.x, -moved.y * constants.size.y)) * p.pixels;
		float3 axis = normalize(cross(ortho, p.view));
		float3 projected = p.normal - axis * dot(p.normal, axis);
		float projected_length = length(projected);
		float sign_n = dot(ortho, projected) >= 0 ? 1 : -1;
		float cos_n = saturate(dot(projected, p.view) / max(projected_length, 1e-5));
		float n = sign_n * acos(cos_n);
		float low0 = cos(n + HALF_PI);
		float low1 = cos(n - HALF_PI);
		// Each side's horizon, as a cosine from the view direction: every occluder's in x and y, and the diffuse light's
		// in z and w.
		float4 horizons = float4(low0, low1, low0, low1);
		[loop] for (uint step = 0; step < steps; step++) {
			float s = (step + frac(step_noise + (slice + step * steps) * 0.618034)) / steps;
			s = s * s + min_step;
			int2 offset = int2(round(omega * s));
			uint level = level_at(length(float2(offset)));
			Ao_Step sample;
			if (ao_sample(p, p.pixel + offset, level, apart, sample)) {
				float3 delta = sample.position - p.position;
				float distance = length(delta);
				float rise = dot(delta / distance, p.view);
				horizons.x = max(horizons.x, lerp(low0, rise, ao_falloff(p, distance)));
				if (apart) {
					horizons.z = max(horizons.z, lerp(low0, rise, ao_diffuse_falloff(p, sample, distance)));
				}
			}
			if (ao_sample(p, p.pixel - offset, level, apart, sample)) {
				float3 delta = sample.position - p.position;
				float distance = length(delta);
				float rise = dot(delta / distance, p.view);
				horizons.y = max(horizons.y, lerp(low1, rise, ao_falloff(p, distance)));
				if (apart) {
					horizons.w = max(horizons.w, lerp(low1, rise, ao_diffuse_falloff(p, sample, distance)));
				}
			}
		}
		projected_length = lerp(projected_length, 1, 0.05);
		float specular = arc(horizons.x, horizons.y, n, cos_n, projected_length);
		visibility += float2(apart ? arc(horizons.z, horizons.w, n, cos_n, projected_length) : specular, specular);
	}
	return visibility / slices;
}

[numthreads(8, 8, 1)]
void cs_main(uint3 id : SV_DispatchThreadID) {
	Ao_Pixel p;
	if (!ao_begin(id, p)) {
		return;
	}
	float2 visibility;
	[branch] if (p.full_reach) {
		visibility = search(p, false);
	} else {
		visibility = search(p, true);
	}
	ao_end(p, visibility.x, visibility.y);
}
