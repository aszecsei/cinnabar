// The decals (see docs/rendering/decals.md#decals): boxes that project a decal material onto the opaque
// surfaces inside them, before the light shades the surface. The cluster pass wrote a bit for each decal that reaches a
// cluster, in the order that the decals draw in; the forward pass loops over the bits of its pixel's cluster, and edits
// the Surface that evaluate returned, so every light, the probes and the indirect light see the painted surface. The
// prepass's normal, the ambient occlusion and the global illumination's rays see the surface without them.
#ifndef DECALS_HLSLI
#define DECALS_HLSLI

// Matches Decal_Record in lib/engine/render/decals.odin: a decal's box relative to the camera, with its axes and their
// half sizes in w, and its material's block in the material table. The decal projects along its +z, so a surface that
// faces -z takes it fully. The angle fade is saturate(cos * angle_scale + angle_bias) for the cosine between the surface
// and the decal, and the depth fade is over depth_fade of the half depth at each face.
struct Decal_Record {
	float3 center;
	uint material;
	float4 axes[3];
	float opacity;
	uint layers;
	float angle_scale;
	float angle_bias;
	float depth_fade;
	float3 padding;
};

// Matches Decal_Params in lib/engine/asset/format/material.odin: a decal material's block.
struct Decal_Params {
	float4 tint;
	Cn_Texture base_color;
	Cn_Texture normal;
	Cn_Texture surface;
	Cn_Texture emissive;
	float3 emission;
	float roughness;
	float metallic;
	float normal_strength;
	float color_weight;
	float surface_weight;
};

// decal_sample samples a decal material's texture. The loop has no derivatives of its own, so the sample takes the
// ones that the decal's projection gives, and the texture's index differs from one pixel of a wave to another.
float4 decal_sample(Cn_Texture t, float2 uv, float2 uv_dx, float2 uv_dy) {
	Texture2D<float4> texture = cn_texture(NonUniformResourceIndex(t.index));
	return texture.SampleGrad(cn_sampler(NonUniformResourceIndex(t.sampler)), uv, uv_dx, uv_dy);
}

// apply_decals paints the decals that reach a pixel onto its surface, in their order, each over the ones before it.
void apply_decals(Varyings v, Material_Inputs inputs, inout Surface s) {
	if (frame.decal_count == 0 || frame.decal_masks == 0) {
		return;
	}
	uint layers = (v.marks >> MARKS_LAYERS_SHIFT) & 0xff;
	if (layers == 0) {
		return;
	}
	// Before any branch, since the derivatives need every lane of the quad.
	float3 dx = ddx(v.world);
	float3 dy = ddy(v.world);
	uint words = (frame.decal_count + 31) / 32;
	uint at = cluster_of(v.world, v.position) * words * 4;
	ByteAddressBuffer masks = cn_buffer(frame.decal_masks);
#if SHADING_HAS_NORMAL
	float3 n = shading_normal(inputs, s);
	bool bent = false;
#endif
	for (uint w = 0; w < words; w++) {
		uint bits = masks.Load(at + w * 4);
		while (bits != 0) {
			uint b = firstbitlow(bits);
			bits &= bits - 1;
			Decal_Record d = cn_buffer(frame.decals).Load<Decal_Record>(frame.decals_offset + (w * 32 + b) * sizeof(Decal_Record));
			if ((d.layers & layers) == 0) {
				continue;
			}
			float3 p = v.world - d.center;
			float3 q = float3(dot(p, d.axes[0].xyz) / d.axes[0].w, dot(p, d.axes[1].xyz) / d.axes[1].w, dot(p, d.axes[2].xyz) / d.axes[2].w);
			if (any(abs(q) > 1)) {
				continue;
			}
			float a = d.opacity
				* saturate(dot(inputs.normal, -d.axes[2].xyz) * d.angle_scale + d.angle_bias)
				* saturate((1 - abs(q.z)) / max(d.depth_fade, 1e-3));
			if (a <= 0) {
				continue;
			}
			Decal_Params m = cn_buffer(frame.materials).Load<Decal_Params>(frame.materials_offset + d.material);
			// The projection's coordinates on the surface, and their derivatives along the screen.
			float2 uv = q.xy * float2(0.5, -0.5) + 0.5;
			float2 uv_dx = float2(dot(dx, d.axes[0].xyz) / d.axes[0].w, dot(dx, d.axes[1].xyz) / d.axes[1].w) * float2(0.5, -0.5);
			float2 uv_dy = float2(dot(dy, d.axes[0].xyz) / d.axes[0].w, dot(dy, d.axes[1].xyz) / d.axes[1].w) * float2(0.5, -0.5);
			float4 color = decal_sample(m.base_color, uv, uv_dx, uv_dy) * m.tint;
			float k = a * color.a;
			if (k <= 0) {
				continue;
			}
			float paint = k * m.color_weight;
#if SHADING_HAS_BASE_COLOR
			s.base_color = lerp(s.base_color, color.rgb, paint);
#endif
#if SHADING_HAS_EMISSION
			s.emission = lerp(s.emission, m.emission * decal_sample(m.emissive, uv, uv_dx, uv_dy).rgb, paint);
#endif
			float coat = k * m.surface_weight;
#if SHADING_HAS_ROUGHNESS || SHADING_HAS_METALLIC
			float4 surface = decal_sample(m.surface, uv, uv_dx, uv_dy);
#endif
#if SHADING_HAS_ROUGHNESS
			s.roughness = lerp(s.roughness, saturate(m.roughness * surface.g), coat);
#endif
#if SHADING_HAS_METALLIC
			s.metallic = lerp(s.metallic, saturate(m.metallic * surface.b), coat);
#endif
#if SHADING_HAS_NORMAL
			float strength = k * m.normal_strength;
			if (strength > 0) {
				// The map's slopes along the decal's x and up, bent into the surface's plane.
				float2 slope = decal_sample(m.normal, uv, uv_dx, uv_dy).xy * 2 - 1;
				float3 bend = d.axes[0].xyz * slope.x + d.axes[1].xyz * slope.y;
				bend -= n * dot(bend, n);
				n = normalize(n + bend * strength);
				bent = true;
			}
#endif
		}
	}
#if SHADING_HAS_NORMAL
	if (bent) {
		// Back into the tangent space that shading_normal maps out of.
		float3 t = normalize(inputs.tangent.xyz - inputs.normal * dot(inputs.tangent.xyz, inputs.normal));
		float3 b = cross(inputs.normal, t) * inputs.tangent.w;
		s.normal = float3(dot(n, t), dot(n, b), dot(n, inputs.normal));
	}
#endif
}

#endif
