# Materials

Shading models, materials as node graphs or HLSL, their permutations, instances, the runtime's material table and pipelines, and the editor's previews. The cooker's side is in [Content pipeline](../content/kinds/materials.md).

**In this document:** [Shading models](#shading-models) · [Material](#material) · [Parallax occlusion mapping](#parallax-occlusion-mapping) · [Vertex displacement](#vertex-displacement) · [Permutations](#permutations) · [Material instance](#material-instance) · [Runtime](#runtime) · [Material previews](#material-previews)

```mermaid
flowchart LR
    SM["Shading model<br/>lit.shading + lit.hlsl"]
    GRAPH["Material<br/>rock.material (graph)"]
    INST["Material instance<br/>rock_mossy.material_instance"]
    COOK["tools/cook<br/>codegen + DXC"]
    BLOB["Material blob<br/>shaders, parameter layout, defaults"]
    IBLOB["Instance blob<br/>parent GUID, values"]

    SM --> GRAPH
    GRAPH --> COOK --> BLOB
    INST -->|"parent"| GRAPH
    INST --> COOK --> IBLOB
```

A material is content from end to end: a shading model is two files, a material is a text file that the editor's graph editor writes, the cooker generates and compiles the HLSL, and the renderer loads the blob and makes pipelines from it. [Content pipeline](../content/kinds/materials.md#materials) has the file formats and the cook; this section has the design and the runtime.

## Shading models

A shading model is a lighting model, such as `Unlit` or `Lit` (metallic and roughness). It is two content files, so a game adds its own in its content root:

- `<name>.shading` declares it (see [Content pipeline](../content/kinds/materials.md#materials)): its surface inputs with their types and defaults, and its flag `no_lighting` (skip the light loop). Its name is the file's, such as `lit`.
- `<name>.hlsli`, beside it, implements it. It is an include, not an asset. The cooker generates the `Surface` struct and `default_surface()` from the declaration, and the file defines:

```hlsl
float3 shade_emission(Surface s);
float shade_opacity(Surface s);
// Unless no_lighting:
float3 shade_direct(Surface s, Shading_Point p, Light light);
float3 shade_area(Surface s, Shading_Point p, Area_Light light);
float3 shade_indirect(Surface s, Shading_Point p, Indirect indirect);
```

- **The engine's:** `lib/engine/content/shading/lit` (GGX specular with Smith visibility and Schlick's Fresnel, Lambert diffuse, linearly transformed cosines for area lights, and Karis's fit of the environment BRDF for indirect specular) and `unlit` (its color, as it is).
- **Area lights:** `shade_area` multiplies the light's radiance by `ltc_integral` of each of its lobes. A lobe is given by a 3x3 matrix's inverse: the identity for Lambert's diffuse, or `ltc_ggx`'s for Lit's specular (see [Area lights](lighting-and-shadows.md#area-lights)). A shading model with another specular fits its own tables as `tools/ltc_fit` does.
- **A tangent-space normal:** a shading model whose inputs include a `float3 normal` takes it in tangent space, and the template maps it to the world before shading. Its x is along `u`, its y along `v`, which goes down the image, and its z along the surface's normal, on the back of a two-sided surface and on a mesh that [its scale mirrors](gpu-scene.md#mirroring-scales) too. `cn_normal_map` and the Normal Map node give it from a normal map, whose green points up the image (see [Textures](../content/kinds/textures.md#textures)), so they negate y. A material that makes its normal from a height `h` writes `normalize(float3(-dh/du, -dh/dv, 1))`.
- **Emission** is radiance in the scene's linear units, the units of the lights' colors: a surface whose emission is 1 is as bright as a white surface lit by a directional light of 1 from straight on. The graph's Emission node gives it as a color at a brightness in stops, color × 2^EV, which is how the sample's glowing panel and a material instance keep a sane number; the `Emission` [debug view](post-processing.md#debug-views) shows the emission alone. Emission reaches bloom and the [global illumination](global-illumination.md#global-illumination) as any light in the scene does.
- The engine's forward template owns the light loop. For each directional light and each light in the pixel's cluster, it calls `shade_direct` with the light's color after its falloff and its shadow, or `shade_area` for an area light (see [Lights and clusters](lighting-and-shadows.md#lights-and-clusters)). Then it calls `shade_indirect`, and adds the emission. `Unlit` has `No_Lighting` and only emits.
- The indirect diffuse light is the [global illumination](global-illumination.md#global-illumination)'s, or without it the `Environment`'s [ambient light](sky.md#ambient-light) along the normal.
- The indirect specular light is along the reflection, at the mip for the surface's roughness (`shading_roughness`, 1 for a shading model without one). It comes in layers, each filling in where the one before it has nothing:
  1. With the `Screen` technique, on the camera's opaque surfaces, the [screen-space reflections](lighting-and-shadows.md#screen-space-reflections), by their weight.
  2. The [reflection probes](lighting-and-shadows.md#reflection-probes) of the pixel's cluster, where their boxes reach.
  3. Without the global illumination, and for every transparent surface, the sky's [cubemap](sky.md#specular-light).
  4. With the global illumination, on opaque surfaces, its specular light instead of the cubemap. The probes fade out over it on rough surfaces, so they keep its dynamic occlusion.

  A transparent surface never takes the global illumination's specular light or the screen-space reflections, which are the opaque surface's behind it. A reflection probe's capture takes the world probes' light, or the ambient light and the cubemap.
- The template scales the diffuse light by the [ambient occlusion](ambient-occlusion.md#ambient-occlusion)'s r and the specular light by its g, the two occlusions (see [What the rays trace](ambient-occlusion.md#what-the-rays-trace)), before it calls `shade_indirect`, except the screen-space reflections, which are occluded already. Its fit of the environment BRDF is the split sum's second term; the prefilter of the cubemap and of the probes is its first.
- The material graph's output node has one input for each surface input of its shading model. The cook link sends the shading models to the editor with the importers, so the editor shows the right inputs.
- Fog, exposure, the ambient occlusion and the shadow mask are applied by the template, not by shading models.

## Material

A material is a `.material` text file (see [Content pipeline](../content/kinds/materials.md#materials)). The editor's material editor writes its graph, as the editor writes scenes (see [Editor](../editor/material-editor.md#material-editor)). It has:

- **Settings:** the shading model, the blend mode (`Opaque`, `Masked`, `Transparent` or `Additive`, see [Transparency](transparency.md#transparency)), a transparent material's transparency (moment-based or sorted), the geometry (`mesh`, `patches` for a [patch surface](surfaces.md#materials-for-patches), `billboard` or `billboard_axis` for a mesh that faces the camera, see [Billboards](gpu-scene.md#billboards), or `ribbon` for particle ribbons, see [Ribbons](particles.md#ribbons)), two-sided, casts shadows, and the displacement bound (see [Vertex displacement](#vertex-displacement)).
- **Parameters:** scalars, vectors, colors, textures and static switches, each with a name, a default and a group for the editor.
- **The graph:** nodes and links (see [Content pipeline](../content/kinds/materials.md#material-graphs)). Nodes include math, texture samples, parameters, time, world position (relative to the render origin, see below), object position (in the mesh's own space), vertex attributes, static switches, material functions (`.material_function` assets, graphs that a node calls) and a custom HLSL node.

The cooker turns the graph into an HLSL function, `Surface evaluate(Material_Inputs inputs)`, and compiles it into each pass's template. A material's `evaluate` can also be HLSL written after a `---` line of the file, which is how the built-in materials exist. `evaluate` reads its parameters from the generated `params`, and its static switches as defines; a graph's switch nodes are decided when each variant generates its source, so they need no defines.

**World position.** `Material_Inputs.position` is relative to the camera, which is what the passes need, but a pattern made from it would slide with the camera. The World Position node gives `world_position(inputs)`: the position relative to the render origin, `inputs.position + frame.origin_offset`, which stays put while the camera moves and keeps `f32`'s precision, because the origin is within 1.5 cells of the camera. The origin snaps to 1024 m, so a pattern whose period divides 1024 m has no seam when it moves; any other pattern jumps there. In a preview, the origin is the mesh's middle.

**No raw stage inputs.** Generated code reads attributes only through `Material_Inputs`, and samples textures only through `cn_sample`, so a material does not depend on how its inputs are made. `Material_Inputs` has no derivatives: each path gives `cn_sample` its own.

- **In a pixel shader,** `cn_sample` is `Sample`, with the hardware's derivatives of its UV.
- **At a ray's hit,** which has no derivatives, it takes the level of the ray's cone (see [Hit shading](ray-scene.md#hit-shading)). A material's own HLSL that calls `Sample` or `ddx` still compiles there, but its derivatives mean nothing.
- **A path that shades in compute,** such as the [visibility buffer](lighting-and-shadows.md#visibility-buffer) that was measured, gives the derivatives of a 2x2 quad of threads. They are exact only where one triangle covers the quad, because the derivatives of a UV that a material computes cannot be found from the inputs alone.

## Domain

A material has a domain: `surface`, which draws a mesh, or `decal`, which a [`Decal`](decals.md#the-component) projects onto the surfaces in its box. The domain is `Material_Domain` in the material's blob (`Material_Blob.domain`), and a file that does not name it is a surface. A decal material is a fixed block of parameters, `Decal_Params`, so it has no shading model, no variants and no pipelines, and the cooker compiles no shader for it (see [Content pipeline: Decal materials](../content/kinds/materials.md#decal-materials)). The renderer reads its block into the frame's material table, as a surface material's, and the forward pass evaluates it for each pixel in the box (see [Decals](decals.md#the-forward-pass)).

A decal draws with its material's block if the blob's domain is `decal`, whether the `Decal` names the material or an instance of it. A `Decal` that names a surface material draws with the engine's default decal instead, because a surface material's block has another layout. A mesh that names a decal material has no pipeline for it and draws plain grey. The editor's text check of an unsaved decal material (`cook_preview`) reports the text's errors and writes its block to the preview area.

## Parallax occlusion mapping

The Parallax Occlusion node (`cn_parallax`, in `material_parallax.hlsli`) gives a flat surface relief: a height map marched along the view, so that each pixel samples its textures where the view ray meets the relief, not where it meets the face.

- **The height map** is a `mask` texture (see [Content pipeline](../content/kinds/textures.md#textures)) whose red channel is 1 at the surface and 0 at the node's `scale` below it, in UV units. The node takes the map, the UV, the scale and the steps, and gives the UV that the pixel sees and the height there, which a material feeds to its texture samples and can use to pick colors or darken crevices.
- **The march** goes from the surface down in equal layers, as many as `steps` where the view is edge on and a quarter of that head on, at most `PARALLAX_MAX_STEPS` (64), and interpolates between the last two layers for where the ray crossed the relief. It samples with the pixel's derivatives of the UV taken before the march (`cn_sample_grad`), since the march's steps differ between neighbouring pixels, which would break the implicit derivatives inside the loop.
- **Depth is not moved.** The forward pass tests depth `Equal` against the prepass, so a per-pixel depth offset would have to be written by both and would turn early depth off. The relief therefore changes what a pixel samples, and through the prepass's normal what it shades, but not the silhouette, and not where a shadow falls on it. The node runs in the prepass too, so the normal map and the opacity mask follow the relief.
- The sample's bricks material (`samples/mygame/content/materials/bricks.material`) is a graph that uses it, on the Cornell box's short box, with a height map that `just sample-textures` writes.

## Vertex displacement

A material can move its vertices: waves, wind, a height map. It defines `float3 displace(Vertex_Inputs v)`, which gives an offset in meters in the world, in HLSL after the `---` line, or as a graph with a Vertex Offset node (`vertex_output`), whose nodes run in the vertex shaders.

- **`Vertex_Inputs`** is the vertex before its offset, placed by its instance's pose: `position` relative to the camera, `object_position` in the mesh's space, `normal`, `tangent`, both UV sets, the color, and `time`. `world_position(v)` gives the position relative to the render origin, as it does for `Material_Inputs`.
- **Both poses.** `finish_vertex` (`material_vertex.hlsli`) adds `displace` to the vertex at this frame's pose and time, and again at last frame's pose and `Frame_Constants.previous_time`, so an offset that moves with time gives a velocity, and temporal AA follows a wave. Every vertex path goes through it: vertex pulling, the mesh shaders, the billboards and the patch surfaces, so the prepass, the shadow maps and the forward pass agree. An [impostor](gpu-scene.md#impostors) has no displacement.
- **In a graph,** the vertex offset's nodes read `Material_Inputs` made from the vertex (`vertex_material_inputs`), so the same nodes, custom HLSL and material functions serve both; a material function that both outputs reach is generated once for each stage. A texture sample takes its first mip, since a vertex shader has no derivatives. The View Direction, Front Facing, Fresnel and Parallax Occlusion nodes read what only a pixel has, and reaching one from the Vertex Offset is an error on that node. The Time node reads `inputs.time`, which is the frame's in evaluate and the pose's in the offset.
- **Culling.** The material's `displacement_bound` setting is how far the offset may reach, in meters. Culling adds it to each item's sphere after the instance's scale (`Cull_Item.bound`), and the mesh shader path adds it to each meshlet's sphere (`Draw_Record.bound`) and skips the normal cone test, since the offset may turn a meshlet. A material that leaves it 0 may vanish at the frustum's edge when it moves far.
- **Limits.** The offset is in the vertex, so the prepass normal is the mesh's unless the material gives one: a wave lights right only with an analytic normal through the shading model's `normal` input. Ray-traced shadows trace the mesh as it is, without the offset. The levels of detail pick by the mesh's own errors, which the offset does not change. The blob flag `Displaces` marks such a material.

## Virtual textures

A material's texture parameter may be virtual (see [Assets](assets.md#virtual-textures)): its slot of the parameter block holds a record's index with `VIRTUAL_TEXTURE_BIT` set, and a sampler whose wrap is Clamp. `cn_sample`, `cn_sample_grad`, `cn_sample_level` and the normal map functions branch on that bit, so a material's HLSL and graph are the same for both kinds, and a texture that is not virtual takes one branch more. The code is `material_virtual.hlsli`.

- **The level** is the sampler's: from the UV's gradients times the record's size, with the anisotropy that the texture's sampler takes under the quality's cap (the short axis' level, or the long axis over at most 8), or the level that `cn_sample_level` gives, or the ray's cone's at a hit. The texture's wrap (repeat, clamp or mirror) is applied to the UV first, since the sampler clamps. A nearest mip filter takes the nearest level, and a linear one the two around it, blended. The record's `sampler` word carries the wrap, the mip filter and the anisotropy.
- **A page** is found with one read of the table for each level, by the UV. A page that is not resident is replaced by the coarser one that covers it, which the walk finds with a read for each level, at most `MAX_VIRTUAL_LEVELS` (12) and ending at the root, which is resident while the texture is. A level from the tail on is the tail texture, sampled with the same gradients. A trilinear sample is two levels, so up to two table reads, a walk each if pages are missing, and two samples.
- **The sample** maps the UV into the page's tile of the atlas, past the border of 4 texels, and calls `SampleGrad` on the atlas array with the gradients in the level's texels over the atlas's size, so the sampler's anisotropic filter takes its taps along the footprint. The atlas has one mip, so the gradients only set the footprint. A footprint must stay in the page's border: its long axis is cut to `VIRTUAL_FOOTPRINT` (7) texels of the level, which is 3.5 texels each way and half a texel of bilinear, so an anisotropy of 8 at a short axis of 1 texel is the most that filters inside a page, and a slanted view that needs more is sharper than the texture's sampler would give it.
- **The feedback.** In the forward and the transparent pixel shaders (`cn_feedback_begin`), one pixel of each 4x4 block, a different one each frame (`Frame_Constants.texture_frame`), writes the pool's feedback: `InterlockedMax` of 1 into the entry of each page that it used, the root excepted, and of a priority into the entry of a page that it wanted and found absent. The priority is the float `2^(levels short)`, the number of levels from the wanted page to the page that it used, so a pixel that sees four levels of detail missing outranks one that sees one, and its bits are above 1. A view that writes none has `texture_feedback` 0: the shadow views, the voxel views, the reflection probes' faces, the previews and the hit shading, which see the pages that the camera's pixels asked for. The passes that write it declare it (`declare_texture_feedback`): the world pass and the transparent ones.
- **Cost.** A virtual sample is a record read, a table read for each level (two for a trilinear sample) and a texture sample for each, against one texture sample. The feedback adds up to two atomics for one pixel in sixteen. A pass that samples virtual textures declares the records, the table and the atlases read (`declare_texture_pool_reads`), as `declare_scene_draws`, the previews and the hit shading do.

## Permutations

The cooker compiles each material for each pass and each vertex path:

| Axis | Values |
|---|---|
| Pass | `Forward`, `Prepass` (depth, normals, velocity, roughness), `Depth` (shadow maps), and `Hit`, the compute entry `cs_hit` that evaluates an opaque or masked material of meshes at ray hits (see [Hit shading](ray-scene.md#hit-shading)) |
| Vertex path | Vertex pulling, and for the opaque passes the mesh shader path's `as_cluster` with `ms_forward`, `ms_prepass` and `ms_depth` (see [GPU scene](gpu-scene.md#mesh-shader-path)) and the impostor path's `vs_impostor_*` with `ps_impostor_*`, as the passes `Impostor_Forward`, `Impostor_Prepass` and `Impostor_Depth` (see [Impostors](gpu-scene.md#impostors)); for a billboard, vertex pulling alone (see [Billboards](gpu-scene.md#billboards)); or for a `patches` material the patch path alone (see [Surfaces](surfaces.md#patches)) |
| Static switches | Each combination that the material or an instance uses |

- One generated source holds every pass, each by its entry points (see [Content pipeline](../content/kinds/materials.md#materials)). DXC keeps only what each pass's outputs need: the depth pass of an opaque material has no pixel shader and no material code.
- The cooker names each generated source by its hash, which covers what it includes, so identical permutations compile once, and a source that an earlier cook compiled is not compiled again.

## Material instance

A `.material_instance` names its parent (a material or another instance) and overrides parameters. Changing a parameter changes data, never shaders.

- **Static switches** can be overridden in an instance. The override selects another permutation of the parent material. The cooker compiles each permutation that some instance uses, once, under the hash of its generated HLSL, so instances that set the same switches share it.
- A material's blob holds every permutation that its instances use. A new instance that sets switches no other instance set cooks the material again.
- A dynamic instance cannot change static switches at runtime, because that would need a permutation that was never cooked.
- The editor shows how many permutations each material has, so a material whose instances set many combinations of switches is easy to see.

A material's parameters are cooked, so they do not change at runtime. What changes at runtime is an entity's `Tint` (see [GPU scene](gpu-scene.md#tints)): its color times its intensity, and its alpha, scale the vertex color that a material reads through `inputs.color`. A material that multiplies its base color by `inputs.color`, as the default material does, shows a hit flash, a pulse or a team color without another material.

## Runtime

- **One table.** Each frame uploads a table with a block for each material or instance that it draws (`Material_Table`, in `lib/engine/render/materials.odin`). A block holds the parameters in the layout that the material's blob gives, with each texture's bindless index written: the resident texture, or the default for its parameter (white, black or a flat normal) until it is resident. After the index is the bindless index of the sampler that the texture asks for. Each draw record holds its block's offset.
- **Samplers.** A texture asks for its sampler in its `.meta` file's `[sampler]` section (see [Textures](../content/kinds/textures.md#textures)): its wrap, its filter, its mip filter and its anisotropy, which the cooked texture keeps. `texture_sampler` (`lib/engine/render/samplers.odin`) makes each sampler that a texture asks for at its first use, one for each combination, and textures that ask for the same one share it. The quality's `texture_anisotropy` caps the anisotropy (see [Quality](quality.md)). A new cap destroys the samplers, and the next frame's table makes them again. Nearest filtering takes no anisotropy. A default texture uses the default sampler: linear, with linear mips, repeating, with no anisotropy.
- **Pipelines by material.** The renderer creates the pipelines of each material and switch combination that a draw needs, one for each pass, from the material's blob, at most `MAX_MATERIAL_PIPELINES` combinations. With mesh shaders, an opaque material has mesh pipelines for its opaque passes too (see [GPU scene](gpu-scene.md#mesh-shader-path)), and an opaque material of meshes has the impostor passes' pipelines, which cull no faces (`Material_Pipeline.impostor_path`, see [Impostors](gpu-scene.md#impostors)). Instances with the same switches share them. A two-sided material culls no faces. A mesh that its scale mirrors draws with the same pipelines (see [GPU scene](gpu-scene.md#mirroring-scales)). The forward pipeline tests depth `Equal` and does not write it. With `Ray_Query`, a material with a hit pass also has its compute pipeline (`Material_Pipeline.hit`), which drawing does not wait for.
- **The default material.** A submesh without a material, or whose material cannot draw (not cooked, or without the variant that its instance needs), draws with the engine's default material, `lib/engine/content/materials/default.material`.
- **Bins.** Culling writes each visible draw into the bin of its pipeline. Each bin is one indirect draw with a count buffer (see [GPU](../gpu/gpu-driven-and-mesh-shaders.md#gpu-driven-rendering)).
- **Hot reload.** A new material blob updates its pipelines with `update_graphics_pipeline`, so the old shaders draw until the new ones compile. A new instance blob rewrites its parameter block. Both come through `asset.poll` (see [Content pipeline](../content/blobs-and-loading.md#loading)).
- **Missing pipelines.** A bin whose material's pipelines are not all compiled yet (`gpu_pipeline_status` is not `Ready`) draws with a substitute in its blend mode, so its mesh shows while its shaders compile: `placeholder.material` for an opaque or masked material, `placeholder_transparent.material` for a transparent one, moment-based or sorted, and `placeholder_additive.material` for an additive one, in `lib/engine/content/materials`. A bin of patches draws with the default surface material. The placeholders have no parameters, so they read nothing of the draws' blocks, which stay the material's. The renderer loads a substitute the first time that a bin waits for its own pipelines. The frame chooses once (`bin_draws`), so a bin's prepass and forward pass draw the same surface, and the frame after its pipelines compile, the bin draws with them. A mesh shader bin whose substitute has no mesh pipelines, a transparent bin of patches, and a bin whose substitute has not compiled either draw nothing, which is the backend's rule for every pipeline.

## Material previews

The editor's material editor shows the material on a mesh. The game renders it with the renderer, as a second kind of view, into a second shared target. The preview therefore uses the same shaders, shading models and passes as the game.

- **Its own scene.** A preview does not draw the world. It draws one preview mesh with the material, lit by one directional light from over the camera's shoulder and the default ambient light, with the material's prepass and forward pipelines, then tone maps it with the output pass, through the frame's lookup table. It is not pre-exposed (`Post.unit_exposure`) and has no bloom. The mesh is one of the engine's, a sphere, a cube or a plane, each 1 m across (`lib/engine/content/models/preview.gltf`, `render.preview_mesh`), or a mesh asset. Its records are relative to its camera, which orbits the mesh's middle. It has no shadows, no clusters, no fog, no GI and no temporal passes, so it keeps no history.
- **In the frame's graph.** `Frame_Desc.previews` gives the previews that a frame draws (`render.Preview_Desc`): the target, the material, the mesh and the camera. `draw_frame` adds each one's passes to its graph: a copy of its records into the renderer's preview buffers, which the shaders read from their starts, its prepass, its forward pass and its output pass. A preview without its mesh or its material clears its target to the background.
- **Complete.** `draw_frame` sets a preview's `complete` when its mesh was resident, its pipelines were compiled or failed (`gpu_pipeline_status` is not `Compiling`, since a failed pipeline does not change until its shader does), its textures were resident and the lookup table was baked, so the game draws it again until it shows the material as it is.
- **Its own shared target.** Each preview has a set of shared textures and a fence, named and paced as the viewport's are (see [GPU](../gpu/presentation.md#presentation) and [Editor](../editor/viewport.md#viewport)): `<name>.preview<id>.g<generation>.texture0..4`, with IDs below `gpu.MAX_PREVIEW_TARGETS` (4). `gpu_preview_target` gives the game a target's texture for a frame, at most `gpu.MAX_PREVIEW_SIZE` (1024) on each side, and `gpu_release_preview_target` releases it.
- **Many meshes.** A preview can instead draw many meshes, each with its own pose and materials, framed so that all of them show, as a prefab's picture does (`Preview_Desc.items`, in `preview_items.odin`). Its draws go in runs by pipeline, the opaque first, with a pass that blends what is transparent over them. It draws at most 1,024 meshes, the largest first, and 2,048 submeshes. `prefab_preview_items` reads them from a prefab's cooked flat entities, in which an inactive entity draws nothing, and a material slot with nothing in it is the default material. It is complete when each mesh is resident or has failed, and each pipeline and texture is ready. What only such a thumbnail made resident can go with `residency_release_baked`, and what the world also uses stays.
- **A copy.** `Preview_Desc.capture` asks the backend for a copy of the target once the preview is complete, with that ticket, and `captured` says that it had room, as a [thumbnail](../content/daemon-and-operations.md#thumbnails) does. It draws in a texture of its own in place of a shared target, which needs a reader's acknowledgements.
- **Only when needed.** The game's editor package (`editor.previews`, which the game's frame puts in `Frame_Desc.previews`) draws a preview when its material, its mesh, its camera or its size changes, until it is complete, and every frame while its material reads the time (the blob's `Reads_Time`). It draws at most one in each frame, in turn, and none whose target the editor may still be reading.
- **Editor link messages:** `Open_Preview` with the preview's ID, the material or instance GUID and whether to load the unsaved blob, `Preview_Settings` with the mesh, the orbit camera and the size, `Close_Preview`, and `Preview_Target` from the game with the shared target's name and generation. The editor acknowledges each frame that it copies with `Preview_Acknowledged`, which the host handles. The editor's side is in [Editor](../editor/material-editor.md#material-editor).
- **Unsaved changes.** The preview shows a graph that the user has not saved. The editor sends the graph's text to the cook daemon in a `Cook_Preview` message on the cook link. The daemon cooks it under the material's GUID into a separate preview area of the cache, `build/dev/content/preview/<guid>.blob`, and once a cook has succeeded, the editor opens the preview again with `unsaved`, so the game loads the preview's material from there (`asset.preview_blob`). The game checks the blob's time each frame while the preview is open, and a new one makes the renderer update the preview's own pipelines, which draw the old shaders until the new ones compile. The game's material changes only when the file is saved. A preview of an instance shows its cooked blob.
- **UI documents.** A preview can instead draw a UI document for the [UI editor](../editor/ui-editor.md#the-games-side): `Preview_Desc.ui` is a hook that draws into a UI layer at the target's size, which the output pass puts over the background, with no mesh and no material.
- **Time:** materials read the frame's time as `Frame_Constants.time`: seconds since the host started, wrapped every hour so that a float keeps its precision.
