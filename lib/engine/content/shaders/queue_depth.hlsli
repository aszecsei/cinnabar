// The compute queue's copy of the prepass's depth and stencil (see lib/engine/render/queue_depth.odin and
// docs/gpu/render-graph.md#render-graph).
#ifndef QUEUE_DEPTH_HLSLI
#define QUEUE_DEPTH_HLSLI

#include "cinnabar.hlsli"

// The read index of the stencil's copy carries this bit. Matches STENCIL_COPY in lib/engine/render/queue_depth.odin.
static const uint STENCIL_COPY = 0x80000000u;

// load_stencil is a pixel's stencil: from a depth's stencil plane (gpu.stencil_index), or with STENCIL_COPY from the
// R32_Uint copy that the compute queue's passes read.
uint load_stencil(uint stencil, int2 pixel) {
	if ((stencil & STENCIL_COPY) != 0) {
		return cn_uint_texture(stencil & ~STENCIL_COPY).Load(int3(pixel, 0));
	}
	return cn_stencil_texture(stencil).Load(int3(pixel, 0)).g;
}

#endif
