// The radiance cache at the GI's hits (see docs/rendering/global-illumination.md#radiance-cache), in phases, a dispatch
// each, which lib/engine/render/gi_cache.odin adds:
//   Clear: new storage empties every slot and the counters.
//   Lookup: a thread for each of a client's rays, after its trace and before its hit shading. A hit that its cell can
//   light takes the cell's light, a surface of its point and normal, and a mark that the binning and the light passes
//   skip. A hit whose cell has no surface, another cell's or an old one, asks for it: the frame's first such hit of each
//   cell gives the cell its own surface once it is shaded.
//   Capture: a thread for each of a client's rays, after its hit shading, gives each cell that a ray asked for the ray's
//   surface.
//   Scan: a thread for each slot counts the cells that the refresh may light, by priority: new cells, then by the age
//   of their light.
//   Select: one thread finds the lowest priority that the budget reaches, and how many of its cells it takes.
//   Emit: a thread for each slot lists the cells that the refresh lights.
//   Build: a thread for each cell of the budget gives its listed cell's point and normal as a hit of a ray along its
//   normal, on a white diffuse surface, for the hits' light pass, or a skipped record.
//   Store: a thread for each cell of the budget blends the light that the pass gave into its cell's mean.
#include "gi_cache.hlsli"
#define MATERIAL_PUSH Cache_Push
#include "material_common.hlsli"
#include "gi_hit_screen.hlsli"

static const uint PHASE_CLEAR = 0;
static const uint PHASE_LOOKUP = 1;
static const uint PHASE_CAPTURE = 2;
static const uint PHASE_SCAN = 3;
static const uint PHASE_SELECT = 4;
static const uint PHASE_EMIT = 5;
static const uint PHASE_BUILD = 6;
static const uint PHASE_STORE = 7;

groupshared uint g_counts[CACHE_BUCKETS];

Cache_Grid cache_grid() {
	return cn_buffer(push.grid).Load<Cache_Grid>(push.grid_offset);
}

// cache_submesh is a slot's record in the hit table, and the record of the submesh that holds a primitive, as the
// binning finds it, or false.
bool cache_submesh(Translucency tr, uint slot, uint primitive, out Hit_Instance instance, out uint entry, out Hit_Submesh submesh) {
	instance = cn_buffer(tr.hit_instances).Load<Hit_Instance>(tr.hit_instances_offset + slot * sizeof(Hit_Instance));
	entry = ~0u;
	submesh = (Hit_Submesh)0;
	for (uint k = 0; k < min(instance.count, HIT_MAX_SUBMESHES); k++) {
		Hit_Submesh s = cn_buffer(tr.hit_submeshes).Load<Hit_Submesh>(tr.hit_submeshes_offset + (instance.first + k) * sizeof(Hit_Submesh));
		if (primitive - s.first_primitive < s.primitive_count) {
			entry = instance.first + k;
			submesh = s;
			return true;
		}
	}
	return false;
}

// cache_listed is whether a submesh of the hit table is one of the GI's listed emitters, which the hits sample.
bool cache_listed(Translucency tr, uint entry) {
	if (tr.valid == 0) {
		return false;
	}
	Emitter_Table_Header header = load_emitter_header(tr.table, tr.table_offset);
	if (entry >= header.entries) {
		return false;
	}
	return cn_buffer(tr.table).Load(tr.table_offset + header.hit_emitters + entry * 4) < header.count;
}

// cache_claim makes the frame's first hit to ask for a cell's surface the one that gives it: true when it moved the
// slot's claim from the frame that it read to this one.
bool cache_claim(RWByteAddressBuffer slots, uint address, uint seen, uint frame) {
	if (seen == frame) {
		return false;
	}
	uint original;
	slots.InterlockedCompareExchange(address + CACHE_CLAIM, seen, frame, original);
	return original == seen;
}

void lookup(Cache_Grid grid, uint ray) {
	RWByteAddressBuffer cache_rays = cn_rw_buffer(push.cache_rays);
	cache_rays.Store2(ray * 8, uint2(CACHE_NONE, 0));
	RWByteAddressBuffer hits = cn_rw_buffer(push.hits);
	Hit_Record hit = hits.Load<Hit_Record>(ray * sizeof(Hit_Record));
	// Only a front face reads a cell: a back face's light depends on whether its material is two-sided, which only
	// hit shading knows.
	if (hit_missed(hit) || (hit.instance & HIT_FRONT) == 0) {
		return;
	}
	Translucency tr = push.translucency;
	uint slot = hit.instance & HIT_SLOT_MASK;
	Hit_Instance record;
	uint entry;
	Hit_Submesh submesh;
	if (!cache_submesh(tr, slot, hit.primitive, record, entry, submesh)) {
		return;
	}
	// A translucent submesh's hit is the fallback's. A listed emitter's hit keeps its own light, whose emission the world
	// probes' update takes out of their hit irradiance by the hit's own triangle.
	if ((submesh.bin & HIT_TRANSLUCENT) != 0 || cache_listed(tr, entry)) {
		return;
	}
	// A ray's cone narrower than the first level's cells is narrower than its own level's, so it is left before its
	// triangle is read (see below).
	if (hit.cone_width < grid.levels[0].corner.w) {
		return;
	}

	// The hit's point and its triangle's normal toward the ray, from the mesh's positions, as hit shading places them.
	Mesh_Record m = cn_buffer(frame.meshes).Load<Mesh_Record>(frame.meshes_offset + record.mesh * sizeof(Mesh_Record));
	Instance_Record instance = cn_buffer(frame.instances).Load<Instance_Record>(slot * sizeof(Instance_Record));
	float2 b = float2(hit.barycentrics & 0xffff, hit.barycentrics >> 16) / 65535.0;
	float3 w = float3(1 - b.x - b.y, b.x, b.y);
	float3 corners[3];
	[unroll] for (uint k = 0; k < 3; k++) {
		float3 local = cn_buffer(m.positions).Load<float3>(m.positions_offset + mesh_index(m, hit.primitive * 3 + k) * 12);
		corners[k] = transform_point(instance.rows, local);
	}
	float3 position = corners[0] * w.x + corners[1] * w.y + corners[2] * w.z;
	float3 across = cross(corners[1] - corners[0], corners[2] - corners[0]);
	float area = length(across);
	if (area <= 0) {
		return;
	}
	float3 direction = hit_unpack_unit(hit.direction);
	float3 facing = dot(across, direction) < 0 ? across / area : -across / area;
	float3 p = position - frame.camera_offset.xyz;

	// The cell, at the level of the hit's distance, within the level's reach. A ray whose cone is narrower than the cell,
	// as a sharp reflection's, would show the cell's edges, and keeps its own light.
	uint level = cache_level_of(length(p), grid.near);
	Cache_Level l = grid.levels[level];
	if (hit.cone_width < l.corner.w) {
		return;
	}
	int3 c = int3(floor((p - l.corner.xyz) / l.corner.w));
	if (any(c < -CACHE_REACH) || any(c >= CACHE_REACH)) {
		return;
	}
	// A hit that the screen shows takes the screen's light in the client's screen pass, unless its ray crossed glass.
	float3 through = push.transmit_valid != 0 ? load_transmittance(push.transmit, ray) : 1;
	float2 uv;
	if (push.lit_valid != 0 && all(through >= 1) && screen_place(p, facing, push.depth, push.normals, uv)) {
		return;
	}
	uint bin = cache_normal_bin(facing);
	uint key = cache_key(level, bin, uint3(l.low.xyz + c));
	uint check = cache_check(level, bin, cache_cell_of(l, c));

	// The key's slot, as cache_probe in lib/engine/render/gi_cache.odin finds it: the slot that holds the key, before the
	// first empty slot, or else the first slot on the way that no hit has used for long, or else that empty slot. A key is
	// never taken out of a slot but by another key, so no slot after an empty one holds it.
	RWByteAddressBuffer slots = cn_rw_buffer(grid.slots);
	uint at = lowbias32(key) & grid.mask;
	uint found = CACHE_NONE;
	uint expired = CACHE_NONE;
	uint expired_used = 0;
	for (uint step = 0; step < CACHE_PROBE_STEPS; step++) {
		uint address = at * CACHE_SLOT_SIZE;
		uint k = slots.Load(address + CACHE_KEY);
		if (k == key) {
			found = at;
			break;
		}
		if (k == 0) {
			if (expired != CACHE_NONE) {
				break;
			}
			uint original;
			slots.InterlockedCompareExchange(address + CACHE_KEY, 0, key, original);
			if (original == 0) {
				// Its frame of use is 0 until this store, and a slot of frame 0 is never taken from its key.
				slots.Store(address + CACHE_USED, grid.frame);
				found = at;
				break;
			}
			if (original == key) {
				found = at;
				break;
			}
			// Another cell took it first: the probing goes on past it.
		} else if (expired == CACHE_NONE) {
			uint used = slots.Load(address + CACHE_USED);
			if (used != 0 && grid.frame - used > grid.evict_age) {
				expired = at;
				expired_used = used;
			}
		}
		at = (at + 1) & grid.mask;
	}
	if (found == CACHE_NONE && expired != CACHE_NONE) {
		// The hit that moves the slot's frame of use to this frame takes it, so one hit a frame takes a slot, and a hit
		// that uses its old cell keeps it. A hit that loses lights itself this frame, as the hit that won may hold its key.
		uint address = expired * CACHE_SLOT_SIZE;
		uint original;
		slots.InterlockedCompareExchange(address + CACHE_USED, expired_used, grid.frame, original);
		if (original == expired_used) {
			// Its surface and light are another cell's until a hit gives it its own.
			slots.Store(address + CACHE_CHECK, 0);
			slots.Store(address + CACHE_LIT, 0);
			slots.Store(address + CACHE_KEY, key);
			found = expired;
		}
	}
	if (found == CACHE_NONE) {
		return;
	}
	uint address = found * CACHE_SLOT_SIZE;
	// The key, the check, the frame of the cell's last use and of its surface.
	uint4 head = slots.Load4(address);
	if (head.y != check) {
		// A new cell, or one that holds another cell's surface: the frame's first hit to ask gives it its own.
		if (cache_claim(slots, address, head.w, grid.frame)) {
			cache_rays.Store2(ray * 8, uint2(found | CACHE_CAPTURE, check));
		}
		return;
	}
	// An old surface is taken again, so that a material's change reaches the cell, an emitter's or a glossy surface's
	// too, which no hit reads.
	if (grid.frame - head.w > grid.surface_age && cache_claim(slots, address, head.w, grid.frame)) {
		cache_rays.Store2(ray * 8, uint2(found | CACHE_CAPTURE, check));
		return;
	}
	// The frame of its light, its light, its place and its normal; its albedo, emission, mean's count and flags.
	uint4 light = slots.Load4(address + CACHE_LIT);
	uint4 surface = slots.Load4(address + CACHE_ALBEDO);
	// An emitter's cell is never read: an emitter may be listed, and then the hits sample it.
	if (dot(unpack_rgb9e5(surface.y), CACHE_LUMA) >= CACHE_EMITTER_LUMINANCE) {
		return;
	}
	// A hit whose specular albedo would be more than its diffuse albedo, a metal or a dielectric seen edge on, keeps its
	// own light, as the screen pass leaves it.
	float3 albedo = float3(surface.x & 0xff, (surface.x >> 8) & 0xff, (surface.x >> 16) & 0xff) / 255.0;
	float roughness = float(surface.x >> 24) / 255.0;
	float f0 = float(light.z >> 24) / 255.0;
	float specular = cache_specular(f0, roughness, saturate(dot(facing, -direction)), (surface.w & CACHE_NO_SPECULAR) != 0);
	if (specular > dot(albedo, CACHE_LUMA)) {
		return;
	}
	if (head.z != grid.frame) {
		slots.Store(address + CACHE_USED, grid.frame);
	}
	// A cell without light, or with light too old, lets the hit light itself; the refresh lights it, as it is used.
	if (light.x == 0 || grid.frame - light.x > grid.max_age) {
		return;
	}
	// The cell's light is what a white diffuse surface there sends back: its direct light over π and the world probes' hit
	// irradiance. Its albedo takes it, and so does the hit's specular albedo, as if its lobe were diffuse, as the hits'
	// light takes the probes' light in its specular part.
	float3 cell = unpack_rgb9e5(surface.y) + (albedo + specular) * unpack_rgb9e5(light.y);
	cn_rw_buffer(push.rays).Store<float4>(ray * 16, float4(cell * through, hit.t));
	cn_rw_buffer(push.surfaces).Store<Hit_Surface>(ray * sizeof(Hit_Surface), pack_hit_surface(position, facing, facing, 0, 0, 0, 1, 0));
	hit.bin = HIT_BIN_RESOLVED;
	hit.entry = entry;
	hits.Store<Hit_Record>(ray * sizeof(Hit_Record), hit);
}

void capture(Cache_Grid grid, uint ray) {
	uint2 word = cn_buffer(push.cache_rays).Load2(ray * 8);
	if (word.x == CACHE_NONE || (word.x & CACHE_CAPTURE) == 0) {
		return;
	}
	// A surface that is not the material's is not the cell's: the fallback's, whose hit pipeline may not be ready yet, or
	// a masked material's hole.
	Hit_Surface s = load_hit_surface(push.surfaces, ray);
	if ((hit_flags(s) & (HIT_SURFACE_FALLBACK | HIT_SURFACE_CUTOUT | HIT_SURFACE_BACK | HIT_SURFACE_TRANSLUCENT)) != 0) {
		return;
	}
	RWByteAddressBuffer slots = cn_rw_buffer(grid.slots);
	uint address = (word.x & CACHE_SLOT_MASK) * CACHE_SLOT_SIZE;
	uint key = slots.Load(address + CACHE_KEY);
	uint level = cache_key_level(key);
	Cache_Level l = grid.levels[level];
	int3 c = cache_unwrap(l, cache_key_low(key));
	// A slot that another cell took after the lookup is left: its key names a cell of another check.
	if (cache_check(level, cache_key_bin(key), cache_cell_of(l, c)) != word.y) {
		return;
	}
	float3 corner = l.corner.xyz + float3(c) * l.corner.w;
	float3 within = saturate((s.position - frame.camera_offset.xyz - corner) / l.corner.w);
	uint3 q = min(uint3(within * 256), 255u);
	// The specular albedo's F0, from the specular albedo along the ray, by the environment BRDF at the ray's n·v.
	float3 direction = hit_unpack_unit(load_hit(push.hits, ray).direction);
	float roughness = hit_roughness(s);
	float2 environment = hit_environment(roughness, saturate(dot(hit_unpack_unit(s.normal), -direction)));
	float specular = dot(hit_specular(s), CACHE_LUMA);
	float f0 = saturate((specular - environment.y) / max(environment.x, 1e-3));
	// A cell that held another cell's surface has no light of its own yet, and takes this hit's point and normal; its use
	// is this frame's, as a cell of the same key that the camera left had an older one. A cell that takes its surface
	// again keeps its point and its normal, so its light does not step to another point's, as across a shadow's edge, and
	// takes only the material, which a change of the material moves.
	uint place = slots.Load(address + CACHE_PLACE) & 0xffffff;
	if (slots.Load(address + CACHE_CHECK) != word.y) {
		slots.Store(address + CACHE_USED, grid.frame);
		slots.Store(address + CACHE_LIT, 0);
		slots.Store(address + CACHE_COUNT, 0);
		slots.Store(address + CACHE_NORMAL, s.geometric);
		place = q.x | (q.y << 8) | (q.z << 16);
	}
	slots.Store(address + CACHE_CHECK, word.y);
	slots.Store(address + CACHE_PLACE, place | (uint(round(f0 * 255)) << 24));
	slots.Store(address + CACHE_ALBEDO, (s.albedo & 0xffffff) | (s.specular_roughness & 0xff000000));
	slots.Store(address + CACHE_EMISSION, s.emission);
	slots.Store(address + CACHE_FLAGS, (s.specular_roughness & 0xffffff) == 0 ? CACHE_NO_SPECULAR : 0);
}

// cache_bucket matches cache_bucket in lib/engine/render/gi_cache.odin: a slot's priority for the refresh, 0 when it is
// no candidate.
uint cache_bucket(Cache_Grid grid, RWByteAddressBuffer slots, uint slot) {
	uint address = slot * CACHE_SLOT_SIZE;
	uint4 head = slots.Load4(address);
	uint lit = slots.Load(address + CACHE_LIT);
	if (head.x == 0 || head.y == 0 || grid.frame - head.z > grid.used_age || lit == grid.frame) {
		return 0;
	}
	if (dot(unpack_rgb9e5(slots.Load(address + CACHE_EMISSION)), CACHE_LUMA) >= CACHE_EMITTER_LUMINANCE) {
		return 0;
	}
	if (lit == 0) {
		return CACHE_NEW;
	}
	return min(grid.frame - lit, CACHE_NEW - 1);
}

void build(Cache_Grid grid, uint i) {
	RWByteAddressBuffer slots = cn_rw_buffer(grid.slots);
	Hit_Record r = (Hit_Record)0;
	r.instance = HIT_MISS;
	r.bin = HIT_BIN_RESOLVED;
	Hit_Surface s = (Hit_Surface)0;
	uint listed = min(cn_rw_buffer(grid.counters).Load(CACHE_LISTED), grid.budget);
	if (i < listed) {
		uint address = cn_rw_buffer(grid.list).Load(i * 4) * CACHE_SLOT_SIZE;
		uint key = slots.Load(address + CACHE_KEY);
		uint level = cache_key_level(key);
		uint bin = cache_key_bin(key);
		Cache_Level l = grid.levels[level];
		int3 c = cache_unwrap(l, cache_key_low(key));
		// A cell that the camera has left by more than its level's reach unwraps to another cell, which its check tells.
		if (cache_check(level, bin, cache_cell_of(l, c)) == slots.Load(address + CACHE_CHECK)) {
			uint place = slots.Load(address + CACHE_PLACE);
			float3 n = hit_unpack_unit(slots.Load(address + CACHE_NORMAL));
			float3 offset = (float3(place & 0xff, (place >> 8) & 0xff, (place >> 16) & 0xff) + 0.5) / 256;
			// Off its surface by its place's precision, so that its shadow rays start in front of it.
			float3 p = l.corner.xyz + (float3(c) + offset) * l.corner.w + n * (l.corner.w / 256);
			r.instance = HIT_FRONT;
			r.direction = hit_pack_unit(-n);
			r.t = max(length(p), l.corner.w);
			r.bin = 0;
			r.entry = ~0u;
			// A white diffuse surface without emission, so its light is the cell's irradiance over π, which a hit's
			// albedo and specular albedo take.
			s = pack_hit_surface(p + frame.camera_offset.xyz, n, n, 1, 0, 0, 1, 0);
		}
	}
	cn_rw_buffer(push.hits).Store<Hit_Record>(i * sizeof(Hit_Record), r);
	cn_rw_buffer(push.surfaces).Store<Hit_Surface>(i * sizeof(Hit_Surface), s);
}

void store(Cache_Grid grid, uint i) {
	Hit_Record r = load_hit(push.hits, i);
	if (hit_resolved(r)) {
		return;
	}
	RWByteAddressBuffer slots = cn_rw_buffer(grid.slots);
	uint address = cn_rw_buffer(grid.list).Load(i * 4) * CACHE_SLOT_SIZE;
	float3 light = max(cn_buffer(push.rays).Load<float4>(i * 16).rgb, 0);
	uint lit = slots.Load(address + CACHE_LIT);
	uint count = lit == 0 ? 1 : min(slots.Load(address + CACHE_COUNT) + 1, CACHE_MEAN);
	float3 mean = lit == 0 ? light : lerp(unpack_rgb9e5(slots.Load(address + CACHE_LIGHT)), light, 1.0 / count);
	slots.Store(address + CACHE_LIGHT, pack_rgb9e5(mean));
	slots.Store(address + CACHE_LIT, grid.frame);
	slots.Store(address + CACHE_COUNT, count);
}

[numthreads(64, 1, 1)]
void cs_main(uint3 id : SV_DispatchThreadID, uint index : SV_GroupIndex) {
	Cache_Grid grid = cache_grid();
	RWByteAddressBuffer counters = cn_rw_buffer(grid.counters);
	if (push.phase == PHASE_CLEAR) {
		if (id.x <= grid.mask) {
			uint address = id.x * CACHE_SLOT_SIZE;
			RWByteAddressBuffer slots = cn_rw_buffer(grid.slots);
			slots.Store4(address, 0);
			slots.Store4(address + 16, 0);
			slots.Store4(address + 32, 0);
		}
		if (id.x < CACHE_BUCKETS + 4) {
			counters.Store(id.x * 4, 0);
		}
	} else if (push.phase == PHASE_LOOKUP) {
		if (id.x < push.ray_count) {
			lookup(grid, id.x);
		}
	} else if (push.phase == PHASE_CAPTURE) {
		if (id.x < push.ray_count) {
			capture(grid, id.x);
		}
	} else if (push.phase == PHASE_SCAN) {
		if (index < CACHE_BUCKETS) {
			g_counts[index] = 0;
		}
		GroupMemoryBarrierWithGroupSync();
		uint b = id.x <= grid.mask ? cache_bucket(grid, cn_rw_buffer(grid.slots), id.x) : 0;
		if (b != 0) {
			InterlockedAdd(g_counts[b], 1);
		}
		GroupMemoryBarrierWithGroupSync();
		if (index < CACHE_BUCKETS && g_counts[index] != 0) {
			counters.InterlockedAdd(index * 4, g_counts[index]);
		}
	} else if (push.phase == PHASE_SELECT) {
		if (id.x != 0) {
			return;
		}
		// From new cells down through older to newer light, until the budget is reached (cache_threshold).
		uint taken = 0;
		uint threshold = 0;
		uint remainder = grid.budget;
		for (int b = int(CACHE_NEW); b >= 1; b--) {
			uint count = counters.Load(uint(b) * 4);
			if (taken + count >= grid.budget) {
				threshold = uint(b);
				remainder = grid.budget - taken;
				break;
			}
			taken += count;
		}
		for (uint k = 0; k < CACHE_BUCKETS; k++) {
			counters.Store(k * 4, 0);
		}
		counters.Store4(CACHE_THRESHOLD, uint4(threshold, remainder, 0, 0));
	} else if (push.phase == PHASE_EMIT) {
		if (id.x > grid.mask) {
			return;
		}
		uint b = cache_bucket(grid, cn_rw_buffer(grid.slots), id.x);
		uint threshold = counters.Load(CACHE_THRESHOLD);
		if (b == 0 || b < threshold) {
			return;
		}
		if (b == threshold) {
			uint n;
			counters.InterlockedAdd(CACHE_AT_THRESHOLD, 1, n);
			if (n >= counters.Load(CACHE_REMAINDER)) {
				return;
			}
		}
		uint i;
		counters.InterlockedAdd(CACHE_LISTED, 1, i);
		if (i < grid.budget) {
			cn_rw_buffer(grid.list).Store(i * 4, id.x);
		}
	} else if (push.phase == PHASE_BUILD) {
		if (id.x < push.ray_count) {
			build(grid, id.x);
		}
	} else if (push.phase == PHASE_STORE) {
		if (id.x < min(push.ray_count, min(counters.Load(CACHE_LISTED), grid.budget))) {
			store(grid, id.x);
		}
	}
}
