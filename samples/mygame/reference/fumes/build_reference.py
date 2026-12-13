"""Builds the fumes reference scene's reference.blend (see docs/rendering/reference-scenes.md#the-fumes-scene): the
sample's puff and frame 90 of the smoke grenade on a grey floor, under a sun and a point light and a black sky. It
prints the camera, the sun and the point light as the engine's scene gives them.

usage: blender --background --factory-startup --python build_reference.py -- <out.blend> <puff.grid>

The cloud is the export itself, samples/mygame/content/fumes/smoke_grenade/smoke_grenade_0090.vdb, which Blender reads
with its own axes, so a turn or a mirror of the cooker's axes would show against the engine's image. The puff has no
file: puff.grid is its frame as the cooker makes it, which `cook fume-grid` writes (see tools/cook/fumes.odin), and
this script writes it as puff.vdb beside the .blend, so Cycles renders the cooker's noise.
"""
import math
import os
import struct
import sys

import bpy
import numpy as np
import openvdb
from mathutils import Vector

argv = sys.argv[sys.argv.index("--") + 1:]
out = os.path.abspath(argv[0])
puff_grid = os.path.abspath(argv[1])
out_dir = os.path.dirname(out)

# The factory's scene without what is in it, as bpy.ops.wm.read_factory_settings(use_empty=True) leaves it. The script
# never calls that: on a user's own profile, it deletes the Python packages of the extensions installed there.
assert bpy.app.factory_startup, "run Blender with --factory-startup, or the scene has your own startup file's settings"
kept = (bpy.types.Scene, bpy.types.Screen, bpy.types.WindowManager, bpy.types.WorkSpace)
bpy.data.batch_remove([i for i in bpy.data.all_ids if not isinstance(i, kept)])
scene = bpy.context.scene
scene.render.engine = "CYCLES"
# A path through smoke scatters many times. The engine's march takes one: the difference is what the scene shows.
scene.cycles.volume_bounces = 64
scene.cycles.max_bounces = 64
scene.cycles.transparent_max_bounces = 64
# Steps of a quarter voxel at the smallest.
scene.cycles.volume_step_rate = 0.25

MAGIC = b"CNFUMEGRID1\x00"


# The engine's scene has Blender's (x, y, z) at (-x, z, -y). A camera and a light at rest look along +z.
def to_scene(v):
    return Vector((-v.x, v.z, -v.y))


def from_scene(v):
    return Vector((-v[0], -v[2], v[1]))


def raw(v):
    return [round(c * 2 ** 24) for c in v]


def read_grid(path):
    with open(path, "rb") as f:
        data = f.read()
    assert data[: len(MAGIC)] == MAGIC, path
    origin = struct.unpack_from("<3i", data, len(MAGIC))
    size = struct.unpack_from("<3i", data, len(MAGIC) + 12)
    (voxel,) = struct.unpack_from("<f", data, len(MAGIC) + 24)
    samples = np.frombuffer(data, dtype="<f4", offset=len(MAGIC) + 28, count=size[0] * size[1] * size[2])
    # x fastest: [z][y][x] on the engine's axes.
    return origin, size, voxel, samples.reshape(size[2], size[1], size[0])


def write_vdb(grid_path, vdb_path):
    """The fume's lattice point m, at m × voxel on the engine's axes, is Blender's index (-m.x, -m.z, m.y)."""
    origin, size, voxel, a = read_grid(grid_path)
    # [z][y][x] to [x][z][y], then x and z run the other way.
    b = np.ascontiguousarray(a.transpose(2, 0, 1)[::-1, ::-1, :], dtype=np.float32)
    ijk = (-(origin[0] + size[0] - 1), -(origin[2] + size[2] - 1), origin[1])
    g = openvdb.FloatGrid()
    g.copyFromArray(b, ijk=ijk, tolerance=0)
    g.transform = openvdb.createLinearTransform(voxelSize=voxel)
    g.name = "density"
    g.gridClass = openvdb.GridClass.FOG_VOLUME
    openvdb.write(vdb_path, grids=[g])
    return voxel


def volume_material(name, extinction, albedo, anisotropy):
    """σs = albedo × extinction × density and σa = (1 - albedo) × extinction × density, as the march's."""
    m = bpy.data.materials.new(name)
    m.use_nodes = True
    nodes, links = m.node_tree.nodes, m.node_tree.links
    nodes.clear()
    output = nodes.new("ShaderNodeOutputMaterial")
    density = nodes.new("ShaderNodeAttribute")
    density.attribute_name = "density"
    scale = nodes.new("ShaderNodeMath")
    scale.operation = "MULTIPLY"
    scale.inputs[1].default_value = extinction
    links.new(density.outputs["Fac"], scale.inputs[0])
    scatter = nodes.new("ShaderNodeVolumeScatter")
    scatter.inputs["Color"].default_value = (albedo, albedo, albedo, 1)
    scatter.inputs["Anisotropy"].default_value = anisotropy
    absorb = nodes.new("ShaderNodeVolumeAbsorption")
    absorb.inputs["Color"].default_value = (albedo, albedo, albedo, 1)
    links.new(scale.outputs[0], scatter.inputs["Density"])
    links.new(scale.outputs[0], absorb.inputs["Density"])
    add = nodes.new("ShaderNodeAddShader")
    links.new(scatter.outputs[0], add.inputs[0])
    links.new(absorb.outputs[0], add.inputs[1])
    links.new(add.outputs[0], output.inputs["Volume"])
    return m


def volume(name, vdb_path, location, material):
    v = bpy.data.volumes.new(name)
    v.filepath = bpy.path.relpath(vdb_path, start=out_dir)
    o = bpy.data.objects.new(name, v)
    scene.collection.objects.link(o)
    o.location = location
    v.materials.append(material)
    return o


# The fumes, at their entities' positions in the engine's scene. The puff's settings are puff.fume's, and the cloud's
# the defaults of reference_cloud.fume.
PUFF_AT = (-1.8, 1.6, 0.5)
CLOUD_AT = (1.6, 0.0, 0.0)
puff_vdb = os.path.join(out_dir, "puff.vdb")
cloud_vdb = os.path.normpath(os.path.join(out_dir, "..", "..", "content", "fumes", "smoke_grenade", "smoke_grenade_0090.vdb"))
write_vdb(puff_grid, puff_vdb)
volume("Puff", puff_vdb, from_scene(PUFF_AT), volume_material("Puff", 8.0, 0.85, 0.3))
volume("Cloud", cloud_vdb, from_scene(CLOUD_AT), volume_material("Cloud", 8.0, 0.8, 0.2))

# The floor: 8 m square and 10 cm thick, its top at z = 0, as the engine's reference_metal_wall, a 0.8 grey of roughness
# 0.5. The scene places a 1 m box scaled to it.
floor_mat = bpy.data.materials.new("Floor")
floor_mat.use_nodes = True
bsdf = floor_mat.node_tree.nodes["Principled BSDF"]
bsdf.inputs["Base Color"].default_value = (0.8, 0.8, 0.8, 1)
bsdf.inputs["Roughness"].default_value = 0.5
bsdf.inputs["Metallic"].default_value = 0.0
bpy.ops.mesh.primitive_cube_add(size=1, location=(0, 0, -0.05))
floor = bpy.context.active_object
floor.name = "Floor"
floor.scale = (8, 8, 0.1)
floor.data.materials.append(floor_mat)

# A black sky with no light.
world = bpy.data.worlds.new("World")
world.use_nodes = True
world.node_tree.nodes["Background"].inputs["Color"].default_value = (0, 0, 0, 1)
world.node_tree.nodes["Background"].inputs["Strength"].default_value = 0
scene.world = world

# The sun travels down, away from the camera and to its right, so each volume's shadow falls on the floor behind it.
travel = from_scene(Vector((0.5, -0.7, 0.5))).normalized()
sun_data = bpy.data.lights.new("Sun", "SUN")
sun_data.energy = 1.0
sun_data.angle = math.radians(0.526)
sun = bpy.data.objects.new("Sun", sun_data)
scene.collection.objects.link(sun)
sun.rotation_mode = "QUATERNION"
sun.rotation_quaternion = travel.to_track_quat("-Z", "Y")

# The point light, between the camera and the puff. A Point_Light's intensity is W/sr, and Blender's power is the light
# over the whole sphere, so the power is 4π times the intensity. It has no radius, as the engine's has none.
POINT_AT = (-0.6, 1.2, -1.2)
POINT_INTENSITY = 2.0
point_data = bpy.data.lights.new("Point", "POINT")
point_data.energy = 4 * math.pi * POINT_INTENSITY
point_data.shadow_soft_size = 0
if hasattr(point_data, "use_soft_falloff"):
    point_data.use_soft_falloff = False
point = bpy.data.objects.new("Point", point_data)
scene.collection.objects.link(point)
point.location = from_scene(POINT_AT)

# The camera stands back and looks level at the two volumes.
eye = from_scene(Vector((0, 1.4, -7.5)))
target = from_scene(Vector((0, 1.2, 0)))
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

bpy.ops.wm.save_as_mainfile(filepath=out, relative_remap=True)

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
print("CAMERA position", raw(to_scene(eye)), "rotation", [round(c, 7) for c in cam_q], "vertical_fov", round(vfov, 7))
print("SUN travel", [round(c, 6) for c in d], "rotation", [round(c, 7) for c in sun_q])
print("POINT position", raw(POINT_AT), "intensity", POINT_INTENSITY)
print("PUFF position", raw(PUFF_AT), "CLOUD position", raw(CLOUD_AT))
print("SAVED", out)
