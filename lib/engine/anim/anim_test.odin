package anim

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:os"
import "core:sync"
import "core:testing"

import "cinnabar:core"
import "cinnabar:core/jobs"
import "cinnabar:core/luau"
import core_physics "cinnabar:core/physics"
import physics_host "cinnabar:core/physics/host"
import physics_jolt "cinnabar:core/physics/jolt"
import physics_null "cinnabar:core/physics/null"
import script_host "cinnabar:core/script"
import "cinnabar:engine/asset"
import format "cinnabar:engine/asset/format"
import "cinnabar:engine/ecs"
import "cinnabar:engine/physics"
import "cinnabar:engine/script"

// The scheduler and the physics backends are singletons, and the test runner runs tests on several threads.
@(private)
lock: sync.Mutex

@(private = "file")
SKIN :: "11111111111111111111111111111111"
@(private = "file")
WALK :: "22222222222222222222222222222222"
@(private = "file")
IDLE :: "33333333333333333333333333333333"
@(private = "file")
GRAPH :: "44444444444444444444444444444444"

// Backend is the physics backend that a test's world steps with, if any.
@(private)
Backend :: enum {
	None,
	Null,
	Jolt,
}

@(private)
Fixture :: struct {
	frame:     virtual.Arena,
	platform:  core.Platform_API,
	world:     ecs.World,
	cache:     string,
	assets:    asset.Assets,
	animation: State,
	// With a backend: its host table and the physics, which each tick moves the ragdolls' parts and steps.
	backend:   Backend,
	host:      core_physics.Host,
	physics:   physics.State,
	// With scripts: the runtime, the entity that Test.entity gives, and what Test.report reported, with the tick.
	scripts:   bool,
	runtime:   script.Runtime,
	entity:    ecs.Entity,
	reports:   [dynamic]string,
}

@(private)
guid :: proc(text: string) -> format.Guid {
	g, _ := format.guid_parse(text)
	return g
}

@(private)
near :: proc(a, b: f32) -> bool {
	return abs(a - b) < 1e-4
}

// setup makes a world with the animation's components and system, and a cache of a skin of one joint, Root; a walk,
// a clip of a second that moves Root 2 m along z with markers at 0.5 s; an idle that stands; and a graph of the
// two, idle then walk while speed > 0.1, whose gaze turns Root to look at its target. With a backend, it has physics
// too.
@(private)
setup :: proc(t: ^testing.T, scripts := false, backend := Backend.None) -> ^Fixture {
	sync.lock(&lock)
	testing.expect(t, jobs.init())
	f := new(Fixture)
	testing.expect(t, virtual.arena_init_growing(&f.frame) == nil)
	f.backend = backend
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
		asset_allocator = runtime.heap_allocator(),
		file_read = core.file_read,
		file_modified = core.file_modified,
		time_seconds = proc() -> f64 {return 0},
		script_open = script_host.open,
		script_close = script_host.close,
		script_push_binding = script_host.push_binding,
		script_atom = script_host.atom,
		script_direct_access = script_host.direct_access,
	}
	if backend != .None {
		f.host = physics_host.table(runtime.heap_allocator())
		api := physics_null.load(&f.host) if backend == .Null else physics_jolt.load(&f.host)
		physics_host.bind(api)
		f.platform.physics = api^
	}
	testing.expect(t, ecs.init(&f.world, &f.platform))
	ecs.register_engine_components(&f.world.registry)
	register_components(&f.world.registry)
	physics.register_components(&f.world.registry)
	cache, err := os.make_directory_temp("", "anim_test_*", context.allocator)
	testing.expect(t, err == nil)
	f.cache = cache
	asset.init(&f.assets, &f.platform, asset.loose_cache(f.cache))
	register(&f.animation, &f.world, &f.assets)
	if backend != .None {
		testing.expect(t, physics.init(&f.physics, &f.platform, assets = &f.assets))
		physics.register(&f.physics, &f.world)
	}
	if scripts {
		f.scripts = true
		f.reports = make([dynamic]string)
		script.register_components(&f.world.registry)
		context.user_ptr = f
		testing.expect(
			t,
			script.init(&f.runtime, &f.platform, &f.world, nil, register_test_scripts),
		)
	}

	write_blob(
		t,
		f,
		SKIN,
		format.skin_write(
			{
				guid = guid(SKIN),
				key = 1,
				joints = {
					{
						name = "Root",
						parent = -1,
						inverse_bind = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}},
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
		WALK,
		format.animation_write(
			{
				guid = guid(WALK),
				key = 2,
				skin = guid(SKIN),
				joint_count = 1,
				duration = 1,
				channels = {
					{
						joint = 0,
						path = .Translation,
						interpolation = .Linear,
						first_key = 0,
						key_count = 2,
						first_value = 0,
					},
				},
				times = {0, 1},
				values = {0, 0, 0, 0, 0, 2},
			},
			context.temp_allocator,
		),
	)
	write_blob(
		t,
		f,
		IDLE,
		format.animation_write(
			{
				guid = guid(IDLE),
				key = 3,
				skin = guid(SKIN),
				joint_count = 1,
				duration = 1,
				channels = {
					{
						joint = 0,
						path = .Translation,
						interpolation = .Linear,
						first_key = 0,
						key_count = 1,
						first_value = 0,
					},
				},
				times = {0},
				values = {0, 0, 0},
			},
			context.temp_allocator,
		),
	)
	write_blob(
		t,
		f,
		GRAPH,
		format.animation_graph_write(
			{
				guid        = guid(GRAPH),
				key         = 4,
				root_motion = "Root",
				parameters  = {{name = "speed", kind = .Float}},
				clips       = {
					{name = "idle", clip = guid(IDLE)},
					{name = "walk", clip = guid(WALK), markers = {{time = 0.5, event = 0}}},
					{name = "lean", clip = guid(WALK)},
				},
				events      = {
					{
						name = "footstep",
						args = {{kind = .Text, text = "left"}, {kind = .Number, number = 2}},
					},
				},
				states      = {
					{
						name = "idle",
						motion = .Clip,
						parameter = format.ANIMATION_GRAPH_NONE,
						points = {{clip = 0}},
						speed = 1,
						loop = true,
						enter_event = format.ANIMATION_GRAPH_NONE,
						exit_event = format.ANIMATION_GRAPH_NONE,
					},
					{
						name = "walk",
						motion = .Clip,
						parameter = format.ANIMATION_GRAPH_NONE,
						points = {{clip = 1}},
						speed = 1,
						loop = true,
						enter_event = format.ANIMATION_GRAPH_NONE,
						exit_event = format.ANIMATION_GRAPH_NONE,
					},
					// A layer that weighs nothing until gameplay sets it, so it adds nothing to the other tests' poses.
					{
						name = "lean",
						layer = 1,
						motion = .Clip,
						parameter = format.ANIMATION_GRAPH_NONE,
						points = {{clip = 2}},
						speed = 1,
						loop = true,
						enter_event = format.ANIMATION_GRAPH_NONE,
						exit_event = format.ANIMATION_GRAPH_NONE,
					},
				},
				layers      = {{name = "upper", mask = 0, weight = 0, entry = 2}},
				masks       = {{name = "top", joints = {{name = "Root", weight = 0.5}}}},
				ik          = {
					{
						name = "gaze",
						kind = .Look_At,
						joints = {"Root", "", ""},
						direction = {0, 0, 1},
						limit = math.PI,
					},
				},
				transitions = {
					{
						from = 0,
						to = 1,
						conditions = {{parameter = 0, op = .Greater, value = 0.1}},
						exit_time = -1,
					},
				},
			},
			context.temp_allocator,
		),
	)
	return f
}

// register_test_scripts defines the Animation and Ragdoll libraries, the Physics library with a backend, Test.entity,
// and Test.report, which keeps its arguments and the
// tick that it ran in.
@(private = "file")
register_test_scripts :: proc(r: ^script.Runtime) {
	f := (^Fixture)(context.user_ptr)
	register_scripts(r, &f.animation)
	if f.backend != .None {
		physics.register_scripts(r, &f.physics)
	}
	script.define(r, "Test.entity", proc(L: ^luau.State) -> c.int {
		script.push_entity(L, (^Fixture)(context.user_ptr).entity)
		return 1
	})
	script.define(r, "Test.report", proc(L: ^luau.State) -> c.int {
		f := (^Fixture)(context.user_ptr)
		report := fmt.tprintf("%d", f.world.clock.tick)
		for i in 1 ..= luau.gettop(L) {
			report = fmt.tprintf("%s %s", report, string(cstring(luau.L_tolstring(L, i, nil))))
			luau.pop(L, 1)
		}
		append(&f.reports, report)
		return 0
	})
}

@(private)
teardown :: proc(t: ^testing.T, f: ^Fixture) {
	if f.scripts {
		script.destroy(&f.runtime)
		delete(f.reports)
	}
	if f.backend != .None {
		physics.destroy(&f.physics)
		testing.expect_value(t, f.platform.physics.world_destroy_all(), 0)
	}
	destroy(&f.animation)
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

@(private)
write_blob :: proc(t: ^testing.T, f: ^Fixture, name: string, data: []byte) {
	path := fmt.tprintf("%s/%s.blob", f.cache, name)
	testing.expect(t, os.write_entire_file(path, data) == nil)
}

// frame runs a frame of n fixed ticks as the frame code does, ending halfway into the next tick. With a backend, each
// tick moves the ragdolls' parts and steps the physics after the scripts.
@(private)
frame :: proc(f: ^Fixture, n: int) {
	free_all(f.platform.frame_allocator)
	prepare(&f.animation, &f.world)
	begin_frame(&f.animation)
	if f.backend != .None {
		physics.begin_frame(&f.physics)
	}
	clock := &f.world.clock
	// To halfway into the tick after the n-th: a tick's length in nanoseconds is rounded.
	end :=
		ecs.tick_start(clock, clock.tick + u64(n)) +
		(ecs.tick_start(clock, clock.tick + u64(n) + 1) -
				ecs.tick_start(clock, clock.tick + u64(n))) /
			2
	it := ecs.begin_ticks(&f.world, end - clock.time)
	for ecs.next_tick(&it) {
		ecs.run_tick_systems(&it, f)
		if f.scripts {
			context.user_ptr = f
			script.fixed_update(&f.runtime, &it, {})
		}
		tick_attached(&f.animation, &f.world)
		ecs.update_transforms(&f.world)
		if f.backend != .None {
			tick_ragdolls(&f.animation, &f.world)
			physics.tick(&f.physics, &f.world)
		}
		if f.scripts {
			send_events(&f.animation, &f.world, &f.runtime)
			script.fixed_events(&f.runtime)
		}
		ecs.update_transforms(&f.world)
	}
}

@(private)
spawn :: proc(f: ^Fixture, a: Animator, root_motion := false) -> ecs.Entity {
	e := ecs.spawn(&f.world)
	ecs.add(&f.world, e, ecs.Transform{rotation = 1, scale = 1})
	ecs.add(&f.world, e, a)
	if root_motion {
		ecs.add(&f.world, e, Root_Motion{})
	}
	return e
}

@(private = "file")
tick_seconds :: proc(f: ^Fixture) -> f32 {
	return 1 / f32(f.world.clock.tick_rate)
}

@(test)
a_clip_without_a_graph_plays_in_fixed_ticks :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(t, f)
	a := DEFAULT_ANIMATOR
	a.clip = guid(WALK)
	e := spawn(f, a)
	frame(f, 3)
	animator := ecs.get(&f.world, e, Animator)
	testing.expect(t, near(animator.time, 3 * tick_seconds(f)), "three ticks of the clip")

	// Presented halfway into the next tick, Root is half a tick back from the last tick's place.
	poses := present(&f.animation, &f.world, f.platform.frame_allocator)
	testing.expect_value(t, len(poses), 1)
	if len(poses) == 1 {
		z := poses[0].palette[0][2][3]
		testing.expect(t, near(z, 2 * 2.5 * tick_seconds(f)), "between the last two ticks")
	}

	animator.playing = false
	frame(f, 2)
	testing.expect(t, near(animator.time, 3 * tick_seconds(f)), "a stopped Animator holds")
}

@(test)
a_graph_moves_by_the_parameters_that_gameplay_sets :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(t, f)
	a := DEFAULT_ANIMATOR
	a.graph = guid(GRAPH)
	e := spawn(f, a)
	frame(f, 2)
	animator := ecs.get(&f.world, e, Animator)
	testing.expect_value(t, animator.state, 0)
	testing.expect_value(t, state_name(&f.animation, animator), "idle")

	index, kind, ok := parameter(&f.animation, animator, "speed")
	testing.expect(t, ok && kind == .Float)
	set_parameter(animator, index, 1)
	frame(f, 1)
	testing.expect_value(t, state_name(&f.animation, animator), "walk")
	_, _, missing := parameter(&f.animation, animator, "jump")
	testing.expect(t, !missing)
}

@(test)
events_keep_their_order_for_the_tick_and_the_frame :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(t, f)
	a := DEFAULT_ANIMATOR
	a.graph = guid(GRAPH)
	first := spawn(f, a)
	second := spawn(f, a)
	frame(f, 1)
	for e in ([]ecs.Entity{first, second}) {
		animator := ecs.get(&f.world, e, Animator)
		index, _, _ := parameter(&f.animation, animator, "speed")
		set_parameter(animator, index, 1)
	}
	// Walk starts at the next tick; its marker at 0.5 s is in the tick that reaches it.
	ticks := int(math.ceil(0.5 / tick_seconds(f)))
	for _ in 0 ..< ticks {
		testing.expect_value(t, len(frame_events(&f.animation)), 0)
		frame(f, 1)
	}
	events := frame_events(&f.animation)
	testing.expect_value(t, len(events), 2)
	if len(events) == 2 {
		testing.expect_value(t, events[0].entity, first)
		testing.expect_value(t, events[1].entity, second)
		testing.expect_value(t, events[0].name, "footstep")
		testing.expect_value(t, events[0].state, "walk")
		testing.expect_value(t, events[0].args[0].(string), "left")
		testing.expect_value(t, events[0].args[1].(f64), 2)
	}
	testing.expect_value(t, len(tick_events(&f.animation)), 2)
	// The next tick has none, so the last tick's are no longer the ones that tick_events gives.
	frame(f, 1)
	testing.expect_value(t, len(tick_events(&f.animation)), 0)
	testing.expect_value(t, len(frame_events(&f.animation)), 0)
}

@(test)
root_motion_is_reported_and_the_entity_does_not_move :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(t, f)
	a := DEFAULT_ANIMATOR
	a.clip = guid(WALK)
	a.graph = guid(GRAPH)
	e := spawn(f, a, root_motion = true)
	frame(f, 1)
	animator := ecs.get(&f.world, e, Animator)
	index, _, _ := parameter(&f.animation, animator, "speed")
	set_parameter(animator, index, 1)
	frame(f, 2)
	m := ecs.get(&f.world, e, Root_Motion)
	step := 2 * tick_seconds(f)
	testing.expect(t, near(m.translation.z, step), "a tick of walk moves Root 2 m a second")
	testing.expect(t, near(m.frame_translation.z, 2 * step), "the frame's two ticks")
	transform := ecs.get(&f.world, e, ecs.Transform)
	testing.expect_value(t, transform.position, ecs.World_Position{})

	// The pose leaves the motion out: Root stays at its rest place.
	poses := present(&f.animation, &f.world, f.platform.frame_allocator)
	testing.expect(t, len(poses) == 1 && near(poses[0].palette[0][2][3], 0))

	delta, _, ok := root_motion_world(&f.world, e)
	testing.expect(t, ok && near(delta.z, step))
}

@(test)
a_changed_graph_starts_again_with_the_parameters_that_it_still_has :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(t, f)
	a := DEFAULT_ANIMATOR
	a.graph = guid(GRAPH)
	e := spawn(f, a)
	frame(f, 1)
	animator := ecs.get(&f.world, e, Animator)
	index, _, _ := parameter(&f.animation, animator, "speed")
	set_parameter(animator, index, 0.05)
	upper, _ := layer(&f.animation, animator, "upper")
	set_layer_weight(animator, upper, 0.75)
	// As if the graph's blob had changed: the next prepare starts the instance again.
	animator.instance.key = 99
	animator.instance.layers[0].state = 1
	frame(f, 1)
	testing.expect_value(t, animator.instance.key, 4)
	testing.expect_value(t, animator.state, 0)
	testing.expect(t, near(animator.instance.parameters[index], 0.05))
	// A layer keeps its weight by its name, as a parameter keeps its value.
	testing.expect(t, near(animator.instance.layers[upper].weight, 0.75))
	testing.expect(t, near(animator.instance.layers[upper].ticked_weight, 0.75))
}

@(test)
a_behaviour_gets_the_graphs_events_in_the_tick_that_raises_them :: proc(t: ^testing.T) {
	f := setup(t, scripts = true)
	defer teardown(t, f)
	a := DEFAULT_ANIMATOR
	a.graph = guid(GRAPH)
	f.entity = spawn(f, a)
	context.user_ptr = f
	_, ok := script.spawn_source(
		&f.runtime,
		"=listener",
		`
local Listener = Behaviour.define("Listener")
function Listener:fixed_update(dt)
	if not self.set then
		self.set = true
		Animation.set_float(self.entity, "speed", 1)
		Test.report("set", Animation.get_float(self.entity, "speed"), Animation.state(self.entity))
		Test.report("unknown", (pcall(Animation.set_float, self.entity, "jump", 1)))
		Test.report("kind", (pcall(Animation.trigger, self.entity, "speed")))
		Animation.set_layer_weight(self.entity, "upper", 0.25)
		Test.report("layer", (pcall(Animation.set_layer_weight, self.entity, "lower", 1)))
	end
end
function Listener:on_animation_event(name, side, count)
	Test.report(name, side, count, Animation.state(self.entity))
end
Test.entity():add(Listener)
`,
	)
	testing.expect(t, ok)
	// The behaviour sets speed in the first tick's fixed step, so walk starts in the second tick, a tick into its clip,
	// and its marker at 0.5 s is in the tick that reaches it.
	start := f.world.clock.tick
	ticks := int(math.ceil(0.5 / tick_seconds(f)))
	for _ in 0 ..< ticks + 2 {
		frame(f, 1)
	}
	testing.expect_value(t, len(f.reports), 5)
	if len(f.reports) == 5 {
		testing.expect_value(t, f.reports[0], fmt.tprintf("%d set 1 idle", start))
		testing.expect_value(t, f.reports[1], fmt.tprintf("%d unknown false", start))
		testing.expect_value(t, f.reports[2], fmt.tprintf("%d kind false", start))
		testing.expect_value(t, f.reports[3], fmt.tprintf("%d layer false", start))
		testing.expect_value(
			t,
			f.reports[4],
			fmt.tprintf("%d footstep left 2 walk", start + u64(ticks)),
		)
	}
	animator := ecs.get(&f.world, f.entity, Animator)
	testing.expect(
		t,
		near(animator.instance.layers[1].weight, 0.25),
		"a layer's weight by its name",
	)
}

@(test)
a_layer_blends_by_its_mask_on_the_skin_and_the_weight_that_gameplay_sets :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(t, f)
	a := DEFAULT_ANIMATOR
	a.graph = guid(GRAPH)
	e := spawn(f, a)
	frame(f, 1)
	animator := ecs.get(&f.world, e, Animator)
	r, ready := ready_graph(&f.animation, animator)
	testing.expect(t, ready)
	if !ready {
		return
	}
	// The mask names Root, the skin's one joint, at half its weight, which only a graph loaded to pose has.
	testing.expect(t, len(r.graph.masks) == 0, "the ticks read no mask")
	posed := load_graph(&f.animation, animator, f.platform.frame_allocator, pose = true)
	testing.expect(t, len(posed.graph.masks) == 1 && near(posed.graph.masks[0][0], 0.5))
	// At its weight of 0, the layer adds nothing to idle, which stands at the origin.
	poses := present(&f.animation, &f.world, f.platform.frame_allocator)
	testing.expect(t, len(poses) == 1 && near(poses[0].palette[0][2][3], 0))

	index, found := layer(&f.animation, animator, "upper")
	testing.expect(t, found && index == 1)
	_, found = layer(&f.animation, animator, "")
	testing.expect(t, !found, "the base has no name")
	set_layer_weight(animator, index, 2)
	testing.expect(t, near(animator.instance.layers[1].weight, 1), "a weight is at most 1")
	// Two more ticks take the weight; the layer's walk is 2.5 ticks in, half of it under the mask.
	frame(f, 2)
	poses = present(&f.animation, &f.world, f.platform.frame_allocator)
	if testing.expect_value(t, len(poses), 1) {
		testing.expect(t, near(poses[0].palette[0][2][3], 0.5 * 2 * 2.5 * tick_seconds(f)))
	}
}

// A script gives a target in the world, which the Ik_Targets keeps in the model's space. The next tick's start makes it
// the previous, and presentation looks at the target between the two, by alpha.
@(test)
a_script_gives_ik_targets_that_presentation_interpolates_from_the_ticks_start :: proc(
	t: ^testing.T,
) {
	f := setup(t, scripts = true)
	defer teardown(t, f)
	a := DEFAULT_ANIMATOR
	a.graph = guid(GRAPH)
	f.entity = spawn(f, a)
	ecs.add(&f.world, f.entity, Ik_Targets{})
	// Turned a quarter about y, so the model's +x is the world's -z.
	ecs.get(&f.world, f.entity, ecs.Transform).rotation = linalg.quaternion_angle_axis_f32(
		math.PI / 2,
		{0, 1, 0},
	)
	context.user_ptr = f
	_, ok := script.spawn_source(
		&f.runtime,
		"=looker",
		`
local Looker = Behaviour.define("Looker")
function Looker:fixed_update(dt)
	if not self.set then
		self.set = true
		Animation.set_ik_target(self.entity, "gaze", WorldPosition.from_meters(0, 0, -1))
		Animation.set_ik_weight(self.entity, "gaze", 1)
		Test.report("unknown", (pcall(Animation.set_ik_weight, self.entity, "nose", 1)))
	end
end
Test.entity():add(Looker)
`,
	)
	testing.expect(t, ok)
	// look is the direction that Root's +z looks along in the presented pose.
	look :: proc(f: ^Fixture) -> [3]f32 {
		poses := present(&f.animation, &f.world, f.platform.frame_allocator)
		if len(poses) != 1 {
			return {}
		}
		m := poses[0].palette[0]
		return {m[0][2], m[1][2], m[2][2]}
	}
	frame(f, 1)
	targets := ecs.get(&f.world, f.entity, Ik_Targets)
	testing.expect_value(t, len(f.reports), 1)
	if len(f.reports) == 1 {
		testing.expect_value(
			t,
			f.reports[0],
			fmt.tprintf("%d unknown false", f.world.clock.tick - 1),
		)
	}
	position := targets.targets[0].position
	testing.expectf(
		t,
		near(position.x, 1) && near(position.z, 0),
		"the target is at %v in the model",
		position,
	)
	testing.expect_value(t, targets.previous[0].weight, 0)
	// Halfway into the next tick, the goal weighs half, from where its target is, so Root turns 45° toward +x.
	half := look(f)
	testing.expectf(
		t,
		near(half.x, math.SQRT_TWO / 2) && near(half.z, math.SQRT_TWO / 2),
		"it looks along %v",
		half,
	)
	frame(f, 1)
	testing.expect(
		t,
		targets.previous[0] == targets.targets[0],
		"the tick's start keeps the last tick's targets",
	)
	whole := look(f)
	testing.expectf(t, near(whole.x, 1) && near(whole.z, 0), "it looks along %v", whole)
}

// Once the frame ends, the graphs that prepare made are gone, since asset.poll can free their blobs: an Animator finds
// no graph until the next prepare, which finds it again.
@(test)
an_animator_has_no_graph_between_frames :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(t, f)
	a := DEFAULT_ANIMATOR
	a.graph = guid(GRAPH)
	e := spawn(f, a)
	frame(f, 1)
	animator := ecs.get(&f.world, e, Animator)
	testing.expect_value(t, state_name(&f.animation, animator), "idle")
	end_frame(&f.animation)
	_, _, found := parameter(&f.animation, animator, "speed")
	testing.expect(t, !found, "an Animator found its graph after the frame ended")
	testing.expect_value(t, state_name(&f.animation, animator), "")
	frame(f, 1)
	_, _, found = parameter(&f.animation, animator, "speed")
	testing.expect(t, found)
}

// edit_frame runs a frame as the frame code does in the editor's Edit: prepare, and no ticks.
@(private = "file")
edit_frame :: proc(f: ^Fixture) {
	free_all(f.platform.frame_allocator)
	prepare(&f.animation, &f.world)
}

// root_z is where an entity's presented pose puts Root along z, or a NaN when it presents no pose.
@(private = "file")
root_z :: proc(f: ^Fixture, e: ecs.Entity) -> f32 {
	for p in present(&f.animation, &f.world, f.platform.frame_allocator) {
		if p.entity == e {
			return p.palette[0][2][3]
		}
	}
	return math.nan_f32()
}

@(test)
a_driven_clip_poses_at_any_time_in_any_order :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(t, f)
	a := DEFAULT_ANIMATOR
	a.clip = guid(IDLE)
	e := spawn(f, a)
	token, ok := begin_drive(&f.animation, &f.world, e)
	testing.expect(t, ok)
	for time in ([]f32{0.75, 0.25, 0.5}) {
		testing.expect(t, drive(&f.world, token, {{clip = guid(WALK), time = time, weight = 1}}))
		edit_frame(f)
		// The walk moves Root 2 m a second, so the clip played to the time puts it there.
		z := root_z(f, e)
		testing.expectf(
			t,
			near(z, 2 * time),
			"at %.2f s, Root at %.3f, not %.3f",
			time,
			z,
			2 * time,
		)
	}
}

@(test)
a_driven_clip_blends_over_the_graph_by_its_weight :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(t, f)
	a := DEFAULT_ANIMATOR
	a.graph = guid(GRAPH)
	e := spawn(f, a)
	edit_frame(f)
	token, _ := begin_drive(&f.animation, &f.world, e)
	// The graph stands in idle, with Root at 0; the walk at 0.5 s puts it at 1.
	for weight in ([]f32{0, 0.5, 1}) {
		drive(
			&f.world,
			token,
			{{clip = guid(WALK), time = 0.5, weight = weight, root_motion = .Reported}},
		)
		edit_frame(f)
		z := root_z(f, e)
		testing.expectf(t, near(z, weight), "at weight %.1f, Root at %.3f", weight, z)
	}
	// In place, the graph's root joint keeps its rest place.
	drive(&f.world, token, {{clip = guid(WALK), time = 0.5, weight = 1}})
	edit_frame(f)
	testing.expect(t, near(root_z(f, e), 0), "an in-place clip moved Root")

	end_drive(&f.world, token)
	testing.expect(t, ecs.get(&f.world, e, Animator).driven == nil)
	edit_frame(f)
	testing.expect(t, near(root_z(f, e), 0), "the graph's pose shows once the drive ends")
}

@(test)
a_stale_drive_token_does_nothing :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(t, f)
	a := DEFAULT_ANIMATOR
	a.clip = guid(IDLE)
	e := spawn(f, a)
	walk := []Driven_Sample{{clip = guid(WALK), time = 0.5, weight = 1}}

	token, _ := begin_drive(&f.animation, &f.world, e)
	end_drive(&f.world, token)
	testing.expect(t, !drive(&f.world, token, walk), "drove through an ended token")
	testing.expect(t, ecs.get(&f.world, e, Animator).driven == nil)

	// A second driver takes the Animator, and the first learns that it lost it.
	first, _ := begin_drive(&f.animation, &f.world, e)
	second, _ := begin_drive(&f.animation, &f.world, e)
	testing.expect(t, !is_driving(&f.world, first))
	testing.expect(t, !drive(&f.world, first, walk))
	end_drive(&f.world, first)
	testing.expect(t, is_driving(&f.world, second), "a stale end ended the new driver")
	testing.expect(t, drive(&f.world, second, walk))

	// A despawned entity's token is stale.
	ecs.despawn(&f.world, e)
	testing.expect(t, !drive(&f.world, second, walk))
	_, ok := begin_drive(&f.animation, &f.world, e)
	testing.expect(t, !ok)
}

// The editor's Edit runs no ticks, and scrubbing poses the driven clip all the same, here on an Animator with neither
// a graph nor a clip of its own.
@(test)
a_driven_animator_poses_in_edit_without_ticks :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(t, f)
	e := spawn(f, DEFAULT_ANIMATOR)
	edit_frame(f)
	testing.expect(
		t,
		math.is_nan(root_z(f, e)),
		"an Animator with nothing to play presented a pose",
	)
	token, _ := begin_drive(&f.animation, &f.world, e)
	for time in ([]f32{0.25, 0.75, 0.1}) {
		drive(&f.world, token, {{clip = guid(WALK), time = time, weight = 1}})
		edit_frame(f)
		testing.expect(t, near(root_z(f, e), 2 * time))
	}
	testing.expect_value(t, f.world.clock.tick, 0)
}

@(test)
holding_a_driven_graph_stops_its_time :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(t, f)
	a := DEFAULT_ANIMATOR
	a.graph = guid(GRAPH)
	e := spawn(f, a)
	frame(f, 1)
	animator := ecs.get(&f.world, e, Animator)

	held, _ := begin_drive(&f.animation, &f.world, e, hold = true)
	before := animator.time
	frame(f, 3)
	testing.expect(t, near(animator.time, before), "a held graph's time moved")
	end_drive(&f.world, held)

	begin_drive(&f.animation, &f.world, e)
	frame(f, 3)
	testing.expect(
		t,
		near(animator.time, before + 3 * tick_seconds(f)),
		"the graph stopped under a driver",
	)
}

@(test)
driven_root_motion_is_reported_or_removed :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(t, f)
	a := DEFAULT_ANIMATOR
	a.graph = guid(GRAPH)
	e := spawn(f, a, root_motion = true)
	frame(f, 1)
	token, _ := begin_drive(&f.animation, &f.world, e)
	m := ecs.get(&f.world, e, Root_Motion)

	drive(&f.world, token, {{clip = guid(WALK), time = 0, weight = 0.5, root_motion = .Reported}})
	frame(f, 1)
	testing.expect(t, near(m.translation.z, 0), "a clip's first tick moved the root")
	drive(
		&f.world,
		token,
		{{clip = guid(WALK), time = 0.5, weight = 0.5, root_motion = .Reported}},
	)
	frame(f, 1)
	// Half a second of the walk is 1 m, by its weight; the graph stands.
	testing.expectf(t, near(m.translation.z, 0.5), "reported %.3f", m.translation.z)
	// The pose leaves the reported motion out, as the graph's does.
	testing.expect(t, near(root_z(f, e), 0))

	// Back in time, nothing is reported.
	drive(
		&f.world,
		token,
		{{clip = guid(WALK), time = 0.25, weight = 0.5, root_motion = .Reported}},
	)
	frame(f, 1)
	testing.expect(t, near(m.translation.z, 0), "a scrub back moved the root")

	// In place, nothing is reported.
	drive(&f.world, token, {{clip = guid(WALK), time = 0.75, weight = 0.5}})
	frame(f, 1)
	testing.expect(t, near(m.translation.z, 0), "an in-place clip reported its root motion")
	testing.expect(t, near(root_z(f, e), 0))

	// In the pose, the root moves in the mesh though the entity has a Root_Motion, and nothing is reported.
	drive(&f.world, token, {{clip = guid(WALK), time = 1, weight = 1, root_motion = .In_Pose}})
	frame(f, 1)
	testing.expect(t, near(m.translation.z, 0), "a clip in the pose reported its root motion")
	testing.expectf(t, near(root_z(f, e), 2), "the root is at %.3f in the mesh", root_z(f, e))
}
