// The world probes' hit lighting (see docs/rendering/global-illumination.md#world-probes): a thread for each ray, which
// takes its hit's light (see gi_hit_light.hlsli), times the transmittance of the glass that the ray crossed. gi_probe_screen.hlsl then gives the hits that the screen shows their
// light there. A hit that the radiance cache resolved has its light already (see gi_cache.hlsl).
#include "gi_probe_pass.hlsli"
#include "gi_hit_light.hlsli"

[numthreads(HIT_GROUP_SIZE, 1, 1)]
void cs_main(uint3 id : SV_DispatchThreadID) {
	uint ray = id.x;
	if (ray >= push.ray_count) {
		return;
	}
	Hit_Record hit = load_hit(push.hits, ray);
	if (hit_resolved(hit)) {
		return;
	}
	Hit_Lights lights;
	lights.accel = push.accel;
	lights.translucency = push.translucency;
	lights.light_grid = push.light_grid;
	lights.light_grid_offset = push.light_grid_offset;
	lights.candidates = push.candidates;
	lights.seed = push.seed;
	lights.emitters = push.emitter_samples;
	lights.emitter_count = push.emitter_count;
	float4 result = hit_light(hit, push.surfaces, ray, lights, frame_probe_grid());
	// The glass that the ray crossed lets through its share of the light, a hit's or the sky's.
	if (push.transmit_valid != 0) {
		result.rgb *= load_transmittance(push.transmit, ray);
	}
	cn_rw_buffer(push.rays).Store<float4>(ray * 16, result);
}
