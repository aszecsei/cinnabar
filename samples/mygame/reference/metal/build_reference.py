"""Builds the metal reference scene's reference.blend (see docs/rendering/reference-scenes.md#the-metal-scene): a rough
metal floor in the sun, a grey wall beside it in its own shade, a rough metal cube on the floor and a mirror that shows
the cube from in front of the wall, under a black sky. It prints the camera and the sun as the engine's scene gives them.

usage: blender --background --factory-startup --python build_reference.py -- <out.blend> [far]

With far, the camera stands back and above, so the sunlit floor is on the screen below the wall, as the metal_far
reference has it.
"""
import math
import os
import sys

import bpy
from mathutils import Matrix, Vector

argv = sys.argv[sys.argv.index("--") + 1:]
out = os.path.abspath(argv[0])
far = len(argv) > 1 and argv[1] == "far"

# The factory's scene without what is in it, as bpy.ops.wm.read_factory_settings(use_empty=True) leaves it. The script
# never calls that: on a user's own profile, it deletes the Python packages of the extensions installed there.
assert bpy.app.factory_startup, "run Blender with --factory-startup, or the scene has your own startup file's settings"
kept = (bpy.types.Scene, bpy.types.Screen, bpy.types.WindowManager, bpy.types.WorkSpace)
bpy.data.batch_remove([i for i in bpy.data.all_ids if not isinstance(i, kept)])
scene = bpy.context.scene
scene.render.engine = "CYCLES"


def material(name, color, roughness, metallic):
    m = bpy.data.materials.new(name)
    m.use_nodes = True
    bsdf = m.node_tree.nodes["Principled BSDF"]
    bsdf.inputs["Base Color"].default_value = (*color, 1)
    bsdf.inputs["Roughness"].default_value = roughness
    bsdf.inputs["Metallic"].default_value = metallic
    return m


# The slots in this order: the engine's materials.0, .1 and .2.
WALL = material("Wall", (0.8, 0.8, 0.8), 0.5, 0.0)
METAL = material("Metal", (0.955, 0.638, 0.538), 0.5, 1.0)
MIRROR = material("Mirror", (0.95, 0.95, 0.95), 0.05, 1.0)


def box(name, lo, hi, mat):
    lo, hi = Vector(lo), Vector(hi)
    bpy.ops.mesh.primitive_cube_add(size=1, location=(lo + hi) / 2)
    o = bpy.context.active_object
    o.name = name
    o.scale = hi - lo
    o.data.materials.append(mat)
    return o


# Blender's +z is up. The floor's top is at z = 0, the wall's front at y = 3, facing -y.
parts = [
    box("Wall", (-3, 3, -0.1), (3, 3.2, 3), WALL),
    box("Floor", (-3, -3, -0.1), (3, 3, 0), METAL),
    box("Cube", (-1.6, -0.4, 0), (-0.8, 0.4, 0.8), METAL),
    box("Mirror", (-2.8, 2.7, 0), (0, 2.75, 1.6), MIRROR),
]
# The boxes' transforms go into their vertices, so the joined mesh's own transform is the identity, which the exporter
# and the cooker leave as it is.
for o in parts:
    o.select_set(True)
bpy.ops.object.transform_apply(location=True, rotation=True, scale=True)
bpy.context.view_layer.objects.active = parts[0]
bpy.ops.object.join()
joined = bpy.context.active_object
assert joined.matrix_world == Matrix.Identity(4), joined.matrix_world
joined.name = "Metal_Scene"
joined.data.name = "Metal_Scene"
# The join keeps the active object's slots first, then each other's: Wall, Metal, Mirror.
assert [m.name for m in joined.data.materials] == ["Wall", "Metal", "Mirror"], [m.name for m in joined.data.materials]

# A black sky with no light.
world = bpy.data.worlds.new("World")
world.use_nodes = True
world.node_tree.nodes["Background"].inputs["Color"].default_value = (0, 0, 0, 1)
world.node_tree.nodes["Background"].inputs["Strength"].default_value = 0
scene.world = world

# The sun travels down and toward +x and -y, so the wall's front and the cube's +x and -y sides are in shade, and the
# mirror shows the cube's sunlit +y side beside its shaded +x side.
travel = Vector((0.4, -0.5, -0.77)).normalized()
sun_data = bpy.data.lights.new("Sun", "SUN")
sun_data.energy = 1.0
sun_data.angle = math.radians(0.526)
sun = bpy.data.objects.new("Sun", sun_data)
scene.collection.objects.link(sun)
sun.rotation_mode = "QUATERNION"
sun.rotation_quaternion = travel.to_track_quat("-Z", "Y")

# The camera looks level at the wall and the mirror, which shows the cube. The floor and the cube are below the frame, so
# the GI's rays from the wall take the floor's light from the hits' own light, not from the screen's (see
# docs/rendering/global-illumination.md#world-probes). The far camera looks down at the wall from behind the floor, so
# the sunlit copper is on the screen and those rays find it in last frame's lit scene.
eye = Vector((0.4, -5, 3.5)) if far else Vector((0.4, -1.7, 1.6))
target = Vector((0.4, 2, 0.3)) if far else Vector((0.4, 3, 1.6))
cam_data = bpy.data.cameras.new("Camera")
cam_data.lens = 35
cam_data.sensor_width = 36
cam_data.sensor_fit = "HORIZONTAL"
cam = bpy.data.objects.new("Camera", cam_data)
scene.collection.objects.link(cam)
cam.location = eye
cam.rotation_mode = "QUATERNION"
cam.rotation_quaternion = (target - eye).to_track_quat("-Z", "Y")
scene.camera = cam
scene.render.resolution_x, scene.render.resolution_y = 1280, 720

bpy.ops.wm.save_as_mainfile(filepath=out)


# The engine's scene has Blender's (x, y, z) at (-x, z, -y). A camera and a light at rest look along +z.
def to_scene(v):
    return Vector((-v.x, v.z, -v.y))


def raw(v):
    return [round(c * 2 ** 24) for c in v]


forward = to_scene(target - eye).normalized()
yaw = math.atan2(forward.x, forward.z)
pitch = math.asin(-forward.y)
# yaw about +y, then pitch about the local +x, which takes +z down for a positive pitch.
cy, sy, cp, sp = math.cos(yaw / 2), math.sin(yaw / 2), math.cos(pitch / 2), math.sin(pitch / 2)
cam_q = (cy * sp, sy * cp, -sy * sp, cy * cp)
half_h = math.atan(18 / cam_data.lens)
vfov = 2 * math.atan(math.tan(half_h) * 720 / 1280)
d = to_scene(travel)
axis = Vector((0, 0, 1)).cross(d)
angle = math.acos(max(-1, min(1, d.z)))
axis = axis.normalized() * math.sin(angle / 2)
sun_q = (axis.x, axis.y, axis.z, math.cos(angle / 2))
print("CAMERA position", raw(to_scene(eye)), "rotation", [round(c, 7) for c in cam_q], "vertical_fov", round(vfov, 7),
      "yaw", round(yaw, 6), "pitch", round(pitch, 6))
print("SUN travel", [round(c, 6) for c in d], "rotation", [round(c, 7) for c in sun_q])
print("SAVED", out)
