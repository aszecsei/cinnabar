// The fumes' ambient light from the world probes (see docs/rendering/fumes.md#the-ambient-pass): a group for each record of
// the view, whose six threads look the probes up at the middle of the shown frame's box, along the six axes. The six are
// fitted to the linear form that ambient_light takes, which the march scatters with ambient_scattered. A lookup that no
// probe answers takes the frame's ambient light. The frame's constants are the camera's.

// Matches Fume_Ambient_Push in lib/engine/render/fumes.odin. It starts with Material_Push's shadow textures, so the light
// loop's lookups compile.
struct Fume_Ambient_Push {
	uint shadow_atlas;
	uint shadow_mask;
	uint records;
	uint records_offset;
	uint grid;
	uint grid_offset;
	uint output;
};
#define MATERIAL_PUSH Fume_Ambient_Push
#define SHADING_NO_LIGHTING 1
#include "material_lighting.hlsli"
#include "gi_probes.hlsli"
#include "fume_common.hlsli"

// The lookup of each thread: +x, -x, +y, -y, +z and -z.
groupshared float3 axis_light[6];

[numthreads(6, 1, 1)]
void cs_main(uint3 group : SV_GroupID, uint index : SV_GroupIndex) {
	Fume_Record r = load_fume_record(push.records, push.records_offset, group.x);
	float3 middle = fume_world_point(r, (r.grid_min + r.grid_max) * 0.5);
	float side = (index & 1) != 0 ? -1 : 1;
	float3 axis = select(uint3(0, 1, 2) == index / 2, side, 0);
	// The bias moves a surface's point off it, along its normal. The middle is on no surface, and along an axis the bias would
	// move it toward the walls around it, at a coarse level through them.
	Probe_Grid grid = load_probe_grid(push.grid, push.grid_offset);
	grid.bias = 0;
	float3 light;
	if (!sample_probes(grid, middle, axis, axis, false, light)) {
		light = ambient_light(frame.ambient, axis);
	}
	axis_light[index] = light;
	GroupMemoryBarrierWithGroupSync();
	if (index != 0) {
		return;
	}
	// The least squares fit of constant + x * d.x + y * d.y + z * d.z to the six, as fume_ambient_fit in
	// lib/engine/render/fumes.odin has it.
	Fume_Ambient fit;
	float3 sum = 0;
	[unroll] for (uint k = 0; k < 3; k++) {
		sum += axis_light[2 * k] + axis_light[2 * k + 1];
		fit.light[k + 1] = float4((axis_light[2 * k] - axis_light[2 * k + 1]) * 0.5, 0);
	}
	fit.light[0] = float4(sum / 6, 0);
	cn_rw_buffer(push.output).Store<Fume_Ambient>(group.x * sizeof(Fume_Ambient), fit);
}
