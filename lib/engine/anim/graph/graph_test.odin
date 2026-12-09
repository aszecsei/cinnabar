package anim_graph

import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:testing"

import format "cinnabar:engine/asset/format"

@(private = "file")
NO :: format.ANIMATION_GRAPH_NONE

@(private = "file")
near :: proc(a, b: f32) -> bool {
	return abs(a - b) < 1e-4
}

@(private = "file")
aligned :: proc(data: []byte) -> []byte {
	copied, _ := mem.alloc_bytes(len(data), format.BLOB_ALIGN, context.temp_allocator)
	copy(copied, data)
	return copied
}

// moving_clip is a clip of one joint that moves from the origin to a place and turns about y by an angle, linearly,
// over a duration.
@(private = "file")
moving_clip :: proc(duration: f32, to: [3]f32 = {}, turn: f32 = 0) -> Clip {
	q := linalg.quaternion_angle_axis_f32(turn, {0, 1, 0})
	data := aligned(
		format.animation_write(
			{
				joint_count = 1,
				duration = duration,
				channels = {
					{
						joint = 0,
						path = .Translation,
						interpolation = .Linear,
						first_key = 0,
						key_count = 2,
						first_value = 0,
					},
					{
						joint = 0,
						path = .Rotation,
						interpolation = .Linear,
						first_key = 2,
						key_count = 2,
						first_value = 6,
					},
				},
				times = {0, duration, 0, duration},
				values = {
					0,
					0,
					0,
					to.x,
					to.y,
					to.z,
					0,
					0,
					0,
					1,
					imag(q),
					jmag(q),
					kmag(q),
					real(q),
				},
			},
			context.temp_allocator,
		),
	)
	blob, ok := format.animation_view(data)
	assert(ok)
	return {data, blob}
}

// make_graph is a graph of a blob of contents and its clips, with no root motion.
@(private = "file")
make_graph :: proc(contents: format.Animation_Graph_Contents, clips: []Clip) -> Graph {
	data := aligned(format.animation_graph_write(contents, context.temp_allocator))
	blob, ok := format.animation_graph_view(data)
	assert(ok)
	return {
		data = data,
		blob = blob,
		clips = clips,
		root = -1,
		root_parent = 1,
		root_parent_rotation = 1,
		root_rest = {rotation = 1, scale = 1},
	}
}

@(private = "file")
clip_state :: proc(
	name: string,
	clip: u32,
	loop := true,
	enter := NO,
	exit := NO,
) -> format.Animation_Graph_State_Contents {
	points := make([]format.Animation_Graph_Point, 1, context.temp_allocator)
	points[0] = {
		clip = clip,
	}
	return {
		name = name,
		motion = .Clip,
		parameter = NO,
		points = points,
		speed = 1,
		loop = loop,
		enter_event = enter,
		exit_event = exit,
	}
}

@(private = "file")
transition :: proc(
	from, to: u32,
	conditions: []format.Animation_Graph_Condition = nil,
	exit_time: f32 = -1,
	duration: f32 = 0,
	node: u32 = 0,
) -> format.Animation_Graph_Transition_Contents {
	return {
		from = from,
		to = to,
		conditions = conditions,
		exit_time = exit_time,
		duration = duration,
		node = node,
	}
}

@(private = "file")
find_sample :: proc(inst: ^Instance, state: u16, frozen := false) -> (Sample, bool) {
	for s in layer_samples(inst, 0) {
		if s.state == state && (.Frozen in s.flags) == frozen {
			return s, true
		}
	}
	return {}, false
}

// Three states, idle, move and look, each of a clip of a second; speed > 0.1 goes from idle to move, look from any
// state to look, and look returns to idle after one play.
@(private = "file")
three_states :: proc(fade: f32 = 0) -> Graph {
	clips := make([]Clip, 3, context.temp_allocator)
	for &c in clips {
		c = moving_clip(1)
	}
	parameters := make([]format.Animation_Graph_Parameter_Contents, 2, context.temp_allocator)
	parameters[0] = {
		name = "speed",
		kind = .Float,
	}
	parameters[1] = {
		name = "look",
		kind = .Trigger,
	}
	states := make([]format.Animation_Graph_State_Contents, 3, context.temp_allocator)
	states[0] = clip_state("idle", 0, exit = 0)
	states[1] = clip_state("move", 1, enter = 1)
	states[2] = clip_state("look", 2, loop = false)
	faster := make([]format.Animation_Graph_Condition, 1, context.temp_allocator)
	faster[0] = {
		parameter = 0,
		op        = .Greater,
		value     = 0.1,
	}
	looked := make([]format.Animation_Graph_Condition, 1, context.temp_allocator)
	looked[0] = {
		parameter = 1,
		op        = .Trigger,
	}
	transitions := make([]format.Animation_Graph_Transition_Contents, 3, context.temp_allocator)
	transitions[0] = transition(NO, 2, looked, duration = fade, node = 30)
	transitions[1] = transition(0, 1, faster, duration = fade, node = 31)
	transitions[2] = transition(2, 0, exit_time = 1, duration = fade, node = 32)
	events := make([]format.Animation_Graph_Event_Contents, 2, context.temp_allocator)
	events[0] = {
		name = "left_idle",
	}
	events[1] = {
		name = "started",
	}
	clip_contents := make([]format.Animation_Graph_Clip_Contents, 3, context.temp_allocator)
	return make_graph(
		{
			entry = 0,
			parameters = parameters,
			clips = clip_contents,
			states = states,
			transitions = transitions,
			events = events,
		},
		clips,
	)
}

@(test)
a_clip_without_a_graph_loops_or_holds :: proc(t: ^testing.T) {
	clips := []Clip{moving_clip(1)}
	g := Graph {
		clips = clips,
		loop  = true,
		root  = -1,
	}
	inst: Instance
	init(&g, &inst, 0)
	out: Tick_Output
	for _ in 0 ..< 5 {
		advance(&g, &inst, 0.25, &out)
	}
	testing.expect_value(t, inst.layers[0].sample_count, 1)
	testing.expect(
		t,
		near(inst.samples[0].time, 0.25) && near(inst.samples[0].step, 0.25),
		"it wraps",
	)

	g.loop = false
	init(&g, &inst, 0)
	for _ in 0 ..< 5 {
		advance(&g, &inst, 0.25, &out)
	}
	testing.expect(
		t,
		near(inst.samples[0].time, 1) && near(inst.samples[0].step, 0),
		"it holds at its end",
	)
}

@(test)
a_float_condition_takes_its_transition_with_its_events :: proc(t: ^testing.T) {
	g := three_states()
	inst: Instance
	init(&g, &inst, 0)
	out: Tick_Output
	advance(&g, &inst, 0.25, &out)
	testing.expect_value(t, inst.layers[0].state, 0)

	inst.parameters[0] = 0.5
	advance(&g, &inst, 0.25, &out)
	testing.expect_value(t, inst.layers[0].state, 1)
	testing.expect_value(t, out.event_count, 2)
	testing.expect_value(t, out.events[0], Fired{.Exit, 0, 0})
	testing.expect_value(t, out.events[1], Fired{.Enter, 1, 1})
	// The new state starts at its clip's start, and moves by the tick.
	testing.expect(t, near(inst.layers[0].progress, 0.25))
}

@(test)
an_instance_names_the_last_transition_that_it_took :: proc(t: ^testing.T) {
	g := three_states(0.5)
	inst: Instance
	init(&g, &inst, 0)
	out: Tick_Output
	advance(&g, &inst, 0.1, &out)
	testing.expect_value(t, inst.layers[0].transition, 0)

	inst.parameters[0] = 0.5
	advance(&g, &inst, 0.1, &out)
	testing.expect_value(t, inst.layers[0].transition, 31)

	// A transition from any state has its node too, and one that interrupts a fade names itself.
	inst.triggers = 1 << 1
	advance(&g, &inst, 0.1, &out)
	testing.expect_value(t, inst.layers[0].state, 2)
	testing.expect_value(t, inst.layers[0].source, NONE)
	testing.expect_value(t, inst.layers[0].transition, 30)

	// It stays after its fade is over.
	for _ in 0 ..< 6 {
		advance(&g, &inst, 0.1, &out)
	}
	testing.expect(t, inst.layers[0].fade >= inst.layers[0].fade_duration, "the fade is over")
	testing.expect_value(t, inst.layers[0].transition, 30)

	init(&g, &inst, 0)
	testing.expect_value(t, inst.layers[0].transition, 0)
}

@(test)
a_trigger_is_seen_by_one_tick :: proc(t: ^testing.T) {
	g := three_states()
	inst: Instance
	init(&g, &inst, 0)
	out: Tick_Output
	inst.triggers |= 1 << 1
	advance(&g, &inst, 0.25, &out)
	testing.expect_value(t, inst.layers[0].state, 2)
	testing.expect_value(t, inst.triggers, 0)

	// In look, nothing takes the trigger, and it is cleared all the same, so it does not wait for a later state.
	inst.triggers |= 1 << 1
	advance(&g, &inst, 0.25, &out)
	testing.expect_value(t, inst.triggers, 0)
	testing.expect_value(t, inst.layers[0].state, 2)
}

@(test)
an_exit_time_waits_for_the_plays :: proc(t: ^testing.T) {
	g := three_states()
	inst: Instance
	init(&g, &inst, 0)
	out: Tick_Output
	inst.triggers |= 1 << 1
	advance(&g, &inst, 0.25, &out)
	// look played a quarter in the tick that entered it; three more ticks reach one play, and the next leaves.
	for _ in 0 ..< 3 {
		advance(&g, &inst, 0.25, &out)
		testing.expect_value(t, inst.layers[0].state, 2)
	}
	advance(&g, &inst, 0.25, &out)
	testing.expect_value(t, inst.layers[0].state, 0)
}

@(test)
transitions_from_any_state_come_after_a_states_own :: proc(t: ^testing.T) {
	g := three_states()
	inst: Instance
	init(&g, &inst, 0)
	out: Tick_Output
	// Both hold in idle: idle's own goes first.
	inst.parameters[0] = 1
	inst.triggers |= 1 << 1
	advance(&g, &inst, 0.25, &out)
	testing.expect_value(t, inst.layers[0].state, 1)
	// In look, the trigger's transition from any state goes nowhere, since it would go to look itself.
	inst.triggers |= 1 << 1
	advance(&g, &inst, 0.25, &out)
	testing.expect_value(t, inst.layers[0].state, 2)
	inst.triggers |= 1 << 1
	advance(&g, &inst, 0.25, &out)
	testing.expect_value(t, inst.layers[0].state, 2)
	testing.expect(t, near(inst.layers[0].progress, 0.5), "look did not start again")
}

@(test)
a_fade_moves_the_weight_and_the_old_state_fades_out_over_a_tick :: proc(t: ^testing.T) {
	g := three_states(fade = 0.5)
	inst: Instance
	init(&g, &inst, 0)
	out: Tick_Output
	inst.parameters[0] = 1
	advance(&g, &inst, 0.25, &out)
	idle, _ := find_sample(&inst, 0)
	move, _ := find_sample(&inst, 1)
	testing.expect(t, near(idle.weight, 0.5) && near(idle.previous_weight, 1))
	testing.expect(t, near(move.weight, 0.5) && near(move.previous_weight, 0))
	testing.expect(t, near(idle.step, 0.25), "the state that it fades from plays on")

	advance(&g, &inst, 0.25, &out)
	idle, _ = find_sample(&inst, 0)
	move, _ = find_sample(&inst, 1)
	testing.expect_value(t, inst.layers[0].source, NONE)
	testing.expect(t, near(move.weight, 1))
	testing.expect(
		t,
		near(idle.weight, 0) && near(idle.previous_weight, 0.5),
		"a sample that is gone stays a tick at 0",
	)
	advance(&g, &inst, 0.25, &out)
	_, found := find_sample(&inst, 0)
	testing.expect(t, !found)
}

@(test)
an_interrupted_fade_freezes_what_played :: proc(t: ^testing.T) {
	g := three_states(fade = 1)
	inst: Instance
	init(&g, &inst, 0)
	out: Tick_Output
	inst.parameters[0] = 1
	advance(&g, &inst, 0.25, &out)
	inst.triggers |= 1 << 1
	advance(&g, &inst, 0.25, &out)
	testing.expect_value(t, inst.layers[0].state, 2)
	idle, idle_frozen := find_sample(&inst, 0, frozen = true)
	move, move_frozen := find_sample(&inst, 1, frozen = true)
	testing.expect(t, idle_frozen && move_frozen)
	testing.expect(t, near(idle.base, 0.75) && near(move.base, 0.25))
	testing.expect(t, near(idle.step, 0) && near(move.step, 0), "frozen samples stand still")
	time := idle.time
	advance(&g, &inst, 0.5, &out)
	idle, _ = find_sample(&inst, 0, frozen = true)
	look, _ := find_sample(&inst, 2)
	testing.expect(t, near(idle.time, time))
	testing.expect(t, near(look.weight, 0.75) && near(idle.weight, 0.75 * 0.25))
}

@(test)
samples_past_the_most_drop_the_lightest :: proc(t: ^testing.T) {
	g := three_states(fade = 1)
	inst: Instance
	init(&g, &inst, 0)
	inst.layers[0].fade, inst.layers[0].fade_duration = 0.5, 1
	// Eight frozen samples and the current state's are nine; the lightest frozen one goes.
	for i in 0 ..< MAX_LAYER_SAMPLES {
		base := f32(0.01) if i == 3 else 0.05 + f32(i) * 0.01
		inst.samples[i] = {
			state  = 1,
			point  = u8(i),
			flags  = {.Frozen},
			weight = base,
			base   = base,
		}
	}
	inst.layers[0].sample_count = MAX_LAYER_SAMPLES
	pool: [MAX_SAMPLES]Sample
	runs: [MAX_LAYERS]Sample_Run
	count := 0
	runs[0] = build_samples(&g, &inst, 0, 0, 0, pool[:], &count)
	commit_samples(&inst, &pool, runs)
	testing.expect_value(t, int(inst.layers[0].sample_count), MAX_LAYER_SAMPLES)
	for s in layer_samples(&inst, 0) {
		testing.expect(t, s.point != 3 || .Frozen not_in s.flags)
	}
}

@(test)
layers_share_the_pool_and_each_leaves_room_for_those_above :: proc(t: ^testing.T) {
	names := [MAX_LAYERS]string{"base", "upper", "arms", "head"}
	clips := make([]Clip, MAX_LAYERS, context.temp_allocator)
	clip_contents := make(
		[]format.Animation_Graph_Clip_Contents,
		MAX_LAYERS,
		context.temp_allocator,
	)
	states := make([]format.Animation_Graph_State_Contents, MAX_LAYERS, context.temp_allocator)
	layers := make([]format.Animation_Graph_Layer_Contents, MAX_LAYERS - 1, context.temp_allocator)
	for i in 0 ..< MAX_LAYERS {
		clips[i] = moving_clip(1)
		states[i] = clip_state(names[i], u32(i))
		states[i].layer = u32(i)
		if i > 0 {
			layers[i - 1] = {
				name   = names[i],
				mask   = NO,
				weight = 1,
				entry  = u32(i),
			}
		}
	}
	g := make_graph({clips = clip_contents, states = states, layers = layers}, clips)
	inst: Instance
	init(&g, &inst, 0)
	if !testing.expect_value(t, int(inst.layer_count), MAX_LAYERS) {
		return
	}
	// Every layer is half way through a fade, with as many frozen samples as it can keep, and its state's sample makes
	// one more. The base keeps MAX_LAYER_SAMPLES, 8, and each layer above keeps what those below it left, less
	// LAYER_RESERVE, 2, for each layer above it: 4, 2 and 2. The lightest of each layer's, its frozen point 0, goes.
	kept := [MAX_LAYERS]int{8, 4, 2, 2}
	first := 0
	for i in 0 ..< MAX_LAYERS {
		l := &inst.layers[i]
		l.fade, l.fade_duration = 0.5, 1
		l.first_sample, l.sample_count = u8(first), u8(kept[i])
		for j in 0 ..< kept[i] {
			base := f32(0.01) if j == 0 else 0.05 + f32(j) * 0.01
			inst.samples[first + j] = {
				state  = u16(i),
				point  = u8(j),
				flags  = {.Frozen},
				weight = base,
				base   = base,
			}
		}
		first += kept[i]
	}
	pool: [MAX_SAMPLES]Sample
	runs: [MAX_LAYERS]Sample_Run
	count := 0
	for i in 0 ..< MAX_LAYERS {
		runs[i] = build_samples(&g, &inst, i, 0, 0, pool[:], &count)
	}
	commit_samples(&inst, &pool, runs)

	first = 0
	for i in 0 ..< MAX_LAYERS {
		testing.expect_value(t, int(inst.layers[i].first_sample), first)
		testing.expect_value(t, int(inst.layers[i].sample_count), kept[i])
		playing := false
		for s in layer_samples(&inst, i) {
			testing.expect_value(t, int(s.state), i)
			testing.expectf(
				t,
				.Frozen not_in s.flags || s.point != 0,
				"layer %d keeps its lightest sample",
				i,
			)
			if .Frozen not_in s.flags {
				playing = true
			}
		}
		testing.expectf(t, playing, "layer %d keeps its state's sample", i)
		first += kept[i]
	}
	testing.expect_value(t, first, MAX_SAMPLES)
}

// A blend of walk, a second long, at 0 and run, half a second, at 1, by speed.
@(private = "file")
blend_graph :: proc() -> Graph {
	clips := make([]Clip, 2, context.temp_allocator)
	clips[0] = moving_clip(1)
	clips[1] = moving_clip(0.5)
	parameters := make([]format.Animation_Graph_Parameter_Contents, 1, context.temp_allocator)
	parameters[0] = {
		name = "speed",
		kind = .Float,
	}
	points := make([]format.Animation_Graph_Point, 2, context.temp_allocator)
	points[0] = {
		clip      = 0,
		threshold = 0,
	}
	points[1] = {
		clip      = 1,
		threshold = 1,
	}
	markers := make([]format.Animation_Graph_Marker, 1, context.temp_allocator)
	markers[0] = {
		time  = 0.5,
		event = 0,
	}
	run_markers := make([]format.Animation_Graph_Marker, 1, context.temp_allocator)
	run_markers[0] = {
		time  = 0.25,
		event = 1,
	}
	clip_contents := make([]format.Animation_Graph_Clip_Contents, 2, context.temp_allocator)
	clip_contents[0] = {
		name    = "walk",
		markers = markers,
	}
	clip_contents[1] = {
		name    = "run",
		markers = run_markers,
	}
	events := make([]format.Animation_Graph_Event_Contents, 2, context.temp_allocator)
	events[0] = {
		name = "walk_step",
	}
	events[1] = {
		name = "run_step",
	}
	states := make([]format.Animation_Graph_State_Contents, 1, context.temp_allocator)
	states[0] = {
		name        = "move",
		motion      = .Blend_1D,
		parameter   = 0,
		points      = points,
		speed       = 1,
		loop        = true,
		enter_event = NO,
		exit_event  = NO,
	}
	return make_graph(
		{parameters = parameters, clips = clip_contents, events = events, states = states},
		clips,
	)
}

@(test)
a_blend_weighs_its_clips_by_the_parameter_and_keeps_them_in_step :: proc(t: ^testing.T) {
	g := blend_graph()
	inst: Instance
	init(&g, &inst, 0)
	out: Tick_Output
	inst.parameters[0] = 0.5
	// Its play lasts 0.75 s, the durations by their weights, so 0.375 s is half of it, and half of each clip.
	advance(&g, &inst, 0.375, &out)
	testing.expect_value(t, inst.layers[0].sample_count, 2)
	walk, run := inst.samples[0], inst.samples[1]
	testing.expect(t, near(walk.weight, 0.5) && near(run.weight, 0.5))
	testing.expect(t, near(walk.time, 0.5) && near(run.time, 0.25))

	// Beyond the last threshold, the last clip plays alone.
	inst.parameters[0] = 4
	advance(&g, &inst, 0.1, &out)
	run, _ = find_sample(&inst, 0)
	for s in layer_samples(&inst, 0) {
		testing.expect(t, s.point == 1 ? near(s.weight, 1) : near(s.weight, 0))
	}
}

@(test)
only_the_heaviest_clip_raises_its_markers :: proc(t: ^testing.T) {
	g := blend_graph()
	inst: Instance
	init(&g, &inst, 0)
	out: Tick_Output
	inst.parameters[0] = 0.25
	// Both clips reach their markers at half a play; walk weighs more, so only its event is raised.
	advance(&g, &inst, 0.4375, &out)
	testing.expect_value(t, out.event_count, 1)
	testing.expect_value(t, out.events[0].event, 0)
}

// A clip of a second with markers at 0, 0.5 and 0.9, in a graph of one looping state.
@(private = "file")
marked_graph :: proc() -> Graph {
	clips := make([]Clip, 1, context.temp_allocator)
	clips[0] = moving_clip(1)
	markers := make([]format.Animation_Graph_Marker, 3, context.temp_allocator)
	markers[0] = {
		time  = 0,
		event = 0,
	}
	markers[1] = {
		time  = 0.5,
		event = 1,
	}
	markers[2] = {
		time  = 0.9,
		event = 2,
	}
	clip_contents := make([]format.Animation_Graph_Clip_Contents, 1, context.temp_allocator)
	clip_contents[0] = {
		name    = "c",
		markers = markers,
	}
	events := make([]format.Animation_Graph_Event_Contents, 3, context.temp_allocator)
	states := make([]format.Animation_Graph_State_Contents, 1, context.temp_allocator)
	states[0] = clip_state("s", 0)
	return make_graph({clips = clip_contents, events = events, states = states}, clips)
}

@(private = "file")
raised :: proc(out: ^Tick_Output) -> (events: [dynamic]u32) {
	events = make([dynamic]u32, context.temp_allocator)
	for e in out.events[:out.event_count] {
		if e.kind == .Marker {
			append(&events, e.event)
		}
	}
	return
}

@(test)
markers_are_raised_once_in_the_tick_that_reaches_them :: proc(t: ^testing.T) {
	g := marked_graph()
	inst: Instance
	init(&g, &inst, 0)
	out: Tick_Output
	// The first tick starts at the clip's start, so the marker at 0 is raised.
	advance(&g, &inst, 0.25, &out)
	testing.expect_value(t, len(raised(&out)), 1)
	testing.expect_value(t, raised(&out)[0], 0)
	// A marker exactly at the tick's end is raised in it, and not again in the next.
	advance(&g, &inst, 0.25, &out)
	testing.expect_value(t, len(raised(&out)), 1)
	testing.expect_value(t, raised(&out)[0], 1)
	advance(&g, &inst, 0.25, &out)
	testing.expect_value(t, len(raised(&out)), 0)
	// Across the wrap: the end of the clip, then its start.
	advance(&g, &inst, 0.5, &out)
	r := raised(&out)
	testing.expect_value(t, len(r), 2)
	if len(r) == 2 {
		testing.expect(t, r[0] == 2 && r[1] == 0)
	}
}

@(test)
root_motion_is_the_roots_move_in_its_heading :: proc(t: ^testing.T) {
	clips := []Clip{moving_clip(1, to = {0, 1, 2})}
	g := Graph {
		clips = clips,
		loop = true,
		root = 0,
		root_parent = 1,
		root_parent_rotation = 1,
		root_rest = {rotation = 1, scale = 1},
	}
	inst: Instance
	init(&g, &inst, 0)
	out: Tick_Output
	advance(&g, &inst, 0.25, &out)
	testing.expect(
		t,
		near(out.translation.z, 0.5) && near(out.translation.x, 0),
		"a quarter of the move",
	)
	testing.expect(t, near(out.translation.y, 0), "only along x and z")
	advance(&g, &inst, 0.25, &out)
	advance(&g, &inst, 0.25, &out)
	// Across the wrap the root does not jump back: the end of the move and then its start.
	advance(&g, &inst, 0.25, &out)
	testing.expect(t, near(out.translation.z, 0.5))
	advance(&g, &inst, 0.5, &out)
	testing.expect(t, near(out.translation.z, 1))

	// A root that turns as it moves reports the turn, and its move in the heading it had.
	turning := []Clip{moving_clip(1, to = {2, 0, 0}, turn = math.PI / 2)}
	g.clips = turning
	init(&g, &inst, 0)
	advance(&g, &inst, 0.5, &out)
	testing.expect(t, near(out.yaw, math.PI / 4))
	testing.expect(t, near(out.translation.x, 1))
	advance(&g, &inst, 0.25, &out)
	// Turned by π/4, the move along the model's x is partly along the root's z.
	testing.expect(
		t,
		near(out.translation.x, 0.5 * math.cos(f32(math.PI / 4))) &&
		near(out.translation.z, 0.5 * math.sin(f32(math.PI / 4))),
	)
}

@(test)
removing_root_motion_keeps_the_roots_height_and_rest_heading :: proc(t: ^testing.T) {
	g := Graph {
		root = 0,
		root_parent = 1,
		root_parent_rotation = 1,
		root_rest = {translation = {0, 1, 0}, rotation = 1, scale = 1},
	}
	locals := []Joint_Pose {
		{
			translation = {3, 2, 4},
			rotation = linalg.quaternion_angle_axis_f32(1, {0, 1, 0}),
			scale = 1,
		},
	}
	remove_root_motion(&g, locals)
	testing.expect(
		t,
		near(locals[0].translation.x, 0) &&
		near(locals[0].translation.y, 2) &&
		near(locals[0].translation.z, 0),
	)
	testing.expect(t, near(abs(real(locals[0].rotation)), 1), "the heading is the rest one")
}

@(test)
presentation_interpolates_each_sample_between_ticks :: proc(t: ^testing.T) {
	clips := []Clip{moving_clip(1, to = {0, 0, 4})}
	g := Graph {
		clips = clips,
		loop  = true,
		root  = -1,
	}
	inst: Instance
	init(&g, &inst, 0)
	out: Tick_Output
	advance(&g, &inst, 0.25, &out)
	advance(&g, &inst, 0.25, &out)
	rest := []Joint_Pose{{rotation = 1, scale = 1}}
	scratch := make([]Joint_Pose, PRESENT_SCRATCH, context.temp_allocator)
	locals := make([]Joint_Pose, 1, context.temp_allocator)
	present(&g, &inst, 0.5, rest, scratch, locals)
	// Between 0.25 s and 0.5 s: 0.375 s, so 1.5 m along z.
	testing.expect(t, near(locals[0].translation.z, 1.5))
	present(&g, &inst, 1, rest, scratch, locals)
	testing.expect(t, near(locals[0].translation.z, 2))
}

// two_joint_clip is a clip of a second of two joints, each moving from one place to another, and the second turning
// about y by an angle.
@(private = "file")
two_joint_clip :: proc(from, to: [2][3]f32, turn: f32 = 0) -> Clip {
	q := linalg.quaternion_angle_axis_f32(turn, {0, 1, 0})
	values := make([dynamic]f32, context.temp_allocator)
	for j in 0 ..< 2 {
		append(&values, from[j].x, from[j].y, from[j].z, to[j].x, to[j].y, to[j].z)
	}
	append(&values, 0, 0, 0, 1, imag(q), jmag(q), kmag(q), real(q))
	data := aligned(
		format.animation_write(
			{
				joint_count = 2,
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
					{
						joint = 1,
						path = .Translation,
						interpolation = .Linear,
						first_key = 2,
						key_count = 2,
						first_value = 6,
					},
					{
						joint = 1,
						path = .Rotation,
						interpolation = .Linear,
						first_key = 4,
						key_count = 2,
						first_value = 12,
					},
				},
				times = {0, 1, 0, 1, 0, 1},
				values = values[:],
			},
			context.temp_allocator,
		),
	)
	blob, ok := format.animation_view(data)
	assert(ok)
	return {data, blob}
}

// still_clip is two_joint_clip with its joints standing at their places.
@(private = "file")
still_clip :: proc(at: [2][3]f32) -> Clip {
	return two_joint_clip(at, at)
}

// layered_graph is a base layer whose one state plays clip 0, and over it a layer, upper, whose one state plays clip
// 1, by a blend, at a weight, under mask 0 or none. Clip 1 takes its difference from reference, or from itself.
@(private = "file")
layered_graph :: proc(
	clips: []Clip,
	blend: format.Animation_Graph_Layer_Blend,
	weight: f32 = 1,
	masked := false,
	reference: Maybe(u32) = nil,
) -> Graph {
	clip_contents := make(
		[]format.Animation_Graph_Clip_Contents,
		len(clips),
		context.temp_allocator,
	)
	clip_contents[1].reference = reference
	states := make([]format.Animation_Graph_State_Contents, 2, context.temp_allocator)
	states[0] = clip_state("below", 0)
	states[1] = clip_state("upper", 1)
	states[1].layer = 1
	layers := make([]format.Animation_Graph_Layer_Contents, 1, context.temp_allocator)
	layers[0] = {
		name   = "upper",
		blend  = blend,
		mask   = 0 if masked else NO,
		weight = weight,
		entry  = 1,
	}
	masks := make([]format.Animation_Graph_Mask_Contents, 1, context.temp_allocator)
	masks[0] = {
		name = "m",
	}
	return make_graph(
		{clips = clip_contents, states = states, layers = layers, masks = masks},
		clips,
	)
}

// pose_of is an instance's pose of two joints at rest at the origin, after a tick of dt, between the tick and the one
// before by alpha.
@(private = "file")
pose_of :: proc(g: ^Graph, inst: ^Instance, alpha: f32 = 1) -> []Joint_Pose {
	rest := []Joint_Pose{{rotation = 1, scale = 1}, {rotation = 1, scale = 1}}
	scratch := make([]Joint_Pose, PRESENT_SCRATCH * len(rest), context.temp_allocator)
	locals := make([]Joint_Pose, len(rest), context.temp_allocator)
	present(g, inst, alpha, rest, scratch, locals)
	return locals
}

@(test)
an_override_layer_poses_the_joints_of_its_mask :: proc(t: ^testing.T) {
	clips := []Clip{still_clip({{1, 0, 0}, {1, 0, 0}}), still_clip({{5, 0, 0}, {3, 0, 0}})}
	g := layered_graph(clips, .Override, masked = true)
	inst: Instance
	init(&g, &inst, 0)
	out: Tick_Output
	advance(&g, &inst, 0.25, &out)

	// Joint 0 is out of the mask and keeps the base's pose; joint 1 takes the layer's, or a part of it.
	g.masks = {{0, 1}}
	pose := pose_of(&g, &inst)
	testing.expect(t, near(pose[0].translation.x, 1) && near(pose[1].translation.x, 3))
	g.masks = {{0, 0.5}}
	pose = pose_of(&g, &inst)
	testing.expect(t, near(pose[1].translation.x, 2))
	// A mask that the caller has not made, or made without weights, leaves the layer out.
	g.masks = nil
	pose = pose_of(&g, &inst)
	testing.expect(t, near(pose[1].translation.x, 1))
	g.masks = {{}}
	pose = pose_of(&g, &inst)
	testing.expect(t, near(pose[1].translation.x, 1))

	// Without a mask, every joint takes the layer's pose, but for what its clips do not animate, which keeps the pose
	// below: this clip moves joint 0 only.
	clips[1] = moving_clip(1, to = {8, 0, 0})
	g = layered_graph(clips, .Override)
	init(&g, &inst, 0)
	advance(&g, &inst, 0.25, &out)
	pose = pose_of(&g, &inst)
	testing.expect(t, near(pose[0].translation.x, 2) && near(pose[1].translation.x, 1))
}

@(test)
an_additive_layer_adds_its_difference_from_its_reference :: proc(t: ^testing.T) {
	// The base stands; the additive clip moves joint 1 from 0.5 to 1.5 along x and turns it a quarter about y.
	clips := []Clip {
		still_clip({{1, 0, 0}, {0, 0, 2}}),
		two_joint_clip({{4, 0, 0}, {0.5, 0, 0}}, {{4, 0, 0}, {1.5, 0, 0}}, turn = math.PI / 2),
		still_clip({{4, 0, 0}, {0.25, 0, 0}}),
	}
	g := layered_graph(clips, .Additive)
	inst: Instance
	init(&g, &inst, 0)
	out: Tick_Output
	advance(&g, &inst, 0.5, &out)
	// Halfway, the clip is 0.5 along x and an eighth of a turn from its first key; joint 0 does not move from its own.
	pose := pose_of(&g, &inst)
	testing.expect(t, near(pose[0].translation.x, 1), "a joint that does not move adds nothing")
	testing.expect(t, near(pose[1].translation.x, 0.5) && near(pose[1].translation.z, 2))
	testing.expect(t, near(twist_yaw(pose[1].rotation), math.PI / 4))

	// At half its weight, it adds half.
	inst.layers[1].previous_weight, inst.layers[1].ticked_weight = 0.5, 0.5
	pose = pose_of(&g, &inst)
	testing.expect(t, near(pose[1].translation.x, 0.25))
	testing.expect(t, near(twist_yaw(pose[1].rotation), math.PI / 8))

	// From a reference clip, the difference is from that clip's first key, and the reference's turn is none.
	g = layered_graph(clips, .Additive, reference = 2)
	init(&g, &inst, 0)
	advance(&g, &inst, 0.5, &out)
	pose = pose_of(&g, &inst)
	testing.expect(t, near(pose[1].translation.x, 0.75))
	testing.expect(t, near(twist_yaw(pose[1].rotation), math.PI / 4))
}

@(test)
a_layers_weight_takes_effect_at_the_next_tick :: proc(t: ^testing.T) {
	clips := []Clip{still_clip({{1, 0, 0}, {1, 0, 0}}), still_clip({{3, 0, 0}, {3, 0, 0}})}
	g := layered_graph(clips, .Override, weight = 0.5)
	inst: Instance
	init(&g, &inst, 0)
	testing.expect(t, near(inst.layers[1].weight, 0.5))
	out: Tick_Output
	advance(&g, &inst, 0.25, &out)
	testing.expect(t, near(pose_of(&g, &inst)[0].translation.x, 2))

	// Gameplay's weight waits for the tick, and presentation moves to it between the ticks.
	inst.layers[1].weight = 0
	testing.expect(t, near(pose_of(&g, &inst)[0].translation.x, 2))
	advance(&g, &inst, 0.25, &out)
	testing.expect(t, near(pose_of(&g, &inst, 0.5)[0].translation.x, 1.5))
	testing.expect(
		t,
		near(pose_of(&g, &inst, 1)[0].translation.x, 1),
		"at 0, the layer adds nothing",
	)

	// A new instance of the graph keeps the weight, by the layer's name.
	old := inst
	init(&g, &inst, 1)
	keep_parameters(&g, &inst, &old)
	testing.expect(t, near(inst.layers[1].weight, 0) && near(inst.layers[1].ticked_weight, 0))
}

@(test)
each_layer_raises_its_events_in_the_layers_order :: proc(t: ^testing.T) {
	clips := []Clip{moving_clip(1), moving_clip(1)}
	markers := make([]format.Animation_Graph_Marker, 1, context.temp_allocator)
	markers[0] = {
		time  = 0.5,
		event = 2,
	}
	upper_markers := make([]format.Animation_Graph_Marker, 1, context.temp_allocator)
	upper_markers[0] = {
		time  = 0.25,
		event = 3,
	}
	clip_contents := make([]format.Animation_Graph_Clip_Contents, 2, context.temp_allocator)
	clip_contents[0] = {
		markers = markers,
	}
	clip_contents[1] = {
		markers = upper_markers,
	}
	events := make([]format.Animation_Graph_Event_Contents, 4, context.temp_allocator)
	parameters := make([]format.Animation_Graph_Parameter_Contents, 1, context.temp_allocator)
	parameters[0] = {
		name = "go",
		kind = .Trigger,
	}
	go := make([]format.Animation_Graph_Condition, 1, context.temp_allocator)
	go[0] = {
		parameter = 0,
		op        = .Trigger,
	}
	states := make([]format.Animation_Graph_State_Contents, 4, context.temp_allocator)
	states[0] = clip_state("stand", 0, enter = 0)
	states[1] = clip_state("walk", 0)
	states[2] = clip_state("rest", 1, enter = 1)
	states[3] = clip_state("wave", 1)
	states[2].layer, states[3].layer = 1, 1
	transitions := make([]format.Animation_Graph_Transition_Contents, 2, context.temp_allocator)
	transitions[0] = transition(NO, 3, go)
	transitions[1] = transition(0, 1, go)
	layers := make([]format.Animation_Graph_Layer_Contents, 1, context.temp_allocator)
	layers[0] = {
		name   = "upper",
		mask   = NO,
		weight = 0,
		entry  = 2,
	}
	g := make_graph(
		{
			parameters = parameters,
			clips = clip_contents,
			events = events,
			states = states,
			transitions = transitions,
			layers = layers,
		},
		clips,
	)
	inst: Instance
	init(&g, &inst, 0)
	out: Tick_Output
	// Each layer, even one that weighs nothing, raises its entry and its markers, the base's first.
	advance(&g, &inst, 0.5, &out)
	testing.expect_value(t, out.event_count, 4)
	testing.expect_value(t, out.events[0], Fired{.Enter, 0, 0})
	testing.expect_value(t, out.events[1], Fired{.Marker, 0, 2})
	testing.expect_value(t, out.events[2], Fired{.Enter, 2, 1})
	testing.expect_value(t, out.events[3], Fired{.Marker, 2, 3})

	// A trigger is seen by every layer in its tick: each takes its own transition, the one from any of its states too.
	inst.triggers = 1
	advance(&g, &inst, 0.1, &out)
	testing.expect_value(t, inst.layers[0].state, 1)
	testing.expect_value(t, inst.layers[1].state, 3)
	testing.expect_value(t, inst.triggers, 0)
}

@(test)
root_motion_comes_from_the_base_layer :: proc(t: ^testing.T) {
	clips := []Clip{moving_clip(1, to = {0, 0, 2}), moving_clip(1, to = {4, 0, 0})}
	g := layered_graph(clips, .Override)
	g.root = 0
	inst: Instance
	init(&g, &inst, 0)
	out: Tick_Output
	advance(&g, &inst, 0.25, &out)
	testing.expect(t, near(out.translation.z, 0.5) && near(out.translation.x, 0))
}

@(test)
a_mask_takes_the_weight_of_the_nearest_joint_that_it_names :: proc(t: ^testing.T) {
	names := "rootspineneckheadarm"
	joints := []format.Skin_Joint {
		{parent = -1, name = {0, 4}},
		{parent = 0, name = {4, 5}},
		{parent = 1, name = {9, 4}},
		{parent = 2, name = {13, 4}},
		{parent = 1, name = {17, 3}},
	}
	mask_joints := make([]format.Animation_Graph_Mask_Joint_Contents, 3, context.temp_allocator)
	mask_joints[0] = {"spine", 0.5}
	mask_joints[1] = {"arm", 0}
	mask_joints[2] = {"neck", 1}
	masks := make([]format.Animation_Graph_Mask_Contents, 1, context.temp_allocator)
	masks[0] = {
		name   = "upper",
		joints = mask_joints,
	}
	states := make([]format.Animation_Graph_State_Contents, 1, context.temp_allocator)
	states[0] = clip_state("s", 0)
	clip_contents := make([]format.Animation_Graph_Clip_Contents, 1, context.temp_allocator)
	g := make_graph({clips = clip_contents, states = states, masks = masks}, {moving_clip(1)})
	weights := make([]f32, len(joints), context.temp_allocator)
	mask_weights(&g, 0, transmute([]byte)names, joints, weights)
	// Above the first named joint, nothing; below each, its weight, so the arm, named at 0, leaves its spine's.
	expected := []f32{0, 0.5, 1, 1, 0}
	for w, i in weights {
		testing.expectf(t, near(w, expected[i]), "joint %d weighs %v", i, w)
	}
}
