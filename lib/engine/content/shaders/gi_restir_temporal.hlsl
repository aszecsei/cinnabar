// ReSTIR GI's temporal pass (see docs/rendering/global-illumination.md#restir-gi): a thread for each reservoir makes
// this frame's sample from its ray, then merges it with last frame's reservoir at the place that the velocity gives.
// A hit is the hit's point, with its light from the hit light passes; a ray past the reach, or one that started inside
// geometry, is a sample at infinity along it, with the world probes' light from that direction, or the ambient light
// without them; another back face is a sample of no light. The sample's weight is its target over the pdf of its ray's
// direction, which the trace stored, and the ray's light over that pdf teaches the ray guide's cell of the pixel (see
// guide_deposit). Last frame's reservoir counts while the surface that it was for is this one, by its depth, and while
// its sample is younger than the grid's max_age, and counts as at most temporal_max_m samples, so the light follows a
// change within a few frames, and as fewer where the surface stretched on the screen (see restir_stretch). Dropping it
// by its sample's age chooses the reservoirs to drop by their samples, which makes the light a little too bright, by an
// amount that moves with the rays' pdf (see docs/rendering/global-illumination.md#ray-guiding). Its sample point moves
// back by the camera's motion, as the points are relative to the camera.
#include "gi_restir_guide.hlsli"

// restir_previous is last frame's reservoir at a texel, a frame older, or an empty one when it is too old or of another
// surface than the one that was at the expected view depth.
Restir_Reservoir restir_previous(Restir_Grid g, int2 texel, float expected) {
	texel = clamp(texel, 0, int2(g.reservoirs) - 1);
	Restir_Reservoir r = restir_load(push.sample_in, push.light_in, push.normal_in, texel);
	r.age += 1;
	if (r.age < g.max_age && abs(r.depth - expected) <= g.depth_tolerance * expected) {
		return r;
	}
	return restir_empty();
}

[numthreads(8, 8, 1)]
void cs_main(uint3 id : SV_DispatchThreadID) {
	Restir_Grid g = restir_grid();
	if (any(id.xy >= g.reservoirs)) {
		return;
	}
	int2 texel = int2(id.xy);
	float3 p;
	float3 normal;
	float z;
	if (!restir_surface(g, texel, p, normal, z)) {
		restir_store(push.sample_out, push.light_out, push.normal_out, texel, restir_empty());
		return;
	}
	uint ray = uint(texel.y) * g.reservoirs.x + uint(texel.x);
	uint state = restir_seed(g, texel, 1);
	float exposure = cn_buffer(push.exposure).Load<float>(0);

	// This frame's sample.
	Hit_Record hit = load_hit(push.hits, ray);
	float4 light = cn_buffer(push.rays).Load<float4>(ray * 16);
	float3 direction = hit_unpack_unit(hit.direction);
	// A back face this near the pixel means that the ray started inside geometry, as where two meshes meet. Its hit says
	// nothing of the light, so it is a sample at infinity with the world probes' light, which the resolve also gives a
	// pixel whose reservoir has none. It still counts: dropping it would choose the samples by their directions, so the
	// light would move with the pdf that drew them, and so with the ray guide.
	bool inside = !hit_missed(hit) && light.a < 0 && abs(light.a) < 4 * g.bias * pixel_meters(z);
	Restir_Reservoir s = restir_empty();
	s.depth = z;
	if (inside) {
		s.infinite = true;
		s.position = direction;
		s.light = beyond_light(p, normal, direction);
	} else if (hit_missed(hit)) {
		s.infinite = true;
		s.position = direction;
		s.light = beyond_light(p, normal, direction) * load_transmittance(push.transmit, ray);
	} else {
		s.infinite = false;
		if (light.a < 0) {
			s.position = p + direction * abs(light.a);
			s.normal = -direction;
			s.light = 0;
		} else {
			Hit_Surface surface = load_hit_surface(push.surfaces, ray);
			s.position = surface.position - g.camera_offset.xyz;
			s.normal = hit_unpack_unit(surface.normal);
			s.light = light.rgb;
		}
	}
	s.light = clamp_hit_light(max(s.light, 0), exposure, g.radiance_max);
	// The target over the pdf of the ray's direction, which the trace stored: the guide's mixture, or the cosine alone.
	float cosine = saturate(dot(normal, direction));
	float pdf = asfloat(cn_buffer(push.pdfs).Load(ray * 4));
	float luminance = restir_luminance(s.light);
	float weight = cosine > 0 && pdf > 0 ? luminance * cosine / pdf : 0;

	Restir_Reservoir r = restir_empty();
	r.depth = z;
	restir_merge(r, s, weight, 1, state);
	// The guide learns only from what the rays found.
	if (!inside && cosine > 0 && pdf > 0) {
		guide_deposit(p, direction, luminance * exposure / max(pdf, GUIDE_PDF_FLOOR), state);
	}

	// Last frame's reservoir.
	if (g.history_valid != 0) {
		int2 pixel = restir_pixel(g, texel);
		float2 uv = (float2(pixel) + 0.5) / float2(constants.size);
		float2 previous_uv = uv - cn_texture(constants.velocity).Load(int3(pixel, 0)).rg;
		if (all(previous_uv == saturate(previous_uv))) {
			// The reservoirs are a tile apart, so the motion between them rounds by the frame's place in a sequence: over
			// the frames, they move as far as the surface does. The nearest would stay on the screen while a surface that
			// moves less than half a tile a frame slid under them. Every reservoir rounds alike, so no two take the same
			// one, and one that finds another surface there takes the nearest.
			float2 moved = (previous_uv - uv) * float2(constants.size) / float2(g.tile);
			float2 rounding = frac(float(g.frame & 0xffffu) * float2(0.7548776662, 0.5698402910));
			float expected = previous_view_z(p);
			Restir_Reservoir previous = restir_previous(g, texel + int2(floor(moved + rounding)), expected);
			if (previous.M <= 0) {
				previous = restir_previous(g, texel + int2(floor(moved + 0.5)), expected);
			}
			if (previous.M > 0) {
				if (!previous.infinite) {
					previous.position -= g.camera_motion.xyz;
				}
				float M = min(previous.M, g.temporal_max_m) * restir_stretch(g, p, normal);
				restir_merge(r, previous, restir_target(previous, p, normal) * previous.W * M, M, state);
			}
		}
	}
	restir_finish(r, p, normal);
	restir_store(push.sample_out, push.light_out, push.normal_out, texel, r);
}
