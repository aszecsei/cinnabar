# Reference scenes

A reference scene is a scene of the sample with a path traced image of the same view: Blender's Cycles, with the same geometry, materials, sun and camera. `tools/refdiff` compares the engine's image with it in linear light, so the global illumination can be tuned toward a known answer instead of toward what looks right (`samples/mygame/reference/`, `tools/refdiff`).

**In this document:** [The reference room](#the-reference-room) · [The room with a probe](#the-room-with-a-probe) · [The room with a pane](#the-room-with-a-pane) · [The metal scene](#the-metal-scene) · [The fumes scene](#the-fumes-scene) · [Comparing](#comparing) · [Measuring a change](#measuring-a-change) · [Making a reference](#making-a-reference) · [What the room shows](#what-the-room-shows) · [The contacts](#the-contacts)

## The reference room

`scenes/reference_room.scene`, from `samples/mygame/reference/room/reference.blend`: a closed box 4 m square and 21.4 m long, with walls 5.8 cm thick, under a black sky with no ambient light. A level sun of 1 W/m² comes through a window of 2 m × 2 m in the west wall. It lights a patch of the blue end wall and the corner of the east wall, and every other surface takes only its bounced light.

- **Geometry.** `models/reference_room/reference_room.gltf` is Blender's mesh, exported with +Y up. The exporter takes Blender's +z to glTF's +y and its +y to -z, and the cooker mirrors x (see [Meshes](../content/kinds/meshes.md#meshes)), so a point (x, y, z) in Blender is (-x, z, -y) in the scene. Its two slots are `Wall` and `Blue`.
- **Materials.** `reference_wall` and `reference_blue` are instances of the engine's default material, with the Principled BSDFs' base color, roughness and metallic: the walls 0.8 grey, roughness 0.2 and metallic 0.1, and the end wall (0.054, 0.025, 0.8), roughness 0.5. Blender's base colors are linear, as the engine's are.
- **The sun.** Blender's sun strength is its irradiance in W/m², and a `Directional_Light`'s `intensity` is the same: the hits' light is `albedo / π` times it. So the sun is 1, white, with Blender's angle of 0.526°. It travels along (0.926, 0.377, 0) in Blender, (-0.926, 0, -0.377) in the scene.
- **The camera.** At (0, 0, 20), looking down -z. Blender's lens of 80.74 mm on a sensor 36 mm wide gives 25.1° across, so at 16:9 the `Camera`'s `vertical_fov` is 0.2495 radians.
- **The volume.** A black `Environment` with no ambient light, `Manual` exposure of 2 (one stop, as the reference has), and AgX for viewing.

The Blender file's camera is a custom one with depth of field at f/2.8. The reference drops both for a plain perspective camera of the same lens, since the engine's image has neither (see [Making a reference](#making-a-reference)).

## The room with a probe

`scenes/reference_room_probe.scene` is the reference room with one [reflection probe](lighting-and-shadows.md#reflection-probes) that fills it. The walls' roughness of 0.2 is below the probes' fade, so they take the probe's light, and the room's reference has their true reflections. It checks the probe's light, and its scale by the irradiance, against Cycles ([#740](https://github.com/aszecsei/cinnabar/issues/740)).

- **The probe** is at the room's middle, (0, 0, 19.31). Its `extent` of (2.2, 2.2, 10.9) holds the room, with a `blend_distance` of 0.25 m, and its projection box of (1.942, 1.942, 10.63) is the walls' inner faces. It is `Realtime`, so its cube follows the GI as the light settles.
- **The comparison** is the room's, with the Game view's reflections at `Probes`, which `just reference` leaves as they are:

```
just edit reference_room_probe
./build/tools/editorctl.exe viewport --viewport 4 --set reflections=Probes
just reference room
```

On an RTX 5090, 8 screenshots after 25 s at each preset with its own GI, in stops against Cycles. The regions are pixel columns: the glossy east wall at the right edge (1185 to 1280), the east wall's sunlit corner (1137 to 1173, rows 110 to 620), the west wall (124 to 146), and the end wall's left part (160 to 490), at roughness 0.5, which takes no probe's light.

| | Ultra (ReSTIR GI) | High (split cascades) | Low (screen cascades) |
|---|---|---|---|
| Mean luminance | +0.19 | +0.16 | -0.30 |
| The east wall | +0.41 | +0.16 | -2.27 |
| The sunlit corner | +0.36 | +0.32 | +0.23 |
| The west wall | +0.38 | +0.77 | -2.83 |
| The end wall | +0.83 | +0.73 | -3.18 |
| The east wall with the reflections off | +0.11 | +0.08 | -1.63 |

At High and Ultra, the probe makes the glossy walls 0.08 to 0.3 stops brighter. At Low, the screen cascades miss the bounced light, which is off the screen, so the walls in shade are 2.3 to 3.2 stops darker than Cycles. The faces take only the ambient light, which is black here, so the cube holds only the sunlit surfaces, and the probe's light over the GI's specular light leaves the east wall darker than without the reflections. At every preset, the GI's diffuse light on the glossy walls is more than the cube's irradiance, so the scale stays at its cap of 1, and every region is within 0.02 stops of the same room with the scale forced to 1. In this room, with the cube's irradiance in its linear form, a cap of 2 or 4 raised the end wall, which takes no probe's light, by 0.31 or 0.91 stops at Ultra, through the GI's next frame, which is why the scale only dims.

## The room with a pane

`scenes/reference_room_pane.scene` is the reference room with a pane of the glass scene's clear glass, 1.2 m wide and 1.4 m high, at (0, −0.5, 11), 2.3 m from the blue end wall, facing it. It checks that a transparent surface takes the diffuse light at its own point where the [world probes](global-illumination.md#world-probes) run, not the light of what is behind it ([#741](https://github.com/aszecsei/cinnabar/issues/741)). It has no reference of its own.

- **The shots.** The editor's viewport at 1280 × 720, with the Game view's GI and exposure 2 stops over the scene's, 4 screenshots after 25 s at each preset. From the end wall, at (0, −0.3, 9.0) facing the room, the pane is between the camera and the room, and its face looks at the sunlit end wall. From the room's camera, at (0, 0, 20) facing the end wall, its other face looks at the room.
- **From the end wall**, the pane takes the light of the sunlit end wall that it faces. The GI's light at its pixels, which a transparent surface takes without the probes, is the light of the room behind it, and with that the pane barely shows. The step across its left edge, in 8-bit codes (the pane's columns 460 to 500 against the wall's 405 to 445, rows 230 to 620):

  | Preset | The GI's light at its pixels | The probes' light at its point |
  |---|---|---|
  | High (split cascades) | +4, +5, +6 | +26, +28, +26 |
  | Ultra (ReSTIR GI) | +4, +5, +7 | +36, +38, +38 |

- **From the room**, its face takes the room's light, which is about the light of the end wall behind it, so it looks the same either way, within 1 code.
- **The cost.** The `transparent` pass at the end wall's pose, where the pane covers about a third of the view, takes 30 µs at High and at Ultra, against 15 µs without the probes' lookup at each of its pixels.

## The metal scene

`scenes/reference_metal.scene`, from `samples/mygame/reference/metal/reference.blend`, which `build_reference.py` there builds (`blender --background --factory-startup --python build_reference.py -- reference.blend`). It checks a metal's light as the global illumination's rays see it ([#701](https://github.com/aszecsei/cinnabar/issues/701)), with the floor off the screen and, from a far camera, on it ([#705](https://github.com/aszecsei/cinnabar/issues/705)).

- **Geometry.** A floor 6 m square and 10 cm thick, a wall 3 m high and 20 cm thick along its back, a cube of 80 cm on the floor, and a mirror 2.8 m wide and 1.6 m high, 25 cm in front of the wall's left half. `models/reference_metal/reference_metal.gltf` is the four boxes joined, with their transforms applied, as `Metal_Scene`, with the slots `Wall`, `Metal` and `Mirror`. The room's coordinates apply: Blender's (x, y, z) is (-x, z, -y) in the scene.
- **Materials.** The wall is `reference_metal_wall`, 0.8 grey, roughness 0.5 and metallic 0. The floor and the cube are `reference_metal_copper`, a copper of (0.955, 0.638, 0.538), roughness 0.5 and metallic 1. The mirror is `reference_metal_mirror`, 0.95 grey, roughness 0.05 and metallic 1.
- **The sun** is 1 W/m², with an angle of 0.526°, and travels along (0.4, -0.5, -0.77) normalized in Blender, (-0.399, -0.769, 0.499) in the scene. It lights the floor, the cube's top and its +y and -x sides from above the wall's back, so the wall's front, the floor along it, the mirror and the cube's other sides are in shade.
- **The camera** is at (0.4, -1.7, 1.6) in Blender and looks level at the wall, with a lens of 35 mm on a sensor 36 mm wide, so the `Camera`'s `vertical_fov` is 0.5632 radians. The floor and the cube are below the frame. The wall's front takes only bounced light, nearly all of it off the sunlit copper, and the rays from it reach the floor off the screen, so they take the hits' own light (see [World probes](global-illumination.md#world-probes)). The mirror on the left shows the cube's sunlit +y side, about pixel (340, 580), beside its shaded +x side, about (430, 560), and the sunlit floor around it.
- **The far camera** is `scenes/reference_metal_far.scene`, with its reference in `samples/mygame/reference/metal_far/`, which `build_reference.py` builds with `far` after the output (`-- reference.blend far`). It is at (0.4, -5, 3.5) in Blender and looks down at (0.4, 2, 0.3), with the same lens, so the sunlit copper and the cube are on the screen below the wall. With the floor on the screen, the rays from the wall find it in last frame's lit scene, which shows the copper as the camera sees it, so the wall checks which hits take the screen's light (see [The screen's light on glossy hits](global-illumination.md#the-screens-light-on-glossy-hits)). The two cameras show different parts of the wall, so a comparison between them takes the same patch of it in both.
- **The volume** is the room's: a black `Environment` with no ambient light, `Manual` exposure of 2, and AgX.

With the floor on the screen, as in a first framing from farther back, the rays from the wall took the floor's light from the lit scene, which is the copper as the camera sees it. The wall was then 2.1 to 2.6 stops brighter than Cycles, with Filter Glossy on, before the first version of #701's change, which lit the specular lobe as if diffuse, and after it alike, in one run at Ultra. So a reference that measures the hits' light keeps the surfaces whose light it measures off the screen ([#705](https://github.com/aszecsei/cinnabar/issues/705)).

## The fumes scene

`scenes/reference_fumes.scene`, from `samples/mygame/reference/fumes/reference.blend`, which `build_reference.py` there builds (`blender --background --factory-startup --python build_reference.py -- reference.blend <puff.grid>`). It shows how far the fumes' march, which scatters the light once, is from a path tracer, which scatters it many times ([#716](https://github.com/aszecsei/cinnabar/issues/716)). It is not a test that passes or fails.

- **The volumes.** The sample's puff (`fumes/puff.fume`, a radius of 1.5 m, extinction 8, albedo 0.85 and anisotropy 0.3) at (-1.8, 1.6, 0.5) in the scene, and frame 90 of the smoke grenade as a still (`fumes/reference_cloud.fume`, extinction 8, albedo 0.8 and anisotropy 0.2) at (1.6, 0, 0). Cycles reads the cloud from the export itself, `fumes/smoke_grenade/smoke_grenade_0090.vdb`, with Blender's own axes, so a turn or a mirror of the cooker's axes would show. The puff has no file: `puff.grid` is its frame as the cooker makes it, which `cook fume-grid` writes, and the script writes it as `puff.vdb` with Blender's `openvdb` module, so Cycles renders the cooker's own noise. Cooked back from `puff.vdb` with `up = z`, the puff is the same to the last bit.
- **The material.** Each volume scatters `albedo × extinction × density` and absorbs `(1 - albedo) × extinction × density` of the grid's `density`, with Henyey and Greenstein's g as its anisotropy, as the march does. Cycles takes 64 volume bounces, at a step of a quarter voxel.
- **The floor** is 8 m square and 10 cm thick, its top at y = 0: the engine's 1 m box (`meshes/reference_fumes_floor.mesh`) scaled, with `reference_metal_wall`, 0.8 grey of roughness 0.5.
- **The lights.** A sun of 1 W/m², with an angle of 0.526°, travels along (0.503, -0.704, 0.503) in the scene, so each volume's shadow falls on the floor behind it to the right. A `Point_Light` of intensity 2 W/sr and range 30 m is at (-0.6, 1.2, -1.2), between the camera and the puff. Blender's point light gives its power over the whole sphere, so its power is 4π × 2 W, with no radius and no soft falloff.
- **The camera** is at (0, 1.4, -7.5) and looks at (0, 1.2, 0), with a lens of 35 mm on a sensor 36 mm wide, a `vertical_fov` of 0.5632 radians.
- **The volume** is the room's: a black `Environment` with no ambient light, `Manual` exposure of 2, and AgX.

`just reference fumes High` at 1280 × 720 on an RTX 5090, the mean of 8 screenshots, by the regions of `refdiff`'s 8 × 4 grid:

| | Mean | Puff (row 2, columns 2 to 4) | Cloud (row 2, columns 6 and 7, and row 3, column 6) | Floor (row 4) |
|---|--:|--:|--:|--:|
| Against Cycles, 64 volume bounces | -0.12 stops | -1.68 to -1.88 | -1.34, -1.51 and -1.61 | -0.03 to +0.21 |
| Against Cycles, no volume bounces, its cloud moved by the cook's half voxel | +0.17 stops | +0.17 to +0.20 | +0.03, -0.07 and +0.22 | +0.13 to +0.21 |

Against Cycles with no volume bounces, which scatters the light once in the volumes as the march does, every region is within 0.26 stops, and the pixels' p90 is 0.30 stops. So the units of the density, the extinction and the lights agree, and the volumes' 1.3 to 1.9 stops against the full render are the light that scatters more than once, which the march leaves out ([#728](https://github.com/aszecsei/cinnabar/issues/728)). That control moves Cycles' cloud by half a voxel along each of Blender's axes, -2.3 cm, as the cook moves it (see [Content: OpenVDB](../content/kinds/fumes.md#openvdb)): without the move, the faint top of the cloud, at a luminance of 0.0006, is 0.61 stops darker, and the rest the same. The volumes' shapes and the shadows that they cast are in the same places in both images. The control's images are not kept: the `.blend` with `scene.cycles.volume_bounces = 0`, and the cloud moved, renders them.

## Comparing

With the editor open on the scene (`just edit reference_room`), `just reference` compares the Game view with the reference:

```
just reference                                    # room, at Ultra
just reference room High 20 8 --probe 900,360     # a name, a preset, seconds to settle, screenshots, then refdiff's flags
```

- **The view.** It sets the Game view to the reference's 1280 × 720, at the preset, with the lit view, no exposure offset, `noToneMapping`, `noBloom` and `noPostEffects`, and the sun where the scene has it (`sunYaw` of 0), and waits for the light to settle. Then it takes the screenshots into `build/captures/reference/<name>`, and `refdiff` compares their mean, so the noise between frames does not count as error.
- **Linear light.** The reference is a 16-bit PNG of Blender's Standard view: sRGB-encoded scene-linear light, times its exposure of 2. Without tone mapping, the engine's output rolls off as `h / (1 + h)` before it encodes sRGB (see [Post-processing](post-processing.md#post-processing)), so `refdiff` undoes that with `c / (1 - c)` and divides by the scene's exposure of 2. Both are then radiance in the same units, and neither tone curve enters the comparison.
- **The report.** It gives each image's mean radiance and their difference in stops, by channel and in luminance, and the median, 90th and 99th percentiles of each pixel's difference in stops. A pixel darker than 10⁻⁴ in both images has no ratio. Then it gives the difference over a grid of 8 × 4 regions, top row first, with each region's reference luminance and then its capture's under it, and each `--probe` pixel's radiance in both.
- **The images.** `<preset>.ratio.png` is each pixel's difference: blue where the engine is darker, red where it is brighter and black where they agree, full at 2 stops, and grey where a pixel has no ratio. `<preset>.side.png` is the reference and the engine side by side, at one exposure and one curve.

The comparison needs a GPU and an editor, so `just test` does not run it. `refdiff`'s own tests check its decoding and its report.

## Measuring a change

A change to the global illumination is worth its cost when it brings the image nearer the reference, or keeps it as near with less noise or lag. Each setting needs runs of its own, each in an editor opened fresh, since runs of one setting differ too. The first run after its shaders are cooked again read up to 0.7% brighter in the dark half than the runs after it, so a run after a change is left out. The screenshots are 8 bits, and the room's dark half is near code 14, where a code is 7%, so a difference of under 1% between two settings is clearer with `REFERENCE_STOPS=3 just reference`, which takes the screenshots 3 stops brighter and tells `refdiff`, as the noise of each setting rounds its codes differently.

- **Accuracy:** `refdiff` of the mean of many screenshots, its mean and its pixels' and regions' stops.
- **Noise:** `refdiff` of single screenshots, whose stops grow with the noise, and [`flickerstat`](../editor/capture.md#flicker) over the screenshots of the lit view and of the `Gi_Diffuse` and `Gi_Specular` debug views. `Gi_Specular` is the world probes' radiance along each pixel's reflection, so it shows their noise, which the screen's own light can hide.
- **Lag:** `editorctl viewport --viewport 4 --set sunYaw=0.15` turns the sun, and its patch moves. The mean difference of the screenshots that follow from the view where it settles shows how fast the light follows.

The world probes' guided rays (#675) were measured so, against the room's first reference, rendered with Filter Glossy on (see [Making a reference](#making-a-reference)), two runs of each, at Ultra. With the guide, the mean luminance was 0.17 and 0.18 stops brighter than Cycles, against 0.19 in both runs without it. The dark half of the room was 0.77 to 1.09 stops brighter, against 0.88 to 1.11. The world probes' `Gi_Specular` view, which was the same in every screenshot without the guide (a median spread of 0 codes), flickered with it (0.23 and 0.29 codes, and a p99 step of 6.0 against 4.6 and 5.2). The lit view 1.65 s after a turn of the sun was 1.44 codes from where it settled, against 1.49. The change was not merged.

ReSTIR GI's brightness with and without the ray guide (#674) was measured so, with the mean of the dark half's regions, and without the spatial pass, the resolve's clamp or the filter, one at a time, to find which pass moved it (see [Ray guiding](global-illumination.md#ray-guiding)).

## Making a reference

`reference/room/render_reference.py` renders a reference from its `.blend` with Blender in the background, and exports the mesh:

```
blender --background --factory-startup reference.blend --python render_reference.py -- <out_dir> [samples] [object] [name]
```

It changes the scene in memory only, and does not save the `.blend`.

- **The camera** becomes a perspective camera of the same lens and sensor, with no depth of field.
- **The render** is 1280 × 720, 4096 samples without adaptive sampling, OpenImageDenoise, and on the GPU where Cycles has one. Cycles' clamps are off: they cut the indirect light's fireflies, which is a bias the engine does not have. So is Filter Glossy (`blur_glossy`), which raises the roughness of a glossy surface that a ray reaches after a diffuse bounce. With it at its default of 1, the metal scene's copper lit the wall the same at roughness 0.1 as at 0.5, nearly as a diffuse floor would. The room's reference was first rendered with Filter Glossy at 1, and again without it for [#701](https://github.com/aszecsei/cinnabar/issues/701): its mean is 0.065 stops brighter, most of it in the dark west half (see [What the room shows](#what-the-room-shows)).
- **The images** are `reference.png`, 16-bit RGB in the Standard view at an exposure of one stop, which `refdiff` reads, and `reference_agx.png`, 8-bit in AgX at no exposure, to look at.
- **The mesh** is `reference_room.gltf` and its `.bin`, the room's object (`Cube.001`) alone, with +Y up. The room's copy in `models/` then had its mesh and materials renamed `Room`, `Wall` and `Blue` by hand, which name its slots.
- **The arguments** after the output folder are the samples, 4096 by default, the object to export, `Cube.001` by default, and the glTF's name, `reference_room` by default. The metal scene's are `4096 Metal_Scene reference_metal`.
- **`--factory-startup`** keeps Blender's add-ons out, which can fail to load in the background. The `build_reference.py` scripts stop without it, since their scenes start from the factory's. They empty that scene themselves and never call `read_factory_settings`, which deletes the Python packages of the extensions in a user's own profile.

The fumes scene's `build_reference.py` writes its volumes and the `.blend`, and `room/render_reference.py` renders it with `Floor` as its object, whose glTF the scene does not use: it places the engine's 1 m box (`meshes/reference_fumes_floor.mesh`).

A new reference is a folder of its own with these files, a model, materials and a scene made as the room's are, and `just reference <name>`.

## What the room shows

On an RTX 5090, with `just reference room` and 8 screenshots after 20 s (25 s for High's column), the technique set in the Game view, two runs each, after [#701](https://github.com/aszecsei/cinnabar/issues/701) and [#743](https://github.com/aszecsei/cinnabar/issues/743), and against the reference rendered without Filter Glossy:

| | Ultra (ReSTIR GI) | High (split cascades) |
|---|---|---|
| Mean luminance | +0.13 to +0.14 stops | +0.18 stops |
| Pixels' \|stops\|, p50 / p90 / p99 | 0.38–0.40 / 0.89–0.97 / 1.04–1.09 | 0.50 / 0.97–0.98 / 1.28–1.29 |
| The dark west half (2nd and 3rd columns) | +0.67 to +0.95 | +0.82 to +0.95 |
| The sunlit patch (centre right) | −0.03 to +0.06 | −0.02 to +0.09 |
| The east wall's sunlit corner (pixel 1155,360, red) | 0.197 against 0.160 | 0.197 against 0.160 |

The same screenshots against the first reference, rendered with Filter Glossy on, read +0.19 to +0.22 stops in their mean and +0.77 to +1.09 in the dark west half. At first, before #701 and against that reference, the means were +0.18 stops at Ultra and +0.15 at High, and the dark west half +0.7 to +1.0. Before #743, High's mean was +0.14 to +0.15 and its dark west half +0.62 to +0.94: the split cascades' diffuse light now takes the occlusion within a cell, not within the radius, so less of its excess is hidden (see [The contacts](#the-contacts)).

- **The indirect light is too bright.** Every surface that takes only bounced light is 0.6 to 0.95 stops brighter than Cycles, with both techniques, so the cause is likely what they share: the world probes, the hits' light, or the bounces past the first. Filter Glossy made the reference's dark half about 0.15 stops darker than it is, which is part of what was measured before.
- **The direct light is right.** The sunlit blue patch is within a tenth of a stop. The east wall's sunlit corner is 0.3 stops brighter, which is the material model, not the global illumination: Cycles' Principled BSDF takes the diffuse's share from what the specular reflects, which at the camera's grazing angle there is most of it, and the engine's diffuse does not.
- **The corner is missing light.** Next to the east wall, the blue wall is darker than in Cycles (blue in the ratio map): the light that bounces between the sunlit corner and the end wall, a few centimeters apart, is lost.

## The contacts

[#743](https://github.com/aszecsei/cinnabar/issues/743) measured how dark the contacts are against Cycles: the places where two surfaces meet. The results choose how far the [ambient occlusion](ambient-occlusion.md#what-the-rays-trace) counts the occluders that the global illumination's rays already trace. The runs were on an RTX 5090, with the view of `just reference` at three stops up and 8 screenshots after 25 s. Each run was at High and Ultra, with the split cascades and with ReSTIR GI set in the Game view. There were two runs of each, each in a fresh editor.

- **The contacts** are rectangles of pixels that `refdiff --region` measures. Each is beside an open patch of the same surface, about 1 m from the contact:
  - the room's west corner: the end wall's columns 148 to 168 next to the west wall, all rows, against columns 290 to 480;
  - the end wall's side of the room's east corner: columns 1112 to 1131 in the shaded rows 0 to 60 and 660 to 720, against columns 980 to 1000;
  - the east wall's side of the same corner: columns 1133 to 1140, against 1166 to 1185;
  - the metal scene's wall where it meets the copper floor, from the far camera: rows 306 to 336 of columns 660 to 1000, against rows 150 to 190.
- **The error** is the contact's contrast minus Cycles' contrast. The contrast is the contact's stops against its open patch. It cancels the error of the whole surface, such as the room's indirect light, which is 0.6 to 0.95 stops too bright (see [What the room shows](#what-the-room-shows)). Cycles' contrasts are +0.05 at the west corner, −1.14 on the east corner's end wall, −0.75 on its east wall and −1.45 at the metal wall's foot.
- **The reaches** were swapped into `ao_common.hlsli` while the editor ran:
  - the radius, which counts every occluder, as before;
  - the split cascades' cell (see [What the rays trace](ambient-occlusion.md#what-the-rays-trace)), about 0.9 m at High and 0.7 m at Ultra in the room, and about 0.35 m and 0.27 m at the metal wall;
  - 2 pixels, where the rays start;
  - none: the diffuse light without ambient occlusion.

  Each reach gave the same errors in both runs, within 0.03 stops. In the room, with the radius, the errors are within 0.03 of those of the build before the change.

The error in stops, at High and then at Ultra. Each east corner's two bands of rows are averaged here; they differ by 0.07 at most.

| Reach | West corner | East corner, end wall | East corner, east wall | Metal wall's foot | Mean \|error\| |
|---|---|---|---|---|---|
| ReSTIR GI: the radius | −1.24, −1.25 | −0.06, −0.09 | −0.43, −0.42 | −0.08, −0.10 | 0.388 |
| ReSTIR GI: 2 pixels | −0.27, −0.23 | +0.62, +0.60 | +0.21, +0.24 | +0.39, +0.38 | 0.386 |
| ReSTIR GI: none | −0.27, −0.24 | +0.62, +0.61 | +0.21, +0.24 | +0.39, +0.39 | 0.387 |
| Split cascades: the radius | −0.94, −0.95 | +0.35, −0.08 | −0.53, −0.42 | −0.43, −0.53 | 0.467 |
| Split cascades: the cell | −0.44, −0.27 | +0.69, +0.41 | −0.17, +0.06 | +0.01, −0.06 | 0.286 |
| Split cascades: 2 pixels | −0.07, −0.00 | +0.99, +0.63 | +0.20, +0.32 | +0.08, −0.01 | 0.370 |
| Split cascades: none | −0.07, +0.00 | +0.99, +0.63 | +0.20, +0.32 | +0.06, −0.03 | 0.368 |

The mean is over every contact, both presets and both runs. Each band of rows of the east corner counts as a contact of its own.

- **The rule** was set before the runs. Each technique takes the reach with the smallest mean |error|. It keeps the radius when the radius is within 0.05 stops of the smallest.
- **The split cascades take the cell.** Its mean is 0.286, against 0.467 for the radius and 0.370 for 2 pixels. The cell is the best in both scenes, at both presets and in both runs. The cascades' light is a cell's, so their light has no contacts finer than a cell. The occlusion within the cell puts those contacts back.
- **ReSTIR GI keeps the radius.** Its mean is 0.388, against 0.386 for 2 pixels: a tie. The two reaches fail at different contacts:
  - With the radius, the west corner is 1.24 stops too dark and the east wall's side 0.43 too dark. Both errors come from the occlusion: without it, they are −0.25 and +0.22.
  - With 2 pixels, the east corner's end wall is 0.61 stops too bright and the metal wall's foot 0.39 too bright. Both errors are the global illumination's own: they are the same with no occlusion.
  - In absolute stops, the radius is nearer to Cycles at the room's contacts, because the room's indirect light is too bright: −0.37, +0.65 and +0.73, against +0.66, +1.39 and +1.40 for 2 pixels. 2 pixels is nearer at the foot: +0.14, against −0.34.
- **The copper floor** in front of the foot has no diffuse light, so the reach does not apply to it. ReSTIR GI's error there is +0.48 to +0.51 with every reach. The split cascades' error moves with the wall's reach, from −0.53 with the radius to −0.32 with the cell. This is likely because their rays take the wall's light from the screen, where the occlusion darkened it (see [The screen's light on glossy hits](global-illumination.md#the-screens-light-on-glossy-hits)).

ReSTIR GI's contacts in the room are within 0.1 stops of Cycles' contrast only on the east corner's end wall, at −0.06 and −0.09. Elsewhere:

- **The west corner** is as bright as the open wall in Cycles. The occlusion counts the west wall as an occluder, so it darkens the corner by about a stop within 1 m. ReSTIR GI's rays find the light from that wall: without the occlusion, the corner is 0.25 stops too dark, and only within 15 cm of the wall. The split cascades are within 0.07 there, so the 0.25 stops are ReSTIR GI's own. Their likely cause is the spatial pass's plain weights, which make the light a little dark at the edges of surfaces (see [ReSTIR GI](global-illumination.md#restir-gi)).
- **The east wall's side of the east corner** is 0.43 stops too dark with the occlusion, and 0.22 too bright without it.
- **The east corner's end wall** is within 0.1 because the occlusion makes up for an error of the global illumination. Without the occlusion, the corner is 0.61 stops too bright with ReSTIR GI, and 0.63 to 0.99 with the split cascades. In the top rows, Cycles' end wall darkens by 1.5 stops toward the corner, and ReSTIR GI's by 0.8 stops without the occlusion. The east wall beside the corner is 1.2 stops brighter than in Cycles there, which is more than the room's 0.6 to 0.95. Its light likely fills the corner.
