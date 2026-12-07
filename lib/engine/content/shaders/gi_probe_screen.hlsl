// The world probes' screen light (see docs/rendering/global-illumination.md#world-probes): a thread for each ray, after
// the hits' light. A hit of a front face that the screen shows, on the side that the camera sees, and whose light is
// mostly diffuse, takes its light from last frame's lit scene instead (see gi_hit_screen.hlsli), so the probes see what
// the screen sees, unless the ray crossed glass on its way. The lit scene holds the light that a surface sends toward the camera, which for a glossy or
// metallic surface is not what it sends back along the ray, so a hit whose specular albedo is more than its diffuse
// albedo keeps its own light. A hit that the radiance cache resolved is not one that the screen shows (see
// gi_cache.hlsl), and has no surface of its own.
#include "gi_probe_pass.hlsli"
#include "gi_hit_screen.hlsli"

static const float3 SCREEN_LUMA = float3(0.2126, 0.7152, 0.0722);

[numthreads(HIT_GROUP_SIZE, 1, 1)]
void cs_main(uint3 id : SV_DispatchThreadID) {
	uint ray = id.x;
	if (ray >= push.ray_count || push.lit_valid == 0) {
		return;
	}
	Hit_Record hit = load_hit(push.hits, ray);
	if (hit_missed(hit) || hit_resolved(hit)) {
		return;
	}
	// The light pass multiplied a ray's light by the glass that it crossed, which the screen's light, stored in its place,
	// would drop, so a ray that crossed glass keeps its hit's light.
	if (push.transmit_valid != 0 && any(load_transmittance(push.transmit, ray) < 1)) {
		return;
	}
	Hit_Surface s = load_hit_surface(push.surfaces, ray);
	// A sunlit copper floor on the screen lit the wall beside it 2.6 stops brighter than with the floor off the screen. An
	// emitter without lighting has neither albedo, and takes the screen's light.
	if (dot(hit_specular(s), SCREEN_LUMA) > dot(hit_albedo(s), SCREEN_LUMA)) {
		return;
	}
	float3 seen;
	if ((hit_flags(s) & HIT_SURFACE_BACK) == 0 && screen_light(s.position - frame.camera_offset.xyz, hit_unpack_unit(s.geometric), push.depth, push.normals, push.lit, frame_probe_grid().sampler_index, seen)) {
		cn_rw_buffer(push.rays).Store<float4>(ray * 16, float4(seen, hit.t));
	}
}
