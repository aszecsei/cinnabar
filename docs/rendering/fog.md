# Volumetric fog

The fog is a froxel volume: screen tiles of the [quality](quality.md#levels)'s `FOG_LEVEL_TILE` pixels, 16 at every level (see [Tile size](#tile-size)), in its depth slices (`FOG_LEVEL_SLICES`: 32 to 96, and 64, two for each of the clusters' slices, at High) (`lib/engine/render/fog.odin`). Its texels are a 3D texture (see [GPU](../gpu/resources-and-pipelines.md#resources)).

- **The `Fog` settings** (stable ID 38, see [Settings](frame.md#settings)) give the frame its fog, from the volumes at the camera. `density` is the share of light that a meter of fog takes away, at and below `base_height`, a height in the world in meters. Above it, the density falls off by `height_falloff` per meter. `albedo` is the share of that light that the fog scatters, per channel (white by default). `anisotropy` is Henyey-Greenstein's g: above 0, the fog glows around a light that the camera looks toward. Without a density, or without the fog's pipelines, the frame has no fog passes.
- **Injection** (`fog_inject.hlsli`, a compute pass after the clusters, the shadow maps and the world probes' update): each froxel takes a point in its slice, which moves through 8 places from frame to frame. It writes the scattering and the extinction there, and the light that the point scatters toward the camera: every directional light, the punctual lights of its cluster with their falloff, each with Henyey-Greenstein's phase and its shadow maps, and the indirect light. Where the [world probes](global-illumination.md#world-probes) run, that is theirs (see [Indirect light](#indirect-light)). Otherwise it is the sky's light, the [ambient light](sky.md#ambient-light): Flat's colors, the atmosphere's, or the texture's. It goes through Henyey-Greenstein's phase as far as the ambient's first harmonics go (`ambient_scattered` in `ambient.hlsli`, `c + 1.5·g·(G·v)` with `v` from the camera toward the point; see [Ambient light](sky.md#ambient-light)). Without anisotropy it is the ambient light's average over every direction. Above 0, fog takes more of the light from the side of the sky behind it as the camera sees it, so fog toward a low sun's horizon glows with that part of the sky, and its tint follows the sky as the sun moves. The directional light that casts the [cloud shadow](clouds.md#shadow) is darkened by it through the light loop, which is the only directional shadow the fog has past the shadow maps' 100 m. A light with a channel of the shadow mask has no shadow maps, so in a frame with a mask the traced shader (`fog_inject_traced.hlsl`) traces a ray toward it, through the shadow casters of the [ray scene](ray-scene.md#ray-scene). A frame without one, because the device has no `Ray_Query` or the quality does not trace, uses `fog_inject.hlsl`. A frame where the world probes run uses `fog_inject_probes.hlsl`, which traces as the traced one does. Then the froxel blends 10% of this frame (`FOG_BLEND`) into its history, read where the froxel's middle was in last frame's volume, so a still camera reads its own texel. The volume is not pre-exposed.
- **Integration** (`fog_integrate.hlsl`) walks each tile's froxels from the camera outward. For each, it writes the light that the fog scatters toward the camera up to the slice's far end, and the share of light from there that reaches the camera. Each slice integrates its light as the fog dims it, so the result does not depend on the slices' thickness.
- **In an [orthographic view](frame.md#orthographic-views)** the froxels use the clusters' even slices, each froxel is a box, and a ray through a tile is as long as its depth.
- **The forward pass** reads the volume at each pixel's position, trilinearly: `color × transmittance + scattered`, before the exposure. The view model's pixels take their place from the camera's projection, as the clusters do. In `Atmosphere`, the [aerial perspective](sky.md#aerial-perspective) comes first: the air between the camera and the pixel dims its color and adds the air's light, and the fog then dims both and adds its own (`air_and_fog_at` in `fog_at.hlsli`). The air goes on past the fog's far end, so a surface beyond 500 m has no seam there. The transparent and sorted surfaces, the sprites and the sprite renderers read both in the same way. The [fumes' march](fumes.md#the-air-and-the-fog) reads them once for each span of 16 m of a ray, at the span's mean depth.
- **The background:** where nothing drew, the scene holds the `Environment`'s background or its [sky](sky.md#passes) with the [clouds](clouds.md#passes) composed over it, which the forward pass did not fog. A last pass (`fog_background.hlsl`), after the clouds' composite, dims it by the whole volume and adds the volume's light, pre-exposed. The volume ends at the clusters' far end (`CLUSTER_FAR`, 500 m), so fog beyond it adds nothing.
- A game's own draws in `world_draw` are not fogged unless their shaders read the volume.
- **The tile** reaches the injection and the integration in their push constants (`Fog_Push.tile`, `Integrate_Push.tile`), which place each froxel's point at its tile's center. The forward pass, the background pass and the history's lookup take the volume's share of the screen (`Frame_Constants.fog_scale`), since the last tiles reach past the screen's edges.

## Indirect light

Where the [world probes](global-illumination.md#world-probes) run, with `Split_Cascades` or `Restir` and `Ray_Query` (High and Ultra), the fog's indirect light comes from them, not from the sky ([#741](https://github.com/aszecsei/cinnabar/issues/741)). So fog in a closed room takes the room's light, and fog in a corridor that a lamp lights through red glass is red.

- **The lookup** (`probe_ambient` in `gi_probes.hlsli`) finds the probes' irradiance at the froxel's point along each of the six axes, in one walk of the probes (`sample_probes_axes`). A point in a medium has no normal to bias toward, so a probe's state, place, trilinear weight and visibility weight are the same for every axis, and only its facing weight and its irradiance differ. Each axis takes its levels and their blend as `sample_probes` does. An axis that no probe answers takes the ambient light along it.
- **The fit.** The six fit the ambient light's linear form (`ambient_fit` in `ambient.hlsli`): the constant is their mean, and the gradient along each axis is half the difference of its two. The fumes' [ambient pass](fumes.md#the-ambient-pass) fits its six in the same way. The fit goes through `ambient_scattered` as the sky's light does, so the fog's anisotropy favors the light from behind it. A froxel where no probe answers takes the ambient light.
- **Its own pipeline.** Only `fog_inject_probes.hlsl` has the lookup: it is the traced injection with `FOG_PROBES`, since the probes need `Ray_Query` too. `add_fog_passes` picks it in a frame where the probes run and its pipeline is ready (`Fog_Injection`), and then the injection reads the probes after their update on the compute queue (`declare_probe_reads`). It traces the lights in the shadow mask as the traced injection does, so it reads the ray scene too, even in a frame whose traced pipeline is not ready yet. The other two pipelines have no lookup: behind a branch in every injection, it makes Medium's injection, which never takes the branch, 29 to 30 µs in Sponza instead of 23, for the registers that it holds. So a frame without the probes pays nothing for the lookup.
- **The queue.** The injection's wait for the compute queue adds no wait to the frame: the graph puts the injection in one submission with the world pass, which already waits for the compute queue's earlier work, the GI's among it.

### The cost

Four arms of the lookup give the same fit:
- **A:** six `sample_probes` at each froxel, one for each axis, as the fumes' ambient pass makes them.
- **B:** the lookup at each froxel, in one walk of the probes. This is the one kept.
- **C:** B's lookup at one point for each 2×2×2 froxels, 65,280 at High, in a `fog ambient` pass on the compute queue. It writes three `RGBA16_Float` 3D textures, which the injection reads trilinearly.
- **D:** the same at one point for each of the light clusters' cells, 16,320.

The scenes are Sponza with the fog of the [tile study](#tile-size), from three places: the nave from its end (10.5, 3.06, −0.15, yaw −π/2), the curtains (−4, 1.7, 0, pitch 0.3) and the upper gallery (−6, 7.2, 5.2, yaw π/2); and the corridor of mygame's `glass_shadows_fog.scene`, from (−4, 1.6, 7.8) facing its red window. Each is in the editor's viewport at 1920×1080 on an RTX 5090, and each time is the median of 9 timing summaries, in microseconds. A level with "split" is the preset with the split cascades set by hand. A, C and D are branches in both injections in these measurements, so their Low and Medium rows carry the branch's registers. C's and D's cells are the injection and their pass. The ambient light's column is the injection as it is in a frame without the probes.

Sponza, as nave / curtains / gallery:

| Level | Ambient light | B, kept | A | C | D |
|---|---|---|---|---|---|
| Low | 14 / 14 / 13 | 13 / 13 / 13 | | 14 / 14 / 15 | |
| Medium | 23 / 23 / 23 | 24 / 24 / 23 | 25 / 25 / 25 | 22 / 23 / 22 | |
| High | 33 / 44 / 30 | 72 / 78 / 68 | 181 / 183 / 173 | 34 + 38 / 44 + 34 / 31 + 34 | 33 + 38 / 44 + 35 / 30 + 37 |
| Ultra | 42 / 56 / 38 | 98 / 109 / 91 | 257 / 256 / 244 | 43 + 44 / 57 + 36 / 39 + 42 | 42 + 46 / 57 + 35 / 38 + 43 |
| Low, split | 13 / 13 / 13 | 46 / 47 / 47 | 132 / 130 / 129 | 15 + 36 / 15 + 30 / 14 + 33 | 15 + 36 / 14 + 34 / 14 + 35 |
| Medium, split | 23 / 23 / 23 | 65 / 66 / 61 | | 24 + 40 / 24 + 34 / 24 + 43 | 23 + 37 / 24 + 35 / 24 + 35 |

The corridor:

| Level | Ambient light | B, kept | C | D |
|---|---|---|---|---|
| Low | 15 | 15 | 13 | |
| Medium | 22 | 22 | 22 | |
| High | 35 | 75 | 36 + 33 | 36 + 35 |
| Ultra | 48 | 106 | 48 + 36 | 48 + 45 |
| Low, split | 15 | 46 | 14 + 59 | 14 + 82 |
| Medium, split | 22 | 61 | 25 + 99 | 24 + 43 |

- **B** takes 1.8 to 2.4 times the injection at High and Ultra: 34 to 40 µs more at High and 53 to 58 µs at Ultra. A scene with few lights has a cheaper injection, which the lookup then outweighs: in mygame's glass scene it takes 74 µs at High and 103 µs at Ultra, against 23 and 31, 3.2 and 3.4 times. Low and Medium cost the same with it as without it, within 0.5 µs.
- **A** takes 4.2 to 6.5 times the injection: each of its six lookups walks the probes again.
- **C and D** leave the injection as it is with the ambient light, but their pass takes 30 to 46 µs in Sponza and 33 to 99 µs in the corridor, the most with the split cascades at Low and Medium. C's pass, with four times D's points, takes about what D's does, so its time is not in its points. In all, they cost about what B does.
- **Their light.** The mean of 20 screenshots of the Fog view at 3 stops over the exposure, without clouds, against B's, in 8-bit codes, at the 99th and 99.9th percentiles of each pixel's largest difference. In Sponza's gallery at High, two runs of B differ by 1.15 and 1.3; C differs by 6.6 and 43, and D by 5.2 and 44, at the far window and the lamps, where the light changes within a cell. At Ultra, two runs of B differ by 1.45, C by 4.5 and D by 5.6. In the corridor at Ultra, two runs of B differ by 5.3, C by 12 and D by 9.6.

B is kept, in its own pipeline: it costs about what C and D cost in all, with each froxel's own light, and a frame without the probes pays nothing for it.

**The result.** The mean of 20 screenshots of the corridor from the same place, with the ambient light and with the probes' light, in 8-bit codes:

| View, region | High, ambient | High, probes | Ultra, ambient | Ultra, probes |
|---|---|---|---|---|
| Fog, the left wall | 0, 0, 0 | 32, 2, 2 | 0, 0, 0 | 33, 2, 1 |
| Fog, the floor | 0, 0, 0 | 56, 9, 5 | 0, 0, 0 | 56, 8, 5 |
| Lit, the left wall | 8, 0, 0 | 23, 1, 1 | 6, 0, 0 | 20, 1, 1 |

The corridor's scene has no ambient light, as a closed room should have none, so with the ambient light its fog takes only the lamp's direct light, and the Fog view shows nothing at the walls and the floor. With the probes, it takes the red light that the window lets in and the walls bounce. In Sponza's upper gallery, the ambient light gives the fog under the gallery's vault the sky's light, as bright as the fog over the court, so it hides the gallery. With the probes, it takes the little light that reaches it, and only the court beyond the arches stays hazy:

| View, region | High, ambient | High, probes | Ultra, ambient | Ultra, probes |
|---|---|---|---|---|
| Fog, the gallery's far end | 241 | 52, 47, 41 | 241 | 48, 43, 37 |
| Fog, the inner wall | 177 | 1 | 177 | 1 |
| Fog, the court beyond the arches | 219 | 124, 120, 116 | 219 | 122, 119, 114 |
| Lit, the gallery's far end | 187 | 26, 22, 17 | 187 | 22, 18, 13 |

The final pipeline's Fog view differs from B's arm by 2.1 at High and 1.6 at Ultra at the 99th percentile, where two runs of B differ by 1.15 and 1.45.

## Tile size

The froxels are 16 pixels across at every level. 8-pixel tiles at Ultra, as Arknights: Endfield's grid at 1080p has, were measured and left out ([#377](https://github.com/aszecsei/cinnabar/issues/377)): no capture showed a difference above the frame's own noise, and they cost about three times the injection and four times the memory.

- **Scenes:** Sponza with fog (density 0.01, anisotropy 0.6) and a sun of intensity 20, 51° up along the court, from three places looking toward the sun: down the court, whose walls cut the sunlit fog into a shaft (the court); past a pillar beside the curtains (the curtains); and up through the curtains' strips against the sunlit fog (the strips). And mygame's glass scene at its pillars (the glass). Each at Ultra, which traces the sun's shadow in the injection, in the editor's viewport at a fixed size (see [Automation](../editor/capture.md#timing)), on an RTX 5090 with D3D12.
- **Times** are the median of five profile summaries, each the average per frame over 250 ms, in microseconds:

  | View | Size | Inject, 16 px | Inject, 8 px | Integrate, 16 px | Integrate, 8 px |
  |---|---|---|---|---|---|
  | Court | 1920×1080 | 72 | 229 | 8.8 | 11.6 |
  | Curtains | 1920×1080 | 61 | 195 | 8.8 | 11.3 |
  | Strips | 1920×1080 | 51 | 149 | 8.8 | 11.6 |
  | Glass | 1920×1080 | 23 | 70 | 8.8 | 11.3 |
  | Court | 2560×1440 | 90 | 321 | 12.8 | 16.3 |
  | Curtains | 2560×1440 | 78 | 284 | 12.8 | 15.5 |
  | Strips | 2560×1440 | 64 | 213 | 12.9 | 16.0 |
  | Glass | 2560×1440 | 35 | 121 | 12.0 | 16.7 |

  The injection takes 2.9 to 3.6 times as long, since it runs the light loop, the shadow maps and the traced ray at four times the froxels. The integration walks a column of froxels per thread, and four times the columns cost about a third more.
- **Memory** at Ultra's 96 slices, `RGBA16_Float`, for the history's two textures and the integrated volume: 18.8 MB at 16 pixels and 74.6 MB at 8 at 1920×1080 (120×68 and 240×135 tiles), 33.2 MB and 132.7 MB at 2560×1440.
- **The captures:** the shaft's edges in the court, the pillar's silhouette against the fog and the strips' edges against the sunlit fog look the same at both sizes, at full size and enlarged three times. Between the two sizes, `flickerstat`'s step at the 99.9th percentile at 1920×1080 is 5 codes in the court, against 4 between two captures at one size, and 3 in the glass. In the curtains it is 13 against 4, in spots on the walls, not along the fog's edges. At 2560×1440 the two captures at one size differ as much as the two sizes do.
