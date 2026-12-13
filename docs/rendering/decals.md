# Decals

A `Decal` is a box that projects a decal material onto the opaque surfaces inside it: bullet holes, scorch marks, stains, painted signs. The renderer bins the boxes in the light clusters, and the forward pass paints each pixel's surface with the boxes that reach it before the light shades the surface, so the sun, the other lights, the probes and the indirect light all see the painted surface. Read [Lighting and shadows](lighting-and-shadows.md#lights-and-clusters) and [Materials: Domain](materials.md#domain) first.

**In this document:** [Decals](#decals) · [The component](#the-component) · [Receivers](#receivers) · [Decal materials](#decal-materials) · [Order and fades](#order-and-fades) · [Extraction](#extraction) · [The clusters](#the-clusters) · [The forward pass](#the-forward-pass) · [What does not see decals](#what-does-not-see-decals) · [Moving things](#moving-things) · [From scripts](#from-scripts) · [In the editor](#in-the-editor) · [Cost](#cost) · [Limits](#limits)

## Decals

A decal is not geometry. It adds no draw, no vertices and no pass of its own: it is a record, 96 bytes, that the forward pass reads for the pixels that its box covers. So one decal costs a few instructions for each pixel of its box, and a frame without decals pays one test and nothing else. The prepass does not see them (see [What does not see decals](#what-does-not-see-decals)).

```mermaid
flowchart LR
    ENT["Decal entities<br/>pose, box, order"] --> EXT["extract_decals<br/>cull, sort, records"]
    MAT["decal material blocks<br/>Decal_Params"] --> EXT
    EXT --> CL["cluster lights<br/>one bit for each decal that reaches a cluster"]
    CL --> FWD["forward<br/>apply_decals, then the lights"]
    REC["Decal_Receiver layers<br/>in the instance record"] --> FWD
```

## The component

`Decal` (`lib/engine/render/components.odin`, stable ID 61) is on the entity that places the box. Its `Transform` places it, turns it and scales it. It projects along its entity's +z, from its -z face to its +z face, so a surface that faces the decal's -z takes it fully, and the image's up is the entity's +y. To lay a decal on a floor, point its +z down.

| Field | Meaning | Default |
|---|---|---|
| `material` | A decal material, or an instance of one (see [Decal materials](#decal-materials)). 0, or a material that is not a decal, draws with the engine's default decal. | 0 |
| `extent` | The box's half sizes in meters along its x, y and z, before its entity's scale, which multiplies them. An extent of 0 or less on an axis draws nothing. | `[0.5, 0.5, 0.25]` |
| `opacity` | 0 to 1, multiplies the decal's coverage. | 1 |
| `order` | Which decal draws over which: the higher over the lower. | 0 |
| `layers` | A mask of the layers of surface that it paints (see [Receivers](#receivers)). | 1 |
| `max_angle` | In radians, how far a surface may turn from facing the decal before it takes none of it (see [Order and fades](#order-and-fades)). | 1.396 (80 degrees) |
| `depth_fade` | 0 to 1: the share of the box's half depth, at each face, over which the decal fades in and out along its projection. | 0.25 |

As a scene writes it, with its defaults:

```
component 61 Decal
	material = $00000000000000000000000000000000
	extent = [0.5, 0.5, 0.25]
	opacity = 1
	order = 0
	layers = 1
	max_angle = 1.396
	depth_fade = 0.25
```

A scene that leaves a field out gets its default (`DEFAULT_DECAL`). The editor's Add menu has Decal, under Rendering, and the scale gizmo resizes the box.

## Receivers

A mesh takes the decals whose `layers` share a bit with its own. `Decal_Receiver` (stable ID 62) gives a mesh its layers, as a mask of eight bits; an entity without one takes layer 1, and a `Decal` without a change paints layer 1, so by default every mesh takes every decal. Layers are for refusing: give a character `Decal_Receiver { layers = 2 }` and the marks on the walls, which are on layer 1, do not land on it, while a decal of its own with `layers = 2` does. A decal with `layers = 3` paints both.

```
component 62 Decal_Receiver
	layers = 1
```

- **In the record.** `Instance_Record.flags` holds the layers in bits 8 to 15, with bit 0 of the mask flipped (`INSTANCE_LAYERS_SHIFT`), so a record with no receiver, whose flags are 0, is on layer 1 and needs no write (see [GPU scene](gpu-scene.md#tints)). The mesh query reads `Decal_Receiver` as an optional term, and a chunk whose column changed rewrites its records, as a `Tint`'s does.
- **In the shaders.** The vertex shader turns the flags into `Varyings.marks`: bit 0 is the old untraced bit and bits 8 to 15 are the layers. The prepass writes `marks & 1`, as it wrote the untraced bit before.
- **What takes none.** Particles, ribbons and the view model have no layers: their `marks` clear them, a ribbon's whatever the `Decal_Receiver` of the entity that anchors it. **Patch surfaces take decals:** their draws are placed by their entity's instance, so its `Decal_Receiver` (or layer 1 without one) applies, and a decal over a terrain or a road paints it.

## Decal materials

A decal's look is a decal material: a `.material` file with `domain = decal` and a fixed list of parameters, which the cooker writes as one block (see [Content pipeline: Decal materials](../content/kinds/materials.md#decal-materials)). It paints its base color, emission, roughness, metallic and normal, each by its own texture and weight:

- **Coverage** is the decal's opacity, times its angle fade, depth fade and pixel fade, times the base color texture's alpha and the tint's alpha.
- **Base color and emission** move to the decal's by the coverage times `color_weight`. **Roughness and metallic** move by the coverage times `surface_weight`, to the parameter times the `surface` texture's green and blue.
- **The normal** is bent: the map's slopes along the decal's x and y are projected into the surface's plane and added to the surface's normal by the coverage times `normal_strength`. The result is written back into the surface's tangent space, which every light then reads.
- **A decal overwrites what is under it.** Each field moves toward the decal's value, not by an amount added to the surface's, and the decal's parameters have defaults: a `roughness` of 1, a `metallic` of 0 and no `emission`. A decal with a base color texture alone therefore also makes the surface it covers rough and non-metallic by `surface_weight` times the coverage, so it turns a polished metal into a dull non-metal, and it replaces a glow under it with no emission by `color_weight` times the coverage. To keep the surface's roughness and metallic, set `surface_weight = 0`. To tune them, set `roughness` and `metallic` and a `surface` texture as the decal's material should be. The emission has no weight of its own: it moves with `color_weight`, so a decal that must not cover a glow gives an `emission` and an `emissive` texture that match it, or leaves the covered pixels' alpha at 0.
- **Each field is conditional.** A shading model that has no `roughness` input leaves it alone, and the same for `metallic`, `emission`, `base_color` and `normal` (the generated `SHADING_HAS_*` defines). A decal over an unlit surface paints its color only.

A decal's block is written into the frame's material table, once for each material that the frame's decals name, and its textures are the whole textures, resident and not paged, with a clamped sampler. A decal whose texture is not resident yet draws nothing, and the frame says that a texture waits, so the table is made again until they come. A `Decal` with a material that is missing, or that is not a decal, draws with the engine's `decal.material`, which paints plain white; its block is shared.

A minimal decal material, which cooks without a compiler:

```
material 1
domain = decal
param base_color texture = $11112222333344445555666677778888
param roughness float = 0.9
```

## Order and fades

- **Order.** The frame's decals sort by `order`, then by entity, so the order is the same every frame, and each draws over the ones before it: a decal blends into what the earlier decals left. A script that spawns marks one after the other gives each a higher `order`, and a new one draws over an old one wherever they overlap.
- **The angle.** The coverage is multiplied by `saturate(cos * scale + bias)`, where `cos` is the cosine between the surface's interpolated vertex normal, before any normal map, and the decal's -z. It is 1 up to 75% of `max_angle` and falls to 0 at `max_angle`. A decal over the edge of a box therefore paints the top and the floor and leaves the side that is parallel to its projection alone, instead of smearing it. On a flat-shaded mesh the vertex normal is the face's, so the cut is exact; on a smooth mesh the normal turns across a face, and so does the fade, and a normal map does not change it. `max_angle` is clamped to 0.01 radians and pi: a `max_angle` of pi paints every surface in the box.
- **The depth.** The coverage falls to 0 at the box's two faces along the projection, over `depth_fade` of its half depth, so a surface that the box's face cuts through has no hard line.
- **The pixels.** A decal whose bounding sphere shows fewer than 4 pixels across fades out, and is gone below 2, so the far crowd of small decals costs nothing and does not shimmer.

## Extraction

`extract_decals` (`lib/engine/render/decals.odin`) runs for the camera's view, in `extract` before the material table uploads. For each `Decal` whose entity is not hidden it takes the presented pose (interpolated by the clock's alpha if the entity has a `Previous_Transform`), the box's axes and half sizes (`decal_axes`), and drops the decal if its box has no size, its bounding sphere is outside the frustum, its material is not ready or it shows fewer than 2 pixels. It writes a `Decal_Record` for each of the others, relative to the camera, sorted by order and entity, and uploads them in the frame's ring.

- **The cap.** At most `MAX_DECALS` (1024) decals draw in a view. With more, the ones with the lowest order are left out, and the renderer logs it once.
- **Views.** Only the camera's view has decals. The view model's view, the shadow views, the probes' faces, the ray scene and the editor's previews take `decal_count = 0`, so they pay nothing and see none (see [What does not see decals](#what-does-not-see-decals)).
- **No decals, no cost.** With none in view, the frame uploads no records, the cluster pass is not made for them (a frame with no lights and no probes makes no cluster pass at all), `Frame_Constants.decal_count` is 0, and the shader's loop is one compare. The bitmask buffer stays allocated once a frame has used it.

## The clusters

The cluster pass (`cluster_lights.hlsl`) bins decals as it bins the reflection probes (see [Reflection probes](lighting-and-shadows.md#reflection-probes)): a thread for each cluster tests each decal's oriented box against the cluster's box in view space (`box_reaches`, which the probes' test calls too), and writes a bit for each decal that reaches it. A cluster has `(count + 31) / 32` words, so the cluster's bits are in the order of the records, which is the draw order. The buffer lives in the `Renderer` (`Decals.masks`) and grows with the frame's size and the count of decals. A frame with decals and no punctual lights or probes still makes the clusters, and the pass writes only the bitmask.

## The forward pass

`apply_decals` (`decals.hlsli`) runs in `ps_forward` and `ps_impostor_forward`, after the material's `evaluate` and its masked clip and before the lights, so every light sees the painted `Surface`.

1. The pixel's cluster gives its bitmask. The pass loops over the set bits with `firstbitlow`, in the draw order.
2. For each, it skips a decal whose `layers` the mesh does not share, takes the world position into the box's space (`q`, from -1 to 1 along each axis), and skips a pixel outside it.
3. The coverage is the opacity times the angle fade times the depth fade, using the interpolated vertex normal (`inputs.normal`) for the angle, before any normal map.
4. The decal's texture coordinates are `q.xy * (0.5, -0.5) + 0.5`, with derivatives from the world position's screen derivatives projected on the box's axes, so the mip chain is right at grazing angles, and `SampleGrad` reads the textures. The index is non-uniform, and the loop has no derivatives of its own, which is why the derivatives are taken before the loop, for all of the quad's lanes.
5. It blends the fields (see [Decal materials](#decal-materials)).

## What does not see decals

A decal paints the opaque forward pass's surface, so what reads the surface elsewhere sees the surface without it:

- **The prepass.** Its normal, depth, velocity and roughness are the surface's. The ambient occlusion, the screen-space global illumination and the reflections' screen-space traces read them, so a decal's normal map or roughness changes the lights' look and not the occlusion or the reflection's blur.
- **Traced light.** The rays of the ray-traced global illumination, the ray-traced reflections and the shadows' ray-traced masks hit the surface as the ray scene shades it, which has no decals, so a hit that the screen does not show reads the surface's own color. A hit that the screen shows can take its light from last frame's lit scene, which has the decals (see [The screen's light on glossy hits](global-illumination.md#the-screens-light-on-glossy-hits)), as the screen-space techniques do. So a dark mark on the screen darkens the light that the surface under it bounces, and the bounce goes back to the surface's own color when the mark leaves the screen. The voxel cones' voxelization and the probes' captures, which draw views with `decal_count = 0`, take the same.
- **Transparent surfaces,** particles, ribbons, sprites, the fume and the view model. A decal does not paint a window, a leaf with a transparent material or a gun in the player's hands.
- **Previews.** A decal material has no preview of its own: a mesh that names one draws plain grey, as it does for any material that has no pipeline.

A masked material takes decals where it is not clipped. Impostors take them too, and a decal's box that reaches an impostor's quad paints the quad's pixels where it is opaque.

## Moving things

A decal places itself by its entity's pose, so a decal on a moving surface is a child of the thing that moves, and the engine's transform rules apply (see [Positions and transforms](../world/positions-and-transforms.md#transforms)):

- **Parent it.** With `Parent` and a `Local_Transform`, the child's `Transform` follows the parent's, and the box moves, turns and scales with it. The parent's scale multiplies the box's extent, so under a thin plate the decal's depth is thin too: give the decal a large extent along its projection to reach through.
- **Interpolation.** Presentation interpolates each entity by its own `Previous_Transform`, which the tick fills for the entities that have the component. A parent that moves in the fixed step is drawn between its last two poses, so a child without a `Previous_Transform` is drawn at its latest pose, a fraction of a tick ahead of its parent. Give a decal that is parented to a body that moves `component 4 Previous_Transform` in its prefab or scene, and it takes the same alpha as the thing under it.
- **Reparenting.** `entity:set_parent` keeps the world pose, so spawn the decal at the world point and then set the parent. A pooled decal that is spawned again gets its prefab's components, its pose and its settled `Previous_Transform`, and loses the `Parent` and `Local_Transform` that the last use gave it, so it shows at the new place from its first frame, with no streak from the old one (see [Prefabs: Pooling](../editor/prefabs.md#pooling)).
- **A hidden or released decal** draws nothing: the extractor skips an inactive entity as it does a mesh.

## From scripts

`Decal` and `Decal_Receiver` are exposed by the standard game (see [Scripting: API](../scripting/api.md)). A script can write a decal's `opacity`, `order`, `extent`, `layers`, `max_angle` and `depth_fade`, and not its material, which is an asset reference: a different look is a different prefab. A mark that fades out writes `opacity` each frame, and a mark spawned after another writes a higher `order`.

```luau
--!strict
-- A mark that stays, fades out and goes back to its pool.
local Mark = Behaviour.define("Mark", {
	seconds = Field.number(30),
	fade = Field.number(3),
})

function Mark:on_enable()
	self.left = self.seconds + self.fade
end

function Mark:on_marked(order: number)
	local decal = self.entity:get(Decal)
	if decal then
		decal.order = order
	end
end

function Mark:update(dt: number)
	self.left -= dt
	if self.left <= 0 then
		Pool.release(self.entity)
		return
	end
	local decal = self.entity:get(Decal)
	if decal and self.left < self.fade then
		decal.opacity = self.left / self.fade
	end
end

return Mark
```

The code that places the mark spawns it from the pool, along the surface's normal, and parents it if the thing moves:

```luau
-- A decal projects along its +z, into the surface: look along the normal's opposite.
local mark = Pool.spawn(prefab, point, Quaternion.look_rotation(-normal, vector.create(0, 1, 0)))
if hit_entity:has(RigidBody) then
	mark:set_parent(hit_entity)
end
order = (order + 1) % 1024
mark:send("marked", order)
```

The prefab is an entity with a `Transform`, a `Decal` and, for a mark on a thing that moves, a `Previous_Transform`.

## In the editor

A decal draws its box as debug lines, with an arrow from its -z face to its +z face, in the helpers (selected: orange; otherwise grey). It has an icon, since a decal writes no entity ID that a click could pick: a ring with a dot, which the pick reads like any icon. Decal materials open in the text editor. The Add menu's Decal places an entity with a `Decal` of the defaults. The viewport's lit scene draws decals; the debug views that show the prepass's outputs (normals, roughness) show the surface without them (see [Post-processing: Debug views](post-processing.md#debug-views)).

## Cost

Measured on an RTX 5090 at 1280 x 720, quality High, in the fps sample's range with the camera at the same place for each row, through the renderer's per-pass GPU timings (`profile.take_summary`, averaged over 239 frames, the run repeated once with the same numbers to within 1%):

| In view | `cluster lights` | `world` (the forward pass) |
|---|---|---|
| No decals | not made | 0.057 ms |
| 323 decals, of which 300 are 0.24 m ragged holes on the floor | 0.117 ms | 0.080 ms |
| 30 decals of 8 x 6 m stacked over one wall, at 50% opacity, so about a seventh of the screen evaluates 30 decals for each pixel | 0.015 ms | 0.127 ms |

The cluster pass's time follows the count of decals, since each cluster's thread tests every decal's box; the larger count was measured only up to 323. The forward pass's time follows the pixels that decals cover, times their count.

## Limits

- **1024 decals** in a view, the lowest orders left out.
- **No decal on a transparent surface,** a particle or the view model; no decal in a ray's hit shading, so one that the screen does not show is not in the indirect light or the reflections (see [What does not see decals](#what-does-not-see-decals)).
- **One decal material is 80 bytes** in the table and its textures are whole, so a very large decal atlas is resident in full.
- **The box is the projection.** A surface that the box's volume crosses twice, such as a thin wall, takes the decal on the side that faces the decal's -z, and on the far side only if `max_angle` is near pi: the far side's normal is +z, so its angle fade is 0 for any smaller `max_angle`. A box that must paint one side is placed with its depth in front of the wall, or with `layers` set.
- **Order is by number.** Two decals with the same `order` draw in the order of their entities, which is not the order that they spawned in once entities are reused: a game that spawns many sets `order`.
