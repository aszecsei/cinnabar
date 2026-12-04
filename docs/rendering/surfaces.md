# Surfaces

Patch surfaces: a world-space rectangle that the GPU draws as grid patches, fine near the camera and coarse far from it, with holes, shaped by its material's displacement. Water and terrain are both one of these. Read [GPU scene](gpu-scene.md) and [Materials: Vertex displacement](materials.md#vertex-displacement) first.

**In this document:** [Surfaces](#surfaces) · [Selection](#selection) · [Shadows](#shadows) · [Patches](#patches) · [Holes](#holes) · [Materials for patches](#materials-for-patches) · [Collision](#collision) · [Layers](#layers) · [In the frame](#in-the-frame) · [Limits](#limits)

## Surfaces

A mesh's level of detail comes from its own simplification errors, which a flat plane has none of, and a mesh is as large as its file. A lake or a terrain needs a surface that is dense where the camera is and coarse where it is not, that stays in the world (a shoreline, a hole for a cave, an island), and that can be any size. That is a `Surface_Renderer` (`lib/engine/asset/format/components.odin`, since physics reads it too, stable ID 51):

| Field | Meaning |
|---|---|
| `size` | Its extent in meters along its entity's x and z, about its position |
| `material` | A material with `geometry = patches` (see [Materials for patches](#materials-for-patches)), or the engine's default surface material |
| `hole_mask` | A `mask` texture over the rectangle: the surface has a hole where it reads 0 (see [Holes](#holes)); 0 for none |
| `cell` | The finest quad's size in meters (`DEFAULT_SURFACE_CELL`, 1 m, when 0) |
| `height_range` | How far below and above its plane the material's displacement reaches, in meters, for culling |
| `cast_shadows` | Whether its patches draw into the shadow maps |
| `height_map` | The height texture that its material displaces by, reading 0 at `height_range.x` and 1 at `height_range.y`, which a `Height_Field` collider reads (see [Collision](#collision)); 0 for none |
| `layer_map` | A `data` texture of four layers' weights that its material blends, which the Landscape tool paints (see [Layers](#layers)); 0 for none |

Its entity's `Transform` places it, and it has a slot in the [GPU scene](gpu-scene.md#gpu-scene) like a `Mesh_Renderer`, so the render origin, last frame's pose, the entity ID and picking work as for a mesh. The surface is one draw item (`Cull_Item` with `ITEM_SURFACE`), whose draws the GPU adds: `lib/engine/render/surfaces.odin` holds the records and the passes.

## Selection

The surface is a quadtree. Its root is a square of `SURFACE_PATCH_QUADS` (16) finest cells times 2^(levels − 1), at the rectangle's least corner, with as many levels as it takes to cover the longer side, at most `MAX_SURFACE_LEVELS` (12). Each node is a patch of 16 × 16 quads of its level's cell, `cell × 2^level`.

`select_patches.hlsl` walks the tree each frame, one group of `SURFACE_GROUP_SIZE` (256) threads a surface, level by level through two queues in group memory, after Strugar's continuous distance-dependent level of detail:

- Level 0's range, `Surface_Record.range0`, is the distance at which a finest cell covers `SURFACE_CELL_PIXELS` (8) pixels, `cell × lod_scale / 8`, where `lod_scale` is the camera's pixels per meter at a distance of 1 over `Quality.lod_error` (see [Quality](quality.md#quality)), so a lower quality draws coarser patches. It is at least a patch, and at most what keeps every level's ring of patches within the item's reserved draws. Level L's range is `range0 × 2^L`.
- A node of level L splits while its box, the square between the surface's heights, is nearer the camera than level L − 1's range; a node outside the rectangle is dropped; the rest are the frame's patches. A node that the queues cannot hold draws as it is.
- The camera is `camera_local`, the camera in the surface's space, which the CPU computes from the instance's rows, so a turned or scaled surface selects right.
- Selection is by the camera only, with no frustum test, as the meshlets' levels are, so every view but the virtual shadow map's levels draws the same patches, and the prepass and the forward pass agree (see [Shadows](#shadows)).
- The walk writes each surface's patches, `x | y << 12 | level << 24`, into a persistent buffer of `MAX_SURFACES` (16) × `MAX_SURFACE_PATCHES` (2048), and their count. `select_patches_reference` is the same walk on the CPU, for the tests.

`cull_patches.hlsl` then runs a thread for each patch, surface and view, after `cull_draws.hlsl`: it tests the patch's box, moved by the instance and grown by the material's displacement bound, against the view's planes, honours the casters' and the view model's rules, and takes the next draw of the surface's item's bin of that view, exactly as a mesh's item does, writing an indirect draw of `SURFACE_PATCH_VERTICES` (1536) vertices and a `Draw_Record` whose `first` is the packed patch and whose `mesh` is the surface's record. The item reserves `MAX_SURFACE_PATCHES` draws in its bin (`bin_sizes`), so the frame's draw buffers have room, and `draw_scene_view` draws the bin as any other.

## Shadows

The [virtual shadow map](lighting-and-shadows.md#caching)'s levels do not take the camera's patches, since a camera that moves would change what its cached pages hold. Once the page table is written, a second walk, `select shadow patches` (`select_patches.hlsl` with `Cull_Constants.shadow_levels`), picks their patches by texels, as the levels' own cut picks meshlets (see [Streaming](lighting-and-shadows.md#streaming)), into `shadow_patches` and `shadow_patch_counts`:

- **The split:** a node splits while its child's cell, at the instance's scale, is more than `SURFACE_CELL_PIXELS` (8) texels of the finest level whose drawn pages the node's box, grown by its own size on each side, reaches. A node that reaches no drawn page is dropped. A box over 8 pages on a side tests tiles of 8x8 pages, whose bits each surface's group builds in group memory, so a large node does not count as reaching every page of a level that draws any. The cut follows only the pages that draw, not the camera, so a cached page keeps its shape.
- **Balance:** the grown box keeps the tree 2:1 balanced: a box inside another reaches no finer level.
- **Edges:** each patch has four bits above its level, from bit 28 of the packed patch, for its -x, +x, -z and +z edges, set where the neighbour across the edge is coarser: where its parent's neighbour does not split.
- **Culling and drawing:** `cull virtual shadow patches`, after the levels' draws are culled, runs `cull_patches.hlsl` over the walk's patches for the levels' views, and keeps the patches that reach a page that draws; the camera's dispatch skips the levels. Its draws have `DRAW_SNAPPED`, whose vertices have no camera morph: the odd vertices of an edge with a coarser neighbour snap onto the even ones, so the levels meet without a crack.
- **Fallback:** a frame without the walk's buffers draws the levels with the camera's patches and morph.
- **Edits:** the surface item's signature (`surface_signature`, in its `list`) hashes the `Surface_Renderer`'s fields, whether the hole mask is resident, and the versions of the height map, the hole mask and the layer map, so a Landscape stroke, which a live asset carries (`asset.set_live`), or a recook is a [change of casters](gpu-scene.md#caster-tracking), and both shadow caches drop the pages under the whole surface.
- `select_patches_shadow_reference` is the same walk on the CPU, for the tests in `surface_shadows_test.odin`: the cut does not follow the camera and covers only the pages that draw, the tree is balanced with its edge bits where the neighbour is coarser, and an edit is a change of casters.

## Patches

A patches material's vertex shaders build their vertices in `material_patch.hlsli`, which `material_vertex.hlsli` includes in place of `load_vertex` under `MATERIAL_PATCHES`:

- A vertex is a corner of a triangle of a quad of the grid, without an index buffer, so the draw is 16 × 16 × 6 vertices. Its position is in the surface's space, on the plane.
- **The morph.** Toward the far end of its level's range, from `SURFACE_MORPH_START` (0.7) of it, the grid's odd vertices slide onto their even neighbours, which are the next level's grid, by the vertex's own distance from the camera. Two patches of different levels then meet without a crack: the finer one's edge has become the coarser's. The morph moves the vertex on the plane before the displacement, so it holds for any displacement, since both levels displace the same point.
- The vertex then goes through `finish_vertex`, as a mesh's does: the instance's pose, and the material's `displace` at both poses (see [Vertex displacement](materials.md#vertex-displacement)). The patch's frame is the surface's x, its z and up: `normal` is up and `tangent` is x with a bitangent of z, so a tangent-space normal's x and y are along the surface's x and z. `uv0` is 0 to 1 across the rectangle, `uv1` is the position relative to the render origin on the plane over 1024 m, and the color is white.
- The `Meshlets` and `Lod_Depth` [debug views](post-processing.md#debug-views) color patches as they color meshlets: each in a color of its own, and by level.

## Holes

The hole mask is a `mask` texture over the rectangle, `uv0`'s space, cooked with `[mip_map] kernel = box` (see [Content pipeline](../content/kinds/textures.md#textures)), so that a mip's texel is the share of its finest texels that are not holes, and reads 0 only where every one is. A quad reads the mask's mip of its level at its middle, so a quad of a coarse level is a hole only where every finest cell under it is, with a mask of one texel for each finest cell; a mask of another size is read at the nearest footprint. A quad that is a hole gives its triangles' vertices a NaN position, which the rasterizer does not draw. Hole edges are therefore the finest cells' edges. The default is the white texture, which has no holes.

## Materials for patches

A material draws patches when its `.material` says `geometry = patches` (see [Content pipeline](../content/kinds/materials.md#materials)). The cooker compiles its passes from the patch vertex path and leaves out the mesh shader path's entries, and the blob has the `Patches` flag, which `Material_Pipeline.patches` carries. A patches material on a `Mesh_Renderer` draws with the default material, and a mesh material on a `Surface_Renderer`, or no material, draws with the engine's default surface material (`lib/engine/content/materials/default_surface.material`), flat and grey.

A patches material shapes the surface with `displace`, usually along up: the sample's `water.material` sums three waves of the time on the position relative to the render origin, with wavelengths that divide 1024 m so the origin's moves leave no seam, and gives each pixel the waves' analytic normal; its `terrain.material` raises the vertices by a height map and takes the normal from the map's slope. The map is a 16-bit PNG that cooks as a `height` texture, `R16_Unorm` (see [Content pipeline](../content/kinds/textures.md#textures)), so its steps are 30 m / 65535 and neither the vertices nor the normal show terraces. Transparent, two-sided and masked materials all draw patches: the transparent passes use the same vertex path. The material editor previews a patches material as one patch a meter across at the mesh's place, whatever shape is chosen.

The sample's `surfaces.scene`, which F7 cycles to, is a lake with an island: a water surface with a hole over a terrain surface, 256 m across, with textures that `just sample-textures` writes. The terrain collides by its height map, with a hole on the island's west flank, and a crate falls onto the island.

## Collision

A `Collider` whose `shape` is `Height_Field`, on the surface's entity, collides as the surface's `height_map`: a physics height field over the rectangle, from `height_range.x` where the map reads 0 to `height_range.y` where it reads 1, placed by the entity's `Transform` (see [Physics: Shapes](../physics/design.md#shapes)). The collider is defined by the map and the range, not by the material, whose `displace` is HLSL that the CPU cannot run: a material that displaces by the same map, from the same range, as the sample's `terrain.material` does with `height_scale` and `height_range = [0, 30]`, collides where it draws. The field has a sample at each corner of the finest cells, read as the vertex shader reads the map at the finest level. The hole mask's holes are holes in the collision a cell smaller than the drawn ones, since the backend removes the triangles that touch a hole's sample: a sample is a hole only where each of the four cells around it is, so the ground that is drawn always collides. A recooked map or mask, or a change of the `Surface_Renderer`, makes the collider again.

The editor's Landscape tool sculpts the height map and paints the hole mask in the viewport, and the game draws and collides with each stroke before the maps are saved (see [Editor: Landscape](../editor/landscape.md)).

## Layers

A terrain's material can blend layers by the weights of a `data` texture, an RGBA8 texture whose red, green, blue and alpha are four layers' weights, over the rectangle in `uv0`. The `Surface_Renderer`'s `layer_map` names it, which the editor's Landscape tool paints (see [Editor: Landscape](../editor/landscape.md#layers)), and the material samples the same texture, as it displaces by the same height map. The sample's `playground_terrain.material` blends grass, dirt, rock and snow by its weights, divided by their sum, and puts rock on steep slopes. The weights' meaning is the material's: the engine only carries the texture.

## In the frame

- `build_scene` writes a surface's instance record as a mesh's, then its `Surface_Record` and its item, with its material's block and pipeline, the hole mask's bindless index or the white default's, and a sphere of its rectangle and its height range. After the bins are sorted, each record names its item.
- `add_scene_passes` sizes the draw buffers by the draws of a view, the bins' counts with the surfaces' reservations, and adds `select patches` after `update scene` and `cull patches` after `cull draws`, both with the culling's constants (`Cull_Constants`), which name the surfaces' records in the upload ring and the patches buffers.
- `Frame_Constants.surfaces` and `surfaces_offset` give the patch vertex shaders the records.

## Limits

- A surface is not in the ray tracing acceleration structure, so a traced shadow mask does not see it as a caster; it receives traced shadows, since the mask is from the depth buffer, and it casts and receives mapped shadows. The global illumination's rays pass through it; the prepass marks its patches, so the [ambient occlusion](ambient-occlusion.md#what-the-rays-trace) counts it as an occluder within its radius.
- Its collision is a height field of its `height_map`, at most 4097 samples a side, and holes in it are a cell smaller than the drawn ones. A material that displaces by anything but that map collides where the map says, not where it draws, and navmeshes leave a height field out.
- It draws on the vertex-pulling path only: no mesh shaders, no vertex reuse, and no per-triangle culling of holes, which cost their vertex work.
- Hole edges are the finest cells' edges.
- A height map terraces at its texels' steps: 1/65535 of its scale for a `height` texture, which is 16 bits a texel, and 1/255 for an 8-bit one, such as a `mask` texture, which is visible on large or tall terrain. A `height` texture is not compressed, so it is four times the size of a `mask` texture.
- Selection is by the camera, so a shadow map of the atlas far from it draws coarse patches there, as the meshlets do. The virtual shadow map's levels cut by their texels instead, but a surface that wants more than `MAX_SURFACE_PATCHES` patches in their cut stops refining, and which nodes get the room is not deterministic.
- A height map's virtual texture pages that stream in change its displacement without a new version, so the shadow caches do not drop the pages under them.
- A node at the queues' limit draws coarse; `range0`'s cap keeps a surface within it in the common case.
