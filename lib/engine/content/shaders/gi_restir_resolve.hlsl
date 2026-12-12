// ReSTIR GI's resolve (see docs/rendering/global-illumination.md#restir-gi): each pixel takes its diffuse light from
// the reservoirs around it, each evaluated at the pixel's own surface, its light times the cosine toward its sample
// times its weight, over pi. With a tile of one pixel, that is the pixel's own reservoir. With larger tiles, the four
// nearest reservoirs blend by how near they are and how alike their normals are, and only those on the pixel's surface
// whose samples face it count, so a thin object in front of a wall takes none of the wall's light. A pixel that none
// matches, or whose reservoirs have no samples, takes the world probes' light around it. A reservoir has none where
// every ray and every neighbour's sample was lost, as behind a masked decal just off a wall, which the rays take as
// opaque. The reconnection to the pixel's surface leaves out the Jacobian there, which the tiles are too small for it
// to matter in. The specular light is the world probes' radiance along the reflection, or the sky's cubemap at the
// pixel's roughness; the traced reflections, where they run, are in front of it. Then both blend into their histories,
// found by the velocity, between the four pixels around the place, and a history whose depth is not where this frame's
// point was last frame starts over. The view model's pixels take the light around the camera.
//
// A pixel whose history is young, as where the camera's motion just brought it into view, would show one reservoir's
// sample, and so the light of the few rays that found a bright place, as sparks. It gathers the reservoirs of its
// surface on a disk around it instead, by the same tests, and the disk narrows as its history grows, so its light and
// its history start from the mean of many samples. A history whose surface the camera's motion stretched on the screen
// holds fewer frames for it (see restir_stretch), so it is young again.
//
// With a vendor's denoiser, the resolve also writes its inputs (see docs/rendering/global-illumination.md#denoising):
// this frame's diffuse light before the history, with the distance to its sample, the view depth, and the normal and
// roughness. It writes its history's light into the denoiser's output, which the denoiser overwrites where it
// denoises, so a pixel that it skips, as the sky and the view model's are, keeps the resolve's light.
#include "gi_restir.hlsli"

// A history counts while its depth is within this share of the pixel's.
static const float HISTORY_TOLERANCE = 0.05;

// A pixel whose history holds fewer frames than this gathers the reservoirs on a disk of YOUNG_TAPS taps around it, as
// many reservoirs in radius as YOUNG_RADIUS without a history, and less as its history grows. YOUNG_FRAMES is below
// every level's history_frames (GI_RESTIR_PARAMS), or no pixel would stop being young. Each tap counts by a Gaussian of
// its distance, half the radius wide, and only while its sample's solid angle at the pixel is within YOUNG_JACOBIAN
// times its own either way, as the resolve leaves out the Jacobian.
static const float YOUNG_FRAMES = 8;
static const float YOUNG_RADIUS = 8;
static const uint YOUNG_TAPS = 24;
static const float YOUNG_JACOBIAN = 2;
// The golden angle, which spreads a disk's taps evenly.
static const float GOLDEN_ANGLE = 2.39996323;

// The view depth that marks a pixel with nothing to denoise: past DENOISE_RANGE in lib/engine/render/gi_denoise.odin.
static const float NO_SURFACE_Z = 1e9;

// restir_hit_distance is the distance from a surface to a reservoir's sample, or the rays' reach for a sample at
// infinity.
float restir_hit_distance(Restir_Reservoir r, float3 p, float reach) {
	return r.infinite ? reach : length(r.position - p);
}

// write_denoise writes a pixel's inputs for the denoiser, when the frame has one.
void write_denoise(int2 pixel, float4 signal, float z, float4 guide, float4 output) {
	if (constants.denoise == 0) {
		return;
	}
	RWTexture2D<float4> out_signal = cn_rw_texture(constants.denoise_signal);
	RWTexture2D<float4> out_view_z = cn_rw_texture(constants.denoise_view_z);
	RWTexture2D<float4> out_guide = cn_rw_texture(constants.denoise_guide);
	RWTexture2D<float4> out_output = cn_rw_texture(constants.denoise_output);
	out_signal[pixel] = signal;
	out_view_z[pixel] = z;
	out_guide[pixel] = guide;
	out_output[pixel] = output;
}

// restir_contribution is a reservoir's diffuse light at a surface.
float3 restir_contribution(Restir_Reservoir r, float3 p, float3 normal) {
	if (r.M <= 0 || r.W <= 0) {
		return 0;
	}
	return r.light * saturate(dot(normal, restir_direction(r, p))) * r.W / RESTIR_PI;
}

// Resolve_Sum is the light that a pixel gathers from reservoirs, the distance to their samples, and their weights.
struct Resolve_Sum {
	float3 diffuse;
	float hit;
	float total;
};

// resolve_tap adds a reservoir's light at a pixel's surface to a sum, with a weight, when the reservoir is on the
// pixel's surface, within the plane's tolerance, and its sample faces the pixel. The weight takes how alike their
// normals are. A wide tap counts only while the reuse changes its sample's solid angle by at most YOUNG_JACOBIAN.
void resolve_tap(Restir_Grid g, int2 q, float3 position, float3 normal, float z, float w, bool wide, inout Resolve_Sum s) {
	float3 pq;
	float3 nq;
	float zq;
	if (!restir_surface(g, q, pq, nq, zq) || abs(dot(pq - position, normal)) > PLANE_TOLERANCE * z) {
		return;
	}
	w *= pow(saturate(dot(nq, normal)), 8);
	if (w <= 0) {
		return;
	}
	Restir_Reservoir r = restir_load(push.sample_in, push.light_in, push.normal_in, q);
	if (r.M <= 0 || (!r.infinite && dot(r.normal, position - r.position) <= 0)) {
		return;
	}
	if (wide) {
		float jacobian = restir_jacobian(position, pq, r);
		if (!(jacobian <= YOUNG_JACOBIAN && jacobian >= 1 / YOUNG_JACOBIAN)) {
			return;
		}
	}
	s.diffuse += restir_contribution(r, position, normal) * w;
	s.hit += restir_hit_distance(r, position, g.reach) * w;
	s.total += w;
}

[numthreads(8, 8, 1)]
void cs_main(uint3 id : SV_DispatchThreadID) {
	if (any(id.xy >= constants.size)) {
		return;
	}
	int2 pixel = int2(id.xy);
	RWTexture2D<float4> out_diffuse = cn_rw_texture(constants.out_diffuse);
	RWTexture2D<float4> out_specular = cn_rw_texture(constants.out_specular);
	float depth = cn_texture(constants.depth).Load(int3(pixel, 0)).r;
	if (depth <= 0) {
		out_diffuse[pixel] = 0;
		out_specular[pixel] = 0;
		write_denoise(pixel, 0, NO_SURFACE_Z, float4(0, 0, 1, 1), 0);
		return;
	}
	float3 normal = octahedral_normal(pixel);
	float3 position;
	float z;
	if (!surface_at(pixel, position, z)) {
		float3 reflected = reflect(from_camera(position), normal);
		float4 around = float4(surrounding_light(0, normal), 0);
		out_diffuse[pixel] = around;
		out_specular[pixel] = float4(beyond_specular(0, normal, reflected, gather_roughness(pixel)), 0);
		write_denoise(pixel, 0, NO_SURFACE_Z, float4(normal, 1), around);
		return;
	}
	Restir_Grid g = restir_grid();
	float3 reflected = reflect(from_camera(position), normal);

	// The history first, as how many frames it holds says how wide the pixel gathers.
	bool has_history = false;
	float4 history_diffuse = 0;
	float4 history_specular = 0;
	if (constants.valid != 0) {
		float2 uv = (float2(pixel) + 0.5) / float2(constants.size);
		float2 previous_uv = uv - cn_texture(constants.velocity).Load(int3(pixel, 0)).rg;
		float expected = previous_view_z(position);
		if (all(previous_uv == saturate(previous_uv))) {
			// Between the pixels, not the nearest one: a surface that moves less than half a pixel a frame would find its
			// light at its own pixel every frame, so the noise would stay on the screen while the surface slid under it.
			float2 at = previous_uv * float2(constants.size) - 0.5;
			int2 first = int2(floor(at));
			float2 between = at - float2(first);
			float sum = 0;
			[unroll] for (uint n = 0; n < 4; n++) {
				int2 offset = int2(n & 1, n >> 1);
				float2 w2 = lerp(1 - between, between, float2(offset));
				float w = w2.x * w2.y;
				int2 q = clamp(first + offset, 0, int2(constants.size) - 1);
				float4 tap = cn_texture(constants.history_diffuse).Load(int3(q, 0));
				if (w < 1e-3 || abs(tap.a - expected) > HISTORY_TOLERANCE * expected) {
					continue;
				}
				history_diffuse += tap * w;
				history_specular += cn_texture(constants.history_specular).Load(int3(q, 0)) * w;
				sum += w;
			}
			has_history = sum > 0;
			if (has_history) {
				history_diffuse /= sum;
				history_specular /= sum;
			}
		}
	}
	float held = has_history ? history_specular.a * restir_stretch(g, position, normal) : 0;

	float3 diffuse = 0;
	float hit = 0;
	float total = 0;
	// A reservoir's ray is from the pixel at its tile's rotation.
	float2 grid = float2(pixel - int2(g.rotation)) / float2(g.tile);
	if (held < YOUNG_FRAMES) {
		// A young history: the reservoirs on a disk around the pixel, the nearest first, then YOUNG_TAPS along the golden
		// angle, turned for each pixel.
		float radius = YOUNG_RADIUS * (1 - held / YOUNG_FRAMES);
		float spread = 2 * pow(max(radius * 0.5, 0.5), 2);
		float turn = float(lowbias32(uint(pixel.x) * 0x8da6b343u ^ uint(pixel.y) * 0xd8163841u) & 0xffffu) / 65536.0 * 2 * RESTIR_PI;
		Resolve_Sum s = (Resolve_Sum)0;
		for (uint t = 0; t <= YOUNG_TAPS; t++) {
			float2 offset = 0;
			if (t > 0) {
				float angle = turn + float(t) * GOLDEN_ANGLE;
				offset = radius * sqrt((float(t) - 0.5) / float(YOUNG_TAPS)) * float2(cos(angle), sin(angle));
			}
			resolve_tap(g, int2(round(grid + offset)), position, normal, z, exp(-dot(offset, offset) / spread), true, s);
		}
		total = s.total;
		diffuse = total > 1e-4 ? s.diffuse / total : 0;
		hit = total > 1e-4 ? s.hit / total : 0;
	} else if (all(g.tile == 1)) {
		Restir_Reservoir r = restir_load(push.sample_in, push.light_in, push.normal_in, pixel);
		diffuse = restir_contribution(r, position, normal);
		hit = restir_hit_distance(r, position, g.reach);
		total = r.M > 0 ? 1 : 0;
	} else {
		int2 base = int2(floor(grid));
		float2 f = grid - float2(base);
		Resolve_Sum s = (Resolve_Sum)0;
		[unroll] for (uint n = 0; n < 4; n++) {
			int2 offset = int2(n & 1, n >> 1);
			// A reservoir of the pixel's surface a whole tile away still counts a little, for a pixel whose nearer
			// reservoirs are another surface's.
			float2 w2 = lerp(1 - f, f, float2(offset));
			resolve_tap(g, base + offset, position, normal, z, max(w2.x * w2.y, 1e-3), false, s);
		}
		total = s.total;
		diffuse = total > 1e-4 ? s.diffuse / total : 0;
		hit = total > 1e-4 ? s.hit / total : 0;
	}
	if (total <= 1e-4) {
		diffuse = surrounding_light(position, normal);
		hit = g.reach;
	}
	float exposure = cn_buffer(push.exposure).Load<float>(0);
	diffuse = clamp_hit_light(diffuse, exposure, g.radiance_max);
	float3 specular = beyond_specular(position, normal, reflected, gather_roughness(pixel));

	float4 diffuse_result = float4(diffuse, z);
	float4 specular_result = float4(specular, 1);
	if (has_history) {
		float frames = min(held + 1, constants.max_frames);
		diffuse_result.rgb = lerp(history_diffuse.rgb, diffuse, 1 / frames);
		specular_result = float4(lerp(history_specular.rgb, specular, 1 / frames), frames);
	}
	out_diffuse[pixel] = diffuse_result;
	out_specular[pixel] = specular_result;
	write_denoise(pixel, float4(diffuse, hit), z, float4(normal, gather_roughness(pixel)), diffuse_result);
}
