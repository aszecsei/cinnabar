// The fumes' march (see docs/rendering/fumes.md#the-march): its push constants, and the step that adds a sample of a
// ray to what the ray's march has added up. The frame's constants are the camera's.
#ifndef FUME_MARCH_HLSLI
#define FUME_MARCH_HLSLI

// Matches Fume_March_Push in lib/engine/render/fumes.odin. records and tiles are the view's, in the upload ring at their
// offsets, with tile_columns tiles a row. noise is the blue noise, 0 until it is resident, and noise_slice this frame's
// slice of it. The march adds to moments_zeroth and moments, and writes light, which the overdraw view has none of (0).
// step is the march's step in voxels of a volume, and steps the most that a ray takes.
struct Fume_March_Push {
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
	uint light;
	uint2 size;
	float step;
	uint steps;
};
#define MATERIAL_PUSH Fume_March_Push
#include "material_common.hlsli"
#include "moments.hlsli"
#include "blue_noise.hlsli"
#include "fume_common.hlsli"

// A lane does nothing more behind this much of the volumes' own transmittance.
static const float FUME_MIN_TRANSMITTANCE = 0.01;

// Fume_March is what a lane's march has added up along its ray: the volumes' own transmittance up to here, which the
// march has in order and so is exact, their light and their coverage, each premultiplied by the transmittance in front
// of it, and their optical depth and its moments, which the march adds to the moments at its end. Matches Fume_March in
// lib/engine/render/fumes.odin.
struct Fume_March {
	float own;
	float3 light;
	float coverage;
	float b0;
	float4 moments;
};

Fume_March fume_march_start() {
	Fume_March m;
	m.own = 1;
	m.light = 0;
	m.coverage = 0;
	m.b0 = 0;
	m.moments = 0;
	return m;
}

// fume_march_step adds one step of a lane, of optical depth tau, at warped depth z: others is the transmittance of the
// other transparent surfaces and the sprites in front of it, from the moments that they wrote, and light the step's
// light for each unit of its opacity. A step's opacity is 1 - e^-tau, so its light does not depend on its length
// (Hillaire 2015), and its weight is the transmittance before the step less the transmittance after it, times others:
// with others at 1, the weights add up to 1 - own. As fume_march_step in lib/engine/render/fumes.odin has it.
void fume_march_step(inout Fume_March m, float tau, float z, float others, float3 light) {
	float through = exp(-tau);
	float weight = (1 - through) * m.own * others;
	m.light += weight * light;
	m.coverage += weight;
	m.b0 += tau;
	m.moments += depth_moments(z, tau);
	m.own *= through;
}

#endif
