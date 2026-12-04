# Fumes

Fumes are `.fume` text files in the content roots. A fume is a sequence of frames of density, such as smoke, steam or dust simulated in EmberGen or Houdini, with how it plays and how it looks. A fume with frames can also glow, as a fire does: a second grid, such as the fire's flames, gives the light that it emits through a curve, or as a blackbody at the grid's temperature within its flames (see [Emission](#emission)). The cooker packs each frame into sparse bricks of 4-bit density. A `Fume_Renderer` places a fume in the world and plays it, and a march draws it among the transparent surfaces (see [Rendering: Fumes](../../rendering/fumes.md#fumes)). The design follows IO Interactive's Smolder (SIGGRAPH 2026), with the differences in [Where it differs from Smolder](#where-it-differs-from-smolder).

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

**In this document:** [The text](#the-text) · [Emission](#emission) · [OpenVDB](#openvdb) · [New Fume](#new-fume) · [The puff](#the-puff) · [The blob](#the-blob) · [The cook](#the-cook) · [How much memory](#how-much-memory) · [Where it differs from Smolder](#where-it-differs-from-smolder)

## The text

- **The first line** is `fume 1`.
- **Each other line** is `<setting> = <value>`. A setting is given at most once.
- **A `#` starts a comment** at the start of a line, or after a space or a tab. A `#` inside a word, as in `smoke_####.vdb`, is part of the word, and so is one at the start of a value, as in `frames = ####.vdb 1 120`.
- **A fume names its frames or a source**, not both.

| Setting | Values | Default |
|---|---|---|
| `frames` | A path beside the file, with a run of `#` for the digits of the frame's number, then the first and the last number: `frames = smoke/smoke_####.vdb 1 120` names `smoke/smoke_0001.vdb` to `smoke/smoke_0120.vdb`. A path without `#` is one still frame, with no numbers. At most 10,000 frames. The cooker reads them with OpenVDB (see [OpenVDB](#openvdb)). | none |
| `source` | `puff <radius> <seed>`: a ball of noise that the cooker makes, in place of `frames` (see [The puff](#the-puff)). | none |
| `grid` | The name of the frames' float grid: a float, half or double grid. | `density` |
| `emission_grid` | The name of the frames' second float grid, whose values give the light that the medium emits, such as a fire's flames or its temperature. It can be `grid` itself. Set it with `emission` (see [Emission](#emission)). | none |
| `emission` | The light that the medium emits at the values of `emission_grid`. Either keys of `<value>:<r>,<g>,<b>` in rising order: `emission = 0:0,0,0 0.3:4,1.2,0.2 1:20,10,3`, where each value is 0 or more, and each light is 0 or more on each channel. Or `blackbody <kelvins> [<intensity>]`: a blackbody's light at a temperature of the grid's value times the kelvins, above 0, times the intensity, 0 or more and 1 when left out (see [A blackbody](#a-blackbody)). | none |
| `emission_mask` | `<grid> [<threshold>]`: a float grid of the frames, such as a fire's flames, that keeps the glow to where its value is above the threshold, 0 or more and 0 when left out. Elsewhere the medium is smoke alone. Set it with `emission_grid` (see [The mask](#the-mask)). | none |
| `rate` | Frames a second, above 0. | 30 |
| `end` | What the sequence shows after its last frame: `loop` to the first; `hold` the last; or `clear`, nothing, for a burst such as an explosion. | `loop` |
| `scale` | Meters for each unit of the frames' files, above 0. | 1 |
| `up` | The frames' up axis, `y` or `z`. | `y` |
| `voxel` | The size of a voxel in meters, which OpenVDB resamples the frames to. 0 keeps the source's. | 0 |
| `threshold` | A density below this share of the sequence's largest is empty. From 0 to below 1. | 0.004 |
| `mips` | 1, or 2 for a copy at half the resolution as well. | 2 |
| `extinction` | The optical depth of a meter at a density of 1. | 8 |
| `albedo` | The share of the light that the medium scatters: one value for every channel, or one each for red, green and blue, each from 0 to 1. | 0.8 |
| `anisotropy` | Henyey-Greenstein's g, from -0.95 to 0.95, as the fog's. | 0.2 |

`grid`, `scale`, `up`, `emission_grid`, `emission` and `emission_mask` are for the frames' files. A puff is in meters already and has one grid, so it does not use them, and each of them on a puff is a warning on its line. A warning does not stop the cook.

- **Problems** have their line. They include:
  - a first line that is not `fume 1`;
  - a line without `=`, an unknown setting, or a setting given twice;
  - a value that is not one that the setting takes, or that is out of its range;
  - both `frames` and `source`, which names the second; or neither, which names line 1;
  - a `frames` path with two runs of `#`, numbers without `#` or `#` without numbers, a first number below 0 or after the last, more than 10,000 frames, or a last number with more digits than its `#`s;
  - a frame's file that is not there, that is not an OpenVDB file, or that is a Git LFS pointer, on the `frames` line, which names the file;
  - a file with no float grid of the `grid` name, on the `grid` line, or on the `frames` line when the text does not set `grid`;
  - `emission_grid` without `emission`, or `emission` without `emission_grid`, on the line of the one that is set;
  - `emission_mask` without `emission_grid`, on its line;
  - a file with no float grid of the `emission_grid` name, on the `emission_grid` line, or of the `emission_mask` name, on the `emission_mask` line;
  - a blackbody whose light at the sequence's largest value of the grid is past an f32, on the `emission` line;
  - a frame over 512 voxels across at the voxel, and, with `voxel` at 0, a first frame whose voxels are not cubes or whose map is not linear, on the `frames` line;
  - `frames` in a cooker built without OpenVDB, on its line.

  A fume with a problem keeps its old blob, so the running game keeps the last good version.
- **The cache key** covers the cooker version, the layout, the source path, the source and the GUID, and for frames OpenVDB's version and every frame file's bytes.
- **The editor** opens a fume in a preview beside the viewport, which plays it standing on a ground (see [Fumes: Previews](../../rendering/fumes.md#previews)), with a button that opens its text in the script editor. It is among the effects in the content browser. **New Fume** makes one from OpenVDB files (see [New Fume](#new-fume)).

## Emission

A fume with frames glows when it sets `emission_grid` and `emission`. The cooker packs the second grid beside the density, and bakes `emission`, a curve or a [blackbody](#a-blackbody), into a row of light at the grid's values. The march adds the row's light at each step (see [Rendering: The emission](../../rendering/fumes.md#the-emission)). The sample's campfire glows by its flame grid through a curve, and `scenes/campfire.scene` shows it on a dark floor at night:

```
fume 1
frames = campfire/campfire_####.vdb 1 60
up = z
emission_grid = flame
emission = 0:0,0,0 0.05:0.3,0.05,0 0.3:4,1.2,0.2 0.7:12,5,1.2 1:20,10,3
```

- **The grid** is any float grid of the frames, such as Blender's `flame` or `temperature`, or the flames of an EmberGen export. The cooker takes a grid by its name, so look up the name in the files.
- **The curve** has the form of the effects' curves (see [Effects](effects.md#effects)), with the grid's own values in place of a particle's life. Its light is linear, before the exposure, for each unit of the medium's opacity, as a sprite's emission is. It is linear between keys and held beyond them.
- **The bake.** The cooker samples the curve at 64 values, evenly from 0 to the sequence's largest value of the grid. So a key closer than a sample to another key is blended across that sample. A blackbody bakes the same way.
- **The glow counts by the opacity.** Each step's light, scattered and emitted, counts by the step's opacity. So a place that glows but has no density shows nothing, and thin smoke shows less of a glow than dense smoke of the same value. The `threshold` cuts the density, so a flame where the density is under it does not show either. A fire whose flames are outside its smoke needs a density there, such as the soot that a simulation adds where it burns.
- **The renderer's settings.** `tint` colors the scattered light only, not the glow. `density` makes the medium more opaque, so the glow is brighter where the smoke is thin.
- **The glow lights the volume alone.** It does not light a surface, the GI or another volume. A light in the fire gives its light to the world, as in the campfire scene.

### The mask

`emission_mask = <grid> [<threshold>]` keeps the glow to where a second grid of the frames is above the threshold, which is 0 when left out: a fire's own grid, such as Blender's `flame` or EmberGen's `flames`. Elsewhere the medium is smoke alone, lit as any smoke is. A blackbody needs it, since a temperature grid covers the smoke too (see [A blackbody](#a-blackbody)). A curve of the flames grid itself does not.

- **The cut.** The cooker reads the mask as it reads the emission grid, and sets each emission sample to 0 where the mask is not above the threshold, or is not a number, before the frame is packed (see [OpenVDB](#openvdb)). So the sequence's largest emission value is the fire's, and the row spans the fire's values alone.
- **The edge.** A sample glows in full or not at all, so where a fire's grid breaks up at its edges, the glow breaks into specks with it. The march reads the emission between lattice points, so the glow fades out over a voxel past the mask's edge, and over two at Low, whose voxels are twice as large.
- **The threshold** cuts a flame's thin, dying edges too, where its grid is above 0 but low.

### A blackbody

`emission = blackbody <kelvins> [<intensity>]` gives the medium a blackbody's light at its grid's temperature, in place of a curve: the temperature gives both the color and the brightness. The sample's `campfire_blackbody` uses the campfire's frames and glows by their temperature grid, within their flame grid:

```
emission_grid = temperature
emission = blackbody 700 50
emission_mask = flame
```

- **The temperature** is the grid's value times the kelvins. A simulation's temperature grid is not in kelvins, so the kelvins are the kelvins for each unit of the grid, as Blender's Principled Volume multiplies its Temperature by the grid. Blender's grid in the campfire runs from 0 to 2.9, and 2.7 in the core of the flame: 700 makes the core about 1,900 K and the flame's edges about 750 K. EmberGen's grid in an explosion runs to about 18,700, and about 6,000 in a young fireball: 0.3 makes that 1,800 K, and the hottest pockets 5,600 K.
- **Only the fire glows.** A simulation's temperature grid covers its smoke as well as its fire, and the smoke stays warm as it rises, so a blackbody alone glows in the smoke too: dimly by T⁴, but red. A mask by the fire's own grid keeps the glow to the fire (see [The mask](#the-mask)). In the campfire, it takes the glow out of the wisps of warm smoke that rise above the flame. In the EmberGen explosion, it takes it out of the fireball's trails and of the smoke around it, and the glow ends with the flames, at about 3.7 s, where without the mask the cloud would still glow dull red.
- **The light** is Blender's Principled Volume's at a Blackbody Intensity of 1, times the intensity: `σ × 10⁻⁶ / π × T⁴` times its color, whose luminance is 1 before the clamp below, where σ is the Stefan-Boltzmann constant (`blackbody_light` in `tools/cook/blackbody.odin`). That is 0.09 at 1,500 K, 0.24 at 1,900 K and 1.5 at 3,000 K, in the units of a light's intensity. So half the temperature is a sixteenth of the light. The intensity sets how bright the fire is against the scene, as the curve's light does: 50 brings the campfire's core to about the light of its curve.
- **The color** is Planck's spectrum through the CIE 1931 2° observer, every 5 nm from 360 to 830 nm, in linear Rec. 709 with D65's white. 6,500 K is about white and 3,000 K is yellow. Below 1,900 K a blackbody is redder than Rec. 709's red can show: its blue is below 0, and below 960 K its green is too, and each clamps to 0, which raises the luminance a little, by 15% at 800 K. Below 800 K the color is 800 K's, a pure red, as Cycles holds its own, and the light still falls by T⁴.
- **The row.** The bake samples the light at 64 temperatures, from 0 to the kelvins times the sequence's largest value, as it samples a curve. T⁴ is smooth, so the row's linear steps are within about 2% of it from an eighth of the way up.
- **Not Blender's picture.** The formula is Cycles', but Cycles does not weigh a blackbody's light by the density, and a fume's glow counts by its opacity (see [Emission](#emission)). So the same numbers do not give Blender's render of the same grid. The physical weight would be Kirchhoff's, the share of the light that the medium absorbs, 1 − albedo: the bake leaves it out, and the intensity covers it.

## OpenVDB

The cooker reads `frames` with OpenVDB 14's core library, through `tools/cook/vdb`, a small C interface (`cn_vdb.h`) that `tools/cook/vdb.odin` binds. The runtime never reads a `.vdb` file.

```
fume 1
frames = smoke/smoke_####.vdb 1 120
grid = density
up = z          # Blender's exports; Houdini's are y, and EmberGen's are as its export sets
end = loop
```

- **The read.** For each frame, the cooker opens the file, takes the float grid named `grid`, and reads the box of its active voxels as floats. A half or a double grid reads as floats. A vector grid, such as `velocity`, is not a float grid. The file can hold other grids: Blender writes `density`, `flame`, `shadow`, `temperature` and `velocity` in each frame, and `shadow` is -1 everywhere, so the cooker takes a grid by its name, never by its size. Blosc and zip files read alike.
- **The lattice.** A file's voxel `i` is at its map's translation plus `i` voxels. When the map is linear, with cubic voxels along the axes, and its voxel times `scale` is the cook's voxel, the file's voxel `i` is the fume's lattice point `i` plus the translation in whole voxels: `floor(translation / voxel + 0.25)`. Exports put a voxel's middle at half a voxel, as Blender's and Houdini's do, where rounding would turn on a float's last bit, so the cut is a quarter voxel from both 0 and 0.5. So a frame cooks with the file's samples as they are, and the whole volume moves by under three quarters of a voxel, by the same for every frame on one lattice. Otherwise OpenVDB resamples the grid onto cubic voxels of the cook's size, whose lattice starts at the file's origin, with its `BoxSampler`, which is trilinear, after it halves the grid as many times as the voxel grows past twice: when `voxel` is set, when the map is rotated or its voxels are not cubes, and for the copy at half the resolution, as the talk's packer does. A level set's values are sampled as a density's are, not rebuilt as a level set.
- **The emission grid.** With `emission_grid`, the cooker takes that grid from the same file too, and reads it over the density's active box at the density's lattice points. Where the two grids have one map, within `VDB_VOXEL_TOLERANCE` of a voxel, it reads that box as it is. Otherwise OpenVDB resamples the grid onto the density's map, also where the density was resampled, with its `BoxSampler` (`cn_vdb_resample_like`). A sample below 0, or one that is not a number, is 0. With `emission_mask`, the cooker reads that grid the same way, and each emission sample is 0 where the mask's is not above its threshold, or is not a number (`fume_mask_emission`). The grid then goes to the fume's axes as the density does.
- **The voxel.** With `voxel` at 0, mip 0's voxel is the first frame's voxel times `scale`. A first frame whose map is not linear, whose voxels are not cubes, or whose voxel times `scale` is 0 or too large for an f32, is then a problem: set `voxel`.
- **Too many voxels.** A frame over 512 voxels across at the cook's voxel is a problem. Before a resample, the cooker finds the width from the corners of the file's active box on a linear map, so a `voxel` far too small for the file is refused before OpenVDB makes the grid.
- **A frame's largest sample** sets the fume's `density_max`. An infinite sample counts for none of it, as it would put every other sample under the cutoff, and the encode clamps it to `density_max`. The largest finite emission sample, after the mask, likewise sets the span of the emission row's bake.
- **The axes** are a stage's (see [Stages](stages.md#stages)): a Y-up file's x mirrors, as glTF's axes do, and a Z-up file's (x, y, z) is the fume's (-x, z, -y). Each lattice point goes to a lattice point, so no sample moves between them.
- **Errors.** `cn_vdb.cpp` catches OpenVDB's exceptions and gives each as the handle's error. It finds a file that is not there, and one that does not start with OpenVDB's magic number, before OpenVDB opens it: the cooker's test runner stops a test at any C++ exception, a caught one too. It reads a grid's metadata before its voxels, so a grid of another type, such as a large `velocity`, is refused without a read.
- **`cook fume-grid <fume> <out> [frame]`** writes a frame's grid at mip 0 as the cook reads it, on the engine's axes, for a path tracer's scene (see [Reference scenes](../../rendering/reference-scenes.md#the-fumes-scene)).

### The build

- **The submodules.** OpenVDB (`vendor/openvdb`, v14.0.0) and oneTBB (`vendor/tbb`, v2022.3.0) are under Apache-2.0, and zlib (`vendor/zlib`, v1.3.1) under the zlib license. None needs an opt-in, as NRD's license does. OpenVDB has Blosc, LZ4 and its half float inside it. It needs TBB, and zlib for the files that Houdini and Blender write with zip. `just update-openvdb <tag>` moves its pin.
- **`just openvdb`** builds `tools/cook/vdb/CMakeLists.txt` into `build/obj/openvdb`, with the static CRT that Odin links. OpenVDB's CMake project reads `CMAKE_SOURCE_DIR` as its own, so oneTBB and OpenVDB are external projects, each installed into `build/obj/openvdb/prefix` before the next one configures. zlib is compiled from its sources, since its own CMake project renames `zconf.h` in the submodule. OpenVDB is built static, its core only, without Zstd. `cn_vdb.lib` is in `build/obj/openvdb/out`. A clean build takes about two minutes.
- **`cook` and `test` depend on it**, and pass `-define:OPENVDB_VERSION=<tag>`, which goes into the key of a fume with frames. Only the cooker links OpenVDB. The SDK copies the three licenses into `licenses/`.
- **A cooker built without it.** Without `vendor/openvdb` checked out, `just openvdb` builds nothing and the define is left out, so `OPENVDB_VERSION` is `""`. That cooker cooks a `source`, and `frames` is a problem on its line.
- **`just lint`** checks the cooker a second time with `-define:OPENVDB_VERSION=lint`. A check links nothing, so CI, which has no submodules, checks the OpenVDB code too.

### Watching the frames

A frame's file is not an asset: it has no GUID and no `.meta` file, as a shader's include has none, and the saved index keeps no source for it. A fume names each of its frames' files as an input, with its size and time, as a model names its buffers. Each path is clean and has forward slashes, as the scan's paths have, so a frame that the text names with backslashes or through `..` is watched too. So the daemon, which watches the content roots, puts a fume in its pass when one of its frames changes, and a new export from EmberGen cooks again. A changed `.vdb` file does not make the pass look at the shaders and materials, as another file that is not an asset does (`is_frame_file` in `tools/cook/scan.odin`). A frame outside the content roots is not watched, and only a pass over everything looks at it again.

### Git LFS

The sample's frames are in Git LFS (`.gitattributes`), as its fumes' frames are about 100 MB. `just install` fetches them, except in the release workflow, which sets `CINNABAR_NO_LFS` as the SDK holds no sample. A frame that LFS has not fetched is a small text file, which is a problem on the `frames` line that says to run `git lfs pull`. The cooker's fixtures in `tools/cook/testdata/fumes` are small, and its tests load them at compile time, so they stay in Git.

### The sample's frames

`samples/mygame/content/fumes` has frames made in Blender 5.3 with Mantaflow, which stand in for EmberGen's and Houdini's: `impact_dust` (48 frames, `end = clear`), `smoke_grenade` (150, `hold`), `chimney_plume` and `vent_steam` (120 each, `loop`, `vent_steam` resampled from 1.4 cm to 3 cm), `campfire` (60, with flame, temperature and velocity grids beside its density, glowing by its flame, and as `campfire_blackbody` by its temperature within its flame, from the same files), and the stills `dust_shaft`, `ground_mist` and `corridor_smoke`. The exports are in meters, Z up and in the world's space, pruned at 0.001, with Blosc. `tools/cook/testdata/fumes/blender_raw.vdb` is a frame of Blender's own cache, with five grids, zip, and a map of the voxel size alone.

| Fume | Frames | Voxel | Files | Cooked, with its copy |
|---|--:|--:|--:|--:|
| `impact_dust` | 48 | 3.1 cm | 0.7 MB | 166 KB |
| `smoke_grenade` | 150 | 4.7 cm | 11 MB | 4.6 MB |
| `chimney_plume` | 120 | 5.5 cm | 11 MB | 3.9 MB |
| `vent_steam` | 120 | 3 cm | 26 MB | 1.1 MB |
| `campfire` | 60 | 3.1 cm | 56 MB | 6.1 MB |
| `dust_shaft` | 1 | 4.2 cm | 1.5 MB | 474 KB |
| `ground_mist` | 1 | 6.3 cm | 0.5 MB | 236 KB |
| `corridor_smoke` | 1 | 6.3 cm | 0.2 MB | 81 KB |

A second `just fumes` finds them current in 0.25 s, without opening a file.

## New Fume

**New Fume**, in the Environment tab's New Asset group and the content browser's New menu, makes a fume from OpenVDB files. The files are not assets, so the content browser does not show them, and New Fume opens a file picker in its folder instead.

- **The pattern.** The picked files are in the content browser's folder or under it, all in one folder, and differ only in their last run of digits, of one width, from the first number to the last with none missing. `smoke/smoke_0001.vdb` to `smoke/smoke_0120.vdb` give `frames = smoke/smoke_####.vdb 1 120`. One file is a still. Files of other names or in other folders, numbers of different widths, a missing frame, more than 10,000 frames and a number too large for an `int` are each an error that says which (`FumeFrames` in `Cinnabar.Editor.Content`). So is a path with a space or a # outside the number, which the `frames` line cannot name: the text splits the line at spaces, and its #s are the number's.
- **The name** starts as the files' name without the number, such as `smoke`.
- **The text** is the `Fume` template of `Create_Asset`, with the frames, `grid = density`, `rate = 30`, `end = loop` and `up = y`, a comment that Blender's exports need `up = z` and that EmberGen's are as its export sets, and a fire's glow in comments: its two settings with a curve, or a blackbody with its mask by the flames.

## The puff

`source = puff <radius> <seed>` is a fume that the cooker makes, with no files. It is one frame: a ball of the radius, in meters, filled with four octaves of value noise from the seed, which falls off to 0 toward the ball's edge. The engine's default fume (`lib/engine/content/fumes/default.fume`) and the tests use it, as can a cooker built without OpenVDB.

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
- **The emission row,** for a fume with emission: a `Fume_Emission_Row` of 64 samples of linear light, a curve's or a blackbody's, at shares from 0 to 1 of the sequence's largest emission value. `emission` is an empty slice for a fume without emission.
- **The source path.**
- **`head_size` and `file_size`.** The head is everything before the frames' blocks: the header, the table, the emission row and the source path. The asset runtime loads the head alone, and the renderer reads each frame's block from the file when a renderer asks for it (see [Rendering: The pool and the stream](../../rendering/fumes.md#the-pool-and-the-stream)). A bundle stores a fume as it is, so a frame is the same range of the bundle.
- **The frames' blocks,** after the head. Each frame of each mip is one LZ4 block, so the runtime reads one frame without the others, as it reads a mesh page. A frame without density has no groups, no bricks and no block.

Lattice point `n` of mip `k` is at `n × voxel × 2^k` in the fume's space. A frame's samples are at its lattice points, and a lookup between them is trilinear.

### A frame's data

Decompressed, a frame's block is its groups, its bricks, their ranges and its occlusion, in that order. A frame of a fume with emission then has its emission's bricks and their ranges. The bricks and the emission's bricks start at a multiple of 16 bytes, and the occlusion and the block's size at a multiple of 4.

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
- **Emission.** A frame of a fume with emission has a second brick and a second range for each of its bricks, at the same index, in arrays after the occlusion. They hold the emission grid's samples as the bricks hold the density's, with ranges on a square-root scale of the sequence's largest emission value. The frame's `emission` offset is 0 when the frame has none. A frame without density has none.

`fume_view` checks the header, the counts, and that each frame's block is past the head and inside the blob's `file_size`, with the sizes and offsets that its counts give. It also checks that each frame with density has emission when the blob has an emission row, and has none when the blob has none. It checks a head alone as it checks the whole blob. After LZ4, `fume_frame_parts` checks that each group's `first` counts the bricks before it, and that they add up to the frame's bricks. `fume_brick_at` and `fume_sample` read a brick as the march does.

## The cook

1. **The text.** The cooker parses it and reports its problems.
2. **The source.** A puff fills its ball with noise (see [The puff](#the-puff)). A frame is read from its file, on the engine's axes, with its emission 0 outside its mask (see [OpenVDB](#openvdb)). The key of a fume with frames comes from the files' bytes first, so a current fume opens none of them.
3. **The largest density.** One job for each frame finds its largest density, and its largest emission value. The sequence's are their largest. The emission's row bakes then (see [Emission](#emission)), so a blackbody whose light is past an f32 stops the cook before its frames encode.
4. **The threshold.** Each sample below `threshold` of the largest is 0. The emission has no threshold.
5. **Bricks.** The grid covers the groups of the bricks that hold a sample above 0. A sample on a brick's face is in both bricks that share it. Each brick with a sample above 0 is kept, with its range and codes. An empty brick beside a kept one has only samples of 0, so the kept brick's border is 0 as well, and the lookup is the same from both sides. With emission, each kept brick's emission samples are encoded the same way, against the sequence's largest emission value. The density alone decides which bricks are kept.
6. **Occlusion.** For each block, 64 rays start at uniform random points in the block, go in uniform random directions, and step a voxel at a time to the edge of the frame's grid (Smolder, p. 60). The randomness comes from the frame and the mip, so a cook gives the same blob.
7. **The half-resolution copy.** With `mips = 2`, each frame cooks again at twice the voxel size. A puff is made again at that size, and OpenVDB resamples a frame's file to it.
8. **The blob.** Each frame of each mip is one LZ4 block, and the emission's row is in the head.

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

A fume with emission has a second brick and range for each brick, 66 bytes: 2.47 MiB more for each frame here, and 0.52 MiB at half. The emission is 0 outside a fire's flames, so LZ4 packs it well: the sample's campfire is 6.1 MB in the cache with its glow, and 4.7 MB without it.

## Where it differs from Smolder

- **No index for each brick.** The talk stores a 16-bit index for each brick, and its artists reached the limit of 65,535 bricks a frame. Here the groups' masks are also the index, so a frame has no such limit.
- **The ranges.** The talk's slide says "2 byte min/max values for brick / 4 bits / voxel" (Smolder, p. 62), and no more. A byte each, on a square-root scale, in an array beside the bricks, is this design's reading of it. The talk tried 2 bits for each voxel and saw the shadows lose detail, so 4 bits stay.
- **Frames are separate blocks** from the first version, so they can stream. The talk loads a whole animation at once.
- **Emission.** The talk gives emission for each volume as its future work. Here a fume with frames can have a second channel of 4-bit emission in its bricks, with its own ranges, and a curve from its values to light, or a blackbody's light at its temperature (see [Emission](#emission)).

The references are in issue #731: the talk's [slides with speaker notes](https://advances.realtimerendering.com/s2026/content/AlexanderMueller_Smolder_Siggraph26.pdf), pages 55 to 64 for the format, and [OpenVDB](https://github.com/AcademySoftwareFoundation/openvdb).
