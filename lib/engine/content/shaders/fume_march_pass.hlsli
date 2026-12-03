// The fumes' march (see docs/rendering/fumes.md#the-march), which fume_march.hlsl and fume_march_traced.hlsl include; the
// traced one defines FUME_TRACE, and traces the lights that have a channel of the shadow mask with RayQuery. After the
// moments pass and the sprites' moments, a thread for each pixel marches its ray from the near plane to its opaque surface
// through up to 4 volumes of its tile, the ones that its wave's lanes enter first, through the segments of the ray between
// their entries and exits (see docs/rendering/fumes.md#the-waves-volumes). Each sample is lit by the frame's directional
// lights and the wave's list of lights, with their shadow maps or rays, and by the ambient light through the volumes' baked
// occlusion (see docs/rendering/fumes.md#the-light). It is dimmed by the volumes in front of it, exactly, by the other
// transparent surfaces and sprites in front of it, from their moments, and by the air and the fog, which a ray reads once a
// span. The march adds the volumes' optical depth and its moments to theirs, and writes its light, pre-exposed, and its
// coverage for the composite. Every lane of a wave takes the same steps. Where the wave's smoke is dense, the lanes of a
// block of pixels each light one sample of a round of steps, and share them (see docs/rendering/fumes.md#the-shared-light).
// In the overdraw view, a pixel adds 1 for each volume in which its ray finds density, and writes no light. In the
// Fume_Rate view, it writes its wave's lowest rate as a color, with its coverage. Under keep_ids, it writes the entity
// ID and the depth that a click picks, where its coverage reaches TRANSPARENT_ID_CUTOFF (see
// docs/rendering/fumes.md#picking).
#ifndef FUME_MARCH_PASS_HLSLI
#define FUME_MARCH_PASS_HLSLI

#include "fume_march.hlsli"
#if FUME_TRACE
#include "ray_scene.hlsli"

// Directional rays stop this far away, in meters.
static const float FUME_RAY_DISTANCE = 10000;
#endif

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

#if FUME_TRACE
// fume_ray_lit is whether a ray from p, relative to the camera, toward a light meets no shadow caster. A point at the light
// has no ray, and is lit.
bool fume_ray_lit(Light_Record l, float3 p) {
	RayDesc ray;
	ray.Origin = p + frame.camera_offset.xyz;
	ray.TMin = 0;
	if (l.type == LIGHT_DIRECTIONAL) {
		ray.Direction = -l.direction;
		ray.TMax = FUME_RAY_DISTANCE;
	} else {
		float3 d = l.position - p;
		ray.TMax = length(d);
		if (ray.TMax <= 1e-4) {
			return true;
		}
		ray.Direction = d / ray.TMax;
	}
	RayQuery<RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH | RAY_FLAG_SKIP_PROCEDURAL_PRIMITIVES | RAY_FLAG_FORCE_OPAQUE> query;
	query.TraceRayInline(cn_accel(push.accel), 0, RAY_MASK_SHADOWS, ray);
	query.Proceed();
	return query.CommittedStatus() == COMMITTED_NOTHING;
}
#endif

// fume_world_shadow is how lit a sample is by a light, from the world's shadow maps. A light with a channel of the shadow
// mask has none: the traced march traces a ray toward it at each lit sample, and the plain one leaves it unshadowed, as the
// sprites do (see docs/rendering/fumes.md#the-traced-lights). The volumes' own shadows are in light_falloff (see
// fume_shadow.hlsli).
float fume_world_shadow(Light_Record light, Light reaching, float3 p, float depth) {
	if (light.mask >= 0) {
#if FUME_TRACE
		return fume_ray_lit(light, p) ? 1 : 0;
#else
		return 1;
#endif
	}
	return map_shadow(light, p, 0, reaching.direction, depth);
}

// The wave's light list (see docs/rendering/fumes.md#the-waves-lights): a copy for each thread of the group, in the
// column of its group index. Every lane of a wave stores the same indices, each in its own column, and reads only its
// own, so no lane reads another's stores: the list needs no barrier, holds also where the lanes diverge, and its waves
// can be of any size. Neighboring lanes are in neighboring words, so they are in different banks.
groupshared uint wave_lights[FUME_LIGHTS][64];

// The table of lanes (see docs/rendering/fumes.md#the-table-of-lanes): at each thread's index in the group, its lane, and a
// number that the lanes of its wave share, the group index of its wave's first active lane. Every thread writes its own before
// the one barrier, and nothing writes them after it, so the march loop waits for no other thread.
groupshared uint fume_lane_of[64];
groupshared uint fume_wave_of[64];

// fume_block_whole is whether every thread of the block of side x side pixels around local, in the group, is in wave.
bool fume_block_whole(uint2 local, uint side, uint wave) {
	uint2 corner = local & ~(side - 1);
	bool whole = true;
	for (uint y = 0; y < side; y++) {
		for (uint x = 0; x < side; x++) {
			whole = whole && fume_wave_of[(corner.y + y) * 8 + corner.x + x] == wave;
		}
	}
	return whole;
}

// The wave's volumes are a byte each of a uint, chosen, nearest first: the record's index in its low bits, and
// FUME_CHOSEN_GLOWS where the record has emission. A view has at most FUME_TILE_WORDS * 32 records, so the index fits
// below the mark.
static const uint FUME_CHOSEN_INDEX = 0x7f;
static const uint FUME_CHOSEN_GLOWS = 0x80;
_Static_assert(FUME_TILE_WORDS * 32 <= FUME_CHOSEN_INDEX + 1, "a record's index must fit below FUME_CHOSEN_GLOWS");

// fume_chosen_index is the record index of chosen's volume k.
uint fume_chosen_index(uint chosen, uint k) {
	return (chosen >> (8 * k)) & FUME_CHOSEN_INDEX;
}

// fume_chosen_glowing is the bits of chosen's volumes that have emission. The marks are in chosen itself, not a value of
// their own: one more value that the step loop keeps costs the march about 11% where no volume glows (see
// docs/rendering/fumes.md#the-emission).
uint fume_chosen_glowing(uint chosen) {
	uint marks = (chosen >> 7) & 0x01010101;
	return (marks | (marks >> 7) | (marks >> 14) | (marks >> 21)) & 0xf;
}

// Fume_Look is what a sample's volumes give its light, each the mean of theirs weighted by their extinction there: the
// albedo, Henyey and Greenstein's g, and the baked occlusion.
struct Fume_Look {
	float3 albedo;
	float anisotropy;
	float occlusion;
};

// Fume_Sample is what a point's volumes give it: the sum of their extinction, each one's, their look, and the bits of the
// volumes in which it found density.
struct Fume_Sample {
	float sigma;
	float4 sigmas;
	Fume_Look look;
	uint found;
};

// fume_sample_at is the volumes of mask at p, relative to the camera, each the record whose index is its byte of chosen.
// The overdraw view needs only the extinction and the bits, so its look is 0.
Fume_Sample fume_sample_at(ByteAddressBuffer pool, uint chosen, uint mask, float3 p, bool overdraw) {
	Fume_Sample s = (Fume_Sample)0;
	uint each = mask;
	while (each != 0) {
		uint k = firstbitlow(each);
		each &= each - 1;
		Fume_Record r = load_fume_record(push.records, push.records_offset, fume_chosen_index(chosen, k));
		float3 v = fume_grid_point(r, p);
		Fume_Brick_Place b = fume_brick_place(pool, r, v);
		if (!b.found) {
			continue;
		}
		float density = fume_brick_share(pool, r.bricks, r.ranges, b) * r.density_max * r.extinction;
		if (density <= 0) {
			continue;
		}
		s.found |= 1u << k;
		s.sigma += density;
		s.sigmas = select(uint4(0, 1, 2, 3) == k, density, s.sigmas);
		// The overdraw view's count is all it writes, and its moments hold counts, not optical depths.
		if (!overdraw) {
			s.look.albedo += density * r.albedo;
			s.look.anisotropy += density * r.anisotropy;
			s.look.occlusion += density * fume_occlusion(pool, r, v);
		}
	}
	if (s.sigma > 0 && !overdraw) {
		s.look.albedo /= s.sigma;
		s.look.anisotropy /= s.sigma;
		s.look.occlusion /= s.sigma;
	}
	return s;
}

// fume_glow_at is the light that the glowing volumes of a sample at p emit, each one's emission weighted by its
// extinction there, sigmas. Divided by the sample's extinction, it is their light for each unit of its opacity. Each of
// glowing is a volume in which the sample found density, so its brick is there. The sample does not keep the brick,
// which would cost the march as a value of the step loop does, so this finds it again.
float3 fume_glow_at(ByteAddressBuffer pool, uint chosen, uint glowing, float3 p, float4 sigmas) {
	ByteAddressBuffer records = cn_buffer(push.records);
	float3 glow = 0;
	while (glowing != 0) {
		uint k = firstbitlow(glowing);
		glowing &= glowing - 1;
		Fume_Record r = load_fume_record(push.records, push.records_offset, fume_chosen_index(chosen, k));
		Fume_Brick_Place b = fume_brick_place(pool, r, fume_grid_point(r, p));
		glow += dot(sigmas, float4(uint4(0, 1, 2, 3) == k)) * fume_emission(pool, records, r, b);
	}
	return glow;
}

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

// fume_direct is the light of the frame's lights that a sample at p, relative to the camera, at view depth depth, scatters
// toward the camera for each unit of its opacity, before its albedo: every directional light and the first count lights
// of the wave's list in column, through the phase of anisotropy g and their shadow maps, as the fog's injection takes
// them. toward is the direction toward the camera. A light of the list that does not reach the sample gives nothing. It
// is most of a sample's cost, and the part that a block of pixels shares (see docs/rendering/fumes.md#the-shared-light).
float3 fume_direct(float g, float3 p, float depth, float3 toward, uint column, uint count) {
	float3 direct = 0;
	for (uint i = 0; i < frame.directional_count; i++) {
		direct += fume_light_one(load_light(i), g, p, depth, toward);
	}
	for (uint j = 0; j < count; j++) {
		direct += fume_light_one(load_light(wave_lights[j][column]), g, p, depth, toward);
	}
	return direct;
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

// The march's pick under keep_ids: the entity ID that a click on the pixel picks, 0 for none, and its device depth.
// The fume IDs pass reads it at every pixel.
void write_pick(uint2 id, uint entity, float depth) {
	if (push.pick_ids != 0 && all(id < push.size)) {
		cn_rw_uint_texture(push.pick_ids - 1)[id] = entity;
		cn_rw_texture(push.pick_depth - 1)[id] = depth;
	}
}

// segment_base is a segment's step before the ratio: the smallest voxel of its mask's volumes times the level's step.
float segment_base(uint mask, float4 voxels) {
	float4 v = select((mask >> uint4(0, 1, 2, 3) & 1) != 0, voxels, FAR_AWAY);
	return push.step * min(min(v.x, v.y), min(v.z, v.w));
}

// segment_anisotropy is the mean of the anisotropies of a segment's mask's volumes, which a lit sample without density
// takes.
float segment_anisotropy(uint mask, float4 anisotropies) {
	bool4 in_it = (mask >> uint4(0, 1, 2, 3) & 1) != 0;
	return dot(select(in_it, anisotropies, 0), 1) / float(countbits(mask));
}

// The Fume_Rate view's colors of a wave's lowest rate: blue full, green half and red quarter, as the talk's.
float3 fume_rate_color(uint rate) {
	return rate == FUME_RATE_QUARTER ? float3(1, 0, 0) : (rate == FUME_RATE_HALF ? float3(0, 1, 0) : float3(0, 0, 1));
}

// fume_march marches one pixel. Each shader that includes this file calls it from its cs_main, with 8x8x1 threads, since
// the cooker finds a shader's stages by their entry points in its own file.
void fume_march(uint3 id, uint3 group, uint3 local, uint group_index) {
	// Every lane stays in the wave, so the wave's steps and votes count each one, and only those on the screen write.
	uint2 pixel = min(id.xy, push.size - 1);
	bool overdraw = frame.debug_view == DEBUG_TRANSPARENT_OVERDRAW;
	// Every thread of the group is in one tile, so its bits, and the loops over them, are the wave's, and this return is
	// the group's.
	uint2 tile = group.xy / (FUME_TILE / 8);
	uint2 bits = WaveReadLaneFirst(cn_buffer(push.tiles).Load2(push.tiles_offset + (tile.y * push.tile_columns + tile.x) * FUME_TILE_WORDS * 4));
	if (all(bits == 0)) {
		write_light(id.xy, 0);
		write_pick(id.xy, 0, 0);
		return;
	}
	// The table of lanes, which every thread of the group reaches before the one barrier. Shader Model 6.6 gives no
	// relation between a thread's index and its lane, so a lane finds the others of its block here.
	fume_lane_of[group_index] = WaveGetLaneIndex();
	fume_wave_of[group_index] = WaveReadLaneFirst(group_index);
	GroupMemoryBarrierWithGroupSync();
	// The deepest rate whose blocks the wave holds whole: a lane reads only the lanes of its own wave.
	uint wave = fume_wave_of[group_index];
	uint deepest = FUME_RATE_FULL;
	if (WaveActiveAllTrue(fume_block_whole(local.xy, 4, wave))) {
		deepest = FUME_RATE_QUARTER;
	} else if (WaveActiveAllTrue(fume_block_whole(local.xy, 2, wave))) {
		deepest = FUME_RATE_HALF;
	}
	Fume_Ray ray = pixel_ray(pixel);
	ByteAddressBuffer pool = cn_buffer(push.pool);

	// The wave's volumes: the FUME_WAVE_VOLUMES that its lanes enter first, by their boxes, nearest first, a byte each of
	// chosen. A fifth is left out.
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
		write_pick(id.xy, 0, 0);
		return;
	}

	// Each lane's own hits, tightened to the groups with bricks, and the wave's: the nearest entry and the farthest exit
	// of its lanes. A lane outside a volume reads none of its density, so the lane's first entry and last exit of them all
	// bound its steps. A volume that no lane's tightened hit reaches has no segments.
	float4 entries = FAR_AWAY;
	float4 exits = FAR_AWAY;
	float4 voxels = FAR_AWAY;
	float4 anisotropies = 0;
	// The ambient light that each of the volumes scatters toward the camera, a column each: their own from the world
	// probes, where the ambient pass ran (see docs/rendering/fumes.md#the-ambient-pass). The direction toward the camera
	// is the same at each sample of a ray, so a lane finds them once.
	float3 toward = -ray.direction;
	float3x4 ambients = 0;
	float lane_start = FAR_AWAY;
	float lane_end = -FAR_AWAY;
	uint inside_mask = 0;
	for (uint k = 0; k < count; k++) {
		Fume_Record r = load_fume_record(push.records, push.records_offset, fume_chosen_index(chosen, k));
		chosen |= r.emission_curve != 0 ? FUME_CHOSEN_GLOWS << (8 * k) : 0;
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
		anisotropies = select(this_one, r.anisotropy, anisotropies);
		if (push.ambient != 0) {
			Fume_Ambient own = cn_buffer(push.ambient - 1).Load<Fume_Ambient>(fume_chosen_index(chosen, k) * sizeof(Fume_Ambient));
			float3 scattered = ambient_scattered(own.light, r.anisotropy, toward);
			ambients[0] = select(this_one, scattered.r, ambients[0]);
			ambients[1] = select(this_one, scattered.g, ambients[1]);
			ambients[2] = select(this_one, scattered.b, ambients[2]);
		}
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
		write_pick(id.xy, 0, 0);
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
	// What lights the ray's samples alike: the global illumination's diffuse light at the pixel, as a sprite takes it,
	// where the volumes have no ambient light of their own, and the wave's list of lights. Without the global
	// illumination, or on the sky, where it has none, each sample takes the frame's ambient light through its volumes'
	// phase, as the fog scatters it. The overdraw view reads none of them.
	bool gi = frame.gi != 0 && !ray.sky;
	float3 gi_light = 0;
	if (inside && gi && push.ambient == 0 && !overdraw) {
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

	// The rate of the wave's light, which only drops, and the lowest that it reached, for the Fume_Rate view. The overdraw
	// view lights nothing.
	uint rate = overdraw ? FUME_RATE_FULL : min(push.first_rate, deepest);
	uint lowest = rate;
	Fume_March m = fume_march_start();
	Fume_Pick pick = (Fume_Pick)0;
	float span_end = lane_start + FUME_FOG_SPAN;
	uint found = 0;
	bool done = false;
	// One count for the wave: a lane past its own end, behind most of the volumes, or in the overdraw view once it has
	// found density in each volume that it is inside, does nothing in the steps that are left, and the march ends when no
	// lane does anything. The segments' steps add up to at most push.steps. A segment's steps go in rounds of 1 step at
	// full rate, 4 at half and 16 at quarter, and its last round can be shorter.
	for (uint g = 0; g < FUME_SEGMENTS && !done; g++) {
		uint mask = fume_segment_mask(segments, g);
		if (mask == 0) {
			continue;
		}
		float a = fume_segment_bound(segments, g);
		float length = fume_segment_bound(segments, g + 1) - a;
		uint n = fume_segment_steps(length, segment_base(mask, voxels), ratio);
		float step = length / float(n);
		for (uint i = 0; i < n && !done;) {
			// The round's rate, from the lanes that still march at its first step. A lane that has not entered counts with
			// all its light, so the rate stays full until the wave is inside. A lane that marches has some transmittance left,
			// so a most of 0 is a wave that has finished: it ends here, before it drops its rate or lights a round for no lane.
			if (!overdraw) {
				float first_t = a + (float(i) + jitter) * step;
				bool marching = inside && first_t < lane_end && m.own > FUME_MIN_TRANSMITTANCE;
				float most = WaveActiveMax(marching ? m.own : 0);
				if (most <= 0) {
					done = true;
					break;
				}
				rate = fume_rate_next(rate, deepest, most, push.half_under, push.quarter_under);
				lowest = max(lowest, rate);
			}
			uint count = min(1u << (2 * rate), n - i);
			// Below full rate, each lane lights the round's step at its place in its block, on its own ray, unless its ray
			// ends at an opaque surface first. Every lane is in a block that its wave holds whole.
			float4 lit = 0;
			if (rate != FUME_RATE_FULL) {
				uint place = fume_place(local.xy, rate, push.turn);
				float t = a + (float(i + place) + jitter) * step;
				if (place < count && t < ray.t_far) {
					float3 p = ray.origin + ray.direction * t;
					// With one volume, the look's anisotropy is the segment's, so the sample needs no lookup of its density.
					float g_lit = segment_anisotropy(mask, anisotropies);
					if ((mask & (mask - 1)) != 0) {
						Fume_Sample s = fume_sample_at(pool, chosen, mask, p, false);
						g_lit = s.sigma > 0 ? s.look.anisotropy : g_lit;
					}
					lit = float4(fume_direct(g_lit, p, ray.depth_start + t * ray.depth_per_meter, toward, group_index, lights), 1);
				}
			}
			for (uint j = 0; j < count; j++, i++) {
				float t = a + (float(i) + jitter) * step;
				bool alive = inside && t < lane_end && m.own > FUME_MIN_TRANSMITTANCE && !(overdraw && (found & inside_mask) == inside_mask);
				if (!WaveActiveAnyTrue(alive)) {
					done = true;
					break;
				}
				// The block's light for the step, read while every lane of the wave is active, as WaveReadLaneAt needs: the
				// two lit samples around the lane's own, blended. A source whose ray ended first has none.
				float4 block_light = 0;
				if (rate != FUME_RATE_FULL) {
					Fume_Blend b = fume_blend(j, jitter, count);
					uint2 source_a = fume_place_source(local.xy, rate, push.turn, b.a);
					uint2 source_b = fume_place_source(local.xy, rate, push.turn, b.b);
					float4 la = WaveReadLaneAt(lit, fume_lane_of[source_a.y * 8 + source_a.x]);
					float4 lb = WaveReadLaneAt(lit, fume_lane_of[source_b.y * 8 + source_b.x]);
					block_light = float4(lerp(la.rgb, lb.rgb, b.w), la.w * lb.w);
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
				Fume_Sample s = fume_sample_at(pool, chosen, mask, p, overdraw);
				found |= s.found;
				if (s.sigma <= 0 || overdraw) {
					continue;
				}
				float depth = ray.depth_start + t * ray.depth_per_meter;
				float z = warp_depth(depth, frame.projection);
				// Most pixels have no other surfaces, which transmittance_at answers at once.
				float others = push.others == FUME_OTHERS_EACH_STEP ? transmittance_at(b0_before, moments_before, z) : 1;
				// The volumes' own ambient light, weighted by their extinction as their look is, where the ambient pass ran.
				float3 ambient;
				if (push.ambient != 0) {
					ambient = mul(ambients, s.sigmas) / s.sigma;
				} else {
					ambient = gi ? gi_light : ambient_scattered(frame.ambient, s.look.anisotropy, toward);
				}
				// The block's light where it has one, and the lane's own otherwise. The albedo, the ambient light, the
				// occlusion and the emission are each pixel's own. The emission of the glowing volumes counts by the
				// step's opacity, as the scattered light does (see docs/rendering/fumes.md#the-emission).
				float3 direct = block_light.w > 0 ? block_light.rgb : fume_direct(s.look.anisotropy, p, depth, toward, group_index, lights);
				float3 light = s.look.albedo * (direct + ambient * s.look.occlusion);
				uint glowing = s.found & fume_chosen_glowing(chosen);
				if (glowing != 0) {
					light += fume_glow_at(pool, chosen, glowing, p, s.sigmas) / s.sigma;
				}
				fume_march_step(m, s.sigma * step, z, t, others, light);
				if (push.pick_ids != 0) {
					fume_pick_step(pick, m, fume_chosen_index(chosen, fume_dominant(s.sigmas)), t);
				}
			}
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
	write_light(id.xy, frame.debug_view == DEBUG_FUME_RATE ? float4(fume_rate_color(lowest), m.coverage) : float4(m.light, m.coverage));
	// The pick, where the coverage that the composite takes reaches the cutoff, as a glass's opacity does.
	uint entity = 0;
	float pick_depth = 0;
	if (pick.record != 0 && m.coverage >= TRANSPARENT_ID_CUTOFF) {
		entity = cn_buffer(push.records).Load(push.ids_offset + (pick.record - 1) * 4);
		pick_depth = device_depth(frame.projection, ray.depth_start + pick.t * ray.depth_per_meter);
	}
	write_pick(id.xy, entity, pick_depth);
	if (m.b0 > 0) {
		zeroth[pixel] = b0_before + m.b0;
		moment_sums[pixel] = moments_before + m.moments;
	}
}

#endif
