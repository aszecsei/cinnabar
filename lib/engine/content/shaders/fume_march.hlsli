// The fumes' march (see docs/rendering/fumes.md#the-march): its push constants, the step that adds a sample of a ray to
// the ray's current span, and the flush that takes a span through the air and the fog. The frame's constants are the
// camera's.
#ifndef FUME_MARCH_HLSLI
#define FUME_MARCH_HLSLI

// Matches Fume_March_Push in lib/engine/render/fumes.odin. It starts with Material_Push's shadow textures, which the
// light loop reads, and has the fog volume in fog and the aerial perspective volume in aerial, as air_and_fog_at reads
// them, and the global illumination's diffuse light in gi_diffuse. records and tiles are the view's, in the upload ring
// at their offsets, with tile_columns tiles a row. noise is the blue noise, 0 until it is resident, and noise_slice this
// frame's slice of it. The march adds to moments_zeroth and moments, and writes light, which the overdraw view has none of
// (0). step is the march's step in voxels of a volume, steps the most that a ray takes, and others is FUME_OTHERS_EACH_STEP
// or FUME_OTHERS_EACH_SPAN. first_rate is the rate that a wave's light starts at, half_under and quarter_under the largest
// transmittance of its lanes under which it drops to half and to quarter rate, and turn turns the places in the blocks.
// ambient is the read index plus 1 of the volumes' own ambient light, a Fume_Ambient for each record, and 0 without the
// ambient pass. accel is the ray scene, which only the traced march reads.
struct Fume_March_Push {
	uint shadow_atlas;
	uint shadow_mask;
	uint fog;
	uint aerial;
	uint gi_diffuse;
	uint depth;
	uint pool;
	uint records;
	uint records_offset;
	uint tiles;
	uint tiles_offset;
	uint tile_columns;
	uint noise;
	uint noise_slice;
	uint moments_zeroth;
	uint moments;
	// On 8 bytes, as Fume_March_Push asserts, so it does not cross a 16-byte register.
	uint2 size;
	uint light;
	float step;
	uint steps;
	uint others;
	uint first_rate;
	float half_under;
	float quarter_under;
	uint turn;
	uint ambient;
	uint accel;
	// Under keep_ids, the write indices plus 1 of the march's pick, its entity IDs and their device depths, and the
	// records' entity IDs' offset in the records' buffer, a uint for each record after the records. 0 without IDs.
	uint pick_ids;
	uint pick_depth;
	uint ids_offset;
};
#define MATERIAL_PUSH Fume_March_Push
// No shading model: the march needs only the light loop's lookups.
#define SHADING_NO_LIGHTING 1
#include "material_lighting.hlsli"
#include "fog_at.hlsli"
#include "moments.hlsli"
#include "fume_common.hlsli"

// Match Fume_Others in lib/engine/render/fumes.odin: whether a sample reads the other surfaces' transmittance at its
// own depth, or a span reads it once at its mean depth.
static const uint FUME_OTHERS_EACH_STEP = 0;
static const uint FUME_OTHERS_EACH_SPAN = 1;

// A lane does nothing more behind this much of the volumes' own transmittance.
static const float FUME_MIN_TRANSMITTANCE = 0.01;
// A ray reads the air and the fog once for each span of this many meters along it, at the span's mean depth.
static const float FUME_FOG_SPAN = 16;

// Match FUME_WAVE_VOLUMES and FUME_LIGHTS in lib/engine/render/fumes.odin: a wave marches at most this many volumes,
// and lights its samples with at most this many lights of the clusters that its rays cross, besides the directional
// lights.
static const uint FUME_WAVE_VOLUMES = 4;
static const uint FUME_LIGHTS = 16;
// The segments of a wave's ray: between each two of its volumes' sorted entries and exits.
static const uint FUME_SEGMENTS = 2 * FUME_WAVE_VOLUMES - 1;

// Match Fume_Rate in lib/engine/render/fumes.odin: how many of a wave's samples light themselves. At rate r, a round is
// 1 << 2r steps, and a block of (1 << r) x (1 << r) pixels shares one lit sample for each of its steps (see
// docs/rendering/fumes.md#the-shared-light).
static const uint FUME_RATE_FULL = 0;
static const uint FUME_RATE_HALF = 1;
static const uint FUME_RATE_QUARTER = 2;

// fume_rate_next is a wave's rate for its next round, from its rate and the largest transmittance of its lanes that still
// march, most: deeper under a threshold, never higher than rate, and at most deepest, the deepest rate whose blocks the
// wave holds whole. As fume_rate_next in lib/engine/render/fumes.odin has it.
uint fume_rate_next(uint rate, uint deepest, float most, float half_under, float quarter_under) {
	uint wanted = most < quarter_under ? FUME_RATE_QUARTER : (most < half_under ? FUME_RATE_HALF : FUME_RATE_FULL);
	return min(max(rate, wanted), deepest);
}

// fume_place is the step of a round that a pixel lights at rate: its place in its block, x fastest, turned by turn, so that
// each pixel lights each step in turn. local is the pixel in its 8 x 8 group, in which each block is whole. As fume_place
// in lib/engine/render/fumes.odin has it.
uint fume_place(uint2 local, uint rate, uint turn) {
	uint side = 1u << rate;
	uint2 in_block = local & (side - 1);
	return (in_block.x + side * in_block.y + turn) & (side * side - 1);
}

// fume_place_source is the pixel of local's block, in its group, that lights step k of a round at rate. As
// fume_place_source in lib/engine/render/fumes.odin has it.
uint2 fume_place_source(uint2 local, uint rate, uint turn, uint k) {
	uint side = 1u << rate;
	uint in_block = (k - turn) & (side * side - 1);
	return (local & ~(side - 1)) + uint2(in_block & (side - 1), in_block >> rate);
}

// Fume_Blend is the two steps of a round whose lit samples a step takes, and the second's weight.
struct Fume_Blend {
	uint a;
	uint b;
	float w;
};

// fume_blend is the light of step j of a round of count steps, for a lane whose samples are jitter of a step in: the
// round's lit samples, each taken as at the middle of its step, interpolated at the lane's own sample. So the lane's blue
// noise, which jitters its depth at full rate, blends the light as well, and the frames' temporal AA averages it. Before
// the first middle and past the last, it holds. Where the second has no weight, it is the first, so that a lit sample that
// counts for nothing cannot leave the step without light. As fume_blend in lib/engine/render/fumes.odin has it.
Fume_Blend fume_blend(uint j, float jitter, uint count) {
	float y = clamp(float(j) + jitter - 0.5, 0, float(count - 1));
	Fume_Blend b;
	b.a = min(uint(y), count - 1);
	b.w = y - float(b.a);
	b.b = b.w > 0 ? b.a + 1 : b.a;
	return b;
}

// Fume_Segments cut a wave's ray at its volumes' entries and exits: segment i is from bound i to bound i + 1, and inside
// the volumes of the bits of mask i. A segment whose mask is 0 is a gap, and one whose ends are equal has no length. The
// bounds are first and last, 4 each, and the masks 4 bits each of masks, since DXC puts an array or a vector that a
// variable indexes in memory, and fume_segment_bound and fume_segment_mask read them with no index. As Fume_Segments in
// lib/engine/render/fumes.odin has it.
struct Fume_Segments {
	float4 first;
	float4 last;
	uint masks;
};

float fume_segment_bound(Fume_Segments s, uint i) {
	float4 half_bounds = i < 4 ? s.first : s.last;
	uint j = i & 3;
	return j == 0 ? half_bounds.x : (j == 1 ? half_bounds.y : (j == 2 ? half_bounds.z : half_bounds.w));
}

uint fume_segment_mask(Fume_Segments s, uint i) {
	return (s.masks >> (4 * i)) & 0xf;
}

#define FUME_EXCHANGE(a, b) { float low = min(v[a], v[b]); v[b] = max(v[a], v[b]); v[a] = low; }

// fume_segments sorts the wave's 4 entries and 4 exits, which are the same in every lane, with Batcher's odd-even merge
// sort of 8, 19 exchanges, and gives each segment the volumes whose entry is at or before its start and whose exit is at
// or after its end. A volume that the wave does not march has an entry and an exit of FAR_AWAY, so its segments have no
// length. The masks come from the bounds and not from the sort's order, so ends that touch give the same masks in any
// order. Every index is a constant. As fume_segments in lib/engine/render/fumes.odin has it.
Fume_Segments fume_segments(float4 entries, float4 exits) {
	float v[8] = {entries.x, entries.y, entries.z, entries.w, exits.x, exits.y, exits.z, exits.w};
	FUME_EXCHANGE(0, 1) FUME_EXCHANGE(2, 3) FUME_EXCHANGE(4, 5) FUME_EXCHANGE(6, 7)
	FUME_EXCHANGE(0, 2) FUME_EXCHANGE(1, 3) FUME_EXCHANGE(4, 6) FUME_EXCHANGE(5, 7)
	FUME_EXCHANGE(1, 2) FUME_EXCHANGE(5, 6)
	FUME_EXCHANGE(0, 4) FUME_EXCHANGE(1, 5) FUME_EXCHANGE(2, 6) FUME_EXCHANGE(3, 7)
	FUME_EXCHANGE(2, 4) FUME_EXCHANGE(3, 5)
	FUME_EXCHANGE(1, 2) FUME_EXCHANGE(3, 4) FUME_EXCHANGE(5, 6)
	Fume_Segments s;
	s.first = float4(v[0], v[1], v[2], v[3]);
	s.last = float4(v[4], v[5], v[6], v[7]);
	s.masks = 0;
	bool4 marched = entries < exits;
	[unroll] for (uint j = 0; j < FUME_SEGMENTS; j++) {
		bool4 inside = and(and(marched, entries <= v[j]), exits >= v[j + 1]);
		uint mask = (inside.x ? 1u : 0u) | (inside.y ? 2u : 0u) | (inside.z ? 4u : 0u) | (inside.w ? 8u : 0u);
		s.masks |= (v[j] < v[j + 1] ? mask : 0u) << (4 * j);
	}
	return s;
}

#undef FUME_EXCHANGE

// fume_step_ratio is how much every step grows so that the segments take at most steps: their length in base steps is
// total, over count segments that are not gaps. Each segment rounds its count of steps up, by less than 1, so the ratio
// leaves one step for each. As fume_step_ratio in lib/engine/render/fumes.odin has it.
float fume_step_ratio(float total, uint count, uint steps) {
	return max(1, total / float(max(steps, count + 1) - count));
}

// fume_segment_steps is how many steps a segment of length length takes, at a base step of base grown by ratio: at least
// 1, and a whole number, so that its steps of length / n cover it exactly. As fume_segment_steps in
// lib/engine/render/fumes.odin has it.
uint fume_segment_steps(float length, float base, float ratio) {
	return max(1u, uint(ceil(length / (base * ratio))));
}

// Fume_March is what a lane's march has added up along its ray: the volumes' own transmittance up to here, which the
// march has in order and so is exact, their light and their coverage, each premultiplied by the transmittance in front
// of it, and their optical depth and its moments, which the march adds to the moments at its end. The span is what the
// steps since the last flush added: their light and coverage before the air and the fog, and the sum of their t weighted
// by their coverage. Matches Fume_March in lib/engine/render/fumes.odin.
struct Fume_March {
	float own;
	float3 light;
	float coverage;
	float b0;
	float4 moments;
	float3 span_light;
	float span_coverage;
	float span_t;
};

Fume_March fume_march_start() {
	Fume_March m;
	m.own = 1;
	m.light = 0;
	m.coverage = 0;
	m.b0 = 0;
	m.moments = 0;
	m.span_light = 0;
	m.span_coverage = 0;
	m.span_t = 0;
	return m;
}

// fume_march_step adds one step of a lane to its span, of optical depth tau, at warped depth z and at t along the ray:
// others is the transmittance of the other transparent surfaces and the sprites in front of it, from the moments that
// they wrote, or 1 when its span reads it, and light the step's light for each unit of its opacity. A step's opacity is
// 1 - e^-tau, so its light does not depend on its length (Hillaire 2015), and its weight is the transmittance before the
// step less the transmittance after it, times others: with others at 1, the weights add up to 1 - own. As
// fume_march_step in lib/engine/render/fumes.odin has it.
void fume_march_step(inout Fume_March m, float tau, float z, float t, float others, float3 light) {
	float through = exp(-tau);
	float weight = (1 - through) * m.own * others;
	m.span_light += weight * light;
	m.span_coverage += weight;
	m.span_t += weight * t;
	m.b0 += tau;
	m.moments += depth_moments(z, tau);
	m.own *= through;
}

// Fume_Pick is what a click on a lane's pixel picks (see docs/rendering/fumes.md#picking): the record whose volume took
// most of the extinction at the step where the march's coverage first reached TRANSPARENT_ID_CUTOFF, plus 1, 0 before
// then, and that step's t. Matches Fume_Pick in lib/engine/render/fumes.odin.
struct Fume_Pick {
	uint record;
	float t;
};

// fume_pick_step takes a step after fume_march_step added it: the step's record, its t, and the march's coverage so far,
// with its span's, which the flush adds without the fog. In a frame that reads the other surfaces once for each span,
// that is more than the coverage that the flush gives, so the march checks its coverage at its end too. As
// fume_pick_step in lib/engine/render/fumes.odin has it.
void fume_pick_step(inout Fume_Pick p, Fume_March m, uint record, float t) {
	if (p.record == 0 && m.coverage + m.span_coverage >= TRANSPARENT_ID_CUTOFF) {
		p.record = record + 1;
		p.t = t;
	}
}

// fume_dominant is which of a sample's four volumes has the most of its extinction, the first of those that tie, with no
// index into the vector.
uint fume_dominant(float4 sigmas) {
	float most = max(max(sigmas.x, sigmas.y), max(sigmas.z, sigmas.w));
	return sigmas.x == most ? 0 : (sigmas.y == most ? 1 : (sigmas.z == most ? 2 : 3));
}

// fume_march_flush adds a span to the march through the air and the fog in front of it, fog as air_and_fog_at gives it:
// they dim its light, and add their own light for each unit of its coverage, as they do for any transparent surface.
// Its coverage does not change, so the composite takes the scene behind the volume, which holds the fog behind it, by
// the coverage alone. others is the other surfaces' transmittance in front of the span, or 1 when its steps took it. As
// fume_march_flush in lib/engine/render/fumes.odin has it.
void fume_march_flush(inout Fume_March m, float4 fog, float others) {
	m.light += others * (m.span_light * fog.a + m.span_coverage * fog.rgb);
	m.coverage += others * m.span_coverage;
	m.span_light = 0;
	m.span_coverage = 0;
	m.span_t = 0;
}

#endif
