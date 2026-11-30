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
// or FUME_OTHERS_EACH_SPAN.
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
