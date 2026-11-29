// The light that a traced ray's hit sends back along the ray (see docs/rendering/global-illumination.md#world-probes):
// its emission, the direct light of every directional light, each shadowed by a ray toward it, and of one punctual
// light that it picks from the frame's light grid by resampled importance sampling (gi_light_sampling.hlsli), shadowed
// by one ray, and the world probes' light at the hit, so light bounces once more each time, for its diffuse part and its
// specular part alike, or the sky's along the hit's reflection for the specular part where no probe counts. A ray that hit nothing sees
// the ambient light. A back face of a one-sided surface is black, and its distance is negative, which tells the world
// probes that a probe may be inside geometry. A pass includes it after material_lighting.hlsli, whose lights it reads,
// with the camera's frame constants set.
#ifndef GI_HIT_LIGHT_HLSLI
#define GI_HIT_LIGHT_HLSLI

#include "ray_scene.hlsli"
#include "gi_probes.hlsli"
#include "gi_light_sampling.hlsli"
#include "gi_translucency.hlsli"

// Directional lights' shadow rays stop this far away, in meters.
static const float HIT_SHADOW_DISTANCE = 1000;
// A shadow ray that meets more translucent triangles than this counts as shadowed, so its loop is bounded.
static const uint HIT_SHADOW_MAX_CANDIDATES = 8;

// Hit_Lights are what a hit's light needs beyond the frame constants: the ray scene that the shadow rays trace, with
// what they pass through glass by (gi_translucency.hlsli); the light grid in a buffer at an offset, whose punctual
// lights the hits pick from after the directional ones, with the emitters' samples, which hold emitter_count triangles,
// or none for 0, the lights that each hit weighs, and the seed of its choices.
struct Hit_Lights {
	uint accel;
	Translucency translucency;
	uint light_grid;
	uint light_grid_offset;
	uint candidates;
	uint seed;
	uint emitters;
	uint emitter_count;
};

// hit_shadow is how much of a light reaches a point relative to the camera, along a direction toward it, within a
// distance. Only an instance with a translucent submesh is not opaque, and the ray passes through that submesh's
// triangles, each letting its transmittance through: a lantern's glass dims and tints its flame, and a window the sun.
// The order in which the triangles come does not change the product.
float3 hit_shadow(Hit_Lights lights, float3 p, float3 direction, float distance) {
	RayDesc ray;
	ray.Origin = p + frame.camera_offset.xyz;
	ray.Direction = direction;
	ray.TMin = 0;
	ray.TMax = distance;
	RayQuery<RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH | RAY_FLAG_SKIP_PROCEDURAL_PRIMITIVES> query;
	query.TraceRayInline(cn_accel(lights.accel), 0, RAY_MASK_SHADOWS, ray);
	uint candidates = 0;
	float3 through = 1;
	while (query.Proceed()) {
		if (query.CandidateType() != CANDIDATE_NON_OPAQUE_TRIANGLE) {
			continue;
		}
		candidates++;
		float3 transmittance;
		if (candidates > HIT_SHADOW_MAX_CANDIDATES || !hit_translucent(lights.translucency, query.CandidateInstanceID(), query.CandidatePrimitiveIndex(), transmittance)) {
			query.CommitNonOpaqueTriangleHit();
			continue;
		}
		through *= transmittance;
		// Glass that lets almost nothing through is opaque.
		if (all(through < 1e-3)) {
			query.CommitNonOpaqueTriangleHit();
		}
	}
	return query.CommittedStatus() == COMMITTED_NOTHING ? through : 0;
}

// hit_direct is a light's irradiance at a point, with the cosine and the shadow, and the direction toward it.
float3 hit_direct(Hit_Lights lights, Light_Record l, float3 p, float3 normal, out float3 direction) {
	Light light = light_falloff(l, p);
	direction = light.direction;
	float cosine = saturate(dot(normal, light.direction));
	if (cosine <= 0 || all(light.color <= 0)) {
		return 0;
	}
	float distance = l.type == LIGHT_DIRECTIONAL ? HIT_SHADOW_DISTANCE : length(l.position - p);
	return light.color * cosine * hit_shadow(lights, p, light.direction, distance);
}

// Hit_Lobe is a hit's GGX specular lobe for its view: the roughness's alpha, n·v, and one over the lobe's directional
// albedo for a white surface, from Karis's fit of the environment BRDF, with the constants of the Lit model's
// shade_indirect (lit.hlsli), which gave the hit its specular albedo.
struct Hit_Lobe {
	float3 normal;
	float3 view;
	float alpha;
	float n_v;
	float inverse_albedo;
};

Hit_Lobe hit_lobe(float3 normal, float3 view, float roughness) {
	Hit_Lobe lobe;
	lobe.normal = normal;
	lobe.view = view;
	lobe.alpha = max(roughness * roughness, 2e-3);
	lobe.n_v = max(dot(normal, view), 1e-4);
	const float4 c0 = float4(-1, -0.0275, -0.572, 0.022);
	const float4 c1 = float4(1, 0.0425, 1.04, -0.04);
	float4 r = roughness * c0 + c1;
	float a004 = min(r.x * r.x, exp2(-9.28 * lobe.n_v)) * r.x + r.y;
	float2 environment = float2(-1.04, 1.04) * a004 + r.zw;
	lobe.inverse_albedo = 1 / max(environment.x + environment.y, 1e-3);
	return lobe;
}

// hit_lobe_weight is the share of a light's irradiance from a direction that the lobe sends along the view: GGX's D times
// the Lit model's visibility (shade_direct), over the lobe's albedo. Its integral against the cosine over the hemisphere
// is within about 25% of 1, as 1 / π's is 1, so an even surrounding gives about the specular albedo times its light either
// way; a single light gives what the lobe sends along this view, where 1 / π would send it along every view alike.
float hit_lobe_weight(Hit_Lobe lobe, float3 direction) {
	float n_l = dot(lobe.normal, direction);
	if (n_l <= 0) {
		return 0;
	}
	float3 h = normalize(lobe.view + direction);
	float n_h = saturate(dot(lobe.normal, h));
	float a2 = lobe.alpha * lobe.alpha;
	float denominator = n_h * n_h * (a2 - 1) + 1;
	float distribution = a2 / (PI * denominator * denominator);
	float k = lobe.alpha * 0.5;
	float visibility = 0.25 / ((lobe.n_v * (1 - k) + k) * (n_l * (1 - k) + k));
	return distribution * visibility * lobe.inverse_albedo;
}

// hit_light is the light that a ray's hit sends back along it, and the ray's distance: the hit's, negative for a back
// face, or for a miss the ray's whole length, which trace_hit gives it.
float4 hit_light(Hit_Record hit, uint surfaces, uint ray, Hit_Lights lights, Probe_Grid grid) {
	float3 direction = hit_unpack_unit(hit.direction);
	if (hit_missed(hit)) {
		return float4(ambient_light(frame.ambient, direction), hit.t);
	}
	Hit_Surface s = load_hit_surface(surfaces, ray);
	uint flags = hit_flags(s);
	if ((flags & HIT_SURFACE_BACK) != 0) {
		return float4(0, 0, 0, -hit.t);
	}
	float3 p = s.position - frame.camera_offset.xyz;
	float3 normal = hit_unpack_unit(s.normal);
	float3 geometric = hit_unpack_unit(s.geometric);
	float3 light = hit_emission(s);
	if ((flags & HIT_SURFACE_NO_LIGHTING) == 0) {
		float3 albedo = hit_albedo(s);
		// The shadow rays start a hair off the surface, as the shadow mask's do.
		float3 world = s.position;
		float epsilon = 1e-4 * max(1, hit.t) + 2e-6 * max(abs(world.x), max(abs(world.y), abs(world.z)));
		float3 origin = p + geometric * epsilon * 4;
		// The direct light, for the diffuse part, and the same weighed by the specular lobe toward each light, for the
		// specular part.
		Hit_Lobe lobe = hit_lobe(normal, -direction, hit_roughness(s));
		float3 direct = 0;
		float3 direct_specular = 0;
		for (uint i = 0; i < frame.directional_count; i++) {
			float3 toward;
			float3 e = hit_direct(lights, load_light(i), origin, normal, toward);
			direct += e;
			direct_specular += e * hit_lobe_weight(lobe, toward);
		}
		uint state = lowbias32(lights.seed ^ lowbias32(ray));
		Hit_Choice choice = pick_hit_light(lights.light_grid, lights.light_grid_offset, lights.candidates, lights.emitters, lights.emitter_count, origin, normal, state);
		if (choice.weight > 0) {
			float3 e = choice.light * choice.weight * hit_shadow(lights, origin, choice.direction, choice.distance);
			direct += e;
			direct_specular += e * hit_lobe_weight(lobe, choice.direction);
		}
		// The probes' light without the listed emitters', which the hit sampled itself.
		grid.irradiance = grid.irradiance_hit;
		float3 bounce;
		bool probes = sample_probes(grid, p, normal, normal, false, bounce);
		if (!probes) {
			bounce = ambient_light(frame.ambient, normal);
		}
		light += albedo / PI * direct + albedo * bounce;
		// The specular part, so a metal is not black: the direct light weighed by the lobe toward each light, which holds
		// the directional lights and the picked light or emitter, none of which the probes' hit irradiance holds; and
		// where the probes count, the light that they give around the normal, taken as if the lobe were diffuse, and
		// elsewhere the sky's cubemap along the reflection, at the hit's roughness. The specular albedo is the lobe's
		// along the ray, with its Fresnel and color, so it scales the lobe's weight as it is. A second probe lookup along
		// the reflection hung the GPU on an RTX 5090, as the screen light did here (see gi_hit_screen.hlsli).
		float3 specular = hit_specular(s);
		if (any(specular > 0)) {
			light += specular * (direct_specular + (probes ? bounce : frame_sky_specular(reflect(direction, normal), hit_roughness(s))));
		}
	}
	return float4(light, hit.t);
}

#endif
