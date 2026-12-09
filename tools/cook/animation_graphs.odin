package cook

import "core:fmt"
import "core:hash"
import "core:math"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"

import format "cinnabar:engine/asset/format"

// Animation graphs are .animation_graph text files: parameters, the clips that the graph plays with the events at
// their times, the layers over the base state machine and the masks of joints that they blend on, the inverse
// kinematics goals, and nodes of the state machines, their states, blends and transitions (see
// docs/content/kinds/animation-graphs.md#animation-graphs). The cooker parses one and writes an Animation_Graph blob. It
// does not read the clips' or the skin's blobs, so a marker past its clip's end, and a joint that the skin does not have,
// are found when the game loads the graph.
ANIMATION_GRAPH_COOK_VERSION :: "animation graphs 3"

// ANIMATION_GRAPH_TEMPLATE is a new graph's text: a speed parameter, and one state that plays a clip whose GUID the
// author fills in.
ANIMATION_GRAPH_TEMPLATE :: `animation_graph 1
# Fill in the clip's GUID: one of a model's animation sub-assets, from its .meta file.
entry = idle

param speed float 0

clip idle = $00000000000000000000000000000000

node 1 state
	position = [0, 0]
	name = idle
	motion = idle
`

// Animation_Graph_Problem is an error in an animation graph's text, at a line from 1.
Animation_Graph_Problem :: struct {
	line:    int,
	message: string,
}

cook_animation_graphs :: proc(options: Cook_Options, pass: ^Pass) -> bool {
	return cook_text_kind(options, pass, animation_graph_text_cook(), nil, animation_graph_step)
}

animation_graph_text_cook :: proc() -> Text_Cook {
	return {.Animation_Graph, ANIMATION_GRAPH_COOK_VERSION, format.animation_graph_layout()}
}

@(private = "file")
animation_graph_step :: proc(
	a: ^Asset_Source,
	key: u64,
	_: rawptr,
	pass: ^Pass,
) -> (
	[]byte,
	bool,
) {
	contents, parse_problems := animation_graph_parse(
		string(source_of(a^)),
		context.temp_allocator,
	)
	for p in parse_problems {
		report_error(&pass.problems, a.path, p.line, 0, "%s", p.message)
	}
	if len(parse_problems) > 0 {
		return nil, false
	}
	// What it names is known whether it cooks or not, so the index has it either way.
	for c in contents.clips {
		if c.clip != {} {
			append(&a.dependencies, c.clip)
		}
	}
	contents.guid, contents.key, contents.source_path = a.meta.guid, key, a.name
	return format.animation_graph_write(contents, context.temp_allocator), true
}

@(private = "file")
Graph_Line :: struct {
	line:  int,
	key:   string,
	value: Graph_Value,
	// The text after the =, which a transition's when reads as conditions.
	text:  string,
}

@(private = "file")
Graph_Block_Kind :: enum {
	Clip,
	State,
	Blend,
	Transition,
	Layer,
	Mask,
	Ik,
}

// Graph_Block is a clip, a layer, a mask, an IK goal or a node, with the lines indented under it. A mask's lines are its
// joints, each keyed by its name, with its weight.
@(private = "file")
Graph_Block :: struct {
	kind:  Graph_Block_Kind,
	line:  int,
	id:    int,
	name:  string,
	guid:  format.Guid,
	lines: [dynamic]Graph_Line,
	// A clip's index among the graph's, or a layer's in the blob, from 1, or -1 when it is not one of them.
	index: int,
	// How many lines are indented under it, whether they read or not.
	body:  int,
	// An IK goal's kind.
	ik:    format.Animation_Graph_Ik_Kind,
}

@(private = "file")
Graph_Parse :: struct {
	found:       ^[dynamic]Animation_Graph_Problem,
	parameters:  [dynamic]format.Animation_Graph_Parameter_Contents,
	clips:       [dynamic]format.Animation_Graph_Clip_Contents,
	events:      [dynamic]format.Animation_Graph_Event_Contents,
	states:      [dynamic]format.Animation_Graph_State_Contents,
	transitions: [dynamic]format.Animation_Graph_Transition_Contents,
	// The layers over the base, and their masks.
	layers:      [dynamic]format.Animation_Graph_Layer_Contents,
	masks:       [dynamic]format.Animation_Graph_Mask_Contents,
	ik:          [dynamic]format.Animation_Graph_Ik_Contents,
	// Indices by name, and the line where each was named. A layer's index is the blob's, from 1 past the base.
	parameter:   map[string]int,
	clip:        map[string]int,
	state:       map[string]int,
	layer:       map[string]int,
	mask:        map[string]int,
	ik_goal:     map[string]int,
	blocks:      [dynamic]Graph_Block,
	// Each node's block, by its ID.
	nodes:       map[int]int,
	// Each blend_1d's parameter and points, by its block, once a state names it.
	blends:      map[int]Graph_Blend,
}

@(private = "file")
Graph_Blend :: struct {
	parameter: u32,
	points:    []format.Animation_Graph_Point,
}

@(private = "file")
problem :: proc(p: ^Graph_Parse, line: int, f: string, args: ..any) {
	append(p.found, Animation_Graph_Problem{line, fmt.aprintf(f, ..args)})
}

// animation_graph_parse parses an animation graph's text into the contents of its blob, without its GUID, key or
// path. It gives every problem that it finds, and the graph is good only without any.
animation_graph_parse :: proc(
	text: string,
	allocator := context.allocator,
) -> (
	contents: format.Animation_Graph_Contents,
	problems: []Animation_Graph_Problem,
) {
	context.allocator = allocator
	found := make([dynamic]Animation_Graph_Problem)
	p := Graph_Parse {
		found = &found,
	}
	header := false
	entry_name, entry_line := "", 0
	root_motion, pelvis := "", ""
	current := -1
	for raw, index in strings.split_lines(text) {
		line := index + 1
		trimmed := strings.trim_space(format.strip_comment(raw))
		if trimmed == "" {
			continue
		}
		indented := raw[0] == '\t' || raw[0] == ' '
		fields := strings.fields(trimmed)
		if !header {
			if !indented &&
			   len(fields) == 2 &&
			   fields[0] == "animation_graph" &&
			   fields[1] == "1" {
				header = true
				continue
			}
			problem(&p, line, "an animation graph starts with `animation_graph 1`")
			return {}, found[:]
		}
		if indented {
			if current < 0 {
				problem(
					&p,
					line,
					"an indented line belongs to a `clip`, a `mask`, a `layer`, an `ik` or a `node`",
				)
				continue
			}
			block_line(&p, &p.blocks[current], trimmed, line)
			continue
		}
		current = -1
		switch fields[0] {
		case "param":
			parameter_line(&p, fields[1:], line)
		case "clip":
			current = clip_line(&p, trimmed[len("clip"):], line)
		case "node":
			current = node_line(&p, fields[1:], line)
		case "layer":
			current = named_line(&p, .Layer, fields[1:], line)
		case "mask":
			current = named_line(&p, .Mask, fields[1:], line)
		case "ik":
			current = ik_line(&p, fields[1:], line)
		case:
			key, _, value := strings.partition(trimmed, "=")
			key, value = strings.trim_space(key), strings.trim_space(value)
			v, message := parse_graph_value(value)
			switch {
			case message != "" && (key == "entry" || key == "root_motion" || key == "pelvis"):
				problem(&p, line, "%s", message)
			case key == "entry" && v.kind == .Word:
				entry_name, entry_line = v.text, line
			case key == "root_motion" && v.kind == .Text:
				root_motion = v.text
			case key == "pelvis" && v.kind == .Text:
				pelvis = v.text
			case key == "entry":
				problem(&p, line, "entry is the name of a state")
			case key == "root_motion" || key == "pelvis":
				problem(&p, line, "%s is a joint's name in quotes", key)
			case:
				problem(
					&p,
					line,
					"expected `param`, `clip`, `layer`, `mask`, `ik`, `node`, `entry = <state>`, `root_motion = \"<joint>\"` or `pelvis = \"<joint>\"`",
				)
			}
		}
	}
	if !header {
		problem(&p, 1, "an animation graph starts with `animation_graph 1`")
		return {}, found[:]
	}
	resolve_graph(&p)
	entry := 0
	if entry_line == 0 {
		problem(&p, 1, "an animation graph has `entry = <state>`")
	} else if i, known := p.state[entry_name]; known && p.states[i].layer == 0 {
		entry = i
	} else if known {
		problem(&p, entry_line, "entry is a state of the base layer, one without a layer")
	} else {
		problem(&p, entry_line, "there is no state named %s", entry_name)
	}
	if len(p.states) == 0 {
		problem(&p, 1, "an animation graph has a state at least")
	}
	contents = {
		entry       = u32(entry),
		root_motion = root_motion,
		pelvis      = pelvis,
		parameters  = p.parameters[:],
		clips       = p.clips[:],
		events      = p.events[:],
		states      = p.states[:],
		transitions = p.transitions[:],
		layers      = p.layers[:],
		masks       = p.masks[:],
		ik          = p.ik[:],
	}
	slice.stable_sort_by(
		found[:],
		proc(a, b: Animation_Graph_Problem) -> bool {return a.line < b.line},
	)
	return contents, found[:]
}

// animation_graph_check gives the problems of an animation graph's text that the editor has not saved, as a cook of the
// file at this path would. A text without problems goes in the preview area of the cache, <config>/preview/<guid>.blob,
// which the editor's preview plays; the graph's own blob does not change. A text with problems leaves the last good one.
animation_graph_check :: proc(
	options: Cook_Options,
	guid: format.Guid,
	text, path, name: string,
) -> (
	problems: Problems,
) {
	contents, found := animation_graph_parse(text, context.temp_allocator)
	for p in found {
		report_error(&problems, path, p.line, 0, "%s", p.message)
	}
	if len(found) > 0 {
		return
	}
	dir := fmt.tprintf("%s/preview", config_dir(options))
	if err := os.make_directory_all(dir); err != nil && err != .Exist {
		report_error(&problems, dir, 0, 0, "%v", err)
		return
	}
	contents.guid, contents.source_path = guid, name
	// The key is of what the graph does, so moving a node or editing a comment, which the blob does not have, does not
	// start the preview again.
	contents.key = hash.fnv64a(format.animation_graph_write(contents, context.temp_allocator))
	buffer: [32]u8
	if !write_blob(
		fmt.tprintf("%s/%s.blob", dir, format.guid_format(guid, &buffer)),
		format.animation_graph_write(contents, context.temp_allocator),
	) {
		report_error(&problems, path, 0, 0, "cannot write its preview")
	}
	return
}

// parameter_line reads `param <name> float [<value>]`, `param <name> bool [true|false]` or `param <name> trigger`.
@(private = "file")
parameter_line :: proc(p: ^Graph_Parse, fields: []string, line: int) {
	if len(fields) < 2 || len(fields) > 3 || !is_identifier(fields[0]) {
		problem(p, line, "a parameter is `param <name> float|bool|trigger [<default>]`")
		return
	}
	name := fields[0]
	parameter := format.Animation_Graph_Parameter_Contents {
		name = name,
	}
	switch fields[1] {
	case "float":
		parameter.kind = .Float
		if len(fields) == 3 {
			value, ok := strconv.parse_f32(fields[2])
			if !ok {
				problem(p, line, "a float parameter's default is a number")
				return
			}
			parameter.default = value
		}
	case "bool":
		parameter.kind = .Bool
		if len(fields) == 3 {
			switch fields[2] {
			case "true":
				parameter.default = 1
			case "false":
			case:
				problem(p, line, "a bool parameter's default is true or false")
				return
			}
		}
	case "trigger":
		parameter.kind = .Trigger
		if len(fields) == 3 {
			problem(p, line, "a trigger has no default: it is set for one tick")
			return
		}
	case:
		problem(p, line, "a parameter is a float, a bool or a trigger")
		return
	}
	if _, taken := p.parameter[name]; taken {
		problem(p, line, "another parameter is named %s", name)
		return
	}
	for other in p.parameters {
		if format.animation_graph_hash(other.name) == format.animation_graph_hash(name) {
			problem(
				p,
				line,
				"the parameters %s and %s have the same hash: rename one",
				other.name,
				name,
			)
			return
		}
	}
	if len(p.parameters) == format.MAX_ANIMATION_GRAPH_PARAMETERS {
		problem(
			p,
			line,
			"an animation graph has at most %d parameters",
			format.MAX_ANIMATION_GRAPH_PARAMETERS,
		)
		return
	}
	p.parameter[name] = len(p.parameters)
	append(&p.parameters, parameter)
}

// clip_line reads `clip <name> = $<guid>` and starts its block, whose lines are its events.
@(private = "file")
clip_line :: proc(p: ^Graph_Parse, rest: string, line: int) -> int {
	name, _, value := strings.partition(rest, "=")
	name, value = strings.trim_space(name), strings.trim_space(value)
	v, _ := parse_graph_value(value)
	if !is_identifier(name) || v.kind != .Asset {
		problem(p, line, "a clip is `clip <name> = $<guid>`, an animation's GUID")
		return -1
	}
	append(
		&p.blocks,
		Graph_Block{kind = .Clip, line = line, name = name, guid = v.guid, index = -1},
	)
	return len(p.blocks) - 1
}

// named_line reads `layer <name>` or `mask <name>` and starts its block.
@(private = "file")
named_line :: proc(p: ^Graph_Parse, kind: Graph_Block_Kind, fields: []string, line: int) -> int {
	if len(fields) != 1 || !is_identifier(fields[0]) {
		word := "layer" if kind == .Layer else "mask"
		problem(p, line, "a %s is `%s <name>`", word, word)
		return -1
	}
	append(&p.blocks, Graph_Block{kind = kind, line = line, name = fields[0], index = -1})
	return len(p.blocks) - 1
}

// ik_line reads `ik <name> two_bone|look_at|foot` and starts its block.
@(private = "file")
ik_line :: proc(p: ^Graph_Parse, fields: []string, line: int) -> int {
	if len(fields) != 2 || !is_identifier(fields[0]) {
		problem(p, line, "an IK goal is `ik <name> two_bone|look_at|foot`")
		return -1
	}
	kind: format.Animation_Graph_Ik_Kind
	switch fields[1] {
	case "two_bone":
		kind = .Two_Bone
	case "look_at":
		kind = .Look_At
	case "foot":
		kind = .Foot
	case:
		problem(p, line, "an IK goal is two_bone, look_at or foot")
		return -1
	}
	append(
		&p.blocks,
		Graph_Block{kind = .Ik, line = line, name = fields[0], index = -1, ik = kind},
	)
	return len(p.blocks) - 1
}

// node_line reads `node <id> state|blend_1d|transition` and starts its block.
@(private = "file")
node_line :: proc(p: ^Graph_Parse, fields: []string, line: int) -> int {
	id, id_ok := strconv.parse_int(fields[0] if len(fields) > 0 else "")
	if len(fields) != 2 || !id_ok || id <= 0 {
		problem(p, line, "a node is `node <id> <kind>`, with an ID above 0")
		return -1
	}
	kind: Graph_Block_Kind
	switch fields[1] {
	case "state":
		kind = .State
	case "blend_1d":
		kind = .Blend
	case "transition":
		kind = .Transition
	case:
		problem(p, line, "a node is a state, a blend_1d or a transition")
		return -1
	}
	if _, taken := p.nodes[id]; taken {
		problem(p, line, "another node has the ID %d", id)
		return -1
	}
	p.nodes[id] = len(p.blocks)
	append(&p.blocks, Graph_Block{kind = kind, line = line, id = id, index = -1})
	return len(p.blocks) - 1
}

// block_line reads a line indented under a clip, `event <time> <name> [<argument>]...` or `reference = <clip>`, under
// a mask, `joint "<joint>" [<weight>]`, or under a layer, an IK goal or a node, `<field> = <value>`, where an indexed
// field is `<field>.<index>`.
@(private = "file")
block_line :: proc(p: ^Graph_Parse, b: ^Graph_Block, text: string, line: int) {
	b.body += 1
	switch b.kind {
	case .Clip:
		if key, equals, _ := strings.partition(text, "=");
		   equals == "" || strings.trim_space(key) != "reference" {
			event_line(p, b, text, line)
			return
		}
	case .Mask:
		joint_line(p, b, text, line)
		return
	case .State, .Blend, .Transition, .Layer, .Ik:
	}
	what := "node"
	#partial switch b.kind {
	case .Clip:
		what = "clip"
	case .Layer:
		what = "layer"
	case .Ik:
		what = "IK goal"
	}
	key, _, value := strings.partition(text, "=")
	key, value = strings.trim_space(key), strings.trim_space(value)
	base, _, index := strings.partition(key, ".")
	if _, numbered := strconv.parse_uint(index);
	   !is_identifier(base) || (index != "" && !numbered) {
		problem(p, line, "a %s's line is `<field> = <value>`", what)
		return
	}
	for l in b.lines {
		if l.key == key {
			problem(p, line, "the %s sets %s twice", what, key)
			return
		}
	}
	v: Graph_Value
	if key != "when" {
		message: string
		v, message = parse_graph_value(value)
		if message != "" {
			problem(p, line, "%s", message)
			return
		}
	}
	append(&b.lines, Graph_Line{line, key, v, value})
}

// event_line reads a clip's `event <time> <name> [<argument>]...`, whose arguments are numbers or quoted strings.
@(private = "file")
event_line :: proc(p: ^Graph_Parse, b: ^Graph_Block, text: string, line: int) {
	tokens, ok := split_tokens(text)
	if !ok || len(tokens) < 3 || tokens[0] != "event" {
		problem(
			p,
			line,
			"a clip's line is `event <time> <name> [<argument>]...` or `reference = <clip>`",
		)
		return
	}
	// The event's line is its time, which resolve_graph puts in the clip.
	append(&b.lines, Graph_Line{line = line, key = "event", text = text})
}

// joint_line reads a mask's `joint "<joint>" [<weight>]`, whose weight is from 0 to 1, and 1 without it.
@(private = "file")
joint_line :: proc(p: ^Graph_Parse, b: ^Graph_Block, text: string, line: int) {
	tokens, ok := split_tokens(text)
	if !ok || len(tokens) < 2 || len(tokens) > 3 || tokens[0] != "joint" {
		problem(p, line, "a mask's line is `joint \"<joint>\" [<weight>]`")
		return
	}
	name, message := parse_graph_value(tokens[1])
	if message != "" || name.kind != .Text || name.text == "" {
		problem(p, line, "a mask's joint is its name in quotes")
		return
	}
	weight: f32 = 1
	if len(tokens) == 3 {
		value, number := strconv.parse_f32(tokens[2])
		if !number || !(value >= 0 && value <= 1) {
			problem(p, line, "a joint's weight is a number from 0 to 1")
			return
		}
		weight = value
	}
	for l in b.lines {
		if l.key == name.text {
			problem(p, line, "the mask names %s twice", name.text)
			return
		}
	}
	append(
		&b.lines,
		Graph_Line {
			line = line,
			key = name.text,
			value = {kind = .Numbers, numbers = {0 = f64(weight)}, count = 1},
		},
	)
}

// split_tokens splits a line at its spaces, keeping a quoted string, with spaces in it, as one token.
@(private = "file")
split_tokens :: proc(text: string) -> (tokens: []string, ok: bool) {
	result := make([dynamic]string)
	start := -1
	quoted := false
	for i := 0; i < len(text); i += 1 {
		c := text[i]
		switch {
		case quoted && c == '\\':
			i += 1
		case c == '"':
			if start < 0 {
				start = i
			}
			quoted = !quoted
		case !quoted && (c == ' ' || c == '\t'):
			if start >= 0 {
				append(&result, text[start:i])
				start = -1
			}
		case start < 0:
			start = i
		}
	}
	if quoted {
		return
	}
	if start >= 0 {
		append(&result, text[start:])
	}
	return result[:], true
}

// resolve_graph turns the blocks into the graph's clips, masks, IK goals, layers, states and transitions, now that every
// name is known. It makes the states layer by layer, the base's first, so each layer's are together.
@(private = "file")
resolve_graph :: proc(p: ^Graph_Parse) {
	for &b in p.blocks {
		if b.kind != .Clip {
			continue
		}
		if _, taken := p.clip[b.name]; taken {
			problem(p, b.line, "another clip is named %s", b.name)
			continue
		}
		b.index = len(p.clips)
		p.clip[b.name] = len(p.clips)
		markers := make([dynamic]format.Animation_Graph_Marker)
		for l in b.lines {
			if l.key != "event" {
				continue
			}
			if marker, ok := resolve_event(p, l); ok {
				append(&markers, marker)
			}
		}
		slice.stable_sort_by(
			markers[:],
			proc(a, b: format.Animation_Graph_Marker) -> bool {return a.time < b.time},
		)
		append(
			&p.clips,
			format.Animation_Graph_Clip_Contents {
				name = b.name,
				clip = b.guid,
				markers = markers[:],
			},
		)
	}
	for &b in p.blocks {
		if b.kind == .Clip && b.index >= 0 {
			if reference, line := word_field(p, &b, "reference"); line != 0 {
				if i, known := p.clip[reference]; known {
					p.clips[b.index].reference = u32(i)
				} else {
					problem(p, line, "there is no clip named %s", reference)
				}
			}
		}
	}
	for &b in p.blocks {
		if b.kind == .Mask {
			resolve_mask(p, &b)
		}
	}
	for &b in p.blocks {
		if b.kind == .Ik {
			resolve_ik(p, &b)
		}
	}
	for &b in p.blocks {
		if b.kind == .Layer {
			resolve_layer(p, &b)
		}
	}
	// States first, so that transitions find them by name, each in its layer's turn.
	layers := make([]int, len(p.blocks))
	for &b, i in p.blocks {
		layers[i] = -1
		if b.kind != .State {
			continue
		}
		layer, line := word_field(p, &b, "layer")
		if line == 0 {
			layers[i] = 0
		} else if index, known := p.layer[layer]; known {
			layers[i] = index
		} else {
			problem(p, line, "there is no layer named %s", layer)
		}
	}
	for layer in 0 ..= len(p.layers) {
		for &b, i in p.blocks {
			if layers[i] == layer {
				resolve_state(p, &b, u32(layer))
			}
		}
	}
	for &b in p.blocks {
		if b.kind == .Layer {
			resolve_layer_entry(p, &b)
		}
	}
	for &b in p.blocks {
		if b.kind == .Transition {
			resolve_transition(p, &b)
		}
	}
	for &b in p.blocks {
		if b.kind == .Blend {
			for l in b.lines {
				base, _, _ := strings.partition(l.key, ".")
				if base != "parameter" && base != "input" && base != "at" && base != "position" {
					problem(
						p,
						l.line,
						"a blend_1d has a parameter, and input.<n> and at.<n> for each clip",
					)
				}
			}
		}
	}
}

@(private = "file")
resolve_event :: proc(
	p: ^Graph_Parse,
	l: Graph_Line,
) -> (
	marker: format.Animation_Graph_Marker,
	ok: bool,
) {
	tokens, _ := split_tokens(l.text)
	time, time_ok := strconv.parse_f32(tokens[1])
	if !time_ok || time < 0 {
		problem(p, l.line, "an event's time is a number of seconds from 0")
		return
	}
	if !is_identifier(tokens[2]) {
		problem(p, l.line, "an event's name is a word, such as footstep")
		return
	}
	args := tokens[3:]
	if len(args) > format.MAX_ANIMATION_GRAPH_ARGS {
		problem(p, l.line, "an event has at most %d arguments", format.MAX_ANIMATION_GRAPH_ARGS)
		return
	}
	event := format.Animation_Graph_Event_Contents {
		name = tokens[2],
	}
	for a, i in args {
		v, message := parse_graph_value(a)
		switch {
		case message == "" && v.kind == .Text:
			event.args[i] = {
				kind = .Text,
				text = v.text,
			}
		case message == "" && v.kind == .Numbers && v.count == 1 && a[0] != '[':
			event.args[i] = {
				kind   = .Number,
				number = f32(v.numbers[0]),
			}
		case:
			problem(p, l.line, "an event's argument is a number or a quoted string")
			return
		}
	}
	append(&p.events, event)
	return {time = time, event = u32(len(p.events) - 1)}, true
}

@(private = "file")
add_event :: proc(p: ^Graph_Parse, name: string) -> u32 {
	append(&p.events, format.Animation_Graph_Event_Contents{name = name})
	return u32(len(p.events) - 1)
}

@(private = "file")
find_line :: proc(b: ^Graph_Block, key: string) -> (Graph_Line, bool) {
	for l in b.lines {
		if l.key == key {
			return l, true
		}
	}
	return {}, false
}

// number_field reads a node's number at least 0, and with most, at most that, or gives the default without it.
@(private = "file")
number_field :: proc(
	p: ^Graph_Parse,
	b: ^Graph_Block,
	key: string,
	default: f32,
	most: Maybe(f64) = nil,
) -> (
	value: f32,
	set: bool,
) {
	l, found := find_line(b, key)
	if !found {
		return default, false
	}
	top, bounded := most.?
	if l.value.kind != .Numbers ||
	   l.value.count != 1 ||
	   l.value.numbers[0] < 0 ||
	   (bounded && !(l.value.numbers[0] <= top)) {
		if bounded {
			problem(p, l.line, "%s is a number from 0 to %v", key, top)
		} else {
			problem(p, l.line, "%s is a number from 0", key)
		}
		return default, false
	}
	return f32(l.value.numbers[0]), true
}

// word_field reads a node's word, such as a name, or "" without it.
@(private = "file")
word_field :: proc(p: ^Graph_Parse, b: ^Graph_Block, key: string) -> (word: string, line: int) {
	l, found := find_line(b, key)
	if !found {
		return "", 0
	}
	if l.value.kind != .Word {
		problem(p, l.line, "%s is a name, such as walk", key)
		return "", 0
	}
	return l.value.text, l.line
}

// resolve_mask reads a mask's joints, which joint_line has read.
@(private = "file")
resolve_mask :: proc(p: ^Graph_Parse, b: ^Graph_Block) {
	if _, taken := p.mask[b.name]; taken {
		problem(p, b.line, "another mask is named %s", b.name)
		return
	}
	// Without a joint, it would weigh every joint 0, and its layers would change nothing. A joint's line that does not
	// read is its own problem.
	if b.body == 0 {
		problem(p, b.line, "a mask names at least one joint: `joint \"<joint>\" [<weight>]`")
	}
	joints := make([]format.Animation_Graph_Mask_Joint_Contents, len(b.lines))
	for l, i in b.lines {
		joints[i] = {
			name   = l.key,
			weight = f32(l.value.numbers[0]),
		}
	}
	p.mask[b.name] = len(p.masks)
	append(&p.masks, format.Animation_Graph_Mask_Contents{name = b.name, joints = joints})
}

// resolve_ik reads an IK goal: a chain's root, middle and end joints and the pole that it bends toward, and a foot's
// height; or a look-at's joint, the direction that it looks along at rest, and its limit in degrees.
@(private = "file")
resolve_ik :: proc(p: ^Graph_Parse, b: ^Graph_Block) {
	chain := b.ik != .Look_At
	for l in b.lines {
		switch l.key {
		case "root", "middle", "end", "pole":
			if chain {
				continue
			}
		case "foot_height":
			if b.ik == .Foot {
				continue
			}
		case "joint", "forward", "limit":
			if !chain {
				continue
			}
		}
		switch b.ik {
		case .Two_Bone:
			problem(p, l.line, "a two_bone goal has a root, a middle, an end and a pole")
		case .Foot:
			problem(
				p,
				l.line,
				"a foot goal has a root, a middle, an end, a pole and a foot_height",
			)
		case .Look_At:
			problem(p, l.line, "a look_at goal has a joint, a forward and a limit")
		}
	}
	if _, taken := p.ik_goal[b.name]; taken {
		problem(p, b.line, "another IK goal is named %s", b.name)
		return
	}
	for other in p.ik {
		if format.animation_graph_hash(other.name) == format.animation_graph_hash(b.name) {
			problem(
				p,
				b.line,
				"the IK goals %s and %s have the same hash: rename one",
				other.name,
				b.name,
			)
			return
		}
	}
	if len(p.ik) == format.MAX_ANIMATION_GRAPH_IK {
		problem(
			p,
			b.line,
			"an animation graph has at most %d IK goals",
			format.MAX_ANIMATION_GRAPH_IK,
		)
		return
	}
	goal := format.Animation_Graph_Ik_Contents {
		name      = b.name,
		kind      = b.ik,
		direction = {0, 0, 1},
		limit     = math.PI,
	}
	keys: []string = {"root", "middle", "end"} if chain else {"joint"}
	for key, i in keys {
		l, found := find_line(b, key)
		if !found {
			problem(p, b.line, "a %s goal has `%s = \"<joint>\"`", ik_word(b.ik), key)
			continue
		}
		if l.value.kind != .Text || l.value.text == "" {
			problem(p, l.line, "%s is a joint's name in quotes", key)
			continue
		}
		if slice.contains(goal.joints[:i], l.value.text) {
			problem(p, l.line, "the goal names %s twice", l.value.text)
			continue
		}
		goal.joints[i] = l.value.text
	}
	direction := "pole" if chain else "forward"
	if l, found := find_line(b, direction); found {
		v := l.value
		if v.kind != .Numbers ||
		   v.count != 3 ||
		   (v.numbers[0] == 0 && v.numbers[1] == 0 && v.numbers[2] == 0) {
			problem(p, l.line, "%s is a direction of three numbers, such as [0, 0, 1]", direction)
		} else {
			goal.direction = {f32(v.numbers[0]), f32(v.numbers[1]), f32(v.numbers[2])}
		}
	}
	if !chain {
		degrees, _ := number_field(p, b, "limit", 180, most = 180)
		goal.limit = degrees * math.PI / 180
	}
	if b.ik == .Foot {
		goal.foot_height, _ = number_field(p, b, "foot_height", 0)
	}
	b.index = len(p.ik)
	p.ik_goal[b.name] = b.index
	append(&p.ik, goal)
}

@(private = "file")
ik_word :: proc(kind: format.Animation_Graph_Ik_Kind) -> string {
	switch kind {
	case .Two_Bone:
		return "two_bone"
	case .Look_At:
		return "look_at"
	case .Foot:
		return "foot"
	}
	return ""
}

// resolve_layer reads a layer's blend, weight and mask. Its entry is read once the states are known.
@(private = "file")
resolve_layer :: proc(p: ^Graph_Parse, b: ^Graph_Block) {
	for l in b.lines {
		switch l.key {
		case "entry", "blend", "weight", "mask":
		case:
			problem(p, l.line, "a layer has an entry, a blend, a weight and a mask")
		}
	}
	if _, taken := p.layer[b.name]; taken {
		problem(p, b.line, "another layer is named %s", b.name)
		return
	}
	for other in p.layers {
		if format.animation_graph_hash(other.name) == format.animation_graph_hash(b.name) {
			problem(
				p,
				b.line,
				"the layers %s and %s have the same hash: rename one",
				other.name,
				b.name,
			)
			return
		}
	}
	if len(p.layers) + 1 == format.MAX_ANIMATION_GRAPH_LAYERS {
		problem(
			p,
			b.line,
			"an animation graph has at most %d layers, the base among them",
			format.MAX_ANIMATION_GRAPH_LAYERS,
		)
		return
	}
	layer := format.Animation_Graph_Layer_Contents {
		name = b.name,
		mask = format.ANIMATION_GRAPH_NONE,
	}
	if blend, line := word_field(p, b, "blend"); line != 0 {
		switch blend {
		case "override":
		case "additive":
			layer.blend = .Additive
		case:
			problem(p, line, "blend is override or additive")
		}
	}
	layer.weight, _ = number_field(p, b, "weight", 1, most = 1)
	if mask, line := word_field(p, b, "mask"); line != 0 {
		if i, known := p.mask[mask]; known {
			layer.mask = u32(i)
		} else {
			problem(p, line, "there is no mask named %s", mask)
		}
	}
	append(&p.layers, layer)
	b.index = len(p.layers)
	p.layer[b.name] = b.index
}

// resolve_layer_entry reads a layer's entry, one of its own states.
@(private = "file")
resolve_layer_entry :: proc(p: ^Graph_Parse, b: ^Graph_Block) {
	if b.index < 0 {
		return
	}
	if _, found := find_line(b, "entry"); !found {
		problem(p, b.line, "a layer has `entry = <state>`")
		return
	}
	entry, line := word_field(p, b, "entry")
	if line == 0 {
		return
	}
	state, found := p.state[entry]
	switch {
	case !found:
		problem(p, line, "there is no state named %s", entry)
	case p.states[state].layer != u32(b.index):
		problem(p, line, "%s is not a state of the layer %s", entry, b.name)
	case:
		p.layers[b.index - 1].entry = u32(state)
	}
}

@(private = "file")
resolve_state :: proc(p: ^Graph_Parse, b: ^Graph_Block, layer: u32) {
	for l in b.lines {
		switch l.key {
		case "name", "motion", "speed", "loop", "enter_event", "exit_event", "layer", "position":
		case:
			problem(
				p,
				l.line,
				"a state has a name, a motion, a speed, loop, an enter_event, an exit_event and a layer",
			)
		}
	}
	name, name_line := word_field(p, b, "name")
	switch {
	case name_line == 0:
		problem(p, b.line, "a state has `name = <name>`")
		return
	case name == "any":
		problem(
			p,
			name_line,
			"any is every state, in a transition's from: name the state otherwise",
		)
		return
	}
	if _, taken := p.state[name]; taken {
		problem(p, name_line, "another state is named %s", name)
		return
	}
	for other in p.states {
		if format.animation_graph_hash(other.name) == format.animation_graph_hash(name) {
			problem(
				p,
				name_line,
				"the states %s and %s have the same hash: rename one",
				other.name,
				name,
			)
			return
		}
	}
	state := format.Animation_Graph_State_Contents {
		name        = name,
		layer       = layer,
		parameter   = format.ANIMATION_GRAPH_NONE,
		enter_event = format.ANIMATION_GRAPH_NONE,
		exit_event  = format.ANIMATION_GRAPH_NONE,
		node        = u32(b.id),
		loop        = true,
	}
	state.speed, _ = number_field(p, b, "speed", 1)
	if l, found := find_line(b, "loop"); found {
		switch {
		case l.value.kind == .Word && l.value.text == "true":
		case l.value.kind == .Word && l.value.text == "false":
			state.loop = false
		case:
			problem(p, l.line, "loop is true or false")
		}
	}
	if event, line := word_field(p, b, "enter_event"); line != 0 {
		state.enter_event = add_event(p, event)
	}
	if event, line := word_field(p, b, "exit_event"); line != 0 {
		state.exit_event = add_event(p, event)
	}
	motion, found := find_line(b, "motion")
	switch {
	case !found:
		problem(p, b.line, "a state has `motion = <clip>` or `motion = @<blend_1d>.pose`")
	case motion.value.kind == .Word:
		clip, known := p.clip[motion.value.text]
		if !known {
			problem(p, motion.line, "there is no clip named %s", motion.value.text)
		}
		state.motion = .Clip
		state.points = slice.clone([]format.Animation_Graph_Point{{clip = u32(clip)}})
	case motion.value.kind == .Link && motion.value.text == "pose":
		blend_index, known := p.nodes[motion.value.node]
		if !known || p.blocks[blend_index].kind != .Blend {
			problem(p, motion.line, "node %d is not a blend_1d", motion.value.node)
		} else {
			blend, resolved := p.blends[blend_index]
			if !resolved {
				blend = resolve_blend(p, &p.blocks[blend_index])
				p.blends[blend_index] = blend
			}
			state.motion = .Blend_1D
			state.parameter, state.points = blend.parameter, blend.points
		}
	case:
		problem(p, motion.line, "a state's motion is a clip's name or @<blend_1d>.pose")
	}
	p.state[name] = len(p.states)
	append(&p.states, state)
}

// resolve_blend reads a blend_1d's parameter and its clips, ordered by their thresholds.
@(private = "file")
resolve_blend :: proc(p: ^Graph_Parse, b: ^Graph_Block) -> (blend: Graph_Blend) {
	blend.parameter = format.ANIMATION_GRAPH_NONE
	name, name_line := word_field(p, b, "parameter")
	if name_line == 0 {
		problem(p, b.line, "a blend_1d has `parameter = <float parameter>`")
	} else if i, known := p.parameter[name]; !known || p.parameters[i].kind != .Float {
		problem(p, name_line, "a blend_1d's parameter is a float parameter")
	} else {
		blend.parameter = u32(i)
	}
	points := make([dynamic]format.Animation_Graph_Point)
	inputs := 0
	for l in b.lines {
		if strings.has_prefix(l.key, "input.") {
			inputs += 1
		}
	}
	for n in 0 ..< inputs {
		clip, clip_line := word_field(p, b, fmt.tprintf("input.%d", n))
		if clip_line == 0 {
			problem(
				p,
				b.line,
				"a blend_1d's inputs are input.0, input.1 and on, each a clip's name",
			)
			return
		}
		at, has_at := find_line(b, fmt.tprintf("at.%d", n))
		if !has_at || at.value.kind != .Numbers || at.value.count != 1 {
			problem(
				p,
				at.line if has_at else clip_line,
				"input.%d has at.%d, the parameter's value where it plays alone",
				n,
				n,
			)
			continue
		}
		i, known := p.clip[clip]
		if !known {
			problem(p, clip_line, "there is no clip named %s", clip)
			continue
		}
		append(
			&points,
			format.Animation_Graph_Point{clip = u32(i), threshold = f32(at.value.numbers[0])},
		)
	}
	for l in b.lines {
		if strings.has_prefix(l.key, "at.") {
			index := l.key[len("at."):]
			if n, _ := strconv.parse_int(index); n >= inputs {
				problem(p, l.line, "at.%s has no input.%s", index, index)
			}
		}
	}
	if inputs < 2 || inputs > format.MAX_ANIMATION_GRAPH_POINTS {
		problem(p, b.line, "a blend_1d has from 2 to %d inputs", format.MAX_ANIMATION_GRAPH_POINTS)
		return
	}
	slice.stable_sort_by(
		points[:],
		proc(a, b: format.Animation_Graph_Point) -> bool {return a.threshold < b.threshold},
	)
	for i in 1 ..< len(points) {
		if points[i].threshold == points[i - 1].threshold {
			problem(p, b.line, "two of a blend_1d's inputs are at %v", points[i].threshold)
		}
	}
	blend.points = points[:]
	return
}

@(private = "file")
resolve_transition :: proc(p: ^Graph_Parse, b: ^Graph_Block) {
	for l in b.lines {
		switch l.key {
		case "from", "to", "when", "exit_time", "duration", "position":
		case:
			problem(
				p,
				l.line,
				"a transition has a from, a to, a when, an exit_time and a duration",
			)
		}
	}
	t := format.Animation_Graph_Transition_Contents {
		node = u32(b.id),
	}
	from, from_line := word_field(p, b, "from")
	to, to_line := word_field(p, b, "to")
	if from_line == 0 || to_line == 0 {
		problem(p, b.line, "a transition has `from = <state or any>` and `to = <state>`")
		return
	}
	if from == "any" {
		t.from = format.ANIMATION_GRAPH_NONE
	} else if i, known := p.state[from]; known {
		t.from = u32(i)
	} else {
		problem(p, from_line, "there is no state named %s", from)
		return
	}
	if i, known := p.state[to]; known {
		t.to = u32(i)
	} else {
		problem(p, to_line, "there is no state named %s", to)
		return
	}
	if from == to {
		problem(p, b.line, "a transition goes to another state")
		return
	}
	if t.from != format.ANIMATION_GRAPH_NONE && p.states[t.from].layer != p.states[t.to].layer {
		problem(p, to_line, "a transition stays in its layer: %s is in another", to)
		return
	}
	exit_time, has_exit := number_field(p, b, "exit_time", -1)
	t.exit_time = exit_time
	t.duration, _ = number_field(p, b, "duration", 0)
	if has_exit && t.from == format.ANIMATION_GRAPH_NONE {
		problem(p, b.line, "a transition from any state has no exit_time")
	}
	when_line, has_when := find_line(b, "when")
	if has_when {
		conditions, ok := parse_conditions(p, when_line)
		if !ok {
			return
		}
		t.conditions = conditions
	}
	if !has_when && !has_exit {
		problem(p, b.line, "a transition has a when or an exit_time, or it would always be taken")
		return
	}
	append(&p.transitions, t)
}

// parse_conditions reads a transition's when: conditions joined by `and`, each a trigger's or a bool's name, a bool's
// name after !, or a float's name, >, <, == or !=, and a number.
@(private = "file")
parse_conditions :: proc(
	p: ^Graph_Parse,
	l: Graph_Line,
) -> (
	conditions: []format.Animation_Graph_Condition,
	ok: bool,
) {
	result := make([dynamic]format.Animation_Graph_Condition)
	terms := make([dynamic][dynamic]string)
	append(&terms, make([dynamic]string))
	for field in strings.fields(l.text) {
		if field == "and" {
			append(&terms, make([dynamic]string))
		} else {
			append(&terms[len(terms) - 1], field)
		}
	}
	for term in terms {
		if len(term) == 0 {
			problem(
				p,
				l.line,
				"when is conditions joined by `and`, such as speed > 0.1 and grounded",
			)
			return
		}
		name := term[0]
		negated := strings.has_prefix(name, "!")
		if negated {
			name = name[1:]
		}
		index, known := p.parameter[name]
		if !known {
			problem(p, l.line, "there is no parameter named %s", name)
			return
		}
		kind := p.parameters[index].kind
		c := format.Animation_Graph_Condition {
			parameter = u32(index),
		}
		switch {
		case len(term) == 1 && kind == .Trigger && !negated:
			c.op = .Trigger
		case len(term) == 1 && kind == .Bool:
			c.op = .False if negated else .True
		case len(term) == 3 && kind == .Float && !negated:
			value, number := strconv.parse_f32(term[2])
			if !number {
				problem(p, l.line, "%s %s takes a number", name, term[1])
				return
			}
			c.value = value
			switch term[1] {
			case ">":
				c.op = .Greater
			case "<":
				c.op = .Less
			case "==":
				c.op = .Equal
			case "!=":
				c.op = .Not_Equal
			case:
				problem(p, l.line, "a float is compared with >, <, == or !=")
				return
			}
		case kind == .Float:
			problem(
				p,
				l.line,
				"the float %s is compared with a number, such as %s > 0.5",
				name,
				name,
			)
			return
		case kind == .Bool:
			problem(p, l.line, "the bool %s is a condition alone, or after !", name)
			return
		case:
			problem(p, l.line, "the trigger %s is a condition alone", name)
			return
		}
		append(&result, c)
	}
	return result[:], true
}
