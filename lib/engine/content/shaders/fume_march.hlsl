// The fumes' march without ray tracing (see fume_march_pass.hlsli).
#include "fume_march_pass.hlsli"

[numthreads(8, 8, 1)]
void cs_main(uint3 id : SV_DispatchThreadID, uint3 group : SV_GroupID, uint3 local : SV_GroupThreadID, uint group_index : SV_GroupIndex) {
	fume_march(id, group, local, group_index);
}
