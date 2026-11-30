// The fumes' march (see docs/rendering/fumes.md#the-march): after the moments pass and the sprites' moments, a thread
// for each pixel marches its ray from the near plane to its opaque surface through a volume of its tile. Each sample is
// lit by the frame's lights with their shadow maps and by the ambient light through the volume's baked occlusion (see
// docs/rendering/fumes.md#the-light). It is dimmed by the volume in front of it, exactly, by the other transparent
// surfaces and sprites in front of it, from their moments, and by the air and the fog, which a ray reads once a span.
// The march adds the volume's optical depth and its moments to theirs, and writes its light, pre-exposed, and its
// coverage for the composite. A wave marches the volume that its lanes enter first, and every lane of a wave takes the
// same steps. In the overdraw view, a pixel adds 1 for the volume when its ray finds density there, and writes no light.
#include "fume_march.hlsli"

static const float FAR_AWAY = 3.0e38;

// Fume_Ray is a pixel's ray relative to the camera, through the jittered pixel's center: from origin along direction,
// whose t is in meters, inside the view from t_near to its opaque surface at t_far. Its view depth at t is
// depth_start + t * depth_per_meter. sky is whether the pixel has no opaque surface.
struct Fume_Ray {
	float3 origin;
	float3 direction;
	float t_near;
	float t_far;
	float depth_start;
	float depth_per_meter;
	bool sky;
};

// pixel_ray is a pixel's ray. The scene drew with the jittered projection, so the pixel's center is where the ray
// without the jitter is, less the jitter, as upscale_motion.hlsl finds it. A perspective view's ray starts at the
// camera, and an orthographic one's at the pixel on the near plane. The ray ends at the pixel's depth as the camera's
// projection reads it, as a sprite's test does.
Fume_Ray pixel_ray(uint2 pixel) {
	float4 projection = frame.projection;
	float2 ndc = (float2(pixel) + 0.5) / float2(push.size) * float2(2, -2) + float2(-1, 1) - frame.jitter;
	float3 right = frame.camera_right.xyz;
	float3 up = frame.camera_up.xyz;
	float3 forward = cross(right, up);
	float near = projection.z;
	float depth = cn_texture(push.depth).Load(int3(pixel, 0)).r;
	float opaque = view_z(projection, depth);
	float2 xy = ndc / projection.xy;
	Fume_Ray ray;
	// The depth is reversed, so the far plane is 0.
	ray.sky = depth <= 0;
	if (is_orthographic(projection)) {
		ray.origin = right * xy.x + up * xy.y + forward * near;
		ray.direction = forward;
		ray.t_near = 0;
		ray.t_far = opaque - near;
		ray.depth_start = near;
		ray.depth_per_meter = 1;
	} else {
		float scale = length(float3(xy, 1));
		ray.origin = 0;
		ray.direction = (right * xy.x + up * xy.y + forward) / scale;
		ray.t_near = near * scale;
		ray.t_far = opaque * scale;
		ray.depth_start = 0;
		ray.depth_per_meter = 1 / scale;
	}
	return ray;
}

// record_hit is where a ray is inside a record's box and in the view: from x to y, and none when x >= y.
float2 record_hit(Fume_Record r, Fume_Ray ray) {
	float2 hit = fume_ray_box(r, fume_grid_point(r, ray.origin), fume_grid_direction(r, ray.direction));
	return float2(max(hit.x, ray.t_near), min(hit.y, ray.t_far));
}

// fume_world_shadow is how lit a sample is by a light, from the world's shadow maps. A light with a channel of the shadow
// mask has none, so it does not shadow the volumes, as it does not shadow the sprites. The volumes' own shadows are in
// light_falloff (see fume_shadow.hlsli).
float fume_world_shadow(Light_Record light, Light reaching, float3 p, float depth) {
	if (light.mask >= 0) {
		return 1;
	}
	return map_shadow(light, p, 0, reaching.direction, depth);
}

// fume_sample_light is the light that a sample at p, relative to the camera, at view depth depth, scatters toward the
// camera for each unit of its opacity: its albedo times every directional light and its cluster's punctual and area
// lights, through the phase and their shadow maps, as the fog's injection takes them, and the ray's ambient light
// through the occlusion. toward is the direction toward the camera. A light that reaches the sample with no light, such
// as a sun that the cloud shadow hides, takes no shadow lookups.
float3 fume_sample_light(Fume_Record r, float3 p, float depth, float3 toward, float3 ambient, float occlusion) {
	float3 direct = 0;
	for (uint i = 0; i < frame.directional_count; i++) {
		Light_Record l = load_light(i);
		Light reaching = light_falloff(l, p);
		if (any(reaching.color > 0)) {
			float phase = henyey_greenstein(r.anisotropy, dot(-reaching.direction, toward));
			direct += reaching.color * phase * fume_world_shadow(l, reaching, p, depth);
		}
	}
	if (frame.clustered != 0) {
		uint2 range = cn_buffer(frame.clusters).Load2(cluster_at(p, depth) * 8);
		ByteAddressBuffer indices = cn_buffer(frame.cluster_indices);
		for (uint j = 0; j < range.y; j++) {
			Light_Record l = load_light(indices.Load((range.x + j) * 4));
			Light reaching = light_falloff(l, p);
			if (any(reaching.color > 0)) {
				float phase = henyey_greenstein(r.anisotropy, dot(-reaching.direction, toward));
				direct += reaching.color * phase * fume_world_shadow(l, reaching, p, depth);
			}
		}
	}
	return r.albedo * (direct + ambient * occlusion);
}

// ray_ambient is the ambient light that a ray's volume scatters toward the camera, for each unit of scattering: the
// global illumination's diffuse light at the pixel, as a sprite takes it, or without it, or on the sky, where the global
// illumination has none, the frame's ambient light through the volume's phase, as the fog scatters it.
float3 ray_ambient(Fume_Record r, Fume_Ray ray, uint2 pixel, float3 toward) {
	if (frame.gi != 0 && !ray.sky) {
		return cn_texture(push.gi_diffuse).Load(int3(pixel, 0)).rgb;
	}
	return ambient_scattered(frame.ambient, r.anisotropy, toward);
}

// flush_span takes a lane's span through the air and the fog at the span's mean depth, and, when the span reads it,
// through the other surfaces' transmittance there. A span with no coverage reads nothing.
void flush_span(inout Fume_March m, Fume_Ray ray, float b0_before, float4 moments_before) {
	if (m.span_coverage <= 0) {
		return;
	}
	float t = m.span_t / m.span_coverage;
	float4 fog = air_and_fog_at(ray.origin + ray.direction * t);
	float others = 1;
	if (push.others == FUME_OTHERS_EACH_SPAN) {
		others = transmittance_at(b0_before, moments_before, warp_depth(ray.depth_start + t * ray.depth_per_meter, frame.projection));
	}
	fume_march_flush(m, fog, others);
}

// The march's light and coverage, 0 where it has none. The composite reads it at every pixel.
void write_light(uint2 id, float4 value) {
	if (push.light != 0 && all(id < push.size)) {
		cn_rw_texture(push.light)[id] = value;
	}
}

[numthreads(8, 8, 1)]
void cs_main(uint3 id : SV_DispatchThreadID, uint3 group : SV_GroupID) {
	// Every lane stays in the wave, so the wave's steps and votes count each one, and only those on the screen write.
	uint2 pixel = min(id.xy, push.size - 1);
	bool overdraw = frame.debug_view == DEBUG_TRANSPARENT_OVERDRAW;
	// Every thread of the group is in one tile, so its bits, and the loops over them, are the wave's.
	uint2 tile = group.xy / (FUME_TILE / 8);
	uint2 bits = WaveReadLaneFirst(cn_buffer(push.tiles).Load2(push.tiles_offset + (tile.y * push.tile_columns + tile.x) * FUME_TILE_WORDS * 4));
	if (all(bits == 0)) {
		write_light(id.xy, 0);
		return;
	}
	Fume_Ray ray = pixel_ray(pixel);

	// The volume that the wave's lanes enter first.
	float start = FAR_AWAY;
	uint chosen = 0;
	for (uint w = 0; w < FUME_TILE_WORDS; w++) {
		uint word = bits[w];
		while (word != 0) {
			uint index = w * 32 + firstbitlow(word);
			word &= word - 1;
			float2 hit = record_hit(load_fume_record(push.records, push.records_offset, index), ray);
			float entry = WaveActiveMin(hit.x < hit.y ? hit.x : FAR_AWAY);
			if (entry < start) {
				start = entry;
				chosen = index;
			}
		}
	}
	if (start >= FAR_AWAY) {
		write_light(id.xy, 0);
		return;
	}
	Fume_Record r = load_fume_record(push.records, push.records_offset, chosen);
	float2 hit = record_hit(r, ray);
	bool inside = hit.x < hit.y;
	float end = WaveActiveMax(inside ? hit.y : 0);
	// The volume's voxel times the level's step, which grows by the same ratio for every step when the wave's span
	// would take more than the level's steps.
	float step = max(r.voxel * push.step, (end - start) / float(push.steps));
	float jitter = push.noise != 0 ? blue_noise(push.noise, pixel, push.noise_slice).x : 0.5;
	ByteAddressBuffer pool = cn_buffer(push.pool);
	float3 origin = fume_grid_point(r, ray.origin);
	float3 direction = fume_grid_direction(r, ray.direction);
	// What the moments pass and the sprites wrote at the pixel: the other surfaces in front of each sample. A lane whose
	// ray misses the volume writes nothing, so it reads nothing, and the overdraw view reads only the count.
	RWTexture2D<float4> zeroth = cn_rw_texture(push.moments_zeroth);
	RWTexture2D<float4> moment_sums = cn_rw_texture(push.moments);
	float b0_before = 0;
	float4 moments_before = 0;
	if (inside) {
		b0_before = zeroth[pixel].r;
		if (!overdraw) {
			moments_before = moment_sums[pixel];
		}
	}
	// What lights the ray's samples alike: the direction toward the camera, and the ambient light, which the overdraw view
	// does not read.
	float3 toward = -ray.direction;
	float3 ambient = 0;
	if (inside && !overdraw) {
		ambient = ray_ambient(r, ray, pixel, toward);
	}

	Fume_March m = fume_march_start();
	float span_end = hit.x + FUME_FOG_SPAN;
	bool found = false;
	// One count for the wave: a lane past its own end, behind most of the volume, or in the overdraw view once it has
	// found density, does nothing in the steps that are left, and the loop ends when no lane does anything.
	for (uint i = 0; i < push.steps; i++) {
		float t = start + (float(i) + jitter) * step;
		bool alive = inside && t < hit.y && m.own > FUME_MIN_TRANSMITTANCE && !(overdraw && found);
		if (!WaveActiveAnyTrue(alive)) {
			break;
		}
		if (!alive || t < hit.x) {
			continue;
		}
		if (!overdraw && t >= span_end) {
			flush_span(m, ray, b0_before, moments_before);
			span_end = t + FUME_FOG_SPAN;
		}
		float3 v = origin + direction * t;
		float sigma = fume_density(pool, r, v) * r.extinction;
		if (sigma <= 0) {
			continue;
		}
		found = true;
		// The overdraw view's count is all it writes, and its moments hold counts, not optical depths.
		if (overdraw) {
			continue;
		}
		float depth = ray.depth_start + t * ray.depth_per_meter;
		float z = warp_depth(depth, frame.projection);
		// Most pixels have no other surfaces, which transmittance_at answers at once.
		float others = push.others == FUME_OTHERS_EACH_STEP ? transmittance_at(b0_before, moments_before, z) : 1;
		float3 light = fume_sample_light(r, ray.origin + ray.direction * t, depth, toward, ambient, fume_occlusion(pool, r, v));
		fume_march_step(m, sigma * step, z, t, others, light);
	}

	if (any(id.xy >= push.size)) {
		return;
	}
	if (overdraw) {
		if (found) {
			zeroth[pixel] = b0_before + 1;
		}
		return;
	}
	// The last span, which every lane has, also one that stopped early. The scene is pre-exposed, so the light takes the
	// exposure here, the fog's light with the volume's.
	flush_span(m, ray, b0_before, moments_before);
	m.light *= frame_exposure();
	write_light(id.xy, float4(m.light, m.coverage));
	if (m.b0 > 0) {
		zeroth[pixel] = b0_before + m.b0;
		moment_sums[pixel] = moments_before + m.moments;
	}
}
