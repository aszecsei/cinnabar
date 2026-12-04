// The reflection probes' lookup in the forward pass (see docs/rendering/lighting-and-shadows.md#reflection-probes): the
// probes of a point's light cluster, highest priority first, each weighted by its influence box's fade, until their
// weights reach 1. Each samples its prefiltered cube along the reflection, turned toward where the reflection meets its
// projection box when it has one, at the mip of the surface's roughness. Where the caller knows the irradiance at the
// point, each probe's light is scaled down by that irradiance over its cube's own along the normal, so a probe in sun
// does not light a surface in shade.
#ifndef MATERIAL_REFLECTIONS_HLSLI
#define MATERIAL_REFLECTIONS_HLSLI

#include "material_lighting.hlsli"

// Match REFLECTION_PROBE_CLUSTER_STRIDE and MAX_CLUSTER_PROBES in lib/engine/render/reflection_probes.odin: a cluster's
// list is its count, then its probes' indices.
static const uint REFLECTION_PROBE_CLUSTER_STRIDE = 32;
static const uint MAX_CLUSTER_PROBES = 7;
// Match REFLECTION_PROBE_IRRADIANCE_STRIDE: a cube's irradiance is the ambient light's four float4s, with 1 in the
// first's w once its capture has summed it.
static const uint REFLECTION_PROBE_IRRADIANCE_STRIDE = 64;
// The most that a probe's light is scaled by: it is only ever dimmed. The irradiance at an opaque point is the global
// illumination's, which reads the lit screen, so a probe's light scaled up would raise the irradiance that scales it:
// in the reference room, with the cube's irradiance taken in its linear form, a cap of 2 raised the end wall, which
// takes no probe's light, by 0.31 stops and a cap of 4 by 0.9 (see
// docs/rendering/lighting-and-shadows.md#reflection-probes).
static const float REFLECTION_PROBE_MAX_SCALE = 1;
static const float3 REFLECTION_PROBE_LUMINANCE = float3(0.2126, 0.7152, 0.0722);

// Matches Reflection_Probe_Record in lib/engine/render/reflection_probes.odin: the probe's position relative to the
// camera and its cube in the array, its axes in the world, which turn a point relative to it into its own space, its
// influence box's half size and its fade's distance, and its projection box's half size, 0 without box projection, and
// its intensity.
struct Reflection_Probe_Record {
	float3 center;
	uint cube;
	float4 axes[3];
	float3 extent;
	float blend;
	float3 projection;
	float intensity;
};

Reflection_Probe_Record load_reflection_probe(uint index) {
	return cn_buffer(frame.reflection_probes).Load<Reflection_Probe_Record>(frame.reflection_probes_offset + index * sizeof(Reflection_Probe_Record));
}

// reflection_probe_fade is how much a probe counts at a point in its own space: 1 deep inside its box, falling to 0 at
// its faces over its blend distance.
float reflection_probe_fade(Reflection_Probe_Record probe, float3 local) {
	float3 inside = (probe.extent - abs(local)) / max(probe.blend, 1e-4);
	return saturate(min(inside.x, min(inside.y, inside.z)));
}

// reflection_probe_direction is the direction to sample a probe's cube along for a reflection from a point, both in the
// probe's space: with a projection box, from the probe toward where the reflection leaves the box, so that what the
// probe saw at the box's faces lines up with the point's view of them.
float3 reflection_probe_direction(Reflection_Probe_Record probe, float3 local, float3 d) {
	if (all(probe.projection <= 0)) {
		return d;
	}
	float3 safe = select(abs(d) < 1e-6, 1e-6, d);
	float3 far = (sign(safe) * probe.projection - local) / safe;
	float t = max(min(far.x, min(far.y, far.z)), 0);
	return local + d * t;
}

// reflection_probe_cube_luminance is the luminance of a cube's irradiance along a normal, from its constant c and
// gradient G: Hazel's non-linear reconstruction (Geomerics, 2015), c * (a + (1 - a) * (p + 1) * q^p), with r =
// |G|/(2c), which is at most 1, a = (1 - r) / (1 + r), p = 1 + 2r and q = (1 + dot(n, G/|G|)) / 2. Its mean over the
// normals is c and, for a small gradient, its first moment G / 3, as for the linear form c + dot(G, n). Where one light
// outshines the rest of the cube, the linear form falls to 0 for the normals more than 120 degrees from it, whatever
// else the cube holds, which would scale the probe's light by its cap there. This stays above 0, near the rest of the
// cube's light.
float reflection_probe_cube_luminance(float4 own[4], float3 normal) {
	float c = dot(own[0].rgb, REFLECTION_PROBE_LUMINANCE);
	float3 g = float3(dot(own[1].rgb, REFLECTION_PROBE_LUMINANCE), dot(own[2].rgb, REFLECTION_PROBE_LUMINANCE), dot(own[3].rgb, REFLECTION_PROBE_LUMINANCE));
	float length_g = length(g);
	if (c <= 0 || length_g <= 1e-6 * c) {
		return max(c, 0);
	}
	float r = saturate(length_g / (2 * c));
	float a = (1 - r) / (1 + r);
	float p = 1 + 2 * r;
	float q = saturate(0.5 + 0.5 * dot(g / length_g, normal));
	return c * (a + (1 - a) * (p + 1) * pow(q, p));
}

// reflection_probe_scale is what a probe's light is scaled by at a point whose irradiance along its normal is known:
// that irradiance's luminance over the luminance of the probe's cube's irradiance along the same normal, from 0 to
// REFLECTION_PROBE_MAX_SCALE. A cube whose capture has not summed its irradiance is not scaled.
float reflection_probe_scale(uint cube, float3 normal, float3 irradiance) {
	if (frame.reflection_probe_irradiance == 0) {
		return 1;
	}
	ByteAddressBuffer sums = cn_buffer(frame.reflection_probe_irradiance - 1);
	uint at = cube * REFLECTION_PROBE_IRRADIANCE_STRIDE;
	float4 own[4] = {asfloat(sums.Load4(at)), asfloat(sums.Load4(at + 16)), asfloat(sums.Load4(at + 32)), asfloat(sums.Load4(at + 48))};
	if (own[0].w <= 0) {
		return 1;
	}
	float probe = reflection_probe_cube_luminance(own, normal);
	float point_light = dot(irradiance, REFLECTION_PROBE_LUMINANCE);
	return clamp(point_light / max(probe, 1e-6), 0, REFLECTION_PROBE_MAX_SCALE);
}

// reflection_probe_specular is the probes' light along a reflection at a point relative to the camera, and how much of
// the point they cover, from 0 to 1. strongest is the cube of the probe that counts the most, which stays the probe's
// while it keeps its slot, or -1 where none counts. With by_irradiance, each probe's light is scaled by irradiance, the
// point's along its normal, over its own (see reflection_probe_scale).
float3 reflection_probe_specular(float3 p, float4 position, float3 normal, float3 reflected, float roughness, bool by_irradiance, float3 irradiance, out float weight, out int strongest) {
	weight = 0;
	strongest = -1;
	if (frame.reflection_probe_count == 0 || frame.reflection_probe_clusters == 0) {
		return 0;
	}
	ByteAddressBuffer clusters = cn_buffer(frame.reflection_probe_clusters);
	uint at = cluster_of(p, position) * REFLECTION_PROBE_CLUSTER_STRIDE;
	uint count = min(clusters.Load(at), MAX_CLUSTER_PROBES);
	TextureCubeArray<float4> cubes = cn_texture_cube_array(frame.reflection_probe_cubes);
	SamplerState s = cn_sampler(frame.sky_cube_sampler);
	float lod = saturate(roughness) * max(frame.reflection_probe_mips - 1, 0);
	float3 light = 0;
	float best = 0;
	for (uint j = 0; j < count && weight < 0.999; j++) {
		uint index = clusters.Load(at + 4 + j * 4);
		Reflection_Probe_Record probe = load_reflection_probe(index);
		float3 offset = p - probe.center;
		float3 local = float3(dot(probe.axes[0].xyz, offset), dot(probe.axes[1].xyz, offset), dot(probe.axes[2].xyz, offset));
		float fade = reflection_probe_fade(probe, local);
		if (fade <= 0) {
			continue;
		}
		float w = fade * (1 - weight);
		float3 d = float3(dot(probe.axes[0].xyz, reflected), dot(probe.axes[1].xyz, reflected), dot(probe.axes[2].xyz, reflected));
		float3 local_d = reflection_probe_direction(probe, local, d);
		// The cube faces the world's axes, as the capture drew it, so the direction goes back to the world.
		float3 world_d = probe.axes[0].xyz * local_d.x + probe.axes[1].xyz * local_d.y + probe.axes[2].xyz * local_d.z;
		float scale = by_irradiance ? reflection_probe_scale(probe.cube, normal, irradiance) : 1;
		light += cubes.SampleLevel(s, float4(world_d, probe.cube), lod).rgb * (probe.intensity * w * scale);
		if (w > best) {
			best = w;
			strongest = int(probe.cube);
		}
		weight += w;
	}
	return light;
}

#endif
