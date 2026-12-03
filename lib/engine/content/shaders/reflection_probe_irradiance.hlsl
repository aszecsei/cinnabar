// A reflection probe's irradiance (see docs/rendering/lighting-and-shadows.md#reflection-probes): the light that its cube
// gives a surface around each normal, as the ambient light holds it (see ambient.hlsli). It is the average light over the
// sphere, and twice the average of the light times its direction, from every texel of one small mip of the source cube,
// each weighted by the solid angle that it covers. One group sums it, and writes it at the place of the cube of the array
// that the capture prefilters into, with 1 in the constant's w, so the lookup knows that the place was written.
#include "cinnabar.hlsli"
#include "sky_directions.hlsli"

// Matches Reflection_Probe_Irradiance_Push in lib/engine/render/reflection_probes.odin: the source cube, its mip that is
// summed and that mip's size, the irradiance buffer's write index, the cube whose place is written, and the sampler.
struct Reflection_Probe_Irradiance_Push {
	uint source;
	uint mip;
	uint size;
	uint output;
	uint cube;
	uint sampler_index;
};
CN_PUSH_CONSTANTS(Reflection_Probe_Irradiance_Push, push);

#define THREADS 256

groupshared float4 sums[THREADS][4];

[numthreads(THREADS, 1, 1)]
void cs_main(uint thread : SV_GroupIndex) {
	TextureCube<float4> source = cn_texture_cube(push.source);
	SamplerState s = cn_sampler(push.sampler_index);
	uint face_texels = push.size * push.size;
	float4 own[4] = {float4(0, 0, 0, 0), float4(0, 0, 0, 0), float4(0, 0, 0, 0), float4(0, 0, 0, 0)};
	for (uint i = thread; i < 6 * face_texels; i += THREADS) {
		uint in_face = i % face_texels;
		float2 p = (float2(in_face % push.size, in_face / push.size) + 0.5) / float(push.size) * 2 - 1;
		float3 d = cube_direction(i / face_texels, p);
		float weight = cube_texel_weight(d);
		// A TextureCube has no Load, so this reads the texel's middle, where the filter gives the texel itself.
		float3 light = source.SampleLevel(s, d, push.mip).rgb * weight;
		d = normalize(d);
		own[0] += float4(light, weight);
		own[1].rgb += light * d.x;
		own[2].rgb += light * d.y;
		own[3].rgb += light * d.z;
	}
	for (uint k = 0; k < 4; k++) {
		sums[thread][k] = own[k];
	}
	GroupMemoryBarrierWithGroupSync();
	for (uint stride = THREADS / 2; stride > 0; stride /= 2) {
		if (thread < stride) {
			for (uint k = 0; k < 4; k++) {
				sums[thread][k] += sums[thread + stride][k];
			}
		}
		GroupMemoryBarrierWithGroupSync();
	}
	if (thread != 0) {
		return;
	}
	float total = max(sums[0][0].w, 1e-12);
	RWByteAddressBuffer output = cn_rw_buffer(push.output);
	uint at = push.cube * 64;
	output.Store4(at, asuint(float4(sums[0][0].rgb / total, 1)));
	output.Store4(at + 16, asuint(float4(2 * sums[0][1].rgb / total, 0)));
	output.Store4(at + 32, asuint(float4(2 * sums[0][2].rgb / total, 0)));
	output.Store4(at + 48, asuint(float4(2 * sums[0][3].rgb / total, 0)));
}
