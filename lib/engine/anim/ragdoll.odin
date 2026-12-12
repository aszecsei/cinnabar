package anim

import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:slice"

import anim_graph "cinnabar:engine/anim/graph"
import format "cinnabar:engine/asset/format"
import "cinnabar:engine/ecs"
import "cinnabar:engine/physics"

// Ragdolls (see docs/physics/design.md#ragdolls). A ragdoll is a body for each of some joints of an Animator's skin,
// each joined to the body of its nearest ancestor joint that has one. The bodies are child entities of the Animator's,
// with a Rigid_Body, a Collider and a Six_DOF_Joint, so the physics sync makes and joins them as it does any other.
// While the Animator animates, the bodies are kinematic and follow their joints. While the ragdoll simulates, they are
// dynamic, and they pose their joints. A blend then moves the pose back to the animation.

RAGDOLL_ID :: ecs.Component_Id(83)

// A ragdoll has at most this many parts, so it fits in a component.
MAX_RAGDOLL_PARTS :: 16

// Ragdoll_Part_Desc is a part of a ragdoll that build_ragdoll makes: a capsule of radius meters for a joint of the
// skin, from the joint to the joint that to names, or else the joint's first child. A joint with neither is a capsule
// of 2 * radius along its parent's bone. swing is how far it turns each way about the bone's two other axes, and twist
// how far about the bone, in radians, from the skin's rest pose. A mass of 0 is the capsule's at the Collider's
// density.
Ragdoll_Part_Desc :: struct {
	joint:  string,
	to:     string,
	radius: f32,
	swing:  f32,
	twist:  f32,
	mass:   f32,
}

DEFAULT_RAGDOLL_PART :: Ragdoll_Part_Desc {
	radius = 0.1,
	swing  = 0.5,
	twist  = 0.25,
}

// Ragdoll_Mode is what a ragdoll does: its parts follow the animation, they simulate and pose the skin, or the pose
// blends from where they were back to the animation.
Ragdoll_Mode :: enum u8 {
	Animated,
	Simulated,
	Blending,
}

Ragdoll_Simulated :: struct {}

// Ragdoll_Blending is a blend back to the animation: seconds into it after the last tick, and its length.
Ragdoll_Blending :: struct {
	elapsed:  f32,
	duration: f32,
}

// Ragdoll_State is a ragdoll's mode with its data. nil is Animated.
Ragdoll_State :: union {
	Ragdoll_Simulated,
	Ragdoll_Blending,
}

// Part_Pose is a part's pose relative to its ragdoll's entity, unscaled.
Part_Pose :: struct {
	offset:   [3]f32,
	rotation: quaternion128,
}

// Ragdoll_Part is a part's entity and its joint, and its joint's place in the model at rest. captured is where it was
// relative to the ragdoll's entity when a blend began, which the blend moves from.
Ragdoll_Part :: struct {
	entity:   ecs.Entity,
	joint:    u16,
	rest:     [3]f32,
	captured: Part_Pose,
}

// Ragdoll is an Animator's ragdoll, which build_ragdoll adds and only change_state changes the mode of. Its parts are
// in the skin's order, parents first, so the first is the root. joint_count is the skin's, and a ragdoll of another
// skin poses nothing. Nothing saves it.
Ragdoll :: struct {
	state:       Ragdoll_State `editor:"-" script:"-"`,
	parts:       [MAX_RAGDOLL_PARTS]Ragdoll_Part `editor:"-" script:"-"`,
	part_count:  u8 `editor:"-" script:"-"`,
	joint_count: u16 `editor:"-" script:"-"`,
}
#assert(size_of(Ragdoll) <= ecs.MAX_COMPONENT_SIZE)

// Ragdoll_Error is why build_ragdoll made no ragdoll.
Ragdoll_Error :: enum u8 {
	None,
	No_Animator,
	// The Animator's graph or its skin has not loaded yet: build again in a later frame.
	Loading,
	No_Parts,
	Too_Many_Parts,
	// A part names a joint that the skin does not have, as its joint or its to.
	Unknown_Joint,
	Duplicate_Joint,
}

// While a ragdoll simulates, its entity moves to follow it only when the place differs by more than this many meters,
// or its heading by more than about a degree, so a ragdoll at rest is not woken by rounding.
@(private = "file")
FOLLOW_DISTANCE :: 0.01
@(private = "file")
FOLLOW_ANGLE_COS :: 0.99996

// build_ragdoll gives an Animator's entity a ragdoll of the parts that descs describe, on a physics layer. Each part
// is a child entity, named by its joint, at its joint's pose in this tick, kinematic until the ragdoll simulates. A
// layer that ignores itself keeps the parts from colliding with each other, which sibling parts at one joint otherwise
// do (see docs/physics/design.md#ragdolls). It replaces the entity's ragdoll, if it has one. It needs the Animator's
// graph ready, so it runs between prepare and end_frame, from frame code or a script; it changes the world's
// structure, so not from a job. at is the index of the desc that is wrong, or -1.
build_ragdoll :: proc(
	s: ^State,
	w: ^ecs.World,
	owner: ecs.Entity,
	descs: []Ragdoll_Part_Desc,
	layer: u8 = 0,
) -> (
	err: Ragdoll_Error,
	at: int,
) {
	a := ecs.get(w, owner, Animator) if ecs.is_alive(w, owner) else nil
	if a == nil {
		return .No_Animator, -1
	}
	if len(descs) == 0 {
		return .No_Parts, -1
	}
	if len(descs) > MAX_RAGDOLL_PARTS {
		return .Too_Many_Parts, MAX_RAGDOLL_PARTS
	}
	r, ready := ready_graph(s, a)
	if !ready {
		return .Loading, -1
	}
	allocator := w.platform.frame_allocator
	joints := format.skin_joints(r.skin_data, r.skin)
	Found :: struct {
		desc:  int,
		joint: int,
		to:    int,
	}
	found := make([]Found, len(descs), allocator)
	for d, i in descs {
		j := joint_named(r.skin_data, joints, d.joint)
		if j < 0 {
			return .Unknown_Joint, i
		}
		for f in found[:i] {
			if f.joint == j {
				return .Duplicate_Joint, i
			}
		}
		to := -1
		if d.to != "" {
			to = joint_named(r.skin_data, joints, d.to)
			if to < 0 {
				return .Unknown_Joint, i
			}
		}
		found[i] = {i, j, to}
	}
	slice.sort_by(found, proc(a, b: Found) -> bool {return a.joint < b.joint})

	rest := make([]anim_graph.Joint_Pose, len(joints), allocator)
	anim_graph.rest_pose(joints, rest)
	rest_models := model_matrices(joints, rest, allocator)
	table := make([dynamic]Resolved, allocator)
	// The parts start at this tick's pose, or at rest if it does not pose.
	models := rest_models
	if posed, posed_ok := pose_animator(
		s,
		&table,
		a,
		ecs.has(w, owner, Root_Motion),
		ecs.get(w, owner, Ik_Targets),
		1,
		allocator,
	); posed_ok && len(posed.locals) == len(joints) {
		models = model_matrices(joints, posed.locals, allocator)
	}

	if old := ecs.get_write(w, owner, Ragdoll); old != nil {
		parts := old.parts
		count := old.part_count
		// Resumes the entity if the old ragdoll simulated, which can move its components.
		change_state(w, owner, old, nil)
		for part in parts[:count] {
			ecs.despawn(w, part.entity)
		}
	}

	rd := Ragdoll {
		part_count  = u8(len(found)),
		joint_count = u16(len(joints)),
	}
	owner_pose := ecs.get(w, owner, ecs.Transform)^
	part_of := make([]int, len(joints), allocator)
	slice.fill(part_of, -1)
	for f, i in found {
		d := descs[f.desc]
		j := f.joint
		part_of[j] = i
		parent := -1
		for k := int(joints[j].parent); k >= 0; k = int(joints[k].parent) {
			if part_of[k] >= 0 {
				parent = part_of[k]
				break
			}
		}
		place, turn := rigid(rest_models[j])
		dir, length := bone(joints, rest_models, j, f.to, d.radius)
		// The bone in the joint's frame, which is the part's.
		along := linalg.quaternion_mul_vector3(linalg.quaternion_inverse(turn), dir)

		collider := physics.DEFAULT_COLLIDER
		collider.shape = .Capsule
		collider.radius = d.radius
		collider.height = max(length, 2 * d.radius)
		collider.offset = along * (length / 2)
		collider.rotation = linalg.quaternion_between_two_vector3_f32({0, 1, 0}, along)
		collider.layer = layer
		body := physics.DEFAULT_RIGID_BODY
		body.motion = .Kinematic
		body.mass = d.mass
		body.report_contacts = false

		offset, rotation := rigid(models[j])
		local := ecs.Local_Transform{offset, rotation, 1}
		e := ecs.spawn(w)
		ecs.add(w, e, ecs.compose(owner_pose, local))
		ecs.add(w, e, local)
		ecs.add(w, e, ecs.Parent{owner})
		ecs.add(w, e, ecs.intern(w, d.joint))
		ecs.add(w, e, body)
		ecs.add(w, e, collider)
		if parent >= 0 {
			parent_place, parent_turn := rigid(rest_models[found[parent].joint])
			// The joint's x runs along the bone, which is its twist axis. On the parent part, its frame is where the
			// rest pose puts it, so the limits are about the rest pose.
			frame := linalg.quaternion_between_two_vector3_f32({1, 0, 0}, along)
			joint := physics.DEFAULT_JOINT
			joint.body_b = rd.parts[parent].entity
			joint.rotation = frame
			joint.use_connected_frame = true
			joint.connected_offset = linalg.quaternion_mul_vector3(
				linalg.quaternion_inverse(parent_turn),
				place - parent_place,
			)
			joint.connected_rotation = linalg.normalize(
				linalg.quaternion_inverse(parent_turn) * turn * frame,
			)
			// Joints are off while the parts are kinematic, so none joins two kinematic bodies.
			joint.enabled = false
			ecs.add(
				w,
				e,
				physics.Six_DOF_Joint {
					joint = joint,
					angular_min = {-d.twist, -d.swing, -d.swing},
					angular_max = {d.twist, d.swing, d.swing},
				},
			)
		}
		rd.parts[i] = {
			entity = e,
			joint  = u16(j),
			rest   = place,
		}
	}
	if existing := ecs.get_write(w, owner, Ragdoll); existing != nil {
		existing^ = rd
	} else {
		ecs.add(w, owner, rd)
	}
	// The parts take their entity's activity.
	ecs.update_activity(w)
	return .None, -1
}

// simulate_ragdoll makes an entity's ragdoll simulate: its parts become dynamic, with the velocities that following
// the animation gave them, and the entity's own physics, such as its Character, is suspended. False without a
// ragdoll. An effect on a part applies from the tick after, since the sync makes the parts' bodies again.
simulate_ragdoll :: proc(w: ^ecs.World, owner: ecs.Entity) -> bool {
	rd := ecs.get_write(w, owner, Ragdoll) if ecs.is_alive(w, owner) else nil
	if rd == nil {
		return false
	}
	if _, simulated := rd.state.(Ragdoll_Simulated); !simulated {
		change_state(w, owner, rd, Ragdoll_Simulated{})
	}
	return true
}

// blend_ragdoll starts a blend of seconds from where a simulating ragdoll's parts are back to the animation, and
// resumes the entity's physics. A blend under way goes on. False without a ragdoll, or for one that animates.
blend_ragdoll :: proc(w: ^ecs.World, owner: ecs.Entity, seconds: f32) -> bool {
	rd := ecs.get_write(w, owner, Ragdoll) if ecs.is_alive(w, owner) else nil
	if rd == nil {
		return false
	}
	if rd.state == nil {
		return false
	}
	if _, simulated := rd.state.(Ragdoll_Simulated); simulated {
		change_state(w, owner, rd, Ragdoll_Blending{duration = max(seconds, 0)})
	}
	return true
}

// ragdoll_mode is what an entity's ragdoll does, and false without one.
ragdoll_mode :: proc(w: ^ecs.World, owner: ecs.Entity) -> (Ragdoll_Mode, bool) {
	rd := ecs.get(w, owner, Ragdoll) if ecs.is_alive(w, owner) else nil
	if rd == nil {
		return .Animated, false
	}
	if _, simulated := rd.state.(Ragdoll_Simulated); simulated {
		return .Simulated, true
	}
	if _, blending := rd.state.(Ragdoll_Blending); blending {
		return .Blending, true
	}
	return .Animated, true
}

// ragdoll_part is the entity of the part of an entity's ragdoll for the joint of that name, or 0. It reads the skin of
// the Animator's graph, so between prepare and end_frame.
ragdoll_part :: proc(s: ^State, w: ^ecs.World, owner: ecs.Entity, joint: string) -> ecs.Entity {
	if !ecs.is_alive(w, owner) {
		return 0
	}
	rd := ecs.get(w, owner, Ragdoll)
	a := ecs.get(w, owner, Animator)
	if rd == nil || a == nil {
		return 0
	}
	r, ready := ready_graph(s, a)
	if !ready {
		return 0
	}
	joints := format.skin_joints(r.skin_data, r.skin)
	if len(joints) != int(rd.joint_count) {
		return 0
	}
	j := joint_named(r.skin_data, joints, joint)
	for part in rd.parts[:rd.part_count] {
		if int(part.joint) == j {
			return part.entity
		}
	}
	return 0
}

// tick_ragdolls moves the ragdolls' parts in a tick, after the scripts' fixed_update and the propagation, and before
// the physics tick. An animated ragdoll's parts follow their joints in the tick's pose, which the sync moves them to
// kinematically. A blend moves on by the tick, and its parts follow the blended pose, until it ends. A simulated
// ragdoll's entity moves to where its animation best matches the parts (see follow_ragdoll), and the parts stay where
// they are in the world.
tick_ragdolls :: proc(s: ^State, w: ^ecs.World) {
	allocator := w.platform.frame_allocator
	dt := 1 / f32(w.clock.tick_rate)
	table := make([dynamic]Resolved, allocator)
	it := ecs.query_iter(w, s.ragdolls)
	for view in ecs.query_next(&it) {
		entities := ecs.entities(view)
		animators := ecs.column(view, 1, Animator)
		motions := ecs.column(view, 2, Root_Motion)
		targets := ecs.column(view, 3, Ik_Targets)
		for &rd, i in ecs.column(view, 0, Ragdoll) {
			owner := entities[i]
			// The animation's weight over the ragdoll's pose.
			weight: f32 = 1
			switch &state in rd.state {
			case Ragdoll_Simulated:
				follow_ragdoll(w, owner, &rd)
				continue
			case Ragdoll_Blending:
				if state.elapsed >= state.duration {
					change_state(w, owner, &rd, nil)
				} else {
					state.elapsed = min(state.elapsed + dt, state.duration)
					weight = blend_weight(state)
				}
			}
			p := pose_animator(
				s,
				&table,
				&animators[i],
				motions != nil,
				&targets[i] if targets != nil else nil,
				1,
				allocator,
			) or_continue
			if len(p.joints) != int(rd.joint_count) {
				continue
			}
			if weight < 1 {
				blend_from_ragdoll(&rd, p, captured_poses(&rd, allocator), weight, allocator)
			}
			models := model_matrices(p.joints, p.locals, allocator)
			owner_pose := ecs.get(w, owner, ecs.Transform)^
			for part in rd.parts[:rd.part_count] {
				local :=
					ecs.get_write(w, part.entity, ecs.Local_Transform) if ecs.is_alive(w, part.entity) else nil
				if local == nil {
					continue
				}
				local.offset, local.rotation = rigid(models[part.joint])
				ecs.get_write(w, part.entity, ecs.Transform)^ = ecs.compose(owner_pose, local^)
			}
		}
	}
}

// present_ragdoll changes an Animator's presented pose by its ragdoll: a simulated ragdoll's parts pose their joints
// where they are presented, and a blend moves from where they were toward the animation, by its weight between the
// last two ticks. alpha is how far between them the pose is: the clock's when a frame is presented, and 1 at a tick.
@(private)
present_ragdoll :: proc(
	w: ^ecs.World,
	owner: ecs.Entity,
	rd: ^Ragdoll,
	p: Posed,
	alpha: f32,
	allocator: mem.Allocator,
) {
	if len(p.joints) != int(rd.joint_count) {
		return
	}
	switch state in rd.state {
	case nil:
	case Ragdoll_Simulated:
		owner_pose, ok := ecs.presented_at(w, owner, alpha)
		if !ok {
			return
		}
		poses: [MAX_RAGDOLL_PARTS]Part_Pose
		for part, k in rd.parts[:rd.part_count] {
			pose, found := ecs.presented_at(w, part.entity, alpha)
			if !found {
				return
			}
			local := local_from(owner_pose, pose, 1)
			poses[k] = {local.offset, local.rotation}
		}
		ragdoll_pose(rd, p.joints, poses[:rd.part_count], p.locals, allocator)
	case Ragdoll_Blending:
		// The blend between the last two ticks: the last tick moved it by a tick, or less at its end.
		dt := 1 / f32(w.clock.tick_rate)
		before := state
		before.elapsed = max(state.elapsed - dt, 0)
		weight := math.lerp(blend_weight(before), blend_weight(state), alpha)
		blend_from_ragdoll(rd, p, captured_poses(rd, allocator), weight, allocator)
	}
}

// change_state is the only writer of a ragdoll's mode. Leaving or entering Simulated changes the parts: dynamic with
// their joints on, each joint's frame on its parent part taken where the part is now, so the parts start joined; or
// kinematic with their joints off, captured where they are for the blend. The entity's physics is suspended while the
// ragdoll simulates. It suspends and resumes last, since that can move the entity's components, and rd with them.
@(private = "file")
change_state :: proc(w: ^ecs.World, owner: ecs.Entity, rd: ^Ragdoll, to: Ragdoll_State) {
	_, was := rd.state.(Ragdoll_Simulated)
	_, will := to.(Ragdoll_Simulated)
	rd.state = to
	if was == will {
		return
	}
	owner_pose := ecs.get(w, owner, ecs.Transform)^
	for &part in rd.parts[:rd.part_count] {
		if !ecs.is_alive(w, part.entity) {
			continue
		}
		pose := ecs.get(w, part.entity, ecs.Transform)^
		if was {
			local := local_from(owner_pose, pose, 1)
			part.captured = {local.offset, local.rotation}
		}
		if body := ecs.get_write(w, part.entity, physics.Rigid_Body); body != nil {
			body.motion = .Dynamic if will else .Kinematic
		}
		if six := ecs.get_write(w, part.entity, physics.Six_DOF_Joint); six != nil {
			six.joint.enabled = will
			if will && ecs.is_alive(w, six.joint.body_b) {
				other := ecs.get(w, six.joint.body_b, ecs.Transform)^
				six.joint.connected_offset =
					linalg.quaternion_mul_vector3(
						linalg.quaternion_inverse(other.rotation),
						ecs.position_sub(pose.position, other.position),
					) /
					other.scale
			}
		}
	}
	if will {
		ecs.suspend(w, owner, {.Physics})
	} else {
		ecs.resume(w, owner, {.Physics})
	}
}

// follow_ragdoll moves a simulating ragdoll's entity to where its animation best matches the ragdoll: turned about up,
// and placed, so that its parts' joints' places at rest lie over where the parts are, seen from above (a least squares
// fit), at the height of the parts' lowest point. Only the places count, so a ragdoll that lies along its spine keeps
// the spine's heading, whichever side it lies on. A rest pose whose parts are on one vertical line gives no heading, and
// the entity keeps its own. Each part's Local_Transform changes to keep it where it is in the world, so the sync sees
// no move.
@(private = "file")
follow_ragdoll :: proc(w: ^ecs.World, owner: ecs.Entity, rd: ^Ragdoll) {
	pose := ecs.get(w, owner, ecs.Transform)^
	// The parts' places relative to the entity, and their rest places at its scale, along x and z.
	places, rests: [MAX_RAGDOLL_PARTS][2]f32
	center, rest_center: [2]f32
	lowest := max(f32)
	count := 0
	for part in rd.parts[:rd.part_count] {
		if !ecs.is_alive(w, part.entity) {
			continue
		}
		at := ecs.position_sub(ecs.get(w, part.entity, ecs.Transform).position, pose.position)
		rest := part.rest * pose.scale
		places[count], rests[count] = {at.x, at.z}, {rest.x, rest.z}
		center += places[count]
		rest_center += rests[count]
		lowest = min(lowest, lowest_point(w, part.entity, pose.position))
		count += 1
	}
	if count == 0 {
		return
	}
	center /= f32(count)
	rest_center /= f32(count)
	// A turn by yaw about up takes (x, z) to (x cos + z sin, z cos - x sin), so the sum of the dot products of the places
	// with the turned rest places, about their centers, is along * cos + across * sin, which is largest at this yaw.
	along, across: f32
	for k in 0 ..< count {
		q, r := places[k] - center, rests[k] - rest_center
		along += q.x * r.x + q.y * r.y
		across += q.x * r.y - q.y * r.x
	}
	yaw: f32
	if along * along + across * across > 1e-8 {
		yaw = math.atan2(across, along)
	} else {
		forward := linalg.quaternion_mul_vector3(pose.rotation, [3]f32{0, 0, 1})
		yaw = math.atan2(forward.x, forward.z)
	}
	turn := linalg.quaternion_angle_axis_f32(yaw, {0, 1, 0})
	rest_offset := linalg.quaternion_mul_vector3(turn, [3]f32{rest_center.x, 0, rest_center.y})
	move := [3]f32{center.x - rest_offset.x, lowest, center.y - rest_offset.z}
	if linalg.length(move) < FOLLOW_DISTANCE &&
	   abs(linalg.dot(turn, pose.rotation)) > FOLLOW_ANGLE_COS {
		return
	}
	moved := pose
	moved.position = ecs.position_offset(pose.position, move)
	moved.rotation = turn
	ecs.get_write(w, owner, ecs.Transform)^ = moved
	if parent := ecs.get(w, owner, ecs.Parent); parent != nil {
		local := ecs.get_write(w, owner, ecs.Local_Transform)
		parent_pose := ecs.get(w, parent.entity, ecs.Transform)
		if local != nil && parent_pose != nil {
			local^ = local_from(parent_pose^, moved, local.scale)
		}
	}
	for part in rd.parts[:rd.part_count] {
		local :=
			ecs.get_write(w, part.entity, ecs.Local_Transform) if ecs.is_alive(w, part.entity) else nil
		if local != nil {
			local^ = local_from(moved, ecs.get(w, part.entity, ecs.Transform)^, local.scale)
		}
	}
}

// lowest_point is the height of the bottom of a part's capsule above a place.
@(private = "file")
lowest_point :: proc(w: ^ecs.World, part: ecs.Entity, origin: ecs.World_Position) -> f32 {
	pose := ecs.get(w, part, ecs.Transform)^
	c := ecs.get(w, part, physics.Collider)
	at := ecs.position_sub(pose.position, origin)
	if c == nil {
		return at.y
	}
	half := linalg.quaternion_mul_vector3(
		c.rotation,
		[3]f32{0, max(c.height / 2 - c.radius, 0), 0},
	)
	lowest := max(f32)
	for end in ([2][3]f32{c.offset - half, c.offset + half}) {
		lowest = min(
			lowest,
			at.y + linalg.quaternion_mul_vector3(pose.rotation, end * pose.scale).y,
		)
	}
	return lowest - c.radius * max(pose.scale.x, pose.scale.z)
}

// blend_from_ragdoll moves a pose from a ragdoll's, where its parts have poses, toward the pose that it is, by weight.
@(private = "file")
blend_from_ragdoll :: proc(
	rd: ^Ragdoll,
	p: Posed,
	poses: []Part_Pose,
	weight: f32,
	allocator: mem.Allocator,
) {
	from := make([]anim_graph.Joint_Pose, len(p.locals), allocator)
	copy(from, p.locals)
	ragdoll_pose(rd, p.joints, poses, from, allocator)
	anim_graph.blend_layer(from, p.locals, weight, nil)
	copy(p.locals, from)
}

// ragdoll_pose changes a pose to a ragdoll's: each part's joint is at the part's pose, with its scale in the pose, and
// every other joint keeps its pose relative to its parent. poses are the parts' poses in the model, in the ragdoll's
// order.
@(private = "file")
ragdoll_pose :: proc(
	rd: ^Ragdoll,
	joints: []format.Skin_Joint,
	poses: []Part_Pose,
	locals: []anim_graph.Joint_Pose,
	allocator: mem.Allocator,
) {
	posed := model_matrices(joints, locals, allocator)
	part_of := make([]int, len(joints), allocator)
	slice.fill(part_of, -1)
	for part, k in rd.parts[:rd.part_count] {
		part_of[part.joint] = k
	}
	models := make([]matrix[4, 4]f32, len(joints), allocator)
	for j, i in joints {
		parent: matrix[4, 4]f32 = 1 if j.parent < 0 else models[j.parent]
		k := part_of[i]
		if k < 0 {
			l := locals[i]
			models[i] = parent * linalg.matrix4_from_trs_f32(l.translation, l.rotation, l.scale)
			continue
		}
		models[i] = linalg.matrix4_from_trs_f32(
			poses[k].offset,
			poses[k].rotation,
			scale_of(posed[i]),
		)
		locals[i] = pose_of(linalg.matrix4_inverse_f32(parent) * models[i])
	}
}

// captured_poses is where a ragdoll's parts were when its blend began.
@(private = "file")
captured_poses :: proc(rd: ^Ragdoll, allocator: mem.Allocator) -> []Part_Pose {
	poses := make([]Part_Pose, rd.part_count, allocator)
	for part, k in rd.parts[:rd.part_count] {
		poses[k] = part.captured
	}
	return poses
}

// blend_weight eases a blend in and out.
@(private = "file")
blend_weight :: proc(b: Ragdoll_Blending) -> f32 {
	if b.duration <= 0 {
		return 1
	}
	return linalg.smoothstep(f32(0), 1, b.elapsed / b.duration)
}

// bone is the direction and length of a part's capsule in the model at rest: to the joint to, or else the joint's
// first child, or else 2 * radius onward from its parent.
@(private = "file")
bone :: proc(
	joints: []format.Skin_Joint,
	models: []matrix[4, 4]f32,
	joint, to: int,
	radius: f32,
) -> (
	dir: [3]f32,
	length: f32,
) {
	end := to
	if end < 0 {
		for j, i in joints {
			if int(j.parent) == joint {
				end = i
				break
			}
		}
	}
	at := models[joint][3].xyz
	if end >= 0 {
		v := models[end][3].xyz - at
		if l := linalg.length(v); l > 1e-4 {
			return v / l, l
		}
	}
	dir = {0, 1, 0}
	if parent := joints[joint].parent; parent >= 0 {
		v := at - models[parent][3].xyz
		if l := linalg.length(v); l > 1e-4 {
			dir = v / l
		}
	}
	return dir, 2 * radius
}

// joint_named is the index of the skin's joint of a name, or -1.
@(private)
joint_named :: proc(skin: []byte, joints: []format.Skin_Joint, name: string) -> int {
	for j, i in joints {
		if format.blob_string(skin, j.name) == name {
			return i
		}
	}
	return -1
}

// model_matrices is each joint's matrix in the model, from the joints' poses relative to their parents.
@(private)
model_matrices :: proc(
	joints: []format.Skin_Joint,
	locals: []anim_graph.Joint_Pose,
	allocator: mem.Allocator,
) -> []matrix[4, 4]f32 {
	models := make([]matrix[4, 4]f32, len(joints), allocator)
	for j, i in joints {
		l := locals[i]
		local := linalg.matrix4_from_trs_f32(l.translation, l.rotation, l.scale)
		models[i] = local if j.parent < 0 else models[j.parent] * local
	}
	return models
}

// rigid is a matrix's translation and rotation, without its scale.
@(private)
rigid :: proc(m: matrix[4, 4]f32) -> (offset: [3]f32, rotation: quaternion128) {
	return m[3].xyz, pose_of(m).rotation
}

// scale_of is the length of each of a matrix's axes.
@(private)
scale_of :: proc(m: matrix[4, 4]f32) -> [3]f32 {
	return {linalg.length(m[0].xyz), linalg.length(m[1].xyz), linalg.length(m[2].xyz)}
}

// pose_of is a matrix's translation, rotation and scale.
@(private = "file")
pose_of :: proc(m: matrix[4, 4]f32) -> anim_graph.Joint_Pose {
	s := scale_of(m)
	x, y, z := m[0].xyz / s.x, m[1].xyz / s.y, m[2].xyz / s.z
	rotation := linalg.quaternion_from_matrix3_f32(matrix[3, 3]f32{
		x.x, y.x, z.x,
		x.y, y.y, z.y,
		x.z, y.z, z.z,
	})
	return {m[3].xyz, linalg.normalize(rotation), s}
}

// local_from is the Local_Transform that puts a child at a world pose under its parent, with a scale.
@(private)
local_from :: proc(parent, pose: ecs.Transform, scale: [3]f32) -> ecs.Local_Transform {
	inverse := linalg.quaternion_inverse(parent.rotation)
	offset := linalg.quaternion_mul_vector3(
		inverse,
		ecs.position_sub(pose.position, parent.position),
	)
	return {
		offset = offset / parent.scale,
		rotation = linalg.normalize(inverse * pose.rotation),
		scale = scale,
	}
}
