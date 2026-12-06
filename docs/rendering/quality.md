# Quality

How much the frame may cost, which a game's settings menu chooses and the hardware limits (`lib/engine/render/quality.odin`). Read [Frame: Settings](frame.md#settings) first: the settings there are the look, and this is the cost of drawing it.

## Quality

The renderer has two kinds of settings, and keeps them apart.

- **The look** is the [settings components](frame.md#settings) on volumes: the ambient occlusion's radius, the shadows' reach, the fog's density. An artist sets them per scene or per room, and they are the same at every quality.
- **The cost** is a `render.Quality`: each feature's technique and its level. A player sets it per machine, and it is the same in every room.

A volume says how far the ambient occlusion reaches; the quality says how many slices find it.

`Quality` is plain data, with no procedures or strings, so it lives in `Game_State` and a code reload keeps it (see [Hot reload](../overview/hot-reload.md#rules)).

| Field | Values | What it sets |
|---|---|---|
| `shadows.level` | `Low` … `Ultra` | The shadow maps' atlas, cascades and filter (`SHADOW_PARAMS`) |
| `shadows.ray_traced` | `bool` | Traced shadows for the first `MAX_MASK_LIGHTS` lights (see [Shadows](lighting-and-shadows.md#shadows)). Needs `Ray_Query` |
| `shadows.virtual` | `bool` | A [virtual shadow map](lighting-and-shadows.md#virtual-shadow-maps) in place of the cascades, for a directional light that is not traced. Low has none |
| `shadows.virtual_cache` | `bool` | The virtual shadow map keeps its pages from frame to frame and draws only those that are new or under a caster that changed (see [Caching](lighting-and-shadows.md#caching)). On in every preset with a virtual shadow map, and off without `shadows.virtual` |
| `shadows.atlas_cache` | `bool` | The atlas keeps each spot, point and area light's static casters in a cache from frame to frame, and draws only its dynamic casters each frame (see [Cached shadow maps](lighting-and-shadows.md#cached-shadow-maps)). On in every preset |
| `ao.technique` | `Off`, `Gtao`, `Ssao`, `Hbao` | The [ambient occlusion](ambient-occlusion.md#techniques)'s search |
| `ao.level` | `Low` … `Ultra` | The search's samples and steps (`AO_PARAMS`, a table for each technique) |
| `gi.technique` | `Off`, `Screen_Cascades`, `Split_Cascades`, `Voxel_Cones`, `Restir` | The [global illumination](global-illumination.md#global-illumination). `Split_Cascades` adds its [split cascades](global-illumination.md#split-cascades) and [world probes](global-illumination.md#world-probes), and needs `Ray_Query`. `Restir` adds [ReSTIR GI](global-illumination.md#restir-gi), with its [ray guide](global-illumination.md#ray-guiding), and the world probes, needs `Ray_Query`, and Ultra chooses it. `Voxel_Cones` uses its [voxel cones](global-illumination.md#voxel-cones), needs no cap, and no preset chooses it |
| `gi.level` | `Low` … `Ultra` | The cascades, their probe spacing and directions, the rays' steps and the history's length (`GI_PARAMS`), the world probes' levels, spacing, rays and budget, and the lights that each hit weighs before it picks one (`GI_PROBE_PARAMS`), the radiance cache's slots and the cells that it lights again each frame, at Ultra alone (`GI_CACHE_PARAMS`), the split cascades' tiles, directions, cells and slots (`GI_SPLIT_PARAMS`), ReSTIR GI's tiles, reach, reuse and filter (`GI_RESTIR_PARAMS`), and the voxel cones' voxels, levels and cones (`GI_VOXEL_PARAMS`) |
| `reflections.technique` | `Off`, `Probes`, `Screen`, `Ray_Traced` | The reflections. `Probes` looks up the [reflection probes](lighting-and-shadows.md#reflection-probes) in the forward pass, with the pixel's own normal and roughness. `Screen` adds the [screen-space reflections](lighting-and-shadows.md#screen-space-reflections) in front of the probes, which fill in where their rays find nothing. Both run on every device. `Ray_Traced` adds the [traced reflections](lighting-and-shadows.md#ray-traced-reflections) in front of the probes instead, and needs `Ray_Query`. Low gives `Probes`, Medium `Screen`, and High and Ultra `Ray_Traced` where the device has `Ray_Query` and `Screen` where it does not |
| `reflections.level` | `Low` … `Ultra` | The technique's parameters (`REFLECTION_PARAMS`, a table for each technique, in `reflections.odin`). `Off`'s are empty. `Probes`' are the faces' size, the slots, the faces a frame and the roughness fade over the GI, which `Screen` keeps for its probes. `Screen`'s are the block of pixels that one pixel's rays start from, the rays a pixel, the march's steps and the roughness cutoff. `Ray_Traced`'s are the block, the steps of the march on the screen before a ray traces, the roughness cutoff, the distance past which a hit has no weight and the lights that each hit weighs, and it keeps the probes' too. At every technique, `Off` too, the sky's [cubemap](sky.md#specular-light)'s faces, format and samples (`SKY_CUBE_PARAMS`) |
| `fog` | `Low` … `Ultra` | The fog volume's tile (`FOG_LEVEL_TILE`, 16 pixels at every level; see [Fog: Tile size](fog.md#tile-size)) and depth slices (`FOG_LEVEL_SLICES`) |
| `clouds` | `Low` … `Ultra` | The [clouds](clouds.md#levels)' buffer's share of the frame, the march's steps and light steps, the shadow map's size and steps, and the history's frames (`CLOUD_PARAMS`) |
| `fumes` | `Low` … `Ultra` | The [fumes](fumes.md#levels)' copy, full or at half the resolution, the march's step, steps and rates of the shared light (`FUME_PARAMS`), and the shadow views' atlas, slots, views and updates (`FUME_SHADOW_PARAMS`). It has no `Off`: a scene without a `Fume_Renderer` adds no passes |
| `depth_of_field` | `Off`, `Gather`, `Bokeh` | The [depth of field](post-processing.md#depth-of-field)'s gather: none, a cheap one on a disk, or one with more taps on the aperture's polygon. Low gives `Off`, so the pass is not in the frame's graph, Medium `Gather`, and High and Ultra `Bokeh` |
| `aa` | `Off`, `Taa`, `Fxaa`, `Smaa`, `Fsr` | The [anti-aliasing](anti-aliasing.md#anti-aliasing). `Fsr` needs the device to run it |
| `denoiser` | `Engine`, `Relax` | What denoises [ReSTIR GI](global-illumination.md#denoising)'s diffuse light: its own history and filter, or NVIDIA's ReLAX, which needs the device and the opt-in library that run it (see [GPU: Denoisers](../gpu/denoisers.md#nrd)). No preset chooses `Relax` |
| `render_scale` | `MIN_RENDER_SCALE` (0.5) to 1; 0 gives 1 | The scene's share of the frame's width and height, which temporal AA and FSR [upscale](anti-aliasing.md#upscaling) and the output pass otherwise stretches |
| `lod_error` | `MIN_LOD_ERROR` (0.25) to `MAX_LOD_ERROR` (8) pixels; 0 gives 1 | The largest error that the mesh shader path's [levels of detail](gpu-scene.md#mesh-shader-path) may show: 2, 1.5, 1 and 0.5 pixels from Low to Ultra (`LOD_ERRORS`) |
| `mesh_pool` | `MIN_MESH_POOL` (16) to `MAX_MESH_POOL` (3,584) MiB, and at most a quarter of the device's video memory; 0 gives 1,024 | The budget of the pool of [mesh pages](assets.md#mesh-pages): 256, 512, 1,024 and 2,048 MiB from Low to Ultra (`MESH_POOLS`). A change makes the pool again, and every page streams in again |
| `texture_pool` | `MIN_TEXTURE_POOL` (16) to `MAX_TEXTURE_POOL` (3,584) MiB, and at most a quarter of the device's video memory; 0 gives 1,024 | The budget of the pool of virtual texture pages (see [Virtual textures](assets.md#virtual-textures)): 256, 512, 1,024 and 2,048 MiB from Low to Ultra (`TEXTURE_POOLS`). A change makes the pool again, and every page streams in again. The pool also shrinks while the process is over the video memory that the OS gives it |
| `residency_budget` | `MIN_RESIDENCY_BUDGET` (64) to `MAX_RESIDENCY_BUDGET` (16,384) MiB, and at most half of the device's video memory; 0 gives 4,096 | The budget of the GPU memory of the assets that are resident, which is not the pools' pages: past it, the assets that were used longest ago are unloaded (see [Unloading](assets.md#unloading)). 1,024, 2,048, 4,096 and 8,192 MiB from Low to Ultra (`RESIDENCY_BUDGETS`) |
| `residency_idle` | `MIN_RESIDENCY_IDLE` (60) to `MAX_RESIDENCY_IDLE` (36,000) frames; 0 gives 1,200 | How many frames an asset may go without a request before it is unloaded: 300, 600, 1,200 and 2,400 from Low to Ultra (`RESIDENCY_IDLES`) |
| `texture_mip_bias` | `MIN_TEXTURE_MIP_BIAS` (-2) to `MAX_TEXTURE_MIP_BIAS` (4) | How many mips coarser than its size on the screen says a material's texture streams (see [Mips by size](assets.md#mips-by-size)); a negative number is finer. 1 at Low, 0 above (`TEXTURE_MIP_BIASES`) |
| `fume_pool` | `MIN_FUME_POOL` (16) to `MAX_FUME_POOL` (2,048) MiB, and at most a quarter of the device's video memory; 0 gives 256 | The budget of the pool of [fume frames](fumes.md#the-pool-and-the-stream): 64, 128, 256 and 512 MiB from Low to Ultra (`FUME_POOLS`). A change makes the pool again, and every frame streams in again. It does not count toward `residency_budget` |
| `texture_anisotropy` | 1 to `MAX_TEXTURE_ANISOTROPY` (16); 0 gives 8 | The most anisotropy that a texture's sampler takes: it caps each texture's own (see [Textures](../content/kinds/textures.md#textures)). 2, 4, 8 and 16 from Low to Ultra (`TEXTURE_ANISOTROPIES`) |

- **Each enum lists only what exists**, so a menu never offers a choice that draws nothing. A menu offers `Fsr` where `Caps.upscalers` has it: `clamp_quality` gives temporal AA in its place elsewhere. `Reflection_Technique` has `Off`, `Probes`, `Screen` and `Ray_Traced`: each reflection technique adds its own value, with its preset and its clamp. `clamp_quality` gives `Screen` for `Ray_Traced` without `Ray_Query`.
- **Presets:** `preset_quality(preset, caps)` puts every feature at one level, with GTAO, the screen cascades, the reflection probes at Low and the screen-space reflections above it, and temporal AA, a virtual shadow map from Medium up, and traced shadows, the split cascades and the traced reflections from High up where the device has `Ray_Query`, with [ReSTIR GI](global-illumination.md#restir-gi) in the split cascades' place at Ultra. `quality_preset(q, caps)` names the preset that a quality is, or `Custom`.
- **The zero `Quality`** is the cheapest frame at full resolution, with every feature that can be off off. The renderer never starts from it: `renderer_init` takes `default_quality`.

## Order in the frame

`draw_frame` takes the frame's settings in three steps, and each step can only turn a feature off:

1. `resolve_settings` blends the volumes at the camera, or the game gives `Frame_Desc.settings`.
2. `apply_quality` writes each feature's level into its settings (`Shadow_Settings.level`, `Ao_Settings.level`, `Reflection_Settings.level`, and so on) and turns off the features whose technique is `Off`.
3. `apply_debug` turns off the features that the editor's viewport turns off (see [Debug views](post-processing.md#debug-views)).

So a room whose volume turns the ambient occlusion off has none at Ultra, and a quality without ambient occlusion has none in any room.

- **The frame's quality** is `Renderer.quality`, which `set_quality(&renderer, q)` sets from the next frame on. `Frame_Desc.quality` replaces it for one frame, as the editor's viewport may.
- **Each pass reads its level's parameters** from a table beside it, in place of the constants that it had. The constants that remain are maximums that size arrays, such as `SHADOW_CASCADES` (4).

## Levels

| Level | Shadow atlas | Cascades | Shadow filter | GTAO slices × steps | GI cascades, spacing, directions, steps | Fog slices | Clouds buffer, steps, light steps, shadow map |
|---|---|---|---|---|---|---|---|
| Low | 2048, cells of 1024, slots of 128 to 512 | 2 | 1 tap (2x2) | 1 × 2 | 4, 16 px, 4, 4 | 32 | 1/4, 48, 4, 256² |
| Medium | 4096, cells of 1024, slots of 128 to 1024 | 3 | 4 taps (3x3) | 2 × 2 | 5, 8 px, 4, 6 | 48 | 1/2, 64, 5, 512² |
| High | 4096, cells of 1024, slots of 128 to 1024 | 4 | 4 taps (3x3) | 3 × 3 | 5, 8 px, 4, 8 | 64 | 1/2, 96, 6, 512² |
| Ultra | 8192, cells of 2048, slots of 256 to 2048 | 4 | 9 taps (4x4) | 9 × 3 | 5, 8 px, 8, 12 | 96 | 1/2, 128, 6, 1024² |

| Level | Virtual shadow map's levels, reach | Pool in pages, memory | Bias |
|---|---|---|---|
| Low | None: cascades | – | – |
| Medium | 12, 16 km | 32 × 32, 64 MB | 1 level coarser |
| High | 12, 16 km | 64 × 32, 128 MB | None |
| Ultra | 13, 32 km | 64 × 64, 256 MB | None |

- **Before levels,** the frame drew High's shadows and GI, Ultra's GTAO, and High's fog.
- **The virtual shadow map's cap of invalid pages** is `Shadow_Params.drop_pages`, the most pages of a level that the casters that changed drop in a frame before the level drops every page: as many as the pool holds, 1024 at Medium, 2048 at High and 4096 at Ultra (see [Caching](lighting-and-shadows.md#caching)).
- **The virtual shadow map's streaming budget** is `Shadow_Params.stream_pages`, the most pages that the meshlets and the masked textures that stream drop from its cache each frame: 64 at Medium, 128 at High and 256 at Ultra (see [Streaming](lighting-and-shadows.md#streaming)).
- **The virtual shadow map's memory** stays at its pool, whatever the view's reach, with about 880 KB for its page table and requests. The atlas stays too, for spot and point lights, and its first cells take slots in place of cascades.
- **Shadow cascades:** with fewer than four, `cascade_splits` divides the same reach among them, and repeats the last split in the unused places of `Frame_Constants.cascade_splits`, so no depth looks for a cascade past them. The slots for spot and point lights take the cells after the cascades', so a level with fewer cascades has room for more lights' maps, or larger ones (see [Slots](lighting-and-shadows.md#slots)).
- **The shadow filter** is `Frame_Constants.shadow_filter`, a `Shadow_Filter`. `shadow_map` in `material_lighting.hlsli` branches on it. Every pixel takes the same branch, so it costs no material permutation.
- **Soft shadows** are `Shadow_Params.soft`, a `Soft_Params`: the atlas's spot, point and area lights' blocker search, filter taps and widest reach, a fraction of each slot's side, from Medium up (see [Soft shadows](lighting-and-shadows.md#the-atlas)). They reach the forward pass in `Frame_Constants.shadow_soft_search`, `shadow_soft_taps` and `shadow_soft_radius`, so they cost no permutation either. `Shadow_Params.smrt`, a `Smrt_Params`, is the virtual shadow map's rays, from High up (see [The virtual shadow map](lighting-and-shadows.md#the-virtual-shadow-map)), in `Frame_Constants.virtual_rays`, `virtual_steps` and `virtual_ray_length`.
- **The ambient occlusion's levels** are each technique's own (see [Techniques](ambient-occlusion.md#techniques)); GTAO's are XeGTAO's presets. The samples and steps are in the search's constants, and its loops are no longer unrolled.
- **The world probes' levels** (`GI_PROBE_PARAMS`): Low has 2 levels from 2 m with 32 rays and 1024 probes a frame; Medium 3 levels from 1 m with 64 rays and 2048; High 4096; Ultra 4 levels and 8192. At High, the probes trace 262 144 rays a frame and every probe updates within 12 frames. Every level clamps a ray's pre-exposed luminance to 16 before the update (`radiance_max`, see [World probes](global-illumination.md#world-probes)), and so does every level of the traced reflections (`REFLECTION_PARAMS[.Ray_Traced]`).
- **The radiance cache's levels** (`GI_CACHE_PARAMS`, see [Radiance cache](global-illumination.md#radiance-cache)): Ultra has 524 288 slots, 24 MiB a view, and lights 32 768 cells again a frame. Low, Medium and High have no cache: in Sponza's nave it cost them about as much as it saved, or more. At Ultra, the world probes, the split cascades, ReSTIR GI and the traced reflections read it.
- **The hits' candidates** (`candidates`, in `GI_PROBE_PARAMS` and `REFLECTION_PARAMS[.Ray_Traced]`): the lights that each hit weighs before it picks one, 4 at Low, 8 at Medium and 16 at High and Ultra, at most `MAX_HIT_CANDIDATES` (16) (see [Many lights](global-illumination.md#many-lights)). The world probes and the split cascades take the GI's level, and the traced reflections the reflections' level. The count reaches the hits' light in its push constants, so it costs no pipeline.
- **GI's levels** trade probes for cascades: each cascade's interval is four times as long as the one before, from a length that scales with the spacing, so sparser probes need fewer cascades to reach as far. Sparser probes are noisier, so their histories average over more frames. The spacing and the steps are in `Gi_Constants`.
- **Fog's slices** reach the injection in `Fog_Push.grid.z` and the forward pass in `Frame_Constants.fog_slices`, and its tile reaches the injection and the integration in `Fog_Push.tile` and `Integrate_Push.tile`.
- **The depth of field's levels** (`DOF_PARAMS`, see [Depth of field](post-processing.md#depth-of-field)) are its technique's: `Off` at Low, `Gather` at Medium, 24 taps on a disk up to a radius of 1.5% of the height, and `Bokeh` at High and Ultra, 64 taps on a hexagon up to 3%, whose highlights weigh more.
- **The clouds' levels** (`CLOUD_PARAMS`, see [Clouds](clouds.md#levels)) are the cloud buffer's share of the frame on each side, the march's steps and its light steps, the shadow map's size and its steps, and the history's frames, 8 at Low to 16 at High and Ultra.
- **The fumes' levels** (`FUME_PARAMS` and `FUME_SHADOW_PARAMS`, see [Fumes: Levels](fumes.md#levels)): Low and Medium stream the copy at half the resolution, and High and Ultra the full one. The march steps 1.5, 1, 1 and 0.75 voxels, at most 64, 96, 128 and 192 steps. The shadow views' atlas is 512², 1024², 1024² and 2048², with 8, 16, 24 and 32 views and 4, 8, 12 and 16 updates a frame. Every level reads the other surfaces at each step.

## Hardware caps

`Renderer.caps`, a `Caps`, is what the device can do that the quality depends on: `ray_query`, `mesh_shaders`, which the [mesh shader path](gpu-scene.md#mesh-shader-path) needs, the adapter's `vendor`, its `video_memory`, the vendors' `upscalers` that it runs, and their `denoisers`. `device_caps(platform)` reads them from `Platform_API.gpu_features`, `gpu_adapter` (see [GPU: Adapter](../gpu/interface.md#adapter)), `gpu_upscalers` (see [GPU: Upscalers](../gpu/upscalers.md#upscalers)) and `gpu_denoisers` (see [GPU: Denoisers](../gpu/denoisers.md#denoisers)) when the renderer starts.

- **Defaults:** `default_quality(caps)` picks a preset by the video memory: Low below 4 GiB, Medium below 6 GiB, High below 10 GiB, Ultra above, and High when the memory is unknown, as on an adapter that shares the CPU's.
- **Limits:** `clamp_quality(q, caps)` turns off what the device cannot do, such as traced shadows without `Ray_Query`, turns the virtual shadow map off at Low, gives the screen cascades for the split cascades and ReSTIR GI without `Ray_Query`, gives temporal AA, which upscales too, for an upscaler that the device does not run, gives `Engine` for a denoiser that it does not run, and puts each enum back in its range, since a settings file or a script may give any number. `set_quality` and `Frame_Desc.quality` both go through it.
- `CINNABAR_DISABLE_FEATURES=Ray_Query` hides the feature, as it does everywhere, to try the fallback on hardware that has it.

## Changing quality while the game runs

A change takes effect on the next frame, and nothing waits for the GPU.

- **Sizes:** the atlas, the GI cascades, the fog volume and, with the render scale, the scene's targets are the graph's transient textures, and the [texture cache](../gpu/render-graph.md#render-graph) makes a new one when a description changes. The histories (GI, fog) start again, as they do on a resize.
- **Pipelines** do not change with a level: the levels are constants that the passes read. A technique's pipelines are synced whether or not the frame uses it, so switching to it does not wait for it to compile. For example, the shadow mask's pipeline and the traced fog injection are synced on every device with `Ray_Query`, and the [contact shadows](lighting-and-shadows.md#shadows)' on every device.
- **FSR** makes its upscaler the first frame that uses it, and again when the frame's size changes, which compiles FSR's pipelines on the main thread for a moment (see [Anti-aliasing](anti-aliasing.md#fsr)). Until then, and while its motion pass compiles, temporal AA stands in.
- **An [orthographic view](frame.md#orthographic-views)** draws with temporal AA for FSR, the cascades for the virtual shadow map, and the reflection probes for the screen-space and ray-traced reflections (`limit_quality`).
- **The virtual shadow map:** its pool is the renderer's own, not a graph's transient, and is made again the first frame with another size. Until its compute pipelines compile, the frame draws cascades.
- **Fumes:** a new atlas size makes the shadow views' atlas again, with every slot free. A new copy streams beside the old one, which draws until the new one's frames are resident. A new `fume_pool` makes the pool again, and every frame streams in again (see [Fumes: Levels](fumes.md#levels)).
- **Traced shadows:** the GPU scene's acceleration structure is made the first frame that traces (see [Ray scene](ray-scene.md#ray-scene)), and every mesh gets its own then (`residency_enable_accels`), which the next frames build. When tracing turns off, the structures stay, so turning it on again builds nothing new. Until the traced fog injection is ready, the fog lights the traced lights without shadows.

## Saved quality

The player's choice is in the [project settings](../overview/architecture.md#project-settings), as `quality.*` keys: the project's file gives the project's default, and the user's file the machine's.

| Key | Values |
|---|---|
| `quality.preset` | `Low`, `Medium`, `High`, `Ultra`, `Custom` |
| `quality.shadows` | `Low` … `Ultra` |
| `quality.shadows.ray_traced` | `true`, `false` |
| `quality.shadows.virtual` | `true`, `false`; a file without it keeps the preset's |
| `quality.shadows.virtual_cache` | `true`, `false`; a file without it keeps the preset's, which is on with the virtual shadow map |
| `quality.shadows.atlas_cache` | `true`, `false`; a file without it keeps the preset's, which is on |
| `quality.ao` | `Off`, `Gtao`, `Ssao`, `Hbao` |
| `quality.ao.level` | `Low` … `Ultra` |
| `quality.gi` | `Off`, `Screen_Cascades`, `Split_Cascades`, `Voxel_Cones`, `Restir`; `World_Probes`, its name before the split cascades, reads as `Split_Cascades` |
| `quality.gi.level` | `Low` … `Ultra` |
| `quality.reflections` | `Off`, `Probes`, `Screen`, `Ray_Traced`; a file without it keeps the preset's |
| `quality.reflections.level` | `Low` … `Ultra`; a file without it keeps the preset's |
| `quality.fog` | `Low` … `Ultra` |
| `quality.clouds` | `Low` … `Ultra`; a file without it keeps the preset's |
| `quality.fumes` | `Low` … `Ultra`; a file without it keeps the preset's |
| `quality.depth_of_field` | `Off`, `Gather`, `Bokeh`; a file without it keeps the preset's |
| `quality.aa` | `Off`, `Taa`, `Fxaa`, `Smaa`, `Fsr` |
| `quality.denoiser` | `Engine`, `Relax`; a file without it keeps the preset's, `Engine` |
| `quality.render_scale` | A number from 0.5 to 1 |
| `quality.lod_error` | A number of pixels from 0.25 to 8 |
| `quality.mesh_pool` | A number of MiB from 16 to 3584 |
| `quality.texture_pool` | A number of MiB from 16 to 3584 |
| `quality.fume_pool` | A number of MiB from 16 to 2048; a file without it keeps the preset's |
| `quality.texture_anisotropy` | A whole number from 1 to 16 |
| `quality.residency_budget` | A number of MiB from 64 to 16384 |
| `quality.residency_idle` | A number of frames from 60 to 36000 |
| `quality.texture_mip_bias` | A whole number from -2 to 4 |

- **Reading:** `project.quality(settings, caps)` starts from the preset, or from `default_quality` without one, and each other key replaces the preset's value for its feature. A fresh machine with no keys gets the defaults for its hardware.
- **Saving:** `project.save_quality(platform, q, caps)` writes every key to the user's file, `Platform_API.user_settings_path`, through `Platform_API.file_write`, so the user's file alone gives the quality. It changes each key's line in place and keeps the file's other lines, as the editor's `ProjectSettings.Set` does. The next `project.refresh` reads it back.
- **Scripts** read, set and save the quality through the `Render` bindings (see [Scripting: Render](../scripting/api.md#render)), which a game defines with `project.define_quality_bindings`.
- **The editor** sets the project's preset and this machine's in the Game Window group, which sets every key with it, `quality.fumes` and `quality.fume_pool` too, and draws its viewport at a quality of its own (see [Editor: Quality](../editor/viewport.md#quality)).
- **The sample** applies the files' quality when they change. Its `quality_keys.luau` is a settings menu on keys, through the `Render` bindings: F9 takes the next preset, Shift+F9 turns traced shadows on or off, Ctrl+F9 takes the next ambient occlusion technique, Ctrl+Shift+F9 the next render scale (1, 0.75, 0.67 and 0.5), F6 the next anti-aliasing technique that the device runs, Shift+F6 the next global illumination technique that it runs, and Ctrl+F6 the next reflection technique that it runs; not Alt+F9, which the NVIDIA app takes. Each saves the quality to `project.user.settings`.
