package anim

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:testing"

import format "cinnabar:engine/asset/format"
import "cinnabar:engine/ecs"
import "cinnabar:engine/physics"
import "cinnabar:engine/script"

@(private = "file")
BODY_SKIN :: "55555555555555555555555555555555"
@(private = "file")
STAND :: "66666666666666666666666666666666"
@(private = "file")
BODY_GRAPH :: "77777777777777777777777777777777"

// The body skin's joints, at rest: a root at the feet, a hip 1 m above it, a spine and a head above the hip, and two
// legs of a thigh, a shin and a foot below it. Each joint's rest pose is a translation from its parent.
@(private = "file")
BODY_JOINTS :: [?]struct {
	name:   string,
	parent: i32,
	offset: [3]f32,
} {
	{"Root", -1, {0, 0, 0}},
	{"Hip", 0, {0, 1, 0}},
	{"Spine", 1, {0, 0.4, 0}},
	{"Head", 2, {0, 0.35, 0}},
	{"ThighL", 1, {0.15, 0, 0}},
	{"ShinL", 4, {0, -0.45, 0}},
	{"FootL", 5, {0, -0.45, 0}},
	{"ThighR", 1, {-0.15, 0, 0}},
	{"ShinR", 7, {0, -0.45, 0}},
	{"FootR", 8, {0, -0.45, 0}},
}

// A ragdoll of seven parts: the hip, the spine, the head, and each thigh and shin. The feet have none.
@(private = "file")
BODY_PARTS :: [?]Ragdoll_Part_Desc {
	{joint = "Hip", radius = 0.12, swing = 0.5, twist = 0.25},
	{joint = "Spine", radius = 0.1, swing = 0.5, twist = 0.25},
	{joint = "Head", radius = 0.1, swing = 0.5, twist = 0.25},
	{joint = "ThighL", radius = 0.06, swing = 0.5, twist = 0.25},
	{joint = "ShinL", radius = 0.05, swing = 0.5, twist = 0.25},
	{joint = "ThighR", radius = 0.06, swing = 0.5, twist = 0.25},
	{joint = "ShinR", radius = 0.05, swing = 0.5, twist = 0.25},
}

// The physics layer that the tests' parts are on, which ignores itself.
@(private = "file")
PARTS_LAYER :: 1

// body_setup is setup with the body skin and a clip that stands at rest, a ground whose top is at y = 0, and a layer
// for the parts that does not collide with itself.
@(private = "file")
body_setup :: proc(t: ^testing.T, backend: Backend, scripts := false) -> ^Fixture {
	f := setup(t, scripts, backend)
	joints: [len(BODY_JOINTS)]format.Skin_Joint_Entry
	places: [len(BODY_JOINTS)][3]f32
	for j, i in BODY_JOINTS {
		places[i] = j.offset if j.parent < 0 else places[j.parent] + j.offset
		p := places[i]
		joints[i] = {
			name         = j.name,
			parent       = j.parent,
			inverse_bind = {{1, 0, 0, -p.x}, {0, 1, 0, -p.y}, {0, 0, 1, -p.z}},
			translation  = j.offset,
			rotation     = {0, 0, 0, 1},
			scale        = 1,
			sphere       = {0, 0, 0, 0.2},
		}
	}
	write_blob(
		t,
		f,
		BODY_SKIN,
		format.skin_write(
			{guid = guid(BODY_SKIN), key = 11, joints = joints[:]},
			context.temp_allocator,
		),
	)
	write_blob(
		t,
		f,
		STAND,
		format.animation_write(
			{
				guid = guid(STAND),
				key = 12,
				skin = guid(BODY_SKIN),
				joint_count = len(BODY_JOINTS),
				duration = 1,
				channels = {
					{
						joint = 1,
						path = .Translation,
						interpolation = .Linear,
						first_key = 0,
						key_count = 1,
						first_value = 0,
					},
				},
				times = {0},
				values = {0, 1, 0},
			},
			context.temp_allocator,
		),
	)
	layers := physics.default_layers()
	physics.add_layer(&layers, "Ragdoll")
	physics.ignore(&layers, PARTS_LAYER, PARTS_LAYER)
	physics.set_layers(&f.physics, layers)
	ground := ecs.spawn(&f.world)
	pose := ecs.TRANSFORM_IDENTITY
	pose.position = ecs.position_from_meters({0, -0.5, 0})
	ecs.add(&f.world, ground, pose)
	c := physics.DEFAULT_COLLIDER
	c.size = {20, 1, 20}
	ecs.add(&f.world, ground, c)
	return f
}

// body spawns an entity that stands at rest on the body skin, with its feet height meters up, and makes its ragdoll in
// the frame after.
@(private = "file")
body :: proc(t: ^testing.T, f: ^Fixture, height: f64) -> ecs.Entity {
	a := DEFAULT_ANIMATOR
	a.clip = guid(STAND)
	e := spawn(f, a)
	ecs.get_write(&f.world, e, ecs.Transform).position = ecs.position_from_meters({0, height, 0})
	frame(f, 1)
	parts := BODY_PARTS
	err, at := build_ragdoll(&f.animation, &f.world, e, parts[:], PARTS_LAYER)
	testing.expectf(t, err == .None, "the ragdoll builds: %v at %d", err, at)
	return e
}

@(private = "file")
part_of :: proc(f: ^Fixture, e: ecs.Entity, joint: string) -> ecs.Entity {
	return ragdoll_part(&f.animation, &f.world, e, joint)
}

@(private = "file")
place :: proc(f: ^Fixture, e: ecs.Entity) -> [3]f64 {
	return ecs.position_to_meters(ecs.get(&f.world, e, ecs.Transform).position)
}

@(private = "file")
near_place :: proc(a, b: [3]f64) -> bool {
	d := a - b
	return linalg.length(d) < 1e-4
}

// A ragdoll built from a skeleton has a capsule for each part along its bone, each joined to its nearest ancestor's
// part, and its parts follow the animation's pose. When it simulates, it falls onto the ground and comes to rest there,
// its parts joined. The fall is the solver's, so the checks leave wide margins: the hip ends lower than it stood and
// above the ground, each joint holds its part within a few centimeters, and every part sleeps within ten seconds,
// which Jolt reaches in a few.
@(test)
a_ragdoll_built_from_a_skeleton_falls_and_rests :: proc(t: ^testing.T) {
	f := body_setup(t, .Jolt)
	defer teardown(t, f)
	e := body(t, f, 1)
	frame(f, 1)

	hip, spine, head := part_of(f, e, "Hip"), part_of(f, e, "Spine"), part_of(f, e, "Head")
	thigh, shin := part_of(f, e, "ThighL"), part_of(f, e, "ShinL")
	testing.expect(t, hip != 0 && spine != 0 && head != 0 && thigh != 0 && shin != 0)
	testing.expect_value(t, part_of(f, e, "FootL"), 0)
	testing.expect(
		t,
		ecs.get(&f.world, hip, physics.Six_DOF_Joint) == nil,
		"the root part is free",
	)
	parents := [][2]ecs.Entity{{spine, hip}, {head, spine}, {thigh, hip}, {shin, thigh}}
	for pair in parents {
		joint := ecs.get(&f.world, pair[0], physics.Six_DOF_Joint)
		testing.expect(
			t,
			joint != nil && joint.joint.body_b == pair[1],
			"each part joins its parent's",
		)
	}
	lengths := [][2]f32 {
		{f32(ecs.get(&f.world, hip, physics.Collider).height), 0.4},
		{f32(ecs.get(&f.world, thigh, physics.Collider).height), 0.45},
		// The head has no child: its capsule is two radii long.
		{f32(ecs.get(&f.world, head, physics.Collider).height), 0.2},
	}
	for l in lengths {
		testing.expectf(t, near(l[0], l[1]), "a capsule runs along its bone: %v", l)
	}
	testing.expect(t, near_place(place(f, hip), {0, 2, 0}), "the hip's part is at the hip")
	testing.expect(t, near_place(place(f, shin), {0.15, 1.55, 0}), "the shin's part at the shin")
	testing.expect_value(
		t,
		ecs.get(&f.world, hip, physics.Physics_Body).motion,
		physics.Motion.Kinematic,
	)

	testing.expect(t, simulate_ragdoll(&f.world, e))
	testing.expect(
		t,
		ecs.suspended(&f.world, e, .Physics),
		"the entity's own physics is suspended",
	)
	parts := ecs.get(&f.world, e, Ragdoll).parts
	count := int(ecs.get(&f.world, e, Ragdoll).part_count)
	rested := false
	for _ in 0 ..< int(10 * f.world.clock.tick_rate) {
		frame(f, 1)
		rested = true
		for part in parts[:count] {
			rested &&= ecs.get(&f.world, part.entity, physics.Physics_Body).asleep
		}
		if rested {
			break
		}
	}
	testing.expect(t, rested, "the ragdoll comes to rest")
	testing.expect_value(
		t,
		ecs.get(&f.world, hip, physics.Physics_Body).motion,
		physics.Motion.Dynamic,
	)
	height := place(f, hip).y
	testing.expectf(t, height < 1.5 && height > -0.1, "the hip fell onto the ground: %v", height)
	for pair in parents {
		joint := ecs.get(&f.world, pair[0], physics.Six_DOF_Joint)
		other := ecs.get(&f.world, pair[1], ecs.Transform)^
		on_parent := ecs.position_offset(
			other.position,
			linalg.quaternion_mul_vector3(
				other.rotation,
				joint.joint.connected_offset * other.scale,
			),
		)
		gap := linalg.length(
			ecs.position_sub(ecs.get(&f.world, pair[0], ecs.Transform).position, on_parent),
		)
		testing.expectf(t, gap < 0.05, "the joints hold the parts together: %v", gap)
	}
}

// A ragdoll's parts follow its joints while it animates. While it simulates, the parts pose their joints, and the
// entity moves and turns to where its animation best matches them, at their lowest point. A blend moves the pose from
// where they were back to the animation, which then poses the entity again where the ragdoll lay. The null backend
// moves no body, so the parts are where the test puts them.
@(test)
a_ragdoll_poses_its_skin_and_blends_back_to_the_animation :: proc(t: ^testing.T) {
	f := body_setup(t, .Null)
	defer teardown(t, f)
	e := body(t, f, 0)
	hip, shin := part_of(f, e, "Hip"), part_of(f, e, "ShinL")
	// The skin's joints, posed: a palette entry's translation is where the joint is less its place at rest.
	moved :: proc(f: ^Fixture, e: ecs.Entity, joint: int) -> [3]f32 {
		for pose in present(&f.animation, &f.world, f.platform.frame_allocator) {
			if pose.entity == e {
				m := pose.palette[joint]
				return {m[0][3], m[1][3], m[2][3]}
			}
		}
		return {max(f32), 0, 0}
	}
	HIP :: 1
	FOOT :: 6

	// It walks 1 m along x: the parts follow in the tick.
	ecs.get_write(&f.world, e, ecs.Transform).position = ecs.position_from_meters({1, 0, 0})
	frame(f, 1)
	testing.expect(t, near_place(place(f, hip), {1, 1, 0}), "the hip's part follows the hip")
	testing.expect(t, near_place(place(f, shin), {1.15, 0.55, 0}), "and the shin's the shin")

	// It turns a quarter about up and falls 2 m along x and 0.5 m down, as one piece, and lies there.
	testing.expect(t, simulate_ragdoll(&f.world, e))
	owner := ecs.get(&f.world, e, ecs.Transform)^
	turn := linalg.quaternion_angle_axis_f32(math.PI / 2, {0, 1, 0})
	for part in ecs.get(&f.world, e, Ragdoll).parts[:ecs.get(&f.world, e, Ragdoll).part_count] {
		local := ecs.get_write(&f.world, part.entity, ecs.Local_Transform)
		local.offset = linalg.quaternion_mul_vector3(turn, local.offset) + {2, -0.5, 0}
		local.rotation = turn * local.rotation
		ecs.teleport(&f.world, part.entity, ecs.compose(owner, local^))
	}
	lying := place(f, hip)
	frame(f, 1)
	testing.expect(t, near_place(place(f, hip), lying), "the sync leaves the parts where they lie")
	// The parts' rest places, turned a quarter, lie over the parts with the entity 2 m along x from where it stood; the
	// bottom of the shin's capsule, at the foot, 0.4 m below the ground, is the lowest point.
	entity_place := place(f, e)
	testing.expectf(
		t,
		near_place(entity_place, {3, -0.4, 0}),
		"the entity moves to where the parts lie: %v",
		entity_place,
	)
	testing.expect(
		t,
		abs(linalg.dot(ecs.get(&f.world, e, ecs.Transform).rotation, turn)) > 0.9999,
		"and turns as they did",
	)
	hip_moved := moved(f, e, HIP)
	expected := lying - entity_place - {0, 1, 0}
	testing.expectf(
		t,
		linalg.length(hip_moved - {f32(expected.x), f32(expected.y), f32(expected.z)}) < 1e-3,
		"the hip's joint is where its part lies: %v",
		hip_moved,
	)
	// The foot has no part: it keeps its place below the shin's part, which moved as the hip did in the entity's frame.
	testing.expect(t, linalg.length(moved(f, e, FOOT) - hip_moved) < 1e-3)

	// The blend starts where the parts lie, and ends in the animation, which stands where the ragdoll lay.
	testing.expect(t, blend_ragdoll(&f.world, e, 0.5))
	testing.expect(t, !ecs.suspended(&f.world, e, .Physics), "the entity's physics resumes")
	mode, _ := ragdoll_mode(&f.world, e)
	testing.expect_value(t, mode, Ragdoll_Mode.Blending)
	start := moved(f, e, HIP)
	testing.expect(t, linalg.length(start - hip_moved) < 1e-3, "the blend starts from the ragdoll")
	ticks := int(0.25 * f64(f.world.clock.tick_rate))
	for _ in 0 ..< ticks {
		frame(f, 1)
	}
	halfway := moved(f, e, HIP)
	testing.expect(
		t,
		linalg.length(halfway) > 1e-3 && linalg.length(halfway) < linalg.length(start),
	)
	for _ in 0 ..< ticks + 2 {
		frame(f, 1)
	}
	mode, _ = ragdoll_mode(&f.world, e)
	testing.expect_value(t, mode, Ragdoll_Mode.Animated)
	testing.expect(t, linalg.length(moved(f, e, HIP)) < 1e-4, "the blend ends in the animation")
	testing.expect(
		t,
		near_place(place(f, hip), entity_place + {0, 1, 0}),
		"and the parts follow it again",
	)
}

// An animated ragdoll's parts follow the pose that the tick solves the entity's inverse kinematics goals in, toward the
// targets that gameplay gave it, so they are where presentation draws the joints. Here the head looks at a point 1 m
// along x from it, which turns its +z a quarter about up, and its part turns with it; let go, it turns back.
@(test)
a_ragdolls_parts_follow_the_pose_that_inverse_kinematics_solves :: proc(t: ^testing.T) {
	f := body_setup(t, .Null)
	defer teardown(t, f)
	write_blob(
		t,
		f,
		BODY_GRAPH,
		format.animation_graph_write(
			{
				guid = guid(BODY_GRAPH),
				key = 13,
				clips = {{name = "stand", clip = guid(STAND)}},
				states = {
					{
						name = "stand",
						motion = .Clip,
						parameter = format.ANIMATION_GRAPH_NONE,
						points = {{clip = 0}},
						speed = 1,
						loop = true,
						enter_event = format.ANIMATION_GRAPH_NONE,
						exit_event = format.ANIMATION_GRAPH_NONE,
					},
				},
				ik = {
					{
						name = "gaze",
						kind = .Look_At,
						joints = {"Head", "", ""},
						direction = {0, 0, 1},
						limit = math.PI,
					},
				},
			},
			context.temp_allocator,
		),
	)
	a := DEFAULT_ANIMATOR
	a.graph = guid(BODY_GRAPH)
	e := spawn(f, a)
	ecs.add(&f.world, e, Ik_Targets{})
	frame(f, 1)
	parts := BODY_PARTS
	err, at := build_ragdoll(&f.animation, &f.world, e, parts[:], PARTS_LAYER)
	testing.expectf(t, err == .None, "the ragdoll builds: %v at %d", err, at)
	head, spine := part_of(f, e, "Head"), part_of(f, e, "Spine")
	rotation :: proc(f: ^Fixture, e: ecs.Entity) -> quaternion128 {
		return ecs.get(&f.world, e, ecs.Transform).rotation
	}

	targets := ecs.get_write(&f.world, e, Ik_Targets)
	set_ik_target(targets, 0, {1, 1.75, 0}, {})
	set_ik_weight(targets, 0, 1)
	frame(f, 1)
	turn := linalg.quaternion_angle_axis_f32(math.PI / 2, {0, 1, 0})
	testing.expectf(
		t,
		abs(linalg.dot(rotation(f, head), turn)) > 0.9999,
		"the head's part turns as the head looks: %v",
		rotation(f, head),
	)
	testing.expect(t, near_place(place(f, head), {0, 1.75, 0}), "and stays at the head")
	testing.expect(
		t,
		abs(linalg.dot(rotation(f, spine), linalg.QUATERNIONF32_IDENTITY)) > 0.9999,
		"the spine's part does not turn",
	)

	set_ik_weight(ecs.get_write(&f.world, e, Ik_Targets), 0, 0)
	frame(f, 1)
	testing.expectf(
		t,
		abs(linalg.dot(rotation(f, head), linalg.QUATERNIONF32_IDENTITY)) > 0.9999,
		"let go, the head's part turns back: %v",
		rotation(f, head),
	)
}

// The Ragdoll library builds an entity's ragdoll from a script, on a layer by its name, says what the ragdoll does and
// finds its parts by their joints. A joint that the skin does not have, or a layer that the project does not have,
// raises an error and leaves the ragdoll as it was.
@(test)
a_script_builds_a_ragdoll_and_switches_it :: proc(t: ^testing.T) {
	f := body_setup(t, .Null, scripts = true)
	defer teardown(t, f)
	a := DEFAULT_ANIMATOR
	a.clip = guid(STAND)
	f.entity = spawn(f, a)
	context.user_ptr = f
	_, ok := script.spawn_source(
		&f.runtime,
		"=builder",
		`
local Builder = Behaviour.define("Builder")
function Builder:fixed_update(dt)
	if self.step == nil then
		self.step = 1
		Test.report("none", Ragdoll.state(self.entity))
		local parts = { { joint = "Hip", radius = 0.12 }, { joint = "Spine" }, { joint = "ThighL", swing = 0.8 } }
		Test.report("built", Ragdoll.build(self.entity, parts, "Ragdoll"), Ragdoll.state(self.entity))
		Test.report("unknown", (pcall(Ragdoll.build, self.entity, { { joint = "Tail" } })))
		Test.report("layer", (pcall(Ragdoll.build, self.entity, parts, "Nowhere")))
		Test.report("parts", Ragdoll.part(self.entity, "Spine") ~= nil, Ragdoll.part(self.entity, "Head"))
		Ragdoll.simulate(self.entity)
		Test.report("simulate", Ragdoll.state(self.entity))
	elseif self.step == 1 then
		self.step = 2
		Ragdoll.blend(self.entity, 0)
		Test.report("blend", Ragdoll.state(self.entity))
	elseif self.step == 2 then
		self.step = 3
		Test.report("animated", Ragdoll.state(self.entity))
	end
end
Test.entity():add(Builder)
`,
	)
	testing.expect(t, ok)
	start := f.world.clock.tick
	for _ in 0 ..< 3 {
		frame(f, 1)
	}
	expected := []string {
		fmt.tprintf("%d none nil", start),
		fmt.tprintf("%d built true animated", start),
		fmt.tprintf("%d unknown false", start),
		fmt.tprintf("%d layer false", start),
		fmt.tprintf("%d parts true nil", start),
		fmt.tprintf("%d simulate simulated", start),
		fmt.tprintf("%d blend blending", start + 1),
		fmt.tprintf("%d animated animated", start + 2),
	}
	testing.expect_value(t, len(f.reports), len(expected))
	for report, i in f.reports[:min(len(f.reports), len(expected))] {
		testing.expect_value(t, report, expected[i])
	}
	spine := ragdoll_part(&f.animation, &f.world, f.entity, "Spine")
	collider := ecs.get(&f.world, spine, physics.Collider)
	testing.expect(
		t,
		collider != nil && collider.layer == PARTS_LAYER,
		"the parts are on the named layer",
	)
	joint := ecs.get(
		&f.world,
		ragdoll_part(&f.animation, &f.world, f.entity, "ThighL"),
		physics.Six_DOF_Joint,
	)
	testing.expect(
		t,
		joint != nil && near(joint.angular_max.y, 0.8),
		"a part's limits come from its table",
	)
}
