# Fumes

Local volumes of smoke, steam, dust and fire: a `Fume_Renderer` places a fume asset, a sequence of frames of density, at its entity's Transform, and plays it by its own clock. Read [Content: Fumes](../content/kinds/fumes.md#fumes) first for the asset and its blob. The design follows IO Interactive's Smolder (SIGGRAPH 2026). Its differences are in [Where it differs from Smolder](../content/kinds/fumes.md#where-it-differs-from-smolder).

A compute pass marches each pixel's ray through the volumes, between the moments pass and the transparent pass of [moment-based transparency](transparency.md#transparency). So a volume draws behind, in front of and through glass and sprites, with no sort. Each sample takes the frame's lights with the world's shadow maps, or with rays for the lights of the traced shadow mask, and the ambient light through the volume's baked occlusion: the screen's GI, the volume's own light from the world probes, or the frame's. A fume with emission adds the light of its curve or its blackbody at each sample, so a fire glows through its smoke (see [The emission](#the-emission)). The air and the fog in front of it dim it (see [The light](#the-light)). Each light that reaches a volume has a shadow view of the volumes, which the light loop reads, so a volume shadows itself, the world, the fog and the sprites (see [Shadows](#shadows)). A wave marches up to four volumes that overlap, through segments of its ray, and lights them with one list of lights (see [The wave's volumes](#the-waves-volumes)). Where a wave's smoke is dense, the lanes of a block of pixels each light one sample, and share them (see [The shared light](#the-shared-light)). A selected renderer shows its box. In the editor, a fume asset plays in a preview, a click on smoke selects its renderer, and a viewport can turn the volumes off or show their light alone (see [The editor](#the-editor)). The frames stream into a pool, as the renderers ask for them (see [The pool and the stream](#the-pool-and-the-stream)), and the quality's level chooses the cost (see [Levels](#levels)).

**In this document:** [Fumes](#fumes) · [The component](#the-component) · [Time](#time) · [The pool and the stream](#the-pool-and-the-stream) · [Records and tiles](#records-and-tiles) · [The march](#the-march) · [The composite](#the-composite) · [Shadows](#shadows) · [Views](#views) · [The editor](#the-editor) · [Levels](#levels) · [Limits](#limits)

## Fumes

`lib/engine/render/fumes.odin` holds the runtime, in `Renderer.fumes`. Each frame, `begin_fumes` does these things in the frame's own view:

1. It steps each renderer's clock, and each open [preview](#previews)'s.
2. It asks for the sequence of each renderer and each preview, and for the frames that it shows now and next.
3. It streams those frames into the pool, the most wanted first.
4. It finds the renderers that the frame shows, which each view's `begin_fumes_draw` then writes into its records and tiles (see [Views](#views)).

It runs in `draw_view` after `begin_clouds` and before the lights are uploaded. `begin_fume_shadows` follows it, so the lights that have a [shadow view](#shadows) of the volumes are flagged before the upload. Later in the frame, `add_transparency_passes` adds the [march](#the-march), which reads the records, the tiles and the pool.

- **Slots.** Each renderer that has a fume has a slot, keyed by its entity, as a particle system has. There are at most `MAX_FUMES` (256) slots. A renderer without a fume has none, so one that gets a fume again starts from its `time`. A slot holds what its clock started from and the time that it has played. A renderer that is despawned, that loses its component or that goes inactive frees its slot. A renderer that the editor hides keeps its slot and stands still. When every slot is in use, a new renderer does not play, which is logged once.
- **Sequences.** The renderers of one fume share one sequence. Each sequence holds the fume's asset loaded, and its streams' frames. At most `MAX_FUMES` sequences are asked for at once. A sequence leaves in the first frame that no renderer asks for it. Its frames leave the pool, its reads end, and its asset is unloaded.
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
- **The rate.** A slot plays `delta × rate_scale` seconds of the sequence in a frame. A loop keeps its time within one turn. A sequence that ends stops counting at its end, except in a preview, which plays it again (see [Previews](#previews)).
- **Paused.** A paused renderer shows the frame at `time`, and its slot's played time is 0. When it plays again, it starts from `time`.
- **Starting again.** A new asset, a new value of `time` or a new version of the asset's blob starts the slot again, at the renderer's own `time`. So a recook restarts every renderer that places the fume.
- **No blend between frames.** A slot shows one frame. A game at 60 frames a second shows each frame of a sequence at 30 frames a second twice.
- **A time** below 0, or that is not a number, is 0.

## The pool and the stream

One buffer holds the frames that the renderers show and the frames that they show next. Its size is the quality's `fume_pool`, 256 MiB at High (see [Levels](#levels)). It is made when a frame first needs a range of it, and stays for the renderer's life, as the mesh and texture pools do, until its size changes. It does not count toward `Quality.residency_budget`, as the other pools' pages do not. The frames stream into it, as [mesh pages](assets.md#mesh-pages) and [virtual texture pages](assets.md#virtual-textures) do.

- **What stays resident.** The asset runtime holds a fume's head alone: its header and its frames' table (see [Content: The blob](../content/kinds/fumes.md#the-blob)). Each frame's block stays in the blob's file until a renderer asks for it.
- **Streams.** A sequence streams one version of its blob at one copy: the frames at full resolution, or the copy at half the resolution, which Low and Medium take where the asset has one. A stream keeps what its frames need of the head, so they draw after the asset's data changes.
- **A frame's state** is one union, `Fume_Frame_State`, with one writer, `change_fume_frame`:

  | State | What it is |
  |---|---|
  | Absent (nil) | Not resident, and not on its way. |
  | `Frame_Reading` | The host reads its block from the blob's file. |
  | `Frame_Copying` | The frame copies it into its range. It holds the read, so the block stays for another copy. |
  | `Frame_Resident` | In its range, with the last frame that a renderer drew it in. |
  | `Frame_Empty` | A frame without density, from the stream's start. It needs no range, and draws nothing. |

  `change_fume_frame` keeps the pool's free ranges and the count of open reads with the state, and refuses an event that the state does not take.

### Asking

- **What a renderer asks for.** Each renderer that is not hidden asks for the frame that its clock shows, and for the `FUME_AHEAD` (4) frames after it by its clock. A loop takes them from its start again, and a hold or a clear does not take them past its last frame. A paused renderer asks for its frame alone.
- **The most wanted first.** Every renderer's shown frame comes before any frame ahead, and nearer frames ahead before farther ones (`stream_fume_frames`).
- **Reads.** A frame that is asked for and absent begins a read of its block from the blob's file (`file_read_begin`), at most `FUME_READS` (16) open at once. A read begins only while the file has the time that the stream's head was read at: a blob that the cooker wrote over it is the next version's. A read that nothing asks for in `FUME_FORGET_FRAMES` (30) frames ends. One that nothing asks for in this frame gives its place to a frame that is asked for when all 16 are open, the one asked for longest ago first, so a renderer that jumps, as a cutscene scrubs it, does not wait for reads that it no longer needs.
- **A blob in memory.** Where the asset's data holds the whole blob, as from an older bundle, or on a platform without ranged reads, a frame copies from the data with no read.
- **A head that cannot be read from.** A head alone whose file cannot be read a part at a time, as a bundle that compresses the blob, refuses its version, which is logged once, rather than draw nothing in silence. It is refused before any of its renderers draw in the frame (`fume_sequence_stream`): the refusal frees the ranges of both its streams, which the frame's copy may take at once.

### The copy

The frame's own view has a `fume stream` pass, among its first. It copies the asked frames whose blocks are at hand, the most wanted first, up to `FUME_COPY_BYTES` (4 MiB) of decompressed bytes in a frame, and as many as the upload ring has room for. A larger frame copies alone.

- It is a graph pass, not a stream on the copy queue: the march and the shadow march read the pool's other ranges in the same frame, and the graph orders them by their uses.
- Each frame decompresses on the job threads into frame memory, is checked there, and is copied to the upload ring: LZ4 reads back what it wrote, and the ring's write-combined memory is slow to read (see [How much it streams](#how-much-it-streams)). Its block's checksum is checked first, and its groups against its record after the decompression (`format.fume_frame_parts`). A frame that fails refuses that copy of its sequence's version, which is logged once: a level that takes the other copy tries the version again.
- **A file written over.** A block that was read from a file that the cooker wrote over since the stream began is the next version's, not a wrong one: its frame leaves, with no refusal and no log, and the next version streams.
- The ring is 16 MiB a frame on D3D12, and the rest of the frame shares it. So a copy with a frame of more than `MAX_FUME_FRAME_BYTES` (8 MiB) is refused when its stream begins, rather than wait for room that never comes. The other copy, at half the resolution, can still stream at a level that takes it.
- **Commits.** A frame is resident only once the frame that copies it executes (`on_executed`). A frame that does not execute leaves its frames copying, and the next frame sends them back to their reads, with their blocks, to copy again.

### Late frames

A renderer whose frame is not resident draws the nearest earlier frame that is, in the order that the sequence plays, so a loop looks back past its first frame to its last (`fume_frame_drawn`). An empty frame counts only as the clock's own frame, which draws nothing: a late renderer looks past it. With none, it draws the old stream's frame at the same time, by the same rule (see [A new blob or copy](#a-new-blob-or-copy)), and with none there, nothing. Nothing waits for a stream. Such a renderer is late, and the stats count it.

### Eviction

A frame that needs a range takes a free one, by first fit, in units of `FUME_POOL_ALIGN` (16 bytes). When none fits, resident frames leave, in this order, until one does (`fume_victims`, `take_fume_range`):

1. The frames that no renderer asks for, the one drawn longest ago first.
2. The frames that renderers ask for farther ahead than the frame that needs the range, the farthest first.

A frame that a renderer draws this frame never leaves, so nothing that a view reads in the frame leaves. Neither does a frame asked for as near as the one that needs the range.

- **Only when it then fits.** The frames leave only when the range then fits, which a copy of the free ranges finds first. A frame that would not fit beside the frames that stay evicts nothing, and the smaller frames behind it still copy. A loop that fits in the pool stays whole: each of its frames was drawn within the last turn, and nothing else needs its ranges.

- **Ranges are used again at once.** A range that a frame gives back can take another frame in the same frame's copy. That is safe on either queue, so the [shadow march](#the-shadow-march) reads the pool on the compute queue: a frame's work starts after the previous frame's work on both queues ends (see [GPU: Barriers](../gpu/command-buffers.md#barriers)), and the frame that leaves is not drawn in this frame.
- **Eviction is not a commit.** Which frames leave is a decision, made when the copy is planned, as a mesh page's slot is taken. So a frame that fails leaves no frame resident whose copy did not run, but the frames that its plan evicted stay absent, and stream again when they are asked for.

### A new blob or copy

A new version of a fume's blob, or a level that takes the other copy, begins a new stream beside the old one (`begin_fume_stream`):

- The old stream's frames that are not resident leave. Its resident frames stay, and draw for the renderers whose frame the new stream does not have yet.
- The old stream leaves in the first frame in which no renderer of the sequence draws from it. A stream older than that leaves at once.
- A new version starts its renderers' clocks again, as before (see [Time](#time)). A new copy does not.

### The pool's size

The pool's size is the quality's `fume_pool`, from `MIN_FUME_POOL` (16) to `MAX_FUME_POOL` (2,048) MiB, and at most a quarter of the device's video memory, as the mesh and texture pools are (see [Quality](quality.md#levels)). A new size makes the pool again: every frame in it leaves, the old buffer goes once the GPU is done with it, and every frame streams in again. A pool that cannot be made is logged once for each size, and is tried again after `RESIDENT_RETRY_FRAMES` (60).

### Stats and render out

- **Stats.** The Resource Monitor shows the frames that are resident, the bytes that their ranges take of the pool, the frames that the renderers asked for in the last frame and that are not resident, the renderers that drew an earlier frame or none, and the bytes a second that streamed in, once the pool is made (`fume_stats`). It also shows the views whose march ran in the last frame (`Fume views marched`): each view adds itself once its frame executes, so a view that fails or that turns the volumes off does not count, and the previews are not views.
- **Render out.** A render out waits while any renderer is late, as it waits for mesh pages and texture pages, so each run gives the same frames (see [Cutscene editor: What a run does](../editor/cutscene-editor.md#what-a-run-does)).

### How much it streams

The issue's arithmetic: a sequence of 256³ voxels, with 15% of its bricks occupied, is 2.54 MiB a frame, so one plays 76 MiB a second at 30 frames a second, and a loop of 305 MiB does not fit High's pool. These are the measurements.

**The setup.** An RTX 5090, a scene view of 1051 × 418 in the editor, whose frame rate stops at 240 a second. Every renderer played by the host's time through a temporary switch, each sequence at 30 frames a second. Each number is the mean of windows of 300 frames, after the first 5 seconds, from a temporary count in `begin_fumes`.

**The OpenVDB sequences of #716,** from their cooked frames' tables:

| Fume | Grid at full resolution, voxels | Frame, full and half | Loop, full and half | LZ4's ratio, full and half |
|---|---|--:|--:|--:|
| `campfire`, with its glow | 64 × 128 × 56 | 0.215, 0.033 MiB | 12.9, 2.0 MiB | 2.45, 2.53 |
| `chimney_plume` | 112 × 48 × 48 | 0.048, 0.009 MiB | 5.8, 1.1 MiB | 1.71, 2.19 |
| `smoke_grenade` | 80 × 64 × 80 | 0.035, 0.006 MiB | 5.3, 0.9 MiB | 1.35, 1.55 |
| `vent_steam` | 64 × 48 × 32 | 0.015, 0.003 MiB | 1.9, 0.4 MiB | 1.91, 2.63 |

- **None is near 256³.** The largest frame is the campfire's, 0.229 MiB with its glow, about 11 times less than the issue's.
- **The four at once,** at each level: within about 5 seconds, all of their 417 frames with density are resident, 19.3 MiB at High and Ultra and 3.4 MiB at Low and Medium. The first turn copies at most 0.71 MiB in a frame, 0.12 MiB at half, and 0.6 to 0.8% of the renderers' frames in the first 1.25 seconds are late. After that, nothing copies, and no renderer is late. These runs had the campfire without its glow, whose emission doubles its frames: with it, the four's frames are 25.9 MiB at full resolution and 4.4 MiB at half, which every level's pool holds.
- **The head** that the asset runtime keeps is 12.7 KB of the campfire's 6.3 MB blob, with the 1 KiB row of its emission curve.

**A sequence at the issue's scale.** The campfire resampled to 1.04 cm (`voxel = 0.0104`), as a temporary fume, is 176 × 352 × 152 voxels: 2.02 MiB a frame, 2.15 at most, and a loop of 121 MiB, or 0.30 MiB a frame and 18 MiB a loop at half. Up to 8 copies of it played at once, each a sequence of its own. Its LZ4 ratio, 1.31, is a resampled grid's, and does not stand for a real one.

| Level | Loops that stay whole | Sequences that stream with no late renderer | Copied a frame | With 8 sequences |
|---|--:|---|---|---|
| Low: half, 64 MiB | 3 | 4, 6 and 8 | 0.15 to 0.30 MiB, at 237 to 240 fps | none late |
| Medium: half, 128 MiB | 6 | 8 | 0.32 MiB, at 223 fps | none late |
| High: full, 256 MiB | 2 | 3, 4 and 6 | 0.86 to 1.79 MiB, at 203 to 212 fps | 38% of the frames late, at 173 fps |
| Ultra: full, 512 MiB | 4 | 6 | 1.86 MiB, at 196 fps | 33% late, at 180 fps |

- **What binds is the copy.** 8 such sequences at full resolution need 485 MiB a second, and the copy gave about 424 at 173 frames a second: 2.45 MiB a frame on average. Two of these frames are more than `FUME_COPY_BYTES` (4 MiB), so most frames copy one.
- **The budget is a frame's,** so the rate follows the frame rate: at 2.45 MiB a frame, 60 frames a second stream about 2 such sequences at full resolution, and 30 frames a second about 1. The issue's arithmetic, which took the whole budget, gave 2 or 3 at 30.
- **High keeps the full copy.** The sequences of #716 come nowhere near the pool or the copy at any level, and at the issue's scale, High plays 6 at once with no late renderer.
- **The decompression.** A frame decompressed straight into the upload ring at first, as before streaming. LZ4 reads back what it wrote for each match, and the ring is write-combined memory, which is slow to read. With 4 sequences streaming at Low, that took about 40 ms of each frame, at 25 frames a second. A frame now decompresses into frame memory, is checked there, and is copied to the ring: 240 frames a second.
- **A recook while streaming.** A sequence at the issue's scale was cooked again while its frames streamed from the file at High. No frame was wrong. The new version streamed beside the old one, the late renderers were 18% and then 4% of the frames for the 2 seconds in which the cooker ran beside the host, and 0 after.

## Records and tiles

Each view writes `Fume_Draws`: a record for each renderer that it draws, the nearest first, and a bit for each record in the screen tiles that its shown frame's box covers. Both are in the upload ring. A view without a renderer to draw has none.

- **Culling.** A renderer is drawn when its sequence's box, which holds every frame, is in the view. A box that is wholly behind the near plane, outside a side of the view, or beyond an orthographic view's far plane, is not.
- **The nearest first.** The renderers are ordered by their distance from the camera to the nearest point of the sequence's box, 0 inside it. At most `MAX_FRAME_FUMES` (64) draw in a view. More are left out, which is logged once.
- **`Fume_Record`** (160 bytes) is relative to the view's camera:
  - `to_grid`: the world, relative to the camera, to the shown frame's grid, in voxels of its copy from its corner lattice point, as three rows;
  - the frame's box in its grid;
  - where its groups, bricks, ranges and occlusion are in the pool, in bytes;
  - its groups on each axis;
  - the sequence's largest density;
  - the asset's extinction times `density`, per meter of the world;
  - the voxel in meters of the world, along the entity's smallest scale;
  - the asset's albedo times `tint`, and its anisotropy;
  - the frame's blocks of occlusion on each axis, and the component's `density`, which the occlusion is raised to;
  - for a frame with emission, where its emission's bricks and ranges are in the pool, and where its emission row is in the records' upload, `emission_curve`. Each is 0 without emission.
- **The records' upload** holds the records, then each record's entity ID for the [pick](#picking), then, from a multiple of 16 bytes, the emission row of each record that has one (`fume_pack_records`). Each row is a copy that the shown renderer keeps in frame memory, so a blob that streams in later in the frame does not change it.
- **Tiles** are `FUME_TILE` (32) pixels square, as the sprites' tiles are. Each tile has `FUME_TILE_WORDS` (2) words of bits, a bit for each record, x fastest. A record sets its bit in each tile under the rect of its frame's box on the screen, with a pixel more on each side for the jitter. A box that crosses a perspective view's near plane sets every tile. An orthographic view projects such a box as any other.

## The march

`fume_march.hlsl` is a compute pass, `fume march`. `add_transparency_passes` adds it after the sprites' moments pass, so it runs between the moments pass and the transparent pass (see [Transparency](transparency.md#transparency)).

- **What it reads and writes.** It reads the depth, the pool, the view's records and tiles, the blue noise, and the moments that the moments pass and the sprites wrote. It adds to the moments, and writes `fume light`. It declares each of them, so the graph orders the passes and their barriers.
  - It also reads what lights its samples, as the sprites' light pass does (`declare_lighting`): the exposure, the clusters, the shadow maps, the cloud shadow, the fog volume, the aerial perspective volume and the global illumination.
  - The traced march reads the ray scene too (see [The traced lights](#the-traced-lights)), and a frame with the world probes reads the volumes' own ambient light (see [The ambient pass](#the-ambient-pass)).
  - The overdraw view's march reads none of them.
- **When it runs.** A frame marches fumes when its view draws some and the march's pipeline is compiled (`has_fumes`). The moments pass and the transparent pass then run also in a frame without transparent surfaces or sprites. They have no draws, and clear their targets.
  - Without the march's pipeline, or the composite's, a frame draws no volumes.
  - A frame with fumes keeps the depth after the world pass, and writes the camera's constants with no draws, as a frame with fog does.
- **The traced march.** `fume_march_traced.hlsl` is the same march with rays, behind `Ray_Query`. A frame whose lights have a channel of the shadow mask takes it once its pipeline is compiled, and the plain march until then and in the overdraw view.
- **The queue.** The march runs on the graphics queue, between the moments pass and the transparent pass, after the copy and the [shadow march](#the-shadow-march).
- **Threads.** There is a group for each 8×8 pixels, and a thread for each pixel. Every thread of a group is in one tile.
  - A group whose tile has no bits writes zeros to `fume light` and returns.
  - A thread past the screen's edge marches its edge pixel and writes nothing, so every lane of a wave stays in the wave.

### The ray

- **From the near plane to the opaque surface.**
  - A thread's ray goes through its pixel's center as the scene drew it, with temporal AA's jitter.
  - A perspective view's ray starts at the camera. An [orthographic view](frame.md#orthographic-views)'s rays are parallel, each from its pixel on the near plane.
  - The ray ends at the pixel's depth as the camera's projection reads it, as a sprite's test does.
- **The jitter.** In each segment, each pixel starts a share of a step in. The share comes from the blue noise (`stbn_vec2.png`), at the frame's slice with temporal AA or an upscaler, and at the first slice without them. Until the noise is resident, the share is a half.
- **One count for the wave.** Every lane of a wave takes the same steps.
  - A lane does nothing in a step that is before its own first entry or past its own last exit.
  - A lane does nothing more once 99% of the volumes is in front of it (`FUME_MIN_TRANSMITTANCE`).
  - The march ends when no lane does anything (`WaveActiveAnyTrue`). [The shared light](#the-shared-light) needs the lanes to stay together.

### The wave's volumes

A wave marches up to `FUME_WAVE_VOLUMES` (4) volumes, through the segments of its ray between their entries and exits (Smolder, pp. 69 to 71).

1. **Hits.** For each bit of the tile, each lane cuts its ray with that volume's box, in the grid of its shown frame (`to_grid`). It clips the result to the near plane and the opaque depth.
2. **Four volumes.** The wave keeps the 4 volumes whose entries are the nearest of its lanes' (`WaveActiveMin`), the nearest first. A fifth is left out of this wave. The talk has the same limit. A record's index is below 64, so the four indices are one word, a byte each. The top bit of a volume's byte marks a volume with [emission](#the-emission) (`FUME_CHOSEN_GLOWS`).
   - **No index into a vector.** DXC puts an array or a vector that a variable indexes in memory, as an `alloca`. So the march finds and keeps the four, their bounds and the segments with masks and selects, and every index is a constant. The walk moves along a mask of its axes for the same reason.
3. **The occupancy walk** (`fume_occupied_hit` in `fume_common.hlsli`). Each lane tightens its hit with each of the four to the groups of bricks:
   - From its entry, it walks the groups along its ray by Amanatides and Woo's traversal, until a group has a brick. A group's mask word is 0 when it has none.
   - From its exit, it walks back the same way, to the last such group.
   - A hit through no such group is none.
   - The walk does not look inside a group, and does not skip the holes between the first group and the last. It is never tighter than the density, since the density is 0 outside the groups that have bricks.
4. **The wave's bounds.** Each volume's entry is the nearest of its lanes' tightened entries, and its exit the farthest of their exits. A volume that no lane's tightened hit reaches has no bounds.
5. **Segments** (`fume_segments` in `fume_march.hlsli`). The 4 entries and 4 exits are the same for every lane, so a sorting network sorts them: Batcher's odd-even merge sort of 8, 19 exchanges. They cut the ray into at most 7 segments.
   - A segment's mask has each volume whose entry is at or before the segment's start, and whose exit is at or after its end. The mask comes from the bounds, not from the sort, so ends that touch give the same masks in any order.
   - A segment with an empty mask is a gap, and the march jumps it. A segment with no length is left out too.
   - The talk sorts with a rank sort on `WaveActiveBallot`, and keeps 8 depths of 16 bits and the masks for each wave.
6. **A lane in a segment** evaluates only the volumes of the segment's mask. Where its own ray is outside one of them, the lookup reads 0, since the density is 0 outside the frame's grid and outside its groups with bricks. The lane's own first entry and last exit bound its steps, so no lane samples past its opaque surface.

**The steps.**

- **A segment's base step** is the smallest voxel of its volumes' copies, in meters of the world, times the level's `step` (1 at High).
- **The ratio.** When the segments, in their base steps, would take more than the level's `steps` (128 at High), every step grows by the same ratio, as the clouds' march does (`fume_step_ratio`). Each segment rounds its count of steps up, so the ratio leaves one step for each segment, and the segments take at most `steps` together.
- **Whole steps.** A segment of length `L` takes `n = ceil(L / (base × ratio))` steps of `L / n` (`fume_segment_steps`). So its steps cover it exactly, and no step reaches into the next segment, where the volumes differ.
- `step` and `steps` are the view's level's (see [Levels](#levels)).

**The look.** Where volumes overlap, a sample's extinction is the sum of theirs. Its albedo, its anisotropy and its baked occlusion are the volumes' means, weighted by each one's extinction at the sample (`Fume_Look`), and so is its [emission](#the-emission). So the look does not jump where one volume's density goes to 0, also at its box's face.

**In the fume shaft scene** (`scenes/fume_shaft.scene`), dust fills the end of the reference room, and a puff stands low beside its blue end wall. It is the scene of the [comparison](#the-traced-lights) of the traced lights and of the [ambient pass](#the-ambient-pass).

**In the fumes sample** (`scenes/fumes.scene`), four puffs overlap at different scales, turns and tints, so their voxels in the world differ, and each one's smoke crosses the others' boxes. At 1280 × 720 at Low and at High, from 2.6 m:

- The images show no seam at the boxes' faces.
- With the occupancy walk taken out through a temporary switch, the image is the same: the two differ by at most 6 of 255 at any pixel, which is the frames' noise. The puffs fill most of their boxes, so the walk saves little time here.
- The overdraw view counts 1, 2 and 3 where 1, 2 and 3 of them overlap.

### The density

`fume_density` (`fume_common.hlsli`) reads a frame's density at a point of its grid, in voxels from its corner lattice point, as `fume_brick_at` and `fume_sample` do (see [Content: A frame's data](../content/kinds/fumes.md#a-frames-data)). `fume_brick_place` does steps 1 and 2 and finds the point's place in the brick, and `fume_brick_share` does steps 3 and 4 for one channel, the density's or the [emission](#the-emission)'s:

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

A sample's light, for each unit of its opacity, is its [look](#the-waves-volumes)'s albedo times the light that the sample scatters toward the camera (`fume_sample_light` in `fume_march.hlsl`). Where volumes overlap, the look is their mean, weighted by their extinction at the sample:

- **Each light**, through Henyey and Greenstein's phase with the look's anisotropy, the asset's `anisotropy` for one volume (`henyey_greenstein` in `material_lighting.hlsli`, which the fog's injection shares), through the world's shadows, and through the volumes' [shadow views](#shadows), which `light_falloff` takes, so a sample is in the shadow of the volume in front of it toward the light.
  - Every directional light, through `light_falloff`, which darkens the sun by the [cloud shadow](clouds.md#shadow).
  - The punctual and area lights of the [wave's list](#the-waves-lights). An area light is a point light at its middle, as the fog sees it.
- **The ambient light**, through the [baked occlusion](#the-baked-occlusion).
- **The emission** of a fume that has it (see [The emission](#the-emission)).

The direction toward the camera and the GI's light are the same at each sample of a ray, so a thread finds them once. Without the GI, each sample takes the frame's ambient light through the phase of its own [look](#the-waves-volumes).

#### The wave's lights

The wave gathers the punctual and area lights once, at its start, into one list of at most `FUME_LIGHTS` (16) (`gather_wave_lights`).

- **The clusters.** A group of 8 × 8 pixels is inside one cluster tile of 64. The wave takes the slices between its lanes' nearest view depth at its first segment's entry and their farthest view depth at its last segment's exit, through `slice_of`. Each depth comes from the lane's own ray, since the view depth of a meter along a ray differs from lane to lane.
- **The list** has the lights of those clusters in their order, nearest slice first, each once. Past 16, the next lights are left out. The slices include the gaps between the wave's volumes, so a light that reaches only a gap takes a place in the list too.
- **Where it is.** Each thread has its own copy of the list, in its column of a `groupshared` table of 16 rows and 64 columns, at its index in the group. Every lane of the wave stores the same indices in its own column, and reads only its own column. So no lane reads another lane's stores: the list needs no barrier, it holds where the lanes diverge, and the wave can be of any size. Neighboring lanes use neighboring words, which are in different banks.
- **Each sample** walks every directional light, and then the list. `light_falloff` gives nothing past a light's range, so a light of another slice adds nothing at a sample that it does not reach.
- **The talk's clusters** hold bitmasks, which its lanes OR together (Drobot 2017). Cinnabar's hold ranges of an index list, so the wave gathers them into its own list.

#### The world's shadows

A sample has no surface and no pixel of its own. So it takes the shadows that the fog's froxels take, through `map_shadow`, with no normal offset (`fume_shadow`):

| The frame's shadows | The sun at a sample | A spot, point or area light at a sample |
|---|---|---|
| Cascades: Low, and an orthographic view | The comparison taps of the cascade at the sample's depth, to the shadows' distance, 100 m. Past it, only the cloud shadow. | The atlas's comparison taps. |
| The [virtual shadow map](lighting-and-shadows.md#virtual-shadow-maps): Medium and up, without tracing | The coarse levels that the volume mark marks through the frustum, to `VIRTUAL_VOLUME_REACH` (100 m). A frame with fumes runs that mark (`has_fumes`), as a frame with fog, transparent surfaces or sprites does. | The atlas's comparison taps. |
| The traced mask: High and up with `Ray_Query` | The sun has a channel of the mask and no map, so each lit sample traces a ray toward it (see [The traced lights](#the-traced-lights)). Until the traced march's pipeline is compiled, the world does not shadow it, as it does not for the sprites. | The first lights have channels, as the sun does, and rays. The others take the atlas. |

In the glass scene, a fan with four blades turns between the sun and the puff (`Spin`, in Play). At Low and Medium, its blades' shadows cross the puff and darken it by up to about 10 of 255 on the screen. At High, the rays toward the lights of the mask darken the scene's puff by up to 6 of 255, after a 5×5 median filter, against the march without them, in captures in Edit, where the fan stands still.

##### The traced lights

A light with a channel of the shadow mask has no shadow map, so `fume_march_traced.hlsl` traces a ray toward it at each lit sample (`fume_ray_lit`): one ray for each such light, toward the light's middle, in the ray scene's space, against `RAY_MASK_SHADOWS`, which accepts the first hit. The rate of the [shared light](#the-shared-light) applies to them, since they are part of the lights' loop.

#719 compared three ways of finding the traced lights' shadows along a ray. Its first plan was slots, since their cost has a bound.

| Way | What it traces |
|---|---|
| Slots | At its start, each lane traces 2 or 4 rays toward each light of the mask, from points at even depths between its first entry and its last exit, moved by the blue noise. A sample blends the two slots around its depth. |
| A ray at each lit sample | One ray at each sample that lights itself, at the rate that the block shares. |
| A coarse sun map | A traced 256² map of the sun over the casters' boxes, an orthographic view whose texels hold how far along the sun's direction the light reaches. A sample takes a bilinear comparison. The other lights of the mask keep their slots. |
| The reference | A ray at each step, at full rate. |

The scene for the test is `scenes/fume_shaft.scene`: the reference room, with the window's shaft of sun inside dust. The times are `fume march`, the mean of two `editorctl timing` medians of 9 summaries, at 1280 × 720 at High on an RTX 5090, and the errors are over 40 screenshots, against the mean of the reference, in 8-bit codes of luma in the shaft.

| Way | Shaft | Glass scene | Fumes sample | Error at p99: temporal AA, FSR at 50% | Added spread at p95: temporal AA, FSR at 50% |
|---|--:|--:|--:|--:|--:|
| No rays | 0.722 ms | 0.372 ms | 3.739 ms | – | – |
| 2 slots | 0.729 ms | 0.403 ms | 3.801 ms | 9.74, 10.66 | 2.33, 4.98 |
| 4 slots | 0.743 ms | 0.401 ms | – | 3.41, 4.05 | 1.04, 2.33 |
| A ray at each lit sample | 0.834 ms | 0.419 ms | 3.739 ms | 0.68, 0.71 | 0, 0.03 |
| A coarse sun map (with its 0.006 ms pass) | 0.775 ms | 0.405 ms | 3.762 ms, no sun | 0.93, 1.00 | 0, 0 |
| The reference | 0.958 ms | 0.443 ms | 5.791 ms | – | – |

- **The glass scene's error at p99** is 2.62 for 2 slots, 1.10 for 4 slots, 0.35 for the rays and 0.87 for the map. Its clouds were off, since they drift between captures. The spread is the reference's for the rays and the map, and 0.43 and 0.16 more for 2 and 4 slots.
- **Slots fail.** Two rays cannot hold a shaft's edge, and their noise stays under temporal AA. Four slots, which is Ultra's count, cut the error by about two thirds, but are off by 3.3 of 255 at p99 at Ultra.
- **The map is the cheapest that passes,** by 3 to 8% against the ray in the two scenes that differ, and a measurement of the fumes sample cannot tell, since it has no sun. It covers only the sun, so the other lights keep slots, which fail in the glass scene. Its texels are also coarse where the sun's view spans volumes far apart, and it needs a pass and a fitted view.
- **The ray ships.** It is the only one of the three that covers every light of the mask and matches the reference, with no texture and no map.
- **The cost.** In the final shader, in the shaft, the rays and the volumes' own ambient light make the march 0.835 ms at High and 0.663 ms at Ultra, against 0.738 ms and 0.558 ms with no rays. So the rays cost about 0.10 ms here.

#### The ambient light

| The frame's global illumination | A volume's ambient light |
|---|---|
| With the world probes (`Split_Cascades` and `Restir`) | The volume's own light: the world probes' light at the volume's middle, through the phase, weighted by extinction where volumes overlap (see [The ambient pass](#the-ambient-pass)). |
| Any other technique | The GI's diffuse light at the ray's pixel, read once for each ray, as a sprite's light takes it: the light at the opaque surface behind the volume. |
| On the sky, with any technique but the world probes | The GI writes no light where the pixel has no opaque surface. So a ray to the sky takes the frame's ambient light, as without GI. Without that, a plume against the sky would lose its ambient light at its edge. |
| None | The frame's ambient light, through the phase (`ambient_scattered`), as the fog scatters the sky's light. |

#### The ambient pass

`fume_ambient.hlsl` (`fume ambient`, on the compute queue) finds each volume's ambient light in the world probes of its view, after they update, and before the march reads it. It runs in a frame whose view has the world probes.

- **One group for each record,** with a thread for each of the six axes. Each thread looks the probes up (`sample_probes`, the irradiance) along its axis at the volume's middle: the middle of the shown frame's box, which the record gives without another upload, since `to_grid`'s rows are at right angles. The lookup takes no bias: the bias moves a surface's point off it, and the middle is on no surface, so along an axis it would move the point toward the walls around it, by up to 2 m at the coarsest level. A lookup that no probe answers takes the frame's ambient light along its axis.
- **The fit.** The six become the linear form that `ambient_light` takes, by least squares: the constant is their mean, and the gradient half the difference of each axis's two (`fume_ambient_fit` in `fumes.odin`).
- **The march** scatters each volume's light with `ambient_scattered` through its own anisotropy and its baked occlusion, as it scatters the frame's ambient light. It does this once for each lane and volume. Where volumes overlap, a sample's ambient light is the mean of theirs, weighted by their extinction.
- **One place for each volume.** The light is even over the volume. The talk samples eight probes over the lanes of a wave, and keeps the result in group-shared memory (Smolder, p. 84). A pass costs once for each volume, not once for each wave.
- **Each view** takes the light from its own world probes, with a buffer of 64 bytes for each record that all views share. A view's compute work waits for the view before it, whose march read the buffer (`begin_extra`), so each writes it before its own march reads it.
- **The cost.** The pass takes 0.010 ms in the fume shaft scene, with 2 volumes, at High and at Ultra. The march's own part of the ambient light, with each lane's volumes, costs about 0.05 ms there, 0.835 against 0.787 ms at High, with the pixel's GI in its place.
- **The check.** In the fume shaft scene without its dust, at 3 stops brighter than the scene's exposure, the puff low beside the blue end wall, out of the sun's shaft, takes the room's bounce light. Its middle is (106, 101, 180) against (100, 98, 147) with the pixel's GI in its place. The wall beside it is the same in both, (44, 39, 154). With the surfaces' bias, its middle was (111, 108, 171). With the puff's middle 0.14 m over the floor, where the bias goes through it, its middle was (77, 74, 145) with the bias and is (83, 80, 148) without.

#### The baked occlusion

The ambient light at a sample is dimmed by the frame's baked occlusion: the mean share of light that gets from each block of 32³ voxels to the outside of the frame's grid (see [Content: A frame's data](../content/kinds/fumes.md#a-frames-data)). Without it, the talk's volumes looked flat under the GI (Smolder, p. 84).

- **The blend** (`fume_occlusion` in `fume_common.hlsli`). Each block's byte stands at the block's middle. A sample blends the 8 bytes around it trilinearly. At the grid's edges, the outer blocks' bytes hold to the side. `format.fume_occlusion_at` reads it the same way.
- **The density.** The cooker baked the occlusion at the asset's extinction. The record's extinction is that times the component's `density`, so the blend is raised to that power: a transmittance `T` at `d` times the extinction is `T^d`.
- **Only the ambient light.** The lights take the world's shadow maps and the volumes' own [shadow views](#shadows).

#### The emission

A fume with emission adds its row's light at each sample, for each unit of the sample's opacity, as the scattered light counts (see [Content: Emission](../content/kinds/fumes.md#emission)). So a sample's light is `albedo × (direct + ambient × occlusion) + emission`. The cooker bakes the row from a curve or a [blackbody](../content/kinds/fumes.md#a-blackbody), and the march reads either the same way.

- **The lookup** (`fume_glow_at` in `fume_march_pass.hlsli`). After the step's light, the march finds the brick again for each glowing volume in which the sample found density, and reads the emission there (`fume_emission` in `fume_common.hlsli`): the record, one `Load2` of the group, four `Load2`s of codes and one range. The emission's bricks are at the density's brick indices, so the brick is there. The share of the sequence's largest emission value indexes the row of 64 samples, linear between them (`fume_emission_light` in `fumes.odin` is its Odin port). The row is in the records' upload, at the record's `emission_curve` (see [Records and tiles](#records-and-tiles)).
- **Why it finds the brick again.** One more value that the step loop keeps makes the march about 11% slower, also where no volume glows. That is so of the glow's sum through the lights' loop, and of a mask of the glowing volumes beside the wave's indices, at High and at Low in the fumes sample on an RTX 5090. So the wave marks its glowing volumes in the top bits of its bytes of indices (see [The wave's volumes](#the-waves-volumes)), and the step keeps nothing for the glow.
- **A fume without emission** has an `emission_curve` of 0, so its byte has no mark, and its samples read neither the emission's bricks nor a row.
- **Where volumes overlap,** the glow is the sum of their emissions, each weighted by its extinction, over the sample's extinction: their mean, as the look's are. A step's opacity then counts it once, so the volumes' glows add.
- **Each pixel's own.** The [shared light](#the-shared-light) shares only the lights' loop. A lane's emission is its own sample's, and the sample that a lane lights for its block reads none.
- **The opacity.** A glow counts by its density. So a place that glows and has no density shows nothing, and thin smoke shows less of a glow than dense smoke at the same value (see [Limits](#limits)).
- **The air, the fog and the exposure** take the glow with the rest of the step's light.

- **A blackbody, beside the curve.** The campfire's frames with `campfire_blackbody` (see [Content: A blackbody](../content/kinds/fumes.md#a-blackbody)), placed beside the campfire in a copy of its scene, glow orange to yellow in the core and orange-red at the flame's edges, where the curve gives the campfire a paler yellow-white. Without the mask by the flame, red wisps of warm smoke rise above the flame: in the captures, 150 lit pixels above it, which the mask leaves dark, and 3% of the fire's lit pixels in all. Low gives the same colors, softer and dimmer: the shown luminance over the blackbody's fire is 9% lower at Low, and over the curve's 4% lower (see [Limits](#limits)). Neither shows the 4-bit codes' steps.
- **An EmberGen explosion** glows as a blackbody by its temperature grid: a CC0 sequence of 120 frames from JangaFX, which is not in the repository, with `up = z`, `scale = 0.05`, `voxel = 0.15`, `emission = blackbody 0.3 50` and `emission_mask = flames`.
  - **The voxel.** At its own voxel of 1 unit, its frames are up to 634 voxels tall, and 23 to 53 MiB with their emission, past the cook's 512 voxels and the stream's 8 MiB. At 3 units, a frame is at most 2.59 MiB, and the blob with both copies is 115 MB. Without the mask it is 187 MB: the mask's zeros pack smaller.
  - **The look.** Four renderers paused at 0.33, 1, 2 and 3 s show the fireball yellow, then orange, then a red core with yellow-white pockets inside dark smoke, then red pockets in the top of a dark cloud, where the flames grid is still above 0. In daylight the smoke around them is grey, and each shadows the floor, at High and at Low. Without the mask, the trails at 1 s, the smoke around the core at 2 s and the whole cloud at 3 s glow red. At the mask's edge, the glow breaks into specks where the flames grid does. At night, Low is softer than High, with its hot pockets in the same places, and the shown luminance over each fireball is 2 to 11% lower. A close view at either level shows no steps of the 4-bit codes, at the mask's edge or inside it.
  - **The mask's share.** Over every tenth frame, the mask keeps the glow in 25% of the samples with smoke, where without it 99.9% glow, and keeps 99% of the glow's light, weighted by the density: the warm smoke is dim by T⁴, and red. At 3 s it keeps half the light, at 3.3 s 13%, and from 3.7 s none.
  - **The cost.** At 1280 × 720 on an RTX 5090, as medians of 9 summaries, `fume march` takes 0.236 ms at High and 0.108 ms at Low for the four from 95 m, and 0.65 to 0.69 ms at High and 0.257 ms at Low for a close view of one, with two others at the sides. Without the mask, in turn in one session, the close view takes 0.63 to 0.66 ms at High, within the runs' spread of about 0.1 ms. The mask's zeros change no step of the march, and the march reads a blackbody's row as it reads a curve's, so a blackbody costs what a curve costs.
- **In the campfire scene** (`scenes/campfire.scene`), the sample's campfire glows by its flame grid on a dark floor at night. At 1280 × 720 on an RTX 5090, from 5 m, the flame is orange at its edges and yellow-white in its core, through its own smoke, at High and at Low. Low draws the half-resolution copy, whose emission OpenVDB resampled onto the density's lattice too. The `Fumes` debug view shows the glow alone.
- **The cost.** These are `fume march` medians of `editorctl timing` over 9 summaries, with the two cases in turn in one session. In the campfire scene from 5 m, the campfire's march takes 0.181 ms at High and 0.069 ms at Low with its glow, and 0.153 and 0.057 ms without its two settings, so the glow adds about 20%. Where no fume glows, the march takes at most about 1% more than the same march without the glow's code, in the medians of 4 runs each:
  - **The fumes sample,** from 2.6 m: 3.91 ms at High and 0.672 ms at Low, against 3.81 and 0.669 ms. Both differences are less than the runs' spread, which is about 0.3 ms at High.
  - **The fume shaft scene,** from its camera: 0.757 ms at High and 0.178 ms at Low, against 0.765 and 0.176 ms. At Low the runs' spread is about 0.001 ms, so the 1% there is real.
  - **Which march.** Neither the campfire scene nor the fumes sample has a light that casts shadows, so both take the plain march at each level. The fume shaft's sun casts, so its High takes the traced march.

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

The talk measured about 20% more for each sample when it read the other surfaces at every step. The two agree where the transmittance does not change along a span, as where no surface is near it. They differ where glass is inside the smoke. Every level takes each step: each span measured no faster here, and differs by up to 7 of 255 through glass. The issue gave Low and Medium each span. The measurements are in [Cost](#cost).

### The shared light

The talk's GPU capture showed that most of a sample's cost is its light, not its density (Smolder, pp. 95 to 98). So where a wave's smoke is dense, the lanes of a block of pixels each light one sample, and share the results.

- **What is shared** is the frame's lights at a sample, `fume_direct`: every directional light and the [wave's list](#the-waves-lights), through the phase, the world's shadow maps and the volumes' [shadow views](#shadows). That is the light loop, and most of the cost.
- **What stays each pixel's own:** the density, the transmittance, the depth and the moments, as the issue asks. The [look](#the-waves-volumes), the [ambient light](#the-ambient-light) and the [emission](#the-emission) stay each pixel's own too, since they cost little: a sample's light is its own albedo times the shared light plus its own ambient light through its own occlusion, plus its own emission.
- **The talk** makes each thread group one wave, with a shader for each wave size, and shares through group-shared memory. Cinnabar cannot assume a wave size. So the march shares through wave intrinsics and a [table of lanes](#the-table-of-lanes), and draws the same image at any lane count.

#### The rate

- **A wave has a rate** (`Fume_Rate`): full, half or quarter. At full rate, each lane lights each of its samples, as without sharing. At half rate, the march goes in rounds of 4 steps, and a block of 2 × 2 pixels shares. At quarter rate, a round is 16 steps, and a block is 4 × 4 pixels.
- **It starts** at `Fume_Params.first_rate`.
- **It drops** at the start of a round, when the largest transmittance of the wave's lanes that still march is under `half_under` or `quarter_under` (`fume_rate_next`).
  - A lane that has not entered the volumes yet counts with all its light, so the rate stays full until every lane of the wave is inside.
  - A lane past its last exit, or behind 99% of the volumes, does not count. Where no lane counts, the wave has finished, and its march ends before the round, so a finished wave neither drops its rate nor lights a round.
  - The rate does not rise again in that frame's march.
- **The deepest rate.** A wave drops at most to the deepest rate whose blocks it holds whole (see [The table of lanes](#the-table-of-lanes)).
- **The reference** is the same shader with a first rate of full and thresholds of 0, which never drops. Where a wave's rate stays full, the reference and the shared march draw the same pixels.

**The levels.** Each view's level gives its rates (`FUME_PARAMS`, see [Levels](#levels)). These are the issue's starting values, which the measurements kept (see [The shared light's cost](#the-shared-lights-cost)). The talk gives no thresholds. Low starts at half rate, which the talk names as a way to scale down.

| Level | First rate | Half under | Quarter under |
|---|---|---|---|
| Low | Half | – | 0.5 |
| Medium | Full | 0.6 | 0.3 |
| High | Full | 0.5 | 0.2 |
| Ultra | Full | 0.35 | 0.12 |

#### Rounds

- **Rounds are inside a segment.** A segment's [steps](#the-waves-volumes) go in rounds from its start, since the next segment has other volumes and another step. So a segment's last round can be shorter than the rate's.
- **At the start of a round,** each lane lights one sample of its own ray: at the round's step that has the lane's place in its block (`fume_place`), at the depth where the lane's own sample of that step is. So the block has one lit sample at each step of the round, each from another pixel.
  - A lane whose place is past a short round's end lights nothing.
  - A lane lights its sample wherever that sample is in front of its opaque surface: also in a hole, past its own last exit, or behind 99% of the volumes. A sample without density takes the mean of its segment's volumes' anisotropies. In a segment of one volume, that is the volume's own, so a lit sample there looks up no density.
- **The places turn** with the frame's number, with temporal AA or an upscaler (`Fume_March_Push.turn`). So each pixel lights each step of a round in turn. Without either, the places stay, as the noise does.
- **Then each lane takes all the steps of the round** with its own density, transmittance, depth and moments. At each step, it takes the block's light for that step, through [the blend](#the-blend).
- **A sample that cannot be read** is one whose lane's ray ended at an opaque surface before the step. Where either of a step's two lit samples is one, the lane lights its own sample of that step itself.

#### The blend

Without a blend, the talk saw noise and trails under temporal AA, even deep in the smoke, and the thresholds had to be so low that they saved nothing. With it, the thresholds can be high.

- **Two neighbors.** A lane takes the lit samples of two neighboring steps of the round, each as at the middle of its step, and blends them linearly at the depth of its own sample (`fume_blend`). That depth is its blue noise's share of a step into the step, as at full rate. So the noise that jitters the depth at full rate blends the light at the other rates, and temporal AA averages both.
- **At the round's ends,** before the first step's middle and past the last's, the blend holds the end's sample. There, and at a step's exact middle, the second sample has no weight and is the first one, so it cannot leave the step without a light when its ray ended early.
- **A light that changes evenly with depth** comes out exact between the first middle and the last. A test checks it.

#### The table of lanes

A lane reads the light of another thread of its block with `WaveReadLaneAt(lit, fume_lane_of[thread])`. Nothing tells a thread which lane another thread is, so a table does.

- **The table.** After the tile's check, each thread writes two values at its index in the group, into two group-shared arrays of 64:
  - `fume_lane_of`: its lane, `WaveGetLaneIndex`;
  - `fume_wave_of`: a number that the lanes of its wave share, `WaveReadLaneFirst` of the thread's index.

  One `GroupMemoryBarrierWithGroupSync` follows, where every thread of the group reaches it: the tile is the group's, so a group returns before it or not at all. Nothing writes shared memory inside the march loop, so no thread waits for another there.
- **Why a table, and not arithmetic on the thread's index.** Shader Model 6.6's specification says that for a two-dimensional group, no relation between `SV_GroupIndex` and `WaveGetLaneIndex` should be assumed. Nothing in it says that a group with as many threads as the wave has lanes is one wave. The [group wave index proposal](https://microsoft.github.io/hlsl-specs/proposals/0048-group-wave-index/) calls `SV_GroupIndex / WaveGetLaneCount()` one of the "unsafe workarounds".
- **The deepest rate.** Once, at the start, each lane checks through the table that every thread of its 2 × 2 block, and of its 4 × 4 block, is in its own wave. `WaveActiveAllTrue` of each gives the wave's deepest rate: quarter where its 4 × 4 blocks are whole, half where only its 2 × 2 blocks are, and full otherwise. So a lane only reads lanes of its own wave.
  - A device with 16 lanes, whose waves hold two rows of a group, shares at half rate and never at quarter. A device with 8 lanes, whose waves hold one row, shares nothing, and draws the reference's image. Where a wave of 32 lanes would go deeper, these draw less of the sharing's noise, more slowly.
  - **Where this differs from the issue.** The issue had a lane light a step itself when the step's thread is in another wave. At quarter rate on 16 lanes, that is half of the block's steps, each with its own light loop, besides the lane's own lit sample: more than at full rate. The deepest rate gives each wave the rate whose sharing it can do.
- **Where the reads are.** `WaveReadLaneAt` is undefined when the lane that it reads is inactive. So a lane reads its two lit samples at the top of the step, after the wave's check that some lane still marches and before any lane leaves the step. The lit samples themselves are lit at the start of the round, where every lane is active too.

#### The check of `WaveReadLaneAt`

The issue asked for a check of `WaveReadLaneAt` with a lane index that differs for each lane, before anything was built on it.

- **The wording.** The DXC wiki's [Wave Intrinsics](https://github.com/microsoft/DirectXShaderCompiler/wiki/Wave-Intrinsics) says: "If laneIndex is uniform, this is effectively a broadcast operation, otherwise it is a shuffle operation." It also says: "The result is undefined on a helper lane, or if the lane referred to by laneIndex is inactive or a helper lane." Microsoft's page for the intrinsic says the same. So a lane index that differs for each lane is a shuffle, which Shader Model 6.0 has, as long as the lane that it reads is active.
- **The compiled shader.** DXC 1.9.2609 compiled a small shader with the march loop's shape, and then the march itself, for `cs_6_6`:
  - `dx.op.waveReadLaneAt` takes the lane that a load of `fume_lane_of` gives, a different value for each lane. The validator accepts it.
  - DXC declares it with `nounwind` only, not `readnone` or `readonly`, so LLVM treats it as having effects and does not move it. It did not fold even reads of constants.
  - In the march, the 8 reads, 4 floats of each of 2 lit samples, are in the block after the wave's `WaveActiveAnyTrue` and before the branch of the lanes that leave the step. Only the rate, which the wave shares, guards them.
- **On the GPU.** A temporary arm of the march, in the `Fume_Rate` view of the fumes sample at High, had each lane read back, through the table, the index of every thread of its 4 × 4 block that its wave holds, and read a reversal of its whole wave (lane `count − 1 − lane`). It painted any wrong value in magenta, and the lanes' layout otherwise.
  - On an RTX 5090, no pixel was wrong, of about 770 000 that marched.
  - The waves have 32 lanes. Each 8 × 8 group is two waves, rows 0 to 3 and rows 4 to 7, so every 4 × 4 block is whole, and the deepest rate is quarter.
- **The fallback** would have been the talk's own: the lit samples in group-shared memory. It needs a barrier in each round, so a group's waves would have to take the same steps. It was not needed.

### Tests

- `the_marchs_weights_add_up_to_one_minus_its_transmittance` runs an Odin port of the step and the span's end (`fume_march_step` and `fume_march_flush` in `fumes.odin`). It checks that a volume alone, and a volume behind glass, composite exactly, also for a ray that stops behind 99% of the volume.
- `a_glow_gives_its_light_by_its_opacity_at_any_step_count` checks with the same port that a slab whose only light is its emission `E` gives `E × (1 − e^−b0)` in 1, 4 and 32 steps, and nothing without density. `the_emission_curve_is_read_between_its_samples` checks `fume_emission_light`, and `a_views_records_point_at_their_emission_curves` checks the records' upload and each record's emission offsets.
- `a_volume_in_fog_composites_as_the_fog_over_it_over_the_fogged_scene` checks a volume in a fog against the fog and the volume front to back, with each step a span of its own.
- `the_spans_take_the_other_surfaces_as_each_step_does_where_they_are_even` checks that the two modes of [The other surfaces](#the-other-surfaces) agree.
- `a_frames_occlusion_blends_between_its_blocks_middles` checks `format.fume_occlusion_at`.
- `a_frame_with_fumes_marches_them_in_every_view` checks that the march reads the exposure in each view, and does not in the overdraw view.
- `the_segments_of_four_intervals_are_their_sorted_ends_with_the_intervals_inside` runs an Odin port of the segments (`fume_segments` in `fumes.odin`), with the same 19 exchanges. Four intervals apart, touching, nested and crossing, two that are the same, and two with the other two not marched, each in all 24 orders: the bounds are the 8 ends in order, and each segment's mask has the intervals that hold its middle.
- `the_segments_steps_cover_them_within_the_levels_steps` checks `fume_step_ratio` and `fume_segment_steps`: each segment's steps cover it, none is longer than its base step times the ratio, and the segments take at most the level's steps.
- `the_occupancy_walk_keeps_every_group_with_bricks_along_a_ray` runs an Odin port of the walk (`fume_occupied_hit`) on a grid of 5 × 4 × 3 groups, four with bricks. Along eight rays, also from inside the box, along an axis and stopped by an opaque surface in an empty group, the tightened hit holds every point of a group with bricks, and its ends are within a fine step of the first and the last such point. A ray through no such group has no hit.
- `a_waves_rate_drops_under_its_thresholds_never_rises_and_stops_at_its_deepest` runs an Odin port of the rate (`fume_rate_next`) through a largest transmittance that falls and rises again: each row of the levels' table, the reference, and waves whose deepest rate is half and full.
- `each_pixel_of_a_block_lights_each_step_of_a_round_in_turn` runs Odin ports of the places (`fume_place` and `fume_place_source`) at half and quarter rate. In each frame, one pixel of a block lights each step, and every pixel of the block reads it from that one. Over a round's frames, each pixel lights each step once.
- `the_ambient_fit_gives_back_a_light_that_is_linear_in_the_direction` runs the fit of the [ambient pass](#the-ambient-pass) on a light that is linear in the direction, which it gives back.
- `a_traced_frame_marches_fumes_with_rays_in_every_view` checks that in each view, the march reads the ray scene where the quality traces shadows and the traced pipeline is ready, and not without one, without traced shadows, or in the overdraw view. `the_probes_update_on_the_compute_queue_and_pass_validation` checks that the ambient pass reads the probes on the compute queue, for a pass after it to read.
- `the_blend_follows_a_light_that_changes_evenly_with_depth` runs an Odin port of the blend (`fume_blend`) in rounds of 1, 3, 4 and 16 steps. The blend of a light that changes evenly with depth is exact between the first step's middle and the last's, and holds the ends' values outside them.
- `a_frame_with_fumes_marches_them_in_every_view` also checks that under FSR, the upscalers' mask reads the march's light (see [Other views and modes](#other-views-and-modes)).
- The stream's tests:
  - `a_fume_frames_state_changes_only_as_change_fume_frame_allows` sends every event to every state of a frame: each state takes only its events, and every read that began ends and every range goes back.
  - `a_renderer_asks_for_its_frame_and_the_frames_ahead_by_its_clock` and `a_late_renderer_draws_the_nearest_earlier_resident_frame` check `fume_frames_asked` and `fume_frame_drawn` for a loop, a hold, a clear and a paused renderer.
  - `the_frames_that_nothing_asks_for_leave_a_full_pool_first_the_one_drawn_longest_ago_first` checks the order of [eviction](#eviction), that a frame that a renderer draws never leaves, and that a range that would not fit evicts nothing.
  - On the null backend, `a_fume_sequence_copies_into_the_pool_once_and_leaves_with_its_last_renderer` checks the commit, a frame that fails, a new blob that streams beside the old one, the stats, and the refusals, with a refused full copy whose half copy streams at Low. `a_sequence_copies_over_frames_and_a_late_renderer_draws_the_nearest_earlier_frame` checks the copy's budget. `a_fume_streams_its_frames_from_its_file_and_a_new_copy_beside_the_old` holds the host's reads, and checks the frames asked for, the late renderer, and a level's new copy. `a_new_pool_budget_makes_the_pool_again_and_every_frame_streams_again` checks the pool's size. `a_read_that_nothing_asks_for_gives_its_place_to_a_frame_that_is_asked_for` checks that unasked reads do not hold the reads' places, and the streaming test checks that a file that cannot be read a part at a time refuses its version before anything draws from it.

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
  - At High and Ultra, the sun and the lamps have channels of the traced mask, so a sample looks up no shadow map for them. These times are from before #719, when such a sample traced no ray either (see [The traced lights](#the-traced-lights)).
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

  Each span is no faster: the difference is within the spread of the summaries, at most 7% either way, not the talk's 20%. A sample's light costs far more than the lookup, and `transmittance_at` answers at once where no surface is in front. In the side view, the two modes' images differ by at most 7 of 255. So every level takes each step (see [Levels](#levels)).

**The wave's volumes and lights.** These were measured at 1280 × 720 on an RTX 5090, with `editorctl timing` medians of 9 profile summaries.

- **From the glass scene's Camera,** in the Game view, the march takes 0.415 ms at Low and 0.352 ms at High, against 0.362 ms and 0.328 ms with one volume a wave and each sample's cluster. The puff is one volume, so the walk and the segments are extra work there. Each sample's cluster in place of the list takes 0.434 and 0.363 ms, so the list is not what Low adds.
- **In heavy local light,** in the fumes sample (see [The wave's volumes](#the-waves-volumes)): four puffs that overlap, and 16 point lights, each of whose ranges reaches every puff. Each light has a [shadow view](#shadows) of the volumes, so a sample solves the moments for each light that reaches it. Against each sample's own cluster, through a temporary switch:

  | View | Level | Each sample's cluster | The wave's list |
  |---|---|--:|--:|
  | From 2.6 m, the puffs fill about half of the screen | Low | 5.54 ms | 5.20 ms |
  | From 2.6 m | High | 5.53 ms | 5.29 ms |
  | From 5.5 m, the sample's Camera | Low | 2.51 ms | 2.36 ms |
  | From 5.5 m | High | 2.53 ms | 2.38 ms |

  The list is about 6% faster. With each lane's own copy of the list and no index into a vector, the march from 2.6 m takes 5.08 ms at Low and 5.06 ms at High. Most of the time is the 16 lights' lookups at each sample, which a list does not make fewer. Each sample's cluster has the lights that reach its cluster, and the list has those of every slice that the wave crosses, so the list can be longer than a sample's cluster. The two images differ by at most 6 of 255, the frames' noise. [The shared light](#the-shared-light) lights one sample for a block of pixels where the smoke is dense (see [The shared light's cost](#the-shared-lights-cost)).
- **The occupancy walk** changed the time by less than the summaries' spread there, 5.20 against 5.37 ms at Low from 2.6 m, since each puff fills most of its box.

#### The shared light's cost

**The setup.** These are measurements of the fumes sample (see [The wave's volumes](#the-waves-volumes)) at 1280 × 720 on an RTX 5090, in a scene view.
- **The views:** from 2.6 m, where the puffs fill about half of the screen, and from the sample's Camera, 5.5 m.
- **The times:** `fume march` under temporal AA at a render scale of 100%. Each is the mean of two `editorctl timing` medians of 9 summaries, from two passes over every arm about 20 minutes apart. The two passes differ by 0.7% at the median, and by up to 9%.
- **The arms:** each row of the levels' table is an arm of the march with the row's values in place of the push's, through a temporary copy of the shader. Main's march is the shader before this phase.

| From 2.6 m | Low | Medium | High | Ultra | Against main's march |
|---|--:|--:|--:|--:|--:|
| Main's march | 5.22 ms | 5.22 ms | 5.13 ms | 4.99 ms |  |
| The reference | 5.24 ms | 5.27 ms | 5.14 ms | 4.99 ms | 0% |
| Low's row | 1.87 ms | 2.00 ms | 1.98 ms | 2.05 ms | −62% |
| Medium's row | 3.17 ms | 3.24 ms | 3.35 ms | 3.47 ms | −36% |
| High's row | 3.51 ms | 3.54 ms | 3.56 ms | 3.61 ms | −31% |
| Ultra's row | 3.99 ms | 4.00 ms | 3.78 ms | 3.81 ms | −24% |
| Half under 0.8, quarter under 0.5 | 3.14 ms | 2.98 ms | 2.87 ms | 2.83 ms | −43% |
| High's row, waves of 16 | 3.93 ms | 3.90 ms | 3.71 ms | 3.76 ms | −26% |
| High's row, waves of 8 | 5.31 ms | 5.26 ms | 5.14 ms | 5.00 ms | +1% |

| From the Camera | Low | Medium | High | Ultra | Against main's march |
|---|--:|--:|--:|--:|--:|
| Main's march | 2.19 ms | 2.28 ms | 2.32 ms | 2.35 ms |  |
| The reference | 2.21 ms | 2.26 ms | 2.31 ms | 2.41 ms | 0% |
| Low's row | 0.70 ms | 0.71 ms | 1.22 ms | 0.79 ms | −63% |
| Medium's row | 1.43 ms | 1.52 ms | 1.54 ms | 1.61 ms | −33% |
| High's row | 1.51 ms | 1.58 ms | 1.59 ms | 1.74 ms | −30% |
| Ultra's row | 1.70 ms | 1.81 ms | 1.64 ms | 1.86 ms | −23% |
| Half under 0.8, quarter under 0.5 | 1.32 ms | 1.38 ms | 1.57 ms | 1.54 ms | −37% |
| High's row, waves of 16 | 1.59 ms | 1.68 ms | 1.59 ms | 1.79 ms | −27% |
| High's row, waves of 8 | 2.20 ms | 2.25 ms | 2.34 ms | 2.42 ms | +1% |

- **The savings.** High's row takes about 30% less than main's march, and Low's row, which starts at half rate, about 62% less. The talk measured about half on its heavy smoke gadget. The levels' presets change the shadows, not the rate, so each row saves about the same at each of them.
- **Under FSR** at a render scale of 50%, where `timing` lists FSR's `upscale` pass, at Low and High, two passes:
  - From 2.6 m, High's row takes 22% less than main's march, Low's 58% less, and the reference 4% more.
  - From the Camera, High's row takes 17% less, Low's 62% less, and the reference 2% more.
- **At full rate,** the reference takes main's march's time to within 1% in both views, with the rate's vote at each step, the table and its barrier.
  - **The glass scene's puff** (see [Cost](#cost)), from the scene's Camera in the Game view: in the `Fume_Rate` view with High's row, 63% of the pixels that waves marched stayed at full rate, 12% dropped to half and 25% to quarter, the same at Low and at High. Main's march, the reference and High's row took 0.35 to 0.46 ms in two passes at each level, within each other's spread. So at this size, the shared light changes the time by less than the spread.
  - **One site of the light loop.** The shader inlines `fume_direct` twice: at the start of a round, and at a step that lights itself. That makes its DXIL 9,918 lines against main's 6,526. A version in which a round's lighting is a step of the round's own loop took 6,961 lines. In one pass, it took the same time at full rate. With High's row, it took 7 to 21% less in three of four views, and 7% more in the fourth. One pass does not settle it, so the shader keeps the two sites, and the version is left for later.
- **Smaller waves.** With the table's waves set to 16 threads by a temporary switch, a wave's deepest rate is half, and High's row takes 26% less than main's march. With 8, its deepest rate is full, and it takes what the reference takes.
- **A finished wave's round.** Before the march ended a finished wave at its round's start, such a wave dropped to its deepest rate and lit one more round, which no lane used. A temporary count found it in 1.3% of the marched pixels from 2.6 m and 2% from the Camera, all but two waves of which were at quarter rate already, and in none in the glass scene. The images and the times with and without it are the same within their spread.
- **The density lookup** decides #730.
  - With no light from the lights, so that a sample's light is its albedo times its ambient light, the reference took 0.50 ms from 2.6 m at Low and 0.84 ms at High, against 5.3 ms. So the light loop is 85 to 90% of the march at full rate.
  - A second lookup of the density at each step, at a point a third of a voxel away, added 0.31 and 0.45 ms. That is 6 to 8% of the reference.
  - A step's lookup costs the same at any rate. So it is about 9 to 13% of High's row, and 16 to 23% of Low's.

**The image.** These are measurements from 2.6 m at a Manual exposure, with nothing selected.
- **Where the rate stays full,** the frames are the same. Without temporal AA, the GI, bloom and post effects, so that each frame is the same, the reference and High's row at High drew the same pixels in the 317,984 that waves at full rate marched, and in every pixel that no wave marched. In the half and quarter waves, they differed by at most 1 of 255.
- **At each level with bloom**, the half and quarter waves differed by at most 1 of 255, except at Low, whose half waves start at the smoke's front, by up to 5. Bloom carries those changes to a few hundred pixels of full waves, by 1 of 255.
- **Under temporal AA,** 40 screenshots of each arm at High, by the waves' rates in High's row:

  | Arm | Spread, p95: full / half / quarter | Mean of 40 against the reference's: mean / p99 of the change, in the quarter waves |
  |---|---|---|
  | The reference, again | 0.24 / 0.21 / 0.09 | 0.01 / 0.21 |
  | Ultra's row | 0.22 / 0.19 / 0.13 | 0.03 / 0.72 |
  | High's row | 0.24 / 0.24 / 0.20 | 0.05 / 0.72 |
  | Medium's row | 0.23 / 0.22 / 0.24 | 0.06 / 0.72 |
  | Half under 0.8, quarter under 0.5 | 0.24 / 0.27 / 0.29 | 0.10 / 0.89 |
  | Low's row | 0.24 / 0.29 / 0.31 | 0.11 / 0.93 |

  - **The spread** is each pixel's standard deviation over the screenshots, in 8-bit codes of luma. The reference's is 0.24, 0.21 and 0.10. The rows add up to a fifth of a code of flicker where they share, and their steps between screenshots are below a code at p95, as the reference's are.
  - **The means** of the 40 differ from the reference's by a signed mean of at most 0.03 codes in any region, and by less than a code at p99. So the shared light differs from the reference only by noise that temporal AA averages.
- **Under FSR** at a render scale of 50%, with `FUME_REACTIVE` at 1, the spread at p95 in the quarter waves was 0.31 for the reference, 0.36 for High's row and 0.42 for Low's. At 0.5, High's row's was 0.33. FSR's own jitter at half the size adds about a third of a code everywhere.
- **The thresholds.** The flicker and the change in the mean grow with the savings, and stay below a code. So the levels' starting values stay, as the issue gave them. Low's row, which shares from the front of the smoke, flickers the most. Each level takes its row (see [Levels](#levels)).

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

- **The overdraw view.** In `Transparent_Overdraw`, the march adds 1 for each volume of the wave in which the pixel's ray finds density, in place of its optical depth, and writes no light. So a pixel counts at most four. A lane stops when it has found density in each volume that its ray crosses.
- **FSR.** `upscale_motion.hlsl` writes FSR's reactive mask and its transparency mask from `1 − e^−b0`, with the volumes' share lowered (see [The upscalers' mask](#the-upscalers-mask)).
- **The `Fumes` view** shows the march's light over black: `fume light`'s color, which is pre-exposed and already weighted by the transmittance in front of each step, so it is what the composite adds over the scene behind the volumes. The fog in front of the smoke is part of it, as the composite takes it. Where a view has no fumes, it is black. It is shaded, so temporal AA averages the march's grain as it does in the lit scene.
- **The `Fume_Rate` view** shows the lowest [rate](#the-rate) that each wave of the march reached: blue full, green half and red quarter, as the talk's debug view does. The march writes the color and its coverage into `fume light`, and `debug_view.hlsl` draws the color as bright as the coverage, dim where a wave marched past the smoke. It is not shaded, so it has no temporal AA, and the places do not turn.
- **An orthographic view** draws volumes, with parallel rays. Its warped depth is even from the near plane to the far plane, as it is for the sprites.
- **A reflection probe's capture** draws no volumes: its faces add no transparency passes. A fume asset's [preview](#previews) draws its fume, and the other previews draw none.
- **The view model** writes its depth with its own projection, `view_model_near / z` (see [View model](layers-and-output.md#view-model)). The march reads every pixel's depth with the camera's projection, as a sprite's test does. So on the view model's pixels, it reads `z × near / view_model_near`:
  - **Without a `view_model_near` of the camera's own,** that is the view model's own depth. A volume in front of the view model draws over it, and a volume behind it does not.
  - **With a nearer `view_model_near`,** the march reads the view model as farther than it is, by `near / view_model_near`. So a volume up to that far behind it draws over it as well.
  - **The check.** In the glass scene, with the puff where #713 placed it, a temporary `View_Model` cube 1 m from the camera stood in front of the puff, which starts 1.25 m away. With the camera's near plane of 0.05, the overdraw view counted no volume on the cube's pixels. With a `view_model_near` of 0.01, the march read the cube 5 m away, and counted the puff there.
  - **Glass differs.** The world's transparent surfaces test the view model's stencil bit, so they never draw over it. The view model's own glass draws over it and over the world (see [Layers and output: View model](layers-and-output.md#view-model)). The march and the sprites do not test it.

### The upscalers' mask

Where FSR's reactive mask is near 1, FSR takes the new frame's color. So in dense smoke, it would not average the march's noise. Where the mask is near 0, a volume that moves trails, since it has no velocity.

- **The volumes' share.** `upscale_motion.hlsl` writes the mask less `fume light`'s coverage times one minus `FUME_REACTIVE` (0.5): `1 − e^−b0 − coverage · (1 − FUME_REACTIVE)`. The march's coverage is the volumes' share of `1 − e^−b0`, weighted by the other surfaces in front of them, so the rest is the surfaces' and the sprites' as before. The pass reads `fume light`, which lives until it does (`Frame.fume_light`).
- **The cap.** AMD's manual recommends a reactive value of at most about 0.9, and says that a value near 1 is unlikely to look good. So the mask is at most `UPSCALE_MASK_MAX` (0.9), for glass and sprites too.
- **How 0.5 was chosen.** These are measurements of the fumes sample at High, from 2.6 m, under FSR at a render scale of 50%, at a Manual exposure, with High's row.
  - **Still smoke.** 40 screenshots for each value: each pixel's spread was the same at 1, 0.5, 0.25 and 0, 0.33 to 0.37 codes at p95 in any region. Below 1, the mean of the 40 in the half and quarter waves was darker than at 1, by 0.30 and 0.14 codes at 0.5 and by 0.57 and 0.38 at 0.
  - **A moving gadget.** A temporary offset swung every puff 0.8 m along x by the host's time. 100 screenshots without temporal AA or upscaling were the truth at each place of the swing. For each of 30 screenshots under FSR, the truth whose puffs are where its puffs are was found, and the change between them is the trail and the upscaler's own error, in codes of luma over the smoke:

    | `FUME_REACTIVE` | Mean change | Pixels off by more than 8 codes |
    |--:|--:|--:|
    | 1 | 0.57 ± 0.05 | 9,400 |
    | 0.5 | 0.47 ± 0.04 | 6,600 |
    | 0 | 0.62 ± 0.05 | 10,100 |

  At 0, the volumes trail. At 1, FSR takes more of each frame's noise. 0.5 was the least change in motion, by about 1.6 standard errors against 1, and flickered no more in still smoke.

## Shadows

`lib/engine/render/fume_shadows.odin` gives each light that reaches a volume a shadow view: a small map of the volumes' optical depth as the light sees it. Each texel holds the optical depth of the volumes along its ray from the light, and four power moments of where along the ray that depth is. From these, a lookup at any point gives the share of the light that reaches the point. It is the same math that the [transparency](transparency.md#transparency) has at each pixel, turned to face the light. The talk chose these maps over Beer shadow maps, which take the density as even and gave poor self-shadowing (Smolder, pp. 44 to 47).

`light_falloff` reads the map. So a volume shadows itself, the other volumes, the world, the fog and the sprites, and each sample of the march pays one lookup for a light, not a second march.

### The views

| Light | Its view | The depth that the moments span |
|---|---|---|
| Directional | An orthographic square across the light, around the boxes of its casters, with a margin of two texels. Its half side is in whole sixteenths of a meter, and its middle snaps to its texels in the render origin's space, as a cascade's does. | From the nearest to the farthest of the boxes along the light, in whole sixteenths of a meter, with one more on each side. |
| Spot | A square perspective view as wide as the cone, up to a half angle of 85°. | The distance from the light over its range. |
| Point, and an area light at its middle | One octahedral map of every direction, as the talk has. | The distance from the light over its range. |

- **Which lights.** A light has a view when it has light, its [`Light_Options`](lighting-and-shadows.md#lights-and-clusters) leave `fume_shadows` on, and its reach meets the sequence's box of a renderer that casts (`cast_shadows`).
  - A light without `Light_Options` keeps the default, on. A light with it off takes no place of the level's `views`, and no view of the frame flags it. That includes an extra view after an own view that failed: the failed frame did not commit, so the light's slot is still ready from an earlier frame.
  - A directional light reaches the casters within the shadows' distance (100 m) of the frame's views: the own view and the extra views.
  - Any other light reaches the casters that the sphere of its range meets.
  - The directional lights come first, in their order. Then come the others, by the light that they bring to the view, their brightest channel over their squared distance, as `assign_shadows` ranks them. At most the level's `views` (24 at High) lights have a view.
  - Whether the light casts the meshes' shadows does not count. A view whose `noShadows` or [Fumes toggle](#the-viewports-toggle) is on flags none of its lights, so it reads no view. The own view still plans and marches them while another view reads them (`fume_shadows_read`). When no view of the frame does, it plans none.
  - The talk's shadows are on for every light, and its overlap test leaves 10 to 20. An artist can turn one light's off there, as `fume_shadows` does here.
- **Casters.** A view marches at most `FUME_SHADOW_CASTERS` (8) casters: the nearest to the light, and for a directional light the nearest to a view of the frame. A light that reaches more is logged once.
  - A renderer with no volume to march, as at a scale of about 0, is not a caster.
  - The key keeps the casters in their entities' order. So a camera that moves, and changes which caster is nearer to it, does not make the sun's view due.
- **The sun has one view** for every caster within the shadows' distance, so volumes far apart share its texels (see #727).

### The atlas and its slots

- **Two textures** of the renderer's own: the zeroth moment in `R16_Float`, and the four moments in `RGBA32_Float`. That is 18 bytes a texel: 18 MiB at High's `atlas` of 1024², and 72 MiB at Ultra's of 2048². The talk's are 16 bits a moment (see #723).
  - They are made when a light first wants a view, at the own view's level's side, and go with every slot's view when that side changes. One union, `Fume_Shadows.atlas`, holds them, with one writer, `change_fume_shadow_atlas`. They are not transients of the graph, since a view lasts over frames.
  - They rest in the storage layout that they are made in, as the cloud shadow map does.
- **Slots.** A view takes a square slot, a power of two from the level's `min_slot` (64 at High) to its `max_slot` (256), by how much of the screen its casters cover: the largest of their boxes' spheres, as a spot light's coverage is found (`atlas_light_coverage`). `atlas_place` packs the slots, as the shadow atlas's (see [Slots](lighting-and-shadows.md#slots)).
- **A texel's middle is on the slot's edge.** Texel i of a slot of n texels is at i / (n − 1) of the view, and the record's rect starts at the first texel's middle. So a bilinear tap never reads another slot, and the octahedral map's edges, which fold onto themselves, hold the same on both sides.
- **A slot's state** is one union, `Fume_View_Slot`, with one writer, `commit_fume_shadows`:
  - free;
  - pending: a view that has a slot and has not marched yet. Its light is not flagged.
  - ready: with the view as it was marched, in the world, and a key of what it holds. The key is the view, which holds the light's pose and shape, and for each caster its entity, its transform, its asset, its shown frame, its blob's version and its density. The asset is in it since every asset's first version is 1.

  A slot belongs to a light's entity and type, so an entity with a light of two types has a view for each.
- **The record's space.** A ready slot keeps its view in the world, as the shadow atlas's cache keeps its lights. Each view of the frame writes the views' records, `Fume_Shadow_View`, relative to its own camera into the upload ring, at their slots' indices. So a move of the render origin changes no texel, and a second camera reads the same atlas.

### Updates

- **Each frame,** the own view plans the views (`fume_shadow_plan`, in `begin_fume_shadows`), after `begin_fumes` and before the lights are uploaded. A view is due when its texels do not hold its key: it is pending, its slot moved, or its key is not the plan's.
- **The budget.** At most the level's `updates` (12 at High) of the due views march in a frame:
  1. First the views without valid texels, in their order. A view whose slot moved has none, since another view can march over its old texels.
  2. Then the ready views, by their weight, 1 over their place in the order plus 1, times the frames since they marched. So the most important march most often, and the least important march too.
- **A due view that does not march** keeps its old record and its old texels, and its light reads them. So its shadow is a few frames old, and in the right place for what it shows. A view without valid texels that does not march stays pending, and its light is not flagged.
- **The commit.** The plan's slots become the state when the frame executes (`on_executed`). So a frame that fails leaves every slot as it was. A frame without views frees every slot in its commit: one without casters, without the shadow march's pipeline, or in which every view has `noShadows` or the Fumes toggle. A frame whose own view has one of them, while another view has neither, keeps its views, which that view reads.
  - A frame whose views' records find no room in the upload ring flags no light and marches nothing. Its commit keeps every slot, whose texels still hold their keys.
  - A view whose casters' records find no room does not march. It keeps its old texels where they were valid for it, and waits as pending otherwise (`demote_fume_shadow_march`).
- **The other views** draw after the own view executes, so they read the atlas as its commit left it. If the own view fails, they read it as it was.
- **How stale.** A playing volume changes its frame at its rate, so most of its views are due in most frames. The budget sets how far the least important views fall behind. With 24 views, all due in every frame, these are the most frames that a view's texels are old, from the plan's test:

  | Updates a frame | The first view | The last view |
  |--:|--:|--:|
  | 1 | 4 | 89 |
  | 3 | 1 | 27 |
  | 6 | 0 | 13 |
  | 12 | 0 | 4 |

  The Resource Monitor shows the views, those that are ready and pending, those that marched in the last frame, and the oldest's age in frames.
- **The talk** throttles the same work on consoles, and calls the shadows free. That does not carry over: Cinnabar's compute queue already runs the ambient occlusion, the GI, the reflections and the clouds beside the graphics queue.

### The shadow march

- **`fume_shadow_march.hlsl`** is the `fume shadows` pass. It has a dispatch for each view that marches, and a thread for each texel of its slot. A texel's ray goes from the light, or from a directional view's near side, through each caster of the view in turn.
- **Steps** are `step` (2) voxels of the copy that each caster draws: the copy at half the resolution at Low and Medium. They grow past `steps` (128) through a caster, as the march's steps do. Each step samples its middle, and no noise moves it from frame to frame, so a still shadow is still. The talk found that these maps take a low resolution and large steps, since the shadows are soft already.
- **Each step** adds its optical depth to the zeroth moment, and that depth times `(z, z², z³, z⁴)` to the others, with z from −1 at the view's near end to 1 at its far end.
- **Overlap needs no segments.** Moments add, so the march takes each caster's box in turn.
- **What it stores.** The lookup divides the four moments by the zeroth. A half float holds 11 bits, so a zeroth moment that the store rounds would put an error of about 5·10⁻⁴ into every moment. That is a thousand times the bias that keeps the solve stable. So the march rounds the zeroth itself, to a value that a half float holds exactly, and scales the four moments by the same ratio (`fume_shadow_store` in Odin). The division then gives back the moments that the march summed, also after the bilinear filter.
- **The pass** is on the compute queue, in the own view only. `add_fume_shadow_passes` adds it after `add_ray_scene_passes` and before the prepass. The views need only the volumes and the lights, so they run beside the prepass. Each view's casters' records are `Fume_Record`s relative to the own view's camera, as the view's own record is.
- **The pool.** The march reads the pool on the compute queue, and the ranges that frames give back are still used again at once (see [Eviction](#eviction)).
- **Missing pipeline.** Without the shadow march's pipeline, no light has a view.

### The lookup

`fume_shadow` (`fume_shadow.hlsli`) is the share of a light that reaches a point through the volumes:

1. A light with a view has the view's index plus 1 in bits 16 to 23 of its record's `flags`, above the flags that exist. `Light_Record` keeps its 80 bytes. `begin_fume_shadows` flags the records before the lights are uploaded, as `begin_clouds` flags the sun's. A light without the bits takes 1.
2. It finds the point's place in the view's slot and its depth (`fume_shadow_place` in `fume_shadow_view.hlsli`). A point outside the slot takes 1. So does a point in front of a directional view's near side, where no caster is. The moments' bound at the near end is not quite 1 behind a thin, dense volume, so such a point would otherwise take a faint shadow at any distance toward the light.
3. It takes one bilinear sample of the zeroth moment. Below `FUME_SHADOW_MIN`, the optical depth of an opacity of 0.001, the point's ray meets no smoke, and the lookup takes 1. Most points end here.
4. It takes one bilinear sample of the four moments, and solves them at the point's depth (`transmittance_from`). A point past the far end clamps to 1, where the transmittance is that of the whole optical depth. So the ground behind a column of smoke is in its shadow at any distance inside the view.

- **`transmittance_from`** (`moments.hlsli`) is the screen moments' solve, with its constants as arguments. `transmittance_at` gives it the screen's. The shadows' have names of their own, so that #723 can change them: `FUME_SHADOW_BIAS`, `FUME_SHADOW_BIAS_VECTOR` and `FUME_SHADOW_OVERESTIMATION`. For now they are the screen's: a bias of 5·10⁻⁷ toward `(0, 0.375, 0, 0.375)`, and an overestimation of 0.25, which the MBOIT paper uses throughout.
- **Where.** `light_falloff` multiplies a flagged light's color by it, for every kind of light.
  - `light_at`, the forward pass's, looks it up only for a surface that faces the light, as it does the light's own shadow.
  - `area_light_at`, which the forward pass takes for an area light in place of `light_falloff`, multiplies it at the light's middle.
  - `Frame_Constants` holds the two textures, a clamping bilinear sampler, and the records' place in the upload ring.
- **The filter.** The lookup samples `RGBA32_Float` bilinearly, with no comparison filter. The D3D12 backend makes its device at feature level 12_0, and Direct3D's format table for 12_0 requires filtering for `R32G32B32A32_FLOAT`. So every device that the backend accepts can filter it, and the lookup has no path with four loads. No other backend exists. A Vulkan or a Metal backend would need to check the format's linear filter (`VK_FORMAT_FEATURE_SAMPLED_IMAGE_FILTER_LINEAR_BIT`, or the device's 32-bit float filtering), and weigh four loads where it is missing.

### Who reads it

Every pass with the light loop reads the atlas, and declares its read where it declares the cloud shadow's (`declare_fume_shadow`):

- the forward pass, and the transparent and sorted surfaces;
- the sprites' light, the sprite renderers and the fog's injection;
- the march itself;
- the GI's hit light and the voxel cones' injection.

So a volume darkens the wall behind it, a shaft of fog under it and a puff of sprites beside it. A smoke gadget thrown at a lamp darkens the room. A reflection probe's capture copies the lights without their views, as it does for the cloud shadow, so a probe sees no fume shadow.

### In the glass scene

The sun, the Lamp, the spinner's lamp and the Spot each have a view of the puff. The checks compared each frame against the same frame with no views, at High, from the scene's Camera, with a temporary switch that was taken out before the commit:

- **Each kind of light** darkens the puff itself and the floor under it: the sun by up to 59 of 255, the Spot by up to 36, and the point lights by up to 35. These are the most of each difference after a 5×5 median filter, which leaves out single pixels. The frames' own noise is up to about 10 of 255 either way.
- **The Spot's view** also darkens the moment-based green glass and the floor to the puff's left.
- **Low, Medium and Ultra** look as High does in captures of the lit frame, with no comparison against a frame without views.
- **The fog.** With the fog 30 times the scene's, the `Fog` debug view shows the Spot's shadow as a shaft to the left of the puff. The sun's and the lamps' shafts are short, from the puff to the floor 0.75 m below, and mostly behind the puff from the camera. They show as up to 4 of 255 there.
- **The sprites.** The particles do not step in Edit, so no capture shows the sprites in the shadow. Their light pass reads the atlas through `declare_lighting`, as the forward pass does.

### Tests

- `a_slabs_shadow_is_its_transmittance_in_front_of_it_inside_it_and_past_it` runs an Odin port of the shadow march's sums and of `transmittance_from` (`fume_shadow_sum`, `fume_shadow_store` and `fume_shadow_transmittance`) through an even slab of three optical depths. A point in front of the slab takes more than 99% of the light, a point past it the slab's transmittance within 2%, and a point in its middle the slab's share in front of it within 0.1. The transmittance never grows with the depth.
- `the_shadow_store_keeps_the_moments_over_the_zeroth` checks the rounding of the zeroth moment, also after a bilinear blend of two texels.
- The plan's tests run `fume_shadow_plan` frame after frame:
  - `a_shadow_view_marches_again_only_when_what_it_holds_changes`;
  - `the_budget_marches_views_without_texels_first_then_the_furthest_behind_for_their_weight`;
  - `a_view_whose_slot_moves_waits_as_pending_when_the_budget_leaves_it_out`;
  - `every_view_marches_within_a_wait_that_its_place_bounds`, which gives the table in [Updates](#updates);
  - `two_lights_of_one_entity_keep_a_view_each`.
- `a_light_that_reaches_a_fume_has_a_shadow_view_of_it_in_every_view`, on the null backend, checks that a sun and a point light beside a fume are flagged in the own view and in an extra view, that only the own view marches, on the compute queue, and that the world pass reads the atlas and no pass reads it before the march. A fume that does not cast makes no atlas. A frame that fails leaves every slot as it was, the next marches the light that moved, a level with another atlas size makes the atlas again and marches every view again, and a renderer that stops casting leaves no views.
- `a_sun_view_keeps_its_texels_as_the_camera_moves_between_its_casters` checks that the sun's view of two fumes does not march again when the camera moves from nearer one to nearer the other.
- `a_light_has_a_fume_shadow_view_unless_its_options_turn_fume_shadows_off` has one light of each type with `fume_shadows` off. None of them has a view in the own view or in an extra view. A lamp without `Light_Options` and a lamp with the default have one each. With the option on, every light has one. When the option goes off again in a frame that fails, every slot stays as it was, and the extra view still flags none of those lights.

### The shadows' cost

The setup is the march's (see [Cost](#cost)): the glass scene from its Camera, at 1280×720 on an RTX 5090, with `editorctl timing` medians of 9 summaries.

**A view's march** (`fume shadows`). A temporary change made each view due in every frame, and fixed its slot's size:

| Slot | Directional | Spot | Point |
|--:|--:|--:|--:|
| 64² | 0.016 ms | 0.015 ms | 0.019 ms |
| 128² | 0.014 ms | 0.013 ms | 0.017 ms |
| 256² | 0.014 ms | 0.013 ms | 0.016 ms |

- The four views together take 0.017 ms at 64² and 0.018 ms at 256².
- So on this GPU, the pass takes about as long as one wave's march through the puff, at every size up to 256². The views and the slots' sizes add little.
- In a still frame no view is due, and the pass does not run.

**The lookups.** Each frame with the lights flagged was timed against the same frame without views, and with `noShadows`, which has neither the views nor the shadow maps:

| Level | Pass | With views | Without | `noShadows` |
|---|---|--:|--:|--:|
| Low | world | 0.072 ms | 0.062 ms | 0.056 ms |
| Low | transparent | 0.051 ms | 0.042 ms | 0.041 ms |
| Low | fume march | 0.387 ms | 0.275 ms | 0.171 ms |
| Low | fog inject | 0.013 ms | 0.010 ms | 0.008 ms |
| High | world | 0.065 ms | 0.056 ms | 0.056 ms |
| High | transparent | 0.045 ms | 0.040 ms | 0.038 ms |
| High | fume march | 0.357 ms | 0.171 ms | 0.182 ms |
| High | fog inject | 0.016 ms | 0.014 ms | 0.011 ms |

- **Against the talk's 30%.** At Low, four lights have views, and two have shadow maps: the sun's cascades and the Lamp's atlas. Each light is a rough unit, since each reaches different pixels.
  - In the world pass, the views cost 0.010 ms and the shadow maps 0.0065 ms. That is about 0.0024 against 0.0033 ms for each light, or about 75%.
  - In the march, the views cost 0.112 ms and the shadow maps 0.104 ms. That is about 0.028 against 0.052 ms for each light, or about 55%.

  So a lookup costs about twice the talk's share. Each flagged light loads its view's record of 80 bytes, and samples the zeroth moment at every point that it reaches. The moments' solve runs at each point in the smoke's shadow.
- **The march** doubles at High, from 0.17 to 0.36 ms. At High the traced lights take no shadow maps at a sample, so the views are most of its lights' cost. Each sample looks up the four lights' views, and every sample is in the smoke's own shadow, so each solves the moments. [The shared light](#the-shared-light) lights one sample for a block of pixels where the smoke is dense (see [The shared light's cost](#the-shared-lights-cost)).

## Views

Every [view](frame.md#views) of a frame draws the fumes, and the slots step once. The frame's own view steps them in `begin_fumes`, asks for their sequences and their frames, streams the frames into the pool, and finds the renderers that the frame shows. Then each view, the own view first, runs `begin_fumes_draw`: it culls, orders and bins those renderers for its own camera. It steps no clock, asks for no sequence and copies nothing. A view whose [Fumes toggle](#the-viewports-toggle) is off does not run it, so it has no fumes, while `begin_fumes` still streams them for the others. Each view marches its own records with its own camera. The own view also plans and marches the lights' [shadow views](#shadows), and every view writes their records relative to its own camera.

## The editor

### Previews

A fume asset opens in a preview beside the viewport, as an effect does (see [Particles: Previews](particles.md#previews)): a double click in the content browser, or its menu's Open Preview. The preview plays the fume over the preview's ground, and its button opens the fume's text in the script editor. Each save shows once the daemon cooks it.

- **The editor's side.** The game's `editor` package finds that the preview's blob is a fume's (`Preview_Kind.Fume`), sets `Preview_Desc.fume` with the fume's GUID in `material`, and draws the preview in every frame that it can, since the fume plays. A preview that shows another asset gives back what the renderer kept for the old one (`render.preview_release`), as closing it does.
- **A slot of its own.** Each preview's fume has a clock in `Fumes.previews`, by the preview's id, of `gpu.MAX_PREVIEW_TARGETS` (4). A frame that draws a fume's preview opens it, or starts it again for another fume (`set_fume_preview`, its one writer). `preview_release` closes it, and so do Close, another asset and the end of the session. A closed preview's sequence leaves in the next frame that nothing else asks for it.
- **It plays by the host's time,** `MAX_FUME_DELTA` at most, in every frame, also one in which the editor draws another preview. Its sequence stays while it is open. A fume that holds or clears stays at its end, held or cleared, for `FUME_PREVIEW_REST` (1 s), and then plays again, since nothing else starts a preview again. `begin_fumes` plays it through the same steps as a renderer (`play_fume`): it asks for its frames at the own view's copy, and draws the nearest earlier resident frame, or the old stream's, while its frame streams. Only a frame that draws the preview marks its frame as drawn, which keeps it from eviction. A preview is not a late renderer, so a render out does not wait for one.
- **Where it stands.** The sequence's box stands on the ground, its middle over the ground's middle, unturned and at a scale of 1 (`fume_preview_pose`). While a new blob streams, the old stream's frame stands, and is framed, by its own box. The camera orbits the box's middle, once the fume's head is read, and the ground is at least twice the box's width. The editor's orbit starts 4 m away, which frames a box of `FUME_PREVIEW_RADIUS` (1.5 m) in radius, so a larger fume's camera is farther by its box's radius over that: the whole fume shows at first, and the zoom keeps its steps. The campfire's plume fits whole.
- **What draws it.** The effect preview's frame of its own (`add_effect_preview_passes`) writes the preview's records and tiles with `fume_view_draws` in place of the particles, then the transparency passes march them. The preview marches at the own view's level, whatever a viewport's toggle. It has one directional light and the ambient light: no shadow views, no clusters, no GI and no fog.
- **The projection.** A preview's `Frame_Constants` and its frame carry the view's `projection`, which the march's rays read, and which the sprites' binning reads for a sprite's size in pixels (`view_pixel_meters`).

### Picking

A click on smoke selects the renderer whose volume is there, where the smoke shows as much as a glass's opacity must (see [Transparency: The editor](transparency.md#transparency)). A click on thinner smoke selects what is behind it.

- **The march writes a pick.** Under `Frame_Desc.keep_ids`, the march notes, for each pixel, the step at which its coverage first reaches `TRANSPARENT_ID_CUTOFF` (1/255), and the volume with the most of the step's extinction (`fume_pick_step`, `fume_dominant`). The coverage there is the march's so far, with the open span's. Where a span takes the other surfaces once, that can be more than the flush then gives, so the march checks the coverage at its end too. At its end, where the coverage that the composite takes reaches the cutoff too, it writes the volume's entity ID into `fume ids` (`R32_Uint`) and the step's depth into `fume id depth` (`R32_Float`), and 0 everywhere else. The records' entity IDs follow the records in their upload. A view without `keep_ids`, such as the Game view, notes nothing.
- **The `fume ids` pass** comes after the transparent surfaces' IDs. It is a triangle over the view (`fume_ids.hlsl`) that writes each pick's ID and depth where its depth is nearer than the pixel's and its stencil is not the view model's, as glass's IDs are. So glass in front of the smoke keeps its ID, smoke in front of glass takes it, and a click on the view model never picks smoke behind it.
- **The depth.** The pick's depth is the depth of its step, `device_depth` of the step's view depth, so a pick reports where the smoke reaches the cutoff. The outline follows the smoke's IDs, besides its box.
- **The cutoff** is glass's, so smoke that shows at all takes the click. Smoke far thinner than its edges' fade lets a click through only where it does not show.
- **What it costs.** In the fumes sample, at 1280×720 on an RTX 5090, with `editorctl timing` medians of 9 summaries, the march took the same with the pick as with it compiled out, within the summaries' spread. The sample's lights trace no shadows, so this is the plain march. The `fume ids` pass takes 0.006 ms.

  | View | Level | With the pick | Compiled out |
  |---|---|--:|--:|
  | Scene, with IDs | High | 1.820 ms | 1.796 ms |
  | Scene, with IDs | Low | 0.344 ms | 0.347 ms |
  | Game, without | High | 1.776 ms | 1.850 ms |
  | Game, without | Low | 0.268 ms | 0.269 ms |

### The viewport's toggle

The viewport's Show menu has `Fumes`, which turns the volumes and their shadows off in that viewport alone (`Feature.Fumes`, `Viewport_Settings.no_fumes`). `apply_debug` sets `Fume_Settings.off` from it.

- **A view with it off** has no fumes: no march, no ambient pass, no composite read and no IDs. Its lights read no shadow view of the volumes, and its passes neither bind nor read the atlas.
- **The own view with it off** still steps the clocks, streams the frames, and plans and marches the shadow views while another view that draws reads them. So the other viewports keep their volumes and shadows. It uploads the views' records only when it marches one. With the toggle or Shadows off in every view that draws, no view reads the shadow views, so none is planned and every slot is freed. An extra view that does not draw, as one without a size, does not count.
- **The Shadows toggle** works the same way for the fumes' views: the view's lights read none, and the others keep theirs.

### Tests

- `a_pick_is_the_volume_where_the_coverage_reaches_the_cutoff` runs Odin ports of the pick (`fume_pick_step`, `fume_pick_kept` and `fume_dominant`). A thin volume in front of a dense one picks the dense one where it starts, smoke under the cutoff picks nothing, and glass in front, which dims every step, moves the pick deeper.
- `a_frame_with_fumes_marches_them_in_every_view` checks that a view with `keep_ids` has the `fume ids` pass, and that a view without it, the overdraw view and a frame without the march's pipeline have none. It also checks that the `Fumes` debug view reads the march's light.
- `a_fumes_clock_steps_in_play_and_for_a_selected_renderer_in_edit` checks that a preview's clock stays at the end of a sequence that clears for its rest, and then plays it again.
- `a_fume_preview_plays_on_a_frame_of_its_own`, on the null backend, checks that a preview's fume streams and marches on the preview's frame, that its clock steps by the host's time also in a frame without the preview, which keeps its sequence and does not draw its frame, that it counts as no late renderer and no view, and that its sequence leaves once the preview is released.
- `a_viewport_without_fumes_draws_none_and_its_lights_read_no_shadow_view` turns the toggle off in the own view and then in an extra view: the view marches nothing and flags no light, while the other view marches and reads the views that the own view still marches. The own view's Shadows toggle keeps the views, and the own view, hidden, reads no atlas. With no view that draws and reads them, the own view plans none, and a view that reads them again has them marched again. An extra view that does not draw does not count as one that reads them. It also checks the views that the stats count.
- `a_fume_opens_in_a_preview_that_plays`, in the `editor` package, checks the preview's kind and its desc, that it draws again in every frame, and that another asset releases what the renderer kept. `AFumeOpensInAPreviewAsAnEffectDoes`, in the editor's tests, checks that a double click opens a fume's preview.

## Levels

The look is the asset's and the component's, the same at every level. The quality chooses the cost with two fields of `render.Quality`: `fumes`, a level, and `fume_pool`, a budget in MiB (see [Quality](quality.md#levels)). There is no `Off`: a scene without a `Fume_Renderer` adds no passes. The viewport's [toggle](#the-viewports-toggle) is not a level.

| Level | Copy | Step, voxels | Most steps | Light: first rate, half under, quarter under | Other surfaces | Atlas, slots | Views, updates a frame | Pool |
|---|---|--:|--:|---|---|---|---|--:|
| Low | Half | 1.5 | 64 | Half, –, 0.5 | Each step | 512², 64 to 128 | 8, 4 | 64 MiB |
| Medium | Half | 1 | 96 | Full, 0.6, 0.3 | Each step | 1024², 64 to 256 | 16, 8 | 128 MiB |
| High | Full | 1 | 128 | Full, 0.5, 0.2 | Each step | 1024², 64 to 256 | 24, 12 | 256 MiB |
| Ultra | Full | 0.75 | 192 | Full, 0.35, 0.12 | Each step | 2048², 128 to 512 | 32, 16 | 512 MiB |

- **Where they are.** `FUME_PARAMS` in `fumes.odin` holds the copy and the march's values, and `FUME_SHADOW_PARAMS` in `fume_shadows.odin` the shadows'. `FUME_POOLS` in `quality.odin` holds the pools. The march's values reach the shader as constants of its push, so a level costs no pipeline.
- **The copy.** Low and Medium stream the copy at half the resolution where the asset has one, and full resolution otherwise. The step is in voxels of the copy that a renderer draws, so Low's 1.5 is 3 voxels of the full copy.
- **The other surfaces.** Every level reads them at each step. The issue gave Low and Medium each span, but each span measured no faster, and it differs by up to 7 of 255 where glass is inside the smoke (see [The other surfaces](#the-other-surfaces)).
- **The shadows.** The shadow march takes `step` (2) and `steps` (128) at every level, in voxels of the copy that each caster draws.
- **Which view's level.** Each view marches at its own level. What the views share takes the frame's own view's level: the copy that streams, and the shadows' atlas, slots, views and updates, which `Fume_Shadows.params` keeps, so every view writes its records for the atlas as it was made.
- **A new level, while the game runs,** takes effect in the next frame. A new atlas size makes the atlas again: its textures go once the GPU is done with them, and every slot is free, with no wait for a commit, since no frame's work makes it (`change_fume_shadow_atlas`). A new copy streams beside the old one (see [A new blob or copy](#a-new-blob-or-copy)). A new pool makes the pool again (see [The pool's size](#the-pools-size)).
- **No traced slots.** The issue's column of traced slots went with #719, whose rays at each lit sample have no slots (see [The traced lights](#the-traced-lights)).
- **These numbers are where to start.** The shared light's thresholds come from [its measurements](#the-shared-lights-cost), and the copies from [How much it streams](#how-much-it-streams), which kept High's full copy. The others are the issue's, and none of them is measured.

## Limits

- **Old shadows.** A light's shadow view of the volumes can be a few frames old when the budget leaves it for later (see [Updates](#updates)).
- **An area light's shadow** of the volumes is that of its middle, as the fog sees the light.
- **The sun has one view** for every volume within the shadows' distance, so volumes far apart share its texels (#727).
- **Mirrors see no fume shadow.** A reflection probe's capture copies the lights without their shadow views.
- **The shadow views take the casters' sequence boxes,** so a view around a sequence whose frames move far marches empty texels too.
- **A thin, dense volume** in a view of a long range shadows a little in front of itself, between it and the light, as the moments' bound does. A volume across 1% of a light's range, at an optical depth of 6, lets 0.89 of the light through half its depth in front of it, and 0.69 at its near side. In front of a directional view's near side, it casts none.
- **The traced lights' rays cost.** Each lit sample traces a ray toward each light of the mask that reaches it, 0.10 ms in the fume shaft scene. A ray starts at its sample with no offset, so a sample that touches an opaque surface can be shadowed by it.
- **The rays' light is hard.** A ray goes toward a light's middle, so a light with a size casts a hard shadow in a volume.
- **The world probes' light is at a volume's middle.** Each volume takes one ambient light, at the middle of its shown frame's box, so a large volume in a place where the light changes takes the light of one place. A middle in a wall, where no probe answers, takes the frame's ambient light.
- **The ambient light follows what is behind a volume, without the world probes.** Each ray takes the GI at its own pixel's surface, or the frame's ambient light on the sky. So where the background changes, as at a horizon behind a puff, the puff's ambient light can change too. Under the glass scene's sky, with its ambient light alone, a dense puff in front of the horizon showed a step of about 10% there, in 8-bit values on the screen.
- **The shared light is a block's.** Below full rate, a sample takes the lights' light of two lit samples of its block, at its step and a neighbor's, blended (see [The shared light](#the-shared-light)). So where the light changes within a block or a round, as at the edge of a shadow inside the smoke, it is spread over 2 or 4 pixels and over the round's steps. Temporal AA averages the places as they turn. Without it, the places stay, and so does their pattern.
- **The rate is the wave's,** and it does not rise again in a frame. A wave whose lanes enter the smoke at different depths stays at full rate until its last lane is inside. Where the rate changes from one wave to the next, the waves' blocks can show in the `Fume_Rate` view.
- **Rounds stay inside a segment.** A short segment's last round shares fewer steps. A segment of one step has one lit sample, which the whole block takes as it is.
- **Smaller waves share less.** A wave shares only at a rate whose blocks it holds whole: on 16 lanes, never at quarter rate, and on 8, never. Only an RTX 5090, with 32 lanes, was measured. Smaller waves were run through a temporary switch of the table.
- **16 lights a wave.** A wave's list holds at most `FUME_LIGHTS` (16) punctual and area lights, nearest slice first. Past that, the farther lights do not light the wave's samples. The list's slices include the gaps between volumes, so lights that reach only a gap can take places that a farther volume's lights need.
- **A glow needs density.** A sample's emission counts by its opacity, as a sprite's does in the moments' composite. So a medium that glows and has no density cannot show, and a flame shows only where its smoke is above the `threshold` (see [Content: Emission](../content/kinds/fumes.md#emission)).
- **A glow lights nothing else.** A fume's emission does not light a surface, the GI, the fog or another volume, and casts no light into the shadow views. A light in the fire gives the world its light.
- **The renderer does not change the glow's row.** `tint` colors the scattered light only, and `density` changes the glow only through the opacity. A blackbody's kelvins and intensity are the asset's, so a fire that cools in a game needs a sequence that cools.
- **A blackbody is dimmer at Low.** The copy at half the resolution resamples the grid at twice the voxel, which smooths its values before the row's T⁴, and the light of a mean temperature is less than the mean of the lights. So Low loses more of a blackbody's glow than of a curve's: on the campfire's frames, the shown luminance falls 9% with a blackbody and 4% with the curve, and over the explosion's fireballs at night 2 to 11%.
- **The occlusion does not follow the entity's scale.** A volume at a scale of 2 is twice as dense across, and its occlusion is still the one at a scale of 1.
- **The fog of a span is at its mean depth.** Within a span of 16 m, every step takes the fog at the span's mean depth. That is exact for a span of one step.
- **Four volumes a wave.** Where more than four volumes overlap in a wave's pixels, the wave marches the four that its lanes enter first, and draws nothing of the others. The choice is the wave's, so where it changes from one wave to the next, it can show the blocks of the waves.
- **The walk keeps the holes.** The occupancy walk tightens a ray's ends to the groups of bricks, and steps through the empty groups between them.
- **No velocities.** A moving volume leaves what temporal AA's clip lets through. Under FSR, the volumes keep half their share of the reactive mask, so a fast volume can leave a faint trail (see [The upscalers' mask](#the-upscalers-mask)). Without temporal AA or an upscaler, the march's grain and the shared light's places are a fixed pattern.
- **Always behind some surfaces.** Sorted and additive surfaces are always in front of a volume.
- **Over the view model.** A volume in front of a view model draws over it, unlike glass. With a nearer `view_model_near`, so does a volume a little behind it (see [Other views and modes](#other-views-and-modes)).
- **The pick's depth is in front of what is behind it.** The `fume ids` pass writes the smoke's depth into the view's depth, as glass's IDs do. So an icon behind the smoke is hidden where the smoke reaches the cutoff, and tested debug lines behind it, a selected fume's own back edges among them, draw at the hidden part's alpha (see [Layers and output](layers-and-output.md#debug)).
- **No pick in the overdraw view**, which writes no light and no coverage, and none on the view model's pixels.
- **The pick is jittered.** The march's steps take blue noise, so where smoke is just at the cutoff, or where two volumes meet at about the same depth, a pixel's pick can change from frame to frame. In the fumes sample, the outline of a selected puff is steady around the smoke, and shows a few dashes that come and go where another puff stands in front of it.
- **Fumes off in every view still streams.** The own view still steps the clocks and keeps the renderers' frames streaming and resident, so the volumes show at once when a view turns them on again. Only the shadow views stop.
- **The previews have no shadows.** A fume's preview has one directional light and the ambient light, with no shadow views, no clustered lights, no GI and no fog.
- **Frames of at most 8 MiB**, decompressed. A frame of a 256³ grid with 15% of its bricks occupied is about 2.5 MiB.
- **Late frames.** A renderer whose frame is not resident yet draws an earlier one, or nothing (see [Late frames](#late-frames)). A sequence that plays faster than its frames stream steps unevenly.
- **The renderers' order.** The frames are wanted by how far ahead they are, and then in the renderers' order in the world, not by their distance from the camera. So in a full pool, a far renderer's frame can come in before a near one's.
- **Four frames ahead.** A renderer asks for `FUME_AHEAD` (4) frames ahead of its clock. A renderer that jumps, as a cutscene that scrubs a paused renderer, asks for frames that are not resident yet, and is late until they are.
