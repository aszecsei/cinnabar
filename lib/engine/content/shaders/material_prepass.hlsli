// The prepass of every material (see docs/rendering/lighting-and-shadows.md#prepass): depth, the surface's normal, the velocity
// and the roughness. The pixel shader evaluates only what the normal, the roughness and the opacity mask need; DXC
// drops the rest of evaluate.
#ifndef MATERIAL_PREPASS_HLSLI
#define MATERIAL_PREPASS_HLSLI

#include "material_vertex.hlsli"
#include "material_mesh.hlsli"

struct Prepass_Varyings {
	Varyings v;
	float4 current : CLIP0;
	float4 previous : CLIP1;
};

// The normal in the world, folded into the octahedron, and the velocity: how far the surface moved on the screen since
// last frame, in UV, without the camera's jitter. The pass clears it to render.VELOCITY_NONE where it draws nothing.
// The roughness is shading_roughness, which the target's UNORM format clamps to [0, 1]; the pass clears it to
// render.ROUGHNESS_NONE. Its g marks a surface that the ray scene does not have, for the ambient occlusion (see
// draw_untraced); the pass clears it to 0.
struct Prepass_Targets {
	float2 normal : SV_Target0;
	float2 velocity : SV_Target1;
	float2 roughness : SV_Target2;
};

Prepass_Varyings prepass_varyings(Material_Vertex v) {
	Prepass_Varyings o;
	o.v = vertex_varyings(v);
	o.current = o.v.position;
	o.previous = mul(frame.previous_view_projection, float4(v.previous, 1));
	return o;
}

Prepass_Varyings vs_prepass(uint vertex_id : SV_VertexID, uint instance_id : SV_InstanceID) {
	return prepass_varyings(load_vertex(vertex_id, instance_id));
}

[outputtopology("triangle")]
[numthreads(MESHLET_THREADS, 1, 1)]
void ms_prepass(
	uint thread : SV_GroupIndex,
	uint group : SV_GroupID,
	in payload Cluster_Payload clusters,
	out vertices Prepass_Varyings vertices[MESHLET_MAX_VERTICES],
	out indices uint3 triangles[MESHLET_MAX_TRIANGLES]
) {
	Cluster c = LOAD_CLUSTER(clusters, group);
	SetMeshOutputCounts(c.vertex_count, c.triangle_count);
	for (uint v = thread; v < c.vertex_count; v += MESHLET_THREADS) {
		vertices[v] = prepass_varyings(cluster_vertex(c, v));
	}
	for (uint t = thread; t < c.triangle_count; t += MESHLET_THREADS) {
		triangles[t] = cluster_triangle(c, t);
	}
}

Prepass_Targets ps_prepass(Prepass_Varyings i, bool front : SV_IsFrontFace) {
	Material_Inputs inputs = material_inputs(i.v, front);
	Surface s = evaluate(inputs);
#if MATERIAL_MASKED
	clip(shade_opacity(s) - MATERIAL_CUTOFF);
#endif
	Prepass_Targets o;
	o.normal = octahedral_encode(shading_normal(inputs, s));
	float2 current = i.current.xy / i.current.w - frame.jitter;
	float2 previous = i.previous.xy / i.previous.w;
	o.velocity = (current - previous) * float2(0.5, -0.5);
	o.roughness = float2(shading_roughness(s), (i.v.marks & MARKS_UNTRACED));
	return o;
}

#endif
