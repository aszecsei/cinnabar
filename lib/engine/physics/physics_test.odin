package physics

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:hash"
import "core:log"
import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:sync"
import "core:testing"

import "cinnabar:core"
import "cinnabar:core/jobs"
import "cinnabar:core/luau"
import "cinnabar:core/lz4"
import core_physics "cinnabar:core/physics"
import physics_host "cinnabar:core/physics/host"
import physics_jolt "cinnabar:core/physics/jolt"
import physics_null "cinnabar:core/physics/null"
import script_host "cinnabar:core/script"
import "cinnabar:core/testlog"
import "cinnabar:engine/asset"
import format "cinnabar:engine/asset/format"
import "cinnabar:engine/ecs"
import "cinnabar:engine/script"

// The scheduler and the backends are singletons, and the test runner runs tests on several threads.
@(private = "file")
lock: sync.Mutex

@(private = "file")
Fixture :: struct {
	frame:    virtual.Arena,
	platform: core.Platform_API,
	host:     core_physics.Host,
	world:    ecs.World,
	physics:  State,
	// A loose cache of mesh blobs that write_mesh writes.
	cache:    string,
	assets:   asset.Assets,
	// With scripts: the runtime, the entity that Test.box gives, and what Test.report reported.
	scripts:  bool,
	runtime:  script.Runtime,
	box:      ecs.Entity,
	reports:  [dynamic]f64,
}

@(private = "file")
setup :: proc(t: ^testing.T, null := false, quiet := false, scripts := false) -> ^Fixture {
	sync.lock(&lock)
	testing.expect(t, jobs.init())
	f := new(Fixture)
	testing.expect(t, virtual.arena_init_growing(&f.frame) == nil)
	{
		context.logger = log.nil_logger() if quiet else context.logger
		f.host = physics_host.table(runtime.heap_allocator())
	}
	api := physics_null.load(&f.host) if null else physics_jolt.load(&f.host)
	physics_host.bind(api)
	f.platform = {
		frame_allocator = virtual.arena_allocator(&f.frame),
		heap_allocator = runtime.heap_allocator(),
		jobs_run = jobs.run,
		jobs_wait = jobs.wait,
		memory_reserve = proc(size: int) -> rawptr {
			data, err := virtual.reserve(uint(size))
			return err == nil ? raw_data(data) : nil
		},
		memory_commit = proc(ptr: rawptr, size: int) -> bool {
			return virtual.commit(ptr, uint(size)) == nil
		},
		memory_release = proc(ptr: rawptr, size: int) {
			virtual.release(ptr, uint(size))
		},
		physics = api^,
		asset_allocator = runtime.heap_allocator(),
		file_read = core.file_read,
		file_modified = core.file_modified,
		file_read_range = core.file_read_range,
		time_seconds = proc() -> f64 {return 0},
		script_open = script_host.open,
		script_close = script_host.close,
		script_push_binding = script_host.push_binding,
		script_atom = script_host.atom,
		script_direct_access = script_host.direct_access,
	}
	testing.expect(t, ecs.init(&f.world, &f.platform))
	ecs.register_engine_components(&f.world.registry)
	register_components(&f.world.registry)
	cache, err := os.make_directory_temp("", "physics_test_*", context.allocator)
	testing.expect(t, err == nil)
	f.cache = cache
	asset.init(&f.assets, &f.platform, asset.loose_cache(f.cache))
	testing.expect(t, init(&f.physics, &f.platform, assets = &f.assets))
	register(&f.physics, &f.world)
	if scripts {
		f.scripts = true
		f.reports = make([dynamic]f64)
		script.register_components(&f.world.registry)
		context.user_ptr = f
		testing.expect(
			t,
			script.init(&f.runtime, &f.platform, &f.world, nil, register_test_scripts),
		)
	}
	return f
}

@(private = "file")
register_test_scripts :: proc(r: ^script.Runtime) {
	f := (^Fixture)(context.user_ptr)
	register_scripts(r, &f.physics)
	script.define(r, "Test.report", proc(L: ^luau.State) -> c.int {
		f := (^Fixture)(context.user_ptr)
		append(&f.reports, luau.L_checknumber(L, 1))
		return 0
	})
	script.define(r, "Test.box", proc(L: ^luau.State) -> c.int {
		script.push_entity(L, (^Fixture)(context.user_ptr).box)
		return 1
	})
}

@(private = "file")
teardown :: proc(t: ^testing.T, f: ^Fixture) {
	if f.scripts {
		script.destroy(&f.runtime)
		delete(f.reports)
	}
	destroy(&f.physics)
	testing.expect_value(t, f.platform.physics.world_destroy_all(), 0)
	asset.destroy(&f.assets)
	os.remove_all(f.cache)
	delete(f.cache)
	ecs.destroy(&f.world)
	virtual.arena_destroy(&f.frame)
	free(f)
	testing.expect(t, jobs.drain_frame())
	jobs.shutdown()
	sync.unlock(&lock)
}

// ticks runs n fixed ticks as the frame code does, with the physics tick between two propagations.
@(private = "file")
ticks :: proc(f: ^Fixture, n: int) {
	for _ in 0 ..< n {
		// To the start of the next tick exactly: a tick's length in nanoseconds is rounded.
		clock := &f.world.clock
		it := ecs.begin_ticks(&f.world, ecs.tick_start(clock, clock.tick + 1) - clock.time)
		begin_frame(&f.physics)
		for ecs.next_tick(&it) {
			ecs.run_tick_systems(&it, f)
			if f.scripts {
				script.fixed_update(&f.runtime, &it, {})
			}
			ecs.update_transforms(&f.world)
			tick(&f.physics, &f.world)
			if f.scripts {
				send_events(&f.physics, &f.world, &f.runtime)
				script.fixed_events(&f.runtime)
			}
			ecs.update_transforms(&f.world)
		}
		free_all(f.platform.frame_allocator)
	}
}

@(private = "file")
spawn_at :: proc(f: ^Fixture, meters: [3]f64) -> ecs.Entity {
	e := ecs.spawn(&f.world)
	pose := ecs.TRANSFORM_IDENTITY
	pose.position = ecs.position_from_meters(meters)
	ecs.add(&f.world, e, pose)
	return e
}

// ground is a static box 20 m wide whose top is at y = 0.
@(private = "file")
ground :: proc(f: ^Fixture) -> ecs.Entity {
	e := spawn_at(f, {0, -0.5, 0})
	c := DEFAULT_COLLIDER
	c.size = {20, 1, 20}
	ecs.add(&f.world, e, c)
	return e
}

@(private = "file")
box :: proc(f: ^Fixture, meters: [3]f64, motion := Motion.Dynamic) -> ecs.Entity {
	e := spawn_at(f, meters)
	rb := DEFAULT_RIGID_BODY
	rb.motion = motion
	ecs.add(&f.world, e, rb)
	ecs.add(&f.world, e, DEFAULT_COLLIDER)
	return e
}

@(private = "file")
height :: proc(f: ^Fixture, e: ecs.Entity) -> f64 {
	return ecs.position_to_meters(ecs.get(&f.world, e, ecs.Transform).position).y
}

// A box with a Rigid_Body and a Collider falls onto a ground that has only a Collider, and does not pass through it.
// The sync adds the Physics_Body, and a Previous_Transform to the box, which moves, and not to the ground, which stays.
@(test)
a_box_falls_onto_the_ground :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(t, f)
	g := ground(f)
	b := box(f, {0, 5, 0})
	ticks(f, 1)
	testing.expect(t, ecs.has(&f.world, b, Physics_Body))
	testing.expect(t, ecs.has(&f.world, b, ecs.Previous_Transform))
	testing.expect(t, ecs.has(&f.world, g, Physics_Body))
	testing.expect(t, !ecs.has(&f.world, g, ecs.Previous_Transform))
	testing.expect_value(t, ecs.get(&f.world, g, Physics_Body).motion, Motion.Static)
	ticks(f, 240)
	testing.expectf(
		t,
		height(f, b) < 5 && height(f, b) > 0,
		"the box fell onto the ground: y = %v",
		height(f, b),
	)
	testing.expect_value(t, height(f, g), -0.5)
}

// Bodies that move write their Transforms in a way that the GPU scene sees, and a body that does not move does not: a
// falling box's chunk changes, and a static Rigid_Body's, in a chunk of its own, does not.
@(test)
moved_bodies_count_as_changed :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(t, f)
	ecs.register_component(&f.world.registry, Marked, ecs.Component_Id(9001))
	box(f, {0, 5, 0})
	still := box(f, {5, 5, 0}, .Static)
	ecs.add(&f.world, still, Marked{})
	ticks(f, 1)
	poses := ecs.query(
		&f.world,
		{ecs.changed(ecs.read(&f.world, ecs.Transform)), ecs.read(&f.world, Rigid_Body)},
	)
	changed_chunks :: proc(f: ^Fixture, q: ecs.Query, since: u64) -> (n: int) {
		it := ecs.query_iter(&f.world, q, since = since)
		for _ in ecs.query_next(&it) {
			n += 1
		}
		return
	}
	since := ecs.take_version(&f.world)
	ticks(f, 1)
	testing.expect_value(t, changed_chunks(f, poses, since), 1)
	testing.expect_value(t, height(f, still), 5)
}

// Writing a dynamic body's Transform teleports it, as in Unity, and it falls from there.
@(test)
a_transform_write_teleports :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(t, f)
	ground(f)
	b := box(f, {0, 0.5, 0})
	ticks(f, 10)
	pose := ecs.get(&f.world, b, ecs.Transform)
	pose.position = ecs.position_from_meters({0, 10, 0})
	ticks(f, 1)
	y := height(f, b)
	testing.expectf(t, y < 10 && y > 9.9, "the box falls from where it was put: y = %v", y)
}

// Despawning an entity destroys its body, and so does removing its Collider and Rigid_Body, which also removes the
// Physics_Body.
@(test)
removals_destroy_bodies :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(t, f)
	a := box(f, {0, 5, 0})
	b := box(f, {3, 5, 0})
	ticks(f, 1)
	body_a := ecs.get(&f.world, a, Physics_Body).body
	body_b := ecs.get(&f.world, b, Physics_Body).body
	ecs.despawn(&f.world, a)
	ecs.remove(&f.world, b, Collider)
	ecs.remove(&f.world, b, Rigid_Body)
	ticks(f, 1)
	testing.expect(t, !pool_valid(&f.physics.bodies, core_physics.Handle(body_a)))
	testing.expect(t, !pool_valid(&f.physics.bodies, core_physics.Handle(body_b)))
	testing.expect(t, !ecs.has(&f.world, b, Physics_Body))
	states: [2]core_physics.Body_State
	bodies := [2]core_physics.Body{body_a, body_b}
	f.platform.physics.body_state(f.physics.world, &bodies[0], 2, &states[0])
	testing.expect_value(t, states[0].body, core_physics.Body{})
	testing.expect_value(t, states[1].body, core_physics.Body{})
}

// forget_despawned destroys the bodies of despawned entities at once, without a tick, as a scene unload needs while
// the game is paused. A live entity keeps its body.
@(test)
forgetting_the_despawned_destroys_their_bodies_without_a_tick :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(t, f)
	a := box(f, {0, 5, 0})
	b := box(f, {3, 5, 0})
	ticks(f, 1)
	body_a := ecs.get(&f.world, a, Physics_Body).body
	body_b := ecs.get(&f.world, b, Physics_Body).body
	ecs.despawn(&f.world, a)
	forget_despawned(&f.physics, &f.world)
	testing.expect(t, !pool_valid(&f.physics.bodies, core_physics.Handle(body_a)))
	testing.expect_value(t, f.physics.records[body_a.index].entity, 0)
	testing.expect(t, pool_valid(&f.physics.bodies, core_physics.Handle(body_b)))
	states: [1]core_physics.Body_State
	bodies := [1]core_physics.Body{body_a}
	f.platform.physics.body_state(f.physics.world, &bodies[0], 1, &states[0])
	testing.expect_value(t, states[0].body, core_physics.Body{})
}

// An inactive entity's body leaves the simulation and stays where it is, and comes back when the entity is active.
@(test)
inactive_bodies_leave_the_simulation :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(t, f)
	b := box(f, {0, 5, 0})
	ticks(f, 1)
	ecs.set_active(&f.world, b, false)
	ticks(f, 30)
	y := height(f, b)
	ticks(f, 30)
	testing.expect_value(t, height(f, b), y)
	ecs.set_active(&f.world, b, true)
	ticks(f, 30)
	testing.expect(t, height(f, b) < y, "an active body falls again")
}

// Changing a Collider, a Rigid_Body or the scale makes the body again, keeping its velocity.
@(test)
changes_make_the_body_again :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(t, f)
	b := box(f, {0, 50, 0})
	ticks(f, 30)
	before := ecs.get(&f.world, b, Physics_Body)^
	ecs.get(&f.world, b, Collider).size = {2, 2, 2}
	ticks(f, 1)
	after := ecs.get(&f.world, b, Physics_Body)^
	testing.expect(t, after.body != before.body, "a new body")
	testing.expect(
		t,
		!pool_valid(&f.physics.bodies, core_physics.Handle(before.body)),
		"the old one is gone",
	)
	testing.expectf(
		t,
		after.linear_velocity.y < before.linear_velocity.y,
		"it keeps falling: %v",
		after.linear_velocity,
	)
	ecs.get(&f.world, b, ecs.Transform).scale = 2
	ticks(f, 1)
	testing.expect(t, ecs.get(&f.world, b, Physics_Body).body != after.body)
}

// A dynamic body under a parent writes its Local_Transform, which propagation turns into its Transform.
@(test)
a_child_body_writes_its_local_transform :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(t, f)
	parent := spawn_at(f, {10, 0, 0})
	child := box(f, {10, 5, 0})
	ecs.add(&f.world, child, ecs.Parent{parent})
	ecs.add(&f.world, child, ecs.Local_Transform{offset = {0, 5, 0}, rotation = 1, scale = 1})
	ticks(f, 30)
	local := ecs.get(&f.world, child, ecs.Local_Transform)
	testing.expectf(t, local.offset.y < 5, "the child fell: %v", local.offset)
	testing.expectf(t, abs(local.offset.x) < 1e-4, "straight down: %v", local.offset)
	testing.expectf(t, abs(height(f, child) - f64(local.offset.y)) < 1e-4, "its Transform follows")
}

// A kinematic body follows its Transform with a velocity, which stops when the Transform stops.
@(test)
a_kinematic_body_follows_its_transform :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(t, f)
	b := box(f, {0, 5, 0}, .Kinematic)
	ticks(f, 1)
	pose := ecs.get(&f.world, b, ecs.Transform)
	pose.position = ecs.position_from_meters({1, 5, 0})
	ticks(f, 1)
	testing.expectf(
		t,
		ecs.get(&f.world, b, Physics_Body).linear_velocity.x > 50,
		"moves 1 m in a tick: %v",
		ecs.get(&f.world, b, Physics_Body).linear_velocity,
	)
	testing.expect_value(t, height(f, b), 5)
	ticks(f, 2)
	testing.expect_value(t, ecs.get(&f.world, b, Physics_Body).linear_velocity, [3]f32{})
	testing.expect_value(
		t,
		ecs.position_to_meters(ecs.get(&f.world, b, ecs.Transform).position).x,
		1,
	)
}

// A Rigid_Body without a Collider has no body, which the sync says once.
@(test)
a_rigid_body_needs_a_collider :: proc(t: ^testing.T) {
	f := setup(t, quiet = true)
	defer teardown(t, f)
	e := spawn_at(f, {0, 5, 0})
	ecs.add(&f.world, e, DEFAULT_RIGID_BODY)
	ticks(f, 2)
	testing.expect_value(t, ecs.get(&f.world, e, Physics_Body).body, core_physics.Body{})
	ecs.add(&f.world, e, DEFAULT_COLLIDER)
	ticks(f, 1)
	testing.expect(
		t,
		ecs.get(&f.world, e, Physics_Body).body.generation != 0,
		"a Collider gives it a body",
	)
}

// On the null backend, the sync runs and nothing moves.
@(test)
the_null_backend_moves_nothing :: proc(t: ^testing.T) {
	f := setup(t, null = true)
	defer teardown(t, f)
	b := box(f, {0, 5, 0})
	ticks(f, 30)
	testing.expect(t, ecs.has(&f.world, b, Physics_Body))
	testing.expect_value(t, height(f, b), 5)
}

@(private = "file")
part :: proc(
	f: ^Fixture,
	parent: ecs.Entity,
	offset: [3]f32,
	shape := Shape.Sphere,
) -> ecs.Entity {
	e := ecs.spawn(&f.world)
	ecs.add(&f.world, e, ecs.TRANSFORM_IDENTITY)
	ecs.add(&f.world, e, ecs.Parent{parent})
	ecs.add(&f.world, e, ecs.Local_Transform{offset = offset, rotation = 1, scale = 1})
	c := DEFAULT_COLLIDER
	c.shape = shape
	ecs.add(&f.world, e, c)
	return e
}

// A Rigid_Body whose colliders are on its children is one body with a compound shape: it falls, its parts follow its
// pose, a ray at a part hits the body, and the parts have no body of their own.
@(test)
child_colliders_are_one_body :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(t, f)
	ground(f)
	b := spawn_at(f, {0, 5, 0})
	ecs.add(&f.world, b, DEFAULT_RIGID_BODY)
	left := part(f, b, {-1, 0, 0})
	right := part(f, b, {1, 0, 0})
	ticks(f, 30)
	testing.expect(
		t,
		!ecs.has(&f.world, left, Physics_Body) && !ecs.has(&f.world, right, Physics_Body),
	)
	testing.expect(t, ecs.get(&f.world, b, Physics_Body).body.generation != 0)
	testing.expectf(t, height(f, b) < 5, "the body fell: y = %v", height(f, b))
	rotation := ecs.get(&f.world, b, ecs.Transform).rotation
	offset := linalg.quaternion_mul_vector3(rotation, [3]f32{1, 0, 0})
	want := position(f, b) + [3]f64{f64(offset.x), f64(offset.y), f64(offset.z)}
	testing.expectf(
		t,
		linalg.length(position(f, right) - want) < 1e-3,
		"the part follows the body: %v, not %v",
		position(f, right),
		want,
	)
	ray := core_physics.Ray {
		origin       = {1, 10, 0},
		direction    = {0, -1, 0},
		max_distance = 20,
	}
	hit: core_physics.Ray_Hit
	testing.expect(t, bool(f.platform.physics.raycast(f.physics.world, &ray, nil, &hit)))
	testing.expect_value(t, ecs.Entity(hit.user), b)
}

// Removing a part's Collider makes the body again, and a body that becomes a part gives up its own.
@(test)
parts_change_the_body :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(t, f)
	b := box(f, {0, 50, 0})
	extra := part(f, b, {0, 1, 0})
	loose := box(f, {5, 50, 0}, .Static)
	ecs.remove(&f.world, loose, Rigid_Body)
	ticks(f, 1)
	before := ecs.get(&f.world, b, Physics_Body).body
	testing.expect(t, ecs.has(&f.world, loose, Physics_Body))
	loose_body := ecs.get(&f.world, loose, Physics_Body).body

	ecs.remove(&f.world, extra, Collider)
	ecs.add(&f.world, loose, ecs.Parent{b})
	ecs.add(&f.world, loose, ecs.Local_Transform{offset = {2, 0, 0}, rotation = 1, scale = 1})
	ticks(f, 1)
	after := ecs.get(&f.world, b, Physics_Body).body
	testing.expect(t, after != before, "the body was made again")
	testing.expect(t, !ecs.has(&f.world, loose, Physics_Body), "the new part has no Physics_Body")
	testing.expect(
		t,
		!pool_valid(&f.physics.bodies, core_physics.Handle(loose_body)),
		"and its old body is gone",
	)
	ticks(f, 3)
	testing.expect_value(t, ecs.get(&f.world, b, Physics_Body).body, after)
}

// Two layers that ignore each other do not collide: a box on one falls through a ground on the other, and a box on the
// ground's layer does not.
@(test)
ignored_layers_pass_through :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(t, f)
	layers := default_layers()
	testing.expect(t, add_layer(&layers, "Ghost"))
	ignore(&layers, 0, 1)
	set_layers(&f.physics, layers)
	ground(f)
	ghost := box(f, {0, 2, 0})
	ecs.get(&f.world, ghost, Collider).layer = 1
	solid := box(f, {3, 2, 0})
	ticks(f, 120)
	testing.expectf(t, height(f, ghost) < -1, "the ghost fell through: y = %v", height(f, ghost))
	testing.expectf(t, height(f, solid) > 0, "the other box stops on it: y = %v", height(f, solid))
}

// A world anchored at the origin, with bodies 1.5e11 m from it as in the sample: a static box is where its Transform
// is, as a ray from above finds its top, and a dynamic box above it falls from where it was put, straight down.
@(test)
bodies_far_from_the_origin_are_where_their_transforms_are :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(t, f)
	ANCHOR :: ecs.World_Position {
		raw = {2516582400000000000, 0, 0},
	}
	far := ANCHOR
	destroy(&f.physics)
	testing.expect(t, init(&f.physics, &f.platform, anchor = ANCHOR))
	register(&f.physics, &f.world)
	place :: proc(f: ^Fixture, at: ecs.World_Position, meters: [3]f32, scale: f32) -> ecs.Entity {
		e := ecs.spawn(&f.world)
		ecs.add(
			&f.world,
			e,
			ecs.Transform{position = ecs.position_offset(at, meters), rotation = 1, scale = scale},
		)
		ecs.add(&f.world, e, DEFAULT_COLLIDER)
		return e
	}
	floor := place(f, far, {0, -0.5, 0}, 1)
	ecs.get(&f.world, floor, ecs.Transform).scale = {4, 1, 4}
	falling := place(f, far, {0.4, 3, -0.25}, 0.15)
	ecs.add(&f.world, falling, DEFAULT_RIGID_BODY)
	ticks(f, 30)
	above := ecs.position_offset(far, [3]f32{-1.5, 10, 1.5})
	hit, ok := raycast(&f.physics, &f.world, above, {0, -1, 0}, 20)
	testing.expect(t, ok && hit.entity == floor, "a ray from above hits the static box")
	top := ecs.position_sub(hit.position, far)
	testing.expectf(t, abs(top.y) < 1e-3, "at its top: %v", top)
	p := ecs.position_sub(ecs.get(&f.world, falling, ecs.Transform).position, far)
	testing.expectf(t, p.y < 3 && p.y > 0, "the dynamic box fell: %v", p)
	testing.expectf(t, abs(p.x - 0.4) < 1e-3 && abs(p.z + 0.25) < 1e-3, "straight down: %v", p)
}

// A box landing on the ground is one contact in the tick's list and the frame's, with the entities and the point in
// world positions; begin_frame starts the frame's again.
@(test)
contacts_reach_the_lists :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(t, f)
	g := ground(f)
	b := box(f, {0, 1, 0})
	begins := 0
	for _ in 0 ..< 60 {
		ticks(f, 1)
		for c in tick_contacts(&f.physics) {
			testing.expect_value(t, c.kind, Contact_Kind.Begin)
			testing.expect(t, c.a == g && c.b == b)
			testing.expectf(
				t,
				abs(ecs.position_to_meters(c.point).y) < 0.05,
				"at the ground's top: %v",
				c.point,
			)
			begins += 1
		}
		testing.expect_value(t, len(frame_contacts(&f.physics)), len(tick_contacts(&f.physics)))
	}
	testing.expect_value(t, begins, 1)
}

// A box with a behaviour falls through a sensor and onto the ground: it gets on_trigger_enter and on_trigger_exit,
// then on_collision_enter with the normal from it to the ground and an impulse; the ground's behaviour gets
// on_collision_exit when the box is despawned.
@(test)
contacts_reach_behaviours :: proc(t: ^testing.T) {
	f := setup(t, scripts = true)
	defer teardown(t, f)
	g := ground(f)
	trigger := spawn_at(f, {0, 2, 0})
	c := DEFAULT_COLLIDER
	c.sensor = true
	ecs.add(&f.world, trigger, c)
	f.box = box(f, {0, 4, 0})
	context.user_ptr = f
	_, ok := script.spawn_source(
		&f.runtime,
		"=watcher",
		`
local Watcher = Behaviour.define("Watcher")
function Watcher:on_trigger_enter(other) Test.report(2) end
function Watcher:on_trigger_exit(other) Test.report(3) end
function Watcher:on_collision_enter(other, point, normal, velocity, impulse)
	local code = 1
	if normal.y < -0.9 then code += 10 end
	if impulse > 0 then code += 100 end
	if velocity.y > 0 then code += 1000 end
	Test.report(code)
end
function Watcher:on_collision_exit(other) Test.report(4) end
Test.box():add(Watcher)
`,
	)
	testing.expect(t, ok)
	ticks(f, 120)
	testing.expectf(
		t,
		len(f.reports) == 3 && f.reports[0] == 2 && f.reports[1] == 3 && f.reports[2] == 1111,
		"reports %v",
		f.reports[:],
	)
	clear(&f.reports)

	falling := f.box
	f.box = g
	_, ok = script.spawn_source(
		&f.runtime,
		"=ground",
		`
local Ground = Behaviour.define("Ground")
function Ground:on_collision_exit(other) Test.report(5) end
Test.box():add(Ground)
`,
	)
	testing.expect(t, ok)
	ecs.despawn(&f.world, falling)
	ticks(f, 1)
	testing.expectf(
		t,
		len(f.reports) == 1 && f.reports[0] == 5,
		"the ground's behaviour sees the box go: %v",
		f.reports[:],
	)
}

// Queries in world positions: a ray that ignores the first box hits the second, a swept sphere stops on a box, and an
// overlap finds a box's entity.
@(test)
native_queries :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(t, f)
	ground(f)
	low := box(f, {0, 1, 0}, .Static)
	high := box(f, {0, 4, 0}, .Static)
	ticks(f, 1)
	above := ecs.position_from_meters({0, 10, 0})
	hit, ok := raycast(&f.physics, &f.world, above, {0, -1, 0}, 20)
	testing.expect(t, ok && hit.entity == high)
	testing.expectf(
		t,
		abs(ecs.position_to_meters(hit.position).y - 4.5) < 1e-3,
		"the top of the high box: %v",
		hit.position,
	)
	ignore := []ecs.Entity{high}
	hit, ok = raycast(
		&f.physics,
		&f.world,
		above,
		{0, -2, 0},
		20,
		{layers = max(u32), ignore = ignore},
	)
	testing.expect(t, ok && hit.entity == low, "a ray that ignores the high box hits the low one")

	hits: [4]Hit
	testing.expect_value(t, raycast_all(&f.physics, &f.world, above, {0, -1, 0}, 20, hits[:]), 3)
	testing.expect(t, hits[0].entity == high && hits[1].entity == low)

	hit, ok = shape_cast(
		&f.physics,
		&f.world,
		{shape = .Sphere, radius = 0.5},
		above,
		1,
		{0, -1, 0},
		20,
	)
	testing.expect(t, ok && hit.entity == high)
	testing.expectf(
		t,
		abs(hit.distance - 5) < 1e-3,
		"the sphere stops on the high box: %v",
		hit.distance,
	)

	found: [4]ecs.Entity
	n := overlap(
		&f.physics,
		&f.world,
		{shape = .Box, size = 0.5},
		ecs.position_from_meters({0, 1, 0.6}),
		1,
		found[:],
	)
	testing.expect(t, n == 1 && found[0] == low)
}

// Scripts query, name layers, and push bodies: an impulse from fixed_update applies in the same tick.
@(test)
scripts_query_and_push :: proc(t: ^testing.T) {
	f := setup(t, scripts = true)
	defer teardown(t, f)
	ground(f)
	f.box = box(f, {0, 0.5, 0})
	ticks(f, 1)
	context.user_ptr = f
	_, ok := script.spawn_source(
		&f.runtime,
		"=query",
		`
local hit = Physics.raycast(WorldPosition.from_meters(0, 10, 0), vector.create(0, -1, 0))
Test.report(hit and hit.entity == Test.box() and 1 or 0)
Test.report(hit and math.abs(hit.distance - 9) < 0.05 and 1 or 0)
Test.report(#Physics.overlap_sphere(WorldPosition.from_meters(0, 0.5, 0), 0.25))
Test.report(Physics.layers("Default"))
Test.report(Physics.raycast(WorldPosition.from_meters(30, 10, 30), vector.create(0, 1, 0)) == nil and 1 or 0)
local Jumper = Behaviour.define("Jumper")
function Jumper:fixed_update(dt)
	if not self.jumped then
		self.jumped = true
		Physics.add_impulse(self.entity, vector.create(0, 1000, 0))
	end
end
Test.box():add(Jumper)
`,
	)
	testing.expect(t, ok)
	testing.expectf(
		t,
		len(f.reports) == 5 &&
		f.reports[0] == 1 &&
		f.reports[1] == 1 &&
		f.reports[2] == 1 &&
		f.reports[3] == 1 &&
		f.reports[4] == 1,
		"reports %v",
		f.reports[:],
	)
	ticks(f, 1)
	testing.expectf(
		t,
		ecs.get(&f.world, f.box, Physics_Body).linear_velocity.y > 0.5,
		"the impulse applied in the tick: %v",
		ecs.get(&f.world, f.box, Physics_Body).linear_velocity,
	)
	ok = native_push(f)
	testing.expect(t, ok)
}

// native_push is the same from native code, and an entity without a body is refused.
@(private = "file")
native_push :: proc(f: ^Fixture) -> bool {
	e := spawn_at(f, {9, 9, 9})
	return(
		!add_impulse(effects(&f.physics), &f.world, e, {0, 1, 0}) &&
		add_impulse(effects(&f.physics), &f.world, f.box, {0, 1, 0}) \
	)
}

// A script's effect on an entity without a body raises an error, which names it.
@(test)
effects_need_a_body :: proc(t: ^testing.T) {
	f := setup(t, scripts = true)
	defer teardown(t, f)
	context.user_ptr = f
	context.logger = testlog.expected_errors()
	_, ok := script.spawn_source(
		&f.runtime,
		"=bodiless",
		`Physics.add_force(World.spawn(), vector.create(0, 1, 0))`,
	)
	testing.expect(t, !ok)
}

@(private = "file")
Marked :: struct {}

@(private = "file")
Other :: struct {}

// push_up gives each body that its job sees an upward impulse, through the job's own effects.
@(private = "file")
push_up :: proc(ctx: ^ecs.System_Context) {
	f := (^Fixture)(ctx.user)
	to := job_effects(&f.physics, ctx)
	it := ecs.query_iter(ctx.world, ctx.query, ctx.first_chunk, ctx.chunk_count)
	for view in ecs.query_next(&it) {
		for e in ecs.entities(view) {
			add_impulse(to, ctx.world, e, {0, 2000, 0})
		}
	}
}

// A Fixed system's jobs record effects into their own lists, which the world flushes after the stage, and the same
// tick's step applies them: boxes in three archetypes, one chunk a job, all go up.
@(test)
systems_push_from_jobs :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(t, f)
	ecs.register_component(&f.world.registry, Marked, ecs.Component_Id(9001))
	ecs.register_component(&f.world.registry, Other, ecs.Component_Id(9002))
	boxes := [3]ecs.Entity{box(f, {0, 1, 0}), box(f, {3, 1, 0}), box(f, {6, 1, 0})}
	ecs.add(&f.world, boxes[1], Marked{})
	ecs.add(&f.world, boxes[2], Other{})
	ticks(f, 1)
	w := &f.world
	ecs.register_system(
		w,
		{
			name = "push up",
			stage = .Fixed,
			procedure = push_up,
			terms = {ecs.read(w, Physics_Body)},
			batch_chunks = 1,
		},
	)
	ticks(f, 1)
	for b, i in boxes {
		v := ecs.get(w, b, Physics_Body).linear_velocity
		testing.expectf(t, v.y > 1, "box %d went up in the tick: %v", i, v)
	}
}

@(private = "file")
distance_from :: proc(f: ^Fixture, e: ecs.Entity, meters: [3]f64) -> f64 {
	d := ecs.position_to_meters(ecs.get(&f.world, e, ecs.Transform).position) - meters
	return math.sqrt(d.x * d.x + d.y * d.y + d.z * d.z)
}

// point_joint puts a point joint to the world on e, at offset in e.
@(private = "file")
point_joint :: proc(f: ^Fixture, e: ecs.Entity, offset: [3]f32, body_b := ecs.Entity(0)) {
	j := DEFAULT_JOINT
	j.offset, j.body_b = offset, body_b
	ecs.add(&f.world, e, Point_Joint{j})
}

// A box on a point joint to the world, 2 m from the pivot, swings down and does not fall away; a joint on a child entity
// of a box joins the box's body; and a chain of two hangs from the world, link to link. In a second a free box falls
// 4.9 m, so each check leaves a wide margin.
@(test)
joints_hold_bodies :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(t, f)
	swing := box(f, {2, 5, 0})
	point_joint(f, swing, {-2, 0, 0})
	held := box(f, {10, 5, 0})
	child := ecs.spawn(&f.world)
	ecs.add(&f.world, child, ecs.TRANSFORM_IDENTITY)
	ecs.add(&f.world, child, ecs.Parent{held})
	ecs.add(&f.world, child, ecs.Local_Transform{offset = {0, 1, 0}, rotation = 1, scale = 1})
	point_joint(f, child, 0)
	top := box(f, {20, 4, 0})
	point_joint(f, top, {0, 1, 0})
	bottom := box(f, {20, 3, 0})
	point_joint(f, bottom, {0, 0.5, 0}, top)
	ticks(f, 60)
	testing.expect(t, ecs.has(&f.world, swing, Physics_Joint))
	testing.expectf(t, height(f, swing) < 4.5, "the box swung down: %v", height(f, swing))
	testing.expectf(
		t,
		distance_from(f, swing, {0, 5, 0}) < 2.5,
		"it hangs from the pivot: %v",
		distance_from(f, swing, {0, 5, 0}),
	)
	testing.expectf(
		t,
		height(f, held) > 4.5,
		"the child's joint holds its parent's body: %v",
		height(f, held),
	)
	testing.expectf(
		t,
		height(f, top) > 3.5 && height(f, bottom) > 2.5,
		"the chain hangs: %v, %v",
		height(f, top),
		height(f, bottom),
	)
}

// A hinge's motor changes in place, keeping the joint, and the box turns faster for a faster target; removing a joint
// lets its box fall.
@(test)
joints_change :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(t, f)
	wheel := box(f, {0, 5, 0})
	ecs.get(&f.world, wheel, Rigid_Body).gravity_factor = 0
	hinge := Hinge_Joint {
		joint = DEFAULT_JOINT,
		motor = {mode = .Velocity, target = 2},
	}
	// About y: the frame's x turned onto y.
	hinge.joint.rotation = quaternion(w = 0.70710678, x = 0, y = 0, z = 0.70710678)
	ecs.add(&f.world, wheel, hinge)
	ticks(f, 30)
	before := ecs.get(&f.world, wheel, Physics_Joint).joint
	slow := abs(ecs.get(&f.world, wheel, Physics_Body).angular_velocity.y)
	testing.expectf(t, slow > 1, "it turns: %v", slow)
	ecs.get(&f.world, wheel, Hinge_Joint).motor.target = 4
	ticks(f, 30)
	testing.expect_value(t, ecs.get(&f.world, wheel, Physics_Joint).joint, before)
	fast := abs(ecs.get(&f.world, wheel, Physics_Body).angular_velocity.y)
	testing.expectf(t, fast > slow + 1, "and faster: %v, from %v", fast, slow)

	hanging := box(f, {5, 5, 0})
	point_joint(f, hanging, {0, 1, 0})
	ticks(f, 10)
	ecs.remove(&f.world, hanging, Point_Joint)
	ticks(f, 30)
	testing.expect(t, !ecs.has(&f.world, hanging, Physics_Joint))
	testing.expectf(
		t,
		height(f, hanging) < 4.5,
		"it falls without its joint: %v",
		height(f, hanging),
	)
}

// A joint that carries more than its break force breaks: its Physics_Joint says so, and its entity's behaviour gets
// on_joint_break with the force.
@(test)
joints_break :: proc(t: ^testing.T) {
	f := setup(t, scripts = true)
	defer teardown(t, f)
	f.box = box(f, {0, 5, 0})
	j := DEFAULT_JOINT
	j.offset = {0, 1, 0}
	// The box weighs about 9800 N.
	j.break_force = 1000
	ecs.add(&f.world, f.box, Point_Joint{j})
	context.user_ptr = f
	_, ok := script.spawn_source(
		&f.runtime,
		"=breaker",
		`
local Breaker = Behaviour.define("Breaker")
function Breaker:on_joint_break(force, torque) Test.report(force > 1000 and 1 or 0) end
Test.box():add(Breaker)
`,
	)
	testing.expect(t, ok)
	ticks(f, 30)
	testing.expect(t, ecs.get(&f.world, f.box, Physics_Joint).broken)
	testing.expectf(t, len(f.reports) == 1 && f.reports[0] == 1, "reports %v", f.reports[:])
	testing.expectf(t, height(f, f.box) < 4.5, "the box falls: %v", height(f, f.box))
}

// write_mesh writes a mesh blob of a 1 m box's collision data, centered on its origin, into the fixture's cache.
@(private = "file")
write_mesh :: proc(t: ^testing.T, f: ^Fixture, guid: format.Guid) {
	corners: [8][3]f32
	for &c, i in corners {
		c = {f32(i & 1) - 0.5, f32((i >> 1) & 1) - 0.5, f32((i >> 2) & 1) - 0.5}
	}
	faces := [6][4]u32 {
		{0, 1, 3, 2},
		{4, 5, 7, 6},
		{0, 1, 5, 4},
		{2, 3, 7, 6},
		{0, 2, 6, 4},
		{1, 3, 7, 5},
	}
	triangles := make([dynamic][3]u32, context.temp_allocator)
	for q in faces {
		for tri in ([2][3]u32{{q[0], q[1], q[2]}, {q[0], q[2], q[3]}}) {
			a, b, c := corners[tri.x], corners[tri.y], corners[tri.z]
			// Wind each triangle so its front faces out.
			if linalg.dot(linalg.cross(b - a, c - a), (a + b + c) / 3) < 0 {
				append(&triangles, [3]u32{tri.x, tri.z, tri.y})
			} else {
				append(&triangles, tri)
			}
		}
	}
	owners := make([]u16, len(triangles), context.temp_allocator)
	data := format.mesh_write(
		{
			guid = guid,
			collision_positions = corners[:],
			collision_triangles = triangles[:],
			collision_submeshes = owners,
		},
		context.temp_allocator,
	)
	buffer: [32]u8
	path := fmt.tprintf("%s/%s.blob", f.cache, format.guid_format(guid, &buffer))
	testing.expect(t, os.write_entire_file(path, data) == nil)
}

@(private = "file")
mesh_collider :: proc(f: ^Fixture, e: ecs.Entity, shape: Shape, mesh: format.Guid) {
	c := DEFAULT_COLLIDER
	c.shape, c.mesh = shape, mesh
	ecs.add(&f.world, e, c)
}

// A ground of a mesh's triangles, scaled 20 by 1 by 20, stops a box whose collider is the same mesh's hull, and a
// dynamic box whose collider asks for the triangles, which takes their hull. A collider whose mesh is missing makes no
// body. The ground's body is made once, though its mesh loads as the body is made.
@(test)
mesh_colliders :: proc(t: ^testing.T) {
	f := setup(t, quiet = true)
	defer teardown(t, f)
	BOX_MESH :: format.Guid {
		1  = 1,
		15 = 7,
	}
	MISSING :: format.Guid {
		1  = 2,
		15 = 7,
	}
	write_mesh(t, f, BOX_MESH)
	context.logger = testlog.expected_errors()

	g := spawn_at(f, {0, -0.5, 0})
	ecs.get(&f.world, g, ecs.Transform).scale = {20, 1, 20}
	mesh_collider(f, g, .Mesh, BOX_MESH)
	hull := spawn_at(f, {0, 3, 0})
	ecs.add(&f.world, hull, DEFAULT_RIGID_BODY)
	mesh_collider(f, hull, .Convex_Mesh, BOX_MESH)
	moving := spawn_at(f, {3, 3, 0})
	ecs.add(&f.world, moving, DEFAULT_RIGID_BODY)
	mesh_collider(f, moving, .Mesh, BOX_MESH)
	lost := spawn_at(f, {6, 3, 0})
	mesh_collider(f, lost, .Mesh, MISSING)
	ticks(f, 1)
	ground := ecs.get(&f.world, g, Physics_Body).body
	testing.expect(t, ground.generation != 0)
	ticks(f, 179)
	testing.expect_value(t, ecs.get(&f.world, g, Physics_Body).body, ground)
	testing.expect(t, ecs.get(&f.world, g, Physics_Body).body.generation != 0)
	testing.expectf(
		t,
		height(f, hull) < 3 && height(f, hull) > 0,
		"the hull fell onto the mesh: %v",
		height(f, hull),
	)
	testing.expectf(
		t,
		height(f, moving) < 3 && height(f, moving) > 0,
		"so did the dynamic mesh, as its hull: %v",
		height(f, moving),
	)
	testing.expect_value(t, ecs.get(&f.world, lost, Physics_Body).body, core_physics.Body{})
	hit, ok := raycast(&f.physics, &f.world, ecs.position_from_meters({8, 10, 8}), {0, -1, 0}, 20)
	testing.expect(t, ok && hit.entity == g, "a ray from above hits the scaled mesh")
}

// A backend without Joints and Characters: a joint and a character are ignored, with a warning each, and the box falls.
@(test)
features_gate_components :: proc(t: ^testing.T) {
	f := setup(t, null = true)
	defer teardown(t, f)
	f.platform.physics.info = proc "c" () -> core_physics.Backend_Info {
		return {
			api_version = core_physics.API_VERSION,
			features = {.Rigid_Bodies},
			layout = core_physics.layout_signature(),
			name = "test",
		}
	}
	destroy(&f.physics)
	testing.expect(t, init(&f.physics, &f.platform, assets = &f.assets))
	register(&f.physics, &f.world)
	b := box(f, {0, 5, 0})
	point_joint(f, b, {0, 1, 0})
	walker := spawn_at(f, {3, 0, 0})
	ecs.add(&f.world, walker, DEFAULT_CHARACTER)
	ticks(f, 2)
	testing.expect(t, ecs.has(&f.world, b, Physics_Body))
	testing.expect(t, !ecs.has(&f.world, b, Physics_Joint), "the joint is ignored")
	testing.expect(t, .Joints in f.physics.warned, "and warned about")
	testing.expect_value(t, ecs.get(&f.world, walker, Physics_Character).body, core_physics.Body{})
	testing.expect(t, .Characters in f.physics.warned, "and so is the character")
}

@(private = "file")
character :: proc(f: ^Fixture, meters: [3]f64) -> ecs.Entity {
	e := spawn_at(f, meters)
	ecs.add(&f.world, e, DEFAULT_CHARACTER)
	return e
}

@(private = "file")
position :: proc(f: ^Fixture, e: ecs.Entity) -> [3]f64 {
	return ecs.position_to_meters(ecs.get(&f.world, e, ecs.Transform).position)
}

// A Character walks on the ground: the sync makes its character, a Physics_Character and a Previous_Transform, and no
// Physics_Body; a move with the backend's gravity walks it along the ground, and the write-back gives its Transform,
// its velocity and its ground. A ray hits it, and one that ignores it hits the ground.
@(test)
characters_walk :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(t, f)
	g := ground(f)
	e := character(f, {0, 0.1, 0})
	ticks(f, 1)
	testing.expect(t, ecs.has(&f.world, e, Physics_Character))
	testing.expect(t, ecs.has(&f.world, e, ecs.Previous_Transform))
	testing.expect(t, !ecs.has(&f.world, e, Physics_Body))
	testing.expect(t, character_move(effects(&f.physics), &f.world, e, {2, 0, 0}, gravity = true))
	ticks(f, 60)
	p := position(f, e)
	testing.expectf(t, p.x > 1 && abs(p.y) < 0.5, "it walked on the ground: %v", p)
	pc := ecs.get(&f.world, e, Physics_Character)
	testing.expect_value(t, pc.ground, Ground_State.Ground)
	testing.expect_value(t, pc.ground_entity, g)
	testing.expectf(t, pc.velocity.x > 1, "along its velocity: %v", pc.velocity)

	above := ecs.position_from_meters({p.x, 10, p.z})
	hit, ok := raycast(&f.physics, &f.world, above, {0, -1, 0}, 20)
	testing.expect(t, ok && hit.entity == e, "a ray hits the character")
	ignore := []ecs.Entity{e}
	hit, ok = raycast(
		&f.physics,
		&f.world,
		above,
		{0, -1, 0},
		20,
		{layers = max(u32), ignore = ignore},
	)
	testing.expect(t, ok && hit.entity == g, "and one that ignores it hits the ground")
	testing.expect(
		t,
		!character_move(effects(&f.physics), &f.world, g, {1, 0, 0}),
		"a body is not a character",
	)
}

// On the null backend, a character moves by its velocity. A Transform write teleports it, an inactive one stays, a new
// size keeps it, at its velocity, and another change of its Character makes it again with a new handle.
@(test)
characters_change :: proc(t: ^testing.T) {
	f := setup(t, null = true)
	defer teardown(t, f)
	e := character(f, {0, 5, 0})
	ticks(f, 1)
	character_move(effects(&f.physics), &f.world, e, {1, 0, 0})
	ticks(f, 60)
	testing.expectf(
		t,
		abs(position(f, e).x - 1) < 1e-3,
		"it moved by its velocity: %v",
		position(f, e),
	)

	ecs.get(&f.world, e, ecs.Transform).position = ecs.position_from_meters({10, 5, 0})
	ticks(f, 1)
	testing.expectf(
		t,
		abs(position(f, e).x - (10 + 1.0 / 60)) < 1e-3,
		"a Transform write teleports it: %v",
		position(f, e),
	)

	ecs.set_active(&f.world, e, false)
	ticks(f, 30)
	testing.expectf(
		t,
		abs(position(f, e).x - (10 + 1.0 / 60)) < 1e-3,
		"an inactive character stays: %v",
		position(f, e),
	)
	testing.expect(
		t,
		f.physics.records[ecs.get(&f.world, e, Physics_Character).body.index].disabled,
	)
	ecs.set_active(&f.world, e, true)

	old := ecs.get(&f.world, e, Physics_Character).body
	before := position(f, e).x
	c := ecs.get(&f.world, e, Character)
	c.radius, c.height = 0.4, 1
	ticks(f, 1)
	pc := ecs.get(&f.world, e, Physics_Character)
	testing.expect_value(t, pc.body, old)
	testing.expect(t, pc.radius == 0.4 && pc.height == 1, "a new size is the capsule's")
	testing.expectf(
		t,
		abs(position(f, e).x - (before + 1.0 / 60)) < 1e-3,
		"and keeps the character at its velocity: %v",
		position(f, e),
	)

	c = ecs.get(&f.world, e, Character)
	c.max_slope = 30
	ticks(f, 1)
	testing.expect(
		t,
		ecs.get(&f.world, e, Physics_Character).body != old,
		"a changed Character is made again",
	)
	testing.expect(t, !pool_valid(&f.physics.bodies, core_physics.Handle(old)))
}

// A Character is its entity's body: its Rigid_Body and Collider make none, with a warning. Without the Character, the
// character is destroyed, and they make a body.
@(test)
a_character_is_its_entitys_body :: proc(t: ^testing.T) {
	f := setup(t, null = true, quiet = true)
	defer teardown(t, f)
	e := box(f, {0, 5, 0})
	ecs.add(&f.world, e, DEFAULT_CHARACTER)
	ticks(f, 1)
	testing.expect(t, !ecs.has(&f.world, e, Physics_Body), "the Character wins")
	handle := ecs.get(&f.world, e, Physics_Character).body
	testing.expect(t, pool_valid(&f.physics.bodies, core_physics.Handle(handle)))

	ecs.remove(&f.world, e, Character)
	ticks(f, 2)
	testing.expect(t, !ecs.has(&f.world, e, Physics_Character))
	testing.expect(
		t,
		!pool_valid(&f.physics.bodies, core_physics.Handle(handle)),
		"its handle went back to the pool",
	)
	testing.expect(
		t,
		ecs.has(&f.world, e, Physics_Body),
		"the Rigid_Body and Collider make a body",
	)

	ecs.add(&f.world, e, DEFAULT_CHARACTER)
	ticks(f, 2)
	testing.expect(
		t,
		!ecs.has(&f.world, e, Physics_Body),
		"an entity that becomes a character gives up its body",
	)
	testing.expect(t, ecs.has(&f.world, e, Physics_Character))
}

// Scripts move a character with the controller's gravity, read its ground, and its behaviour hears it land. The
// behaviour's first fixed_update comes before the sync makes the character, which is no error.
@(test)
scripts_move_characters :: proc(t: ^testing.T) {
	f := setup(t, scripts = true)
	defer teardown(t, f)
	ground(f)
	f.box = character(f, {0, 0.2, 0})
	context.user_ptr = f
	_, ok := script.spawn_source(
		&f.runtime,
		"=walker",
		`
local Walker = Behaviour.define("Walker")
function Walker:fixed_update(dt)
	Physics.move_character(self.entity, vector.create(0, 0, 2), true)
end
function Walker:on_collision_enter(other) Test.report(7) end
Test.box():add(Walker)
`,
	)
	testing.expect(t, ok)
	ticks(f, 60)
	_, ok = script.spawn_source(
		&f.runtime,
		"=ground",
		`
local ground = Physics.character_ground(Test.box())
Test.report(Physics.is_grounded(Test.box()) and 1 or 0)
Test.report(ground.state == "ground" and ground.entity ~= nil and ground.normal.y > 0.99 and 1 or 0)
Test.report(Physics.velocity(Test.box()).z)
`,
	)
	testing.expect(t, ok)
	testing.expectf(
		t,
		len(f.reports) == 4 &&
		f.reports[0] == 7 &&
		f.reports[1] == 1 &&
		f.reports[2] == 1 &&
		f.reports[3] > 1,
		"reports %v",
		f.reports[:],
	)

	context.logger = testlog.expected_errors()
	_, ok = script.spawn_source(
		&f.runtime,
		"=bodiless",
		`Physics.move_character(World.spawn(), vector.create(0, 0, 1))`,
	)
	testing.expect(t, !ok, "an entity that is not a character is an error")
}

// write_texture writes a 2D texture blob of one mip into the fixture's cache.
@(private = "file")
write_texture :: proc(
	t: ^testing.T,
	f: ^Fixture,
	guid: format.Guid,
	texture_format: format.Texture_Format,
	size: [2]u32,
	mip: []byte,
) {
	data := format.texture_write(
		{
			guid = guid,
			format = texture_format,
			usage = .Height if texture_format == .R16_Unorm else .Mask,
			size = size,
			mip_count = 1,
			sampler = {wrap = .Clamp},
			mips = mip,
		},
		context.temp_allocator,
	)
	buffer: [32]u8
	path := fmt.tprintf("%s/%s.blob", f.cache, format.guid_format(guid, &buffer))
	testing.expect(t, os.write_entire_file(path, data) == nil)
}

// A height field's samples are at its cells' corners, read bilinearly from the map between the surface's heights,
// scaled; a sample is a hole only where the mask reads 0 at each of the four cells around it, and a cell past the
// rectangle counts as one.
@(test)
height_field_samples :: proc(t: ^testing.T) {
	// A 2 x 2 map: 0 and 1 in the top row, 1 and 1 in the bottom, over a 2 m square of 1 m cells, 3 samples a side.
	height := Texels{{2, 2}, []f32{0, 1, 1, 1}}
	sr := Surface_Renderer {
		size         = {2, 2},
		cell         = 1,
		height_range = {10, 20},
	}
	field := height_field(sr, height, {}, {1, 2, 1}, context.temp_allocator)
	testing.expect_value(t, field.count, [2]u32{3, 3})
	testing.expect_value(t, field.spacing, [2]f32{1, 1})
	// The corner reads the corner texel, clamped; the middle reads the four texels' mean.
	testing.expect_value(t, field.heights[0], 20)
	testing.expect_value(t, field.heights[4], 2 * (10 + 7.5))
	testing.expect_value(t, field.heights[8], 40)

	// Every cell but the last is a hole: the first sample's four cells, three past the rectangle, are all holes, and
	// so is the middle row's first, but the middle sample touches the solid cell.
	mask := Texels{{2, 2}, []f32{0, 0, 0, 1}}
	field = height_field(sr, height, mask, 1, context.temp_allocator)
	hole := core_physics.HEIGHT_FIELD_HOLE
	testing.expect_value(t, field.heights[0], hole)
	testing.expect_value(t, field.heights[1], hole)
	testing.expect_value(t, field.heights[3], hole)
	testing.expect(t, field.heights[4] != hole, "the middle touches the solid cell")
	testing.expect(t, field.heights[8] != hole, "and so does the far corner")

	// A rectangle that the cell does not divide takes whole cells, a little smaller.
	sr.size = {2.5, 1}
	field = height_field(sr, height, {}, 1, context.temp_allocator)
	testing.expect_value(t, field.count, [2]u32{4, 2})
	testing.expectf(t, abs(field.spacing.x - 2.5 / 3) < 1e-6, "spacing %v", field.spacing)
}

// A BC4 block decodes to its endpoints and the values between them.
@(test)
bc4_blocks_decode :: proc(t: ^testing.T) {
	// Endpoints 255 and 0; texels 0, 1 and 2 take the indices 0, 1 and 2, and the rest 7, the last value between.
	block := [8]byte{255, 0, 0b10_001_000, 0xfe, 0xff, 0xff, 0xff, 0xff}
	texels := format.texture_bc4_block(block[:])
	testing.expect_value(t, texels[0], 255)
	testing.expect_value(t, texels[1], 0)
	testing.expect_value(t, texels[2], u8((6 * 255 + 3) / 7))
	testing.expect_value(t, texels[3], u8((255 + 3) / 7))
	values, ok := format.texture_channel(.BC4_Unorm, {2, 2}, block[:], context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, len(values), 4)
	testing.expect_value(t, values[0], 1)
	testing.expect_value(t, values[1], 0)
}

// A terrain's height field: a box falls onto it and not through it, a ray from above hits it at the map's height, a ray
// over its hole passes through, and a change of its Surface_Renderer makes the body again. A dynamic body takes no height field.
@(test)
height_field_colliders :: proc(t: ^testing.T) {
	f := setup(t, quiet = true)
	defer teardown(t, f)
	ecs.register_component(
		&f.world.registry,
		Surface_Renderer,
		ecs.Component_Id(format.SCENE_SURFACE_RENDERER_ID),
	)
	HEIGHT :: format.Guid {
		1  = 3,
		15 = 7,
	}
	MASK :: format.Guid {
		1  = 4,
		15 = 7,
	}
	// A 16 x 16 map at half height, and a mask with a hole of the cells 10 to 13 along both x and z.
	heights := make([]byte, 16 * 16 * 2, context.temp_allocator)
	for i in 0 ..< 16 * 16 {
		heights[2 * i], heights[2 * i + 1] = 0xff, 0x7f
	}
	write_texture(t, f, HEIGHT, .R16_Unorm, {16, 16}, heights)
	mask := make([]byte, 16 * 16 * 4, context.temp_allocator)
	for z in 0 ..< 16 {
		for x in 0 ..< 16 {
			hole := x >= 10 && x <= 13 && z >= 10 && z <= 13
			mask[4 * (z * 16 + x)] = 0 if hole else 255
		}
	}
	write_texture(t, f, MASK, .RGBA8_Unorm, {16, 16}, mask)
	context.logger = testlog.expected_errors()

	terrain := spawn_at(f, {0, 0, 0})
	ecs.add(
		&f.world,
		terrain,
		Surface_Renderer {
			size = {16, 16},
			cell = 1,
			height_range = {0, 4},
			height_map = HEIGHT,
			hole_mask = MASK,
		},
	)
	c := DEFAULT_COLLIDER
	c.shape = .Height_Field
	ecs.add(&f.world, terrain, c)
	b := box(f, {-4, 5, -4})
	sinker := spawn_at(f, {0, 6, 0})
	ecs.add(&f.world, sinker, DEFAULT_RIGID_BODY)
	ecs.add(&f.world, sinker, Surface_Renderer{size = 4, height_map = HEIGHT})
	ecs.add(&f.world, sinker, c)
	ticks(f, 1)
	body := ecs.get(&f.world, terrain, Physics_Body).body
	testing.expect(t, body.generation != 0, "the terrain has a body")
	testing.expect_value(t, ecs.get(&f.world, sinker, Physics_Body).body, core_physics.Body{})
	ticks(f, 179)
	testing.expectf(
		t,
		height(f, b) < 5 && height(f, b) > 1.5,
		"the box fell onto the terrain: %v",
		height(f, b),
	)
	testing.expect_value(t, ecs.get(&f.world, terrain, Physics_Body).body, body)

	hit, ok := raycast(&f.physics, &f.world, ecs.position_from_meters({-6, 10, 6}), {0, -1, 0}, 20)
	testing.expect(t, ok && hit.entity == terrain, "a ray from above hits the terrain")
	testing.expectf(
		t,
		abs(ecs.position_to_meters(hit.position).y - 2) < 0.01,
		"at its height: %v",
		hit.position,
	)
	_, ok = raycast(&f.physics, &f.world, ecs.position_from_meters({4, 10, 4}), {0, -1, 0}, 20)
	testing.expect(t, !ok, "a ray over the hole passes through")

	ecs.get(&f.world, terrain, Surface_Renderer).height_range = {0, 2}
	ticks(f, 1)
	testing.expect(
		t,
		ecs.get(&f.world, terrain, Physics_Body).body != body,
		"a change makes the body again",
	)
}

// virtual_mask_block is the value that a 4 by 4 block of the virtual test mask's mip 0 holds, where x and y count blocks:
// 0, a hole, in the blocks over texels 64 to 127 along both axes, and from 1 to 200 elsewhere.
@(private = "file")
virtual_mask_block :: proc(x, y: int) -> u8 {
	if x >= 16 && x < 32 && y >= 16 && y < 32 {
		return 0
	}
	return u8(1 + (x * 7 + y * 13) % 200)
}

@(private = "file")
VIRTUAL_MASK_SIZE :: 256

// virtual_mask_mip0 is the virtual test mask's whole mip 0 as BC4 blocks, whose texels each hold their block's value.
@(private = "file")
virtual_mask_mip0 :: proc() -> []byte {
	blocks := VIRTUAL_MASK_SIZE / 4
	mip := make([]byte, blocks * blocks * 8, context.temp_allocator)
	for y in 0 ..< blocks {
		for x in 0 ..< blocks {
			v := virtual_mask_block(x, y)
			mip[(y * blocks + x) * 8], mip[(y * blocks + x) * 8 + 1] = v, v
		}
	}
	return mip
}

// virtual_mask_page is one page of a BC4 mask, LZ4 compressed: its tile of blocks, from the block of the mip
// at (first_x, first_y) on, which hold value(x, y), clamped to the mip's blocks.
@(private = "file")
virtual_mask_page :: proc(
	first_x, first_y, blocks: int,
	value: proc(x, y: int) -> u8,
) -> format.Texture_Page_Contents {
	tile := format.TEXTURE_PAGE_TEXELS / 4
	payload := make([]byte, tile * tile * 8, context.temp_allocator)
	for by in 0 ..< tile {
		for bx in 0 ..< tile {
			v := value(clamp(first_x + bx, 0, blocks - 1), clamp(first_y + by, 0, blocks - 1))
			payload[(by * tile + bx) * 8], payload[(by * tile + bx) * 8 + 1] = v, v
		}
	}
	scratch := make([]byte, lz4.bound(len(payload)), context.temp_allocator)
	block := slice.clone(lz4.compress(payload, scratch), context.temp_allocator)
	return {record = {size = u32(len(payload)), checksum = hash.fnv32a(block)}, compressed = block}
}

// write_virtual_mask writes the virtual test mask, a 256 by 256 BC4 mask of mip 0 as 4 pages and mip 1 as the root
// page, and returns its blob.
@(private = "file")
write_virtual_mask :: proc(t: ^testing.T, f: ^Fixture, guid: format.Guid) -> []byte {
	pages := make([]format.Texture_Page_Contents, 5, context.temp_allocator)
	for y in 0 ..< 2 {
		for x in 0 ..< 2 {
			pages[y * 2 + x] = virtual_mask_page(
				x * format.TEXTURE_PAGE_SIZE / 4 - 1,
				y * format.TEXTURE_PAGE_SIZE / 4 - 1,
				VIRTUAL_MASK_SIZE / 4,
				virtual_mask_block,
			)
		}
	}
	pages[4] = virtual_mask_page(-1, -1, VIRTUAL_MASK_SIZE / 8, proc(x, y: int) -> u8 {return 9})
	pages[4].record.flags = {.Root}
	size := [2]u32{VIRTUAL_MASK_SIZE, VIRTUAL_MASK_SIZE}
	mip_count := u32(9)
	tail_mip := format.texture_tail_mip(size, mip_count)
	testing.expect_value(t, tail_mip, 2)
	data := format.texture_write(
		{
			guid = guid,
			format = .BC4_Unorm,
			usage = .Mask,
			size = size,
			mip_count = mip_count,
			sampler = {wrap = .Clamp},
			mips = make(
				[]byte,
				format.texture_tail_size(.BC4_Unorm, size, tail_mip, mip_count),
				context.temp_allocator,
			),
			flags = {.Virtual},
			pages = pages,
		},
		context.temp_allocator,
	)
	write_blob(t, f, guid, data)
	return data
}

@(private = "file")
write_blob :: proc(t: ^testing.T, f: ^Fixture, guid: format.Guid, data: []byte) {
	buffer: [32]u8
	path := fmt.tprintf("%s/%s.blob", f.cache, format.guid_format(guid, &buffer))
	testing.expect(t, os.write_entire_file(path, data) == nil)
}

// A virtual mask's mip 0 is in pages that are not in its head: texture_texels reads them, and the texels are the
// source's, so the field has the mask's holes.
@(test)
virtual_masks_are_read_from_their_pages :: proc(t: ^testing.T) {
	f := setup(t, quiet = true)
	defer teardown(t, f)
	MASK :: format.Guid {
		1  = 5,
		15 = 7,
	}
	write_virtual_mask(t, f, MASK)

	mask, ok := texture_texels(&f.physics, MASK)
	testing.expect(t, ok, "the mask is read")
	testing.expect_value(t, mask.size, [2]u32{VIRTUAL_MASK_SIZE, VIRTUAL_MASK_SIZE})
	expected, _ := format.texture_channel(
		.BC4_Unorm,
		mask.size,
		virtual_mask_mip0(),
		context.temp_allocator,
	)
	testing.expect_value(t, len(mask.values), len(expected))
	same := len(mask.values) == len(expected)
	for v, i in mask.values {
		same &&= i < len(expected) && v == expected[i]
	}
	testing.expect(t, same, "its mip 0 is the source's")

	// A 16 by 16 grid of 16 m cells: the cells 4 to 7 along both axes are holes, so the samples with a hole at each of
	// their four cells, 5 to 7, are.
	sr := Surface_Renderer {
		size = {256, 256},
		cell = 16,
	}
	height := Texels{{1, 1}, []f32{0.5}}
	field := height_field(sr, height, mask, 1, context.temp_allocator)
	testing.expect_value(t, field.count, [2]u32{17, 17})
	hole := core_physics.HEIGHT_FIELD_HOLE
	for j in 0 ..< 17 {
		for i in 0 ..< 17 {
			inside := i >= 5 && i <= 7 && j >= 5 && j <= 7
			testing.expectf(
				t,
				(field.heights[j * 17 + i] == hole) == inside,
				"sample %d, %d: hole is %v",
				i,
				j,
				inside,
			)
		}
	}
}

// A virtual mask makes a height field's holes in a body: a ray over its hole passes, and one over the rest hits.
@(test)
virtual_mask_height_field_collides :: proc(t: ^testing.T) {
	f := setup(t, quiet = true)
	defer teardown(t, f)
	ecs.register_component(
		&f.world.registry,
		Surface_Renderer,
		ecs.Component_Id(format.SCENE_SURFACE_RENDERER_ID),
	)
	HEIGHT :: format.Guid {
		1  = 6,
		15 = 7,
	}
	MASK :: format.Guid {
		1  = 5,
		15 = 7,
	}
	heights := make([]byte, 16 * 16 * 2, context.temp_allocator)
	for i in 0 ..< 16 * 16 {
		heights[2 * i], heights[2 * i + 1] = 0xff, 0x7f
	}
	write_texture(t, f, HEIGHT, .R16_Unorm, {16, 16}, heights)
	write_virtual_mask(t, f, MASK)

	terrain := spawn_at(f, {0, 0, 0})
	ecs.add(
		&f.world,
		terrain,
		Surface_Renderer {
			size = {256, 256},
			cell = 16,
			height_range = {0, 4},
			height_map = HEIGHT,
			hole_mask = MASK,
		},
	)
	c := DEFAULT_COLLIDER
	c.shape = .Height_Field
	ecs.add(&f.world, terrain, c)
	ticks(f, 1)
	testing.expect(
		t,
		ecs.get(&f.world, terrain, Physics_Body).body.generation != 0,
		"the terrain has a body",
	)
	// The hole is the texels 64 to 127, which are 192 m to 128 m from the surface's far corner, -64 to 0 m from its middle.
	_, ok := raycast(
		&f.physics,
		&f.world,
		ecs.position_from_meters({-32, 10, -32}),
		{0, -1, 0},
		20,
	)
	testing.expect(t, !ok, "a ray over the hole passes through")
	hit: Hit
	hit, ok = raycast(&f.physics, &f.world, ecs.position_from_meters({64, 10, 64}), {0, -1, 0}, 20)
	testing.expect(t, ok && hit.entity == terrain, "a ray over the rest hits the terrain")
}

// A virtual mask whose blob is cut short, or whose page is not the table's, is not read, and nothing panics.
@(test)
virtual_masks_that_are_corrupt_fail_cleanly :: proc(t: ^testing.T) {
	f := setup(t, quiet = true)
	defer teardown(t, f)
	CUT :: format.Guid {
		1  = 8,
		15 = 7,
	}
	CORRUPT :: format.Guid {
		1  = 9,
		15 = 7,
	}
	context.logger = testlog.expected_errors()
	data := write_virtual_mask(t, f, CUT)
	size, is_virtual := format.texture_head_size(data)
	testing.expect(t, is_virtual)
	// The head and a piece of the first page's block: the pages are not all there.
	cut := slice.clone(data[:size + 10], context.temp_allocator)
	write_blob(t, f, CUT, cut)
	_, ok := texture_texels(&f.physics, CUT)
	testing.expect(t, !ok, "a blob that is cut short is not read")

	corrupt := slice.clone(data, context.temp_allocator)
	corrupt[len(corrupt) - 1] ~= 0xff
	write_blob(t, f, CORRUPT, corrupt)
	_, ok = texture_texels(&f.physics, CORRUPT)
	testing.expect(t, !ok, "a page that is not the table's is not read")
}

@(private = "file")
bodies_made :: proc(f: ^Fixture, entities: []ecs.Entity) -> (count: int) {
	for e in entities {
		if ecs.has(&f.world, e, Physics_Body) {
			count += 1
		}
	}
	return
}

// The bodies of a scene that is loading come LOADING_BODIES_PER_SYNC at a sync, disabled. The scene is listed until
// every body exists, and the bodies come into the simulation when Loading goes.
@(test)
loading_bodies_come_a_few_at_a_time_and_wait_disabled :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(t, f)
	w := &f.world
	boxes: [100]ecs.Entity
	for &e, i in boxes {
		e = box(f, {f64(i) * 3, 5, 0})
		ecs.add(w, e, ecs.Loading{scene = 5})
	}
	ecs.update_activity(w)
	scenes := loading_scenes(&f.physics, w, context.temp_allocator)
	testing.expect_value(t, len(scenes), 1)

	made := 0
	for round in 1 ..= 4 {
		ticks(f, 1)
		now := bodies_made(f, boxes[:])
		testing.expect(t, now - made <= LOADING_BODIES_PER_SYNC)
		testing.expect(t, now > made)
		made = now
		if round < 4 {
			testing.expect(t, len(loading_scenes(&f.physics, w, context.temp_allocator)) == 1)
		}
	}
	testing.expect_value(t, made, 100)
	testing.expect_value(t, len(loading_scenes(&f.physics, w, context.temp_allocator)), 0)

	for e in boxes {
		pb := ecs.get(w, e, Physics_Body)
		testing.expect(t, f.physics.records[pb.body.index].disabled)
	}
	y := height(f, boxes[0])
	ticks(f, 30)
	testing.expect_value(t, height(f, boxes[0]), y)

	for e in boxes {
		ecs.remove(w, e, ecs.Loading)
	}
	ecs.update_activity(w)
	ticks(f, 30)
	for e in boxes {
		pb := ecs.get(w, e, Physics_Body)
		testing.expect(t, !f.physics.records[pb.body.index].disabled)
	}
	testing.expect(t, height(f, boxes[0]) < y, "a revealed body falls")
}

// A scene never waits for bodies that the backend cannot make.
@(test)
a_backend_without_bodies_lists_no_loading_scene :: proc(t: ^testing.T) {
	f := setup(t, null = true)
	defer teardown(t, f)
	b := box(f, {0, 5, 0})
	ecs.add(&f.world, b, ecs.Loading{scene = 5})
	ecs.update_activity(&f.world)
	testing.expect_value(t, len(loading_scenes(&f.physics, &f.world, context.temp_allocator)), 1)
	f.physics.features -= {.Rigid_Bodies}
	testing.expect_value(t, len(loading_scenes(&f.physics, &f.world, context.temp_allocator)), 0)
	var_state: State
	testing.expect_value(t, len(loading_scenes(&var_state, &f.world, context.temp_allocator)), 0)
}

// A suspended dynamic body is kinematic, as for a cutscene that possesses it (see
// docs/cinematics/possession.md#physics): its Transform moves it, gravity does not, and it pushes a dynamic box. Its
// Rigid_Body stays dynamic. Two holders both resume it before it is dynamic again, with the velocity that it last moved
// at.
@(test)
a_suspended_body_is_kinematic_until_every_holder_resumes_it :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(t, f)
	ground(f)
	mover := box(f, {0, 0.5, 0})
	pushed := box(f, {2, 0.5, 0})
	ticks(f, 30)
	ecs.suspend(&f.world, mover, {.Physics})
	ecs.suspend(&f.world, mover, {.Physics})
	ticks(f, 1)
	testing.expect_value(t, ecs.get(&f.world, mover, Physics_Body).motion, Motion.Kinematic)
	testing.expect_value(t, ecs.get(&f.world, mover, Rigid_Body).motion, Motion.Dynamic)

	// The holder lifts it off the ground and walks it into the box: gravity leaves it, and it pushes the box.
	for i in 1 ..= 60 {
		pose := ecs.get_write(&f.world, mover, ecs.Transform)
		pose.position = ecs.position_from_meters({f64(i) * 0.05, 0.75, 0})
		ticks(f, 1)
	}
	testing.expectf(
		t,
		abs(height(f, mover) - 0.75) < 1e-4,
		"gravity does not move it: %v",
		height(f, mover),
	)
	box_x := ecs.position_to_meters(ecs.get(&f.world, pushed, ecs.Transform).position).x
	testing.expectf(t, box_x > 2.5, "it pushed the box: %v", box_x)

	ecs.resume(&f.world, mover, {.Physics})
	ticks(f, 1)
	testing.expect_value(t, ecs.get(&f.world, mover, Physics_Body).motion, Motion.Kinematic)
	ecs.get_write(&f.world, mover, ecs.Transform).position = ecs.position_from_meters(
		{3.1, 0.75, 0},
	)
	ticks(f, 1)
	ecs.resume(&f.world, mover, {.Physics})
	ticks(f, 1)
	pb := ecs.get(&f.world, mover, Physics_Body)
	testing.expect_value(t, pb.motion, Motion.Dynamic)
	testing.expectf(
		t,
		pb.linear_velocity.x > 1,
		"it keeps the velocity it moved at: %v",
		pb.linear_velocity,
	)
	ticks(f, 60)
	testing.expectf(t, height(f, mover) < 0.6, "it falls again: %v", height(f, mover))
}

// A suspended character leaves the simulation, as an inactive one does, so a Transform write places it and its
// velocity does not move it. Resumed, it moves again.
@(test)
a_suspended_character_leaves_the_simulation :: proc(t: ^testing.T) {
	f := setup(t, null = true)
	defer teardown(t, f)
	e := character(f, {0, 5, 0})
	ticks(f, 1)
	character_move(effects(&f.physics), &f.world, e, {1, 0, 0})
	ticks(f, 1)
	ecs.suspend(&f.world, e, {.Physics})
	ticks(f, 1)
	record := f.physics.records[ecs.get(&f.world, e, Physics_Character).body.index]
	testing.expect(t, record.disabled)
	ecs.get_write(&f.world, e, ecs.Transform).position = ecs.position_from_meters({10, 5, 0})
	ticks(f, 30)
	testing.expectf(
		t,
		abs(position(f, e).x - 10) < 1e-3,
		"it stays where the holder put it: %v",
		position(f, e),
	)
	ecs.resume(&f.world, e, {.Physics})
	ticks(f, 60)
	testing.expectf(t, position(f, e).x > 10.5, "it moves again: %v", position(f, e))
}

// A wall that a door cut, as the editor's kernel writes it (see docs/editor/mesh-editing.md#cut-meshes), is a mesh
// collider like any other: a ray through the doorway hits nothing, and a ray beside it hits the wall.
@(test)
a_cut_walls_mesh_collider_has_its_opening :: proc(t: ^testing.T) {
	f := setup(t, quiet = true)
	defer teardown(t, f)
	WALL :: format.Guid {
		1  = 3,
		15 = 7,
	}
	text := #load("../asset/format/testdata/cutters/wall_door_a.cut.mesh", string)
	source, _, parsed := format.mesh_text_parse(text, context.temp_allocator)
	testing.expect(t, parsed, "the cut wall parses")
	bake := format.mesh_bake(source, context.temp_allocator)
	positions := make([][3]f32, len(bake.vertices), context.temp_allocator)
	for v, i in bake.vertices {
		positions[i] = v.position
	}
	// The bake's fronts are clockwise, and a collider's are counter-clockwise, as write_mesh winds them.
	triangles := make([][3]u32, len(bake.indices) / 3, context.temp_allocator)
	for &tri, i in triangles {
		tri = {bake.indices[i * 3], bake.indices[i * 3 + 2], bake.indices[i * 3 + 1]}
	}
	data := format.mesh_write(
		{
			guid = WALL,
			collision_positions = positions,
			collision_triangles = triangles,
			collision_submeshes = make([]u16, len(triangles), context.temp_allocator),
		},
		context.temp_allocator,
	)
	buffer: [32]u8
	path := fmt.tprintf("%s/%s.blob", f.cache, format.guid_format(WALL, &buffer))
	testing.expect(t, os.write_entire_file(path, data) == nil)

	wall := spawn_at(f, {0, 0, 0})
	mesh_collider(f, wall, .Mesh, WALL)
	ticks(f, 1)
	testing.expect(t, ecs.get(&f.world, wall, Physics_Body).body.generation != 0)
	// The opening is 1.2 m wide about z = 0 and 2.3 m high; the wall is 12 m long and 3 m high.
	_, through := raycast(
		&f.physics,
		&f.world,
		ecs.position_from_meters({-5, 1, 0}),
		{1, 0, 0},
		10,
	)
	testing.expect(t, !through, "a ray through the doorway hits nothing")
	hit, beside := raycast(
		&f.physics,
		&f.world,
		ecs.position_from_meters({-5, 1, 3}),
		{1, 0, 0},
		10,
	)
	testing.expect(t, beside && hit.entity == wall, "a ray beside the doorway hits the wall")
	_, lintel := raycast(
		&f.physics,
		&f.world,
		ecs.position_from_meters({-5, 2.6, 0}),
		{1, 0, 0},
		10,
	)
	testing.expect(t, lintel, "a ray over the doorway hits its lintel")
}
