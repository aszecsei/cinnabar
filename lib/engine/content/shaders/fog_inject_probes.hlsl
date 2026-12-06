// The fog volume's injection in a frame with the world probes (see fog_inject.hlsli): the traced injection, whose
// froxels also take their indirect light from the probes. The probes need Ray_Query, as tracing does.
#define FOG_TRACE 1
#define FOG_PROBES 1
#include "fog_inject.hlsli"

[numthreads(4, 4, 4)]
void cs_main(uint3 id : SV_DispatchThreadID) {
	fog_inject(id);
}
