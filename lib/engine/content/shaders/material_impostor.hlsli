// The impostor path of the opaque material passes (see docs/rendering/gpu-scene.md#impostors): one quad over a mesh's
// bounding sphere, facing the view, whose pixels find the surface in the mesh's impostor atlas and evaluate the
// material there, so the impostor is the material's, lit as the mesh is. Culling draws an item's impostor in place of
// its mesh past the mesh's coarsest level of detail. Each pixel picks one of the three views of the atlas nearest the
// direction it is seen from, at random by their weights, which temporal AA blends. Each draw is a submesh's, and draws
// only the texels of its submesh.
#ifndef MATERIAL_IMPOSTOR_HLSLI
#define MATERIAL_IMPOSTOR_HLSLI

#include "material_forward.hlsli"
#include "material_prepass.hlsli"

// Match IMPOSTOR_FRAMES and IMPOSTOR_TEXEL_FLIP in lib/engine/asset/format/mesh.odin.
static const uint IMPOSTOR_FRAMES = 8;
static const uint IMPOSTOR_TEXEL_FLIP = 0x100;

// Matches Impostor_Texel in lib/engine/asset/format/mesh.odin: the UV as two halves, the depth as a half with the
// flags above it, and the normal and the tangent, octahedral in snorm16 pairs, all in the mesh's space.
struct Impostor_Texel {
	uint uv;
	uint depth_flags;
	uint normal;
	uint tangent;
};

struct Impostor_Varyings {
	// Centroid, as a pixel shader that writes a depth no nearer than the quad's needs (see Impostor_Targets): the same
	// as the pixel's center in the single-sampled targets that the impostor draws into.
	noperspective centroid float4 position : SV_Position;
	// The pixel's ray in the sphere's space, in its radii from its center: a point of it, and its direction, which
	// impostor_surface normalizes. Each is affine in the quad's point, so it interpolates to the pixel's own.
	float3 ray_origin : RAY_ORIGIN;
	float3 ray_direction : RAY_DIRECTION;
	// The three frames nearest the direction that the sphere is seen from, which every pixel of the quad shares: each
	// frame's x and y in 3 bits, from the lowest, and a frame's side in texels from IMPOSTOR_SIZE_SHIFT.
	nointerpolation uint frames : FRAMES;
	// The first two frames' weights. The third's is the rest of 1.
	nointerpolation float2 weights : WEIGHTS;
	// The mesh's atlas, a read index.
	nointerpolation uint atlas : ATLAS;
	nointerpolation uint draw : DRAW;
	// The instance ID, which an instanced draw's instance is (see draw_instance).
	nointerpolation uint instance : INSTANCE;
};

static const uint IMPOSTOR_SIZE_SHIFT = 18;

// The quad's two triangles, which cull no faces.
static const float2 IMPOSTOR_CORNERS[6] = {float2(-1, -1), float2(-1, 1), float2(1, 1), float2(-1, -1), float2(1, 1), float2(1, -1)};

// impostor_direction is the direction toward the viewer of a frame of the atlas. Matches impostor_direction in
// tools/cook/impostors.odin.
float3 impostor_direction(uint2 frame) {
	return octahedral(float2(frame) / (IMPOSTOR_FRAMES - 1) * 2 - 1);
}

// impostor_basis is a frame's right and up, for the direction toward its viewer. Matches impostor_basis in
// tools/cook/impostors.odin.
void impostor_basis(float3 direction, out float3 right, out float3 up) {
	float3 forward = -direction;
	float3 reference = abs(direction.y) > 0.999 ? float3(0, 0, 1) : float3(0, 1, 0);
	right = normalize(cross(reference, forward));
	up = cross(forward, right);
}

// view_ray is the view's ray through a point relative to the camera: from the view's eye, or for a view along a
// direction (a cascade's), along it through the point.
void view_ray(float3 p, out float3 origin, out float3 direction) {
	if (frame.cull_eye.w != 0) {
		origin = frame.cull_eye.xyz;
		direction = p - origin;
	} else {
		origin = p;
		direction = frame.cull_eye.xyz;
	}
}

// inverse3 is the inverse of the rows' rotation and scale: its columns are the cross products of the rows.
float3x3 inverse3(float3x3 m) {
	float3 r0 = cross(m[1], m[2]);
	float3 r1 = cross(m[2], m[0]);
	float3 r2 = cross(m[0], m[1]);
	return transpose(float3x3(r0, r1, r2)) / dot(m[0], r0);
}

// impostor_outline is the part of the quad's square that the mesh's box covers, seen from the view: where the rays to
// the box's corners meet the quad's plane, in units of the sphere's radius from the quad's center, as the least and the
// greatest on the quad's two axes. A corner may be outside the sphere, past which the atlas sees nothing, so the
// outline stays in the square, and it is the whole square when a corner is not in front of the view's eye.
float4 impostor_outline(Mesh_Record m, Instance_Record instance, float3 plane, float3 direction, float3 right, float3 up, float radius) {
	float2 least = 1;
	float2 greatest = -1;
	for (uint k = 0; k < 8; k++) {
		float3 corner = float3(
			(k & 1) != 0 ? m.impostor_box_max.x : m.impostor_box_min.x,
			(k & 2) != 0 ? m.impostor_box_max.y : m.impostor_box_min.y,
			(k & 4) != 0 ? m.impostor_box_max.z : m.impostor_box_min.z);
		float3 p = transform_point(instance.rows, corner) - frame.camera_offset.xyz;
		if (frame.cull_eye.w != 0) {
			float3 eye = frame.cull_eye.xyz;
			float along = dot(p - eye, direction);
			if (along > -1e-4) {
				return float4(-1, -1, 1, 1);
			}
			p = eye + (p - eye) * (dot(plane - eye, direction) / along);
		}
		float2 at = float2(dot(p - plane, right), dot(p - plane, up)) / radius;
		least = min(least, at);
		greatest = max(greatest, at);
	}
	return clamp(float4(least, greatest), -1, 1);
}

// impostor_vertex is a corner of the quad: in front of the sphere, toward the view, around the outline of the mesh's
// box in the sphere's square (see impostor_outline), so it covers the mesh from a point outside the sphere. A pixel
// takes one of three frames that look from near the view's direction, whose surface can be a little outside the
// outline, so the quad is two texels wider on each side. It finds what the quad's pixels share, so that they only
// search: the ray through the corner in the sphere's space, and the three frames nearest the direction that the sphere
// is seen from, and their weights, which are the same at each corner.
Impostor_Varyings impostor_vertex(uint vertex_id, uint instance_id) {
	Draw_Record d = load_draw();
	Mesh_Record m = load_mesh(d);
	Instance_Record instance = draw_instance(d, instance_id);
	float3 scales = axis_scales(instance.rows);
	float radius = m.impostor_sphere.w * max(scales.x, max(scales.y, scales.z));
	float3 center = transform_point(instance.rows, m.impostor_sphere.xyz) - frame.camera_offset.xyz;
	float3 origin, toward;
	view_ray(center, origin, toward);
	float3 direction = -normalize(toward);
	float3 right, up;
	impostor_basis(direction, right, up);
	float2 corner = IMPOSTOR_CORNERS[vertex_id];
	float4 outline = impostor_outline(m, instance, center + direction * radius, direction, right, up, radius);
	// A frame is impostor_size texels across the sphere's diameter, so two texels are 4 / impostor_size radii.
	float pad = 4.0 / m.impostor_size;
	outline = clamp(outline + float4(-pad, -pad, pad, pad), -1, 1);
	corner = float2(corner.x < 0 ? outline.x : outline.z, corner.y < 0 ? outline.y : outline.w);
	float3 world = center + (right * corner.x + up * corner.y + direction) * radius;
	Impostor_Varyings o;
	o.position = clip_position(world);
	o.draw = CN_DRAW_ID;
	o.instance = instance_id;
	o.atlas = m.impostor;

	float3x3 rotation = float3x3(instance.rows[0].xyz, instance.rows[1].xyz, instance.rows[2].xyz);
	float3x3 inverse = inverse3(rotation);
	float3 translation = float3(instance.rows[0].w, instance.rows[1].w, instance.rows[2].w) - frame.camera_offset.xyz;
	float4 sphere = m.impostor_sphere;
	view_ray(world, origin, toward);
	float3 q = (mul(inverse, origin - translation) - sphere.xyz) / sphere.w;
	float3 ray = mul(inverse, toward);
	o.ray_origin = q;
	o.ray_direction = ray;
	float3 seen = frame.cull_eye.w != 0 ? normalize(q) : -normalize(ray);

	// The three frames nearest the direction that the sphere is seen from, and their weights.
	float2 g = (octahedral_encode(seen) * 0.5 + 0.5) * (IMPOSTOR_FRAMES - 1);
	float2 cell = min(floor(g), IMPOSTOR_FRAMES - 2);
	float2 f = g - cell;
	uint2 frames[3];
	if (f.x + f.y < 1) {
		frames[0] = uint2(cell);
		frames[1] = uint2(cell) + uint2(1, 0);
		frames[2] = uint2(cell) + uint2(0, 1);
		o.weights = float2(1 - f.x - f.y, f.x);
	} else {
		frames[0] = uint2(cell) + uint2(1, 1);
		frames[1] = uint2(cell) + uint2(0, 1);
		frames[2] = uint2(cell) + uint2(1, 0);
		o.weights = float2(f.x + f.y - 1, 1 - f.x);
	}
	o.frames = m.impostor_size << IMPOSTOR_SIZE_SHIFT;
	for (uint k = 0; k < 3; k++) {
		o.frames |= (frames[k].x | frames[k].y << 3) << (k * 6);
	}
	return o;
}

Impostor_Varyings vs_impostor_forward(uint vertex_id : SV_VertexID, uint instance_id : SV_InstanceID) {
	return impostor_vertex(vertex_id, instance_id);
}

Impostor_Varyings vs_impostor_prepass(uint vertex_id : SV_VertexID, uint instance_id : SV_InstanceID) {
	return impostor_vertex(vertex_id, instance_id);
}

Impostor_Varyings vs_impostor_depth(uint vertex_id : SV_VertexID, uint instance_id : SV_InstanceID) {
	return impostor_vertex(vertex_id, instance_id);
}

// impostor_texel reads a frame's texel at a point of its plane, in the sphere's radii from its center.
Impostor_Texel impostor_texel(uint atlas, uint size, uint2 frame_index, float2 p) {
	uint2 texel = min(uint2(saturate(float2(p.x, -p.y) * 0.5 + 0.5) * size), size - 1);
	uint index = ((frame_index.y * IMPOSTOR_FRAMES + frame_index.x) * size + texel.y) * size + texel.x;
	return cn_buffer(atlas).Load<Impostor_Texel>(index * sizeof(Impostor_Texel));
}

// impostor_noise is a number from 0 to 1 for a pixel, different in each frame: interleaved gradient noise.
float impostor_noise(float2 pixel) {
	pixel += frac(frame.time * 7.71) * float2(47, 17);
	return frac(52.9829189 * frac(dot(pixel, float2(0.06711056, 0.00583715))));
}

// The surface that an impostor's pixel sees, as the passes shade it: v as the vertex paths interpolate it, the
// inputs that evaluate reads, the point last frame, relative to last frame's camera, and the depth.
struct Impostor_Surface {
	Varyings v;
	Material_Inputs inputs;
	float3 previous;
	float depth;
};

// impostor_surface finds the surface that a pixel of an impostor sees, or fails where it sees none of its submesh.
// The pixel's ray meets the chosen frame's plane through the sphere's center, then the plane at the depth found there,
// twice, so the texel is where the ray meets the surface that the frame saw. Only a pixel that finds a texel of the
// mesh loads its draw and its instance. bias moves the point away from the view along the ray, in the frame's texels,
// which a shadow map's depth takes.
bool impostor_surface(Impostor_Varyings i, float bias, out Impostor_Surface hit) {
	hit = (Impostor_Surface)0;
	float3 q = i.ray_origin;
	float3 ray = normalize(i.ray_direction);
	float noise = impostor_noise(i.position.xy);
	uint k = noise < i.weights.x ? 0 : (noise < i.weights.x + i.weights.y ? 1 : 2);
	uint bits = i.frames >> (k * 6);
	uint2 frame_index = uint2(bits & 7, (bits >> 3) & 7);
	uint size = i.frames >> IMPOSTOR_SIZE_SHIFT;

	float3 direction = impostor_direction(frame_index);
	float3 right, up;
	impostor_basis(direction, right, up);
	float facing = dot(ray, direction);
	if (abs(facing) < 1e-4) {
		return false;
	}
	float depth = 0;
	float2 p = 0;
	Impostor_Texel texel = (Impostor_Texel)0;
	for (uint step = 0; step < 3; step++) {
		float3 at = q + ray * ((depth - dot(q, direction)) / facing);
		p = float2(dot(at, right), dot(at, up));
		if (any(abs(p) > 1)) {
			return false;
		}
		texel = impostor_texel(i.atlas, size, frame_index, p);
		if ((texel.depth_flags >> 16 & 0xff) == 0) {
			return false;
		}
		depth = f16tof32(texel.depth_flags);
	}
	Draw_Record d = cn_buffer(frame.draws).Load<Draw_Record>(i.draw * sizeof(Draw_Record));
	uint submesh = d.mesh >> ID_ENTITY_BITS;
	if ((texel.depth_flags >> 16 & 0xff) != submesh + 1) {
		return false;
	}
	Mesh_Record m = load_mesh(d);
	Instance_Record instance = draw_instance(d, i.instance);
	float4 sphere = m.impostor_sphere;
	float3 local = sphere.xyz + sphere.w * (right * p.x + up * p.y + direction * depth);
	local += ray * (bias * 2 * sphere.w / size);
	float3 normal = octahedral(snorm16(texel.normal));
	float3 tangent = octahedral(snorm16(texel.tangent));
	float sign = (texel.depth_flags >> 16 & IMPOSTOR_TEXEL_FLIP) != 0 ? -1 : 1;

	Varyings v;
	v.world = transform_point(instance.rows, local) - frame.camera_offset.xyz;
	float4 clip = clip_position(v.world);
	hit.depth = clip.z / clip.w;
	v.position = float4(i.position.xy, hit.depth, 1);
	v.local = local;
	v.normal = normalize(transform_direction(instance.rows, normal));
	v.tangent = transform_tangent(instance.rows, tangent, sign);
	v.tangent.xyz = normalize(v.tangent.xyz);
	v.uv0 = float2(f16tof32(texel.uv), f16tof32(texel.uv >> 16));
	v.uv1 = 0;
	v.color = 1;
	v.material = d.material;
	v.id = instance.id | (d.mesh & ~ID_ENTITY_MASK);
	// Past the coarsest level: the Lod_Depth debug view shows it as the deepest.
	v.cluster = 8u << MESHLET_DEPTH_SHIFT;
	// An instance set's impostor is not in the ray scene, and a mesh's is, at its mesh's level 0.
	v.marks = draw_marks(d, instance);
	hit.v = v;
	hit.inputs = material_inputs(v, true);
	hit.previous = transform_point(instance.previous_rows, local) - frame.previous_camera_offset.xyz;
	return true;
}

// The forward pass's targets. It writes no depth, so the device tests the quad's depth before it runs the pixel shader,
// and the shader tests the surface's (see ps_impostor_forward).
struct Impostor_Targets {
	float4 color : SV_Target0;
	uint id : SV_Target1;
};

// impostor_pyramid_depth is the depth at a pixel that the late prepass's depth test rejects whatever is behind: the
// pass draws against this frame's depth pyramid, whose first level has the farthest depth of the early prepass under
// each of its texels, and the depth that it tests against is no farther. Since the prepass's pixel shader writes its
// pixels' depth, the device tests them after the shader, so the shader discards what the test would reject: the quad's
// depth before the search, and the surface's after it (see docs/rendering/gpu-scene.md#impostors). A pass without this
// frame's pyramid, such as the early prepass, gets 0, the far plane, which no depth is behind.
float impostor_pyramid_depth(float2 pixel) {
	if (frame.occlusion == 0) {
		return 0;
	}
	Occlusion_Constants o = load_occlusion(frame.occlusion - 1, frame.occlusion_offset);
	uint2 texel = min(uint2(pixel) / 2, o.hzb_size - 1);
	Texture2D<float4> pyramid = cn_texture(o.hzb[0]);
	return pyramid.Load(int3(texel, 0)).r;
}

// The device tests the quad's depth before the shader, Greater_Equal, and rejects the quad's pixels behind the depth that
// the prepass left: the surface is no nearer than the quad. After the search, the shader keeps a pixel whose surface is
// at that depth, which it reads from a copy (Material_Push.scene_depth), as Equal would: the prepass wrote the nearest
// surface's depth, the same as this one's where this one is nearest. Without a copy, it tests the depth pyramid, which
// can let the surface show where a nearer one is between it and the quad.
[earlydepthstencil]
Impostor_Targets ps_impostor_forward(Impostor_Varyings i) {
	Impostor_Surface hit;
	if (!impostor_surface(i, 0, hit)) {
		discard;
	}
	float depth = min(hit.depth, i.position.z);
	bool hidden = push.scene_depth != 0 ? depth < cn_texture(push.scene_depth).Load(int3(i.position.xy, 0)).r
										: depth < impostor_pyramid_depth(i.position.xy);
	if (hidden) {
		discard;
	}
	Surface s = evaluate(hit.inputs);
#if MATERIAL_MASKED
	clip(shade_opacity(s) - MATERIAL_CUTOFF);
#endif
	apply_decals(hit.v, hit.inputs, s);
	Impostor_Targets o;
	o.color = float4(forward_color(hit.v, hit.inputs, s, 1), 1);
	o.id = hit.v.id;
	return o;
}

// The prepass writes a depth no nearer than the quad's, which is in front of the sphere. The surface is behind the quad
// on the pixel's ray, but the steps that find it may put it in front of the quad where a ray grazes the sphere, and the
// depth stays on the quad there. The device still tests each pixel's depth after the shader, which writes it, so the
// late prepass tests the pixels itself (see impostor_pyramid_depth).
struct Impostor_Prepass_Targets {
	float2 normal : SV_Target0;
	float2 velocity : SV_Target1;
	float2 roughness : SV_Target2;
	float depth : SV_DepthLessEqual;
};

Impostor_Prepass_Targets ps_impostor_prepass(Impostor_Varyings i) {
	float farthest = impostor_pyramid_depth(i.position.xy);
	if (i.position.z < farthest) {
		discard;
	}
	Impostor_Surface hit;
	if (!impostor_surface(i, 0, hit)) {
		discard;
	}
	float depth = min(hit.depth, i.position.z);
	if (depth < farthest) {
		discard;
	}
	Surface s = evaluate(hit.inputs);
#if MATERIAL_MASKED
	clip(shade_opacity(s) - MATERIAL_CUTOFF);
#endif
	Impostor_Prepass_Targets o;
	o.normal = octahedral_encode(shading_normal(hit.inputs, s));
	float4 current = clip_position(hit.v.world);
	float4 previous = mul(frame.previous_view_projection, float4(hit.previous, 1));
	o.velocity = (current.xy / current.w - frame.jitter - previous.xy / previous.w) * float2(0.5, -0.5);
	o.roughness = float2(shading_roughness(s), (hit.v.marks & MARKS_UNTRACED));
	o.depth = depth;
	return o;
}

// A shadow map's depth is a texel farther from the light, since a pixel writes its depth itself, which the pipeline's
// depth bias does not move.
float ps_impostor_depth(Impostor_Varyings i) : SV_Depth {
	Impostor_Surface hit;
	if (!impostor_surface(i, 1, hit)) {
		discard;
	}
#if MATERIAL_MASKED
	Surface s = evaluate(hit.inputs);
	clip(shade_opacity(s) - MATERIAL_CUTOFF);
#endif
	return hit.depth;
}

// The virtual shadow map's depth pass, which has no depth attachment. impostor_surface has moved the depth already, so
// it has no slope bias.
void ps_impostor_virtual_depth(Impostor_Varyings i) {
	if (!virtual_quad_draws(i.position.xy)) {
		return;
	}
	Impostor_Surface hit;
	if (!impostor_surface(i, 1, hit)) {
		discard;
	}
#if MATERIAL_MASKED
	Surface s = evaluate(hit.inputs);
	clip(shade_opacity(s) - MATERIAL_CUTOFF);
#endif
	virtual_write(virtual_test(i.position.xy, hit.depth, 0));
}

#endif
