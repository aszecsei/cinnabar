// What every material's shaders share (see docs/rendering/materials.md#materials): the frame's constants, the GPU scene's
// records, the inputs that a material's evaluate reads, and what a shading model is given.
#ifndef MATERIAL_COMMON_HLSLI
#define MATERIAL_COMMON_HLSLI

#include "ambient.hlsli"
#include "cinnabar.hlsli"
#include "light_record.hlsli"
#include "mesh_encoding.hlsli"
#include "view_projection.hlsli"

// Matches Frame_Constants in lib/engine/render/scene.odin. Positions in the GPU scene are relative to the render
// origin, and the view's are relative to the camera, which is camera_offset from the origin. A shadow view's copy has
// its own view_projection, which also takes positions relative to the camera. The view model's copy has its projection,
// and offsets of 0, because its instances are relative to the camera already.
struct Frame_Constants {
	float4x4 view_projection;
	// Last frame's, and last frame's camera relative to this frame's origin, for the velocities.
	float4x4 previous_view_projection;
	// The camera's projection, whose screen tiles the clusters are, in every view's copy.
	float4x4 cluster_view_projection;
	float4 camera_offset;
	float4 previous_camera_offset;
	// The camera's offset from the render origin in every view's copy, the view model's included, so a point's position
	// relative to the origin is its position relative to the camera plus this (see world_position).
	float4 origin_offset;
	// The ambient light until global illumination, as ambient_light takes it.
	float4 ambient[4];
	// The view depth at which each shadow cascade ends.
	float4 cascade_splits;
	// The view's frustum relative to the camera, which the mesh shader path culls meshlets with: a point is inside when
	// dot(plane.xyz, p) + plane.w >= 0 for every one.
	float4 planes[6];
	// Where the view looks from, relative to the camera, which a meshlet's normal cone is tested from: a point when w is
	// 1, or the direction that it looks along when w is 0.
	float4 cull_eye;
	// The camera's right and up in the world, in every view's copy, and last frame's camera's, which billboards face
	// (see billboard_rows), so a shadow view draws a billboard as the camera sees it.
	float4 camera_right;
	float4 camera_up;
	float4 previous_camera_right;
	float4 previous_camera_up;
	// Bindless indices: the GPU scene's instances, this frame's draw records, the mesh records and the material table.
	uint instances;
	uint draws;
	uint meshes;
	uint materials;
	uint sampler_index;
	float time;
	// The mesh records, the material table and the lights are in the upload ring, at these offsets of its buffer.
	uint meshes_offset;
	uint materials_offset;
	// The lights: the directional ones first, then the punctual ones that the clusters index.
	uint lights;
	uint lights_offset;
	uint directional_count;
	// Each cluster's offset and count in the index list, by its tile and its depth slice (see cluster_of).
	uint clusters;
	uint cluster_indices;
	uint cluster_columns;
	uint cluster_rows;
	float slice_scale;
	float slice_bias;
	float near;
	// The shadow maps' comparison sampler and their views.
	uint shadow_sampler;
	uint shadow_views;
	uint shadow_views_offset;
	// Whether the clusters were made this frame; without them, the punctual lights are left out.
	uint clustered;
	// The frame's size in pixels.
	float2 screen_size;
	// The camera's subpixel jitter for temporal AA, as the offset that it adds to positions in normalized device
	// coordinates, which view_projection holds. The velocities leave it out.
	float2 jitter;
	// The exposure that pre-exposes the scene's colors: the float at 0 of this buffer (see
	// docs/rendering/post-processing.md#post-processing).
	uint exposure;
	// Whether the fog volume in Material_Push exists, the bilinear sampler that it is read with, and the share of the
	// volume's width and height that the screen covers (see fog_at).
	uint fog;
	uint fog_sampler;
	float2 fog_scale;
	// Whether Material_Push has the global illumination.
	uint gi;
	// The area lights' lookup tables and their sampler (see ltc.hlsli).
	uint ltc_matrix;
	uint ltc_amplitude;
	uint ltc_sampler;
	// The editor's debug view, a render.Debug_View (see docs/rendering/post-processing.md#debug-views). The forward pass draws the
	// views below; the others come from the frame's textures.
	uint debug_view;
	// The fog volume's depth slices, and how many bilinear comparisons a shadow map lookup takes (see shadow_map).
	uint fog_slices;
	uint shadow_filter;
	// The mesh shader path's level of detail (see lod_selected): the camera's pixels per unit of error at a distance of
	// 1, over the error threshold in pixels, and the nearest distance that an error projects from. Every view has the
	// camera's, so each draws the same levels as the camera does.
	float lod_scale;
	float lod_near;
	// Last frame's time, which a material's displacement takes for the previous pose (see Vertex_Inputs).
	float previous_time;
	// The frame's Surface_Records, in the upload ring at this offset of its buffer (see material_patch.hlsli).
	uint surfaces;
	uint surfaces_offset;
	// The particle ribbons' vertices (see material_ribbon.hlsli).
	uint ribbon_vertices;
	// The mesh particles' instances, which a draw with DRAW_PARTICLES reads (see docs/rendering/particles.md#mesh-particles).
	uint particle_instances;
	// The views' lists of visible instances, which a draw with DRAW_INSTANCES reads (see
	// docs/rendering/gpu-scene.md#instanced-meshes).
	uint visible_instances;
	// The late view's occlusion constants in the upload ring, which its amplification shaders test each meshlet
	// against (see occlusion.hlsli), and its impostors' pixel shaders each pixel (see impostor_pyramid_depth in
	// material_impostor.hlsli): the buffer's index plus 1, and 0 in every other view.
	uint occlusion;
	uint occlusion_offset;
	// The meshlets that select_meshlets.hlsl picked, which a draw with DRAW_SELECTED reads.
	uint selected_meshlets;
	// The virtual shadow map, whose levels are the first shadow views (see virtual_shadow.hlsli): how many, 0 without it,
	// how a distance picks one, the level that this view draws, the pool's read and write views, the page table, and
	// the pool's pages.
	uint virtual_levels;
	uint virtual_level;
	float virtual_first_texel;
	float virtual_pixel_angle;
	float virtual_bias;
	uint virtual_pool;
	uint virtual_pool_storage;
	uint virtual_table;
	uint virtual_pool_pages_per_row;
	uint virtual_pool_pages;
	// Whether this view is one of the levels, which its amplification shaders cull against the level's pages.
	uint virtual_draw;
	// The global illumination's voxelization, whose views draw a level of its clipmap (see gi_voxel.hlsli): whether this
	// view is one, the level's voxels across and their size, its first voxel's corner relative to the camera and its
	// texel, and the albedo's, the normal's, the emission's and the mask's write views.
	uint voxel_draw;
	uint voxel_res;
	float voxel_size;
	float voxel_min_x;
	float voxel_min_y;
	float voxel_min_z;
	int voxel_phase_x;
	int voxel_phase_y;
	int voxel_phase_z;
	uint voxel_albedo;
	uint voxel_normal;
	uint voxel_emission;
	uint voxel_mask;
	// The sky's cubemap, which the specular light takes along the reflection (see sky_cube.hlsli): no mips without one.
	uint sky_cube_current;
	uint sky_cube_previous;
	float sky_cube_blend;
	float sky_cube_mips;
	uint sky_cube_sampler;
	// The reflection probes (see material_reflections.hlsli): their records in the upload ring at this offset of its
	// buffer, how many, 0 without them, their lists in the light clusters, their cube array and its mips, and the
	// roughnesses between which they fade out over the global illumination's specular light.
	uint reflection_probes;
	uint reflection_probes_offset;
	uint reflection_probe_count;
	uint reflection_probe_clusters;
	uint reflection_probe_cubes;
	float reflection_probe_mips;
	float reflection_probe_rough_start;
	float reflection_probe_rough_end;
	// Whether this view is a face of a reflection probe's capture, whose indirect light is the world probes', when they
	// run, or the Environment's. world_probes is whether the world probes run this frame, at their grid in the upload
	// ring: a capture's faces take their light, and the camera's views their irradiance at each transparent
	// surface, for its diffuse light and the reflection probes' lookup (see material_reflections.hlsli), at each
	// froxel of the fog and at each sprite's points (see probe_ambient in gi_probes.hlsli).
	uint capture;
	uint world_probes;
	uint world_probe_grid;
	uint world_probe_grid_offset;
	// Whether this view reads the screen-space or traced reflections in Material_Push.reflections: the camera's view
	// does, and the view model, the probes' captures and the previews do not.
	uint reflections;
	// The cloud shadow map (see cloud_shadow.hlsli): its read index, 0 without one, its bilinear sampler, how dark the
	// shadow is, the cloud layer's bottom relative to the camera, the map's fade as the sun nears the horizon, its center
	// relative to the camera, 1 over its side in meters, and the layer's top relative to the camera.
	uint cloud_shadow;
	uint cloud_shadow_sampler;
	float cloud_shadow_strength;
	float cloud_shadow_bottom;
	float cloud_shadow_fade;
	float2 cloud_shadow_center;
	float cloud_shadow_inv_extent;
	float cloud_shadow_top;
	// The view's projection (see view_projection.hlsli): the camera's in every view's copy, the view model's in its own,
	// and a face's in a reflection probe's capture.
	float4 projection;
	// The pool of mesh pages and its page table, which the mesh shader path draws a paged mesh's meshlets from (see
	// mesh_pages.hlsli).
	uint mesh_pool;
	uint mesh_pages;
	// The pool of virtual texture pages (see texture_pages.hlsli): the records' and the page table's read indices, the
	// feedback's write index plus 1, 0 in a view whose pixel shaders write none (see cn_feedback_begin), and the frame's
	// number, which picks the pixels of each 4x4 block that write it.
	uint texture_records;
	uint texture_pages;
	uint texture_feedback;
	uint texture_frame;
	// Whether the push constants have the aerial perspective volume, and its clamping sampler (see fog_at.hlsli).
	uint aerial;
	uint aerial_sampler;
	// The atlas's soft shadows (see soft_shadow_map in material_lighting.hlsli): the blocker search's gathers, the
	// filter's comparisons, 0 without soft shadows, and its widest reach as a fraction of a slot's side; the sampler that the search gathers
	// depths with; and the blue noise that turns the taps, 0 without it, and this frame's slice of it.
	uint shadow_soft_search;
	uint shadow_soft_taps;
	float shadow_soft_radius;
	uint shadow_depth_sampler;
	uint shadow_noise;
	uint shadow_noise_slice;
	// The virtual shadow map's soft shadows (see virtual_soft_shadow in material_lighting.hlsli): its light's size, 0
	// without them, how far a ray reaches in meters, each pixel's rays and each ray's steps.
	float virtual_soft_size;
	float virtual_ray_length;
	uint virtual_rays;
	uint virtual_steps;
	// The fumes' shadow atlas (see fume_shadow.hlsli): its zeroth moment's and its four moments' read indices, 0
	// without views, its clamping bilinear sampler, and the views' records relative to the camera in the upload ring.
	uint fume_shadow_zeroth;
	uint fume_shadow_moments;
	uint fume_shadow_sampler;
	uint fume_shadow_views;
	uint fume_shadow_views_offset;
	// The reflection probes' cubes' irradiance (see material_reflections.hlsli): the buffer's read index plus 1, and 0
	// without the probes.
	uint reflection_probe_irradiance;
	// The camera's prepasses' occlusion culling at the meshlets (see cluster_visible in material_mesh.hlsli): last
	// frame's pyramid's Occlusion_Constants, the buffer's read index plus 1, and 0 in every other view, and the phase,
	// OCCLUSION_PHASE_EARLY or OCCLUSION_PHASE_LATE.
	uint previous_occlusion;
	uint previous_occlusion_offset;
	uint occlusion_phase;
	// Whether this view finds its surfaces in last frame's light when Material_Push has last frame's depth: the camera's
	// does, and the view model, the probes' captures and the previews do not (see material_forward.hlsli).
	uint light_lag;
	// The decals (see decals.hlsli): their records in the upload ring at this offset of its buffer, how many, 0 without
	// them or in a view that has none, and the clusters' bitmasks of the decals that reach them.
	uint decals;
	uint decals_offset;
	uint decal_count;
	uint decal_masks;
};
CN_PASS_CONSTANTS(Frame_Constants, frame);

// to_camera is the direction from a point relative to the camera to where the camera sees it from: the camera's
// position in perspective, and against the way it looks in orthographic.
float3 to_camera(float3 p) {
	return is_orthographic(frame.projection) ? cross(frame.camera_up.xyz, frame.camera_right.xyz) : normalize(-p);
}

// Match render.Debug_View. The shaded views are exposed and tone mapped as the scene is; the others are colors as they
// are.
static const uint DEBUG_LIT = 0;
static const uint DEBUG_LIGHTING_ONLY = 1;
static const uint DEBUG_DIRECT_LIGHT = 2;
static const uint DEBUG_INDIRECT_LIGHT = 3;
static const uint DEBUG_FOG = 4;
static const uint DEBUG_ALBEDO = 5;
static const uint DEBUG_LIGHT_COMPLEXITY = 6;
static const uint DEBUG_SHADOW_CASCADES = 7;
// From the frame's textures, but the transparent surfaces' moments pass counts their layers for it.
static const uint DEBUG_TRANSPARENT_OVERDRAW = 17;
// The mesh shader path's meshlets, each in a color of its own, and their levels of detail as heat colors.
static const uint DEBUG_MESHLETS = 18;
static const uint DEBUG_LOD_DEPTH = 19;
// The shading model's emission alone, exposed as the scene is.
static const uint DEBUG_EMISSION = 20;
// From the frame's textures, but the forward pass counts its quads for it.
static const uint DEBUG_QUAD_OVERDRAW = 22;
// The virtual shadow map's level at each pixel, and whether its pages were allocated (see virtual_debug_color).
static const uint DEBUG_SHADOW_VIRTUAL = 23;
// The reflection probe that counts the most at each pixel, each in a color of its own, and red where none does.
static const uint DEBUG_REFLECTION_PROBES = 25;
// The screen-space or traced reflections, which debug_view.hlsl draws from their texture.
static const uint DEBUG_REFLECTIONS = 26;
// The clouds' history, which debug_view.hlsl draws from their texture.
static const uint DEBUG_CLOUDS = 27;
// The virtual shadow map's pages that drew this frame, and which of them a caster that changed dropped (see
// virtual_invalidated_debug_color).
static const uint DEBUG_SHADOW_VIRTUAL_INVALIDATED = 28;
// From the frame's textures, in debug_view.hlsl.
static const uint DEBUG_CIRCLE_OF_CONFUSION = 29;
// From the frame's textures, but the fumes' march writes each wave's rate into its light for it.
static const uint DEBUG_FUME_RATE = 30;
// From the frame's textures: the fumes' march's light.
static const uint DEBUG_FUMES = 31;

// Match Shading_Stats in lib/engine/render/shading.odin: the words of the forward pass's tally, in bytes.
static const uint SHADING_STATS_FORWARD_QUADS = 0;
static const uint SHADING_STATS_FORWARD_PIXELS = 4;

// load_screen reads a screen-sized texture of the frame at a pixel. In its place, a frame without it pushes a 1x1
// default texture, such as the white one without ambient occlusion, which a Load outside it would read as 0; the pixel
// is clamped to the texture, so the default's one texel is read everywhere.
float4 load_screen(uint index, float2 pixel) {
	Texture2D<float4> texture = cn_texture(index);
	uint2 size;
	texture.GetDimensions(size.x, size.y);
	return texture.Load(int3(min(uint2(pixel), size - 1), 0));
}

// heat is a color for a value from 0 to 1: blue, cyan, green, yellow, red.
float3 heat(float t) {
	t = saturate(t);
	return saturate(float3(1.5 - abs(4 * t - 3), 1.5 - abs(4 * t - 2), 1.5 - abs(4 * t - 1)));
}

// hash_color is a bright color for an ID, so neighbouring ones differ. Matches hash_color in debug_view.hlsl.
float3 hash_color(uint id) {
	uint h = id * 2654435761u;
	h ^= h >> 15;
	h *= 2246822519u;
	h ^= h >> 13;
	return float3(h & 0xff, (h >> 8) & 0xff, (h >> 16) & 0xff) / 255.0 * 0.75 + 0.25;
}

// Matches Material_Push in lib/engine/render/scene.odin: the frame's textures, which exist only once the frame's
// passes record, so the forward pass pushes them. The shadow maps' atlas, the ray-traced shadow mask or, in a frame
// that does not trace, the sun's contact shadows in r (a frame never has both), the ambient occlusion in r, the
// integrated fog volume (see docs/rendering/fog.md#volumetric-fog), and the global illumination's diffuse
// and specular light (see docs/rendering/global-illumination.md#global-illumination). The transparent pass of moment-based transparency
// also has the moments, and transmittance set, so each surface is dimmed by those in front of it (see
// material_transparent.hlsli). A compute pass that includes the light loop defines MATERIAL_PUSH as its own push
// constants, which start with shadow_atlas and shadow_mask. Only the forward template's own push constants have the
// contact shadows, so only it defines MATERIAL_SCREEN_SHADOWS.
//
// A material's hit pass and hit shading's fallback compile with MATERIAL_HIT 1 (see material_hit.hlsli): their push
// constants are hit shading's, and a material's textures sample the level that the ray's cone picks.
#ifndef MATERIAL_HIT
#define MATERIAL_HIT 0
#endif
#if MATERIAL_HIT
#include "ray_scene.hlsli"
#define MATERIAL_PUSH Hit_Push
#endif
#ifndef MATERIAL_PUSH
struct Material_Push {
	uint shadow_atlas;
	uint shadow_mask;
	uint ambient_occlusion;
	uint fog;
	uint gi_diffuse;
	uint gi_specular;
	uint moments_zeroth;
	uint moments;
	uint transmittance;
	// The forward pass's measurements, each a write index plus 1, and 0 when the frame does not count them (see
	// count_quad in material_forward.hlsli).
	uint quad_counts;
	uint shading_stats;
	// The screen-space or traced reflections, read when Frame_Constants.reflections says so (see material_forward.hlsli).
	uint reflections;
	// The aerial perspective volume, read when Frame_Constants.aerial says so (see fog_at.hlsli).
	uint aerial;
	// When the frame reads last frame's global illumination and reflections, the prepass's velocities and last frame's
	// depth, and otherwise 0 (see light_place in material_forward.hlsli).
	uint velocity;
	uint previous_depth;
	// The copy of the depth that the prepass leaves, at which the forward pass's impostors keep their pixels, or 0 for
	// none (see ps_impostor_forward in material_impostor.hlsli).
	uint scene_depth;
};
#define MATERIAL_PUSH Material_Push
#define MATERIAL_SCREEN_SHADOWS 1
#endif
#ifndef MATERIAL_SCREEN_SHADOWS
#define MATERIAL_SCREEN_SHADOWS 0
#endif
CN_PUSH_CONSTANTS(MATERIAL_PUSH, push);

// Matches ID_ENTITY_BITS and ID_ENTITY_MASK in lib/engine/render/renderer.odin: an ID buffer value has its entity
// in its low bits and its submesh above them.
static const uint ID_ENTITY_BITS = 25;
static const uint ID_ENTITY_MASK = (1u << ID_ENTITY_BITS) - 1;

// Matches Draw_Record in lib/engine/render/scene.odin: one indirect draw, by its draw ID. material is the byte offset
// of the draw's parameter block in the material table. mesh has the submesh's index above ID_ENTITY_BITS. first and
// count are the submesh's indices, or on the mesh shader path its meshlets. bound is how far the material's
// displacement may move a vertex, in meters, which the mesh shader path's culling adds to each meshlet's sphere. A
// draw with DRAW_PARTICLES draws its submesh once for each of its emitter's living particles, whose instances start at
// instance in frame.particle_instances (see docs/rendering/particles.md#mesh-particles). A draw with DRAW_INSTANCES
// draws its submesh once for each of its instance set's instances that its view sees, whose indices start at visible
// in frame.visible_instances (see docs/rendering/gpu-scene.md#instanced-meshes). A draw with DRAW_SELECTED has its
// meshlets' indices, from first, in frame.selected_meshlets, which select_meshlets.hlsl picked from its submesh's
// hierarchy (see docs/rendering/gpu-scene.md#mesh-shader-path).
static const uint DRAW_PARTICLES = 1;
static const uint DRAW_INSTANCES = 2;
static const uint DRAW_SELECTED = 4;
// A patch from the virtual shadow map's walk, whose edge bits snap its vertices (see material_patch.hlsli).
static const uint DRAW_SNAPPED = 8;
struct Draw_Record {
	uint instance;
	uint mesh;
	uint first;
	uint material;
	uint count;
	float bound;
	uint flags;
	uint visible;
};

// Matches Mesh_Record in lib/engine/render/scene.odin. meshlet_nodes is the trees over the meshlets' groups, which
// select_meshlets.hlsl walks. impostor is the impostor's atlas, impostor_size a frame's side in texels,
// impostor_sphere the sphere in the mesh's space that the atlas's frames see, and impostor_box_min and
// impostor_box_max the mesh's box in its space, whose outline the impostor's quad covers (see material_impostor.hlsli).
// A skinned entity's record (MESH_SKINNED) is its own: positions and attributes are the posed copies that
// skin_meshes.hlsl wrote this frame, and previous_positions is last frame's posed positions, which the velocities take
// (see docs/rendering/gpu-scene.md#skinned-meshes).
static const uint MESH_INDEX32 = 1;
static const uint MESH_UV1 = 2;
static const uint MESH_COLOR = 4;
static const uint MESH_SKINNED = 8;
// The mesh's meshlets and their vertices are in pages (see mesh_pages.hlsli): its pages are page_count entries of the
// page table from pages, and it has no meshlet buffers. Its positions, attributes and indices are its level 0, once
// that is resident.
static const uint MESH_PAGED = 16;
struct Mesh_Record {
	uint positions;
	uint attributes;
	uint indices;
	uint attribute_stride;
	uint flags;
	uint meshlets;
	uint meshlet_vertices;
	uint meshlet_triangles;
	uint impostor;
	uint impostor_size;
	uint meshlet_nodes;
	uint previous_positions;
	float4 impostor_sphere;
	uint pages;
	uint page_count;
	// Where the vertices start in positions and attributes, in bytes: 0 for a mesh's own buffers, and a page's streams
	// for a meshlet of a paged mesh, which load_cluster sets.
	uint positions_offset;
	uint attributes_offset;
	// One more than the index of the meshlets in the order that an instanced draw's range is of, 0 for none (see
	// mesh_level_order in lib/engine/render/residency.odin).
	uint meshlet_order;
	float3 impostor_box_min;
	float3 impostor_box_max;
};

// Match INSTANCE_TINTED and INSTANCE_LAYERS_SHIFT in lib/engine/render/scene.odin. The record's bits 8 to 15 are the
// decal layers of its entity's Decal_Receiver, each flipped in layer 0, so that a record without one is on layer 1.
static const uint INSTANCE_TINTED = 1;
static const uint INSTANCE_LAYERS_SHIFT = 8;

// Matches Instance_Record in lib/engine/render/scene.odin: the pose relative to the render origin as the rows of a
// 3x4 matrix, last frame's, and the entity's value in the editor's ID buffer. A mesh particle's instance has its
// color too, as unorm8, which scales its mesh's vertex colors, and an Instanced_Mesh_Renderer's its set's instances,
// whose poses are relative to its rows. A record with INSTANCE_TINTED has its entity's Tint in tint: the color times
// the intensity, and the alpha, which scale its mesh's vertex colors.
struct Instance_Record {
	float4 rows[3];
	float4 previous_rows[3];
	uint id;
	uint flags;
	uint color;
	uint instance_set;
	float4 tint;
};

// What a material's evaluate reads. position is relative to the camera, object_position is in the mesh's own space,
// and the directions are in the world.
struct Material_Inputs {
	float3 position;
	float3 object_position;
	float3 normal;
	// The tangent is along u. The bitangent, along v, is cross(normal, tangent.xyz) * tangent.w.
	float4 tangent;
	float2 uv0;
	float2 uv1;
	float4 color;
	// Toward the camera.
	float3 view;
	bool front_facing;
	// The frame's time in seconds, which wraps every hour. A displacement's previous pose takes last frame's.
	float time;
};

// What a material's displace reads (see docs/rendering/materials.md#vertex-displacement): a vertex before its offset, placed
// by its instance's pose. position is relative to the camera and the directions are in the world, as Material_Inputs
// has them. time is the frame's, or last frame's for the previous pose, so an offset that moves with time gives a
// velocity.
struct Vertex_Inputs {
	float3 position;
	float3 object_position;
	float3 normal;
	float4 tangent;
	float2 uv0;
	float2 uv1;
	float4 color;
	float time;
};

// Matches Shadow_View in lib/engine/render/shadows.odin: a shadow map's projection of positions relative to the
// camera, as the rows of its matrix, its rectangle of the atlas in UV (offset, scale), and the size of one of its
// texels: in meters for an orthographic view, at a distance of 1 m for a perspective one (perspective is 1). A virtual
// shadow map's level has its valid rectangle in UV (low, high) as rect, and page_origin, its first page in the level's
// absolute grid.
struct Shadow_View {
	float4 rows[4];
	float4 rect;
	float texel;
	uint perspective;
	int2 page_origin;
};

// What a shading model shades: the point, its normal after the material's normal map, and the direction to the camera.
struct Shading_Point {
	float3 position;
	float3 normal;
	float3 view;
};

// A light that reaches the point: the direction toward it, and its light there.
struct Light {
	float3 direction;
	float3 color;
};

// An area light that reaches the point (see docs/rendering/lighting-and-shadows.md#area-lights): its shape relative to the point, and its
// radiance after its range's window and its shadow, which a shading model multiplies by ltc_integral of its lobes.
// shape is LIGHT_QUAD, LIGHT_DISK or LIGHT_LINE. axis_x and axis_y are a quad's or a disk's half sizes, and axis_x a
// line's half length, with radius its radius, 0 for an ideal line, whose radiance is per meter of its width.
struct Area_Light {
	uint shape;
	float3 center;
	float3 axis_x;
	float3 axis_y;
	// Where a quad or a disk shines, unless it is two-sided.
	float3 normal;
	float radius;
	bool two_sided;
	float3 color;
};

// The light from everything else: diffuse, and along the reflection.
struct Indirect {
	float3 diffuse;
	float3 specular;
};

static const float PI = 3.14159265;

// world_position is a point's position relative to the render origin, which snaps to a grid of 1024 m, from its
// position relative to the camera. It stays where it is while the camera moves, and a pattern whose period divides
// 1024 m goes on without a seam when the origin moves (see docs/rendering/gpu-scene.md#gpu-scene).
float3 world_position(Material_Inputs inputs) {
	return inputs.position + frame.origin_offset.xyz;
}

float3 world_position(Vertex_Inputs v) {
	return v.position + frame.origin_offset.xyz;
}

// vertex_material_inputs gives a vertex as Material_Inputs, so that the nodes, custom HLSL and material functions of a
// graph's vertex offset read what they read in evaluate. There is no face yet, so it is the front, and the view is
// the direction from the vertex to the camera.
Material_Inputs vertex_material_inputs(Vertex_Inputs v) {
	Material_Inputs inputs;
	inputs.position = v.position;
	inputs.object_position = v.object_position;
	inputs.normal = v.normal;
	inputs.tangent = v.tangent;
	inputs.uv0 = v.uv0;
	inputs.uv1 = v.uv1;
	inputs.color = v.color;
	inputs.view = to_camera(v.position);
	inputs.front_facing = true;
	inputs.time = v.time;
	return inputs;
}

// frame_exposure scales the colors that the forward pass writes, so the scene is pre-exposed.
float frame_exposure() {
	return cn_buffer(frame.exposure).Load<float>(0);
}

// Cn_Texture is a material's texture parameter: its texture's bindless index, and the sampler that the texture asks for
// (see docs/content/kinds/textures.md#textures). The runtime writes both into the parameter block.
struct Cn_Texture {
	uint index;
	uint sampler;
};

#include "material_virtual.hlsli"

Texture2D<float4> cn_texture(Cn_Texture t) {
	return cn_texture(t.index);
}

// A texture whose slot has VIRTUAL_TEXTURE_BIT is virtual: its index names a record, and cn_texture does not apply (see
// material_virtual.hlsli).
bool cn_is_virtual(Cn_Texture t) {
	return (t.index & VIRTUAL_TEXTURE_BIT) != 0;
}

SamplerState cn_sampler(Cn_Texture t) {
	return cn_sampler(t.sampler);
}


#if MATERIAL_HIT
// At a ray's hit there are no derivatives: each sample takes one level, which the ray's cone picks (see
// load_hit_triangle). cn_hit_lod is the level for a texture of one texel; a texture's size adds to it.
static float cn_hit_lod = 0;

float cn_hit_level(Cn_Texture t) {
	uint width, height;
	if (cn_is_virtual(t)) {
		uint2 size = virtual_header(t.index & ~VIRTUAL_TEXTURE_BIT).size;
		width = size.x;
		height = size.y;
	} else {
		cn_texture(t).GetDimensions(width, height);
	}
	return max(cn_hit_lod + 0.5 * log2(float(width) * float(height)), 0);
}

float4 cn_sample(Cn_Texture t, float2 uv) {
	if (cn_is_virtual(t)) {
		return virtual_sample(t, uv, 0, 0, cn_hit_level(t), false);
	}
	return cn_texture(t).SampleLevel(cn_sampler(t), uv, cn_hit_level(t));
}

float4 cn_sample_grad(Cn_Texture t, float2 uv, float2 uv_dx, float2 uv_dy) {
	return cn_sample(t, uv);
}
#else
// cn_sample samples a material's texture with its sampler. A material samples through it, so a path that shades
// without derivatives gives its own, as hit shading does. A virtual texture takes the pixel's derivatives too, and its
// pixel writes the feedback for the pages that it wanted.
float4 cn_sample(Cn_Texture t, float2 uv) {
	if (cn_is_virtual(t)) {
		return virtual_sample(t, uv, ddx(uv), ddy(uv), 0, true);
	}
	return cn_texture(t).Sample(cn_sampler(t), uv);
}

// cn_sample_grad samples with the derivatives given, for a sample inside a loop or a branch, where the pixel shader's
// own derivatives are not defined.
float4 cn_sample_grad(Cn_Texture t, float2 uv, float2 uv_dx, float2 uv_dy) {
	if (cn_is_virtual(t)) {
		return virtual_sample(t, uv, uv_dx, uv_dy, 0, true);
	}
	return cn_texture(t).SampleGrad(cn_sampler(t), uv, uv_dx, uv_dy);
}
#endif

// cn_sample_level samples one mip, for a vertex shader, which has no derivatives, or a sample whose level the material
// chooses.
float4 cn_sample_level(Cn_Texture t, float2 uv, float level) {
	if (cn_is_virtual(t)) {
		return virtual_sample(t, uv, 0, 0, level, false);
	}
	return cn_texture(t).SampleLevel(cn_sampler(t), uv, level);
}

// normal_of_texel is the tangent-space normal in a texel of a two-channel normal map (BC5), which keeps x and y. A normal
// map's green points up the image, as glTF has it, and the tangent frame's y is along v, down the image, so y turns.
float3 normal_of_texel(float2 texel) {
	float2 xy = (texel * 2 - 1) * float2(1, -1);
	return float3(xy, sqrt(saturate(1 - dot(xy, xy))));
}

// cn_normal_map reads a tangent-space normal from a normal map whose green points up the image.
float3 cn_normal_map(Cn_Texture t, float2 uv) {
	return normal_of_texel(cn_sample(t, uv).xy);
}

float3 cn_normal_map_level(Cn_Texture t, float2 uv, float level) {
	return normal_of_texel(cn_sample_level(t, uv, level).xy);
}

float4 unpack_unorm8(uint c) {
	return float4(c & 0xff, (c >> 8) & 0xff, (c >> 16) & 0xff, c >> 24) / 255.0;
}

float3 transform_point(float4 rows[3], float3 p) {
	float4 v = float4(p, 1);
	return float3(dot(rows[0], v), dot(rows[1], v), dot(rows[2], v));
}

// The rows' rotation and scale turn a direction. A scale that is not uniform bends normals a little, which the passes
// do not correct.
float3 transform_direction(float4 rows[3], float3 d) {
	return float3(dot(rows[0].xyz, d), dot(rows[1].xyz, d), dot(rows[2].xyz, d));
}

// mirrored is whether the rows mirror, as a negative scale on one axis or on all three does: their determinant is
// negative. They turn a triangle's winding over then, so the vertex paths that draw a mesh give its corners in the other
// order, and its front stays its front (see docs/rendering/gpu-scene.md#mirroring-scales).
bool mirrored(float4 rows[3]) {
	return dot(cross(rows[0].xyz, rows[1].xyz), rows[2].xyz) < 0;
}

// transform_tangent turns a tangent by the rows, with its bitangent's sign in w. Rows that mirror turn the cross product
// of the normal and the tangent over, so the sign turns too, which leaves the bitangent along v.
float4 transform_tangent(float4 rows[3], float3 tangent, float bitangent_sign) {
	return float4(transform_direction(rows, tangent), mirrored(rows) ? -bitangent_sign : bitangent_sign);
}

// A mesh's vertex in its own space, as its buffers hold it.
struct Mesh_Vertex {
	float3 local;
	float3 normal;
	float3 tangent;
	float bitangent_sign;
	float2 uv0;
	float2 uv1;
	float4 color;
};

// mesh_index is the vertex at a corner of the mesh's index buffer.
uint mesh_index(Mesh_Record m, uint corner) {
	if (m.flags & MESH_INDEX32) {
		return cn_buffer(m.indices).Load(corner * 4);
	}
	uint word = cn_buffer(m.indices).Load((corner * 2) & ~3u);
	return (corner & 1) != 0 ? word >> 16 : word & 0xffff;
}

// read_vertex reads a mesh's vertex: its position, then its attributes, a normal and a tangent folded into the
// octahedron, uv0, and uv1 and a color when the mesh has them.
Mesh_Vertex read_vertex(Mesh_Record m, uint index) {
	Mesh_Vertex v;
	v.local = cn_buffer(m.positions).Load<float3>(m.positions_offset + index * 12);
	ByteAddressBuffer attributes = cn_buffer(m.attributes);
	uint base = m.attributes_offset + index * m.attribute_stride;
	v.normal = octahedral(snorm16(attributes.Load(base)));
	uint tangent_word = attributes.Load(base + 4);
	v.tangent = octahedral(unorm16(tangent_word) * 2 - 1);
	// The lowest bit of the tangent's second half is the bitangent's sign.
	v.bitangent_sign = (tangent_word & 0x10000) != 0 ? -1 : 1;
	v.uv0 = attributes.Load<float2>(base + 8);
	uint offset = base + 16;
	v.uv1 = 0;
	if (m.flags & MESH_UV1) {
		v.uv1 = attributes.Load<float2>(offset);
		offset += 8;
	}
	v.color = 1;
	if (m.flags & MESH_COLOR) {
		v.color = unpack_unorm8(attributes.Load(offset));
	}
	return v;
}

#include "ltc.hlsli"
#include "material_parallax.hlsli"

#endif
