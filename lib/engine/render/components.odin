package render

import "core:math"

import format "cinnabar:engine/asset/format"
import "cinnabar:engine/ecs"

// The render components' stable IDs (see docs/world/README.md). Engine components take IDs below 1000.
CAMERA_ID :: ecs.Component_Id(32)
MESH_RENDERER_ID :: ecs.Component_Id(33)
DIRECTIONAL_LIGHT_ID :: ecs.Component_Id(34)
POINT_LIGHT_ID :: ecs.Component_Id(35)
SPOT_LIGHT_ID :: ecs.Component_Id(36)
VIEW_MODEL_ID :: ecs.Component_Id(37)
FOG_ID :: ecs.Component_Id(38)
QUAD_LIGHT_ID :: ecs.Component_Id(39)
DISK_LIGHT_ID :: ecs.Component_Id(40)
LINE_LIGHT_ID :: ecs.Component_Id(41)
// 42 is the Volume, and 43 to 50 the settings components (see settings.odin), with 55 and 58.
SURFACE_RENDERER_ID :: ecs.Component_Id(format.SCENE_SURFACE_RENDERER_ID)
// 52 is the Particle_System (see particles.odin).
INSTANCED_MESH_RENDERER_ID :: ecs.Component_Id(53)
REFLECTION_PROBE_ID :: ecs.Component_Id(54)
// 55 is the Clouds settings component (see settings.odin).
// 56 is the Sprite_Renderer (see sheet_sprites.odin).
TINT_ID :: ecs.Component_Id(57)
// 58 is the Depth_Of_Field settings component (see settings.odin).
FUME_RENDERER_ID :: ecs.Component_Id(59)
LIGHT_OPTIONS_ID :: ecs.Component_Id(60)
DECAL_ID :: ecs.Component_Id(61)
DECAL_RECEIVER_ID :: ecs.Component_Id(62)
// 160 is the Cinematic_Camera (see cinematic_camera.odin).

// The view of a Camera that leaves a field at 0, as a component added in the editor does.
DEFAULT_VERTICAL_FOV :: math.PI / 3
DEFAULT_NEAR :: 0.05
// An orthographic camera's defaults: what it shows from bottom to top, and its far plane, in meters.
DEFAULT_ORTHOGRAPHIC_HEIGHT :: 10
DEFAULT_ORTHOGRAPHIC_FAR :: 1000

// Camera_Projection is which projection a Camera has (see Projection).
Camera_Projection :: enum u8 {
	Perspective,
	Orthographic,
}

// Camera makes its entity a camera: the frame can be drawn from its presented Transform. The game's camera stacks
// choose which camera a view shows (see docs/world/cameras.md). 0 in a field means its default. A Cinematic_Camera
// beside it gives it a lens, which sets vertical_fov in its place.
Camera :: struct {
	// In radians.
	vertical_fov:        f32 `editor:"range=0.1,3"`,
	// In meters. A perspective camera's far plane is at infinity.
	near:                f32 `editor:"range=0.001,10"`,
	// The view model's projection, in radians and meters (see View_Model). 0 means the camera's own.
	view_model_fov:      f32 `editor:"range=0,3"`,
	view_model_near:     f32 `editor:"range=0,10"`,
	// An orthographic camera has no perspective (see docs/rendering/frame.md#orthographic-views): it shows
	// orthographic_height meters from bottom to top at every distance, between near and far.
	projection:          Camera_Projection,
	orthographic_height: f32 `editor:"range=0,10000"`,
	far:                 f32 `editor:"range=0,100000"`,
}

// View_Model marks an entity of the first-person view model: it draws with the camera's view model projection, over
// the world, which never covers it, and it casts no shadows (see docs/rendering/layers-and-output.md#view-model). Its pose is in the
// world, usually as a child of the camera.
View_Model :: struct {}

// Mesh_Renderer draws a mesh asset at its entity's Transform, each of its first submeshes with the material or
// instance in its slot, or the default material without one.
Mesh_Renderer :: struct {
	mesh:         format.Guid `asset:"mesh"`,
	materials:    [MAX_MATERIAL_SLOTS]format.Guid `asset:"material"`,
	cast_shadows: bool,
}

// Tint colors and brightens its entity's Mesh_Renderer at runtime (see docs/rendering/gpu-scene.md#tints): its color
// times its intensity, which may exceed 1 for an emissive brightening, and its alpha scale the vertex colors that a
// material reads through inputs.color. It is a component of its own, so an entity without one pays nothing.
Tint :: struct {
	color:     [3]f32 `editor:"color"`,
	intensity: f32,
	alpha:     f32,
}

DEFAULT_TINT :: Tint {
	color     = {1, 1, 1},
	intensity = 1,
	alpha     = 1,
}

// Instanced_Mesh_Renderer draws a mesh at each pose of an instance set (see docs/rendering/gpu-scene.md#instanced-meshes),
// relative to its entity's Transform, each of its first submeshes with the material or instance in its slot, as a
// Mesh_Renderer does. A USD stage's point instancers are instance sets (see docs/content/kinds/stages.md#point-instancers).
Instanced_Mesh_Renderer :: struct {
	mesh:         format.Guid `asset:"mesh"`,
	materials:    [MAX_MATERIAL_SLOTS]format.Guid `asset:"material"`,
	instances:    format.Guid `asset:"instance_set"`,
	cast_shadows: bool,
}

// Surface_Renderer draws a patch surface (see docs/rendering/surfaces.md#surfaces). It is in lib/engine/asset/format,
// since physics reads it for a Height_Field Collider.
Surface_Renderer :: format.Surface_Renderer

// The lights' defaults for a field left at 0, as a component added in the editor leaves them.
DEFAULT_LIGHT_RANGE :: 10
DEFAULT_SPOT_OUTER :: math.PI / 4
// In meters, for an area light's width, height or length.
DEFAULT_AREA_SIZE :: 1

// Directional_Light lights the world from far away, along its entity's +z, as the sun does. Its light is color times
// intensity, in the same units as the sky's. A color of 0 means white. See docs/rendering/lighting-and-shadows.md#lights-and-clusters.
// angular_diameter is how wide its disk looks, in degrees (the sun's is DEFAULT_SUN_DISC), and 0 is a point (see
// docs/rendering/lighting-and-shadows.md#soft-shadows).
Directional_Light :: struct {
	color:            [3]f32 `editor:"color"`,
	intensity:        f32 `editor:"range=0,100"`,
	cast_shadows:     bool,
	angular_diameter: f32 `editor:"range=0,5"`,
}

// Point_Light lights every direction from its entity's position. Its light falls off with the square of the distance,
// and reaches 0 at its range in meters (0 means DEFAULT_LIGHT_RANGE). source_radius is the radius of its bulb in
// meters, and 0 is a point (see docs/rendering/lighting-and-shadows.md#soft-shadows). It does not change the light's
// shading.
Point_Light :: struct {
	color:         [3]f32 `editor:"color"`,
	intensity:     f32 `editor:"range=0,100"`,
	range:         f32 `editor:"range=0,1000"`,
	cast_shadows:  bool,
	source_radius: f32 `editor:"range=0,2"`,
}

// Spot_Light is a point light in a cone along its entity's +z: full inside inner_angle and none outside outer_angle,
// both half angles in radians (0 means DEFAULT_SPOT_OUTER for the outer angle, and the outer angle for the inner). Its
// source_radius is a point light's.
Spot_Light :: struct {
	color:         [3]f32 `editor:"color"`,
	intensity:     f32 `editor:"range=0,100"`,
	range:         f32 `editor:"range=0,1000"`,
	inner_angle:   f32 `editor:"range=0,1.5"`,
	outer_angle:   f32 `editor:"range=0,1.5"`,
	cast_shadows:  bool,
	source_radius: f32 `editor:"range=0,2"`,
}

// The area lights (see docs/rendering/lighting-and-shadows.md#area-lights) have a size in meters, and their intensity is as a point light's
// would be along their +z: a bigger light spreads the same light over more of its surface. Each reaches 0 at its range
// beyond its size (0 means DEFAULT_LIGHT_RANGE). Its shadows are as soft as its size (see light_size): a traced one's
// rays go toward its shape, and its shadow maps are a point light's from its center.

// Quad_Light is a rectangle of light, width by height along its entity's x and y (0 means DEFAULT_AREA_SIZE), that
// shines along its +z, or both ways when two_sided.
Quad_Light :: struct {
	color:        [3]f32 `editor:"color"`,
	intensity:    f32 `editor:"range=0,100"`,
	width:        f32 `editor:"range=0,100"`,
	height:       f32 `editor:"range=0,100"`,
	range:        f32 `editor:"range=0,1000"`,
	two_sided:    bool,
	cast_shadows: bool,
}

// Disk_Light is a disk of light, width and height across along its entity's x and y, so an ellipse when they differ (0
// means DEFAULT_AREA_SIZE), that shines along its +z, or both ways when two_sided.
Disk_Light :: struct {
	color:        [3]f32 `editor:"color"`,
	intensity:    f32 `editor:"range=0,100"`,
	width:        f32 `editor:"range=0,100"`,
	height:       f32 `editor:"range=0,100"`,
	range:        f32 `editor:"range=0,1000"`,
	two_sided:    bool,
	cast_shadows: bool,
}

// Line_Light is a tube of light along its entity's x, length long (0 means DEFAULT_AREA_SIZE), with round ends. A radius
// of 0 is an ideal line.
Line_Light :: struct {
	color:        [3]f32 `editor:"color"`,
	intensity:    f32 `editor:"range=0,100"`,
	length:       f32 `editor:"range=0,100"`,
	radius:       f32 `editor:"range=0,10"`,
	range:        f32 `editor:"range=0,1000"`,
	cast_shadows: bool,
}

// What a light that a script adds starts as: the editor's template of the same light (see EntityCatalog.cs), in white,
// so entity:add gives a light that shows. A field left at 0 takes its default, as in a light of the editor. Registering
// the light components has no defaults, so a light added from the editor's inspector starts from zeros.
DEFAULT_POINT_LIGHT :: Point_Light {
	color        = {1, 1, 1},
	intensity    = 10,
	cast_shadows = true,
}
DEFAULT_SPOT_LIGHT :: Spot_Light {
	color        = {1, 1, 1},
	intensity    = 25,
	inner_angle  = 0.45,
	outer_angle  = 0.7,
	cast_shadows = true,
}
DEFAULT_QUAD_LIGHT :: Quad_Light {
	color        = {1, 1, 1},
	intensity    = 4,
	cast_shadows = true,
}
DEFAULT_DISK_LIGHT :: Disk_Light {
	color        = {1, 1, 1},
	intensity    = 4,
	cast_shadows = true,
}
DEFAULT_LINE_LIGHT :: Line_Light {
	color        = {1, 1, 1},
	intensity    = 4,
	cast_shadows = true,
}

// Light_Options holds the settings that any light can carry
// (see docs/rendering/lighting-and-shadows.md#lights-and-clusters). It is a component of its own on the light's entity,
// as a Tint is beside a Mesh_Renderer, so a light without one pays nothing and takes DEFAULT_LIGHT_OPTIONS. It applies
// to every light of its entity.
Light_Options :: struct {
	// Whether the light has a shadow view of the fumes that cast (see docs/rendering/fumes.md#shadows).
	fume_shadows: bool,
}

// A light without Light_Options, or with one added in the editor or by a script, has a shadow view of the fumes.
DEFAULT_LIGHT_OPTIONS :: Light_Options {
	fume_shadows = true,
}

// A Reflection_Probe's influence box's half size, in meters, for an extent left at 0.
DEFAULT_PROBE_EXTENT :: 5

// Reflection_Probe_Update is when a reflection probe captures its cubemap again, after its first capture.
Reflection_Probe_Update :: enum u8 {
	// Once, when it first counts, ahead of the other probes.
	On_Load,
	// When its entity moves or a field of it changes.
	On_Change,
	// Over and over, in turn with the other Realtime probes, as the faces that each frame captures allow.
	Realtime,
}

// Reflection_Probe captures the world around its entity's position into a cubemap, prefiltered by roughness, which the
// surfaces inside its influence box reflect (see docs/rendering/lighting-and-shadows.md#reflection-probes). The box is
// extent along the entity's x, y and z each way (0 means DEFAULT_PROBE_EXTENT), scaled by its Transform, and the probe
// fades out over blend_distance meters inside it. With box_projection, a reflection is turned toward where it meets a box
// of projection_extent (0 means extent), so that a room's probe lines up with its walls. Where boxes overlap, the higher
// priority fills first. Its light is times intensity (0 means 1).
Reflection_Probe :: struct {
	extent:            [3]f32,
	blend_distance:    f32 `editor:"range=0,100"`,
	box_projection:    bool,
	projection_extent: [3]f32,
	priority:          i32,
	intensity:         f32 `editor:"range=0,10"`,
	update:            Reflection_Probe_Update,
}

// Decal projects a decal material onto the opaque surfaces inside its box (see
// docs/rendering/decals.md#decals): its base color, normal, roughness, metallic and emission, before the
// light shades them. The box is extent along the entity's x, y and z each way, times its Transform's scale, so a parent's
// scale scales it too, and a decal with 0 on an axis draws nothing. The decal projects along the entity's +z, as a light
// shines, so a surface that faces -z takes it fully, and the image's right is the entity's +x and its top its +y. It
// fades out as a surface turns away from it, from 75% of max_angle to max_angle radians, and over depth_fade of its half
// depth at each face. Where decals overlap, the one with the higher order draws over the other. layers is a mask: a decal
// paints the meshes whose Decal_Receiver has a layer in common, and a mesh without one is on layer 1 (a Decal_Receiver
// with 0 takes none). A decal without a material, or with one that is not a decal material, draws the default decal.
Decal :: struct {
	material:   format.Guid `asset:"material"`,
	extent:     [3]f32 `editor:"range=0,100"`,
	opacity:    f32 `editor:"range=0,1"`,
	order:      i32,
	layers:     u8,
	max_angle:  f32 `editor:"range=0.01,3.1416"`,
	depth_fade: f32 `editor:"range=0,1"`,
}

// A Decal that is added in the editor or by a script is a box of 1 m by 1 m and 0.5 m deep, fully opaque, on layer 1.
DEFAULT_DECAL :: Decal {
	extent     = {0.5, 0.5, 0.25},
	opacity    = 1,
	layers     = 1,
	max_angle  = 1.396,
	depth_fade = 0.25,
}

// Decal_Receiver says which decal layers the Mesh_Renderer beside it takes: bit i takes the decals of layer i. A mesh
// without one is on layer 1, and 0 takes no decal. The view model takes none whatever it has, and neither do the
// transparent surfaces, the particles and the previews.
Decal_Receiver :: struct {
	layers: u8,
}

DEFAULT_DECAL_RECEIVER :: Decal_Receiver {
	layers = 1,
}

// Fume_Renderer places a fume asset at its entity's Transform: a sequence of frames of density, which plays by its own
// clock (see docs/rendering/fumes.md#the-component). The entity's scale scales the volume, and its extinction stays per
// meter of the world. A new asset, a new time or a new version of the asset's blob starts the sequence again.
Fume_Renderer :: struct {
	// Without one, or until its frame is in the pool, the renderer draws nothing.
	fume:         format.Guid `asset:"fume"`,
	// Seconds into the sequence at which it starts, or at which it stays while paused.
	time:         f32 `editor:"range=0,3600"`,
	// Shows the frame at time, so a cutscene that keys time on a paused renderer scrubs it.
	paused:       bool,
	// Scales the rate at which the sequence plays. 0 means 1.
	rate_scale:   f32 `editor:"range=0,10"`,
	// Multiplies the asset's extinction. 0 means 1.
	density:      f32 `editor:"range=0,100"`,
	// Multiplies the asset's albedo. 0 means white.
	tint:         [3]f32 `editor:"color"`,
	// Whether the lights' shadow views of the volumes march it.
	cast_shadows: bool,
}

// A Fume_Renderer that is added in the editor or by a script plays at its asset's rate, with its asset's look, and
// casts shadows.
DEFAULT_FUME_RENDERER :: Fume_Renderer {
	rate_scale   = 1,
	density      = 1,
	tint         = 1,
	cast_shadows = true,
}

// register_components registers the render components, with the settings components that volumes carry (see Fog and
// the others in settings.odin). Call it with the engine's components and volume.register_components, in init and
// on_reload.
register_components :: proc(r: ^ecs.Registry) {
	ecs.register_component(r, Camera, CAMERA_ID, category = "Rendering")
	ecs.register_component(
		r,
		Cinematic_Camera,
		CINEMATIC_CAMERA_ID,
		DEFAULT_CINEMATIC_CAMERA,
		category = "Rendering",
	)
	ecs.register_component(
		r,
		Sprite_Renderer,
		SPRITE_RENDERER_ID,
		DEFAULT_SPRITE_RENDERER,
		category = "Rendering",
	)
	ecs.register_component(r, Mesh_Renderer, MESH_RENDERER_ID, category = "Rendering")
	ecs.register_component(r, Tint, TINT_ID, DEFAULT_TINT, category = "Rendering")
	ecs.register_component(r, Directional_Light, DIRECTIONAL_LIGHT_ID, category = "Lighting")
	ecs.register_component(r, Point_Light, POINT_LIGHT_ID, category = "Lighting")
	ecs.register_component(r, Spot_Light, SPOT_LIGHT_ID, category = "Lighting")
	ecs.register_component(r, View_Model, VIEW_MODEL_ID, category = "Rendering")
	ecs.register_component(r, Quad_Light, QUAD_LIGHT_ID, category = "Lighting")
	ecs.register_component(r, Disk_Light, DISK_LIGHT_ID, category = "Lighting")
	ecs.register_component(r, Line_Light, LINE_LIGHT_ID, category = "Lighting")
	ecs.register_component(
		r,
		Light_Options,
		LIGHT_OPTIONS_ID,
		DEFAULT_LIGHT_OPTIONS,
		category = "Lighting",
	)
	ecs.register_component(r, Surface_Renderer, SURFACE_RENDERER_ID, category = "Rendering")
	ecs.register_component(r, Particle_System, PARTICLE_SYSTEM_ID, category = "Rendering")
	ecs.register_component(
		r,
		Fume_Renderer,
		FUME_RENDERER_ID,
		DEFAULT_FUME_RENDERER,
		category = "Rendering",
	)
	ecs.register_component(
		r,
		Instanced_Mesh_Renderer,
		INSTANCED_MESH_RENDERER_ID,
		category = "Rendering",
	)
	ecs.register_component(r, Reflection_Probe, REFLECTION_PROBE_ID, category = "Lighting")
	ecs.register_component(r, Decal, DECAL_ID, DEFAULT_DECAL, category = "Rendering")
	ecs.register_component(
		r,
		Decal_Receiver,
		DECAL_RECEIVER_ID,
		DEFAULT_DECAL_RECEIVER,
		category = "Rendering",
	)
	register_settings_components(r)
}

// camera_view is the view from a Camera entity: its presented pose and its projection. It fails if the entity is not a
// live camera.
camera_view :: proc(w: ^ecs.World, entity: ecs.Entity) -> (view: View, ok: bool) {
	camera := ecs.get(w, entity, Camera)
	if camera == nil {
		return
	}
	pose := ecs.presented(w, entity) or_return
	near := camera.near > 0 ? camera.near : DEFAULT_NEAR
	cinematic := ecs.get(w, entity, Cinematic_Camera)
	projection: Projection = Perspective {
		vertical_fov = cinematic != nil ? cinematic_vertical_fov(cinematic^) : own_vertical_fov(camera^),
		near         = near,
	}
	lens: Lens
	if cinematic != nil && camera.projection == .Perspective {
		lens = cinematic_lens(w, cinematic^, pose.position, pose.rotation)
	}
	if camera.projection == .Orthographic {
		projection = Orthographic {
			height = camera.orthographic_height > 0 ? camera.orthographic_height : DEFAULT_ORTHOGRAPHIC_HEIGHT,
			near   = near,
			far    = max(camera.far > 0 ? camera.far : DEFAULT_ORTHOGRAPHIC_FAR, near * 2),
		}
	}
	return {
			position = pose.position,
			rotation = pose.rotation,
			projection = projection,
			view_model_fov = camera.view_model_fov,
			view_model_near = camera.view_model_near,
			lens = lens,
		},
		true
}

// camera_vertical_fov is a camera entity's vertical field of view in radians: its Cinematic_Camera's lens's when it
// has one, else its Camera's own. 0 for an entity without a Camera.
camera_vertical_fov :: proc(w: ^ecs.World, entity: ecs.Entity) -> f32 {
	camera := ecs.get(w, entity, Camera)
	if camera == nil {
		return 0
	}
	if cinematic := ecs.get(w, entity, Cinematic_Camera); cinematic != nil {
		return cinematic_vertical_fov(cinematic^)
	}
	return own_vertical_fov(camera^)
}

// own_vertical_fov is a Camera's own vertical field of view: vertical_fov, else DEFAULT_VERTICAL_FOV.
@(private)
own_vertical_fov :: proc(camera: Camera) -> f32 {
	return camera.vertical_fov > 0 ? camera.vertical_fov : DEFAULT_VERTICAL_FOV
}
