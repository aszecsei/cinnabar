package anim

import "core:c"
import "core:fmt"
import "core:strings"

import "cinnabar:core/luau"
import format "cinnabar:engine/asset/format"
import "cinnabar:engine/ecs"
import "cinnabar:engine/physics"
import "cinnabar:engine/script"

// The Animation library that scripts see (see docs/animation/design.md#scripts): an Animator's parameters and its
// layers' weights by name, its base layer's state, its root motion in the world, and its inverse kinematics goals'
// targets. A behaviour gets the graph's events as on_animation_event.

@(private = "file")
REGISTRY_KEY :: "cinnabar.anim"

// register_scripts defines the Animation library, which reaches s, and exposes Animator, Root_Motion and Ik_Targets. A
// game's Register_Proc calls it, so init and every reload define them again.
register_scripts :: proc(r: ^script.Runtime, s: ^State) {
	script.set_registry_pointer(r, REGISTRY_KEY, s)
	script.expose(r, Animator, DEFAULT_ANIMATOR)
	script.expose(r, Root_Motion)
	script.expose(r, Ik_Targets)
	script.expose(r, Joint_Attach, DEFAULT_JOINT_ATTACH)

	script.define(r, "Animation.set_float", proc(L: ^luau.State) -> c.int {
			a, index, ok := parameter_args(L, .Float, write = true)
			if !ok {
				return 0
			}
			set_parameter(a, index, f32(luau.L_checknumber(L, 3)))
			return 0
		}, "(entity: Entity, name: string, value: number) -> ()")
	script.define(r, "Animation.set_bool", proc(L: ^luau.State) -> c.int {
			a, index, ok := parameter_args(L, .Bool, write = true)
			if !ok {
				return 0
			}
			luau.L_checktype(L, 3, .BOOLEAN)
			set_parameter(a, index, 1 if luau.toboolean(L, 3) else 0)
			return 0
		}, "(entity: Entity, name: string, value: boolean) -> ()")
	script.define(r, "Animation.trigger", proc(L: ^luau.State) -> c.int {
			a, index, ok := parameter_args(L, .Trigger, write = true)
			if !ok {
				return 0
			}
			fire(a, index)
			return 0
		}, "(entity: Entity, name: string) -> ()")
	script.define(r, "Animation.reset_trigger", proc(L: ^luau.State) -> c.int {
			a, index, ok := parameter_args(L, .Trigger, write = true)
			if !ok {
				return 0
			}
			a.instance.triggers &~= 1 << u32(index)
			return 0
		}, "(entity: Entity, name: string) -> ()")
	script.define(r, "Animation.get_float", proc(L: ^luau.State) -> c.int {
			a, index, ok := parameter_args(L, .Float)
			luau.pushnumber(L, f64(a.instance.parameters[index]) if ok else 0)
			return 1
		}, "(entity: Entity, name: string) -> number")
	script.define(r, "Animation.get_bool", proc(L: ^luau.State) -> c.int {
			a, index, ok := parameter_args(L, .Bool)
			luau.pushboolean(L, b32(ok && a.instance.parameters[index] != 0))
			return 1
		}, "(entity: Entity, name: string) -> boolean")
	script.define(r, "Animation.state", proc(L: ^luau.State) -> c.int {
			a := animator_arg(L)
			name := state_name(state_of(L), a)
			if name == "" {
				luau.pushnil(L)
			} else {
				luau.pushodinstring(L, name)
			}
			return 1
		}, "(entity: Entity) -> string?")
	script.define(r, "Animation.set_layer_weight", proc(L: ^luau.State) -> c.int {
			a := animator_arg(L, write = true)
			name := luau.L_checkstring(L, 2)
			weight := f32(luau.L_checknumber(L, 3))
			s := state_of(L)
			if _, ready := ready_graph(s, a); !ready {
				return 0
			}
			index, ok := layer(s, a, string(name))
			if !ok {
				script.raise(L, fmt.tprintf("the entity's animation graph has no layer %s", name))
			}
			set_layer_weight(a, index, weight)
			return 0
		}, "(entity: Entity, layer: string, weight: number) -> ()")
	script.define(r, "Animation.root_motion", proc(L: ^luau.State) -> c.int {
			w := script.runtime_of(L).world
			e := script.check_entity(L, 1)
			delta, _, ok := root_motion_world(w, e)
			yaw: f32
			if ok {
				yaw = ecs.get(w, e, Root_Motion).yaw
			}
			script.push_vector(L, delta)
			luau.pushnumber(L, f64(yaw))
			return 2
		}, "(entity: Entity) -> (vector, number)")
	script.define(r, "Animation.set_ik_target", proc(L: ^luau.State) -> c.int {
			t, index, kind, ok := ik_args(L)
			if !ok {
				return 0
			}
			w := script.runtime_of(L).world
			transform := ecs.TRANSFORM_IDENTITY
			if p := ecs.get(w, script.check_entity(L, 1), ecs.Transform); p != nil {
				transform = p^
			}
			position := model_point(transform, script.check_position(L, 3))
			direction: [3]f32
			if !luau.isnoneornil(L, 4) {
				direction = model_direction(
					transform,
					script.check_vector(L, 4),
					normal = kind == .Foot,
				)
			}
			set_ik_target(t, index, position, direction)
			return 0
		}, "(entity: Entity, goal: string, position: WorldPosition, direction: vector?) -> ()")
	script.define(r, "Animation.set_ik_weight", proc(L: ^luau.State) -> c.int {
			t, index, _, ok := ik_args(L)
			if !ok {
				return 0
			}
			set_ik_weight(t, index, f32(luau.L_checknumber(L, 3)))
			return 0
		}, "(entity: Entity, goal: string, weight: number) -> ()")
	script.define(r, "Animation.joint_position", proc(L: ^luau.State) -> c.int {
			position, _, ok := joint_args(L)
			if !ok {
				luau.pushnil(L)
				return 1
			}
			script.push_position(L, position)
			return 1
		}, "(entity: Entity, joint: string) -> WorldPosition?")
	script.define(r, "Animation.joint_rotation", proc(L: ^luau.State) -> c.int {
			_, rotation, ok := joint_args(L)
			if !ok {
				luau.pushnil(L)
				return 1
			}
			script.push_quaternion(L, rotation)
			return 1
		}, "(entity: Entity, joint: string) -> Quaternion?")

	script.define(
		r,
		"Ragdoll.build",
		ragdoll_build,
		"(entity: Entity, parts: { RagdollPart }, layer: string?) -> boolean",
	)
	script.define(r, "Ragdoll.simulate", proc(L: ^luau.State) -> c.int {
			w, e := ragdoll_arg(L)
			simulate_ragdoll(w, e)
			return 0
		}, "(entity: Entity) -> ()")
	script.define(r, "Ragdoll.blend", proc(L: ^luau.State) -> c.int {
			w, e := ragdoll_arg(L)
			blend_ragdoll(w, e, f32(luau.L_checknumber(L, 2)))
			return 0
		}, "(entity: Entity, seconds: number) -> ()")
	script.define(r, "Ragdoll.state", proc(L: ^luau.State) -> c.int {
			w := script.runtime_of(L).world
			mode, ok := ragdoll_mode(w, script.check_entity(L, 1))
			if !ok {
				luau.pushnil(L)
				return 1
			}
			switch mode {
			case .Animated:
				luau.pushstring(L, "animated")
			case .Simulated:
				luau.pushstring(L, "simulated")
			case .Blending:
				luau.pushstring(L, "blending")
			}
			return 1
		}, `(entity: Entity) -> ("animated" | "simulated" | "blending")?`)
	script.define(r, "Ragdoll.part", proc(L: ^luau.State) -> c.int {
			w, e := ragdoll_arg(L)
			luau.L_checkstring(L, 2)
			part := ragdoll_part(state_of(L), w, e, luau.toodinstring(L, 2))
			if part == 0 {
				luau.pushnil(L)
			} else {
				script.push_entity(L, part)
			}
			return 1
		}, "(entity: Entity, joint: string) -> Entity?")
}

// Ragdoll.build(entity, parts, layer) makes the entity's ragdoll, and is false while its Animator's graph loads. A
// part is a table of a RagdollPart's fields, which default to DEFAULT_RAGDOLL_PART's.
@(private = "file")
ragdoll_build :: proc(L: ^luau.State) -> c.int {
	w := script.runtime_of(L).world
	e := script.check_entity(L, 1)
	luau.L_checktype(L, 2, .TABLE)
	layer := physics.layer_arg(L, 3)
	allocator := w.platform.frame_allocator
	descs := make([]Ragdoll_Part_Desc, luau.objlen(L, 2), allocator)
	for &d, i in descs {
		luau.rawgeti(L, 2, c.int(i + 1))
		if !luau.istable(L, -1) {
			script.raise(L, fmt.tprintf("ragdoll part %d is not a table", i + 1))
		}
		d = DEFAULT_RAGDOLL_PART
		d.joint = strings.clone(string_field(L, "joint", required = true), allocator)
		d.to = strings.clone(string_field(L, "to"), allocator)
		d.radius = number_field(L, "radius", d.radius)
		d.swing = number_field(L, "swing", d.swing)
		d.twist = number_field(L, "twist", d.twist)
		d.mass = number_field(L, "mass", d.mass)
		luau.pop(L, 1)
	}
	err, at := build_ragdoll(state_of(L), w, e, descs, layer)
	switch err {
	case .None:
		luau.pushboolean(L, true)
		return 1
	case .Loading:
		luau.pushboolean(L, false)
		return 1
	case .No_Animator:
		script.raise(L, fmt.tprintf("entity %v has no Animator", e))
	case .No_Parts:
		script.raise(L, "a ragdoll needs a part")
	case .Too_Many_Parts:
		script.raise(L, fmt.tprintf("a ragdoll has at most %d parts", MAX_RAGDOLL_PARTS))
	case .Unknown_Joint:
		script.raise(
			L,
			fmt.tprintf(
				"ragdoll part %d names a joint that the entity's skin does not have",
				at + 1,
			),
		)
	case .Duplicate_Joint:
		script.raise(L, fmt.tprintf("ragdoll part %d has another part's joint", at + 1))
	}
	return 0
}

// ragdoll_arg reads the entity in the first argument, and raises an error unless it has a ragdoll.
@(private = "file")
ragdoll_arg :: proc(L: ^luau.State) -> (^ecs.World, ecs.Entity) {
	w := script.runtime_of(L).world
	e := script.check_entity(L, 1)
	if !ecs.is_alive(w, e) || !ecs.has(w, e, Ragdoll) {
		script.raise(L, fmt.tprintf("entity %v has no ragdoll", e))
	}
	return w, e
}

// string_field reads a string field of the table on the top of the stack, or "" for nil.
@(private = "file")
string_field :: proc(L: ^luau.State, name: cstring, required := false) -> string {
	defer luau.pop(L, 1)
	if luau.rawgetfield(L, -1, name) == .NIL && !required {
		return ""
	}
	if luau.type(L, -1) != .STRING {
		script.raise(L, fmt.tprintf("a ragdoll part's %s is a string", name))
	}
	return luau.toodinstring(L, -1)
}

// number_field reads a number field of the table on the top of the stack, or a default for nil.
@(private = "file")
number_field :: proc(L: ^luau.State, name: cstring, default: f32) -> f32 {
	defer luau.pop(L, 1)
	if luau.rawgetfield(L, -1, name) == .NIL {
		return default
	}
	if luau.type(L, -1) != .NUMBER {
		script.raise(L, fmt.tprintf("a ragdoll part's %s is a number", name))
	}
	return f32(luau.tonumber(L, -1))
}

@(private = "file")
state_of :: proc(L: ^luau.State) -> ^State {
	return script.registry_pointer(L, REGISTRY_KEY, State)
}

// animator_arg reads the entity in the first argument, and raises an error unless it has an Animator. With write, the
// Animator counts as changed.
@(private = "file")
animator_arg :: proc(L: ^luau.State, write := false) -> ^Animator {
	w := script.runtime_of(L).world
	e := script.check_entity(L, 1)
	a := ecs.get(w, e, Animator) if w != nil && ecs.is_alive(w, e) else nil
	if a == nil {
		script.raise(L, fmt.tprintf("entity %v has no Animator", e))
	}
	if write {
		a = ecs.get_write(w, e, Animator)
	}
	return a
}

// parameter_args reads the entity and the parameter's name. It raises an error for a name that the graph does not
// have, or a parameter of another kind. While the graph loads, or if it cannot load, it is not ok, and the call does
// nothing: the graph starts with its defaults.
@(private = "file")
parameter_args :: proc(
	L: ^luau.State,
	kind: format.Animation_Graph_Parameter_Kind,
	write := false,
) -> (
	a: ^Animator,
	index: int,
	ok: bool,
) {
	a = animator_arg(L, write)
	name := luau.L_checkstring(L, 2)
	s := state_of(L)
	if _, ready := ready_graph(s, a); !ready {
		return
	}
	found: format.Animation_Graph_Parameter_Kind
	index, found, ok = parameter(s, a, string(name))
	if !ok {
		script.raise(L, fmt.tprintf("the entity's animation graph has no parameter %s", name))
	}
	if found != kind {
		script.raise(L, fmt.tprintf("the parameter %s is a %v, not a %v", name, found, kind))
	}
	return
}

// joint_args reads the entity and a joint's name, and gives the joint's place in the world and the turn of its frame at
// the last tick. It raises an error for a name that the skin does not have. While the graph loads, or if it cannot
// load, it is not ok.
@(private = "file")
joint_args :: proc(
	L: ^luau.State,
) -> (
	position: ecs.World_Position,
	rotation: quaternion128,
	ok: bool,
) {
	a := animator_arg(L)
	name := luau.L_checkstring(L, 2)
	s := state_of(L)
	if _, ready := ready_graph(s, a); !ready {
		return
	}
	index, found := joint_index(s, a, string(name))
	if !found {
		script.raise(L, fmt.tprintf("the entity's skin has no joint %s", name))
	}
	return joint_world(s, script.runtime_of(L).world, script.check_entity(L, 1), index)
}

// ik_args reads the entity and an inverse kinematics goal's name, and gives the entity's Ik_Targets and the goal. It
// raises an error for an entity without an Ik_Targets, and for a name that the graph does not have. While the graph
// loads, or if it cannot load, it is not ok, and the call does nothing.
@(private = "file")
ik_args :: proc(
	L: ^luau.State,
) -> (
	t: ^Ik_Targets,
	index: int,
	kind: format.Animation_Graph_Ik_Kind,
	ok: bool,
) {
	a := animator_arg(L)
	e := script.check_entity(L, 1)
	t = ecs.get(script.runtime_of(L).world, e, Ik_Targets)
	if t == nil {
		script.raise(L, fmt.tprintf("entity %v has no IkTargets", e))
	}
	name := luau.L_checkstring(L, 2)
	s := state_of(L)
	if _, ready := ready_graph(s, a); !ready {
		return
	}
	index, kind, ok = ik_goal(s, a, string(name))
	if !ok {
		script.raise(L, fmt.tprintf("the entity's animation graph has no IK goal %s", name))
	}
	return
}
