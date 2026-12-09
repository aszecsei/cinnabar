package anim_graph

import "core:math"

import format "cinnabar:engine/asset/format"

// A graph has at most this many layers, the base among them.
MAX_LAYERS :: format.MAX_ANIMATION_GRAPH_LAYERS
// An instance keeps at most this many weighted samples of clips, over all its layers.
MAX_SAMPLES :: 16
// A layer keeps at most this many samples: the current state's, a state that it fades from, and those that an
// interrupted fade froze. Past it, the lightest are dropped.
MAX_LAYER_SAMPLES :: 8
// A layer leaves at least this many of the instance's samples for each layer above it.
LAYER_RESERVE :: 2
// present's scratch holds this many poses: a clip's, a layer's and its reference's.
PRESENT_SCRATCH :: 3
// A tick raises at most this many events; past it, Tick_Output counts the rest as dropped. Each layer can raise an
// exit, an enter and markers in one tick.
MAX_TICK_EVENTS :: 32
// A state or a clip that is not there.
NONE :: max(u16)

Sample_Flag :: enum u8 {
	// The clip wraps at its end, rather than holding there.
	Loop,
	// An interrupted fade stopped the clip, which fades out where it stopped.
	Frozen,
}

Sample_Flags :: bit_set[Sample_Flag;u8]

// Sample is one clip that an instance plays, with its weight after the last tick and the one before, which
// presentation interpolates between (see docs/animation/design.md#ticks-and-presentation).
Sample :: struct {
	clip:            u16,
	// The state that plays it, and its point in the state's motion, which together name the sample from tick to tick.
	state:           u16,
	point:           u8,
	flags:           Sample_Flags,
	// Seconds into the clip after the last tick, and how far the last tick moved it, before any wrap.
	time:            f32,
	step:            f32,
	weight:          f32,
	previous_weight: f32,
	// A frozen sample's weight when it froze, which fades to 0 over the fade.
	base:            f32,
}

// Layer is what an instance keeps of one of its graph's layers: its state, the fade between states, its samples among
// the instance's, and its weight (see docs/animation/design.md#layers).
Layer :: struct {
	state:           u16,
	// The state that the current one fades from, or NONE.
	source:          u16,
	// The layer's samples: a run of the instance's.
	first_sample:    u8,
	sample_count:    u8,
	// Plays of the current state's motion, and of the source's, from their entry: the integer part counts loops.
	progress:        f32,
	source_progress: f32,
	// Seconds into the fade to the current state, and its length; the fade is over at its length.
	fade:            f32,
	fade_duration:   f32,
	// The node ID of the last transition that it took, or 0, which an editor shows it by.
	transition:      u32,
	// The layer's name's hash, so a new graph keeps the weight of a layer that it still has.
	hash:            u32,
	// The weight that gameplay set, from 0 to 1, which the next tick takes; and the weights after the last tick and the
	// one before, which presentation interpolates between. The base layer always weighs 1.
	weight:          f32,
	ticked_weight:   f32,
	previous_weight: f32,
}

// Instance is what one entity's graph keeps from tick to tick: its parameters, and each layer's state, fade and
// samples. It is plain data, so it lives in a component.
Instance :: struct {
	// The graph blob's key that the instance was made for, so a new blob makes it again.
	key:         u64,
	parameters:  [format.MAX_ANIMATION_GRAPH_PARAMETERS]f32,
	// Each parameter's name's hash, so a new graph finds the values of the ones that it still has.
	hashes:      [format.MAX_ANIMATION_GRAPH_PARAMETERS]u32,
	// A bit for each trigger parameter that is set, which the next tick sees and then clears.
	triggers:    u32,
	// Whether the graph has ticked since it started in its entry states, whose entries the first tick raises.
	started:     bool,
	layer_count: u8,
	// The base layer first, then each that blends over the ones before it.
	layers:      [MAX_LAYERS]Layer,
	// Each layer's samples, in the layers' order.
	samples:     [MAX_SAMPLES]Sample,
}
#assert(size_of(Instance) <= 768)

// Fired_Kind is why the graph raised an event: it left a state, entered one, or passed a clip's marker.
Fired_Kind :: enum u8 {
	Exit,
	Enter,
	Marker,
}

// Fired is an event that a tick raised: an index into the graph blob's events, and the state that raised it.
Fired :: struct {
	kind:  Fired_Kind,
	state: u16,
	event: u32,
}

// Tick_Output is what a tick gives back besides the instance: its events in the order that they happened, and the
// root motion that it moved (see docs/animation/design.md#root-motion).
Tick_Output :: struct {
	events:      [MAX_TICK_EVENTS]Fired,
	event_count: int,
	dropped:     int,
	// The root joint's move over the tick, in the model's space turned to its heading at the tick's start, along x
	// and z, and its turn about y, in radians.
	translation: [3]f32,
	yaw:         f32,
}

// Clip is a clip's blob, which the caller loaded.
Clip :: struct {
	data: []byte,
	blob: ^format.Animation_Blob,
}

// Graph is what a tick reads: the graph blob and its clips' blobs, in the blob's order. Without a blob, the graph
// plays its one clip, looping or held: an Animator's clip without a graph.
Graph :: struct {
	data:                 []byte,
	blob:                 ^format.Animation_Graph_Blob,
	clips:                []Clip,
	// Each of the blob's masks' weights, one for each joint of the skin, which the caller makes with mask_weights for
	// present; a tick reads none. A layer whose mask is not here, or has no weights, poses nothing.
	masks:                [][]f32,
	// Each of the blob's inverse kinematics goals with its joints in the skin, which the caller makes with ik_chains
	// for present, and the pelvis joint that foot placement moves, or -1. A tick reads neither.
	ik:                   []Ik_Chain,
	pelvis:               int,
	// Without a blob: whether the clip loops.
	loop:                 bool,
	// The root motion joint, or -1; its parent's rest matrix in the model's space, and the matrix's rotation; and
	// its own rest pose.
	root:                 int,
	root_parent:          matrix[4, 4]f32,
	root_parent_rotation: quaternion128,
	root_rest:            Joint_Pose,
}

// Motion is a state's motion, copied out of the blob, or a graph without a blob's one clip.
@(private)
Motion :: struct {
	points:      [format.MAX_ANIMATION_GRAPH_POINTS]format.Animation_Graph_Point,
	count:       int,
	kind:        format.Animation_Graph_Motion,
	parameter:   u32,
	speed:       f32,
	loop:        bool,
	enter_event: u32,
	exit_event:  u32,
}

@(private)
motion_of :: proc(g: ^Graph, state: u16) -> (m: Motion) {
	if g.blob == nil {
		m.count, m.speed, m.loop = 1, 1, g.loop
		m.parameter, m.enter_event, m.exit_event =
			format.ANIMATION_GRAPH_NONE, format.ANIMATION_GRAPH_NONE, format.ANIMATION_GRAPH_NONE
		return
	}
	s := format.animation_graph_states(g.data, g.blob)[state]
	points := format.animation_graph_points(g.data, g.blob)[s.first_point:][:s.point_count]
	copy(m.points[:], points)
	m.count = len(points)
	m.kind, m.parameter, m.speed, m.loop = s.motion, s.parameter, s.speed, bool(s.loop)
	m.enter_event, m.exit_event = s.enter_event, s.exit_event
	return
}

// layer_count is how many layers a graph has: its blob's, or without one, the base alone.
layer_count :: proc(g: ^Graph) -> int {
	return 1 if g.blob == nil else len(format.animation_graph_layers(g.data, g.blob))
}

// layer_of is a graph's layer, or without a blob, the base, of its one state.
layer_of :: proc(g: ^Graph, layer: int) -> format.Animation_Graph_Layer {
	if g.blob == nil {
		return {blend = .Override, mask = format.ANIMATION_GRAPH_NONE, weight = 1, state_count = 1}
	}
	return format.animation_graph_layers(g.data, g.blob)[layer]
}

// layer_samples is a layer's run of its instance's samples.
layer_samples :: proc(inst: ^Instance, layer: int) -> []Sample {
	l := &inst.layers[layer]
	return inst.samples[l.first_sample:][:l.sample_count]
}

@(private)
clip_duration :: proc(g: ^Graph, clip: u32) -> f32 {
	if int(clip) >= len(g.clips) || g.clips[clip].blob == nil {
		return 0
	}
	return g.clips[clip].blob.duration
}

// blend_weights is each of a motion's clips' weight: a clip alone, or for a blend, the two clips whose thresholds the
// parameter is between, by how near it is to each, and the first or the last alone beyond them.
@(private)
blend_weights :: proc(
	m: ^Motion,
	inst: ^Instance,
) -> (
	weights: [format.MAX_ANIMATION_GRAPH_POINTS]f32,
) {
	if m.kind != .Blend_1D || m.count < 2 {
		weights[0] = 1
		return
	}
	value := inst.parameters[m.parameter]
	points := m.points[:m.count]
	if value <= points[0].threshold {
		weights[0] = 1
		return
	}
	for i in 1 ..< len(points) {
		if value < points[i].threshold {
			u :=
				(value - points[i - 1].threshold) / (points[i].threshold - points[i - 1].threshold)
			weights[i - 1], weights[i] = 1 - u, u
			return
		}
	}
	weights[len(points) - 1] = 1
	return
}

// motion_duration is how long one play of a motion lasts: its clips' durations, by their weights, so a blend's clips
// stay in step, each at the same share of its own length. A motion without a length counts plays by seconds.
@(private)
motion_duration :: proc(
	g: ^Graph,
	m: ^Motion,
	weights: [format.MAX_ANIMATION_GRAPH_POINTS]f32,
) -> f32 {
	d: f32
	for i in 0 ..< m.count {
		d += weights[i] * clip_duration(g, m.points[i].clip)
	}
	return d if d > 0 else 1
}

// phase is how far into one play a motion is, from its progress: the fraction when it loops, and up to 1 when it holds.
@(private)
phase :: proc "contextless" (progress: f32, loop: bool) -> f32 {
	return progress - math.floor(progress) if loop else min(progress, 1)
}

// wrap_time keeps a clip's time inside it: wrapped when it loops, and held at either end when it does not.
wrap_time :: proc "contextless" (t, duration: f32, loop: bool) -> f32 {
	if duration <= 0 {
		return 0
	}
	if !loop {
		return clamp(t, 0, duration)
	}
	wrapped := math.mod(t, duration)
	return wrapped + duration if wrapped < 0 else wrapped
}

// init starts each layer of an instance in its entry state, at its weight, with the parameters at their defaults and no
// trigger set, and its samples posed there, so it presents before its first tick.
init :: proc(g: ^Graph, inst: ^Instance, key: u64) {
	inst^ = {
		key         = key,
		layer_count = u8(layer_count(g)),
	}
	for i in 0 ..< int(inst.layer_count) {
		r := layer_of(g, i)
		inst.layers[i] = {
			state           = u16(r.entry),
			source          = NONE,
			hash            = r.hash,
			weight          = r.weight,
			ticked_weight   = r.weight,
			previous_weight = r.weight,
		}
	}
	if g.blob != nil {
		for p, i in format.animation_graph_parameters(g.data, g.blob) {
			inst.parameters[i] = p.default if p.kind != .Trigger else 0
			inst.hashes[i] = p.hash
		}
	}
	pool: [MAX_SAMPLES]Sample
	runs: [MAX_LAYERS]Sample_Run
	count := 0
	for i in 0 ..< int(inst.layer_count) {
		runs[i] = build_samples(g, inst, i, 0, 0, pool[:], &count)
	}
	for &s in pool[:count] {
		s.previous_weight = s.weight
	}
	commit_samples(inst, &pool, runs)
}

// fits reports whether init made an instance for a graph's key. A zero instance fits none, whatever the key.
fits :: proc "contextless" (inst: ^Instance, key: u64) -> bool {
	return inst.layer_count > 0 && inst.key == key
}

// keep_parameters gives a new instance the values of an old one's parameters whose names its graph still has, and
// their triggers, and the weights of the layers whose names it still has, so a graph that changes while the game runs
// keeps what gameplay set.
keep_parameters :: proc(g: ^Graph, inst: ^Instance, old: ^Instance) {
	if g.blob == nil {
		return
	}
	for i in 1 ..< int(inst.layer_count) {
		l := &inst.layers[i]
		for j in 1 ..< int(old.layer_count) {
			o := old.layers[j]
			if o.hash == l.hash {
				l.weight, l.ticked_weight, l.previous_weight =
					o.weight, o.ticked_weight, o.previous_weight
				break
			}
		}
	}
	for p, i in format.animation_graph_parameters(g.data, g.blob) {
		for h, j in old.hashes {
			if h == p.hash && h != 0 {
				inst.parameters[i] = old.parameters[j]
				if p.kind == .Trigger && old.triggers & (1 << u32(j)) != 0 {
					inst.triggers |= 1 << u32(i)
				}
				break
			}
		}
	}
}

// advance moves an instance by a tick of dt seconds, already scaled by the Animator's speed. Each layer in turn takes
// at most one transition, from the parameters and triggers that gameplay set and its progress after the last tick, then
// moves its states and its fade, takes the weight that gameplay set, makes its samples and raises its events. The tick
// then clears the triggers, which every layer saw, and gives its root motion, the base layer's.
advance :: proc(g: ^Graph, inst: ^Instance, dt: f32, out: ^Tick_Output) {
	out^ = {}
	first := !inst.started
	inst.started = true
	pool: [MAX_SAMPLES]Sample
	runs: [MAX_LAYERS]Sample_Run
	count := 0
	for i in 0 ..< int(inst.layer_count) {
		l := &inst.layers[i]
		entered := first
		if first {
			m := motion_of(g, l.state)
			raise(out, .Enter, l.state, m.enter_event)
		}
		if g.blob != nil {
			if t, ok := pick_transition(g, inst, i); ok {
				take_transition(g, inst, i, t, out)
				entered = true
			}
		}

		current := motion_of(g, l.state)
		weights := blend_weights(&current, inst)
		previous_progress, source_previous := l.progress, l.source_progress
		l.progress += dt * current.speed / motion_duration(g, &current, weights)
		if l.source != NONE {
			source := motion_of(g, l.source)
			l.source_progress +=
				dt * source.speed / motion_duration(g, &source, blend_weights(&source, inst))
		}
		l.fade += dt
		if l.fade >= l.fade_duration {
			l.source = NONE
		}
		if i > 0 {
			l.previous_weight, l.ticked_weight = l.ticked_weight, l.weight
		}
		runs[i] = build_samples(g, inst, i, previous_progress, source_previous, pool[:], &count)
		markers(g, l, &current, weights, previous_progress, entered, out)
	}
	inst.triggers = 0
	commit_samples(inst, &pool, runs)
	root_motion(g, inst, out)
}

@(private)
raise :: proc(out: ^Tick_Output, kind: Fired_Kind, state: u16, event: u32) {
	if event == format.ANIMATION_GRAPH_NONE {
		return
	}
	if out.event_count == MAX_TICK_EVENTS {
		out.dropped += 1
		return
	}
	out.events[out.event_count] = {kind, state, event}
	out.event_count += 1
}

// pick_transition is the first of a layer's transitions whose conditions hold: its current state's own, in their
// order, then those from any of its states that go elsewhere.
@(private)
pick_transition :: proc(
	g: ^Graph,
	inst: ^Instance,
	layer: int,
) -> (
	format.Animation_Graph_Transition,
	bool,
) {
	l := &inst.layers[layer]
	r := layer_of(g, layer)
	states := format.animation_graph_states(g.data, g.blob)
	transitions := format.animation_graph_transitions(g.data, g.blob)
	conditions := format.animation_graph_conditions(g.data, g.blob)
	s := states[l.state]
	own := transitions[s.first_transition:][:s.transition_count]
	from_any := transitions[r.first_any:][:r.any_count]
	for group in ([2][]format.Animation_Graph_Transition{own, from_any}) {
		for t in group {
			if t.to == u32(l.state) {
				continue
			}
			if t.exit_time >= 0 && l.progress < t.exit_time {
				continue
			}
			holds := true
			for c in conditions[t.first_condition:][:t.condition_count] {
				if !condition_holds(c, inst) {
					holds = false
					break
				}
			}
			if holds {
				return t, true
			}
		}
	}
	return {}, false
}

@(private)
condition_holds :: proc(c: format.Animation_Graph_Condition, inst: ^Instance) -> bool {
	v := inst.parameters[c.parameter]
	switch c.op {
	case .Greater:
		return v > c.value
	case .Less:
		return v < c.value
	case .Equal:
		return v == c.value
	case .Not_Equal:
		return v != c.value
	case .True:
		return v != 0
	case .False:
		return v == 0
	case .Trigger:
		return inst.triggers & (1 << c.parameter) != 0
	}
	return false
}

// take_transition leaves a layer's current state for the transition's. Without a fade, the old state stops.
// Otherwise, it fades out as the new one fades in; and if a fade was already under way, everything that played in the
// layer freezes where it is and fades out instead.
@(private)
take_transition :: proc(
	g: ^Graph,
	inst: ^Instance,
	layer: int,
	t: format.Animation_Graph_Transition,
	out: ^Tick_Output,
) {
	l := &inst.layers[layer]
	old := motion_of(g, l.state)
	raise(out, .Exit, l.state, old.exit_event)
	fading := l.fade < l.fade_duration
	switch {
	case t.duration <= 0:
		l.source = NONE
	case fading:
		for &s in layer_samples(inst, layer) {
			if s.weight > 0 {
				s.flags += {.Frozen}
				s.base, s.step = s.weight, 0
			}
		}
		l.source = NONE
	case:
		l.source, l.source_progress = l.state, l.progress
	}
	l.state = u16(t.to)
	l.transition = t.node
	l.progress = 0
	l.fade, l.fade_duration = 0, t.duration
	m := motion_of(g, l.state)
	raise(out, .Enter, l.state, m.enter_event)
}

// build_samples makes a layer's samples for its progress, after the count in pool that the layers before it made: the
// current state's clips, by the fade; the source's, or the frozen samples, by what is left of it; and, for one more tick
// at weight 0, the samples that are gone, so presentation fades them out rather than cutting. It reads the layer's old
// samples from the instance, appends its new ones to pool, and gives their run there, which commit_samples makes the
// instance's.
@(private)
build_samples :: proc(
	g: ^Graph,
	inst: ^Instance,
	layer: int,
	previous_progress, source_previous: f32,
	pool: []Sample,
	count: ^int,
) -> Sample_Run {
	l := &inst.layers[layer]
	samples := layer_samples(inst, layer)
	f: f32 = 1
	if l.fade < l.fade_duration {
		f = l.fade / l.fade_duration
	}
	next: [3 * MAX_LAYER_SAMPLES]Sample
	n := 0
	if f < 1 {
		for s in samples {
			if .Frozen in s.flags {
				frozen := s
				frozen.weight = s.base * (1 - f)
				frozen.step = 0
				next[n] = frozen
				n += 1
			}
		}
		if l.source != NONE {
			source := motion_of(g, l.source)
			add_state(
				g,
				&source,
				l.source,
				l.source_progress,
				source_previous,
				blend_weights(&source, inst),
				1 - f,
				next[:],
				&n,
			)
		}
	}
	current := motion_of(g, l.state)
	add_state(
		g,
		&current,
		l.state,
		l.progress,
		previous_progress,
		blend_weights(&current, inst),
		f,
		next[:],
		&n,
	)

	// Each sample's weight before the tick is its old one; a sample that is new starts from 0.
	for &s in next[:n] {
		s.previous_weight = 0
		for old in samples {
			if same_sample(s, old) {
				s.previous_weight = old.weight
				break
			}
		}
	}
	for old in samples {
		if old.weight <= 0 || n == len(next) {
			continue
		}
		kept := false
		for s in next[:n] {
			if same_sample(s, old) {
				kept = true
				break
			}
		}
		if !kept {
			gone := old
			gone.previous_weight, gone.weight, gone.step = old.weight, 0, 0
			next[n] = gone
			n += 1
		}
	}
	// Past the layer's budget, the samples that weigh least, before and after the tick, go; a later one before an
	// earlier. A layer keeps MAX_LAYER_SAMPLES at most, and leaves LAYER_RESERVE for each layer above it.
	budget := min(
		MAX_LAYER_SAMPLES,
		len(pool) - count^ - LAYER_RESERVE * (int(inst.layer_count) - 1 - layer),
	)
	for n > budget {
		lightest := 0
		for i in 1 ..< n {
			if max(next[i].weight, next[i].previous_weight) <=
			   max(next[lightest].weight, next[lightest].previous_weight) {
				lightest = i
			}
		}
		copy(next[lightest:n - 1], next[lightest + 1:n])
		n -= 1
	}
	copy(pool[count^:], next[:n])
	run := Sample_Run{u8(count^), u8(n)}
	count^ += n
	return run
}

// Sample_Run is a layer's samples in a pool: where they start, and how many there are.
@(private)
Sample_Run :: struct {
	first, count: u8,
}

// commit_samples makes a pool the instance's samples and each layer's run its own, at once, so a layer's run never
// points into samples that are not its.
@(private)
commit_samples :: proc(inst: ^Instance, pool: ^[MAX_SAMPLES]Sample, runs: [MAX_LAYERS]Sample_Run) {
	inst.samples = pool^
	for &l, i in inst.layers[:inst.layer_count] {
		l.first_sample, l.sample_count = runs[i].first, runs[i].count
	}
}

@(private)
same_sample :: proc "contextless" (a, b: Sample) -> bool {
	return a.state == b.state && a.point == b.point && (.Frozen in a.flags) == (.Frozen in b.flags)
}

// add_state adds a state's clips that weigh anything, each at the state's phase of its own duration, with the step
// from its progress before the tick.
@(private)
add_state :: proc(
	g: ^Graph,
	m: ^Motion,
	state: u16,
	progress, previous: f32,
	weights: [format.MAX_ANIMATION_GRAPH_POINTS]f32,
	scale: f32,
	next: []Sample,
	count: ^int,
) {
	advanced := phase_step(progress, previous, m.loop)
	for i in 0 ..< m.count {
		w := weights[i] * scale
		if w <= 0 || count^ == len(next) {
			continue
		}
		d := clip_duration(g, m.points[i].clip)
		flags: Sample_Flags
		if m.loop {
			flags += {.Loop}
		}
		next[count^] = {
			clip   = u16(m.points[i].clip),
			state  = state,
			point  = u8(i),
			flags  = flags,
			time   = phase(progress, m.loop) * d,
			step   = advanced * d,
			weight = w,
		}
		count^ += 1
	}
}

// phase_step is how far a motion's phase moved from one progress to another: the whole distance when it loops, so
// presentation moves forward across a wrap, and up to its end when it holds.
@(private)
phase_step :: proc "contextless" (progress, previous: f32, loop: bool) -> f32 {
	return progress - previous if loop else min(progress, 1) - min(previous, 1)
}

// present writes the instance's pose between its last two ticks, by alpha from 0 to 1, into locals. Each sample is at
// its time less its step times 1 - alpha, and at its weight between its two. The base layer's samples blend over rest.
// Each layer over it then blends by its weight between its two and its mask (see docs/animation/design.md#layers):
// - an override layer's samples blend over the pose below, which each joint moves toward;
// - an additive layer's samples' differences from their references blend, and add to the pose below.
// scratch is PRESENT_SCRATCH poses of the length of locals.
present :: proc(
	g: ^Graph,
	inst: ^Instance,
	alpha: f32,
	rest: []Joint_Pose,
	scratch: []Joint_Pose,
	locals: []Joint_Pose,
) {
	n := len(locals)
	clip_pose, layer_pose, reference := scratch[:n], scratch[n:][:n], scratch[2 * n:][:n]
	blend_samples(g, layer_samples(inst, 0), alpha, rest, clip_pose, locals)
	for i in 1 ..< int(inst.layer_count) {
		l := inst.layers[i]
		weight := l.previous_weight + (l.ticked_weight - l.previous_weight) * alpha
		r := layer_of(g, i)
		mask: []f32
		if r.mask != format.ANIMATION_GRAPH_NONE {
			if int(r.mask) >= len(g.masks) || len(g.masks[r.mask]) == 0 {
				continue
			}
			mask = g.masks[r.mask]
		}
		if weight <= 0 {
			continue
		}
		switch r.blend {
		case .Override:
			if blend_samples(g, layer_samples(inst, i), alpha, locals, clip_pose, layer_pose) > 0 {
				blend_layer(locals, layer_pose, weight, mask)
			}
		case .Additive:
			if blend_differences(
				g,
				layer_samples(inst, i),
				alpha,
				rest,
				clip_pose,
				reference,
				layer_pose,
			) {
				add_layer(locals, layer_pose, weight, mask)
			}
		}
	}
}

// sample_time is a sample's time between the last two ticks, by alpha.
@(private)
sample_time :: proc(s: Sample, c: Clip, alpha: f32) -> f32 {
	return wrap_time(s.time - s.step * (1 - alpha), c.blob.duration, .Loop in s.flags)
}

// sample_weight is a sample's weight between the last two ticks, by alpha, and its clip, if it weighs anything and
// its clip is loaded.
@(private)
sample_weight :: proc(g: ^Graph, s: Sample, alpha: f32) -> (w: f32, c: Clip, ok: bool) {
	w = s.previous_weight + (s.weight - s.previous_weight) * alpha
	if w <= 0 || int(s.clip) >= len(g.clips) || g.clips[s.clip].blob == nil {
		return
	}
	return w, g.clips[s.clip], true
}

// blend_samples writes the blend of samples, each sampled over a pose, into sum, and gives their total weight. Without
// any weight, sum is the pose.
@(private)
blend_samples :: proc(
	g: ^Graph,
	samples: []Sample,
	alpha: f32,
	over, clip_pose, sum: []Joint_Pose,
) -> (
	total: f32,
) {
	for &s in sum {
		s = {}
	}
	for s in samples {
		w, c := sample_weight(g, s, alpha) or_continue
		copy(clip_pose, over)
		sample(c.data, c.blob, sample_time(s, c, alpha), clip_pose)
		accumulate(sum, clip_pose, w)
		total += w
	}
	resolve(sum, total, over)
	return
}

// blend_differences writes the blend of samples' differences from their clips' references into sum: each sampled
// over rest, less its reference's first key over rest. It is false when no sample weighs anything.
@(private)
blend_differences :: proc(
	g: ^Graph,
	samples: []Sample,
	alpha: f32,
	rest, clip_pose, reference, sum: []Joint_Pose,
) -> bool {
	for &s in sum {
		s = {}
	}
	total: f32
	for s in samples {
		w, c := sample_weight(g, s, alpha) or_continue
		r := reference_of(g, s.clip)
		if r.blob == nil {
			continue
		}
		copy(clip_pose, rest)
		sample(c.data, c.blob, sample_time(s, c, alpha), clip_pose)
		copy(reference, rest)
		sample(r.data, r.blob, 0, reference)
		difference(clip_pose, reference)
		accumulate(sum, clip_pose, w)
		total += w
	}
	if total <= 0 {
		return false
	}
	resolve_difference(sum, total)
	return true
}

// reference_of is the clip that an additive layer takes a clip's difference from: the one that the graph names, or
// without a blob, the clip itself.
@(private)
reference_of :: proc(g: ^Graph, clip: u16) -> Clip {
	reference := u32(clip)
	if g.blob != nil {
		reference = format.animation_graph_clips(g.data, g.blob)[clip].reference
	}
	return g.clips[reference] if int(reference) < len(g.clips) else {}
}

// mask_weights writes a mask's weight for each joint of a skin into weights: that of the nearest joint at or above it
// that the mask names, or 0. The joints are the skin's, parents first, with their names in skin_data.
mask_weights :: proc(
	g: ^Graph,
	mask: int,
	skin_data: []byte,
	joints: []format.Skin_Joint,
	weights: []f32,
) {
	m := format.animation_graph_masks(g.data, g.blob)[mask]
	named := format.animation_graph_mask_joints(g.data, g.blob)[m.first_joint:][:m.joint_count]
	for j, i in joints {
		weights[i] = weights[j.parent] if j.parent >= 0 else 0
		name := format.blob_string(skin_data, j.name)
		for n in named {
			if format.blob_string(g.data, n.name) == name {
				weights[i] = n.weight
				break
			}
		}
	}
}
