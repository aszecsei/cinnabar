// Ambient occlusion (see docs/rendering/ambient-occlusion.md#techniques): horizon-based ambient occlusion (HBAO, after Bavoil, Sainz
// and Dimitrov 2008) from gtao_depth.hlsl's depth levels and the prepass's normals. Each pixel marches a few directions
// on the screen. Along each, it keeps the highest elevation above the surface's tangent plane that it has seen, and
// each step that rises above it occludes by how much it rises, faded by its distance. Where the reach is not the
// radius, it sums two occlusions from the same steps: every occluder's, for the specular light, and the diffuse
// light's, whose occluders count by ao_diffuse_falloff, so a traced occluder past the reach raises the horizon but does
// not occlude. The engine's own search, not NVIDIA's HBAO+ library: it runs on every vendor, and shares GTAO's levels, noise, edges and denoiser.
#include "ao_common.hlsli"

// The tangent plane is raised by this much, as a sine, so a flat surface's own depth steps do not occlude it.
static const float TANGENT_BIAS = 0.1;

// search is a pixel's visibility, the diffuse light's in x and the specular light's in y. With apart, it sums the
// diffuse light's occlusion apart; without it, the two are the same, and it sums one.
float2 search(Ao_Pixel p, bool apart) {
	uint directions = constants.samples;
	uint steps = constants.steps;
	// The steps are evenly spaced from MIN_PIXELS to the search's reach, each moved by the noise within its gap.
	float stride = (p.pixels - MIN_PIXELS) / steps;
	// x for the diffuse light and y for the specular.
	float2 occlusion = 0;
	[loop] for (uint d = 0; d < directions; d++) {
		float angle = (d + p.noise.x) / directions * 2 * PI;
		float2 direction = float2(cos(angle), sin(angle));
		float horizon = TANGENT_BIAS;
		[loop] for (uint step = 0; step < steps; step++) {
			float distance_pixels = MIN_PIXELS + (step + p.noise.y) * stride;
			int2 offset = int2(round(direction * distance_pixels));
			Ao_Step sample;
			if (!ao_sample(p, p.pixel + offset, level_at(length(float2(offset))), apart, sample)) {
				continue;
			}
			float3 delta = sample.position - p.position;
			float distance = length(delta);
			float elevation = dot(p.normal, delta / max(distance, 1e-5));
			if (elevation > horizon) {
				float rise = elevation - horizon;
				occlusion.y += rise * ao_falloff(p, distance);
				if (apart) {
					occlusion.x += rise * ao_diffuse_falloff(p, sample, distance);
				}
				horizon = elevation;
			}
		}
	}
	if (!apart) {
		occlusion.x = occlusion.y;
	}
	// A direction occludes at most 1 - TANGENT_BIAS, from the raised tangent plane to straight up.
	return 1 - occlusion / (directions * (1 - TANGENT_BIAS));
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
