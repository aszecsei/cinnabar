package asset_format

import "core:math"
import "core:testing"

// test_graph is a blob of two states, idle and a blend of walk and run, and over them an additive layer of one state
// under a mask, with a foot and a look-at, at the runtime's alignment.
@(private = "file")
test_graph :: proc() -> []byte {
	walk, _ := guid_parse(TEST_GUID)
	contents := Animation_Graph_Contents {
		key         = 7,
		entry       = 0,
		root_motion = "Root",
		pelvis      = "Hips",
		parameters  = {
			{name = "speed", kind = .Float},
			{name = "look", kind = .Trigger},
			{name = "grounded", kind = .Bool, default = 1},
		},
		clips       = {
			{
				name = "walk",
				clip = walk,
				markers = {{time = 0.2, event = 0}, {time = 0.6, event = 1}},
			},
			{name = "run", clip = walk, reference = 0},
		},
		events      = {
			{name = "footstep", args = {{kind = .Text, text = "left"}, {}}},
			{
				name = "footstep",
				args = {{kind = .Text, text = "right"}, {kind = .Number, number = 2}},
			},
			{name = "started"},
		},
		states      = {
			{
				name = "idle",
				motion = .Clip,
				parameter = ANIMATION_GRAPH_NONE,
				points = {{clip = 0}},
				speed = 1,
				loop = true,
				enter_event = ANIMATION_GRAPH_NONE,
				exit_event = ANIMATION_GRAPH_NONE,
				node = 1,
			},
			{
				name = "move",
				motion = .Blend_1D,
				parameter = 0,
				points = {{clip = 0, threshold = 0.5}, {clip = 1, threshold = 3}},
				speed = 1,
				loop = true,
				enter_event = 2,
				exit_event = ANIMATION_GRAPH_NONE,
				node = 2,
			},
			{
				name = "nod",
				layer = 1,
				motion = .Clip,
				parameter = ANIMATION_GRAPH_NONE,
				points = {{clip = 1}},
				speed = 1,
				loop = true,
				enter_event = ANIMATION_GRAPH_NONE,
				exit_event = ANIMATION_GRAPH_NONE,
				node = 3,
			},
		},
		// Out of their groups' order, which the writer puts right.
		transitions = {
			{
				from = ANIMATION_GRAPH_NONE,
				to = 2,
				conditions = {{parameter = 1, op = .Trigger}},
				exit_time = -1,
				node = 13,
			},
			{
				from = ANIMATION_GRAPH_NONE,
				to = 0,
				conditions = {{parameter = 1, op = .Trigger}},
				exit_time = -1,
				duration = 0.1,
				node = 12,
			},
			{
				from = 1,
				to = 0,
				conditions = {{parameter = 0, op = .Less, value = 0.1}},
				exit_time = -1,
				duration = 0.3,
				node = 11,
			},
			{
				from = 0,
				to = 1,
				conditions = {
					{parameter = 0, op = .Greater, value = 0.1},
					{parameter = 2, op = .True},
				},
				exit_time = -1,
				duration = 0.25,
				node = 10,
			},
		},
		layers      = {{name = "upper", blend = .Additive, mask = 0, weight = 0.5, entry = 2}},
		masks       = {
			{
				name = "head",
				joints = {{name = "Neck", weight = 1}, {name = "Spine", weight = 0.4}},
			},
		},
		ik          = {
			{
				name = "left_foot",
				kind = .Foot,
				joints = {"Thigh", "Shin", "Ankle"},
				direction = {0, 0, 1},
				limit = math.PI,
				foot_height = 0.08,
			},
			{
				name = "gaze",
				kind = .Look_At,
				joints = {"Head", "", ""},
				direction = {0, 0, 1},
				limit = 1,
			},
		},
		source_path = "game/animations/fox.animation_graph",
	}
	return aligned(animation_graph_write(contents, context.temp_allocator))
}

@(test)
animation_graph_blobs_round_trip :: proc(t: ^testing.T) {
	data := test_graph()
	blob, ok := animation_graph_view(data)
	testing.expect(t, ok)
	if !ok {
		return
	}
	testing.expect_value(t, blob.header.key, 7)
	testing.expect_value(t, blob_string(data, blob.root_motion), "Root")
	testing.expect_value(t, blob_string(data, blob.pelvis), "Hips")
	testing.expect_value(
		t,
		blob_string(data, blob.source_path),
		"game/animations/fox.animation_graph",
	)

	parameters := animation_graph_parameters(data, blob)
	testing.expect_value(t, len(parameters), 3)
	testing.expect_value(t, blob_string(data, parameters[1].name), "look")
	testing.expect_value(t, parameters[1].hash, animation_graph_hash("look"))
	testing.expect_value(t, parameters[2].default, 1)

	clips := animation_graph_clips(data, blob)
	markers := animation_graph_markers(data, blob)
	events := animation_graph_events(data, blob)
	testing.expect_value(t, clips[0].marker_count, 2)
	testing.expect_value(t, clips[1].marker_count, 0)
	second := events[markers[clips[0].first_marker + 1].event]
	testing.expect_value(t, blob_string(data, second.name), "footstep")
	testing.expect_value(t, blob_string(data, second.args[0].text), "right")
	testing.expect_value(t, second.args[1].number, 2)
	testing.expect_value(t, events[2].args[0].kind, Animation_Graph_Value_Kind.None)
	// A clip without a reference is its own.
	testing.expect_value(t, clips[0].reference, 0)
	testing.expect_value(t, clips[1].reference, 0)

	// Each state's transitions are its own, in their order, and those from any state are last.
	states := animation_graph_states(data, blob)
	transitions := animation_graph_transitions(data, blob)
	testing.expect_value(t, blob.first_any, 2)
	testing.expect_value(t, transitions[states[0].first_transition].node, 10)
	testing.expect_value(t, transitions[states[1].first_transition].node, 11)
	testing.expect_value(t, transitions[2].from, ANIMATION_GRAPH_NONE)
	testing.expect_value(t, transitions[2].node, 12)

	// The base layer is first, from the entry; each layer has its states, and its transitions from any of them.
	layers := animation_graph_layers(data, blob)
	testing.expect_value(t, len(layers), 2)
	testing.expect_value(t, layers[0].name.size, 0)
	testing.expect_value(t, layers[0].mask, ANIMATION_GRAPH_NONE)
	testing.expect_value(t, layers[0].weight, 1)
	testing.expect_value(t, layers[0].state_count, 2)
	testing.expect_value(t, layers[0].first_any, 2)
	testing.expect_value(t, layers[0].any_count, 1)
	upper := layers[1]
	testing.expect_value(t, blob_string(data, upper.name), "upper")
	testing.expect_value(t, upper.hash, animation_graph_hash("upper"))
	testing.expect_value(t, upper.blend, Animation_Graph_Layer_Blend.Additive)
	testing.expect_value(t, upper.weight, 0.5)
	testing.expect_value(t, upper.entry, 2)
	testing.expect_value(t, upper.first_state, 2)
	testing.expect_value(t, upper.state_count, 1)
	testing.expect_value(t, transitions[upper.first_any].node, 13)
	masks := animation_graph_masks(data, blob)
	joints := animation_graph_mask_joints(data, blob)
	head := masks[upper.mask]
	testing.expect_value(t, blob_string(data, head.name), "head")
	testing.expect_value(t, head.joint_count, 2)
	testing.expect_value(t, blob_string(data, joints[head.first_joint + 1].name), "Spine")
	testing.expect_value(t, joints[head.first_joint + 1].weight, 0.4)
	conditions := animation_graph_conditions(data, blob)
	from_idle := transitions[states[0].first_transition]
	testing.expect_value(t, from_idle.condition_count, 2)
	testing.expect_value(
		t,
		conditions[from_idle.first_condition + 1].op,
		Animation_Graph_Condition_Op.True,
	)

	points := animation_graph_points(data, blob)
	testing.expect_value(t, states[1].point_count, 2)
	testing.expect_value(t, points[states[1].first_point + 1].threshold, 3)
	testing.expect_value(t, states[1].enter_event, 2)
	testing.expect(t, bool(states[0].loop))

	ik := animation_graph_ik(data, blob)
	testing.expect_value(t, len(ik), 2)
	testing.expect_value(t, ik[0].kind, Animation_Graph_Ik_Kind.Foot)
	testing.expect_value(t, ik[0].hash, animation_graph_hash("left_foot"))
	testing.expect_value(t, blob_string(data, ik[0].joints[1]), "Shin")
	testing.expect_value(t, ik[0].foot_height, 0.08)
	testing.expect_value(t, ik[1].kind, Animation_Graph_Ik_Kind.Look_At)
	testing.expect_value(t, blob_string(data, ik[1].joints[0]), "Head")
	testing.expect_value(t, ik[1].joints[2].size, 0)
	testing.expect_value(t, ik[1].limit, 1)
}

@(test)
animation_graph_blobs_with_bad_indices_are_refused :: proc(t: ^testing.T) {
	data := test_graph()
	blob, ok := animation_graph_view(data)
	testing.expect(t, ok)
	if !ok {
		return
	}
	states := animation_graph_states(data, blob)
	transitions := animation_graph_transitions(data, blob)

	saved := transitions[0].to
	transitions[0].to = 2
	_, ok = animation_graph_view(data)
	testing.expect(t, !ok, "a transition to a state that is not there")
	transitions[0].to = saved

	saved = states[1].parameter
	states[1].parameter = 1
	_, ok = animation_graph_view(data)
	testing.expect(t, !ok, "a blend by a trigger")
	states[1].parameter = saved

	saved = states[0].point_count
	states[0].point_count = 2
	_, ok = animation_graph_view(data)
	testing.expect(t, !ok, "a clip state with two clips")
	states[0].point_count = saved

	saved = transitions[2].from
	transitions[2].from = 0
	_, ok = animation_graph_view(data)
	testing.expect(t, !ok, "a transition from a state among those from any")
	transitions[2].from = saved

	layers := animation_graph_layers(data, blob)
	clips := animation_graph_clips(data, blob)
	saved = transitions[3].to
	transitions[3].to = 0
	_, ok = animation_graph_view(data)
	testing.expect(t, !ok, "a layer's transition to another layer's state")
	transitions[3].to = saved

	saved = layers[1].entry
	layers[1].entry = 0
	_, ok = animation_graph_view(data)
	testing.expect(t, !ok, "a layer that starts in another's state")
	layers[1].entry = saved

	saved = layers[1].mask
	layers[1].mask = 1
	_, ok = animation_graph_view(data)
	testing.expect(t, !ok, "a mask that is not there")
	layers[1].mask = saved

	layers[0].mask = 0
	_, ok = animation_graph_view(data)
	testing.expect(t, !ok, "a base layer with a mask")
	layers[0].mask = ANIMATION_GRAPH_NONE

	mask_joints := animation_graph_mask_joints(data, blob)
	for weight in ([]f32{-0.5, 1.5, math.nan_f32()}) {
		mask_joints[0].weight = weight
		_, ok = animation_graph_view(data)
		testing.expectf(t, !ok, "a mask's joint at a weight of %v", weight)
	}
	mask_joints[0].weight = 1

	ik := animation_graph_ik(data, blob)
	for limit in ([]f32{-0.1, 4, math.nan_f32()}) {
		ik[1].limit = limit
		_, ok = animation_graph_view(data)
		testing.expectf(t, !ok, "a look-at's limit of %v", limit)
	}
	ik[1].limit = 1
	ik[0].direction = {}
	_, ok = animation_graph_view(data)
	testing.expect(t, !ok, "a goal without a direction")
	ik[0].direction = {0, 0, 1}
	ik[0].foot_height = -1
	_, ok = animation_graph_view(data)
	testing.expect(t, !ok, "a foot below its joint")
	ik[0].foot_height = 0.08
	ik[1].joints[1] = ik[0].joints[1]
	_, ok = animation_graph_view(data)
	testing.expect(t, !ok, "a look-at that names a chain")
	ik[1].joints[1] = {}

	saved = clips[1].reference
	clips[1].reference = 2
	_, ok = animation_graph_view(data)
	testing.expect(t, !ok, "a reference to a clip that is not there")
	clips[1].reference = saved

	_, ok = animation_graph_view(data)
	testing.expect(t, ok)
	_, ok = animation_graph_view(data[:size_of(Animation_Graph_Blob) - 1])
	testing.expect(t, !ok)
}
