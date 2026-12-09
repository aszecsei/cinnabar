package anim_graph

import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:testing"

import format "cinnabar:engine/asset/format"

@(private = "file")
NAMES :: "hipsthighshinanklehead"

// legs is a skin of hips 1 m up, two legs under them 0.1 m to each side, each a thigh, a shin and an ankle 0.5 m apart
// and straight down, and a head 0.5 m over the hips. The head turns by head_turn about y at rest. The second leg's
// names are the first's.
@(private = "file")
legs :: proc(head_turn: f32 = 0) -> []format.Skin_Joint {
	q := linalg.quaternion_angle_axis_f32(head_turn, {0, 1, 0})
	joints := make([]format.Skin_Joint, 8, context.temp_allocator)
	joints[0] = {
		parent      = -1,
		translation = {0, 1, 0},
		name        = {0, 4},
	}
	joints[1] = {
		parent      = 0,
		translation = {0.1, 0, 0},
		name        = {4, 5},
	}
	joints[2] = {
		parent      = 1,
		translation = {0, -0.5, 0},
		name        = {9, 4},
	}
	joints[3] = {
		parent      = 2,
		translation = {0, -0.5, 0},
		name        = {13, 5},
	}
	joints[4] = {
		parent      = 0,
		translation = {0, 0.5, 0},
		rotation    = {imag(q), jmag(q), kmag(q), real(q)},
		name        = {18, 4},
	}
	joints[5] = {
		parent      = 0,
		translation = {-0.1, 0, 0},
		name        = {4, 5},
	}
	joints[6] = {
		parent      = 5,
		translation = {0, -0.5, 0},
		name        = {9, 4},
	}
	joints[7] = {
		parent      = 6,
		translation = {0, -0.5, 0},
		name        = {13, 5},
	}
	for &j, i in joints {
		if i != 4 {
			j.rotation = {0, 0, 0, 1}
		}
		j.scale = 1
		j.inverse_bind = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}}
	}
	return joints
}

@(private = "file")
rest_of :: proc(joints: []format.Skin_Joint) -> []Joint_Pose {
	locals := make([]Joint_Pose, len(joints), context.temp_allocator)
	rest_pose(joints, locals)
	return locals
}

// models is each joint's matrix in the model's space, as compose gives it.
@(private = "file")
models :: proc(joints: []format.Skin_Joint, locals: []Joint_Pose) -> []matrix[4, 4]f32 {
	m := make([]matrix[4, 4]f32, len(joints), context.temp_allocator)
	palette := make([][3][4]f32, len(joints), context.temp_allocator)
	compose(joints, locals, m, palette)
	return m
}

@(private = "file")
place :: proc(m: matrix[4, 4]f32) -> [3]f32 {
	return m[3].xyz
}

@(private = "file")
close :: proc(a, b: [3]f32, tolerance: f32 = 1e-4) -> bool {
	return linalg.length(a - b) < tolerance
}

@(test)
two_bone_reaches_a_target_in_its_length_and_straightens_toward_one_past_it :: proc(t: ^testing.T) {
	Case :: struct {
		target, pole, end: [3]f32,
		// The side of the line from the thigh to the end that the knee is on, along z.
		knee:              f32,
	}
	cases := []Case {
		// In reach, bent toward the pole.
		{target = {0.1, 0.4, 0.3}, pole = {0, 0, 1}, end = {0.1, 0.4, 0.3}, knee = 1},
		{target = {0.1, 0.4, 0.3}, pole = {0, 0, -1}, end = {0.1, 0.4, 0.3}, knee = -1},
		// The pose is straight, so without a pole the knee bends toward the fallback, +z.
		{target = {0.1, 0.3, 0}, end = {0.1, 0.3, 0}, knee = 1},
		// Near the thigh, folded.
		{target = {0.1, 0.9, 0}, pole = {0, 0, 1}, end = {0.1, 0.9, 0}, knee = 1},
		// Past the chain's 1 m, straight toward the target.
		{target = {0.1, 1, 3}, pole = {0, 1, 0}, end = {0.1, 1, 1}, knee = 0},
	}
	joints := legs()
	for c in cases {
		locals := rest_of(joints)
		two_bone(joints, locals, {1, 2, 3}, c.target, c.pole, {0, 0, 1}, 1)
		m := models(joints, locals)
		testing.expectf(
			t,
			close(place(m[3]), c.end),
			"the end is at %v, not %v",
			place(m[3]),
			c.end,
		)
		// The bones keep their lengths.
		testing.expect(t, abs(linalg.length(place(m[2]) - place(m[1])) - 0.5) < 1e-4)
		testing.expect(t, abs(linalg.length(place(m[3]) - place(m[2])) - 0.5) < 1e-4)
		line := linalg.normalize(place(m[3]) - place(m[1]))
		offset := place(m[2]) - place(m[1])
		side := (offset - line * linalg.dot(offset, line)).z
		testing.expectf(
			t,
			c.knee == 0 ? abs(side) < 1e-3 : side * c.knee > 0.01,
			"the knee is %v off the line along z, for %v",
			side,
			c.target,
		)
		// The end keeps its turn in the model's space.
		testing.expect(
			t,
			close(m[3][0].xyz, {1, 0, 0}) &&
			close(m[3][1].xyz, {0, 1, 0}) &&
			close(m[3][2].xyz, {0, 0, 1}),
		)
	}
}

@(test)
two_bone_turns_its_joints_by_its_weight :: proc(t: ^testing.T) {
	joints := legs()
	target := [3]f32{0.1, 0.4, 0.3}
	solved := rest_of(joints)
	two_bone(joints, solved, {1, 2, 3}, target, {0, 0, 1}, {0, 0, 1}, 1)

	still := rest_of(joints)
	two_bone(joints, still, {1, 2, 3}, target, {0, 0, 1}, {0, 0, 1}, 0)
	for p, i in still {
		testing.expectf(t, p == rest_of(joints)[i], "weight 0 turned joint %d", i)
	}

	half := rest_of(joints)
	two_bone(joints, half, {1, 2, 3}, target, {0, 0, 1}, {0, 0, 1}, 0.5)
	for joint in ([]int{1, 2}) {
		// Each joint turns halfway from its rest, which turns nothing, to its solved turn.
		full := 2 * math.acos(min(abs(real(solved[joint].rotation)), 1))
		partial := 2 * math.acos(min(abs(real(half[joint].rotation)), 1))
		testing.expectf(
			t,
			full > 0.1 && abs(partial - full / 2) < 1e-3,
			"joint %d turns %v of %v",
			joint,
			partial,
			full,
		)
	}
}

@(test)
look_at_turns_toward_its_target_by_its_weight_within_its_limit :: proc(t: ^testing.T) {
	Case :: struct {
		target:        [3]f32,
		limit, weight: f32,
		// The direction that the head looks along after, which starts along +z.
		look:          [3]f32,
	}
	diagonal := linalg.normalize([3]f32{1, 0, 1})
	cases := []Case {
		{target = {1, 1.5, 1}, limit = math.PI, weight = 1, look = diagonal},
		{
			target = {1, 1.5, 1},
			limit = math.PI / 6,
			weight = 1,
			look = {math.sin(f32(math.PI / 6)), 0, math.cos(f32(math.PI / 6))},
		},
		{
			target = {1, 1.5, 1},
			limit = math.PI,
			weight = 0.5,
			look = {math.sin(f32(math.PI / 8)), 0, math.cos(f32(math.PI / 8))},
		},
		{target = {1, 1.5, 1}, limit = math.PI, weight = 0, look = {0, 0, 1}},
		// Straight behind, it turns about up as far as its limit.
		{target = {0, 1.5, -1}, limit = math.PI / 2, weight = 1, look = {1, 0, 0}},
	}
	joints := legs()
	for c in cases {
		locals := rest_of(joints)
		look_at(joints, locals, 4, {0, 0, 1}, c.limit, c.target, c.weight)
		look := linalg.normalize((models(joints, locals)[4] * [4]f32{0, 0, 1, 0}).xyz)
		// About up, either way round is the shortest.
		if c.target.z < 0 {
			look.x = abs(look.x)
		}
		testing.expectf(t, close(look, c.look), "it looks along %v, not %v", look, c.look)
	}
}

@(test)
feet_stand_on_their_ground_and_the_pelvis_moves_for_the_lowest :: proc(t: ^testing.T) {
	joints := legs()
	locals := rest_of(joints)
	g := Graph {
		ik     = {
			{kind = .Foot, joints = {1, 2, 3}, axis = {0, 0, 1}},
			{kind = .Foot, joints = {5, 6, 7}, axis = {0, 0, 1}},
		},
		pelvis = 0,
	}
	targets := []Ik_Target {
		// Flat ground 0.2 m up.
		{position = {0.1, 0.2, 0}, direction = {0, 1, 0}, weight = 1},
		// Ground that falls toward -z, 0.1 m down under the foot, though its point is elsewhere.
		{position = {-0.1, 0, 0.2}, direction = {0, 1, -0.5}, weight = 1},
	}
	solve_ik(&g, joints, targets, locals)
	m := models(joints, locals)
	testing.expectf(t, close(place(m[0]), {0, 0.9, 0}), "the hips are at %v", place(m[0]))
	testing.expectf(t, close(place(m[3]), {0.1, 0.2, 0}), "the first foot is at %v", place(m[3]))
	testing.expectf(
		t,
		close(place(m[7]), {-0.1, -0.1, 0}),
		"the second foot is at %v",
		place(m[7]),
	)
}

@(test)
ik_chains_find_their_joints_and_a_look_ats_axis_at_rest :: proc(t: ^testing.T) {
	joints := legs(math.PI / 2)
	ik := []format.Animation_Graph_Ik_Contents {
		{name = "foot", kind = .Foot, joints = {"thigh", "shin", "ankle"}, direction = {0, 0, 1}},
		{
			name = "gaze",
			kind = .Look_At,
			joints = {"head", "", ""},
			direction = {0, 0, 1},
			limit = 1,
		},
		// Not a chain: the ankle is not the thigh's ancestor.
		{
			name = "reversed",
			kind = .Two_Bone,
			joints = {"ankle", "shin", "thigh"},
			direction = {0, 0, 1},
		},
		{name = "missing", kind = .Look_At, joints = {"tail", "", ""}, direction = {0, 0, 1}},
	}
	states := []format.Animation_Graph_State_Contents {
		{
			name = "s",
			parameter = format.ANIMATION_GRAPH_NONE,
			points = {{clip = 0}},
			speed = 1,
			enter_event = format.ANIMATION_GRAPH_NONE,
			exit_event = format.ANIMATION_GRAPH_NONE,
		},
	}
	clips := []format.Animation_Graph_Clip_Contents{{name = "c"}}
	bytes := format.animation_graph_write(
		{clips = clips, states = states, ik = ik, pelvis = "hips"},
		context.temp_allocator,
	)
	data, _ := mem.alloc_bytes(len(bytes), format.BLOB_ALIGN, context.temp_allocator)
	copy(data, bytes)
	blob, ok := format.animation_graph_view(data)
	testing.expect(t, ok)
	if !ok {
		return
	}
	g := Graph {
		data = data,
		blob = blob,
	}
	chains := make([]Ik_Chain, len(ik), context.temp_allocator)
	names := NAMES
	pelvis := ik_chains(&g, transmute([]byte)names, joints, chains)
	testing.expect_value(t, pelvis, 0)
	// The first of two joints of a name.
	testing.expect_value(t, chains[0].joints, [3]int{1, 2, 3})
	testing.expect_value(t, chains[1].joints, [3]int{4, -1, -1})
	testing.expect_value(t, chains[2].joints, [3]int{-1, -1, -1})
	testing.expect_value(t, chains[3].joints, [3]int{-1, -1, -1})
	// The head turns a quarter about y at rest, so it looks along the model's +z by its own -x.
	testing.expectf(
		t,
		close(chains[1].axis, {-1, 0, 0}),
		"the head looks along %v",
		chains[1].axis,
	)
}
