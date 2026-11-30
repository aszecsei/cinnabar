// The fumes' shadow march (see docs/rendering/fumes.md#shadows): a dispatch for each light view of the fumes that is
// due, and a thread for each texel of its slot of the atlas. A texel's ray goes from the light, or from a directional
// view's near side, through each caster of the view in turn, and adds up the casters' optical depth and its four power
// moments along the ray, which the light loop's lookup solves at any depth (see fume_shadow.hlsli). Moments add, so
// casters that overlap need no segments. The steps are fixed, with no noise, so a still shadow stays still.
#include "fume_common.hlsli"
#include "fume_shadow_view.hlsli"
#include "moments.hlsli"

// Matches Fume_Shadow_Push in lib/engine/render/fume_shadows.odin: the slot's first texel in the atlas, the pool, the
// view's casters' records and their count, the views' records and this view's index, the atlas's write indices, the
// slot's texels on a side, and the step, in voxels of each caster, with the most steps that a ray takes through one.
struct Fume_Shadow_Push {
	uint2 corner;
	uint pool;
	uint casters;
	uint casters_offset;
	uint caster_count;
	uint views;
	uint views_offset;
	uint view;
	uint zeroth;
	uint moments;
	uint size;
	float step;
	uint steps;
};
CN_PUSH_CONSTANTS(Fume_Shadow_Push, push);

// The largest value of a half float, which the zeroth moment is clamped to before it is rounded.
static const float HALF_MAX = 65504;

[numthreads(8, 8, 1)]
void cs_main(uint3 id : SV_DispatchThreadID) {
	if (any(id.xy >= push.size)) {
		return;
	}
	Fume_Shadow_View v = load_fume_shadow_view(push.views, push.views_offset, push.view);
	float2 q = float2(id.xy) / float(max(push.size, 2) - 1);
	float3 origin, direction;
	fume_shadow_ray(v, q, origin, direction);
	ByteAddressBuffer pool = cn_buffer(push.pool);
	float b0 = 0;
	float4 moments = 0;
	for (uint c = 0; c < push.caster_count; c++) {
		Fume_Record r = load_fume_record(push.casters, push.casters_offset, c);
		float3 o = fume_grid_point(r, origin);
		float3 d = fume_grid_direction(r, direction);
		float2 hit = fume_ray_box(r, o, d);
		float start = max(hit.x, 0);
		float end = min(hit.y, v.depth);
		if (!(start < end)) {
			continue;
		}
		float step = max(r.voxel * push.step, (end - start) / push.steps);
		uint count = (uint)ceil((end - start) / step);
		for (uint k = 0; k < count; k++) {
			float t0 = start + k * step;
			// The count can round one step past the end, whose span would be below 0.
			if (t0 >= end) {
				break;
			}
			float span = min(step, end - t0);
			float t = t0 + span * 0.5;
			float tau = fume_density(pool, r, o + d * t) * r.extinction * span;
			b0 += tau;
			moments += depth_moments(t / v.depth * 2 - 1, tau);
		}
	}
	// The lookup divides the moments by the zeroth, which the store rounds to a half float. So the march rounds it
	// itself, and scales the moments by the same ratio: the division then gives back the moments that it summed, also
	// after a bilinear filter.
	float clamped = min(b0, HALF_MAX);
	float stored = f16tof32(f32tof16(clamped));
	float4 scaled = b0 > 0 ? moments * (stored / b0) : 0;
	uint2 texel = push.corner + id.xy;
	cn_rw_texture(push.zeroth)[texel] = stored;
	cn_rw_texture(push.moments)[texel] = scaled;
}
