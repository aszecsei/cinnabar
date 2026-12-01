// The fumes' march (see docs/rendering/fumes.md#the-march): after the moments pass and the sprites' moments, a thread
// for each pixel marches its ray from the near plane to its opaque surface through up to 4 volumes of its tile, the ones
// that its wave's lanes enter first, through the segments of the ray between their entries and exits (see
// docs/rendering/fumes.md#the-waves-volumes). Each sample is lit by the frame's directional lights and the wave's list of
// lights, with their shadow maps, and by the ambient light through the volumes' baked occlusion (see
// docs/rendering/fumes.md#the-light). It is dimmed by the volumes in front of it, exactly, by the other transparent
// surfaces and sprites in front of it, from their moments, and by the air and the fog, which a ray reads once a span.
// The march adds the volumes' optical depth and its moments to theirs, and writes its light, pre-exposed, and its
// coverage for the composite. Every lane of a wave takes the same steps. In the overdraw view, a pixel adds 1 for each
// volume in which its ray finds density, and writes no light.
#include "fume_march.hlsli"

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

// The wave's light list (see docs/rendering/fumes.md#the-waves-lights): a copy for each thread of the group, in the
// column of its group index. Every lane of a wave stores the same indices, each in its own column, and reads only its
// own, so no lane reads another's stores: the list needs no barrier, holds also where the lanes diverge, and its waves
// can be of any size. Neighboring lanes are in neighboring words, so they are in different banks.
groupshared uint wave_lights[FUME_LIGHTS][64];

// Fume_Look is what a sample's volumes give its light, each the mean of theirs weighted by their extinction there: the
// albedo, Henyey and Greenstein's g, and the baked occlusion.
struct Fume_Look {
	float3 albedo;
	float anisotropy;
	float occlusion;
};

// fume_light_one is a light's light at a sample at p, through the phase and the world's shadow maps. A light that
// reaches the sample with no light, such as a sun that the cloud shadow hides, takes no shadow lookups.
float3 fume_light_one(Light_Record l, float g, float3 p, float depth, float3 toward) {
	Light reaching = light_falloff(l, p);
	if (!any(reaching.color > 0)) {
		return 0;
	}
	float phase = henyey_greenstein(g, dot(-reaching.direction, toward));
	return reaching.color * phase * fume_world_shadow(l, reaching, p, depth);
}

// fume_sample_light is the light that a sample at p, relative to the camera, at view depth depth, scatters toward the
// camera for each unit of its opacity: its albedo times every directional light and the first count lights of the
// wave's list in column, through the phase and their shadow maps, as the fog's injection takes them, and the ambient light
// through the occlusion. toward is the direction toward the camera. A light of the list that does not reach the sample
// gives nothing.
float3 fume_sample_light(Fume_Look look, float3 p, float depth, float3 toward, float3 ambient, uint column, uint count) {
	float3 direct = 0;
	for (uint i = 0; i < frame.directional_count; i++) {
		direct += fume_light_one(load_light(i), look.anisotropy, p, depth, toward);
	}
	for (uint j = 0; j < count; j++) {
		direct += fume_light_one(load_light(wave_lights[j][column]), look.anisotropy, p, depth, toward);
	}
	return look.albedo * (direct + ambient * look.occlusion);
}

// gather_wave_lights fills the lane's copy of the wave's list, in column, with the lights of a cluster tile's slices from first to last, in
// their order, each once, up to FUME_LIGHTS, and gives their count. Every argument is the wave's, so every lane takes the
// same loop.
uint gather_wave_lights(uint column, uint2 tile, uint first, uint last) {
	if (frame.clustered == 0) {
		return 0;
	}
	ByteAddressBuffer clusters = cn_buffer(frame.clusters);
	ByteAddressBuffer indices = cn_buffer(frame.cluster_indices);
	uint count = 0;
	for (uint s = first; s <= last && count < FUME_LIGHTS; s++) {
		uint2 range = clusters.Load2(((s * frame.cluster_rows + tile.y) * frame.cluster_columns + tile.x) * 8);
		for (uint j = 0; j < range.y && count < FUME_LIGHTS; j++) {
			uint light = indices.Load((range.x + j) * 4);
			bool seen = false;
			for (uint q = 0; q < count; q++) {
				seen = seen || wave_lights[q][column] == light;
			}
			if (!seen) {
				wave_lights[count][column] = light;
				count++;
			}
		}
	}
	return count;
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

// segment_base is a segment's step before the ratio: the smallest voxel of its mask's volumes times the level's step.
float segment_base(uint mask, float4 voxels) {
	float4 v = select((mask >> uint4(0, 1, 2, 3) & 1) != 0, voxels, FAR_AWAY);
	return push.step * min(min(v.x, v.y), min(v.z, v.w));
}

[numthreads(8, 8, 1)]
void cs_main(uint3 id : SV_DispatchThreadID, uint3 group : SV_GroupID, uint group_index : SV_GroupIndex) {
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
	ByteAddressBuffer pool = cn_buffer(push.pool);

	// The wave's volumes: the FUME_WAVE_VOLUMES that its lanes enter first, by their boxes, nearest first. A record's
	// index is below 64, so the four are a byte each of chosen. A fifth is left out.
	float4 nearest = FAR_AWAY;
	uint chosen = 0;
	uint count = 0;
	[unroll] for (uint w = 0; w < FUME_TILE_WORDS; w++) {
		uint word = bits[w];
		while (word != 0) {
			uint index = w * 32 + firstbitlow(word);
			word &= word - 1;
			float2 hit = record_hit(load_fume_record(push.records, push.records_offset, index), ray);
			float entry = WaveActiveMin(hit.x < hit.y ? hit.x : FAR_AWAY);
			if (entry >= nearest.w) {
				continue;
			}
			// Its place among the nearest, after those at the same entry, which pushes the farthest out. Each place
			// takes the one before it, the entry or its own, with no index.
			uint at = (nearest.x <= entry ? 1 : 0) + (nearest.y <= entry ? 1 : 0) + (nearest.z <= entry ? 1 : 0);
			uint4 place = uint4(0, 1, 2, 3);
			float4 before = float4(FAR_AWAY, nearest.xyz);
			nearest = select(place > at, before, select(place == at, entry, nearest));
			uint below = at == 0 ? 0 : chosen & ((1u << (8 * at)) - 1);
			chosen = below | ((chosen & ~below) << 8) | (index << (8 * at));
			count = min(count + 1, FUME_WAVE_VOLUMES);
		}
	}
	if (count == 0) {
		write_light(id.xy, 0);
		return;
	}

	// Each lane's own hits, tightened to the groups with bricks, and the wave's: the nearest entry and the farthest exit
	// of its lanes. A lane outside a volume reads none of its density, so the lane's first entry and last exit of them all
	// bound its steps. A volume that no lane's tightened hit reaches has no segments.
	float4 entries = FAR_AWAY;
	float4 exits = FAR_AWAY;
	float4 voxels = FAR_AWAY;
	float lane_start = FAR_AWAY;
	float lane_end = -FAR_AWAY;
	uint inside_mask = 0;
	for (uint k = 0; k < count; k++) {
		Fume_Record r = load_fume_record(push.records, push.records_offset, (chosen >> (8 * k)) & 0xff);
		float2 hit = record_hit(r, ray);
		hit = fume_occupied_hit(pool, r, fume_grid_point(r, ray.origin), fume_grid_direction(r, ray.direction), hit);
		bool in_it = hit.x < hit.y;
		float entry = WaveActiveMin(in_it ? hit.x : FAR_AWAY);
		float exit = WaveActiveMax(in_it ? hit.y : -FAR_AWAY);
		bool4 this_one = uint4(0, 1, 2, 3) == k;
		if (entry < exit) {
			entries = select(this_one, entry, entries);
			exits = select(this_one, exit, exits);
		}
		if (in_it) {
			lane_start = min(lane_start, hit.x);
			lane_end = max(lane_end, hit.y);
			inside_mask |= 1u << k;
		}
		voxels = select(this_one, r.voxel, voxels);
	}
	bool inside = inside_mask != 0;
	Fume_Segments segments = fume_segments(entries, exits);
	// The segments' length in their base steps, which sets the ratio, and the wave's first and last marched t.
	float total = 0;
	uint marched = 0;
	float first = FAR_AWAY;
	float last = -FAR_AWAY;
	[unroll] for (uint s = 0; s < FUME_SEGMENTS; s++) {
		uint mask = fume_segment_mask(segments, s);
		if (mask != 0) {
			float a = fume_segment_bound(segments, s);
			float b = fume_segment_bound(segments, s + 1);
			total += (b - a) / segment_base(mask, voxels);
			marched++;
			first = min(first, a);
			last = max(last, b);
		}
	}
	if (marched == 0) {
		write_light(id.xy, 0);
		return;
	}
	float ratio = fume_step_ratio(total, marched, push.steps);
	float jitter = push.noise != 0 ? blue_noise(push.noise, pixel, push.noise_slice).x : 0.5;

	// What the moments pass and the sprites wrote at the pixel: the other surfaces in front of each sample. A lane whose
	// ray misses the volumes writes nothing, so it reads nothing, and the overdraw view reads only the count.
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
	// What lights the ray's samples alike: the direction toward the camera, the global illumination's diffuse light at
	// the pixel, as a sprite takes it, and the wave's list of lights. Without the global illumination, or on the sky,
	// where it has none, each sample takes the frame's ambient light through its volumes' phase, as the fog scatters it.
	// The overdraw view reads none of them.
	float3 toward = -ray.direction;
	bool gi = frame.gi != 0 && !ray.sky;
	float3 gi_light = 0;
	if (inside && gi && !overdraw) {
		gi_light = cn_texture(push.gi_diffuse).Load(int3(pixel, 0)).rgb;
	}
	uint lights = 0;
	if (!overdraw && frame.clustered != 0) {
		// The group is in one cluster tile, and the wave's rays cross the slices between its lanes' nearest view depth at
		// the first segment and their farthest at the last.
		uint2 cluster_tile = min(group.xy * 8 / CLUSTER_TILE, uint2(frame.cluster_columns, frame.cluster_rows) - 1);
		float near_depth = WaveActiveMin(ray.depth_start + first * ray.depth_per_meter);
		float far_depth = WaveActiveMax(ray.depth_start + last * ray.depth_per_meter);
		uint near_slice = uint(clamp(slice_of(frame.projection, near_depth, frame.slice_scale, frame.slice_bias), 0, CLUSTER_SLICES - 1));
		uint far_slice = uint(clamp(slice_of(frame.projection, far_depth, frame.slice_scale, frame.slice_bias), 0, CLUSTER_SLICES - 1));
		lights = gather_wave_lights(group_index, cluster_tile, near_slice, far_slice);
	}

	Fume_March m = fume_march_start();
	float span_end = lane_start + FUME_FOG_SPAN;
	uint found = 0;
	bool done = false;
	// One count for the wave: a lane past its own end, behind most of the volumes, or in the overdraw view once it has
	// found density in each volume that it is inside, does nothing in the steps that are left, and the march ends when no
	// lane does anything. The segments' steps add up to at most push.steps.
	for (uint g = 0; g < FUME_SEGMENTS && !done; g++) {
		uint mask = fume_segment_mask(segments, g);
		if (mask == 0) {
			continue;
		}
		float a = fume_segment_bound(segments, g);
		float length = fume_segment_bound(segments, g + 1) - a;
		uint n = fume_segment_steps(length, segment_base(mask, voxels), ratio);
		float step = length / float(n);
		for (uint i = 0; i < n; i++) {
			float t = a + (float(i) + jitter) * step;
			bool alive = inside && t < lane_end && m.own > FUME_MIN_TRANSMITTANCE && !(overdraw && (found & inside_mask) == inside_mask);
			if (!WaveActiveAnyTrue(alive)) {
				done = true;
				break;
			}
			if (!alive || t < lane_start) {
				continue;
			}
			if (!overdraw && t >= span_end) {
				flush_span(m, ray, b0_before, moments_before);
				span_end = t + FUME_FOG_SPAN;
			}
			// The segment's volumes at the sample, and their look, weighted by their extinction there.
			float3 p = ray.origin + ray.direction * t;
			float sigma = 0;
			Fume_Look look = (Fume_Look)0;
			uint each = mask;
			while (each != 0) {
				uint k = firstbitlow(each);
				each &= each - 1;
				Fume_Record r = load_fume_record(push.records, push.records_offset, (chosen >> (8 * k)) & 0xff);
				float3 v = fume_grid_point(r, p);
				float density = fume_density(pool, r, v) * r.extinction;
				if (density <= 0) {
					continue;
				}
				found |= 1u << k;
				sigma += density;
				// The overdraw view's count is all it writes, and its moments hold counts, not optical depths.
				if (!overdraw) {
					look.albedo += density * r.albedo;
					look.anisotropy += density * r.anisotropy;
					look.occlusion += density * fume_occlusion(pool, r, v);
				}
			}
			if (sigma <= 0 || overdraw) {
				continue;
			}
			look.albedo /= sigma;
			look.anisotropy /= sigma;
			look.occlusion /= sigma;
			float depth = ray.depth_start + t * ray.depth_per_meter;
			float z = warp_depth(depth, frame.projection);
			// Most pixels have no other surfaces, which transmittance_at answers at once.
			float others = push.others == FUME_OTHERS_EACH_STEP ? transmittance_at(b0_before, moments_before, z) : 1;
			float3 ambient = gi ? gi_light : ambient_scattered(frame.ambient, look.anisotropy, toward);
			float3 light = fume_sample_light(look, p, depth, toward, ambient, group_index, lights);
			fume_march_step(m, sigma * step, z, t, others, light);
		}
	}

	if (any(id.xy >= push.size)) {
		return;
	}
	if (overdraw) {
		if (found != 0) {
			zeroth[pixel] = b0_before + countbits(found);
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
