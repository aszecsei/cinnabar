package anim

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:testing"

import format "cinnabar:engine/asset/format"
import "cinnabar:engine/ecs"
import "cinnabar:engine/script"

@(private = "file")
ARM_SKIN :: "55555555555555555555555555555555"
@(private = "file")
ARM_SWING :: "66666666666666666666666666666666"

// A quarter of a turn about y, which takes +z to +x.
@(private = "file")
QUARTER :: math.SQRT_TWO / 2

// rig writes a skin of two joints, Root and Hand, a meter above it, and a clip that holds Hand turned a quarter about
// y and moves it 2 m along z in a second.
@(private = "file")
rig :: proc(t: ^testing.T, f: ^Fixture) {
	write_blob(
		t,
		f,
		ARM_SKIN,
		format.skin_write(
			{
				guid = guid(ARM_SKIN),
				key = 5,
				joints = {
					{
						name = "Root",
						parent = -1,
						inverse_bind = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}},
						rotation = {0, 0, 0, 1},
						scale = 1,
						sphere = {0, 0, 0, 1},
					},
					{
						name = "Hand",
						parent = 0,
						inverse_bind = {{1, 0, 0, 0}, {0, 1, 0, -1}, {0, 0, 1, 0}},
						translation = {0, 1, 0},
						rotation = {0, 0, 0, 1},
						scale = 1,
						sphere = {0, 0, 0, 1},
					},
				},
			},
			context.temp_allocator,
		),
	)
	write_blob(
		t,
		f,
		ARM_SWING,
		format.animation_write(
			{
				guid = guid(ARM_SWING),
				key = 6,
				skin = guid(ARM_SKIN),
				joint_count = 2,
				duration = 1,
				channels = {
					{
						joint = 1,
						path = .Translation,
						interpolation = .Linear,
						first_key = 0,
						key_count = 2,
						first_value = 0,
					},
					{
						joint = 1,
						path = .Rotation,
						interpolation = .Linear,
						first_key = 2,
						key_count = 1,
						first_value = 6,
					},
				},
				times = {0, 1, 0},
				values = {0, 1, 0, 0, 1, 2, 0, QUARTER, 0, QUARTER},
			},
			context.temp_allocator,
		),
	)
}

// arms spawns an Animator that plays the swing at (10, 0, 0).
@(private = "file")
arms :: proc(f: ^Fixture) -> ecs.Entity {
	a := DEFAULT_ANIMATOR
	a.clip = guid(ARM_SWING)
	e := spawn(f, a)
	ecs.get(&f.world, e, ecs.Transform).position = ecs.position_from_meters({10, 0, 0})
	return e
}

// attach spawns a child of owner that a Joint_Attach keeps on the joint, with a child of its own half a meter along its z.
@(private = "file")
attach :: proc(
	f: ^Fixture,
	owner: ecs.Entity,
	joint: string,
	offset := [3]f32{0, 0, 1},
) -> (
	gun, muzzle: ecs.Entity,
) {
	gun = ecs.spawn(&f.world)
	ecs.add(&f.world, gun, ecs.Transform{rotation = 1, scale = 1})
	ecs.add(&f.world, gun, ecs.Local_Transform{rotation = 1, scale = 1})
	ecs.add(&f.world, gun, ecs.Parent{owner})
	at := DEFAULT_JOINT_ATTACH
	at.joint = ecs.short_text(joint)
	at.offset = offset
	ecs.add(&f.world, gun, at)
	muzzle = ecs.spawn(&f.world)
	ecs.add(&f.world, muzzle, ecs.Transform{rotation = 1, scale = 1})
	ecs.add(&f.world, muzzle, ecs.Local_Transform{offset = {0, 0, 0.5}, rotation = 1, scale = 1})
	ecs.add(&f.world, muzzle, ecs.Parent{gun})
	return
}

@(private = "file")
meters :: proc(f: ^Fixture, e: ecs.Entity) -> [3]f64 {
	return ecs.position_to_meters(ecs.get(&f.world, e, ecs.Transform).position)
}

// at_most is whether two points are within a millimeter.
@(private = "file")
at_most :: proc(a, b: [3]f64) -> bool {
	return linalg.length(a - b) < 1e-3
}

// A pose's palette is the joint's matrix times its inverse bind.
@(private = "file")
palette_of :: proc(m: matrix[4, 4]f32, inverse_bind: [3][4]f32) -> [3][4]f32 {
	ib := matrix[4, 4]f32{
		inverse_bind[0][0], inverse_bind[0][1], inverse_bind[0][2], inverse_bind[0][3],
		inverse_bind[1][0], inverse_bind[1][1], inverse_bind[1][2], inverse_bind[1][3],
		inverse_bind[2][0], inverse_bind[2][1], inverse_bind[2][2], inverse_bind[2][3],
		0, 0, 0, 1,
	}
	p := m * ib
	return {
		{p[0, 0], p[0, 1], p[0, 2], p[0, 3]},
		{p[1, 0], p[1, 1], p[1, 2], p[1, 3]},
		{p[2, 0], p[2, 1], p[2, 2], p[2, 3]},
	}
}

// tick_pose is the pose that present gives at alpha 1, for every joint, and a joint's matrix is found by its name.
@(test)
the_tick_pose_is_the_presented_pose_at_alpha_1 :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(t, f)
	rig(t, f)
	e := arms(f)
	frame(f, 3)
	animator := ecs.get(&f.world, e, Animator)

	models, ok := tick_pose(&f.animation, animator, allocator = f.platform.frame_allocator)
	testing.expect(t, ok)
	f.world.clock.alpha = 1
	poses := present(&f.animation, &f.world, f.platform.frame_allocator)
	testing.expect_value(t, len(poses), 1)
	testing.expect_value(t, len(models), 2)
	if len(poses) == 1 && len(models) == 2 {
		inverse_binds := [2][3][4]f32 {
			{{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}},
			{{1, 0, 0, 0}, {0, 1, 0, -1}, {0, 0, 1, 0}},
		}
		for ib, i in inverse_binds {
			expected := palette_of(models[i], ib)
			for row in 0 ..< 3 {
				for column in 0 ..< 4 {
					testing.expectf(
						t,
						near(poses[0].palette[i][row][column], expected[row][column]),
						"joint %d is %v in the presented pose, and %v at the tick",
						i,
						poses[0].palette[i],
						expected,
					)
				}
			}
		}
	}

	hand, found := joint_model(
		&f.animation,
		animator,
		"Hand",
		allocator = f.platform.frame_allocator,
	)
	testing.expect(t, found)
	if len(models) == 2 {
		testing.expect_value(t, hand, models[1])
	}
	_, found = joint_model(&f.animation, animator, "Elbow", allocator = f.platform.frame_allocator)
	testing.expect(t, !found, "a joint that the skin does not have has no matrix")
}

// A joint's world place is the pose at the last tick by the entity's Transform, and a script asks for it by name.
@(test)
a_script_asks_for_a_joint_in_the_world :: proc(t: ^testing.T) {
	f := setup(t, scripts = true)
	defer teardown(t, f)
	rig(t, f)
	f.entity = arms(f)
	ecs.get(&f.world, f.entity, ecs.Transform).rotation = linalg.quaternion_angle_axis_f32(
		math.PI,
		{0, 1, 0},
	)
	context.user_ptr = f
	// The entity is turned half about y, so the hand, 2 m a second along z, goes along -z, and the joint's quarter turn
	// follows the entity's half turn to three quarters.
	z := -2 / f32(f.world.clock.tick_rate)
	_, ok := script.spawn_source(
		&f.runtime,
		"=asker",
		fmt.tprintf(
			`
local function near(a, b) return math.abs(a - b) < 1e-3 end
local Asker = Behaviour.define("Asker")
function Asker:fixed_update(dt)
	local p = Animation.joint_position(self.entity, "Hand")
	local r = Animation.joint_rotation(self.entity, "Hand")
	local v = p - WorldPosition.origin
	Test.report("hand", near(v.x, 10), near(v.y, 1), near(v.z, %f), near(r.y, %f), near(r.w, %f))
	Test.report("unknown", (pcall(Animation.joint_position, self.entity, "Elbow")))
end
Test.entity():add(Asker)
`,
			z,
			math.sin(f64(3 * math.PI / 4)),
			math.cos(f64(3 * math.PI / 4)),
		),
	)
	testing.expect(t, ok)
	frame(f, 1)
	testing.expect_value(t, len(f.reports), 2)
	if len(f.reports) == 2 {
		tick := f.world.clock.tick - 1
		testing.expect_value(
			t,
			f.reports[0],
			fmt.tprintf("%d hand true true true true true", tick),
		)
		testing.expect_value(t, f.reports[1], fmt.tprintf("%d unknown false", tick))
	}
}

// An attached entity is on the joint at each tick, where physics and the tick's events see it, and in the frame that
// draws the skin it is where the skin has the joint, in the pose between the last two ticks and by the Transform that
// the entity's owner has when the frame ends. Its own child follows in the same frame.
@(test)
an_attached_entity_follows_the_joint_in_the_frame_that_draws_the_skin :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(t, f)
	rig(t, f)
	owner := arms(f)
	gun, muzzle := attach(f, owner, "Hand")

	frame(f, 3)
	tau := 1 / f32(f.world.clock.tick_rate)
	// The hand's frame is turned a quarter about y, so the gun's meter along z is a meter along x.
	testing.expect(t, at_most(meters(f, gun), {11, 1, f64(6 * tau)}))
	testing.expect(t, at_most(meters(f, muzzle), {11.5, 1, f64(6 * tau)}))

	// A script moves the arms in the frame's update phase, after the ticks, and the pose is between the last two.
	ecs.get(&f.world, owner, ecs.Transform).position = ecs.position_from_meters({20, 0, 5})
	present_attached(&f.animation, &f.world)
	z := 5 + 2 * (3 - (1 - f.world.clock.alpha)) * tau
	testing.expect(t, at_most(meters(f, gun), {21, 1, f64(z)}))
	testing.expect(t, at_most(meters(f, muzzle), {21.5, 1, f64(z)}))
}

// An owner that moves in ticks has a Previous_Transform, and the renderer draws its skin between the two: the attached
// entity is drawn with the skin, and not with the Transform that the tick left.
@(test)
an_attached_entity_follows_an_owner_that_is_drawn_between_two_ticks :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(t, f)
	rig(t, f)
	owner := arms(f)
	gun, muzzle := attach(f, owner, "Hand")
	frame(f, 3)
	transform := ecs.get(&f.world, owner, ecs.Transform)
	transform.position = ecs.position_from_meters({20, 0, 0})
	ecs.add(
		&f.world,
		owner,
		ecs.Previous_Transform {
			position = ecs.position_from_meters({10, 0, 0}),
			rotation = 1,
			scale = 1,
		},
	)
	present_attached(&f.animation, &f.world)

	tau := 1 / f32(f.world.clock.tick_rate)
	alpha := f.world.clock.alpha
	x := 10 + 10 * f64(alpha)
	z := 2 * (3 - (1 - alpha)) * tau
	testing.expect(t, at_most(meters(f, gun), {x + 1, 1, f64(z)}))
	testing.expect(t, at_most(meters(f, muzzle), {x + 1.5, 1, f64(z)}))
	// The owner's own Transform is where the tick left it.
	testing.expect(t, at_most(meters(f, owner), {20, 0, 0}))
}

// An entity is drawn only where a joint places it. It has no size while its owner has no pose, while its joint is one
// that the skin does not have, and while its parent has no Animator; the name is looked up again when it changes.
@(test)
an_entity_that_no_joint_places_has_no_size :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(t, f)
	rig(t, f)
	owner := arms(f)
	gun, muzzle := attach(f, owner, "Elbow")
	local_scale :: proc(f: ^Fixture, e: ecs.Entity) -> [3]f32 {
		return ecs.get(&f.world, e, ecs.Local_Transform).scale
	}

	// The Animator started in this frame, so prepare has not given it an instance, and it has no pose yet.
	present_attached(&f.animation, &f.world)
	testing.expect_value(t, local_scale(f, gun), [3]f32{})
	testing.expect_value(t, ecs.get(&f.world, muzzle, ecs.Transform).scale, [3]f32{})
	testing.expect(t, ecs.get(&f.world, gun, Joint_Attach).binding == nil)

	frame(f, 1)
	present_attached(&f.animation, &f.world)
	testing.expect_value(t, local_scale(f, gun), [3]f32{})
	binding, bound := ecs.get(&f.world, gun, Joint_Attach).binding.?
	testing.expect(t, bound)
	_, unknown := binding.result.(Joint_Unknown)
	testing.expect(t, unknown, "the skin has no Elbow")

	ecs.get_write(&f.world, gun, Joint_Attach).joint = ecs.short_text("Hand")
	frame(f, 1)
	present_attached(&f.animation, &f.world)
	testing.expect_value(t, local_scale(f, gun), [3]f32{1, 1, 1})
	binding, bound = ecs.get(&f.world, gun, Joint_Attach).binding.?
	found, is_found := binding.result.(Joint_Found)
	testing.expect(t, bound && is_found && found.index == 1, "Hand is the skin's second joint")

	// A joint that a clip scales to nothing has none of the entity either.
	loose := ecs.spawn(&f.world)
	ecs.add(&f.world, loose, ecs.Transform{rotation = 1, scale = 1})
	ecs.add(&f.world, loose, ecs.Local_Transform{rotation = 1, scale = 1})
	ecs.add(&f.world, loose, ecs.Parent{gun})
	at := DEFAULT_JOINT_ATTACH
	at.joint = ecs.short_text("Hand")
	ecs.add(&f.world, loose, at)
	present_attached(&f.animation, &f.world)
	testing.expect_value(t, local_scale(f, loose), [3]f32{})
	_, unowned := ecs.get(&f.world, loose, Joint_Attach).binding.?.result.(Joint_Unowned)
	testing.expect(t, unowned, "the gun is no Animator's entity")
}

// A script changes the joint by its name, and a name longer than a field holds is an error.
@(test)
a_script_changes_the_joint_that_an_entity_hangs_on :: proc(t: ^testing.T) {
	f := setup(t, scripts = true)
	defer teardown(t, f)
	rig(t, f)
	owner := arms(f)
	gun, _ := attach(f, owner, "Hand")
	f.entity = gun
	context.user_ptr = f
	_, ok := script.spawn_source(
		&f.runtime,
		"=mover",
		`
local Mover = Behaviour.define("Mover")
function Mover:fixed_update(dt)
	local attach = self.entity:get(JointAttach)
	Test.report("was", attach.joint)
	attach.joint = "Root"
	Test.report("is", attach.joint)
	Test.report("long", (pcall(function() attach.joint = string.rep("x", 65) end)))
end
Test.entity():add(Mover)
`,
	)
	testing.expect(t, ok)
	frame(f, 1)
	tick := f.world.clock.tick - 1
	testing.expect_value(t, len(f.reports), 3)
	if len(f.reports) == 3 {
		testing.expect_value(t, f.reports[0], fmt.tprintf("%d was Hand", tick))
		testing.expect_value(t, f.reports[1], fmt.tprintf("%d is Root", tick))
		testing.expect_value(t, f.reports[2], fmt.tprintf("%d long false", tick))
	}
	// Root stands at the entity's origin, so the gun is its meter along z from it.
	testing.expect(t, at_most(meters(f, gun), {10, 0, 1}))
}
