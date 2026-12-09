// Culls the frame's draw items against each view's frustum: the camera's, the view model's, then each shadow view's
// (see docs/rendering/gpu-scene.md#gpu-scene). Each visible one goes into its bin of that view: an indirect draw whose draw ID is
// its own index, and the draw record at that index, which the material's vertex shader reads. An item on the mesh
// shader path writes a mesh draw instead, of an amplification group for each MESHLETS_PER_GROUP of its meshlets, which
// cull them (see material_mesh.hlsli). An item with an impostor draws as its mesh up to where the impostor takes over,
// and its impostor's item past it, by the camera's level of detail in every view (see
// docs/rendering/gpu-scene.md#impostors). An instanced item is drawn once for each of its set's instances that
// cull_instances.hlsl listed in the view (see docs/rendering/gpu-scene.md#instanced-meshes). A dispatch row is a view.
#include "cinnabar.hlsli"
#include "occlusion.hlsli"
#include "virtual_pages.hlsli"

// Matches Cull_Constants in lib/engine/render/scene.odin. The items, the bins' first draws and the views are in the
// upload ring, at these offsets of its buffer.
struct Cull_Constants {
	uint item_count;
	uint items;
	uint items_offset;
	uint instances;
	uint arguments;
	uint draws;
	uint counts;
	uint bin_offsets;
	uint bin_offsets_offset;
	uint views;
	uint views_offset;
	uint bin_count;
	uint mesh_arguments;
	// The patch surfaces' records and patches, which select_patches.hlsl and cull_patches.hlsl take.
	uint surfaces;
	uint surfaces_offset;
	uint surface_count;
	uint patches;
	uint patch_counts;
	uint patches_read;
	uint patch_counts_read;
	// The camera's offset from the render origin, and its level of detail (see Frame_Constants.lod_scale), which pick
	// between a mesh and its impostor.
	float4 camera;
	float lod_scale;
	float lod_near;
	// cull_instances.hlsl's counters: the count of each of each set's lists in each view, then at instance_ranges
	// words, where they start.
	uint instance_counters;
	uint instance_views;
	uint instance_ranges;
	// The frame's Occlusion_Constants in the upload ring, without occlusion culling 0, and the first view of the
	// dispatch: a dispatch row is the view after it by the row's number.
	uint occlusion;
	uint occlusion_offset;
	uint view_first;
	// The camera's tally (see Cull_Stats in lib/engine/render/occlusion.odin): its draws, early and late, and its
	// items that the depth pyramid hides.
	uint stats;
	// What select_meshlets.hlsl picked for each ITEM_HIERARCHY item: its range of the selected meshlets, from the
	// eighth byte, whose count is SELECTION_NONE for an item that tests all of its meshlets.
	uint selections;
	// The virtual shadow map's levels, which the early dispatch's rows skip: they cull after the page table is written, in
	// a dispatch of their own.
	uint view_skip;
	uint padding;
};
CN_PASS_CONSTANTS(Cull_Constants, cull);

// Matches Cull_View in lib/engine/render/scene.odin. The planes are relative to the camera, which is offset from the
// space of the view's instances: a point is inside when dot(plane.xyz, p) + plane.w >= 0 for every one. A view's draws
// start at first_draw. A shadow view draws only the items that cast shadows. The view model's view draws only the view
// model's items, which are relative to the camera, and every other view leaves them out.
// Matches VIEW_CAMERA in lib/engine/render/scene.odin: the camera's view is the first.
static const uint VIEW_CAMERA = 0;
// Matches FIRST_SHADOW_VIEW in lib/engine/render/scene.odin.
static const uint VIEW_FIRST_SHADOW = 2;
static const uint VIEW_CASTERS = 1;
static const uint VIEW_MODEL = 2;
// A view of the voxel cones' voxelization, which picks its own level of detail.
static const uint VIEW_VOXELS = 16;
struct Cull_View {
	float4 planes[6];
	float4 offset;
	uint first_draw;
	uint flags;
	// A virtual shadow map's level, which culls against the pages that it draws (see virtual_view_reaches_draws): 0 for
	// another view.
	uint virtual_table;
	uint virtual_page;
};

// Matches Cull_Item in lib/engine/render/scene.odin: one submesh of one instance, its bin, and its bounding sphere in
// the mesh's space. first and count are its indices, or on the mesh shader path its meshlets. bound is how far the
// material's displacement may move a vertex, in meters, which grows the sphere after the instance's scale. An item
// with ITEM_IMPOSTOR or ITEM_HAS_IMPOSTOR has its mesh's sphere in lod_sphere, and its impostor's error.
static const uint ITEM_CASTS_SHADOWS = 1;
static const uint ITEM_VIEW_MODEL = 2;
static const uint ITEM_MESH_PATH = 4;
// A patch surface's item, whose draws cull_patches.hlsl writes.
static const uint ITEM_SURFACE = 8;
// A billboard's item, which turns about its instance's position (see billboard_rows in material_vertex.hlsli).
static const uint ITEM_BILLBOARD = 16;
// An impostor's item, which draws past where it takes over, and a mesh's item with an impostor, which draws up to it.
static const uint ITEM_IMPOSTOR = 32;
static const uint ITEM_HAS_IMPOSTOR = 64;
// A particle ribbon's item, whose draw ribbon_build.hlsl writes, and a mesh particles' item, whose draws
// particle_meshes.hlsl writes.
static const uint ITEM_RIBBON = 128;
static const uint ITEM_PARTICLES = 256;
// An Instanced_Mesh_Renderer's item, whose entry is its set's and list its set's list that it draws.
static const uint ITEM_INSTANCED = 512;
// An item whose meshlets select_meshlets.hlsl walked the hierarchy of.
static const uint ITEM_HIERARCHY = 1024;
// A cached shadow view draws only the live items, those of a dynamic caster near the camera, over its slot's copy of the
// cache, and a cache view draws every other item into the cache. Match VIEW_LIVE, VIEW_BAKED and ITEM_LIVE in
// lib/engine/render/scene.odin.
static const uint VIEW_LIVE = 32;
static const uint VIEW_BAKED = 64;
static const uint ITEM_LIVE = 4096;
bool view_takes_live(uint view_flags, bool live) {
	return ((view_flags & VIEW_LIVE) == 0 || live) && ((view_flags & VIEW_BAKED) == 0 || !live);
}
struct Item {
	uint instance;
	uint mesh;
	uint first;
	uint count;
	uint material;
	uint bin;
	uint flags;
	uint submesh;
	float4 sphere;
	float bound;
	float impostor_error;
	uint entry;
	uint list;
	float4 lod_sphere;
};

// Matches ID_ENTITY_BITS in lib/engine/render/renderer.odin.
static const uint ID_ENTITY_BITS = 25;
// Matches MESHLETS_PER_GROUP in lib/engine/render/scene.odin.
static const uint MESHLETS_PER_GROUP = 64;
// Match DRAW_INSTANCES, DRAW_INSTANCE_SHIFT, INSTANCE_LISTS, INSTANCE_GROUP_ROW and MAX_MESH_GROUPS in
// lib/engine/render/scene.odin.
static const uint DRAW_INSTANCES = 2;
static const uint DRAW_SELECTED = 4;
static const uint DRAW_INSTANCE_SHIFT = 8;
// Matches SELECTION_NONE in lib/engine/render/meshlet_select.odin.
static const uint SELECTION_NONE = 0xffffffffu;
static const uint INSTANCE_LISTS = 9;
static const uint INSTANCE_GROUP_ROW = 32768;
static const uint MAX_MESH_GROUPS = 1u << 22;

// Matches Instance_Record in lib/engine/render/scene.odin.
struct Instance_Record {
	float4 rows[3];
	float4 previous_rows[3];
	uint id;
	uint flags;
	uint2 padding;
	float4 tint;
};

bool item_visible(Item item, Cull_View view, out float3 center, out float radius);

[numthreads(64, 1, 1)]
void cs_main(uint3 id : SV_DispatchThreadID) {
	if (id.x >= cull.item_count) {
		return;
	}
	uint view_index = cull.view_first + id.y;
	if (view_index >= VIEW_FIRST_SHADOW) {
		view_index += cull.view_skip;
	}
	Cull_View view = cn_buffer(cull.views).Load<Cull_View>(cull.views_offset + view_index * sizeof(Cull_View));
	Item item = cn_buffer(cull.items).Load<Item>(cull.items_offset + id.x * sizeof(Item));
	if ((item.flags & (ITEM_SURFACE | ITEM_RIBBON | ITEM_PARTICLES)) != 0) {
		return;
	}
	if ((view.flags & VIEW_CASTERS) != 0 && (item.flags & ITEM_CASTS_SHADOWS) == 0) {
		return;
	}
	if (((view.flags & VIEW_MODEL) != 0) != ((item.flags & ITEM_VIEW_MODEL) != 0)) {
		return;
	}
	if (!view_takes_live(view.flags, (item.flags & ITEM_LIVE) != 0)) {
		return;
	}
	// With occlusion culling (see occlusion.hlsli), the camera's opaque items are split between its early view, which
	// draws an item whose slot was visible last frame, and the late view, which draws one that the depth pyramid shows
	// and the early view did not draw, and keeps each slot that the pyramid shows for next frame. The other items draw
	// in the early view.
	bool culls_occlusion = (view.flags & (VIEW_EARLY | VIEW_LATE)) != 0;
	Occlusion_Constants o = (Occlusion_Constants)0;
	if (culls_occlusion) {
		o = load_occlusion(cull.occlusion, cull.occlusion_offset);
		if (item.bin >= o.opaque_bins) {
			culls_occlusion = false;
			if ((view.flags & VIEW_LATE) != 0) {
				return;
			}
		}
	}
	uint instances = 1;
	uint flags = 0;
	uint visible = 0;
	float3 center;
	float radius;
	if ((item.flags & ITEM_INSTANCED) != 0) {
		// Its set's list in the view, which cull_instances.hlsl culled, by occlusion too.
		uint at = ((item.entry * cull.instance_views + view_index) * INSTANCE_LISTS + item.list) * 4;
		instances = cn_buffer(cull.instance_counters).Load(at);
		if (instances == 0) {
			return;
		}
		flags = DRAW_INSTANCES;
		visible = cn_buffer(cull.instance_counters).Load(cull.instance_ranges * 4 + at);
	} else if (!item_visible(item, view, center, radius)) {
		return;
	} else if (culls_occlusion && (view.flags & VIEW_EARLY) != 0) {
		if (!slot_was_seen(o, item.instance)) {
			return;
		}
	} else if (culls_occlusion) {
		if (sphere_occluded(o, center, radius, 0)) {
			cn_rw_buffer(cull.stats).InterlockedAdd(8, 1);
			return;
		}
		mark_slot_seen(o, item.instance);
		if (slot_was_seen(o, item.instance)) {
			return;
		}
	}
	if (view_index == VIEW_CAMERA || (view.flags & VIEW_LATE) != 0) {
		cn_rw_buffer(cull.stats).InterlockedAdd((view.flags & VIEW_LATE) != 0 ? 4 : 0, 1);
	}
	// An item whose hierarchy was walked tests the meshlets that the walk picked, in its range of the frame's list. The
	// walk is the camera's, so a voxelization view tests every level's meshlets for its own.
	uint first = item.first;
	uint count = item.count;
	if ((item.flags & ITEM_HIERARCHY) != 0 && (view.flags & VIEW_VOXELS) == 0) {
		uint2 selection = cn_buffer(cull.selections).Load2(8 + id.x * 8);
		if (selection.y != SELECTION_NONE) {
			first = selection.x;
			count = selection.y;
			flags |= DRAW_SELECTED;
		}
	}
	uint slot;
	cn_rw_buffer(cull.counts).InterlockedAdd((view_index * cull.bin_count + item.bin) * 4, 1, slot);
	uint index = view.first_draw + cn_buffer(cull.bin_offsets).Load(cull.bin_offsets_offset + item.bin * 4) + slot;
	uint groups = (count + MESHLETS_PER_GROUP - 1) / MESHLETS_PER_GROUP;
	if ((item.flags & (ITEM_MESH_PATH | ITEM_INSTANCED)) == (ITEM_MESH_PATH | ITEM_INSTANCED)) {
		// The meshlets along z and the instances along x and y, as many as a dispatch may have, and the count of
		// instances in the flags, which tells as_cluster where the last row ends.
		instances = min(instances, MAX_MESH_GROUPS / max(groups, 1));
		flags |= instances << DRAW_INSTANCE_SHIFT;
		uint rows = (instances + INSTANCE_GROUP_ROW - 1) / INSTANCE_GROUP_ROW;
		cn_rw_buffer(cull.mesh_arguments).Store4(index * 16, uint4(index, min(instances, INSTANCE_GROUP_ROW), rows, groups));
	} else if ((item.flags & ITEM_MESH_PATH) != 0) {
		// Draw_Mesh_Indirect_Args: draw ID, then the amplification groups.
		cn_rw_buffer(cull.mesh_arguments).Store4(index * 16, uint4(index, groups, 1, 1));
	} else {
		// Draw_Indirect_Args: draw ID, vertex count, instance count, first vertex, first instance.
		cn_rw_buffer(cull.arguments).Store4(index * 20, uint4(index, item.count, instances, 0));
		cn_rw_buffer(cull.arguments).Store(index * 20 + 16, 0);
	}
	// Draw_Record: instance, mesh with the submesh above ID_ENTITY_BITS, first, material, then count, the bound, the
	// flags and an instanced draw's list.
	cn_rw_buffer(cull.draws).Store4(index * 32, uint4(item.instance, item.mesh | (item.submesh << ID_ENTITY_BITS), first, item.material));
	cn_rw_buffer(cull.draws).Store4(index * 32 + 16, uint4(count, asuint(item.bound), flags, visible));
}

// item_visible is whether a view draws an item: its sphere, moved by its instance's rows, is in the view's frustum, and
// an item with an impostor, or an impostor's, is the one of the two that the camera draws. It gives the sphere, relative
// to the camera, which occlusion culling tests.
bool item_visible(Item item, Cull_View view, out float3 center, out float radius) {
	center = 0;
	radius = 0;
	Instance_Record instance = cn_buffer(cull.instances).Load<Instance_Record>(item.instance * sizeof(Instance_Record));
	float4 sphere_center = float4(item.sphere.xyz, 1);
	float3 p = float3(dot(instance.rows[0], sphere_center), dot(instance.rows[1], sphere_center), dot(instance.rows[2], sphere_center)) - view.offset.xyz;
	// The largest scale of an axis, a column's length, scales the radius.
	float3 scales = instance.rows[0].xyz * instance.rows[0].xyz + instance.rows[1].xyz * instance.rows[1].xyz + instance.rows[2].xyz * instance.rows[2].xyz;
	float scale = sqrt(max(scales.x, max(scales.y, scales.z)));
	// Each view draws a mesh or its impostor as the camera does, so a shadow is the shape that the camera sees.
	if ((item.flags & (ITEM_IMPOSTOR | ITEM_HAS_IMPOSTOR)) != 0) {
		float4 mesh_center = float4(item.lod_sphere.xyz, 1);
		float3 to_mesh = float3(dot(instance.rows[0], mesh_center), dot(instance.rows[1], mesh_center), dot(instance.rows[2], mesh_center)) - cull.camera.xyz;
		float distance = max(length(to_mesh) - item.lod_sphere.w * scale, cull.lod_near);
		bool far = item.impostor_error * scale / distance * cull.lod_scale <= 1;
		if (far != ((item.flags & ITEM_IMPOSTOR) != 0)) {
			return false;
		}
	}
	radius = item.sphere.w * scale + item.bound;
	// A billboard's sphere turns about the instance's position, so the sphere about that position that holds it.
	if ((item.flags & ITEM_BILLBOARD) != 0) {
		p = float3(instance.rows[0].w, instance.rows[1].w, instance.rows[2].w) - view.offset.xyz;
		radius = (length(item.sphere.xyz) + item.sphere.w) * scale + item.bound;
	}
	center = p;
	for (uint i = 0; i < 6; i++) {
		if (dot(view.planes[i].xyz, p) + view.planes[i].w < -radius) {
			return false;
		}
	}
	return view.virtual_table == 0 || virtual_view_reaches_draws(view.planes, view.virtual_table, view.virtual_page, p, radius);
}
