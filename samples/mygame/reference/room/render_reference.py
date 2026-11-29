"""Renders a reference scene's image for tools/refdiff and exports its mesh (see docs/rendering/reference-scenes.md#making-a-reference).
It changes the scene in memory only, and writes nothing but its outputs.

usage: blender --background reference.blend --python render_reference.py -- <out_dir> [samples] [object] [name]

object is the mesh to export, Cube.001 by default (the room's), and name its glTF's, reference_room by default.
"""
import os
import sys

import bpy

argv = sys.argv[sys.argv.index("--") + 1:]
out = os.path.abspath(argv[0])
samples = int(argv[1]) if len(argv) > 1 else 4096
object_name = argv[2] if len(argv) > 2 else "Cube.001"
gltf_name = argv[3] if len(argv) > 3 else "reference_room"
os.makedirs(out, exist_ok=True)
scene = bpy.context.scene

# GPU if there is one.
try:
    prefs = bpy.context.preferences.addons["cycles"].preferences
    for kind in ("OPTIX", "CUDA", "HIP", "ONEAPI", "METAL"):
        try:
            prefs.compute_device_type = kind
        except TypeError:
            continue
        prefs.get_devices()
        if any(d.type == kind for d in prefs.devices):
            for d in prefs.devices:
                d.use = d.type == kind
            scene.cycles.device = "GPU"
            print("DEVICE", kind)
            break
except Exception as e:
    print("DEVICE CPU", e)

# A plain perspective camera of the same lens and sensor, without depth of field.
cam = scene.camera.data
cam.type = "PERSP"
cam.dof.use_dof = False

# 1280 x 720, so the horizontal field of view is the same as at 1920 x 1080.
scene.render.resolution_x, scene.render.resolution_y, scene.render.resolution_percentage = 1280, 720, 100
c = scene.cycles
c.samples = samples
c.use_adaptive_sampling = False
c.sample_clamp_indirect = 0
c.sample_clamp_direct = 0
# Filter Glossy blurs a glossy surface that a ray reaches after a diffuse bounce, which makes a metal's light on the
# surfaces around it nearly diffuse whatever its roughness. The engine has no such blur.
c.blur_glossy = 0
c.use_denoising = True

# The comparison image: no tone curve, one stop of exposure, 16-bit sRGB-encoded, so it decodes to scene-linear * 2.
scene.view_settings.view_transform = "Standard"
scene.view_settings.look = "None"
scene.view_settings.exposure = 1.0
scene.view_settings.gamma = 1.0
scene.render.image_settings.file_format = "PNG"
scene.render.image_settings.color_mode = "RGB"
scene.render.image_settings.color_depth = "16"
scene.render.filepath = os.path.join(out, "reference.png")
bpy.ops.render.render(write_still=True)

# The look that the original had, AgX at no exposure, 8-bit, to view.
scene.view_settings.view_transform = "AgX"
scene.view_settings.exposure = 0.0
scene.render.image_settings.color_depth = "8"
img = bpy.data.images["Render Result"]
img.save_render(os.path.join(out, "reference_agx.png"), scene=scene)

# The scene's mesh alone, glTF with +Y up.
bpy.ops.object.select_all(action="DESELECT")
mesh = bpy.data.objects[object_name]
mesh.select_set(True)
bpy.context.view_layer.objects.active = mesh
bpy.ops.export_scene.gltf(filepath=os.path.join(out, gltf_name + ".gltf"), export_format="GLTF_SEPARATE",
                          use_selection=True, export_yup=True, export_apply=True, export_materials="EXPORT",
                          export_cameras=False, export_lights=False)
print("DONE", out)
