// The forward pass of every material (see docs/rendering/materials.md#materials). It draws after the prepass with an Equal depth
// test, so each pixel shades once. The cooker includes it after the shading model, the Params struct and the
// material's evaluate, with these defined:
//   MATERIAL_TWO_SIDED, MATERIAL_MASKED and MATERIAL_CUTOFF: the material's settings.
//   MATERIAL_TRANSPARENT: a transparent or additive material, which has no forward pass of its own; its passes shade
//   with forward_color (see material_transparent.hlsli).
//   SHADING_NO_LIGHTING: the shading model only emits.
//   SHADING_HAS_NORMAL: the shading model's Surface has a tangent-space normal, which the passes map to the world.
#ifndef MATERIAL_FORWARD_HLSLI
#define MATERIAL_FORWARD_HLSLI

#include "material_vertex.hlsli"
#include "material_mesh.hlsli"
#include "material_lighting.hlsli"
#include "fog_at.hlsli"
#include "material_reflections.hlsli"
#include "gi_probes.hlsli"
#include "decals.hlsli"

// The scene's HDR colors, pre-exposed, and the entity IDs that the editor picks from.
struct Targets {
	float4 color : SV_Target0;
	uint id : SV_Target1;
};

Varyings vs_forward(uint vertex_id : SV_VertexID, uint instance_id : SV_InstanceID) {
	return vertex_varyings(load_vertex(vertex_id, instance_id));
}

[outputtopology("triangle")]
[numthreads(MESHLET_THREADS, 1, 1)]
void ms_forward(
	uint thread : SV_GroupIndex,
	uint group : SV_GroupID,
	in payload Cluster_Payload clusters,
	out vertices Varyings vertices[MESHLET_MAX_VERTICES],
	out indices uint3 triangles[MESHLET_MAX_TRIANGLES]
) {
	Cluster c = LOAD_CLUSTER(clusters, group);
	SetMeshOutputCounts(c.vertex_count, c.triangle_count);
	for (uint v = thread; v < c.vertex_count; v += MESHLET_THREADS) {
		vertices[v] = vertex_varyings(cluster_vertex(c, v));
	}
	for (uint t = thread; t < c.triangle_count; t += MESHLET_THREADS) {
		triangles[t] = cluster_triangle(c, t);
	}
}

// capture_indirect is a reflection probe's capture's indirect light without the voxel cones (see
// docs/rendering/lighting-and-shadows.md#reflection-probes): the world probes' where they run, and otherwise the ambient
// light along the normal and the sky's cubemap along the reflection, which the face's own ambient occlusion scales. With
// the voxel cones, the face's gather gives its light as the camera's gather does, through frame.gi.
Indirect capture_indirect(float3 p, float3 normal, float3 reflected, float roughness) {
	Indirect indirect;
	indirect.diffuse = ambient_light(frame.ambient, normal);
	indirect.specular = frame_sky_specular(reflected, roughness);
	if (frame.world_probes != 0) {
		Probe_Grid grid = load_probe_grid(frame.world_probe_grid, frame.world_probe_grid_offset);
		float3 light;
		if (sample_probes(grid, p, normal, normal, false, light)) {
			indirect.diffuse = light;
		}
		if (sample_probes(grid, p, normal, reflected, true, light)) {
			indirect.specular = light;
		}
	}
	return indirect;
}

// The colors of the directional lights' cascades, and beyond the last.
static const float3 CASCADE_COLORS[5] = {float3(1, 0.3, 0.3), float3(0.3, 1, 0.3), float3(0.3, 0.5, 1), float3(1, 1, 0.3), float3(0.4, 0.4, 0.4)};

// Matches LIGHT_LAG_DEPTH_TOLERANCE in lib/engine/render/light_lag.odin.
static const float LIGHT_LAG_DEPTH_TOLERANCE = 0.1;
// The prepass clears the velocity to render.VELOCITY_NONE where it draws nothing; anything this large is that.
static const float VELOCITY_NONE = 1000;

// Light_Place is the texel where a pixel reads the global illumination's light and the reflections, and whether that
// texel's light is its surface's.
struct Light_Place {
	int2 texel;
	bool surface;
};

// pixel_place is a pixel's own texel, where a frame that reads this frame's light reads it.
Light_Place pixel_place(float2 pixel) {
	Light_Place place;
	place.texel = int2(pixel);
	place.surface = true;
	return place;
}

// light_place is where a pixel reads the global illumination's light and the reflections (see
// docs/rendering/global-illumination.md#last-frames-light). A frame that reads this frame's light reads it at the
// pixel. When it reads last frame's, the camera's view finds the pixel's surface there by the prepass's velocity: of
// the 2x2 texels around that place, the one whose depth last frame was nearest the surface's, which is the surface's
// within LIGHT_LAG_DEPTH_TOLERANCE of its view depth. Where none is, as where the surface was hidden last frame, the
// nearest is a surface beside it, whose light is near enough for the one frame until the surface's own. A place off the
// screen, as after a turn, has none of the surface's: its texels are the screen's edge, whose depth a floor or a wall
// that goes on past it can match. A transparent surface's velocity is the opaque surface's behind it, whose light the
// pixel has, so it takes the nearest texel. Where the prepass drew nothing, as behind a transparent surface over the
// sky, and in the other views, a pixel reads last frame's light at its own texel.
Light_Place light_place(float2 pixel, float3 position) {
	Light_Place place = pixel_place(pixel);
	if (push.previous_depth == 0 || frame.light_lag == 0) {
		return place;
	}
	float2 velocity = cn_texture(push.velocity).Load(int3(pixel, 0)).rg;
	if (velocity.x >= VELOCITY_NONE) {
		return place;
	}
	int2 size = int2(frame.screen_size);
	float2 previous = pixel - velocity * frame.screen_size;
#if MATERIAL_TRANSPARENT
	place.texel = clamp(int2(floor(previous)), 0, size - 1);
#else
	float4 clip = mul(frame.previous_view_projection, float4(position + frame.camera_offset.xyz - frame.previous_camera_offset.xyz, 1));
	float expected = clip_view_z(frame.projection, clip);
	int2 corner = int2(floor(previous - 0.5));
	float nearest = 1e30;
	[unroll]
	for (uint k = 0; k < 4; k++) {
		int2 texel = clamp(corner + int2(k & 1, k >> 1), 0, size - 1);
		float depth = cn_texture(push.previous_depth).Load(int3(texel, 0)).r;
		float error = depth > 0 ? abs(view_z(frame.projection, depth) - expected) : 1e30;
		if (error < nearest) {
			nearest = error;
			place.texel = texel;
		}
	}
	bool on_screen = all(previous >= 0) && all(previous < frame.screen_size);
	place.surface = on_screen && nearest <= LIGHT_LAG_DEPTH_TOLERANCE * expected;
#endif
	return place;
}

// pixel_diffuse is the diffuse light at a pixel with a normal n: the global illumination's at its place, or the ambient
// light.
float3 pixel_diffuse(Light_Place place, float3 n) {
	return frame.gi != 0 ? cn_texture(push.gi_diffuse).Load(int3(place.texel, 0)).rgb : ambient_light(frame.ambient, n);
}

// forward_color is a surface's shaded color: its emission, its lights' light and its indirect light, behind the air and
// the fog and pre-exposed, or a debug view's color as it is, without the exposure, the air or the fog. The air and the
// fog dim the color, and add the light that they scatter toward the camera times scatter: an additive surface adds
// none, since their light is already in front of what it adds to.
float3 forward_color(Varyings i, Material_Inputs inputs, Surface s, float scatter) {
	// The debug views (see docs/rendering/post-processing.md#debug-views). A dynamic branch on the frame's constant, so they need no
	// permutations.
	uint debug_view = frame.debug_view;
	if (debug_view == DEBUG_ALBEDO) {
#if SHADING_HAS_BASE_COLOR
		return s.base_color;
#else
		return shade_emission(s);
#endif
	}
	if (debug_view == DEBUG_EMISSION) {
		return shade_emission(s) * frame_exposure();
	}
	// Lit in grey where the light comes from a cluster, so the light count shows over the shapes.
	float lambert = 0.5 + 0.5 * saturate(dot(inputs.normal, normalize(float3(0.3, 1, 0.5))));
	if (debug_view == DEBUG_LIGHT_COMPLEXITY) {
		return heat(light_count(i.world, i.position) / 16.0) * lambert;
	}
	if (debug_view == DEBUG_SHADOW_CASCADES) {
		return CASCADE_COLORS[cascade_at(view_z(frame.projection, i.position.z))] * lambert;
	}
	if (debug_view == DEBUG_SHADOW_VIRTUAL) {
		return virtual_debug_color(i.world) * lambert;
	}
	if (debug_view == DEBUG_SHADOW_VIRTUAL_INVALIDATED) {
		return virtual_invalidated_debug_color(i.world) * lambert;
	}
	// Vertex pulling draws no meshlets, so its surfaces are all one color, at level 0.
	if (debug_view == DEBUG_MESHLETS) {
		return hash_color(i.cluster & ((1u << MESHLET_DEPTH_SHIFT) - 1)) * lambert;
	}
	if (debug_view == DEBUG_LOD_DEPTH) {
		return heat((i.cluster >> MESHLET_DEPTH_SHIFT) / 8.0) * lambert;
	}
	if (debug_view == DEBUG_REFLECTION_PROBES) {
		float weight;
		int strongest;
		float3 reflected = reflect(-inputs.view, inputs.normal);
		reflection_probe_specular(i.world, i.position, inputs.normal, reflected, 0, false, 0, weight, strongest);
		return (strongest < 0 ? float3(1, 0.1, 0.1) : hash_color(uint(strongest) + 1)) * lambert;
	}
#if SHADING_HAS_BASE_COLOR
	if (debug_view == DEBUG_LIGHTING_ONLY) {
		s.base_color = 0.5;
	}
#endif
	bool direct_only = debug_view == DEBUG_DIRECT_LIGHT;
	bool indirect_only = debug_view == DEBUG_INDIRECT_LIGHT;
	bool fog_only = debug_view == DEBUG_FOG;
	float3 color = debug_view == DEBUG_LIT ? shade_emission(s) : 0;
#if !SHADING_NO_LIGHTING
	Shading_Point p;
	p.position = i.world;
	p.view = inputs.view;
	p.normal = shading_normal(inputs, s);
	if (!indirect_only && !fog_only) {
		color += direct_light(s, p, inputs.normal, i.position);
	}
	// The global illumination's diffuse light, or without it the Environment's ambient light along the normal. The
	// specular light along the reflection is the reflection probes', where they count, over the sky's cubemap's at the
	// surface's roughness, or with the global illumination over its specular light, which keeps its dynamic occlusion on
	// rough surfaces, where the probes fade out. The ambient occlusion takes away from both: the diffuse light by its r,
	// the occluders that the global illumination's rays miss, and the specular light by its g, every occluder (see
	// docs/rendering/ambient-occlusion.md#what-the-rays-trace). The occlusion is the opaque surfaces', from the prepass,
	// so a transparent surface has none, and the global illumination's specular light is theirs too, so a transparent
	// surface reflects the probes and the sky along its own normal. The global illumination's diffuse light at a
	// transparent surface's pixel is the opaque surface's behind it, so where the world probes run, a transparent surface
	// takes theirs at its own point and normal instead (see docs/rendering/global-illumination.md#world-probes), and the
	// pixel's only where no probe answers.
	//
	// The probes' light is dimmed by the irradiance at the surface over their own, where the frame knows it (see
	// reflection_probe_scale): an opaque surface's is the global illumination's diffuse light at its pixel, and a
	// transparent surface's the world probes' at its own point, when they run. Without either, the probes' light is as
	// their cubes hold it.
#if MATERIAL_TRANSPARENT
	float2 occlusion = 1;
#else
	float2 occlusion = saturate(load_screen(push.ambient_occlusion, i.position.xy).rg);
#endif
	float3 reflected = reflect(-p.view, p.normal);
	float roughness = shading_roughness(s);
	// A transparent surface reads its place only for the global illumination's diffuse light, where no world probe
	// answers, and finds it only there, as finding it loads the velocity.
#if MATERIAL_TRANSPARENT
	Light_Place place = pixel_place(i.position.xy);
#else
	Light_Place place = light_place(i.position.xy, p.position);
#endif
	Indirect indirect;
	if (frame.capture != 0 && frame.gi == 0) {
		indirect = capture_indirect(p.position, p.normal, reflected, roughness);
	} else {
#if MATERIAL_TRANSPARENT
		bool gi_specular = false;
		float3 irradiance = 0;
		bool by_irradiance = false;
		if (frame.world_probes != 0) {
			by_irradiance = sample_probes(load_probe_grid(frame.world_probe_grid, frame.world_probe_grid_offset), p.position, p.normal, p.normal, false, irradiance);
		}
		// The pixel's light only where no probe answers, so a surface that the probes light does not load it.
		if (by_irradiance) {
			indirect.diffuse = irradiance;
		} else {
			if (frame.gi != 0) {
				place = light_place(i.position.xy, p.position);
			}
			indirect.diffuse = pixel_diffuse(place, p.normal);
		}
#else
		indirect.diffuse = pixel_diffuse(place, p.normal);
		bool gi_specular = frame.gi != 0;
		float3 irradiance = indirect.diffuse;
		bool by_irradiance = frame.gi != 0;
#endif
		float probe_weight;
		int strongest;
		float3 probes = reflection_probe_specular(p.position, i.position, p.normal, reflected, roughness, by_irradiance, irradiance, probe_weight, strongest);
		if (gi_specular) {
			float fade = 1 - smoothstep(frame.reflection_probe_rough_start, frame.reflection_probe_rough_end, roughness);
			indirect.specular = probes * fade + cn_texture(push.gi_specular).Load(int3(place.texel, 0)).rgb * (1 - probe_weight * fade);
		} else {
			indirect.specular = probes + frame_sky_specular(reflected, roughness) * (1 - probe_weight);
		}
	}
	indirect.diffuse *= occlusion.x;
	indirect.specular *= occlusion.y;
#if !MATERIAL_TRANSPARENT
	// The screen-space or traced reflections in front of the rest, by their weight. They are pre-exposed and filtered for the
	// roughness already, and a hit on the screen is occluded already, so the occlusion scales only what is below them.
	// Last frame's are pre-exposed by last frame's exposure, and are left out where their texel is not the surface's.
	if (frame.reflections != 0 && place.surface) {
		float4 screen = load_screen(push.reflections, place.texel);
		float exposure = push.previous_depth != 0 ? cn_buffer(frame.exposure).Load<float2>(0).y : frame_exposure();
		indirect.specular = lerp(indirect.specular, screen.rgb / max(exposure, 1e-10), saturate(screen.a));
	}
#endif
	if (!direct_only && !fog_only) {
		color += shade_indirect(s, p, indirect);
	}
#endif
	if (frame.fog != 0 || frame.aerial != 0) {
		float4 fog = air_and_fog_at(i.world);
		color = color * fog.a + fog.rgb * scatter;
	}
	return color * frame_exposure();
}

#if !MATERIAL_TRANSPARENT
// count_quad counts the pixel shader's 2x2 quad and its lanes that cover a pixel, when the frame measures them (see
// docs/rendering/lighting-and-shadows.md#quad-overdraw): one lane of each quad adds 1 to the quad's count, for the
// Quad_Overdraw view, and each wave adds its quads and pixels to the stats. The wave's operations leave helper lanes
// out, but the quad's reads take them, so the quad's lanes that cover a pixel are found with quad reads.
void count_quad(float4 position) {
	if (push.quad_counts == 0) {
		return;
	}
	uint2 pixel = uint2(position.xy);
	uint lane = (pixel.x & 1) | (pixel.y & 1) << 1;
	uint bit = IsHelperLane() ? 0 : 1u << lane;
	uint live = bit | QuadReadAcrossX(bit) | QuadReadAcrossY(bit) | QuadReadAcrossDiagonal(bit);
	// The quad's first lane that covers a pixel counts it.
	bool leader = bit != 0 && (live & (bit - 1)) == 0;
	if (leader) {
		RWTexture2D<uint> counts = ResourceDescriptorHeap[push.quad_counts - 1];
		InterlockedAdd(counts[pixel / 2], 1);
	}
	if (push.shading_stats != 0) {
		uint quads = WaveActiveCountBits(leader);
		uint pixels = WaveActiveCountBits(bit != 0);
		if (WaveIsFirstLane()) {
			RWByteAddressBuffer stats = cn_rw_buffer(push.shading_stats - 1);
			stats.InterlockedAdd(SHADING_STATS_FORWARD_QUADS, quads);
			stats.InterlockedAdd(SHADING_STATS_FORWARD_PIXELS, pixels);
		}
	}
}

// The prepass's depth decides what shows, and the pass writes none, so its depth test can come first although it
// writes the measurements: only the pixels that it shades count.
[earlydepthstencil]
Targets ps_forward(Varyings i, bool front : SV_IsFrontFace) {
	count_quad(i.position);
	cn_feedback_begin(i.position);
	Material_Inputs inputs = material_inputs(i, front);
	Surface s = evaluate(inputs);
#if MATERIAL_MASKED
	clip(shade_opacity(s) - MATERIAL_CUTOFF);
#endif
	apply_decals(i, inputs, s);
	Targets o;
	o.color = float4(forward_color(i, inputs, s, 1), 1);
	o.id = i.id;
	return o;
}
#endif

#endif
