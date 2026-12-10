-- The types of the engine's script API (see docs/scripting/README.md). script.definitions adds the rest, which depends on
-- the game: Entity, Key, each exposed component and the game's bindings.

declare extern type WorldPosition with
	function lerp(self, other: WorldPosition, t: number): WorldPosition
	-- For display only. Far from the origin, a number cannot hold every position.
	function to_meters(self): (number, number, number)
	__add: (WorldPosition, vector) -> WorldPosition
	__sub: ((WorldPosition, WorldPosition) -> vector) & ((WorldPosition, vector) -> WorldPosition)
end

declare extern type Quaternion with
	x: number
	y: number
	z: number
	w: number
	function inverse(self): Quaternion
	function normalized(self): Quaternion
	-- Degrees, applied z, then x, then y, as in Unity.
	function euler(self): vector
	function approx(self, other: Quaternion): boolean
	function angle_to(self, other: Quaternion): number
	function rotate_towards(self, to: Quaternion, max_degrees: number): Quaternion
	function slerp(self, to: Quaternion, t: number): Quaternion
	__mul: ((Quaternion, Quaternion) -> Quaternion) & ((Quaternion, vector) -> vector)
end

declare extern type ComponentType with
	name: string
end

declare extern type ComponentRef with
	entity: Entity
end

declare extern type TransformRef extends ComponentRef with
	position: WorldPosition
	rotation: Quaternion
	scale: vector
	-- A child's pose relative to its parent. An entity without a parent has none.
	local_position: vector
	local_rotation: Quaternion
	local_scale: vector
	-- +Z, +Y and +X of the rotation, as in Unity.
	forward: vector
	up: vector
	right: vector
end

declare extern type FieldSpec with
end

-- An action's parameter, from Param (see docs/ai/agents.md#script-actions).
declare extern type ParamSpec with
end

-- A reference to an asset by its GUID, from a behaviour's Field.asset. Two references to one asset are equal.
declare extern type Asset with
	guid: string
end

-- A push of an input context, from Input.push_context. A pop through a handle whose push is gone does nothing.
declare extern type InputContext with
	function pop(self): ()
	function is_pushed(self): boolean
end

-- A cutscene's player, from Cutscene.play, which a game defines (see docs/cinematics/scripts.md). Two handles to one
-- player are equal. A handle whose player is gone is stale: its commands do nothing, and its readers give nil.
declare extern type Cutscene with
	function play(self): ()
	function pause(self): ()
	function resume(self): ()
	function stop(self): ()
	function skip(self): boolean
	function state(self): CutsceneState?
	function error(self): string?
	function time(self): number?
	function length(self): number?
	function binding(self, name: string): Entity?
end

declare World: {
	spawn: ((position: WorldPosition?, rotation: Quaternion?) -> Entity) & ((prefab: Asset, position: WorldPosition?, rotation: Quaternion?) -> Entity),
	query: (...ComponentType) -> { Entity },
	find: (name: string) -> Entity?,
	version: () -> number,
	changed: (since: number, ...ComponentType) -> { Entity },
	editing: () -> boolean,
}

declare Quaternion: {
	identity: Quaternion,
	new: (x: number, y: number, z: number, w: number) -> Quaternion,
	euler: (degrees: vector) -> Quaternion,
	angle_axis: (degrees: number, axis: vector) -> Quaternion,
	look_rotation: (forward: vector, up: vector?) -> Quaternion,
	slerp: (a: Quaternion, b: Quaternion, t: number) -> Quaternion,
	angle: (a: Quaternion, b: Quaternion) -> number,
	rotate_towards: (from: Quaternion, to: Quaternion, max_degrees: number) -> Quaternion,
}

declare WorldPosition: {
	origin: WorldPosition,
	from_meters: (x: number, y: number, z: number) -> WorldPosition,
	lerp: (a: WorldPosition, b: WorldPosition, t: number) -> WorldPosition,
}

declare Time: {
	delta: number,
	time: number,
	real_time: number,
	-- The frame's real seconds, which neither the time scale nor a pause changes.
	real_delta: number,
	-- The scale that the world's time runs at, as Game.set_time_scale set it. A pause is separate.
	scale: number,
	frame: number,
	fixed_delta: number,
	alpha: number,
	-- True in fixed_update and in what a fixed tick resumes, where delta is the tick's duration.
	in_fixed: boolean,
}

declare Input: {
	is_down: (key: number) -> boolean,
	was_pressed: (key: number) -> boolean,
	was_released: (key: number) -> boolean,
	-- In pixels from the window's top-left corner. It stays where it was while the mouse is locked.
	mouse_position: vector,
	-- The motion since the last frame: in pixels, or while the mouse is locked, in the mouse's own counts with no
	-- acceleration. Every fixed tick of a frame sees the frame's whole delta, so turn a camera with it in update.
	mouse_delta: vector,
	-- Whether the host holds the mouse for the game: the cursor is hidden and stays, for a first-person camera.
	mouse_locked: boolean,
	-- Asks the host to lock the mouse, or to stop, from a later frame (see docs/core/input.md#mouse-lock). Losing the
	-- focus ends the lock, and in the editor's Game view so do Esc, Pause and Stop; ask again, as on a click.
	set_mouse_locked: (locked: boolean) -> (),
	scroll: number,
	-- Pads are in slots 1 to 4. A slot with no pad has nothing down and every axis at 0.
	gamepad_connected: (pad: number) -> boolean,
	gamepad_is_down: (pad: number, button: number) -> boolean,
	gamepad_was_pressed: (pad: number, button: number) -> boolean,
	gamepad_was_released: (pad: number, button: number) -> boolean,
	gamepad_axis: (pad: number, axis: number) -> number,
	-- A stick pushed one way, or a trigger pulled, as a digital input (a GamepadDirection).
	gamepad_direction_down: (pad: number, direction: number) -> boolean,
	gamepad_direction_pressed: (pad: number, direction: number) -> boolean,
	-- Named actions with bindings that the player can change. A binding is "key:W", "pad:A" or "pad:LeftStickUp".
	-- Defining an action that exists keeps its current bindings and updates its defaults. A pad of 1 to 4 reads only that
	-- pad, and nil reads the keys and every pad. An unknown action raises.
	define_action: (name: string, defaults: { string }) -> (),
	action_down: (name: string, pad: number?) -> boolean,
	action_pressed: (name: string, pad: number?) -> boolean,
	action_released: (name: string, pad: number?) -> boolean,
	action_value: (name: string, pad: number?) -> number,
	bindings: (name: string) -> { string },
	-- Input contexts: named sets of the actions that a push lets through (see docs/core/input.md#contexts). A context
	-- allows the actions that it names, or "all". With pass_through, the context below it decides for the actions that
	-- it does not name; without it, it blocks them. "default", under every stack, allows every action. The actions must
	-- be defined first.
	define_context: (name: string, actions: { string } | "all", pass_through: boolean?) -> (),
	-- Pushes a context on the stack of a pad of 1 to 4, or of every pad for nil. The keys read the stack of pad 1. The
	-- pushes of a behaviour, a script action or a main script are popped when it ends. A blocked action reads as up with a value of 0, and one that a
	-- pop allows again is not pressed or released until its bindings have been quiet for a frame.
	push_context: (name: string, pad: number?) -> InputContext,
	-- Raises on a binding that does not parse, or more than 8.
	set_bindings: (name: string, bindings: { string }) -> (),
	reset_bindings: (name: string?) -> (),
	-- The binding of a key, button or direction pressed this frame (this tick in fixed_update), on "keyboard", "gamepad"
	-- or both for nil. The mouse is not read.
	any_pressed: (device: string?) -> string?,
	-- Runs a pad's motors: low is the low-frequency (left) motor and high the high-frequency (right) one, each from 0 to 1, for up to 10 seconds. A new call replaces the pad's last one, and 0 seconds stops it. The pad stops by itself when the window loses the focus, and under the editor it does not vibrate.
	gamepad_rumble: (pad: number, low: number, high: number, seconds: number) -> (),
	-- The characters typed since the last frame, in UTF-8. Backspace and Enter are keys, not text.
	text: string,
	-- What an IME is composing, which is not text yet, and the bytes of it before the cursor.
	composition: string,
	composition_cursor: number,
}

declare Debug: {
	log: (...any) -> (),
	warn: (...any) -> (),
	error: (...any) -> (),
}

-- Zones in the editor's profiler (see docs/scripting/api.md#profile). A zone that is still open when its callback
-- returns or yields is closed there.
declare Profile: {
	begin: (name: string) -> (),
	finish: () -> (),
	zone: <A..., R...>(name: string, fn: (A...) -> R..., A...) -> R...,
}

-- The world's generator (see docs/scripting/api.md#random). One seed gives one sequence. integer includes both ends.
declare Random: {
	value: () -> number,
	range: (min: number, max: number) -> number,
	integer: (min: number, max: number) -> number,
	seed: (seed: number) -> (),
	get_seed: () -> number,
	inside_unit_sphere: () -> vector,
	on_unit_sphere: () -> vector,
	inside_unit_circle: () -> vector,
	rotation: () -> Quaternion,
}

declare Field: {
	number: (default: number?) -> FieldSpec,
	boolean: (default: boolean?) -> FieldSpec,
	string: (default: string?) -> FieldSpec,
	vector: (default: vector?) -> FieldSpec,
	entity: () -> FieldSpec,
	asset: (kind: string?) -> FieldSpec,
}

-- What Behaviour.define takes after the fields: edit_mode runs the class in the editor's Edit mode too, and category
-- is the Add Component picker's folder, such as "Tools/Layout", or "-" to leave the class out of it.
type BehaviourOptions = {
	edit_mode: boolean?,
	category: string?,
}

-- A class is a table, so its methods can be defined on it. Its instances are untyped for now.
declare Behaviour: {
	define: (name: string, fields: { [string]: FieldSpec }?, options: BehaviourOptions?) -> { [any]: any },
}

declare Param: {
	number: (default: number?) -> ParamSpec,
	boolean: (default: boolean?) -> ParamSpec,
	string: (default: string?) -> ParamSpec,
	vector: (default: vector?) -> ParamSpec,
	entity: () -> ParamSpec,
	position: () -> ParamSpec,
}

-- An action class, which an agent's decision starts by its name. Its start, tick and stop are methods, and tick returns
-- "running", "succeeded" or "failed", or nothing for running.
declare Action: {
	define: (name: string, params: { [string]: ParamSpec }?) -> { [any]: any },
}

-- A physics query's hit (see docs/physics/design.md#scripts): the entity whose body it hit, the point, the surface's
-- normal there, and the distance along the ray or the sweep.
type RaycastHit = {
	entity: Entity,
	position: WorldPosition,
	normal: vector,
	distance: number,
}

-- What a character stands on after the last tick: the ground's normal, its velocity under the character, and its
-- entity, which is nil in the air or on a body without one.
type CharacterGround = {
	state: "ground" | "steep" | "air",
	normal: vector,
	velocity: vector,
	entity: Entity?,
}

-- A part of a ragdoll that Ragdoll.build makes (see docs/physics/design.md#ragdolls): a capsule of radius meters for
-- the skin's joint, from it to the joint that to names, or its first child, and how far it turns about the rest pose, in
-- radians: swing each way about the bone's two other axes, and twist about the bone. A mass of 0 is the capsule's at
-- its density. Each field but joint has a default.
type RagdollPart = {
	joint: string,
	to: string?,
	radius: number?,
	swing: number?,
	twist: number?,
	mass: number?,
}

-- A path on the navmeshes (see docs/ai/navigation.md#scripts): found to the goal, partial to the reachable point
-- nearest it, or failed off every navmesh, and its corners from the start to its end.
type NavPath = {
	status: "found" | "partial" | "failed",
	corners: { WorldPosition },
}

-- How far a straight walk along a navmesh goes: the fraction t of the way, the point that it reaches, and the normal of
-- the wall that stopped it, which is nil when it reached its end.
type NavRaycastHit = {
	t: number,
	position: WorldPosition,
	normal: vector?,
}

declare function wait(seconds: number?): ()
declare function wait_realtime(seconds: number): ()
declare function wait_frames(frames: number?): ()
declare function wait_until(predicate: () -> boolean): ()
declare function wait_event(entity: Entity, name: string): ...any
-- Waits for the end of the next fixed tick, after its physics step, as Unity's WaitForFixedUpdate does.
declare function wait_fixed(): ()

-- What a save holds (see docs/scripting/api.md#save): keys of A to Z, a to z, 0 to 9, _ and ., with strings, numbers and
-- booleans.
type SaveData = { [string]: string | number | boolean }

-- The render quality of the Render bindings, which a game defines with project.define_quality_bindings (see
-- docs/scripting/api.md#render): the settings files' quality keys, with the enums' values as strings.
type RenderQuality = {
	preset: string,
	shadows: string,
	ray_traced_shadows: boolean,
	ao: string,
	ao_level: string,
	gi: string,
	gi_level: string,
	fog: string,
	aa: string,
	render_scale: number,
	lod_error: number,
	mesh_pool: number,
	texture_pool: number,
	texture_anisotropy: number,
	residency_budget: number,
	residency_idle: number,
	texture_mip_bias: number,
	virtual_shadows: boolean,
	reflections: string,
	reflections_level: string,
	clouds: string,
	virtual_shadow_cache: boolean,
	atlas_shadow_cache: boolean,
	depth_of_field: string,
	denoiser: string,
	fumes: string,
	fume_pool: number,
}

-- What Render.set_quality changes: the fields that it gives. A preset sets every feature first.
type RenderQualityChange = {
	preset: string?,
	shadows: string?,
	ray_traced_shadows: boolean?,
	ao: string?,
	ao_level: string?,
	gi: string?,
	gi_level: string?,
	fog: string?,
	aa: string?,
	render_scale: number?,
	lod_error: number?,
	mesh_pool: number?,
	texture_pool: number?,
	texture_anisotropy: number?,
	residency_budget: number?,
	residency_idle: number?,
	texture_mip_bias: number?,
	virtual_shadows: boolean?,
	reflections: string?,
	reflections_level: string?,
	clouds: string?,
	virtual_shadow_cache: boolean?,
	atlas_shadow_cache: boolean?,
	depth_of_field: string?,
	denoiser: string?,
	fumes: string?,
	fume_pool: number?,
}

-- A size of the Display bindings, which a game defines with project.define_display_bindings (see
-- docs/scripting/api.md#display).
type DisplaySize = {
	width: number,
	height: number,
}

-- How the display is: the window's mode ("Windowed", "Borderless" or "Fullscreen") and client size in pixels, whether
-- HDR output is on, whether the display is in HDR now, the paper white of HDR output in nits, and the most frames a
-- second, 0 for no limit.
type DisplayState = {
	mode: string,
	width: number,
	height: number,
	hdr: boolean,
	hdr_available: boolean,
	paper_white: number,
	frame_rate_limit: number,
}

-- What Display.set changes: the fields that it gives, which are DisplayState's but hdr_available. A width and a height
-- with Fullscreen must be one of Display.resolutions(), paper_white is from 80 to 500, and frame_rate_limit is a whole
-- number from 0, for no limit, to 1000.
type DisplayChange = {
	mode: string?,
	width: number?,
	height: number?,
	hdr: boolean?,
	paper_white: number?,
	frame_rate_limit: number?,
}

-- The player's subtitle settings, which a game defines Subtitles.get and Subtitles.set with (see
-- docs/scripting/api.md#subtitles): whether subtitles show, a scale of their size from 0.5 to 2, and the opacity of
-- their backs from 0 to 1.
type SubtitleSettings = {
	enabled: boolean,
	size: number,
	background: number,
}

-- What Subtitles.set changes: the fields that it gives.
type SubtitleChange = {
	enabled: boolean?,
	size: number?,
	background: number?,
}

-- Where a cutscene's player is, from Cutscene:state().
type CutsceneState = "loading" | "ready" | "playing" | "paused" | "skipping" | "finishing" | "restored" | "failed"

-- What Cutscene.play takes: the entities that it gives bindings, by the binding's name; its priority, a whole number;
-- where it starts, in seconds on the cutscene's time; and whether it waits in "ready" for :play().
type CutsceneOptions = {
	bindings: { [string]: Entity }?,
	priority: number?,
	start: number?,
	wait_ready: boolean?,
}

-- What the device can do that the quality depends on. aa lists the anti-aliasing techniques that it runs, gi the
-- global illumination's, and reflections the reflections'.
type RenderCaps = {
	ray_query: boolean,
	vendor: string,
	video_memory: number,
	aa: { string },
	gi: { string },
	reflections: { string },
	denoiser: { string },
}
