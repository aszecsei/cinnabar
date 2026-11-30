# Fumes

Local volumes of smoke, steam and dust: a `Fume_Renderer` places a fume asset, a sequence of frames of density, at its entity's Transform, and plays it by its own clock. Read [Content: Fumes](../content/kinds/fumes.md#fumes) first for the asset and its blob. The design follows IO Interactive's Smolder (SIGGRAPH 2026). Its differences are in [Where it differs from Smolder](../content/kinds/fumes.md#where-it-differs-from-smolder).

A compute pass marches each pixel's ray through the volumes, between the moments pass and the transparent pass of [moment-based transparency](transparency.md#transparency). So a volume draws behind, in front of and through glass and sprites, with no sort. Each sample takes the frame's lights with the world's shadow maps, and the screen's GI or the ambient light through the volume's baked occlusion. The air and the fog in front of it dim it (see [The light](#the-light)). In this phase, a wave marches one volume, and a volume casts no shadows. A selected renderer shows its box.

**In this document:** [Fumes](#fumes) · [The component](#the-component) · [Time](#time) · [The pool](#the-pool) · [Records and tiles](#records-and-tiles) · [The march](#the-march) · [The composite](#the-composite) · [Views](#views) · [Limits](#limits)

## Fumes

`lib/engine/render/fumes.odin` holds the runtime, in `Renderer.fumes`. Each frame, `begin_fumes` does these things in the frame's own view:

1. It steps each renderer's clock.
2. It asks for the sequence of each renderer.
3. It copies the frames that are not in the pool yet.
4. It writes the view's records and tiles.

It runs in `draw_view` after `begin_clouds` and before the lights are uploaded, so the lights that cast the volumes' shadows can be flagged before the upload. Later in the frame, `add_transparency_passes` adds the [march](#the-march), which reads the records, the tiles and the pool.

- **Slots.** Each renderer that has a fume has a slot, keyed by its entity, as a particle system has. There are at most `MAX_FUMES` (256) slots. A renderer without a fume has none, so one that gets a fume again starts from its `time`. A slot holds what its clock started from and the time that it has played. A renderer that is despawned, that loses its component or that goes inactive frees its slot. A renderer that the editor hides keeps its slot and stands still. When every slot is in use, a new renderer does not play, which is logged once.
- **Sequences.** The renderers of one fume share one sequence. Each sequence holds the fume's asset loaded, and its frames' places in the pool. At most `MAX_FUMES` sequences are asked for at once. A sequence leaves in the first frame that no renderer asks for it. Its ranges go back to the pool, and its asset is unloaded.
- **What leaves goes first.** `begin_fumes` first finds the slots and sequences that the renderers keep, and lets the others go, before a new renderer takes a slot or a new sequence takes ranges. So a renderer or a fume that comes in the frame that another goes can take what that one gave back.
- **A blob that does not load** is tried again after `RESIDENT_RETRY_FRAMES` (60) frames, as an asset that cannot be made resident is.

## The component

**`Fume_Renderer`** (59) places a fume at its entity's Transform:

| Field | What it is | Default |
|---|---|---|
| `fume` | The asset. Without one, or until its frame is in the pool, the renderer draws nothing. | none |
| `time` | Seconds into the sequence at which it starts. While `paused`, the time at which it stays. | 0 |
| `paused` | Shows the frame at `time`. A cutscene that keys `time` on a paused renderer scrubs it. | off |
| `rate_scale` | Scales the rate at which the sequence plays. 0 means 1. | 1 |
| `density` | Multiplies the asset's extinction. 0 means 1. | 1 |
| `tint` | Multiplies the asset's albedo. 0 means white. | white |
| `cast_shadows` | Whether the lights' shadow views of the volumes march it. | on |

- **The defaults** are the component's registered default, `DEFAULT_FUME_RENDERER`. A scene writes only the fields that differ from it. The rules "0 means 1" and "0 means white" hold for a value that a scene or a script writes.
- **The entity's scale** scales the volume. The extinction stays per meter of the world, so a larger volume is denser across. A renderer whose scale is about 0 on an axis draws nothing.
- **Scripts** see the fields through `script.expose`, with the same default (see [Scripting: API](../scripting/api.md#the-entity-and-component-view)). The asset is hidden, as every asset field is. So a smoke gadget is a prefab with the component, whose asset ends with `clear`. A script spawns the prefab, and later despawns it.
- **The editor** shows the fields with no code of its own. The asset field takes the assets of the `fume` kind. A selected renderer draws the box of every frame of its sequence, once the renderer has loaded its fume (see [Editor: Viewport](../editor/viewport.md#viewport)). The outliner gives the entity the fume's icon.

## Time

A slot's clock gives a time in the sequence: the renderer's `time` plus the time that the slot has played. The frame that the time shows is `floor(time × rate)`, by the asset's end rule:

| End | After the last frame |
|---|---|
| `loop` | The first frame again. |
| `hold` | The last frame. |
| `clear` | No frame, as after a burst. A clock that stops at the end shows none either: the end is checked by the duration as well as by the frame's number, since `count / rate × rate` can round to below `count`. |

- **What steps.** The slots step by `Frame_Desc.delta`, the game's simulation time, as the particles do (see [Particles: Time](particles.md#time)). So volumes stand still in the editor's Edit mode and while the game is paused, and step with Step Frame.
- **Playing in the editor.** While `delta` is 0, the renderers in `Frame_Desc.playing` step by the host's time since the last frame instead, at most `MAX_FUME_DELTA` (0.1 s). The editor gives its selection, so a selected volume plays in Edit. A render out's fixed clock is the host's time then (see [Frame: The clock](frame.md#the-clock)), so each run gives the same frames.
- **The rate.** A slot plays `delta × rate_scale` seconds of the sequence in a frame. A loop keeps its time within one turn. A sequence that ends stops counting at its end.
- **Paused.** A paused renderer shows the frame at `time`, and its slot's played time is 0. When it plays again, it starts from `time`.
- **Starting again.** A new asset, a new value of `time` or a new version of the asset's blob starts the slot again, at the renderer's own `time`. So a recook restarts every renderer that places the fume.
- **No blend between frames.** A slot shows one frame. A game at 60 frames a second shows each frame of a sequence at 30 frames a second twice.
- **A time** below 0, or that is not a number, is 0.

## The pool

One buffer, `FUME_POOL_BYTES` (256 MiB), holds the frames of the sequences that the renderers ask for. It is made when the first sequence takes a place in it. It does not count toward `Quality.residency_budget`, as the other pools' pages do not.

- **Places.** When a sequence starts, each frame of its first mip that has density takes a range of the pool for its decompressed block: its groups, its bricks, their ranges and its occlusion. The ranges are in units of `FUME_POOL_ALIGN` (16 bytes), by first fit. A frame without density takes none. The sequence takes a range for every frame, or for none.
- **A sequence that is refused** draws nothing, and it is logged once. A new version of its blob always tries it again. Its reason decides what else does:

  | Reason | Tried again |
  |---|---|
  | Its frames do not fit the pool's free ranges. | When another sequence gives back its ranges. |
  | Its blob is not a fume's, a frame is larger than `MAX_FUME_FRAME_BYTES` (8 MiB) decompressed, or a frame is not the one that its table names (see the copy, below). | Only with a new version. |
  | The pool could not be made. | After `RESIDENT_RETRY_FRAMES`, or once the pool is made for another sequence. |
- **The copy.** The frame's own view has a `fume copy` pass. It copies the frames that wait for the pool, in the order of the sequences and their frames, up to `FUME_COPY_BYTES` (4 MiB) of decompressed bytes in a frame, and as many as the upload ring has room for. A larger frame copies alone. So a long sequence takes several frames to be whole. The ring is 16 MiB a frame on D3D12, and the rest of the frame shares it, so a sequence with a frame of more than `MAX_FUME_FRAME_BYTES` is refused when it is placed, rather than wait for room that never comes.
  - Each frame decompresses on the job threads into the upload ring.
  - Its block's checksum is checked first, and its groups against its record after the decompression (`format.fume_frame_parts`).
  - A frame that fails the checks refuses its sequence, which is logged once.
- **Commits.** A frame is resident only once the frame that copies it executes (`on_executed`). A frame that does not execute leaves its frames to copy again. A renderer draws the frame that its clock is at from the frame after its copy, in every view.
- **Ranges are used again at once.** A range that a sequence gives back can take another frame in the next frame's copy. That is safe while the copy and every pass that reads the pool run on the graphics queue, in order, as the march does. A pass that reads the pool on the compute queue would need the ranges to wait out the frames in flight first, as the mesh pages' table ranges do.
- **Hot reload.** A new version of a fume's blob gives back the old version's ranges and places the new one. Its frames copy again, and its renderers start again.
- **Stats.** The Resource Monitor shows the frames that are resident, and the bytes that the sequences' ranges take of the pool, once the pool is made (`fume_stats`).

Each sequence is whole in the pool in this phase. Streaming frames into a pool whose size the quality chooses is a later phase.

## Records and tiles

Each view writes `Fume_Draws`: a record for each renderer that it draws, the nearest first, and a bit for each record in the screen tiles that its shown frame's box covers. Both are in the upload ring. A view without a renderer to draw has none.

- **Culling.** A renderer is drawn when its sequence's box, which holds every frame, is in the view. A box that is wholly behind the near plane, outside a side of the view, or beyond an orthographic view's far plane, is not.
- **The nearest first.** The renderers are ordered by their distance from the camera to the nearest point of the sequence's box, 0 inside it. At most `MAX_FRAME_FUMES` (64) draw in a view. More are left out, which is logged once.
- **`Fume_Record`** (144 bytes) is relative to the view's camera:
  - `to_grid`: the world, relative to the camera, to the shown frame's grid, in voxels from its corner lattice point, as three rows;
  - the frame's box in its grid;
  - where its groups, bricks, ranges and occlusion are in the pool, in bytes;
  - its groups on each axis;
  - the sequence's largest density;
  - the asset's extinction times `density`, per meter of the world;
  - the voxel in meters of the world, along the entity's smallest scale;
  - the asset's albedo times `tint`, and its anisotropy;
  - the frame's blocks of occlusion on each axis, and the component's `density`, which the occlusion is raised to.
- **Tiles** are `FUME_TILE` (32) pixels square, as the sprites' tiles are. Each tile has `FUME_TILE_WORDS` (2) words of bits, a bit for each record, x fastest. A record sets its bit in each tile under the rect of its frame's box on the screen, with a pixel more on each side for the jitter. A box that crosses a perspective view's near plane sets every tile. An orthographic view projects such a box as any other.

## The march

`fume_march.hlsl` is a compute pass, `fume march`. `add_transparency_passes` adds it after the sprites' moments pass, so it runs between the moments pass and the transparent pass (see [Transparency](transparency.md#transparency)).

- **What it reads and writes.** It reads the depth, the pool, the view's records and tiles, the blue noise, and the moments that the moments pass and the sprites wrote. It adds to the moments, and writes `fume light`. It declares each of them, so the graph orders the passes and their barriers.
  - It also reads what lights its samples, as the sprites' light pass does (`declare_lighting`): the exposure, the clusters, the shadow maps, the cloud shadow, the fog volume, the aerial perspective volume and the global illumination.
  - The overdraw view's march reads none of them.
- **When it runs.** A frame marches fumes when its view draws some and the march's pipeline is compiled (`has_fumes`). The moments pass and the transparent pass then run also in a frame without transparent surfaces or sprites. They have no draws, and clear their targets.
  - Without the march's pipeline, or the composite's, a frame draws no volumes.
  - A frame with fumes keeps the depth after the world pass, and writes the camera's constants with no draws, as a frame with fog does.
- **The queue.** The march runs on the graphics queue after the copy, so the pool's ranges can be used again at once (see [The pool](#the-pool)).
- **Threads.** There is a group for each 8×8 pixels, and a thread for each pixel. Every thread of a group is in one tile.
  - A group whose tile has no bits writes zeros to `fume light` and returns.
  - A thread past the screen's edge marches its edge pixel and writes nothing, so every lane of a wave stays in the wave.

### The ray

- **From the near plane to the opaque surface.**
  - A thread's ray goes through its pixel's center as the scene drew it, with temporal AA's jitter.
  - A perspective view's ray starts at the camera. An [orthographic view](frame.md#orthographic-views)'s rays are parallel, each from its pixel on the near plane.
  - The ray ends at the pixel's depth as the camera's projection reads it, as a sprite's test does.
- **The volume.**
  - For each bit of the tile, a lane cuts its ray with that volume's box, in the grid of its shown frame (`to_grid`), and clips the result to the near plane and the opaque depth.
  - The wave keeps the volume whose entry is the nearest of its lanes' (`WaveActiveMin`), and leaves out the others.
- **The step** is the volume's voxel in meters of the world, times `FUME_PARAMS.step` (1). When the wave's span, from its nearest entry to its farthest exit, would take more than `FUME_PARAMS.steps` (128), every step grows by the same ratio, as the clouds' march does. These two are High's numbers from #720, and they are the only level until the quality chooses one.
- **The jitter.** Each pixel starts a share of a step in. The share comes from the blue noise (`stbn_vec2.png`), at the frame's slice with temporal AA or an upscaler, and at the first slice without them. Until the noise is resident, the share is a half.
- **One count for the wave.** Every lane of a wave takes the same steps.
  - A lane does nothing in a step that is before its own entry or past its own exit.
  - A lane does nothing more once 99% of the volume is in front of it (`FUME_MIN_TRANSMITTANCE`).
  - The loop ends when no lane does anything (`WaveActiveAnyTrue`). The shared light (#718) needs the lanes to stay together.

### The density

`fume_density` (`fume_common.hlsli`) reads a frame's density at a point of its grid, in voxels from its corner lattice point, as `fume_brick_at` and `fume_sample` do (see [Content: A frame's data](../content/kinds/fumes.md#a-frames-data)):

1. One `Load2` of the group's mask and first brick. A bit of 0 is a density of 0.
2. The brick's index: the group's first brick, plus the bits below the brick's own bit.
3. Four `Load2`s of the brick's codes, one for each pair of samples along x. Two neighbors are 8 bits, which can cross a word.
4. One load of the brick's range, with each byte squared.

The lookup is trilinear inside one brick, and the density is `lerp(min, max, code / 15)` times the sequence's largest density. It is 0 outside the frame's grid. A sample's extinction is the density times the record's `extinction`.

### A step

```hlsl
// One step of one lane (fume_march_step in fume_march.hlsli). tau is the extinction at the sample times the step,
// z = warp_depth(view depth), and light is the sample's light for each unit of its opacity (fume_sample_light).
float through = exp(-tau);
float others = each_step ? transmittance_at(b0_before, moments_before, z) : 1;
float weight = (1 - through) * own * others;
span_light += weight * light;
span_coverage += weight;
span_t += weight * t;
b0 += tau;
moments += depth_moments(z, tau);
own *= through;
```

- **The volume's own transmittance is exact.** The march has its samples in order, so `own` needs no estimate. The moments' estimate is for surfaces whose order is not known.
- **Each sample's light is whole.** A step's light is its light for each unit of opacity times its opacity, `1 − e^−tau`, so the result does not depend on the step's length (Hillaire 2015).
- **The other surfaces.** `b0_before` and `moments_before` are what the moments pass and the sprites wrote at the pixel. A thread reads them before it marches. Most pixels have none, and `transmittance_at` gives 1 for those at once. A span can read them in place of each step (see [The other surfaces](#the-other-surfaces)).
- **The span.** A step adds its light and its weight to the ray's current span, not to the total. The span takes the air and the fog when it ends (see [The air and the fog](#the-air-and-the-fog)).

At the end, the thread ends its last span, and multiplies its light by the exposure. It adds its `b0` and its moments to the pixel's, as `sprite_moments.hlsl` does, and writes `fume light = (light, coverage)`.

### The light

A sample's light, for each unit of its opacity, is the record's albedo times the light that the sample scatters toward the camera (`fume_sample_light` in `fume_march.hlsl`):

- **Each light**, through Henyey and Greenstein's phase with the asset's `anisotropy` (`henyey_greenstein` in `material_lighting.hlsli`, which the fog's injection shares), and through the world's shadows.
  - Every directional light, through `light_falloff`, which darkens the sun by the [cloud shadow](clouds.md#shadow).
  - The punctual and area lights of the sample's own cluster, as the fog's injection takes them. An area light is a point light at its middle, as the fog sees it. #717 replaces the cluster of each sample with one list for each wave.
- **The ambient light**, through the [baked occlusion](#the-baked-occlusion).
- **No emission.** A sample emits no light of its own (#725).

The direction toward the camera and the ambient light are the same at each sample of a ray, so a thread finds them once.

#### The world's shadows

A sample has no surface and no pixel of its own. So it takes the shadows that the fog's froxels take, through `map_shadow`, with no normal offset (`fume_shadow`):

| The frame's shadows | The sun at a sample | A spot, point or area light at a sample |
|---|---|---|
| Cascades: Low, and an orthographic view | The comparison taps of the cascade at the sample's depth, to the shadows' distance, 100 m. Past it, only the cloud shadow. | The atlas's comparison taps. |
| The [virtual shadow map](lighting-and-shadows.md#virtual-shadow-maps): Medium and up, without tracing | The coarse levels that the volume mark marks through the frustum, to `VIRTUAL_VOLUME_REACH` (100 m). A frame with fumes runs that mark (`has_fumes`), as a frame with fog, transparent surfaces or sprites does. | The atlas's comparison taps. |
| The traced mask: High and up with `Ray_Query` | The sun has a channel of the mask and no map. So the world does not shadow it at a sample, as it does not for the sprites, until #719. | The first lights have channels, as the sun does, and no shadow. The others take the atlas. |

In the glass scene, a fan with four blades turns between the sun and the puff (`Spin`, in Play). At Low and Medium, its blades' shadows cross the puff and darken it by up to about 10 of 255 on the screen. At High and Ultra with `Ray_Query`, they do not.

#### The ambient light

| The frame's global illumination | A volume's ambient light |
|---|---|
| Any technique | The GI's diffuse light at the ray's pixel, read once for each ray, as a sprite's light takes it: the light at the opaque surface behind the volume. With the world probes, too, until #719 gives each volume its own. |
| On the sky, with any technique | The GI writes no light where the pixel has no opaque surface. So a ray to the sky takes the frame's ambient light, as without GI. Without that, a plume against the sky would lose its ambient light at its edge. |
| None | The frame's ambient light, through the phase (`ambient_scattered`), as the fog scatters the sky's light. |

#### The baked occlusion

The ambient light at a sample is dimmed by the frame's baked occlusion: the mean share of light that gets from each block of 32³ voxels to the outside of the frame's grid (see [Content: A frame's data](../content/kinds/fumes.md#a-frames-data)). Without it, the talk's volumes looked flat under the GI (Smolder, p. 84).

- **The blend** (`fume_occlusion` in `fume_common.hlsli`). Each block's byte stands at the block's middle. A sample blends the 8 bytes around it trilinearly. At the grid's edges, the outer blocks' bytes hold to the side. `format.fume_occlusion_at` reads it the same way.
- **The density.** The cooker baked the occlusion at the asset's extinction. The record's extinction is that times the component's `density`, so the blend is raised to that power: a transmittance `T` at `d` times the extinction is `T^d`.
- **Only the ambient light.** The lights take the world's shadow maps. The volume's shadows of itself come with #715.

#### The air and the fog

- **No fog removal.** In Cinnabar, each transparent sample takes the air and the fog between it and the camera (`air_and_fog_at`), and blends by its coverage over a scene that holds the fog up to the opaque surface. That blend is exact:
  - The fog behind the sample is in the scene, and the sample dims it with the scene.
  - The fog in front of the sample dims the sample's light, and adds its own light once, by the sample's weight.

  So the march needs no step that takes the fog off the scene and puts it back, which the talk calls a hack.
- **Spans.** Two lookups of 3D textures at each step would cost too much. So a lane keeps the light, the coverage and the weighted `t` of the current span of its ray.
  - At the end of each `FUME_FOG_SPAN` (16 m) along the ray, and at the ray's end, it reads `air_and_fog_at` once, at the span's mean `t`, weighted by the steps' weights (`flush_span`).
  - It then adds `span_light · fog.a + span_coverage · fog.rgb` to its light, and `span_coverage` to its coverage (`fume_march_flush`).
  - A span with no coverage reads nothing.

  A plume a few meters deep takes one lookup. The clouds read the air the same way, at their mean distance.
- **The coverage does not take the fog.** So the weights still add up to `1 − e^−b0`, and the composite takes the fogged scene behind the volume by them.
- **The exposure.** The scene is pre-exposed, so the march multiplies its light by the exposure at its end, as the sprites' shade pass does. The fog's light, which `air_and_fog_at` gives before the exposure, takes it with the rest.

#### The other surfaces

`Fume_Params.others` chooses where a sample reads the other transparent surfaces' and the sprites' transmittance from the moments:

- **`Each_Step`** reads `transmittance_at` at each step's depth, and multiplies the step's weight by it.
- **`Each_Span`** reads it once for each span, at the span's mean depth, and multiplies the span's light and coverage by it when the span ends.

The talk measured about 20% more for each sample when it read the other surfaces at every step. The two agree where the transmittance does not change along a span, as where no surface is near it. They differ where glass is inside the smoke. The levels choose between them in #720: Low and Medium take each span, and High and Ultra each step. Until then, the march takes High's, each step. The measurements are in [Cost](#cost).

### Tests

- `the_marchs_weights_add_up_to_one_minus_its_transmittance` runs an Odin port of the step and the span's end (`fume_march_step` and `fume_march_flush` in `fumes.odin`). It checks that a volume alone, and a volume behind glass, composite exactly, also for a ray that stops behind 99% of the volume.
- `a_volume_in_fog_composites_as_the_fog_over_it_over_the_fogged_scene` checks a volume in a fog against the fog and the volume front to back, with each step a span of its own.
- `the_spans_take_the_other_surfaces_as_each_step_does_where_they_are_even` checks that the two modes of [The other surfaces](#the-other-surfaces) agree.
- `a_frames_occlusion_blends_between_its_blocks_middles` checks `format.fume_occlusion_at`.
- `a_frame_with_fumes_marches_them_in_every_view` checks that the march reads the exposure in each view, and does not in the overdraw view.

### Cost

**The setup.** These are `editorctl timing` medians of 9 profile summaries.
- The scene is the glass scene, at 1280×720 on an RTX 5090, in the editor.
- The puff is the sample's `puff.fume`, a ball of radius 1.5 m, at a scale of 0.5, so 1.5 m across. It stands in the open between the moment-based side and the sorted side.
- The camera looks along +z at the puff, from 9 m, 3.5 m or 1.6 m from its middle. The vertical field of view is 60°.
- The coverage is the share of the screen that the ball's projection takes, about 1%, 6% and 29%. It was worked out, not measured.

| Coverage | Render scale | Low | Medium | High | Ultra |
|---|--:|--:|--:|--:|--:|
| 1% | 100% | 0.119 ms | 0.247 ms | 0.079 ms | 0.078 ms |
| 1% | 50% | 0.116 ms | 0.192 ms | 0.075 ms | 0.074 ms |
| 6% | 100% | 0.193 ms | 0.328 ms | 0.101 ms | 0.104 ms |
| 6% | 50% | 0.119 ms | 0.213 ms | 0.077 ms | 0.077 ms |
| 29% | 100% | 0.435 ms | 0.699 ms | 0.330 ms | 0.338 ms |
| 29% | 50% | 0.228 ms | 0.383 ms | 0.127 ms | 0.127 ms |

- **The pixels.** A small puff takes about 0.08 ms at High and Ultra at either render scale. So its time is likely the length of its few waves, not their count. Above that floor, the time grows with the covered pixels, but not in proportion:
  - At a render scale of 50%, a quarter of the pixels, the 29% view takes 2.6 times less at High and Ultra, and 1.9 times less at Low.
  - From 6% to 29% at High, about 5 times the pixels, the time grows from 0.10 to 0.33 ms.
- **The shadows.** The lookups of the shadow maps at each sample are most of the difference between the levels.
  - Medium, with the virtual shadow map, is the slowest: about twice High.
  - Low, with the cascades, is about 1.3 times High.
  - At High and Ultra, the sun and the lamps have channels of the traced mask, so a sample looks up no shadow map for them (#719).
- **Against #713.** In #713's measurements, the unlit march took 0.05 to 0.11 ms for the puff at Ultra. The composite still takes 0.012 ms.
- **The other surfaces, each step against each span,** at a render scale of 100%. The side view looks along +x at the puff from 2.8 m, through the moment-based red and green glass, which covers about half of it.

  | View | Level | Each step | Each span |
  |---|---|--:|--:|
  | 6% | Low | 0.193 ms | 0.191 ms |
  | 6% | High | 0.101 ms | 0.101 ms |
  | 29% | Low | 0.435 ms | 0.435 ms |
  | 29% | High | 0.330 ms | 0.346 ms |
  | Side, through glass | Low | 0.304 ms | 0.300 ms |
  | Side, through glass | High | 0.237 ms | 0.254 ms |

  Each span is no faster: the difference is within the spread of the summaries, at most 7% either way, not the talk's 20%. A sample's light costs far more than the lookup, and `transmittance_at` answers at once where no surface is in front. In the side view, the two modes' images differ by at most 7 of 255. #720 chooses the mode of each level with these numbers.

## The composite

`fume light` is a transient in `ACCUMULATED_FORMAT`, which the march writes at every pixel. It cannot share the transparent pass's sum, `transparent light`, because that pass clears its sum after the march has run. `Composite_Push` takes its index in its padding word, and 0 without fumes.

The composite (`transparency_composite.hlsl`) writes `scene · e^−b0 + (1 − e^−b0) · sum.rgb / sum.a`. Here, `sum` is the transparent pass's sum plus `fume light`, and `b0` holds the volumes with the surfaces and the sprites. Each case is exact, or as exact as the moments are:

| Case | What happens | Result |
|---|---|---|
| A volume alone | A step's weight is the volume's transmittance before the step less its transmittance after it. So the weights add up to `1 − e^−b0`, which the composite divides by and multiplies by. | `scene · e^−b0 + light`, with no error from the moments. |
| Glass in front of smoke | Every sample of the smoke takes the glass's transmittance, `1 − a`, from the moments. The glass adds `(color · a, a)`. The weights add up to the whole coverage again. | The glass over the smoke over the scene. |
| Smoke in front of glass | The transparent pass runs after the march, so the glass reads moments that hold the smoke. | The glass is dimmed by the smoke in front of it, as it is by a sprite. |
| Glass inside smoke | Both at once. | As exact as the moments are. |

- **Sorted and additive surfaces** draw after the composite, so they are in front of every volume.
- **The tests** of the first two cases, and of a volume in fog, are in [Tests](#tests).

### Other views and modes

- **The overdraw view.** In `Transparent_Overdraw`, the march adds 1 for the volume when the pixel's ray finds density in it, in place of its optical depth, and writes no light. A wave marches one volume in this phase, so a pixel counts at most one.
- **FSR.** `upscale_motion.hlsl` writes `1 − e^−b0` as FSR's reactive mask and its transparency mask (see [FSR](anti-aliasing.md#fsr)). `b0` holds the volumes, so they are in the mask with no change.
- **An orthographic view** draws volumes, with parallel rays. Its warped depth is even from the near plane to the far plane, as it is for the sprites.
- **A reflection probe's capture and the asset previews** draw no volumes. A capture's faces add no transparency passes, and a preview's frame has no fumes.
- **The view model** writes its depth with its own projection, `view_model_near / z` (see [View model](layers-and-output.md#view-model)). The march reads every pixel's depth with the camera's projection, as a sprite's test does. So on the view model's pixels, it reads `z × near / view_model_near`:
  - **Without a `view_model_near` of the camera's own,** that is the view model's own depth. A volume in front of the view model draws over it, and a volume behind it does not.
  - **With a nearer `view_model_near`,** the march reads the view model as farther than it is, by `near / view_model_near`. So a volume up to that far behind it draws over it as well.
  - **The check.** In the glass scene, with the puff where #713 placed it, a temporary `View_Model` cube 1 m from the camera stood in front of the puff, which starts 1.25 m away. With the camera's near plane of 0.05, the overdraw view counted no volume on the cube's pixels. With a `view_model_near` of 0.01, the march read the cube 5 m away, and counted the puff there.
  - **Glass differs.** The transparent surfaces test the view model's stencil bit, so they never draw over it. The march and the sprites do not test it.

## Views

Every [view](frame.md#views) of a frame draws the fumes, and the slots step once. The frame's own view steps them in `begin_fumes`, asks for their sequences, copies the frames into the pool, and finds the renderers that the frame shows. The other views run `begin_fumes_draw` instead: they cull, order and bin those renderers for their own camera. They step no clock, ask for no sequence and copy nothing. Each view marches its own records with its own camera.

## Limits

- **No shadows of the volumes.** A volume shadows neither itself nor the world. Only the baked occlusion dims the inside of a volume, and only its ambient light (#715).
- **The traced lights are not shadowed.** At High and up with `Ray_Query`, the sun and the first lights have a channel of the traced mask and no shadow map, so the world does not shadow them at a sample (#719).
- **The world probes' light is the pixel's.** With the world probes, a volume takes the GI's light at the opaque surface behind it, not its own (#719).
- **The ambient light follows what is behind a volume.** Each ray takes the GI at its own pixel's surface, or the frame's ambient light on the sky. So where the background changes, as at a horizon behind a puff, the puff's ambient light can change too. Under the glass scene's sky, with its ambient light alone, a dense puff in front of the horizon showed a step of about 10% there, in 8-bit values on the screen.
- **Each sample lights itself.** Each sample loops over every directional light and its own cluster's lights, with their shadow maps. One list for each wave is #717, and a light shared where the smoke is dense is #718.
- **No emission** (#725).
- **The occlusion does not follow the entity's scale.** A volume at a scale of 2 is twice as dense across, and its occlusion is still the one at a scale of 1.
- **The fog of a span is at its mean depth.** Within a span of 16 m, every step takes the fog at the span's mean depth. That is exact for a span of one step.
- **One volume a wave.** Where volumes overlap, a wave marches the one that its lanes enter first, and draws nothing of the others (#717). The choice is the wave's, so where it changes from one wave to the next, it can show the blocks of the waves.
- **No velocities.** A moving volume leaves what temporal AA's clip lets through. Without temporal AA, the march's grain is a fixed pattern.
- **Always behind some surfaces.** Sorted and additive surfaces are always in front of a volume.
- **Over the view model.** A volume in front of a view model draws over it, unlike glass. With a nearer `view_model_near`, so does a volume a little behind it (see [Other views and modes](#other-views-and-modes)).
- **No IDs.** The editor cannot pick a volume in the viewport (#721).
- **The first mip only.** The copy at half the resolution stays in the blob.
- **Whole sequences.** A sequence takes a place for each of its frames, so the pool holds every frame of every sequence that is asked for.
- **Frames of at most 8 MiB**, decompressed. A frame of a 256³ grid with 15% of its bricks occupied is about 2.5 MiB.
- **A recook** shows nothing for the frame that copies the new version.
