# Fumes

Fumes are `.fume` text files in the content roots. A fume is a sequence of frames of density, such as smoke, steam or dust simulated in EmberGen or Houdini, with how it plays and how it looks. The cooker packs each frame into sparse bricks of 4-bit density. A `Fume_Renderer` places a fume in the world and plays it, and a march draws it among the transparent surfaces (see [Rendering: Fumes](../../rendering/fumes.md#fumes)). The design follows IO Interactive's Smolder (SIGGRAPH 2026), with the differences in [Where it differs from Smolder](#where-it-differs-from-smolder).

`just fumes` runs `cook fumes --cache build/<target>/content --config dev|release --root game=<content root> --root engine=lib/engine/content`. The daemon cooks fumes like any other kind (`tools/cook/fumes.odin`).

```
fume 1
source = puff 1.5 7     # a radius in meters and a seed
rate = 30
end = loop
extinction = 8
albedo = 0.85 0.85 0.85
anisotropy = 0.3
```

**In this document:** [The text](#the-text) · [The puff](#the-puff) · [The blob](#the-blob) · [The cook](#the-cook) · [How much memory](#how-much-memory) · [Where it differs from Smolder](#where-it-differs-from-smolder)

## The text

- **The first line** is `fume 1`.
- **Each other line** is `<setting> = <value>`. A setting is given at most once.
- **A `#` starts a comment** at the start of a line, or after a space or a tab. A `#` inside a word, as in `smoke_####.vdb`, is part of the word, and so is one at the start of a value, as in `frames = ####.vdb 1 120`.
- **A fume names its frames or a source**, not both.

| Setting | Values | Default |
|---|---|---|
| `frames` | A path beside the file, with a run of `#` for the digits of the frame's number, then the first and the last number: `frames = smoke/smoke_####.vdb 1 120` names `smoke/smoke_0001.vdb` to `smoke/smoke_0120.vdb`. A path without `#` is one still frame, with no numbers. At most 10,000 frames. The cooker does not read OpenVDB files yet, so a fume with `frames` is a problem on its line. | none |
| `source` | `puff <radius> <seed>`: a ball of noise that the cooker makes, in place of `frames` (see [The puff](#the-puff)). | none |
| `grid` | The name of the frames' float grid. | `density` |
| `rate` | Frames a second, above 0. | 30 |
| `end` | What the sequence shows after its last frame: `loop` to the first; `hold` the last; or `clear`, nothing, for a burst such as an explosion. | `loop` |
| `scale` | Meters for each unit of the frames' files, above 0. | 1 |
| `up` | The frames' up axis, `y` or `z`. | `y` |
| `voxel` | The size of a voxel in meters. 0 keeps the source's. | 0 |
| `threshold` | A density below this share of the sequence's largest is empty. From 0 to below 1. | 0.004 |
| `mips` | 1, or 2 for a copy at half the resolution as well. | 2 |
| `extinction` | The optical depth of a meter at a density of 1. | 8 |
| `albedo` | The share of the light that the medium scatters: one value for every channel, or one each for red, green and blue, each from 0 to 1. | 0.8 |
| `anisotropy` | Henyey-Greenstein's g, from -0.95 to 0.95, as the fog's. | 0.2 |

`grid`, `scale` and `up` are for the frames' files. A puff is in meters already, so it does not use them, and each of them on a puff is a warning on its line. A warning does not stop the cook.

- **Problems** have their line. They include:
  - a first line that is not `fume 1`;
  - a line without `=`, an unknown setting, or a setting given twice;
  - a value that is not one that the setting takes, or that is out of its range;
  - both `frames` and `source`, which names the second; or neither, which names line 1;
  - a `frames` path with two runs of `#`, numbers without `#` or `#` without numbers, a first number below 0 or after the last, more than 10,000 frames, or a last number with more digits than its `#`s.

  A fume with a problem keeps its old blob, so the running game keeps the last good version.
- **The cache key** covers the cooker version, the layout, the source path, the source and the GUID.
- **The editor** opens a fume in the script editor. It is among the effects in the content browser.

## The puff

`source = puff <radius> <seed>` is a fume that the cooker makes, with no files. It is one frame: a ball of the radius, in meters, filled with four octaves of value noise from the seed, which falls off to 0 toward the ball's edge. The engine's default fume (`lib/engine/content/fumes/default.fume`), the tests and every phase before the cooker reads OpenVDB use it.

- **The voxel** is the radius over 32 when `voxel` is 0, so the ball is 65 voxels across.
- **The noise is a function of the place in meters**, not of the voxel. So the copy at half the resolution samples the same puff at every other point of the first, and holds no density above the first's largest.
- **A puff over 512 voxels across** is a problem, on the `source` line. Each job holds its frame's samples as floats, and 512³ of them are half a gigabyte. So is a puff whose radius is too small for an f32 to hold its voxel.

## The blob

A `Fume_Blob` (`lib/engine/asset/format/fume.odin`) holds:

- **A header:** the frame count, the rate, the end rule, mip 0's voxel in meters, the sequence's largest density, the look (extinction, albedo, anisotropy), and the box of every frame of every mip, in meters. The renderer culls and fits shadow views with this box, which does not change as the sequence plays.
- **A table of `Fume_Frame` records:** mip 0's frames, then mip 1's. Each has:
  - its LZ4 block's offset, compressed size and size, and the block's `fnv32a` checksum;
  - its brick count;
  - its grid: the lattice point at its corner (`origin`), which is a whole number of groups, and its groups on each axis (`extent`);
  - its own tight box in meters, where its density can be above 0, which the march tests rays against;
  - the offsets of its parts in the decompressed block.
- **The frames' blocks.** Each frame of each mip is one LZ4 block, so the runtime can read one frame without the others, as it reads a mesh page. A frame without density has no groups, no bricks and no block.
- **The source path.**

Lattice point `n` of mip `k` is at `n × voxel × 2^k` in the fume's space. A frame's samples are at its lattice points, and a lookup between them is trilinear.

### A frame's data

Decompressed, a frame's block is its groups, its bricks, their ranges and its occlusion, in that order. The bricks start at a multiple of 16 bytes, and the occlusion and the block's size at a multiple of 4.

- **Groups.** The frame's grid is a whole number of groups of 4×4×2 bricks, x fastest. Each group is two `u32`s:
  - a mask, with a bit for each brick that has density;
  - the index of the group's first brick among the frame's bricks.

  A bit's brick is `first + countbits(mask & ((1 << bit) - 1))`, with `bit = x | y << 2 | z << 4` inside the group. A march that walks the groups skips a group whose mask is 0, which is 16×16×8 voxels of empty space.
- **Bricks.** A brick covers 4×4×4 voxels, but stores 5×5×5 samples. The last sample on each positive axis repeats the next brick's first, so a trilinear lookup reads one brick (Smolder, p. 64).
  - A brick is 64 bytes: 125 codes of 4 bits. The sample at `x + 5y + 25z` is in the bits from `4 × (x + 5y + 25z)`, so an even sample is a byte's low half.
  - The last 12 bits are 0.
- **Ranges.** Each brick has 2 bytes in an array beside the bricks, at the brick's index: its minimum and its maximum, a byte each, on a square-root scale of the sequence's largest density. A byte `b` is `(b / 255)²` of the largest.
  - A sample is `lerp(min, max, code / 15)` times the largest.
  - The cooker rounds the minimum down and the maximum up, so the range holds every sample, and gives each sample its nearest code. A sample of 0 in a brick decodes to 0.
- **Occlusion.** One byte for each block of 8×8×8 bricks (2×2×4 groups), x fastest: the mean transmittance from the block to the outside of the frame's grid, at the fume's own extinction, from 0 to 255 (see [The cook](#the-cook)). The march blends it between the blocks' middles, then raises the blend to the power of the component's `density` (see [Rendering: The baked occlusion](../../rendering/fumes.md#the-baked-occlusion)).

`fume_view` checks the header, the counts, and that each frame's block is inside the blob with the sizes and offsets that its counts give. After LZ4, `fume_frame_parts` checks that each group's `first` counts the bricks before it, and that they add up to the frame's bricks. `fume_brick_at` and `fume_sample` read a brick as the march does.

## The cook

1. **The text.** The cooker parses it and reports its problems.
2. **The source.** A puff fills its ball with noise (see [The puff](#the-puff)).
3. **The largest density.** One job for each frame finds its largest density. The sequence's is their largest.
4. **The threshold.** Each sample below `threshold` of the largest is 0.
5. **Bricks.** The grid covers the groups of the bricks that hold a sample above 0. A sample on a brick's face is in both bricks that share it. Each brick with a sample above 0 is kept, with its range and codes. An empty brick beside a kept one has only samples of 0, so the kept brick's border is 0 as well, and the lookup is the same from both sides.
6. **Occlusion.** For each block, 64 rays start at uniform random points in the block, go in uniform random directions, and step a voxel at a time to the edge of the frame's grid (Smolder, p. 60). The randomness comes from the frame and the mip, so a cook gives the same blob.
7. **The half-resolution copy.** With `mips = 2`, each frame cooks again at twice the voxel size. A puff is made again at that size.
8. **The blob.** Each frame of each mip is one LZ4 block.

- **Jobs.** Each frame of each mip cooks as a job on `parallel_for`, the full resolution first, as the loose textures do, with its cap on threads by memory. Each job counts itself done for the progress, and keeps its block on the heap until the fume's blob is written.
- **The kind** is `fumes`, with the extension `.fume`, in `cook all` and as `just fumes`.

## How much memory

This is arithmetic, not a measurement, for a sequence of 120 frames with an assumed share of occupied bricks, before LZ4:

| Part | 256³ voxels, 15% of bricks | Half resolution, 25% of bricks |
|---|--:|--:|
| Groups, 8 bytes for 32 bricks | 64 KiB | 8 KiB |
| Bricks, 64 bytes each | 39,322 bricks, 2.40 MiB | 8,192 bricks, 0.50 MiB |
| Ranges, 2 bytes for each brick | 77 KiB | 16 KiB |
| Occlusion | 512 bytes | 64 bytes |
| One frame | 2.54 MiB | 0.52 MiB |
| 120 frames | 305 MiB | 63 MiB |

The half-resolution copy is 79% smaller here, near the talk's 80 to 85%. The engine's default puff, 65 voxels across, is about 90 KB in the cache, with its copy and after LZ4.

## Where it differs from Smolder

- **No index for each brick.** The talk stores a 16-bit index for each brick, and its artists reached the limit of 65,535 bricks a frame. Here the groups' masks are also the index, so a frame has no such limit.
- **The ranges.** The talk's slide says "2 byte min/max values for brick / 4 bits / voxel" (Smolder, p. 62), and no more. A byte each, on a square-root scale, in an array beside the bricks, is this design's reading of it. The talk tried 2 bits for each voxel and saw the shadows lose detail, so 4 bits stay.
- **Frames are separate blocks** from the first version, so they can stream. The talk loads a whole animation at once.

The references are in issue #731: the talk's [slides with speaker notes](https://advances.realtimerendering.com/s2026/content/AlexanderMueller_Smolder_Siggraph26.pdf), pages 55 to 64 for the format, and [OpenVDB](https://github.com/AcademySoftwareFoundation/openvdb).
