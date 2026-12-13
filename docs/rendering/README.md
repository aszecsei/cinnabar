# Rendering

The built-in renderer in `lib/engine/render`: the frame, the GPU scene, layers, lighting, materials, the screen-space effects and post-processing.

## Documents

Read them in this order the first time.

| Document | What it covers |
|---|---|
| [Frame](frame.md) | The passes, the `Renderer`, hooks, settings and views. |
| [Quality](quality.md) | What the frame may cost: each feature's technique and level, the hardware's defaults and limits, and the saved choice. |
| [GPU scene](gpu-scene.md) | Instance records, the render origin, slots, culling, the acceleration structure, and the mesh shader path, billboards and impostors. |
| [Ray scene](ray-scene.md) | The acceleration structure that every traced feature shares, and hit shading, which evaluates the materials at ray hits. |
| [Layers and output](layers-and-output.md) | The world, view model, UI and debug layers, the output pass and HDR output. |
| [Lighting and shadows](lighting-and-shadows.md) | Clustered forward, the prepass, lights, area lights and shadows. |
| [Decals](decals.md) | `Decal` boxes that project a decal material onto the opaque surfaces inside them, clustered and applied in the forward pass before the light shades the surface. |
| [Transparency](transparency.md) | Moment-based and sorted transparency, and compute sprites. |
| [Particles](particles.md) | Particle systems, their simulation and collision, ribbons and mesh particles. |
| [Fumes](fumes.md) | Fume renderers: local volumes of smoke, steam and dust from simulations, their clock, the pool of their frames, each view's records and tiles, the march that lights them and draws them among the transparent surfaces, and the lights' shadow views of them. |
| [2D](2d.md) | Sprite renderers: their sorting by layer and order, their draw, lit and unlit, pixel snapping, and their animations by name. |
| [Materials](materials.md) | Shading models, materials, permutations, instances, the runtime and previews. |
| [Surfaces](surfaces.md) | Patch surfaces: a quadtree of grid patches picked on the GPU, with holes, for water and terrain. |
| [Ambient occlusion](ambient-occlusion.md) | GTAO as XeGTAO builds it, and HBAO and SSAO in its place. |
| [Global illumination](global-illumination.md) | Screen-space radiance cascades; world probes and split radiance cascades traced with ray queries; and voxel cone tracing. |
| [Volumetric fog](fog.md) | The froxel volume. |
| [Sky](sky.md) | The Environment: the Flat background, the atmosphere's sky, its sun, moon and stars, the ambient light, and the sky's prefiltered cubemap for the specular light. |
| [Clouds](clouds.md) | The ray-marched cloud layer over the sky: its weather and noise, its lighting, its shadow map, its history and its composite. |
| [Post-processing](post-processing.md) | Temporal AA, exposure, bloom, tone mapping, debug views and post effects. |
| [Anti-aliasing](anti-aliasing.md) | The quality's techniques: temporal AA, FSR, FXAA and SMAA 1x, upscaling, and the tone map pass before FXAA and SMAA. |
| [Reference scenes](reference-scenes.md) | Scenes with a path traced image of the same view, and `refdiff`, which compares the engine's with it in linear light. |
| [Assets and components](assets.md) | GPU residency, asset fields and the renderer's components. |

## Overview

`lib/engine/render` is game-side code. It holds the render graph (which [GPU](../gpu/render-graph.md#render-graph) describes, because it is the engine's layer over the backend) and the renderer built on it. Everything persistent is handles in a `render.Renderer` in `Game_State`; everything per frame is in frame memory.

| File in `lib/engine/render` | What it holds |
|---|---|
| `graph.odin` | `Graph`: passes, uses, transient and imported resources, barriers, culling and execution ([GPU](../gpu/render-graph.md#render-graph)) |
| `cache.odin` | `Texture_Cache`: transient textures and history pairs kept between frames |
| `extract.odin` | Extractors and `extract`, the ECS-to-GPU step ([World](../world/render-extraction.md#render-extraction)) |
| `view.odin` | `View`: a camera's pose and its `Projection`, perspective or orthographic; `view_projection`, `view_depth`, `projection_constants`, `limit_quality` ([Views](frame.md#views), [Orthographic views](frame.md#orthographic-views)) |
| `renderer.odin` | `Renderer`, `Frame_Desc`, `Frame`, the hooks, the frame's targets and `draw_frame` ([Frame](frame.md#frame)) |
| `settings.odin` | The settings components on volumes and `resolve_settings` ([Settings](frame.md#settings)) |
| `quality.odin` | `Quality`, its presets, `Caps`, `default_quality`, `clamp_quality` and `apply_quality` ([Quality](quality.md#quality)) |
| `scene.odin` | `Gpu_Scene`: every instance's record at a stable slot, the render origin, culling into bins, billboards' and impostors' items ([GPU scene](gpu-scene.md#gpu-scene)) |
| `surfaces.odin` | `Surface_Record`, the patch surfaces' items, their selection and culling passes ([Surfaces](surfaces.md#surfaces)) |
| `components.odin` | The render components' stable IDs: `Camera`, `Mesh_Renderer`, the lights, `Light_Options`, `Decal`, `Decal_Receiver`, `View_Model`, `Fume_Renderer` ([Components](assets.md#components)) |
| `materials.odin` | `Material_Table`, pipelines by material, bins, the default material, the substitutes for pipelines that compile ([Runtime](materials.md#runtime)) |
| `shaders.odin` | `Shader_Pipeline` and the `sync_*_pipeline` procedures that compile from shader assets ([GPU residency](assets.md#gpu-residency)) |
| `residency.odin` | `Residency`: the GPU resources of texture and mesh assets ([GPU residency](assets.md#gpu-residency)) |
| `shading.odin` | The forward pass's quad counts and `Shading_Stats` ([Quad overdraw](lighting-and-shadows.md#quad-overdraw)) |
| `decals.odin` | The decals' records, their order and cap, their materials' blocks, the clusters' bitmasks and the receiver layers ([Decals](decals.md#decals)) |
| `lights.odin` | Light extraction, the cluster pass, the area lights' tables ([Lights and clusters](lighting-and-shadows.md#lights-and-clusters)) |
| `shadows.odin` | Shadow assignment, the atlas, cascades, the ray-traced mask ([Shadows](lighting-and-shadows.md#shadows)) |
| `ray_scene.odin` | The scene's acceleration structure, its requests and build, the hit table, and hit shading's binning and dispatches ([Ray scene](ray-scene.md#ray-scene)) |
| `transparency.odin` | Moment-based and sorted transparency ([Transparency](transparency.md#transparency)) |
| `particles.odin` | `Particle_System`, the pool, the systems' slots and the simulation's passes, the ribbons' build and the mesh particles' draws ([Particles](particles.md#particles)) |
| `fumes.odin` | The fume renderers' slots and clocks, their sequences and the pool of their frames with its copy pass, each view's records and tiles, the ambient pass and the march ([Fumes](fumes.md#fumes)) |
| `fume_shadows.odin` | The lights' shadow views of the fumes: their plan, their slots of the atlas, their march and the lookup's constants ([Fumes: Shadows](fumes.md#shadows)) |
| `sheet_sprites.odin` | `Sprite_Renderer`: the sprites' extraction and sort, their records, their draw and their IDs' ([2D](2d.md#sprite-renderers)); `lib/engine/sprite` plays their animations |
| `sprites.odin` | Compute sprites: `Sprite`, the records that the CPU and GPU passes write, their tiles, bins and light, and their passes into the moments ([Sprites](transparency.md#sprites)) |
| `ambient_occlusion.odin` | GTAO, HBAO or SSAO on the compute queue ([Ambient occlusion](ambient-occlusion.md#ambient-occlusion)) |
| `gi.odin` | Screen-space radiance cascades ([Global illumination](global-illumination.md#global-illumination)) |
| `gi_probes.odin` | The world probes: their levels, schedule, storage and passes ([World probes](global-illumination.md#world-probes)) |
| `gi_split.odin` | The split radiance cascades: their windows, tables, storage and passes ([Split cascades](global-illumination.md#split-cascades)) |
| `gi_restir.odin` | ReSTIR GI: its tiles, reservoirs and passes ([ReSTIR GI](global-illumination.md#restir-gi)) |
| `gi_restir_guide.odin` | ReSTIR GI's ray guide: its cells, quadtrees, build and debug view ([Ray guiding](global-illumination.md#ray-guiding)) |
| `gi_voxel.odin` | The voxel cones: their clipmap's levels, schedule, storage, voxelization views and passes ([Voxel cones](global-illumination.md#voxel-cones)) |
| `reflections.odin` | The reflections' `REFLECTION_PARAMS` and `Reflection_Settings` ([Quality](quality.md#quality)) |
| `reflection_probes.odin` | The reflection probes: their slots, the capture's turns and faces, its prefilter into the cube array, and their records ([Reflection probes](lighting-and-shadows.md#reflection-probes)) |
| `screen_reflections.odin` | The screen-space reflections: the depth pyramid, the trace, the resolve, the temporal pass and the lit scene, and `Frame.reflections`, which the traced reflections share ([Screen-space reflections](lighting-and-shadows.md#screen-space-reflections)) |
| `traced_reflections.odin` | The traced reflections: their trace through the ray scene, their batch of hit shading, the hits' light and the light pass into the screen-space reflections' resolve ([Ray-traced reflections](lighting-and-shadows.md#ray-traced-reflections)) |
| `sky_cube.odin` | The sky's cubemap: its capture, its prefilter by roughness, its ring and its builds a mip a frame ([Specular light](sky.md#specular-light)) |
| `fog.odin` | The froxel fog volume ([Volumetric fog](fog.md#volumetric-fog)) |
| `clouds.odin` | The volumetric clouds: their settings, noise, shadow map, march, history and composite ([Clouds](clouds.md#clouds)) |
| `post.odin` | Temporal AA, exposure, bloom, the tone mapping lookup table ([Post-processing](post-processing.md#post-processing)) |
| `spatial_aa.odin` | The tone map pass, FXAA and SMAA 1x ([Anti-aliasing](anti-aliasing.md#anti-aliasing)) |
| `upscalers.odin` | FSR's upscaler and its motion pass ([Anti-aliasing](anti-aliasing.md#fsr)) |
| `depth_of_field.odin` | The depth of field from the camera's lens ([Depth of field](post-processing.md#depth-of-field)) |
| `post_effects.odin` | A game's own post passes at fixed points ([Post effects](post-processing.md#post-effects)) |
| `debug_views.odin` | The editor's debug views and feature toggles ([Debug views](post-processing.md#debug-views)) |
| `preview.odin` | Material previews into their own shared targets ([Material previews](materials.md#material-previews)) |

The shaders are engine content in `lib/engine/content/shaders`: one `.hlsl` asset per pass (`cull_draws`, `select_patches`, `cull_patches`, `cluster_lights`, `shadow_mask`, `hit_bin`, `hit_default`, `gtao*`, `hbao`, `ssao`, `gi_*`, `fog_*`, `sky*`, `clouds_*` with `cloud_shadow.hlsli`, `cube_prefilter`, `cube_downsample`, `reflection_probe_face`, `reflection_probe_irradiance`, `ssr_*`, `rtr_*`, `transparency_composite`, `sprite_*`, `particle_*`, `temporal_aa`, `exposure_*`, `bloom`, `tone_lut`, `tone_map`, `fxaa`, `smaa_*`, `output`, `debug_view`, `debug`, and the editor's `overlay`, `pick` and `icons`), and the material templates as `.hlsli` includes (`material_passes.hlsli` and the files it includes). Shading models are in `lib/engine/content/shading`.

**How a frame is built.** The game calls `render.draw_frame(&renderer, &world, frame_desc)` once a frame. `draw_frame` resolves the settings at the camera, extracts the lights and the GPU scene's instances, builds a `render.Graph` in frame memory with every pass that the settings and the frame need, calls the game's hooks at their points, and executes the graph, which records the barriers and submits ([Frame](frame.md#frame)). The main types:

| Type | Where it lives | What it is |
|---|---|---|
| `Renderer` | `Game_State` | Handles only: the residency table, the texture cache, the debug lines, the extractors, the materials, the GPU scene, the lights' clusters, the ray scene's acceleration structure, the volumes' query, the frame's own view's `View_State`, and each feature's pipelines |
| `View_State` | `Renderer.view`, or the caller's, in `Game_State` | What the renderer keeps for one camera between frames: its histories, last frame's camera, exposure, occlusion culling, global illumination and stats ([Views](frame.md#views)) |
| `Frame_Desc` | Frame memory | What the game asks for this frame: the view, the size, the editor's flags, the settings or nil, the hooks, the previews |
| `Frame` | Frame memory | What the hooks see: the graph, the view and its projections, the targets, the exposure, the jitter, the hooks' `data` |
| `View` | Either | A camera: pose, projection, viewport, and the view model's projection |
| `Gpu_Scene` | `Renderer` | The persistent instance buffer, its slots, the render origin, the draw items and bins |
| `Material_Table` | `Renderer` | The loaded materials and instances, their pipelines, and the frame's parameter blocks |
| `Residency` | `Renderer` | The resident textures and meshes by GUID, and their streaming state |
| `Texture_Cache` | `Renderer` | The transient textures that every view shares, keyed by description, and the frame count |

## Goals

- **Layers:** the world, the view model, the UI and debug drawing each have their own target and their own rules, and one output pass combines them.
- **Shading models:** a new lighting model is one HLSL file and one declaration. Materials pick a shading model, and every pass that draws them works without changes.
- **Materials from graphs:** a node graph in the editor makes a material. A material instance changes its parameters and needs no new shaders.
- **Fixed places in the frame:** volumetric fog, global illumination, bloom, exposure, tone mapping, ambient occlusion and ray-traced shadows each have their place in the frame and the inputs they need.

## Decisions

| Question | Decision | Why |
|---|---|---|
| Shading path | Clustered forward, with a depth and normal prepass | See [Clustered forward](lighting-and-shadows.md#clustered-forward). |
| Visibility buffer | Not the shading path | A prototype on the mesh shader path was measured in Sponza and Jungle Ruins. It removed the forward pass's quad overdraw, 40 to 70 % helper lanes on dense meshes, but there that shading costs a tenth of a millisecond or less. Its visibility pass cost 1.5 to 2 times the prepass that it replaced, so Sponza was 2 to 12 % slower, and Jungle Ruins, which its geometry bounds, was no faster than the forward pass's best runs. See [Visibility buffer](lighting-and-shadows.md#visibility-buffer). |
| Depth | Reversed Z: test `Greater`, clear 0. A perspective view's far plane is at infinity and its depth is `near / z`. An orthographic view's depth is `(far - z) / (far - near)` | `D32_Float` has its precision near 0. Reversing puts that precision in the distance instead of at the near plane, where nothing needs it. See Reed in [References](#references). |
| Scene color | `RGBA16_Float`, linear, pre-exposed | Bloom, exposure and tone mapping need HDR. Pre-exposure keeps bright values inside the half-float range. |
| View model | A second view drawn into the scene's targets, not a separate target | See [View model](layers-and-output.md#view-model). |
| UI and debug | Separate targets, combined after tone mapping | Tone mapping and exposure do not change them, and the scene can render at a lower resolution than the UI does. The debug layer has the scene's size, for the depth that it tests against. |
| HDR output | HDR10 by default on a display in HDR, scRGB on request; the tone mapper's SDR result, opened up above a knee to the display's peak | The tone mappers keep their look, and SDR's white, which the UI has, is as bright as Windows shows SDR content. See [HDR output](layers-and-output.md#hdr-output). |
| Instance positions | Relative to a render origin that snaps to a 1024 m grid, in a persistent GPU scene | See [GPU scene](gpu-scene.md#gpu-scene). |
| Anti-aliasing | Temporal by default, FXAA or SMAA 1x, or AMD's FSR where the device runs it, as the quality chooses; no MSAA | Fog, GI and ambient occlusion all need temporal accumulation, so the frame has the history and velocities anyway. FXAA and SMAA are for a game that does not want temporal AA's blur in motion. FSR runs through the GPU interface, which loads its library at run time, so temporal AA stays the fallback on every device. See [Anti-aliasing](anti-aliasing.md#anti-aliasing). |

## References

Each entry names the section that follows it.

- Intel, [XeGTAO](https://github.com/GameTechDev/XeGTAO): the reference implementation that [Ambient occlusion](ambient-occlusion.md#ambient-occlusion) follows for its depth levels, slice search and edge-aware denoiser.
- Jorge Jimenez, Xian-Chun Wu, Angelo Pesce, Adrian Jarabo, [*Practical Real-Time Strategies for Accurate Indirect Occlusion*](https://www.activision.com/cdn/research/Practical_Real_Time_Strategies_for_Accurate_Indirect_Occlusion_NEW%20VERSION_COLOR.pdf), SIGGRAPH 2016: GTAO in [Ambient occlusion](ambient-occlusion.md#ambient-occlusion).
- Cyril Crassin, Fabrice Neyret, Miguel Sainz, Simon Green, Elmar Eisemann, [*Interactive Indirect Illumination Using Voxel Cone Tracing*](https://research.nvidia.com/publication/2011-09_interactive-indirect-illumination-using-voxel-cone-tracing), Pacific Graphics 2011, and Cyril Crassin, Simon Green, *Octree-Based Sparse Voxelization Using the GPU Hardware Rasterizer*, OpenGL Insights, 2012: the cones, their weights and the voxelization's running means in [Voxel cones](global-illumination.md#voxel-cones). Alexey Panteleev, [*Practical Real-Time Voxel-Based Global Illumination for Current GPUs*](https://on-demand.gputechconf.com/gtc/2014/presentations/S4552-rt-voxel-based-global-illumination-gpus.pdf), GTC 2014: the clipmap in the octree's place, and its toroidal storage.
- Alexander Sannikov, [*Radiance Cascades: A Novel High-Resolution Formal Solution for Multiresolution Global Illumination*](https://github.com/Raikiri/RadianceCascadesPaper): the cascades, intervals and merge of [Global illumination](global-illumination.md#global-illumination), in their screen-space form.
- Cedrick Münstermann, Stefan Krumpen, Reinhard Klein, Christoph Peters, [*Moment-Based Order-Independent Transparency*](https://momentsingraphics.de/I3D2018.html), I3D 2018: the four power moments of [Transparency](transparency.md#transparency).
- Johan Köhler, [*Practical Order Independent Transparency*](https://research.activision.com/content/dam/atvi/activision/atvi-touchui/research/tech-reports/docs/PracticalOIT.pdf), Treyarch: compute sprites, their tiles and their particle lightmap, which [Sprites](transparency.md#sprites) rasterizes into the moments.
- Eric Heitz, Jonathan Dupuy, Stephen Hill, David Neubelt, [*Real-Time Polygonal-Light Shading with Linearly Transformed Cosines*](https://eheitzresearch.wordpress.com/415-2/), SIGGRAPH 2016, and Eric Heitz, Stephen Hill, [*Real-Time Line- and Disk-Light Shading with Linearly Transformed Cosines*](https://blog.selfshadow.com/publications/s2017-shading-course/), SIGGRAPH 2017 course: [Area lights](lighting-and-shadows.md#area-lights), including the horizon-clipped sphere table.
- Christopher Burns, Warren Hunt, [*The Visibility Buffer: A Cache-Friendly Approach to Deferred Shading*](https://jcgt.org/published/0002/02/04/), JCGT 2013: the [Visibility buffer](lighting-and-shadows.md#visibility-buffer) that was measured against clustered forward.
- Ola Olsson, Markus Billeter, Ulf Assarsson, [*Clustered Deferred and Forward Shading*](https://efficientshading.com/2012/01/01/clustered-deferred-and-forward-shading/), HPG 2012: [Lights and clusters](lighting-and-shadows.md#lights-and-clusters).
- Nathan Reed, [*Depth Precision Visualized*](https://developer.nvidia.com/content/depth-precision-visualized), 2015: the reversed infinite Z in [Decisions](#decisions).
- Brian Karis, [*Real Shading in Unreal Engine 4*](https://cdn2.unrealengine.com/Resources/files/2013SiggraphPresentationsNotes-26915738.pdf), SIGGRAPH 2013: the `Lit` shading model's GGX, Smith visibility, Schlick Fresnel and the environment BRDF fit in [Shading models](materials.md#shading-models), and the split sum's prefiltered environment, its GGX importance sampling at Hammersley points and the normal, view and reflection taken as one, in the sky's [cubemap](sky.md#specular-light).
- Jaroslav Křivánek, Mark Colbert, [*Real-time Shading with Filtered Importance Sampling*](https://doi.org/10.1111/j.1467-8659.2008.01253.x), EGSR 2008, and GPU Gems 3, chapter 20: the sky [cubemap](sky.md#specular-light)'s prefilter, whose samples read the source's mip for their solid angle.
- Brian Karis, [*High Quality Temporal Supersampling*](https://de45xmedrsdbp.cloudfront.net/Resources/files/TemporalAA_small-59732822.pdf), SIGGRAPH 2014, and Lasse Jon Fuglsang Pedersen, [*Temporal Reprojection Anti-Aliasing in INSIDE*](https://www.gdcvault.com/play/1022970/Temporal-Reprojection-Anti-Aliasing-in), GDC 2016: the velocity dilation, YCoCg clipping and reversible tone map of [Post-processing](post-processing.md#post-processing)'s temporal AA.
- Jorge Jimenez, [*Next Generation Post Processing in Call of Duty: Advanced Warfare*](https://www.iryoku.com/next-generation-post-processing-in-call-of-duty-advanced-warfare/), SIGGRAPH 2014: the 13-tap downsample with luminance weighting, the tent upsample and the Halton jitter in [Post-processing](post-processing.md#post-processing).
- Timothy Lottes, [*FXAA*](https://developer.download.nvidia.com/assets/gamedev/files/sdk/11/FXAA_WhitePaper.pdf), NVIDIA 2011, and FXAA 3.11: the edge search and subpixel blend of [Anti-aliasing](anti-aliasing.md#fxaa)'s FXAA.
- Jorge Jimenez, Jose I. Echevarria, Tiago Sousa, Diego Gutierrez, [*SMAA: Enhanced Subpixel Morphological Antialiasing*](https://www.iryoku.com/smaa/), Eurographics 2012, and its [reference implementation](https://github.com/iryoku/smaa): [Anti-aliasing](anti-aliasing.md#smaa)'s SMAA 1x, which includes it as it is.
- AMD, [*FidelityFX Super Resolution 3.1 upscaler*](https://github.com/GPUOpen-LibrariesAndSDKs/FidelityFX-SDK/blob/main/Kits/FidelityFX/docs/techniques/super-resolution-upscaler.md), in the AMD FSR SDK: the inputs, motion, jitter and exposure of [Anti-aliasing](anti-aliasing.md#fsr)'s FSR.
- Troy Sobotka, [AgX](https://github.com/sobotka/AgX); Khronos, [PBR Neutral tone mapper](https://github.com/KhronosGroup/ToneMapping); Academy, [ACES](https://github.com/ampas/aces-dev): the tone mappers in the lookup table of [Post-processing](post-processing.md#post-processing).
- Bart Wronski, [*Volumetric Fog: Unified compute shader based solution to atmospheric scattering*](https://bartwronski.com/publications/), SIGGRAPH 2014, and Sébastien Hillaire, [*Physically Based and Unified Volumetric Rendering in Frostbite*](https://www.ea.com/frostbite/news/physically-based-unified-volumetric-rendering-in-frostbite), SIGGRAPH 2015: the froxel volume, injection, temporal blend and integration of [Volumetric fog](fog.md#volumetric-fog). The phase function is Henyey and Greenstein, 1941.
- Sébastien Hillaire, [*A Scalable and Production Ready Sky and Atmosphere Rendering Technique*](https://sebh.github.io/publications/egsr2020.pdf), EGSR 2020, and Eric Bruneton, Fabrice Neyret, [*Precomputed Atmospheric Scattering*](https://hal.inria.fr/inria-00288758/document), EGSR 2008: the air's model, the transmittance table's layout, the multiple scattering table and the sky view table of [Sky](sky.md#the-atmosphere), and the [aerial perspective](sky.md#aerial-perspective) volume.
- Andrew Schneider, Nathan Vos, [*The Real-Time Volumetric Cloudscapes of Horizon: Zero Dawn*](https://advances.realtimerendering.com/s2015/), SIGGRAPH 2015: the weather map's channels, the Perlin-Worley shape and Worley detail noise, the height gradients by cloud type, the curl, the powder effect and the march's steps of [Clouds](clouds.md#clouds).
- Sébastien Hillaire, [*Physically Based Sky, Atmosphere and Cloud Rendering in Frostbite*](https://www.ea.com/frostbite/news/physically-based-sky-atmosphere-and-cloud-rendering), SIGGRAPH 2016 course: the energy-conserving integration of each sample's scattering, the reprojection of the clouds by their mean distance, and the dual-lobe phase of [Clouds](clouds.md#lighting).
- Magnus Wrenninge, Chris Kulla, Viktor Lundqvist, [*Oz: The Great and Volumetric*](https://dl.acm.org/doi/10.1145/2504459.2504518), SIGGRAPH 2013 talk: the octaves of multiple scattering that attenuate the light, the extinction and the phase's eccentricity in [Clouds](clouds.md#lighting).
- Louis Bavoil, Miguel Sainz, Rouslan Dimitrov, [*Image-Space Horizon-Based Ambient Occlusion*](https://developer.download.nvidia.com/presentations/2008/SIGGRAPH/HBAO_SIG08b.pdf), SIGGRAPH 2008 talk: the horizon tracking of [Ambient occlusion](ambient-occlusion.md#techniques)'s HBAO.
- Martin Mittring, [*Finding Next Gen: CryEngine 2*](https://dl.acm.org/doi/10.1145/1281500.1281671), SIGGRAPH 2007 course: screen-space ambient occlusion, which [Ambient occlusion](ambient-occlusion.md#techniques)'s SSAO orients around the normal.
- Martin Roberts, [*The Unreasonable Effectiveness of Quasirandom Sequences*](https://extremelearning.com.au/unreasonable-effectiveness-of-quasirandom-sequences/), 2018: the R2 sequence of the [split cascades](global-illumination.md#split-cascades)' ray directions. The jitter is the Halton (2, 3) sequence.
- Alan Wolfe, Nathan Morrical, Tomas Akenine-Möller, Ravi Ramamoorthi, [*Spatiotemporal Blue Noise Masks*](https://diglib.eg.org/handle/10.2312/sr20221161), EGSR 2022, and Iliyan Georgiev, Marcos Fajardo, [*Blue-noise Dithered Sampling*](https://dl.acm.org/doi/10.1145/2897839.2927430), SIGGRAPH 2016 talk: the swaps and the energy of `tools/stbn`, whose noise [Ambient occlusion](ambient-occlusion.md#ambient-occlusion) and the [screen-space reflections](lighting-and-shadows.md#screen-space-reflections) sample.
- Tomasz Stachowiak, [*Stochastic Screen-Space Reflections*](https://www.ea.com/frostbite/news/stochastic-screen-space-reflections), SIGGRAPH 2015, and Eric Heitz, [*Sampling the GGX Distribution of Visible Normals*](https://jcgt.org/published/0007/04/01/), JCGT 2018: the rays, the ratio-estimator resolve and the temporal pass of the [screen-space reflections](lighting-and-shadows.md#screen-space-reflections), which the [traced reflections](lighting-and-shadows.md#ray-traced-reflections) share.
- Zina Cigolle, Sam Donow, Daniel Evangelakos, Michael Mara, Morgan McGuire, Quirin Meyer, [*A Survey of Efficient Representations for Independent Unit Vectors*](https://jcgt.org/published/0003/02/01/), JCGT 2014: the octahedral normals of the [Prepass](lighting-and-shadows.md#prepass) and the GI's direction folding.
- Microsoft, [*Common Techniques to Improve Shadow Depth Maps*](https://learn.microsoft.com/en-us/windows/win32/dxtecharts/common-techniques-to-improve-shadow-depth-maps) and [*Cascaded Shadow Maps*](https://learn.microsoft.com/en-us/windows/win32/dxtecharts/cascaded-shadow-maps): the cascades, texel snapping, bias and sampling of [Shadows](lighting-and-shadows.md#shadows).
- Ulrich Haar, Sebastian Aaltonen, [*GPU-Driven Rendering Pipelines*](https://advances.realtimerendering.com/s2015/), SIGGRAPH 2015: the [GPU scene](gpu-scene.md#gpu-scene) and its bins as indirect draws.
- Arseny Kapoulkine, [niagara](https://github.com/zeux/niagara): the `f16` culling sphere and the 16-bit refs from a base that the [mesh shader path](gpu-scene.md#mesh-shader-path) decodes.
- Khronos, [glTF Sample Assets](https://github.com/KhronosGroup/glTF-Sample-Assets): the DamagedHelmet that [Content pipeline](../content/kinds/meshes.md#meshes) measures, and the preview meshes' format.
- Sébastien Lagarde, Charles de Rousiers, [*Moving Frostbite to Physically Based Rendering*](https://seblagarde.wordpress.com/2015/07/14/siggraph-2014-moving-frostbite-to-physically-based-rendering/), SIGGRAPH 2014: the windowed inverse-square falloff of [Lights and clusters](lighting-and-shadows.md#lights-and-clusters), pre-exposure, and the histogram exposure with EV100 of [Post-processing](post-processing.md#post-processing).
- Microsoft, [*Using DirectX with high dynamic range displays and advanced color*](https://learn.microsoft.com/en-us/windows/win32/direct3darticles/high-dynamic-range): HDR10, scRGB, PQ and the SDR white level in [HDR output](layers-and-output.md#hdr-output).
