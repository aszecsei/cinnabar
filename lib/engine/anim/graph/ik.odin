package anim_graph

import "core:math"
import "core:math/linalg"

import format "cinnabar:engine/asset/format"

// The inverse kinematics solvers turn a pose's joints, after the graph and its layers made it and before compose, toward
// targets in the model's space that gameplay gives. They read only the pose, the skin's joints and the targets (see
// docs/animation/design.md#inverse-kinematics).

// A length below this, in meters, is none: a bone, a distance to a target, or a bend.
@(private = "file")
IK_EPSILON :: 1e-6
// A ground whose normal's y is below this is a wall, which a foot does not stand on.
@(private = "file")
MIN_GROUND_NORMAL :: 0.1
// The most joints between a joint and its skin's root, as find_root takes them.
@(private = "file")
MAX_DEPTH :: 64

// Ik_Target is what gameplay gives an inverse kinematics goal, in the model's space.
Ik_Target :: struct {
	// A two-bone goal's point for its end joint to reach, a look-at's point to look at, or a point on a foot's ground.
	position:  [3]f32,
	// A two-bone goal's direction that its middle joint bends toward, or zero to bend as the pose does. A foot's
	// ground's normal, or zero for up. A look-at reads none.
	direction: [3]f32,
	// From 0, the pose as the graph made it, to 1, the goal solved.
	weight:    f32,
}

// Ik_Chain is one of a graph's inverse kinematics goals with its joints found in a skin, which ik_chains makes for
// present.
Ik_Chain :: struct {
	kind:        format.Animation_Graph_Ik_Kind,
	// Two_Bone and Foot: the root, middle and end joints, each an ancestor of the next. Look_At: the joint, then -1.
	// Where the skin does not have a joint, or a chain's joints are not one, they are all -1, and the goal is left out.
	joints:      [3]int,
	// Two_Bone and Foot: the direction in the model's space that the middle joint bends toward where the pose does not
	// bend the chain. Look_At: the axis, in the joint's own space, that it looks along. A unit vector.
	axis:        [3]f32,
	// Look_At: the largest turn from the pose, in radians.
	limit:       f32,
	// Foot: the end joint's height over the ground when the foot stands on it, in meters.
	foot_height: f32,
}

// ik_chains finds each of a graph's inverse kinematics goals' joints in a skin by their names, into chains, one for
// each goal, and gives the pelvis joint, or -1. A look-at's axis is the direction that it looks along at rest, in its
// joint's own space. The joints are the skin's, parents first, with their names in skin_data.
ik_chains :: proc(
	g: ^Graph,
	skin_data: []byte,
	joints: []format.Skin_Joint,
	chains: []Ik_Chain,
) -> (
	pelvis: int,
) {
	for goal, i in format.animation_graph_ik(g.data, g.blob) {
		c := Ik_Chain {
			kind        = goal.kind,
			joints      = {-1, -1, -1},
			axis        = linalg.normalize(goal.direction),
			limit       = goal.limit,
			foot_height = goal.foot_height,
		}
		found := [3]int {
			find_joint(skin_data, joints, format.blob_string(g.data, goal.joints[0])),
			find_joint(skin_data, joints, format.blob_string(g.data, goal.joints[1])),
			find_joint(skin_data, joints, format.blob_string(g.data, goal.joints[2])),
		}
		switch goal.kind {
		case .Two_Bone, .Foot:
			if is_chain(joints, found) {
				c.joints = found
			}
		case .Look_At:
			if found[0] >= 0 {
				c.joints[0] = found[0]
				c.axis = linalg.normalize(
					linalg.quaternion_mul_vector3(conj(rest_rotation(joints, found[0])), c.axis),
				)
			}
		}
		chains[i] = c
	}
	return find_joint(skin_data, joints, format.blob_string(g.data, g.blob.pelvis))
}

// find_joint is a skin's joint by its name, or -1.
find_joint :: proc(skin_data: []byte, joints: []format.Skin_Joint, name: string) -> int {
	if name == "" {
		return -1
	}
	for j, i in joints {
		if format.blob_string(skin_data, j.name) == name {
			return i
		}
	}
	return -1
}

// is_chain reports whether three joints are a chain: each found, and each an ancestor of the next.
is_chain :: proc(joints: []format.Skin_Joint, chain: [3]int) -> bool {
	descends :: proc(joints: []format.Skin_Joint, joint, ancestor: int) -> bool {
		for j := int(joints[joint].parent); j >= 0; j = int(joints[j].parent) {
			if j == ancestor {
				return true
			}
		}
		return false
	}
	return(
		chain[0] >= 0 &&
		chain[1] >= 0 &&
		chain[2] >= 0 &&
		descends(joints, chain[1], chain[0]) &&
		descends(joints, chain[2], chain[1]) \
	)
}

// lerp_target is a target between its two ticks', by alpha. A target that weighs nothing takes the other's point and
// direction, so a goal that starts or stops fades where it is.
lerp_target :: proc(previous, current: Ik_Target, alpha: f32) -> Ik_Target {
	a, b := previous, current
	if a.weight <= 0 {
		a.position, a.direction = b.position, b.direction
	}
	if b.weight <= 0 {
		b.position, b.direction = a.position, a.direction
	}
	return {
		linalg.lerp(a.position, b.position, alpha),
		linalg.lerp(a.direction, b.direction, alpha),
		a.weight + (b.weight - a.weight) * alpha,
	}
}

// solve_ik turns a pose's joints toward the targets of a graph's inverse kinematics goals, one target for each goal:
// first the feet with the pelvis, and then the other goals in the graph's order, so a look-at sees the body where the
// feet put it. A goal whose target weighs nothing, or whose joints the skin does not have, changes nothing.
solve_ik :: proc(
	g: ^Graph,
	joints: []format.Skin_Joint,
	targets: []Ik_Target,
	locals: []Joint_Pose,
) {
	place_feet(g, joints, targets, locals)
	for c, i in g.ik {
		if i >= len(targets) || targets[i].weight <= 0 || c.joints[0] < 0 {
			continue
		}
		t := targets[i]
		switch c.kind {
		case .Two_Bone:
			two_bone(joints, locals, c.joints, t.position, t.direction, c.axis, t.weight)
		case .Look_At:
			look_at(joints, locals, c.joints[0], c.axis, c.limit, t.position, t.weight)
		case .Foot:
		}
	}
}

// place_feet stands each foot on the plane of its ground, which its target gives by a point and a normal. The foot keeps
// its height over the model's ground, y = 0, over the plane under its end joint, and its end joint stays at least its
// foot height over the plane. The pelvis first moves up or down by the smallest of the feet's moves, each by its weight,
// so the lowest foot reaches its ground, and the others bend their legs. Each leg is then a two-bone chain that bends as
// its pose does, and its end keeps its turn.
@(private = "file")
place_feet :: proc(
	g: ^Graph,
	joints: []format.Skin_Joint,
	targets: []Ik_Target,
	locals: []Joint_Pose,
) {
	goals: [format.MAX_ANIMATION_GRAPH_IK][3]f32
	placed: [format.MAX_ANIMATION_GRAPH_IK]bool
	shift: Maybe(f32)
	for c, i in g.ik {
		if c.kind != .Foot ||
		   c.joints[0] < 0 ||
		   i >= len(targets) ||
		   i >= len(goals) ||
		   targets[i].weight <= 0 {
			continue
		}
		t := targets[i]
		normal := [3]f32{0, 1, 0}
		if linalg.length2(t.direction) > IK_EPSILON * IK_EPSILON {
			normal = linalg.normalize(t.direction)
		}
		if normal.y < MIN_GROUND_NORMAL {
			continue
		}
		end := model_pose(joints, locals, c.joints[2]).translation
		ground :=
			t.position.y -
			(normal.x * (end.x - t.position.x) + normal.z * (end.z - t.position.z)) / normal.y
		goals[i] = {end.x, ground + max(end.y, c.foot_height), end.z}
		placed[i] = true
		move := (goals[i].y - end.y) * min(t.weight, 1)
		shift = min(shift.? or_else move, move)
	}
	if move, moved := shift.?; moved && g.pelvis >= 0 && g.pelvis < len(locals) && move != 0 {
		parent := Joint_Pose {
			rotation = 1,
			scale    = 1,
		}
		if p := int(joints[g.pelvis].parent); p >= 0 {
			parent = model_pose(joints, locals, p)
		}
		locals[g.pelvis].translation +=
			linalg.quaternion_mul_vector3(conj(parent.rotation), [3]f32{0, move, 0}) / parent.scale
	}
	for c, i in g.ik {
		if i < len(placed) && placed[i] {
			two_bone(joints, locals, c.joints, goals[i], {}, c.axis, targets[i].weight)
		}
	}
}

// two_bone turns a chain of a root, a middle and an end joint so that its end reaches a target in the model's space,
// or comes as near as the chain reaches: straight toward the target past its length, and folded short of what its
// bones' difference reaches. The middle joint bends toward pole; where pole is zero, the way that the pose bends the
// chain; and where the pose is straight, toward fallback. The end keeps its turn in the model's space. The joints turn
// by weight, from 0, the pose, to 1, solved.
two_bone :: proc(
	joints: []format.Skin_Joint,
	locals: []Joint_Pose,
	chain: [3]int,
	target, pole, fallback: [3]f32,
	weight: f32,
) {
	if weight <= 0 {
		return
	}
	root, middle, end := chain[0], chain[1], chain[2]
	a := model_pose(joints, locals, root)
	b := model_pose(joints, locals, middle)
	c := model_pose(joints, locals, end)
	upper, lower := b.translation - a.translation, c.translation - b.translation
	upper_length, lower_length := linalg.length(upper), linalg.length(lower)
	to_target := target - a.translation
	distance := linalg.length(to_target)
	if upper_length < IK_EPSILON || lower_length < IK_EPSILON || distance < IK_EPSILON {
		return
	}
	reach := clamp(distance, abs(upper_length - lower_length), upper_length + lower_length)
	direction := to_target / distance

	bend := pole
	if linalg.length(bend) < IK_EPSILON {
		along := c.translation - a.translation
		bend = upper - along * (linalg.dot(upper, along) / max(linalg.length2(along), IK_EPSILON))
		if linalg.length(bend) < upper_length * 1e-3 {
			bend = fallback
		}
	}
	side := bend - direction * linalg.dot(bend, direction)
	if linalg.length(side) < IK_EPSILON {
		side = perpendicular(direction)
	}
	side = linalg.normalize(side)

	// The middle joint is where the circles of the two bones' lengths about the root and the end's new place meet.
	along_root :=
		(upper_length * upper_length - lower_length * lower_length + reach * reach) / (2 * reach)
	height := math.sqrt(max(upper_length * upper_length - along_root * along_root, 0))
	new_middle := a.translation + direction * along_root + side * height
	new_end := a.translation + direction * reach

	original := [3]quaternion128 {
		locals[root].rotation,
		locals[middle].rotation,
		locals[end].rotation,
	}
	root_turn := rotation_between(upper, new_middle - a.translation)
	turn_joint(joints, locals, root, root_turn)
	turn_joint(
		joints,
		locals,
		middle,
		rotation_between(linalg.quaternion_mul_vector3(root_turn, lower), new_end - new_middle),
	)
	end_parent := model_pose(joints, locals, int(joints[end].parent)).rotation
	locals[end].rotation = linalg.normalize(conj(end_parent) * c.rotation)
	if weight < 1 {
		for joint, i in chain {
			locals[joint].rotation = linalg.normalize(
				linalg.quaternion_slerp_f32(original[i], locals[joint].rotation, weight),
			)
		}
	}
}

// look_at turns a joint so that its axis, in its own space, points at a target in the model's space, by at most limit
// radians from the pose, and by weight of that turn, from 0 to 1. A target straight behind turns it about the model's up.
look_at :: proc(
	joints: []format.Skin_Joint,
	locals: []Joint_Pose,
	joint: int,
	axis: [3]f32,
	limit: f32,
	target: [3]f32,
	weight: f32,
) {
	if weight <= 0 {
		return
	}
	m := model_pose(joints, locals, joint)
	from := linalg.normalize(linalg.quaternion_mul_vector3(m.rotation, axis))
	to := target - m.translation
	if linalg.length(to) < IK_EPSILON {
		return
	}
	to = linalg.normalize(to)
	angle := math.acos(clamp(linalg.dot(from, to), -1, 1))
	if angle < IK_EPSILON {
		return
	}
	turn_axis := linalg.cross(from, to)
	if linalg.length(turn_axis) < IK_EPSILON {
		turn_axis = perpendicular(from)
	}
	turn := linalg.quaternion_angle_axis_f32(
		min(angle, limit) * min(weight, 1),
		linalg.normalize(turn_axis),
	)
	turn_joint(joints, locals, joint, turn)
}

// model_pose is a joint's pose in the model's space, from the poses of it and its ancestors relative to their parents.
// A parent's scale scales its children's translations and does not shear them, so it is compose's pose where the
// joints scale uniformly. Without a joint, it is the model's origin.
@(private)
model_pose :: proc(joints: []format.Skin_Joint, locals: []Joint_Pose, joint: int) -> Joint_Pose {
	chain: [MAX_DEPTH]int
	count := 0
	for j := joint; j >= 0 && count < len(chain); j = int(joints[j].parent) {
		chain[count] = j
		count += 1
	}
	pose := Joint_Pose {
		rotation = 1,
		scale    = 1,
	}
	for k := count - 1; k >= 0; k -= 1 {
		l := locals[chain[k]]
		pose = {
			pose.translation +
			linalg.quaternion_mul_vector3(pose.rotation, l.translation * pose.scale),
			pose.rotation * l.rotation,
			pose.scale * l.scale,
		}
	}
	return pose
}

// rest_rotation is a joint's turn in the model's space at rest.
@(private = "file")
rest_rotation :: proc(joints: []format.Skin_Joint, joint: int) -> quaternion128 {
	rotation: quaternion128 = 1
	for j := joint; j >= 0; j = int(joints[j].parent) {
		r := joints[j].rotation
		rotation = quaternion(real = r.w, imag = r.x, jmag = r.y, kmag = r.z) * rotation
	}
	return linalg.normalize(rotation)
}

// turn_joint turns a joint by a turn in the model's space: its turn relative to its parent becomes the one that, under
// its parent's, turns it by that much.
@(private = "file")
turn_joint :: proc(
	joints: []format.Skin_Joint,
	locals: []Joint_Pose,
	joint: int,
	turn: quaternion128,
) {
	parent := model_pose(joints, locals, int(joints[joint].parent)).rotation
	l := &locals[joint]
	l.rotation = linalg.normalize(conj(parent) * turn * parent * l.rotation)
}

// rotation_between is the shortest turn from one direction to another. Opposite directions turn about any axis
// across them.
@(private = "file")
rotation_between :: proc(from, to: [3]f32) -> quaternion128 {
	a, b := linalg.normalize(from), linalg.normalize(to)
	d := linalg.dot(a, b)
	if d < -1 + 1e-6 {
		return linalg.quaternion_angle_axis_f32(math.PI, perpendicular(a))
	}
	axis := linalg.cross(a, b)
	q := quaternion(real = 1 + d, imag = axis.x, jmag = axis.y, kmag = axis.z)
	return linalg.normalize(q)
}

// perpendicular is a unit vector across a unit direction: the model's up where it is not along the direction, so a
// turn about it is a turn about up, and otherwise x.
@(private = "file")
perpendicular :: proc(direction: [3]f32) -> [3]f32 {
	for axis in ([2][3]f32{{0, 1, 0}, {1, 0, 0}}) {
		across := axis - direction * linalg.dot(axis, direction)
		if linalg.length(across) > 1e-3 {
			return linalg.normalize(across)
		}
	}
	return {0, 0, 1}
}
