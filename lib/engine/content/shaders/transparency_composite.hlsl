// The composite of moment-based transparency (see docs/rendering/transparency.md#transparency): the scene behind the transparent
// surfaces is dimmed by all of them, e^-b0, and their light, which the transparent pass added up premultiplied by its
// opacity, is normalized by the opacity that it added up and fills the rest. The fumes' march adds its light and
// coverage to that sum, and its optical depth to b0 (see docs/rendering/fumes.md#the-composite). The colors are
// pre-exposed already.
#include "cinnabar.hlsli"
#include "moments.hlsli"

// Matches Composite_Push in lib/engine/render/transparency.odin. fume_light is 0 without fumes.
struct Push {
	uint moments_zeroth;
	uint accumulated;
	uint scene;
	uint fume_light;
	uint2 size;
};
CN_PUSH_CONSTANTS(Push, push);

[numthreads(8, 8, 1)]
void cs_main(uint3 id : SV_DispatchThreadID) {
	if (any(id.xy >= push.size)) {
		return;
	}
	int3 pixel = int3(id.xy, 0);
	float b0 = cn_texture(push.moments_zeroth).Load(pixel).r;
	if (b0 < MOMENT_MIN_DEPTH) {
		return;
	}
	float4 sum = cn_texture(push.accumulated).Load(pixel);
	if (push.fume_light != 0) {
		sum += cn_texture(push.fume_light).Load(pixel);
	}
	float transmittance = exp(-b0);
	float3 color = sum.a > 1e-6 ? sum.rgb / sum.a : 0;
	RWTexture2D<float4> scene = cn_rw_texture(push.scene);
	scene[id.xy] = float4(scene[id.xy].rgb * transmittance + color * (1 - transmittance), 1);
}
