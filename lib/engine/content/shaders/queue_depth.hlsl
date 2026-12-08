// The prepass's depth and stencil, copied on the graphics queue for the compute queue's passes, so the world pass can
// write the depth beside them (see lib/engine/render/queue_depth.odin and docs/gpu/render-graph.md#render-graph): the
// depth into an R32_Float texture, and the stencil into an R32_Uint one.
#include "cinnabar.hlsli"

// Matches Queue_Depth_Push in lib/engine/render/queue_depth.odin.
struct Queue_Depth_Push {
	uint depth;
	uint stencil;
	uint out_depth;
	uint out_stencil;
	uint2 size;
};

CN_PUSH_CONSTANTS(Queue_Depth_Push, push);

[numthreads(8, 8, 1)]
void cs_main(uint3 id : SV_DispatchThreadID) {
	if (any(id.xy >= push.size)) {
		return;
	}
	int3 at = int3(id.xy, 0);
	cn_rw_texture(push.out_depth)[id.xy] = cn_texture(push.depth).Load(at).r;
	cn_rw_uint_texture(push.out_stencil)[id.xy] = cn_stencil_texture(push.stencil).Load(at).g;
}
