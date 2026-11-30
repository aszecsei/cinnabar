# Fumes

Local volumes of smoke, steam and dust: a `Fume_Renderer` places a fume asset, a sequence of frames of density, at its entity's Transform, and plays it by its own clock. Read [Content: Fumes](../content/kinds/fumes.md#fumes) first for the asset and its blob. The design follows IO Interactive's Smolder (SIGGRAPH 2026). Its differences are in [Where it differs from Smolder](../content/kinds/fumes.md#where-it-differs-from-smolder).

Nothing draws a volume yet. This phase has the component, its clock, a pool for the sequences' frames, and each view's records and tiles, which the march will read. A selected renderer shows its box.

**In this document:** [Fumes](#fumes) · [The component](#the-component) · [Time](#time) · [The pool](#the-pool) · [Records and tiles](#records-and-tiles) · [Views](#views) · [Limits](#limits)

## Fumes

`lib/engine/render/fumes.odin` holds the runtime, in `Renderer.fumes`. Each frame, `begin_fumes` does these things in the frame's own view:

1. It steps each renderer's clock.
2. It asks for the sequence of each renderer.
3. It copies the frames that are not in the pool yet.
4. It writes the view's records and tiles.

It runs in `draw_view` after `begin_clouds` and before the lights are uploaded, so the lights that cast the volumes' shadows can be flagged before the upload.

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
- **Ranges are used again at once.** A range that a sequence gives back can take another frame in the next frame's copy. That is safe while the copy and every pass that reads the pool run on the graphics queue, in order. A pass that reads the pool on the compute queue would need the ranges to wait out the frames in flight first, as the mesh pages' table ranges do.
- **Hot reload.** A new version of a fume's blob gives back the old version's ranges and places the new one. Its frames copy again, and its renderers start again.
- **Stats.** The Resource Monitor shows the frames that are resident, and the bytes that the sequences' ranges take of the pool, once the pool is made (`fume_stats`).

Each sequence is whole in the pool in this phase. Streaming frames into a pool whose size the quality chooses is a later phase.

## Records and tiles

Each view writes `Fume_Draws`: a record for each renderer that it draws, the nearest first, and a bit for each record in the screen tiles that its shown frame's box covers. Both are in the upload ring. A view without a renderer to draw has none.

- **Culling.** A renderer is drawn when its sequence's box, which holds every frame, is in the view. A box that is wholly behind the near plane, outside a side of the view, or beyond an orthographic view's far plane, is not.
- **The nearest first.** The renderers are ordered by their distance from the camera to the nearest point of the sequence's box, 0 inside it. At most `MAX_FRAME_FUMES` (64) draw in a view. More are left out, which is logged once.
- **`Fume_Record`** (128 bytes) is relative to the view's camera:
  - `to_grid`: the world, relative to the camera, to the shown frame's grid, in voxels from its corner lattice point, as three rows;
  - the frame's box in its grid;
  - where its groups, bricks, ranges and occlusion are in the pool, in bytes;
  - its groups on each axis;
  - the sequence's largest density;
  - the asset's extinction times `density`, per meter of the world;
  - the voxel in meters of the world, along the entity's smallest scale;
  - the asset's albedo times `tint`, and its anisotropy.
- **Tiles** are `FUME_TILE` (32) pixels square, as the sprites' tiles are. Each tile has `FUME_TILE_WORDS` (2) words of bits, a bit for each record, x fastest. A record sets its bit in each tile under the rect of its frame's box on the screen, with a pixel more on each side for the jitter. A box that crosses a perspective view's near plane sets every tile. An orthographic view projects such a box as any other.

## Views

Every [view](frame.md#views) of a frame draws the fumes, and the slots step once. The frame's own view steps them in `begin_fumes`, asks for their sequences, copies the frames into the pool, and finds the renderers that the frame shows. The other views run `begin_fumes_draw` instead: they cull, order and bin those renderers for their own camera. They step no clock, ask for no sequence and copy nothing.

## Limits

- **Nothing draws** a volume yet. The march reads the records, the tiles and the pool.
- **The first mip only.** The copy at half the resolution stays in the blob.
- **Whole sequences.** A sequence takes a place for each of its frames, so the pool holds every frame of every sequence that is asked for.
- **Frames of at most 8 MiB**, decompressed. A frame of a 256³ grid with 15% of its bricks occupied is about 2.5 MiB.
- **A recook** shows nothing for the frame that copies the new version.
