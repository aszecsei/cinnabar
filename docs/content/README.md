# Content pipeline

The cooker, the cook daemon and the asset runtime: how a source file becomes a blob and how a blob reaches the GPU.

## Documents

Read them in this order the first time.

| Document | What it covers |
|---|---|
| [Identity and cooking](identity-and-cooking.md) | GUIDs, `.meta` files, and what every cook shares. |
| [Scripts](kinds/scripts.md) | Luau scripts. |
| [Scenes](kinds/scenes.md) | Scene files. |
| [Shaders](kinds/shaders.md) | HLSL shaders. |
| [Textures](kinds/textures.md) | Textures and block compression. |
| [Meshes](kinds/meshes.md) | glTF models, mesh sub-assets and mesh files. |
| [Skins and animations](kinds/skins-and-animations.md) | glTF skins and clips, the skin stream, and playing a clip. |
| [Stages](kinds/stages.md) | USD stages: their meshes, textures, material instances and prefab. |
| [Instance sets](kinds/instance-sets.md) | The `.instances` format: the poses that an `Instanced_Mesh_Renderer` draws its mesh at, their packing and cells, and the blob. |
| [Materials](kinds/materials.md) | Shading models, materials, instances, functions and graphs. |
| [Effects](kinds/effects.md) | Emitters of particles, their modules and curves. |
| [Fumes](kinds/fumes.md) | The `.fume` format: a sequence of frames of density, the cooker's puff, sparse bricks of 4-bit density, baked occlusion, a copy at half the resolution, and the blob. |
| [Animation graphs](kinds/animation-graphs.md) | Parameters, clips with their events, and the states, blends and transitions that an Animator plays. |
| [Audio](kinds/audio.md) | Sounds: what the cooker decodes, the blob and its import settings, and the sample's sounds. |
| [Fonts](kinds/fonts.md) | Fonts: the glyphs that the atlas holds, msdfgen's distance fields, the blob and its import settings. |
| [UI documents](kinds/ui-documents.md) | The `.ui` format: its elements, attributes, values, styles and templates, and the blob. |
| [Navmeshes](kinds/nav-meshes.md) | Navmeshes: navigation volumes, agent types, the static colliders that they bake from, Recast's tiled bake, and the blob. |
| [Blackboards](kinds/blackboards.md) | The `.blackboard` format: an agent's typed keys, their slots, offsets and defaults, and the blob. |
| [Perceptions](kinds/perceptions.md) | The `.perception` format: the tags that a perceiver notices, the rows that fill its blackboard, and the blob. |
| [Worlds](kinds/worlds.md) | The `.world` format: the scenes that stream, their bounds and distances in meters, and the blob. |
| [Cutscenes](kinds/cutscenes.md) | The `.cutscene` format: bindings, tracks, sections and keys in ticks, the cooker's checks of the assets and sub-sequences that it names, and the blob. |
| [Decisions](kinds/decisions.md) | The `.decision` format: the technique, the shared conditions, action references and blackboard writes, the techniques' readers, behavior trees, utility, GOAP, HTN, and the blob. |
| [Sprite sheets](kinds/sprite-sheets.md) | The `.sprite_sheet` format: packed images, a texture's grid and rectangles, Aseprite's and TexturePacker's JSON, animations, and the blob. |
| [Cook daemon](daemon-and-operations.md) | The daemon, asset operations and the cook link. |
| [Blobs and loading](blobs-and-loading.md) | The blob format, the asset runtime and hot reload. |

## Overview

Content has one path into a game. A source file and its `.meta` sidecar are cooked into a blob, the blob is written to the cache, the asset runtime loads it by GUID behind a generational handle, and a consumer such as the renderer's residency table turns the blob into GPU resources. Every step is incremental, and every step can be redone while the game runs.

```mermaid
flowchart LR
    SRC["source + .meta<br/>(content root)"]
    COOK["tools/cook<br/>importer for the kind"]
    BLOB["build/&lt;target&gt;/content/&lt;guid&gt;.blob"]
    GEN[".generation"]
    LOAD["asset.load / asset.poll<br/>(lib/engine/asset)"]
    USE["consumer: residency table,<br/>script runtime, scene loader"]

    SRC --> COOK --> BLOB --> LOAD --> USE
    COOK --> GEN --> LOAD
```

Content reaches a game in three ways:

| Way | When | How the game learns of new blobs |
|---|---|---|
| **Batch cook** (`just scripts`, `just textures`, `just build` and so on) | A build, or a release cook | The cache's generation counter changes; `asset.poll` swaps the new blobs |
| **Cook daemon** (`just watch`, or started by the editor) | Development, while sources change | The same counter, after each pass |
| **Bundles** (`just release`, which runs `cook package` after the release cook) | A release build, which reads `*.cbb` files in place of a loose cache (see [Bundles](blobs-and-loading.md#bundles)) | It does not: bundles do not change while the game runs |

The code is in three places:

| Package | Files | What they hold |
|---|---|---|
| `tools/cook` | `main.odin` | The commands: `scripts`, `scenes`, `shaders`, `textures`, `models`, `meshes`, `stages`, `materials`, `effects`, `fumes`, `animation_graphs`, `audio`, `fonts`, `ui`, `sprite_sheets`, `navmeshes`, `instance-sets`, `blackboards`, `decisions`, `perceptions`, `worlds`, `cutscenes`, `daemon`, `stage-report`, `package`, `--emit-link-schema` |
| | `content.odin`, `assets.odin` | The one pass that every command shares: the scan of the roots, `.meta` files for new assets, and each kind's cook. `IMPORTERS`: each kind's extensions and import settings. |
| | `scripts.odin`, `typecheck.odin`, `schema.odin`, `luau_tools.odin` | Scripts: requires, type checking against the definition file, behaviour fields and action parameters read with the prelude, and the bindings to the Luau compiler and analyzer |
| | `scenes.odin` | Scenes: the syntax check and the blob |
| | `nav_meshes.odin`, `recast.odin`, `recast/cn_recast.cpp` | Navmeshes: the agent types, the volumes, the static colliders read by their fields' names, the tiles, their keys and threads, and Recast's bake of a tile |
| | `shaders.odin` | Shaders: DXC as a child process, includes, problems from its messages |
| | `textures.odin`, `compressonator.odin` | Textures: decoding, resizing, mips, block compression through `CMP_Core` |
| | `meshes.odin`, `meshoptimizer.odin` | Models and meshes: glTF through cgltf, the vertex streams, meshoptimizer |
| | `skins.odin` | A model's skins and animations: joints in order, the axes, the skin stream's weights, the joints' spheres, clips' channels |
| | `stages.odin`, `usd.odin`, `usd/cn_usd.cpp` | USD stages: composition and conversion through LightUSD, each sub-asset's cook, the generated material instances and prefab, the manifest |
| | `mesh_files.odin` | Mesh files: the parse and the bake from `format`, then the glTF path's second half. The game bakes the same files live while the editor edits them (see [Mesh editing](../editor/mesh-editing.md#live-meshes)) |
| | `materials.odin`, `graphs.odin` | Shading models, materials, instances and functions: the generated HLSL, the variants, the parameter block; graphs to HLSL |
| | `audio.odin`, `audio_encode.odin` | Sounds: decoding through `vendor:miniaudio` to PCM at the engine's rate, whether they stream, and their format |
| | `fonts.odin`, `opentype.odin`, `msdf.odin`, `msdfgen/cn_msdf.cpp` | Fonts: the glyphs that GSUB reaches from the charset, the atlas's cells, and their distance fields through msdfgen's core |
| | `ui_documents.odin` | UI documents: the parse from `format`, the kinds of the assets that they name, and the template |
| | `blackboards.odin`, `decisions.odin`, `conditions.odin`, `behavior_trees.odin`, `utility.odin`, `goap.odin`, `htn.odin`, `plans.odin` | Blackboards and decisions: the keys' slots and defaults, the decisions' shared parts parsed against their blackboard's source, and the techniques' readers, the behavior tree's, utility's, GOAP's and HTN's, with the planning keys, tests and effects that the planners share |
| | `instance_sets.odin` | Instance sets: the `.instances` files, packed and put in cells by `format` |
| | `perceptions.odin` | Perceptions: the tags that they notice and their rows |
| | `worlds.odin` | Worlds: the scenes that they name, their bounds in meters as `World_Position` units, and their distances |
| | `fumes.odin`, `vdb.odin`, `vdb/cn_vdb.cpp` | Fumes: the text's parse, OpenVDB frames through OpenVDB's core library, the puff, the bricks, groups, ranges and occlusion of each frame, cooked as a job a frame |
| | `cutscenes.odin` | Cutscenes: the text's parse, the kinds of the assets that they name, and their sub-sequences' cycles and depth |
| | `sprite_sheets.odin`, `pack.odin` | Sprite sheets: the text's parse, the atlas that packs a sheet's images, a texture's grid and rectangles, and the JSON import; `pack_rects`, which the fonts pack with too |
| | `daemon.odin`, `watch_windows.odin`, `index.odin`, `serve.odin` | The daemon: the watcher, the passes, the index of the content, and the cook link's server |
| | `operations.odin`, `files_windows.odin`, `lock_windows.odin` | The asset operations, the file moves they need, and the cache lock |
| | `problems.odin` | `Problem`: an error or warning with its file, line and column |
| | `package.odin` | `cook package`: the release cache's blobs packed into a bundle for each load unit |
| `lib/engine/asset` | `asset.odin` | The runtime: `load`, `poll`, handles, and the `Source` union, whose arms are `Loose_Cache` and `Bundle` |
| `lib/engine/asset/format` | `format.odin`, `bundle.odin`, `references.odin`, `scene.odin`, `scene_text.odin`, `shader.odin`, `texture.odin`, `mesh.odin`, `mesh_text.odin`, `mesh_bake.odin`, `skin.odin`, `animation.odin`, `material.odin`, `font.odin`, `ui.odin`, `ui_text.odin`, `nav_mesh.odin`, `nav_settings.odin`, `blackboard.odin`, `decision.odin`, `perception.odin`, `world.odin`, `cutscene.odin`, `fume.odin`, `components.odin` | What the cooker writes and the runtime reads: GUIDs, `.meta` files, the blob header, each kind's layout, the assets that each blob names, and the bundle format. Shared by `tools/cook` and the runtime; imports nothing from `lib/core`. |
| `lib/engine/asset/cook_link` | `cook_link.odin` | The cook link's messages, over the transport in `lib/engine/wire` |

The sections below follow the same order: how an asset is identified, how each kind is cooked, how the daemon keeps the cache current and serves the editor, what a blob looks like, and how the runtime loads it.

## References

- Arseny Kapoulkine, [meshoptimizer](https://github.com/zeux/meshoptimizer): vertex welding, cache and fetch ordering, meshlet building, the cluster LOD builder `clusterlod.h`, and MikkTSpace-compatible tangents in [Meshes](kinds/meshes.md#meshes).
- Arseny Kapoulkine, [niagara](https://github.com/zeux/niagara): a meshlet's `f16` culling sphere, and its 16-bit refs to its vertices from a base, with a fallback to whole words, in [Meshlets](kinds/meshes.md#meshlets).
- Xiph.Org, [libvorbis and libogg](https://github.com/xiph/vorbis) and [Opus](https://github.com/xiph/opus): the encoders and the Opus decoder behind [Audio](kinds/audio.md#audio).
- Sean Barrett, [stb_vorbis](https://github.com/nothings/stb): the Vorbis decoder in [Audio](kinds/audio.md#audio).
- Viktor Chlumsky, [msdfgen](https://github.com/Chlumsky/msdfgen) and *Shape Decomposition for Multi-channel Distance Fields* (2015): the multi-channel and true distance fields in [Fonts](kinds/fonts.md#fonts), and msdf-atlas-gen's test of a shape's winding.
- Mikko Mononen and the Recast Navigation contributors, [Recast and Detour](https://github.com/recastnavigation/recastnavigation): the voxel bake of a tile, its filters, regions, contours, polygons and detail mesh, the tiles' borders and their edges' sides, and Detour's links between tiles, in [Navmeshes](kinds/nav-meshes.md#the-bake).
- AMD, [Compressonator](https://github.com/GPUOpen-Tools/compressonator): the `CMP_Core` block encoders for BC1 to BC7 in [Textures](kinds/textures.md#textures).
- Microsoft, [DirectX Shader Compiler](https://github.com/microsoft/DirectXShaderCompiler): the compiler that [Shaders](kinds/shaders.md#shaders) and [Materials](kinds/materials.md#materials) drive, and its `-Zi -Qembed_debug` flags.
- The Academy Software Foundation, [OpenVDB](https://github.com/AcademySoftwareFoundation/openvdb), with the UXL Foundation's [oneTBB](https://github.com/uxlfoundation/oneTBB) and Jean-loup Gailly and Mark Adler's [zlib](https://github.com/madler/zlib): the reader of the frames behind [Fumes](kinds/fumes.md#openvdb).
- Light Transport Entertainment, [TinyUSDZ](https://github.com/lighttransport/tinyusdz), now LightUSD: the USD reader, composition and Tydra converter behind [Stages](kinds/stages.md#stages).
- Pixar, [UsdPreviewSurface specification](https://openusd.org/release/spec_usdpreviewsurface.html): the inputs, the texture's replacement of a value, and the opacity threshold that [Stages](kinds/stages.md#materials) follows.
- Johannes Kuhlmann, [cgltf](https://github.com/jkuhlmann/cgltf), and Sean Barrett, [stb_image](https://github.com/nothings/stb): the readers behind Odin's `vendor:cgltf` and `vendor:stb/image`.
- Khronos, [glTF 2.0 specification](https://registry.khronos.org/glTF/specs/2.0/glTF-2.0.html): the coordinate system, the primitive rules and the flat-normal fallback that [Meshes](kinds/meshes.md#meshes) follows, and its [NormalTangentTest](https://github.com/KhronosGroup/glTF-Sample-Assets/tree/main/Models/NormalTangentTest) model, whose page says which way the green of a normal map points, in [Textures](kinds/textures.md#textures).
- Unity, [Asset Metadata](https://docs.unity3d.com/Manual/AssetMetadata.html): the GUID-in-a-`.meta`-sidecar model that [Identity](identity-and-cooking.md#identity) takes, including the rule that a sidecar moves with its asset.
- Morten Mikkelsen, [MikkTSpace](http://www.mikktspace.com/): the tangent space that normal map bakers and the generated tangents agree on.
- NVIDIA, [NVIDIA Texture Tools](https://github.com/castano/nvidia-texture-tools): the Kaiser-windowed mip filter that [Textures](kinds/textures.md#textures) uses.
- Microsoft, [Texture Block Compression in Direct3D 11](https://learn.microsoft.com/en-us/windows/win32/direct3d11/texture-block-compression-in-direct3d-11): the BC4 to BC7 and BC6H formats, including BC6H's half-float endpoint interpolation.
- NVIDIA, [Introduction to Turing Mesh Shaders](https://developer.nvidia.com/blog/introduction-turing-mesh-shaders/): the 64-vertex, 124-triangle meshlet sizes that the cooker builds.
- Brian Karis, Rune Stubbe and Graham Wihlidal, [Nanite: A Deep Dive](https://advances.realtimerendering.com/s2021/Karis_Nanite_SIGGRAPH_Advances_2021_final.pdf) (SIGGRAPH 2021): the hierarchy of simplified meshlet groups, and the rule that picks one cut of it, in [Meshlets](kinds/meshes.md#meshlets), and the streaming pages of groups with their root pages in [Pages](kinds/meshes.md#pages).
- Yann Collet, [LZ4](https://github.com/lz4/lz4): the block codec of a mesh's [pages](kinds/meshes.md#pages).
- Luau, [the compiler and analyzer](https://github.com/luau-lang/luau) and [require-by-string](https://rfcs.luau.org/require-by-string-aliases.html): the `luau_compile` options, the type checker, and the `.luaurc` alias rules that [Scripts](kinds/scripts.md#scripts) resolves.
- Microsoft, [ReadDirectoryChangesW](https://learn.microsoft.com/en-us/windows/win32/api/winbase/nf-winbase-readdirectorychangesw) and [Handle Inheritance](https://learn.microsoft.com/en-us/windows/win32/procthread/inheritance): the watcher's API, and the cause of the one-DXC-at-a-time rule.
