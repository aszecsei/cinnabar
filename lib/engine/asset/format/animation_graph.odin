package asset_format

import "core:hash"
import "core:math"
import "core:mem"

import "cinnabar:core/layout"

// An animation graph is an .animation_graph text file: parameters that gameplay sets, the clips that the graph plays,
// with the events at their times, and layers of state machines, whose states each play a clip or a blend of clips by a
// parameter, and whose transitions cross-fade between them. Each layer over the first blends over the layers below it,
// by its weight and its mask of joints. Its inverse kinematics goals turn joints toward targets that gameplay gives (see
// docs/content/kinds/animation-graphs.md).
ANIMATION_GRAPH_EXTENSION :: ".animation_graph"

// A graph has at most this many parameters, so that its triggers fit in a u32.
MAX_ANIMATION_GRAPH_PARAMETERS :: 16
// A blend has at most this many clips.
MAX_ANIMATION_GRAPH_POINTS :: 8
// An event has at most this many arguments.
MAX_ANIMATION_GRAPH_ARGS :: 2
// A graph has at most this many layers, the base among them.
MAX_ANIMATION_GRAPH_LAYERS :: 4
// A graph has at most this many inverse kinematics goals.
MAX_ANIMATION_GRAPH_IK :: 8
// An index into a graph's records that is not there: a state's missing event, a transition from any state, or a layer's
// missing mask.
ANIMATION_GRAPH_NONE :: max(u32)

// Animation_Graph_Parameter_Kind is what a parameter holds: a number, true or false (1 or 0), or a trigger, which is
// set for the graph's next tick only.
Animation_Graph_Parameter_Kind :: enum u32 {
	Float,
	Bool,
	Trigger,
}

Animation_Graph_Parameter :: struct {
	name:    Slice,
	// animation_graph_hash of the name, which gameplay finds the parameter by.
	hash:    u32,
	kind:    Animation_Graph_Parameter_Kind,
	// The value that the graph starts with: a Float's number, or a Bool's 1 or 0.
	default: f32,
	padding: u32,
}
#assert(size_of(Animation_Graph_Parameter) == 24)

// Animation_Graph_Clip is a clip that the graph plays, by the name that its states and blends give it.
Animation_Graph_Clip :: struct {
	clip:         Guid,
	name:         Slice,
	// The clip's Animation_Graph_Marker records, in the order of their times.
	first_marker: u32,
	marker_count: u32,
	// The clip whose first key an additive layer takes the clip's difference from: the clip itself, or another.
	reference:    u32,
	padding:      u32,
}
#assert(size_of(Animation_Graph_Clip) == 40)

// Animation_Graph_Marker is an event at a time of a clip, in seconds from its start.
Animation_Graph_Marker :: struct {
	time:  f32,
	event: u32,
}
#assert(size_of(Animation_Graph_Marker) == 8)

Animation_Graph_Value_Kind :: enum u32 {
	None,
	Number,
	Text,
}

// Animation_Graph_Value is an argument of an event: a number or a string.
Animation_Graph_Value :: struct {
	kind:   Animation_Graph_Value_Kind,
	number: f32,
	text:   Slice,
}
#assert(size_of(Animation_Graph_Value) == 16)

// Animation_Graph_Event is what the graph raises at a clip's marker or a state's entry or exit: a name, and arguments
// of None kind after the last.
Animation_Graph_Event :: struct {
	name:    Slice,
	hash:    u32,
	padding: u32,
	args:    [MAX_ANIMATION_GRAPH_ARGS]Animation_Graph_Value,
}
#assert(size_of(Animation_Graph_Event) == 48)

// Animation_Graph_Motion is what a state plays: one clip, or a blend of clips by a Float parameter, between the two
// clips whose thresholds the parameter is between.
Animation_Graph_Motion :: enum u32 {
	Clip,
	Blend_1D,
}

// Animation_Graph_Point is a clip of a state's motion, and for a blend, the parameter's value where it plays alone.
Animation_Graph_Point :: struct {
	clip:      u32,
	threshold: f32,
}
#assert(size_of(Animation_Graph_Point) == 8)

Animation_Graph_State :: struct {
	name:             Slice,
	hash:             u32,
	motion:           Animation_Graph_Motion,
	// A Blend_1D's Float parameter, or ANIMATION_GRAPH_NONE.
	parameter:        u32,
	// The motion's Animation_Graph_Point records: one for a clip, and for a blend, in the order of their thresholds.
	first_point:      u32,
	point_count:      u32,
	// How fast the motion plays, from 0, and whether it loops or holds at its end.
	speed:            f32,
	loop:             b32,
	// The Animation_Graph_Event records that the graph raises when it enters and leaves the state, or
	// ANIMATION_GRAPH_NONE.
	enter_event:      u32,
	exit_event:       u32,
	// The state's own Animation_Graph_Transition records, in the order that the graph tries them.
	first_transition: u32,
	transition_count: u32,
	// The state's node in the text, which an editor or a debugger names it by.
	node:             u32,
}
#assert(size_of(Animation_Graph_State) == 56)

// Animation_Graph_Condition_Op is how a condition tests its parameter: a Float against value, a Bool as true or
// false, or a Trigger as set.
Animation_Graph_Condition_Op :: enum u32 {
	Greater,
	Less,
	Equal,
	Not_Equal,
	True,
	False,
	Trigger,
}

Animation_Graph_Condition :: struct {
	parameter: u32,
	op:        Animation_Graph_Condition_Op,
	value:     f32,
	padding:   u32,
}
#assert(size_of(Animation_Graph_Condition) == 16)

// Animation_Graph_Transition leaves its from state, or any other state, for its to state when all its conditions hold
// and, with an exit time, the from state has played that many times through. It cross-fades over duration seconds.
Animation_Graph_Transition :: struct {
	// A state, or ANIMATION_GRAPH_NONE for any state.
	from:            u32,
	to:              u32,
	first_condition: u32,
	condition_count: u32,
	// In plays of the from state's motion, or below 0 for none.
	exit_time:       f32,
	duration:        f32,
	node:            u32,
	padding:         u32,
}
#assert(size_of(Animation_Graph_Transition) == 32)

// Animation_Graph_Layer_Blend is how a layer blends over the layers below it: its pose replaces theirs, or its clips'
// differences from their references add to it.
Animation_Graph_Layer_Blend :: enum u32 {
	Override,
	Additive,
}

// Animation_Graph_Layer is a state machine of the graph. The first is the base, with no name, which always weighs 1,
// overrides and has no mask; each other blends over the ones before it.
Animation_Graph_Layer :: struct {
	name:        Slice,
	hash:        u32,
	blend:       Animation_Graph_Layer_Blend,
	// An Animation_Graph_Mask, or ANIMATION_GRAPH_NONE for every joint.
	mask:        u32,
	// The weight that the layer starts with, from 0 to 1, which gameplay sets.
	weight:      f32,
	// The state that it starts in, among its own.
	entry:       u32,
	// Its states: the layers' states are in the layers' order.
	first_state: u32,
	state_count: u32,
	// Its transitions from any of its states, which are in the layers' order from the blob's first_any.
	first_any:   u32,
	any_count:   u32,
	padding:     u32,
}
#assert(size_of(Animation_Graph_Layer) == 48)

// Animation_Graph_Mask is a named set of joints that a layer blends on, each by a weight: its Animation_Graph_Mask_Joint
// records. A joint below a named joint takes the weight of the nearest named one above it.
Animation_Graph_Mask :: struct {
	name:        Slice,
	first_joint: u32,
	joint_count: u32,
}
#assert(size_of(Animation_Graph_Mask) == 16)

// Animation_Graph_Mask_Joint is a joint of a mask by its name, which the game finds in the skin when it loads the
// graph, and its weight, from 0 to 1.
Animation_Graph_Mask_Joint :: struct {
	name:    Slice,
	weight:  f32,
	padding: u32,
}
#assert(size_of(Animation_Graph_Mask_Joint) == 16)

// Animation_Graph_Ik_Kind is what an inverse kinematics goal solves: a chain of two bones whose end reaches a point, a
// joint that turns to look at a point, or a leg whose foot stands on the ground under it.
Animation_Graph_Ik_Kind :: enum u32 {
	Two_Bone,
	Look_At,
	Foot,
}

// Animation_Graph_Ik is an inverse kinematics goal, which the game solves after the graph's pose toward a target that
// gameplay gives. Its joints are names, which the game finds in the skin when it loads the graph (see
// docs/animation/design.md#inverse-kinematics).
Animation_Graph_Ik :: struct {
	name:        Slice,
	// animation_graph_hash of the name, which gameplay finds the goal by.
	hash:        u32,
	kind:        Animation_Graph_Ik_Kind,
	// Two_Bone and Foot: the chain's root, middle and end joints. Look_At: the joint that turns, then two empty names.
	joints:      [3]Slice,
	// Two_Bone and Foot: the direction in the model's space that the middle joint bends toward where the pose does not
	// bend the chain. Look_At: the direction in the model's space that the joint looks along at rest. Not zero.
	direction:   [3]f32,
	// Look_At: the largest turn from the pose, in radians, from 0 to π.
	limit:       f32,
	// Foot: the end joint's height over the ground when the foot stands on it, in meters, from 0.
	foot_height: f32,
	padding:     u32,
}
#assert(size_of(Animation_Graph_Ik) == 64)

// Animation_Graph_Blob is the start of an animation graph blob (see docs/content/blobs-and-loading.md#blob-format).
Animation_Graph_Blob :: struct {
	header:      Blob_Header,
	// The first transition from any state: transitions are grouped by their from state, in the states' order, and the
	// ones from any state are last, grouped by their layer.
	first_any:   u32,
	padding:     u32,
	// The joint whose motion the graph reports as root motion, by name, or empty for none.
	root_motion: Slice,
	parameters:  Slice,
	clips:       Slice,
	markers:     Slice,
	events:      Slice,
	points:      Slice,
	states:      Slice,
	transitions: Slice,
	conditions:  Slice,
	layers:      Slice,
	masks:       Slice,
	mask_joints: Slice,
	ik:          Slice,
	// The joint that foot placement moves up or down so that the lowest foot reaches its ground, by name, or empty for
	// none.
	pelvis:      Slice,
	// The path relative to the content root, prefixed with the root's name, such as "game/animations/fox.animation_graph".
	source_path: Slice,
}

// animation_graph_hash is the hash of a parameter's, state's or event's name, which the runtime finds it by.
animation_graph_hash :: proc "contextless" (name: string) -> u32 {
	return hash.fnv32a(transmute([]byte)name)
}

animation_graph_layout :: proc() -> u64 {
	h := layout.hash(Animation_Graph_Blob)
	h ~= layout.hash(Animation_Graph_Parameter) * 31
	h ~= layout.hash(Animation_Graph_Clip) * 961
	h ~= layout.hash(Animation_Graph_Event) * 29791
	h ~= layout.hash(Animation_Graph_State) * 923521
	h ~= layout.hash(Animation_Graph_Transition) * 28629151
	h ~= layout.hash(Animation_Graph_Condition) * 887503681
	h ~= layout.hash(Animation_Graph_Layer) * 27512614111
	h ~= layout.hash(Animation_Graph_Mask) * 852891037441
	h ~= layout.hash(Animation_Graph_Mask_Joint) * 26439622160671
	h ~= layout.hash(Animation_Graph_Ik) * 819628286980801
	return h
}

// animation_graph_view checks an animation graph blob: its header, its layout, that its slices and records are inside
// it, that every index between its records is in range, that each layer's transitions stay among its states, and that
// each inverse kinematics goal's numbers are in range.
animation_graph_view :: proc(data: []byte) -> (blob: ^Animation_Graph_Blob, ok: bool) {
	blob = blob_open(
		data,
		.Animation_Graph,
		animation_graph_layout(),
		Animation_Graph_Blob,
	) or_return
	if !slice_fits(data, blob.root_motion, 1, 1) ||
	   !slice_fits(data, blob.pelvis, 1, 1) ||
	   !slice_fits(data, blob.source_path, 1, 1) ||
	   !slice_fits(
			   data,
			   blob.parameters,
			   size_of(Animation_Graph_Parameter),
			   align_of(Animation_Graph_Parameter),
		   ) ||
	   !slice_fits(
			   data,
			   blob.clips,
			   size_of(Animation_Graph_Clip),
			   align_of(Animation_Graph_Clip),
		   ) ||
	   !slice_fits(
			   data,
			   blob.markers,
			   size_of(Animation_Graph_Marker),
			   align_of(Animation_Graph_Marker),
		   ) ||
	   !slice_fits(
			   data,
			   blob.events,
			   size_of(Animation_Graph_Event),
			   align_of(Animation_Graph_Event),
		   ) ||
	   !slice_fits(
			   data,
			   blob.points,
			   size_of(Animation_Graph_Point),
			   align_of(Animation_Graph_Point),
		   ) ||
	   !slice_fits(
			   data,
			   blob.states,
			   size_of(Animation_Graph_State),
			   align_of(Animation_Graph_State),
		   ) ||
	   !slice_fits(
			   data,
			   blob.transitions,
			   size_of(Animation_Graph_Transition),
			   align_of(Animation_Graph_Transition),
		   ) ||
	   !slice_fits(
			   data,
			   blob.conditions,
			   size_of(Animation_Graph_Condition),
			   align_of(Animation_Graph_Condition),
		   ) ||
	   !slice_fits(
			   data,
			   blob.layers,
			   size_of(Animation_Graph_Layer),
			   align_of(Animation_Graph_Layer),
		   ) ||
	   !slice_fits(
			   data,
			   blob.masks,
			   size_of(Animation_Graph_Mask),
			   align_of(Animation_Graph_Mask),
		   ) ||
	   !slice_fits(
			   data,
			   blob.mask_joints,
			   size_of(Animation_Graph_Mask_Joint),
			   align_of(Animation_Graph_Mask_Joint),
		   ) ||
	   !slice_fits(data, blob.ik, size_of(Animation_Graph_Ik), align_of(Animation_Graph_Ik)) {
		return nil, false
	}
	parameters := animation_graph_parameters(data, blob)
	clips := animation_graph_clips(data, blob)
	markers := animation_graph_markers(data, blob)
	events := animation_graph_events(data, blob)
	points := animation_graph_points(data, blob)
	states := animation_graph_states(data, blob)
	transitions := animation_graph_transitions(data, blob)
	conditions := animation_graph_conditions(data, blob)
	layers := animation_graph_layers(data, blob)
	masks := animation_graph_masks(data, blob)
	mask_joints := animation_graph_mask_joints(data, blob)
	ik := animation_graph_ik(data, blob)
	range :: proc(first, count: u32, length: int) -> bool {
		return u64(first) + u64(count) <= u64(length)
	}
	optional :: proc(index: u32, length: int) -> bool {
		return index == ANIMATION_GRAPH_NONE || int(index) < length
	}
	if len(parameters) > MAX_ANIMATION_GRAPH_PARAMETERS ||
	   len(ik) > MAX_ANIMATION_GRAPH_IK ||
	   len(layers) == 0 ||
	   len(layers) > MAX_ANIMATION_GRAPH_LAYERS ||
	   int(blob.first_any) > len(transitions) {
		return nil, false
	}
	// The layers' states, and their transitions from any state, follow one another and cover them all.
	next_state, next_any := u32(0), blob.first_any
	for l, i in layers {
		if !slice_fits(data, l.name, 1, 1) ||
		   l.blend > max(Animation_Graph_Layer_Blend) ||
		   !optional(l.mask, len(masks)) ||
		   !(l.weight >= 0 && l.weight <= 1) ||
		   l.first_state != next_state ||
		   l.state_count == 0 ||
		   !range(l.first_state, l.state_count, len(states)) ||
		   l.entry < l.first_state ||
		   l.entry - l.first_state >= l.state_count ||
		   l.first_any != next_any ||
		   !range(l.first_any, l.any_count, len(transitions)) {
			return nil, false
		}
		if i == 0 && (l.blend != .Override || l.mask != ANIMATION_GRAPH_NONE || l.weight != 1) {
			return nil, false
		}
		next_state += l.state_count
		next_any += l.any_count
	}
	if int(next_state) != len(states) || int(next_any) != len(transitions) {
		return nil, false
	}
	for m in masks {
		if !slice_fits(data, m.name, 1, 1) ||
		   !range(m.first_joint, m.joint_count, len(mask_joints)) {
			return nil, false
		}
	}
	for j in mask_joints {
		if !slice_fits(data, j.name, 1, 1) || !(j.weight >= 0 && j.weight <= 1) {
			return nil, false
		}
	}
	for g in ik {
		length :=
			g.direction.x * g.direction.x +
			g.direction.y * g.direction.y +
			g.direction.z * g.direction.z
		if !slice_fits(data, g.name, 1, 1) ||
		   g.kind > max(Animation_Graph_Ik_Kind) ||
		   !(length > 0 && length < max(f32)) ||
		   !(g.limit >= 0 && g.limit <= math.PI) ||
		   !(g.foot_height >= 0 && g.foot_height < max(f32)) {
			return nil, false
		}
		for j, i in g.joints {
			// A look-at names one joint, and a chain names three.
			if !slice_fits(data, j, 1, 1) || (j.size == 0) != (g.kind == .Look_At && i > 0) {
				return nil, false
			}
		}
	}
	for p in parameters {
		if !slice_fits(data, p.name, 1, 1) || p.kind > max(Animation_Graph_Parameter_Kind) {
			return nil, false
		}
	}
	for c in clips {
		if !slice_fits(data, c.name, 1, 1) ||
		   !range(c.first_marker, c.marker_count, len(markers)) ||
		   int(c.reference) >= len(clips) {
			return nil, false
		}
	}
	for m in markers {
		if int(m.event) >= len(events) {
			return nil, false
		}
	}
	for e in events {
		if !slice_fits(data, e.name, 1, 1) {
			return nil, false
		}
		for a in e.args {
			if a.kind > max(Animation_Graph_Value_Kind) || !slice_fits(data, a.text, 1, 1) {
				return nil, false
			}
		}
	}
	for p in points {
		if int(p.clip) >= len(clips) {
			return nil, false
		}
	}
	for s in states {
		if !slice_fits(data, s.name, 1, 1) ||
		   s.motion > max(Animation_Graph_Motion) ||
		   s.point_count == 0 ||
		   !range(s.first_point, s.point_count, len(points)) ||
		   !range(s.first_transition, s.transition_count, int(blob.first_any)) ||
		   !optional(s.enter_event, len(events)) ||
		   !optional(s.exit_event, len(events)) {
			return nil, false
		}
		if s.motion == .Blend_1D {
			if int(s.parameter) >= len(parameters) ||
			   parameters[s.parameter].kind != .Float ||
			   s.point_count > MAX_ANIMATION_GRAPH_POINTS {
				return nil, false
			}
		} else if s.point_count != 1 {
			return nil, false
		}
	}
	for t, i in transitions {
		any_state := i >= int(blob.first_any)
		if any_state != (t.from == ANIMATION_GRAPH_NONE) ||
		   !optional(t.from, len(states)) ||
		   int(t.to) >= len(states) ||
		   !range(t.first_condition, t.condition_count, len(conditions)) {
			return nil, false
		}
	}
	for c in conditions {
		if int(c.parameter) >= len(parameters) || c.op > max(Animation_Graph_Condition_Op) {
			return nil, false
		}
	}
	// A layer's transitions, its states' own and those from any of its states, go to its states.
	for l in layers {
		inside :: proc(state: u32, l: Animation_Graph_Layer) -> bool {
			return state >= l.first_state && state - l.first_state < l.state_count
		}
		for s in states[l.first_state:][:l.state_count] {
			for t in transitions[s.first_transition:][:s.transition_count] {
				if !inside(t.to, l) {
					return nil, false
				}
			}
		}
		for t in transitions[l.first_any:][:l.any_count] {
			if !inside(t.to, l) {
				return nil, false
			}
		}
	}
	return blob, true
}

animation_graph_parameters :: proc "contextless" (
	data: []byte,
	blob: ^Animation_Graph_Blob,
) -> []Animation_Graph_Parameter {
	return blob_records(data, blob.parameters, Animation_Graph_Parameter)
}

animation_graph_clips :: proc "contextless" (
	data: []byte,
	blob: ^Animation_Graph_Blob,
) -> []Animation_Graph_Clip {
	return blob_records(data, blob.clips, Animation_Graph_Clip)
}

animation_graph_markers :: proc "contextless" (
	data: []byte,
	blob: ^Animation_Graph_Blob,
) -> []Animation_Graph_Marker {
	return blob_records(data, blob.markers, Animation_Graph_Marker)
}

animation_graph_events :: proc "contextless" (
	data: []byte,
	blob: ^Animation_Graph_Blob,
) -> []Animation_Graph_Event {
	return blob_records(data, blob.events, Animation_Graph_Event)
}

animation_graph_points :: proc "contextless" (
	data: []byte,
	blob: ^Animation_Graph_Blob,
) -> []Animation_Graph_Point {
	return blob_records(data, blob.points, Animation_Graph_Point)
}

animation_graph_states :: proc "contextless" (
	data: []byte,
	blob: ^Animation_Graph_Blob,
) -> []Animation_Graph_State {
	return blob_records(data, blob.states, Animation_Graph_State)
}

animation_graph_transitions :: proc "contextless" (
	data: []byte,
	blob: ^Animation_Graph_Blob,
) -> []Animation_Graph_Transition {
	return blob_records(data, blob.transitions, Animation_Graph_Transition)
}

animation_graph_conditions :: proc "contextless" (
	data: []byte,
	blob: ^Animation_Graph_Blob,
) -> []Animation_Graph_Condition {
	return blob_records(data, blob.conditions, Animation_Graph_Condition)
}

animation_graph_layers :: proc "contextless" (
	data: []byte,
	blob: ^Animation_Graph_Blob,
) -> []Animation_Graph_Layer {
	return blob_records(data, blob.layers, Animation_Graph_Layer)
}

animation_graph_masks :: proc "contextless" (
	data: []byte,
	blob: ^Animation_Graph_Blob,
) -> []Animation_Graph_Mask {
	return blob_records(data, blob.masks, Animation_Graph_Mask)
}

animation_graph_mask_joints :: proc "contextless" (
	data: []byte,
	blob: ^Animation_Graph_Blob,
) -> []Animation_Graph_Mask_Joint {
	return blob_records(data, blob.mask_joints, Animation_Graph_Mask_Joint)
}

animation_graph_ik :: proc "contextless" (
	data: []byte,
	blob: ^Animation_Graph_Blob,
) -> []Animation_Graph_Ik {
	return blob_records(data, blob.ik, Animation_Graph_Ik)
}

Animation_Graph_Parameter_Contents :: struct {
	name:    string,
	kind:    Animation_Graph_Parameter_Kind,
	default: f32,
}

// Animation_Graph_Clip_Contents is a clip as animation_graph_write takes it, with its markers, whose events index the
// graph's events, and the clip that an additive layer takes its difference from, or nil for itself.
Animation_Graph_Clip_Contents :: struct {
	name:      string,
	clip:      Guid,
	markers:   []Animation_Graph_Marker,
	reference: Maybe(u32),
}

Animation_Graph_Value_Contents :: struct {
	kind:   Animation_Graph_Value_Kind,
	number: f32,
	text:   string,
}

Animation_Graph_Event_Contents :: struct {
	name: string,
	args: [MAX_ANIMATION_GRAPH_ARGS]Animation_Graph_Value_Contents,
}

// Animation_Graph_State_Contents is a state as animation_graph_write takes it, with its points. Its transitions are
// the graph's whose from is the state. Its layer is 0 for the base, or one more than its index in the graph's layers.
Animation_Graph_State_Contents :: struct {
	name:        string,
	layer:       u32,
	motion:      Animation_Graph_Motion,
	parameter:   u32,
	points:      []Animation_Graph_Point,
	speed:       f32,
	loop:        bool,
	enter_event: u32,
	exit_event:  u32,
	node:        u32,
}

Animation_Graph_Transition_Contents :: struct {
	from:       u32,
	to:         u32,
	conditions: []Animation_Graph_Condition,
	exit_time:  f32,
	duration:   f32,
	node:       u32,
}

// Animation_Graph_Layer_Contents is a layer over the base as animation_graph_write takes it. Its states are the
// graph's whose layer is its.
Animation_Graph_Layer_Contents :: struct {
	name:   string,
	blend:  Animation_Graph_Layer_Blend,
	// An index into the graph's masks, or ANIMATION_GRAPH_NONE.
	mask:   u32,
	weight: f32,
	entry:  u32,
}

Animation_Graph_Mask_Joint_Contents :: struct {
	name:   string,
	weight: f32,
}

Animation_Graph_Mask_Contents :: struct {
	name:   string,
	joints: []Animation_Graph_Mask_Joint_Contents,
}

// Animation_Graph_Ik_Contents is an inverse kinematics goal as animation_graph_write takes it. A look-at's last two joints
// are empty.
Animation_Graph_Ik_Contents :: struct {
	name:        string,
	kind:        Animation_Graph_Ik_Kind,
	joints:      [3]string,
	direction:   [3]f32,
	limit:       f32,
	foot_height: f32,
}

Animation_Graph_Contents :: struct {
	guid:        Guid,
	key:         u64,
	// The base layer's entry state.
	entry:       u32,
	root_motion: string,
	pelvis:      string,
	parameters:  []Animation_Graph_Parameter_Contents,
	clips:       []Animation_Graph_Clip_Contents,
	events:      []Animation_Graph_Event_Contents,
	// In the order of their layers.
	states:      []Animation_Graph_State_Contents,
	// In the order that the graph tries them, among those from the same state.
	transitions: []Animation_Graph_Transition_Contents,
	// The layers over the base, in their order.
	layers:      []Animation_Graph_Layer_Contents,
	masks:       []Animation_Graph_Mask_Contents,
	ik:          []Animation_Graph_Ik_Contents,
	source_path: string,
}

// animation_graph_write builds an animation graph blob. It makes the base layer from the entry, before the contents'
// layers. It groups the transitions by their from state, in the states' order, and puts those from any state last,
// grouped by their to state's layer, keeping their order within each group. The states must be in their layers' order.
animation_graph_write :: proc(
	contents: Animation_Graph_Contents,
	allocator := context.allocator,
) -> []byte {
	buffer := make([dynamic]byte, size_of(Animation_Graph_Blob), allocator)
	marker_count, point_count, condition_count := 0, 0, 0
	for c in contents.clips {
		marker_count += len(c.markers)
	}
	for s in contents.states {
		point_count += len(s.points)
	}
	for t in contents.transitions {
		condition_count += len(t.conditions)
	}
	mask_joint_count := 0
	for m in contents.masks {
		mask_joint_count += len(m.joints)
	}
	layer_count := 1 + len(contents.layers)
	parameters := reserve_records(&buffer, Animation_Graph_Parameter, len(contents.parameters))
	clips := reserve_records(&buffer, Animation_Graph_Clip, len(contents.clips))
	markers := reserve_records(&buffer, Animation_Graph_Marker, marker_count)
	events := reserve_records(&buffer, Animation_Graph_Event, len(contents.events))
	points := reserve_records(&buffer, Animation_Graph_Point, point_count)
	states := reserve_records(&buffer, Animation_Graph_State, len(contents.states))
	transitions := reserve_records(&buffer, Animation_Graph_Transition, len(contents.transitions))
	conditions := reserve_records(&buffer, Animation_Graph_Condition, condition_count)
	layers := reserve_records(&buffer, Animation_Graph_Layer, layer_count)
	masks := reserve_records(&buffer, Animation_Graph_Mask, len(contents.masks))
	mask_joints := reserve_records(&buffer, Animation_Graph_Mask_Joint, mask_joint_count)
	ik := reserve_records(&buffer, Animation_Graph_Ik, len(contents.ik))
	text :: proc(buffer: ^[dynamic]byte, s: string) -> Slice {
		return append_bytes(buffer, transmute([]byte)s)
	}

	for p, i in contents.parameters {
		record := Animation_Graph_Parameter {
			name    = text(&buffer, p.name),
			hash    = animation_graph_hash(p.name),
			kind    = p.kind,
			default = p.default,
		}
		put_record(&buffer, parameters, i, &record)
	}
	next_marker := 0
	for c, i in contents.clips {
		record := Animation_Graph_Clip {
			clip         = c.clip,
			name         = text(&buffer, c.name),
			first_marker = u32(next_marker),
			marker_count = u32(len(c.markers)),
			reference    = c.reference.? or_else u32(i),
		}
		put_record(&buffer, clips, i, &record)
		for m in c.markers {
			m := m
			put_record(&buffer, markers, next_marker, &m)
			next_marker += 1
		}
	}
	for e, i in contents.events {
		record := Animation_Graph_Event {
			name = text(&buffer, e.name),
			hash = animation_graph_hash(e.name),
		}
		for a, j in e.args {
			record.args[j] = {
				kind   = a.kind,
				number = a.number,
				text   = text(&buffer, a.text),
			}
		}
		put_record(&buffer, events, i, &record)
	}

	// The transitions in their groups, and the first of each state's group.
	order := make([dynamic]int, 0, len(contents.transitions), context.temp_allocator)
	first := make([]u32, len(contents.states), context.temp_allocator)
	count := make([]u32, len(contents.states), context.temp_allocator)
	for _, s in contents.states {
		first[s] = u32(len(order))
		for t, i in contents.transitions {
			if t.from == u32(s) {
				append(&order, i)
				count[s] += 1
			}
		}
	}
	first_any := u32(len(order))
	any_first := make([]u32, layer_count, context.temp_allocator)
	any_count := make([]u32, layer_count, context.temp_allocator)
	for layer in 0 ..< layer_count {
		any_first[layer] = u32(len(order))
		for t, i in contents.transitions {
			if t.from == ANIMATION_GRAPH_NONE && contents.states[t.to].layer == u32(layer) {
				append(&order, i)
				any_count[layer] += 1
			}
		}
	}
	next_condition := 0
	for index, i in order {
		t := contents.transitions[index]
		record := Animation_Graph_Transition {
			from            = t.from,
			to              = t.to,
			first_condition = u32(next_condition),
			condition_count = u32(len(t.conditions)),
			exit_time       = t.exit_time,
			duration        = t.duration,
			node            = t.node,
		}
		put_record(&buffer, transitions, i, &record)
		for c in t.conditions {
			c := c
			put_record(&buffer, conditions, next_condition, &c)
			next_condition += 1
		}
	}

	next_point := 0
	for s, i in contents.states {
		record := Animation_Graph_State {
			name             = text(&buffer, s.name),
			hash             = animation_graph_hash(s.name),
			motion           = s.motion,
			parameter        = s.parameter,
			first_point      = u32(next_point),
			point_count      = u32(len(s.points)),
			speed            = s.speed,
			loop             = b32(s.loop),
			enter_event      = s.enter_event,
			exit_event       = s.exit_event,
			first_transition = first[i],
			transition_count = count[i],
			node             = s.node,
		}
		put_record(&buffer, states, i, &record)
		for p in s.points {
			p := p
			put_record(&buffer, points, next_point, &p)
			next_point += 1
		}
	}

	state_first := make([]u32, layer_count, context.temp_allocator)
	state_count := make([]u32, layer_count, context.temp_allocator)
	for s, i in contents.states {
		assert(
			i == 0 || s.layer >= contents.states[i - 1].layer,
			"states are in their layers' order",
		)
		if state_count[s.layer] == 0 {
			state_first[s.layer] = u32(i)
		}
		state_count[s.layer] += 1
	}
	for layer in 0 ..< layer_count {
		record := Animation_Graph_Layer {
			blend       = .Override,
			mask        = ANIMATION_GRAPH_NONE,
			weight      = 1,
			entry       = contents.entry,
			first_state = state_first[layer],
			state_count = state_count[layer],
			first_any   = any_first[layer],
			any_count   = any_count[layer],
		}
		if layer > 0 {
			l := contents.layers[layer - 1]
			record.name, record.hash = text(&buffer, l.name), animation_graph_hash(l.name)
			record.blend, record.mask, record.weight, record.entry =
				l.blend, l.mask, l.weight, l.entry
		}
		put_record(&buffer, layers, layer, &record)
	}
	next_joint := 0
	for m, i in contents.masks {
		record := Animation_Graph_Mask {
			name        = text(&buffer, m.name),
			first_joint = u32(next_joint),
			joint_count = u32(len(m.joints)),
		}
		put_record(&buffer, masks, i, &record)
		for j in m.joints {
			joint := Animation_Graph_Mask_Joint {
				name   = text(&buffer, j.name),
				weight = j.weight,
			}
			put_record(&buffer, mask_joints, next_joint, &joint)
			next_joint += 1
		}
	}

	for g, i in contents.ik {
		record := Animation_Graph_Ik {
			name        = text(&buffer, g.name),
			hash        = animation_graph_hash(g.name),
			kind        = g.kind,
			direction   = g.direction,
			limit       = g.limit,
			foot_height = g.foot_height,
		}
		for j, k in g.joints {
			record.joints[k] = text(&buffer, j)
		}
		put_record(&buffer, ik, i, &record)
	}

	root_motion := text(&buffer, contents.root_motion)
	pelvis := text(&buffer, contents.pelvis)
	source_path := text(&buffer, contents.source_path)
	blob := Animation_Graph_Blob {
		header = {
			magic = BLOB_MAGIC,
			kind = .Animation_Graph,
			layout = animation_graph_layout(),
			key = contents.key,
			guid = contents.guid,
		},
		first_any = first_any,
		root_motion = root_motion,
		parameters = parameters,
		clips = clips,
		markers = markers,
		events = events,
		points = points,
		states = states,
		transitions = transitions,
		conditions = conditions,
		layers = layers,
		masks = masks,
		mask_joints = mask_joints,
		ik = ik,
		pelvis = pelvis,
		source_path = source_path,
	}
	mem.copy(raw_data(buffer), &blob, size_of(blob))
	return buffer[:]
}
