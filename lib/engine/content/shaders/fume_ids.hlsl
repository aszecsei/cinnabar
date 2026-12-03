// The fumes' entity IDs and depth, for the editor's picks and its outline (see docs/rendering/fumes.md#picking): a
// triangle over the view that writes the march's pick, where the march found one, into the IDs and the depth. The
// pipeline tests the depth and the view model's stencil, as the transparent surfaces' IDs do, so glass in front of the
// smoke keeps its ID and smoke in front of glass takes it.
#include "cinnabar.hlsli"

// Matches Fume_Ids_Push in lib/engine/render/fumes.odin: the read indices of the march's pick, its entity IDs and
// their device depths.
struct Push {
	uint ids;
	uint depth;
};
CN_PUSH_CONSTANTS(Push, push);

struct Varyings {
	float4 position : SV_Position;
};

struct Pick {
	uint id : SV_Target0;
	float depth : SV_Depth;
};

// Three vertices make one triangle that covers the view.
Varyings vs_main(uint vertex_id : SV_VertexID) {
	float2 uv = float2((vertex_id << 1) & 2, vertex_id & 2);
	Varyings o;
	o.position = float4(uv * float2(2, -2) + float2(-1, 1), 0, 1);
	return o;
}

// Where the march picked nothing, the pixel keeps what it holds.
Pick ps_main(Varyings i) {
	int3 pixel = int3(i.position.xy, 0);
	uint id = cn_uint_texture(push.ids).Load(pixel);
	if (id == 0) {
		discard;
	}
	Pick o;
	o.id = id;
	o.depth = cn_texture(push.depth).Load(pixel).r;
	return o;
}
