package cook

import "core:crypto"
import "core:fmt"
import "core:log"
import "core:math/rand"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

import cook_link "cinnabar:engine/asset/cook_link"
import format "cinnabar:engine/asset/format"

// Errors captures error logs. The test runner fails a test that logs an error, so tests that expect errors capture
// them. log rewinds the temp allocator after each call, so the messages are kept in their own arena. Release it with
// release_errors.
@(private)
Errors :: struct {
	arena:    virtual.Arena,
	messages: [dynamic]string,
	runner:   log.Logger,
}

@(private)
capture_errors :: proc(e: ^Errors) -> log.Logger {
	_ = virtual.arena_init_growing(&e.arena)
	e.messages = make([dynamic]string, virtual.arena_allocator(&e.arena))
	e.runner = context.logger
	return {
		procedure = proc(
			data: rawptr,
			level: log.Level,
			text: string,
			options: log.Options,
			location := #caller_location,
		) {
			e := (^Errors)(data)
			// testing.expect reports a failure as an error log from the test file. It must reach the test runner.
			if strings.has_suffix(location.file_path, "_test.odin") {
				e.runner.procedure(e.runner.data, level, text, options, location)
				return
			}
			append(&e.messages, strings.clone(text, virtual.arena_allocator(&e.arena)))
		},
		data = e,
		lowest_level = .Error,
	}
}

@(private)
release_errors :: proc(e: ^Errors) {
	virtual.arena_destroy(&e.arena)
}

@(private)
expect_error :: proc(t: ^testing.T, e: ^Errors, fragment: string, loc := #caller_location) {
	for m in e.messages {
		if strings.contains(m, fragment) {
			return
		}
	}
	testing.expectf(t, false, "no error contains %q: %v", fragment, e.messages, loc = loc)
}

// Tree is a content root in a temporary directory.
@(private)
Tree :: struct {
	dir: string,
}

// make_tree makes a tree of files in a new temporary directory. The runner gives every test one random seed, so the
// test's own generator gives every test the same names in the same order, and the first is often a tree that another
// test is still deleting. Windows refuses to make a directory that is being deleted, and make_directory_temp then
// fails rather than try the next name. The name comes from the system's generator instead. A tree that cannot be made
// ends the test: an empty path is the working directory, which the test would otherwise cook in and then remove.
@(private)
make_tree :: proc(t: ^testing.T, files: []struct {
		path, text: string,
	}) -> Tree {
	temp: string
	err: os.Error
	{
		context.random_generator = crypto.random_generator()
		temp, err = os.make_directory_temp("", "cook_test_*", context.temp_allocator)
	}
	if err != nil {
		testing.fail_now(t, fmt.tprintf("cannot make a temporary directory: %v", err))
	}
	dir, _ := os.get_absolute_path(temp, context.temp_allocator)
	tree := Tree{forward_slashes(dir)}
	for f in files {
		path := fmt.tprintf("%s/%s", tree.dir, f.path)
		if i := strings.last_index_byte(path, '/'); i >= 0 {
			os.make_directory_all(path[:i])
		}
		testing.expect(t, os.write_entire_file(path, transmute([]byte)f.text) == nil)
	}
	return tree
}

// remove_tree deletes a tree. core:os's remove_all asks the shell on Windows, which takes seconds while other tests
// delete theirs, and all that time the tree's name is one that make_directory_temp cannot make. The shell also moves
// the process's working directory when it deletes that one. This deletes each file and directory itself, and is done
// when it returns.
@(private)
remove_tree :: proc(tree: Tree) {
	remove_directory(tree.dir)
}

@(private = "file")
remove_directory :: proc(dir: string) {
	entries, _ := os.read_all_directory_by_path(dir, context.temp_allocator)
	for e in entries {
		if e.type == .Directory {
			remove_directory(e.fullpath)
		} else {
			os.remove(e.fullpath)
		}
	}
	os.remove(dir)
}

// The runner gives every test one random seed, so every test's generator gives the same names in the same order. A
// tree's directory must still be its own, even when the directory of that name was a tree that another test removed a
// moment ago.
@(test)
each_tree_gets_a_directory_of_its_own_whatever_the_seed :: proc(t: ^testing.T) {
	seed := rand.uint64()
	rand.reset(seed)
	first := make_tree(t, {{"content/a.luau", "return 1"}})
	remove_tree(first)
	rand.reset(seed)
	second := make_tree(t, {})
	defer remove_tree(second)
	testing.expectf(t, second.dir != first.dir, "both trees are in %s", first.dir)
}

@(private)
tree_options :: proc(tree: Tree) -> Cook_Options {
	roots := make([dynamic]Root, context.temp_allocator)
	append(&roots, Root{"game", fmt.tprintf("%s/content", tree.dir)})
	return {cache = fmt.tprintf("%s/cache", tree.dir), config = .Dev, roots = roots}
}

@(private)
tree_guid :: proc(t: ^testing.T, tree: Tree, path: string) -> format.Guid {
	data, err := os.read_entire_file(
		fmt.tprintf("%s/content/%s.meta", tree.dir, path),
		context.temp_allocator,
	)
	testing.expectf(t, err == nil, "%s has no .meta file", path)
	guid, ok := format.meta_guid(string(data))
	testing.expect(t, ok)
	return guid
}

// tree_blob reads a cooked blob into memory at the runtime's alignment.
@(private)
tree_blob :: proc(t: ^testing.T, tree: Tree, guid: format.Guid) -> []byte {
	buffer: [32]u8
	data, err := os.read_entire_file(
		fmt.tprintf("%s/cache/%s.blob", tree.dir, format.guid_format(guid, &buffer)),
		context.temp_allocator,
	)
	testing.expect(t, err == nil)
	aligned, _ := mem.alloc_bytes(len(data), format.BLOB_ALIGN, context.temp_allocator)
	copy(aligned, data)
	return aligned
}

@(test)
modules_follow_luau_naming :: proc(t: ^testing.T) {
	testing.expect_value(t, module_of("/c/a/b.luau"), "/c/a/b")
	testing.expect_value(t, module_of("/c/a/init.luau"), "/c/a")
}

@(test)
requires_resolve_like_luau :: proc(t: ^testing.T) {
	by_path := make(map[string]int, context.temp_allocator)
	by_path["/c/a/b.luau"] = 0
	by_path["/c/a/init.luau"] = 1
	by_path["/c/a/sibling.luau"] = 2
	by_path["/c/top.luau"] = 3
	by_path["/c/a/sub/init.luau"] = 4
	by_path["/c/twice.luau"] = 5
	by_path["/c/twice/init.luau"] = 6

	Case :: struct {
		requirer, path: string,
		target:         int,
	}
	cases := []Case {
		// A file's ./ is its directory.
		{"/c/a/b.luau", "./sibling", 2},
		{"/c/a/b.luau", "../top", 3},
		{"/c/a/b.luau", "./sub", 4},
		// init.luau is its directory's module, so its ./ is the directory's parent, and @self is the directory.
		{"/c/a/init.luau", "./top", 3},
		{"/c/a/init.luau", "@self/sibling", 2},
		{"/c/a/init.luau", "@SELF/b", 0},
		{"/c/a/sub/init.luau", "./b", 0},
		{"/c/top.luau", "./a", 1},
	}
	for c in cases {
		target, message := resolve_require(by_path, c.requirer, c.path)
		testing.expectf(
			t,
			message == "" && target == c.target,
			"%s requires %s: got %d %q, want %d",
			c.requirer,
			c.path,
			target,
			message,
			c.target,
		)
	}

	_, message := resolve_require(by_path, "/c/top.luau", "./missing")
	testing.expect(t, strings.contains(message, "no module at /c/missing"), message)
	_, message = resolve_require(by_path, "/c/top.luau", "./twice")
	testing.expect(t, strings.contains(message, "both"), message)
	_, message = resolve_require(by_path, "/c/top.luau", "top")
	testing.expect(t, strings.contains(message, "must start with"), message)
}

@(test)
requires_come_from_the_parser :: proc(t: ^testing.T) {
	s := Script_Source {
		path     = "test.luau",
		requires = make([dynamic]Found_Require, context.temp_allocator),
	}
	s.source = transmute([]byte)string(
		`-- require("./commented")
local a = require("./a")
local text = "require('./quoted')"
local b = require('@game/b')
local c = [[require("./long")]]
return function() return require("./inner") end`,
	)
	problems := Problems {
		log = true,
	}
	testing.expect(t, find_requires(&s, &problems))
	testing.expect_value(t, len(s.requires), 3)
	if len(s.requires) == 3 {
		testing.expect_value(t, s.requires[0], Found_Require{"./a", 2, 19, 44, 49})
		testing.expect_value(t, s.requires[1], Found_Require{"@game/b", 4, 19, 104, 113})
		testing.expect_value(t, s.requires[2], Found_Require{"./inner", 6, 34, 180, 189})
	}

	errors: Errors
	context.logger = capture_errors(&errors)
	defer release_errors(&errors)
	dynamic_require := Script_Source {
		path     = "dynamic.luau",
		source   = transmute([]byte)string("local name = './a'\nreturn require(name)"),
		requires = make([dynamic]Found_Require, context.temp_allocator),
	}
	testing.expect(t, !find_requires(&dynamic_require, &problems))
	expect_error(t, &errors, "dynamic.luau:2: require takes one string literal")
	broken := Script_Source {
		path     = "broken.luau",
		source   = transmute([]byte)string("local = 1"),
		requires = make([dynamic]Found_Require, context.temp_allocator),
	}
	testing.expect(t, !find_requires(&broken, &problems))
	expect_error(t, &errors, "broken.luau:1:")
}

// A require's start and end are the literal's bytes, with its quotes or brackets, which a move rewrites (see
// require_rewrite.odin).
@(test)
a_require_knows_where_its_literal_is :: proc(t: ^testing.T) {
	text := "local a = require \"./a\"\nlocal b = require('./b')\n\tlocal c = require([==[./c]==])\nlocal d = require(`./d`)"
	s := Script_Source {
		path     = "spans.luau",
		source   = transmute([]byte)text,
		requires = make([dynamic]Found_Require, context.temp_allocator),
	}
	problems: Problems
	testing.expect(t, find_requires(&s, &problems))
	expected := [?]string{`"./a"`, `'./b'`, `[==[./c]==]`, "`./d`"}
	testing.expect_value(t, len(s.requires), len(expected))
	for r, i in s.requires {
		if i < len(expected) {
			testing.expect_value(t, text[r.start:r.end], expected[i])
			testing.expect_value(t, r.line, i + 1)
		}
	}
	if len(s.requires) == len(expected) {
		testing.expect_value(t, s.requires[2].column, 20)
	}
}

@(test)
a_content_root_cooks_with_aliases :: proc(t: ^testing.T) {
	tree := make_tree(
		t,
		{
			{".luaurc", `{"aliases": {"Lib": "./content/lib"}}`},
			{
				"content/main.luau",
				`local util = require("./util"); local thing = require("@lib/thing"); return util.x + thing.y`,
			},
			{"content/util.luau", `return {x = 1}`},
			{"content/lib/thing/init.luau", `return {y = require("@self/part")}`},
			{"content/lib/thing/part.luau", `return 2`},
		},
	)
	defer remove_tree(tree)
	options := tree_options(tree)
	testing.expect(t, cook(options, {.Script}).ok)

	main := tree_blob(t, tree, tree_guid(t, tree, "main.luau"))
	blob, ok := format.script_view(main)
	testing.expect(t, ok)
	if !ok {
		return
	}
	testing.expect_value(t, format.blob_string(main, blob.source_path), "game/main.luau")
	util, util_found := format.script_find_require(main, blob, "./util")
	testing.expect(t, util_found && util == tree_guid(t, tree, "util.luau"))
	thing, thing_found := format.script_find_require(main, blob, "@lib/thing")
	testing.expect(t, thing_found && thing == tree_guid(t, tree, "lib/thing/init.luau"))

	// A second cook finds everything up to date and keeps the GUIDs.
	key := blob.header.key
	guid := tree_guid(t, tree, "main.luau")
	testing.expect(t, cook(options, {.Script}).ok)
	testing.expect_value(t, tree_guid(t, tree, "main.luau"), guid)
	testing.expect_value(
		t,
		cooked_script_key(fmt.tprintf("%s/cache/%s.blob", tree.dir, guid_text(guid))),
		key,
	)
}

@(private)
guid_text :: proc(guid: format.Guid) -> string {
	buffer := new([32]u8, context.temp_allocator)
	return format.guid_format(guid, buffer)
}

@(test)
a_changed_dependency_changes_the_key :: proc(t: ^testing.T) {
	a := Script_Source {
		name   = "game/a.luau",
		source = transmute([]byte)string("return 1"),
	}
	before := script_key(.Dev, a, 0)
	a.resolved = make([dynamic]Resolved_Require, context.temp_allocator)
	append(&a.resolved, Resolved_Require{entry = {"./b", {1 = 1}}})
	testing.expect(t, script_key(.Dev, a, 0) != before, "a require did not change the key")
	testing.expect(
		t,
		script_key(.Release, a, 0) != script_key(.Dev, a, 0),
		"the configuration did not change the key",
	)
	testing.expect(
		t,
		script_key(.Dev, a, 1) != script_key(.Dev, a, 0),
		"a dependency's source did not change the key",
	)
}

@(test)
require_cycles_are_errors :: proc(t: ^testing.T) {
	tree := make_tree(
		t,
		{{"content/a.luau", `return require("./b")`}, {"content/b.luau", `return require("./a")`}},
	)
	defer remove_tree(tree)
	errors: Errors
	context.logger = capture_errors(&errors)
	defer release_errors(&errors)
	testing.expect(t, !cook(tree_options(tree), {.Script}).ok)
	expect_error(t, &errors, "require cycle: game/a.luau -> game/b.luau -> game/a.luau")
}

@(test)
copied_meta_files_are_errors :: proc(t: ^testing.T) {
	meta := "guid = 00112233445566778899aabbccddeeff\n"
	tree := make_tree(
		t,
		{
			{"content/a.luau", "return 1"},
			{"content/a.luau.meta", meta},
			{"content/b.luau", "return 2"},
			{"content/b.luau.meta", meta},
		},
	)
	defer remove_tree(tree)
	errors: Errors
	context.logger = capture_errors(&errors)
	defer release_errors(&errors)
	testing.expect(t, !cook(tree_options(tree), {.Script}).ok)
	expect_error(t, &errors, "has the same GUID as")
}

@(test)
missing_modules_are_errors :: proc(t: ^testing.T) {
	tree := make_tree(t, {{"content/a.luau", "return require('./nothing')"}})
	defer remove_tree(tree)
	errors: Errors
	context.logger = capture_errors(&errors)
	defer release_errors(&errors)
	testing.expect(t, !cook(tree_options(tree), {.Script}).ok)
	expect_error(t, &errors, `a.luau:1:16: cannot require "./nothing": no module at`)
}

@(test)
behaviours_get_their_fields_in_the_blob :: proc(t: ^testing.T) {
	tree := make_tree(
	t,
	{
		{
			"content/door.luau",
			`
local defaults = require("./defaults")
local Door = Behaviour.define("Door", {
	speed = Field.number(defaults.speed),
	open = Field.boolean(true),
	label = Field.string("front"),
	offset = Field.vector(vector.create(1, 2, 3)),
	target = Field.entity(),
	turret = Field.asset("prefab"),
})
function Door:start() World.spawn() end
return Door`,
		},
		{"content/defaults.luau", "return {speed = 4}"},
		// A script that runs as a coroutine is never run by the cooker: it would not return.
		{"content/main.luau", "while true do coroutine.yield() end"},
	},
	)
	defer remove_tree(tree)
	options := tree_options(tree)
	testing.expect(t, cook(options, {.Script}).ok)

	data := tree_blob(t, tree, tree_guid(t, tree, "door.luau"))
	blob, ok := format.script_view(data)
	testing.expect(t, ok)
	if !ok {
		return
	}
	testing.expect_value(t, blob.flags, format.Script_Flags{.Behaviour})
	testing.expect_value(t, format.blob_string(data, blob.class_name), "Door")
	fields := format.script_fields(data, blob)
	testing.expect_value(t, len(fields), 6)
	if len(fields) == 6 {
		// Sorted by name: label, offset, open, speed, target, turret.
		testing.expect_value(t, format.blob_string(data, fields[0].name), "label")
		testing.expect_value(t, format.blob_string(data, fields[0].text), "front")
		testing.expect_value(t, fields[1].vector, [3]f32{1, 2, 3})
		testing.expect_value(t, fields[2].kind, format.Script_Field_Kind.Boolean)
		testing.expect_value(t, fields[2].number, 1)
		testing.expect_value(t, fields[3].number, 4)
		testing.expect_value(t, fields[4].kind, format.Script_Field_Kind.Entity)
		// An asset field keeps the kind of asset that it takes.
		testing.expect_value(t, fields[5].kind, format.Script_Field_Kind.Asset)
		testing.expect_value(t, format.blob_string(data, fields[5].text), "prefab")
	}
	main := tree_blob(t, tree, tree_guid(t, tree, "main.luau"))
	main_blob, _ := format.script_view(main)
	testing.expect_value(t, main_blob.flags, format.Script_Flags{})

	// A field default that comes from a dependency changes with it.
	testing.expect(
		t,
		os.write_entire_file(
			fmt.tprintf("%s/content/defaults.luau", tree.dir),
			transmute([]byte)string("return {speed = 9}"),
		) ==
		nil,
	)
	testing.expect(t, cook(options, {.Script}).ok)
	data = tree_blob(t, tree, tree_guid(t, tree, "door.luau"))
	blob, _ = format.script_view(data)
	fields = format.script_fields(data, blob)
	testing.expect(t, len(fields) == 6 && fields[3].number == 9)
}

@(test)
behaviours_get_their_options_in_the_blob :: proc(t: ^testing.T) {
	tree := make_tree(
		t,
		{
			{
				"content/ring.luau",
				`
local Ring = Behaviour.define("Ring", {radius = Field.number(2)}, {edit_mode = true, category = "Tools/Layout"})
return Ring`,
			},
			{"content/door.luau", `return Behaviour.define("Door")`},
		},
	)
	defer remove_tree(tree)
	options := tree_options(tree)
	pass := cook(options, {.Script})
	testing.expect(t, pass.ok)
	data := tree_blob(t, tree, tree_guid(t, tree, "ring.luau"))
	blob, ok := format.script_view(data)
	testing.expect(t, ok)
	if !ok {
		return
	}
	testing.expect_value(t, blob.flags, format.Script_Flags{.Behaviour, .Edit_Mode})
	testing.expect_value(t, format.blob_string(data, blob.category), "Tools/Layout")
	// The index has the options, from the cook and from an up to date script.
	for round in 0 ..< 2 {
		if round == 1 {
			pass = cook(options, {.Script})
			testing.expect_value(t, pass.current[.Script], 2)
		}
		for a in pass.assets {
			switch a.behaviour {
			case "Ring":
				testing.expect_value(t, a.category, "Tools/Layout")
				testing.expect(t, a.edit_mode)
			case "Door":
				testing.expect_value(t, a.category, "")
				testing.expect(t, !a.edit_mode)
			case:
				testing.expectf(t, false, "an asset with the behaviour %q", a.behaviour)
			}
		}
	}
	index: Index
	index_build(&index, pass, options.roots[:])
	defer index_destroy(&index)
	for _, a in index.assets {
		if a.behaviour == "Ring" {
			testing.expect_value(t, a.category, "Tools/Layout")
			testing.expect(t, a.edit_mode)
		}
	}
}

@(test)
a_behaviour_option_of_the_wrong_type_is_a_cook_error :: proc(t: ^testing.T) {
	tree := make_tree(
		t,
		{{"content/bad.luau", `return Behaviour.define("Bad", {}, {edit_mode = 1})`}},
	)
	defer remove_tree(tree)
	errors: Errors
	context.logger = capture_errors(&errors)
	defer release_errors(&errors)
	testing.expect(t, !cook(tree_options(tree), {.Script}).ok)
	expect_error(t, &errors, "the option edit_mode of Bad takes a boolean")
}

@(private = "file")
Expected_Handler :: struct {
	name:   string,
	line:   u32,
	params: []cook_link.Handler_Param,
}

@(private = "file")
expect_handlers :: proc(
	t: ^testing.T,
	handlers: []cook_link.Behaviour_Handler,
	expected: []Expected_Handler,
	loc := #caller_location,
) {
	testing.expect_value(t, len(handlers), len(expected), loc)
	for e, i in expected {
		if i >= len(handlers) {
			return
		}
		testing.expect_value(t, handlers[i].name, e.name, loc)
		testing.expect_value(t, handlers[i].line, e.line, loc)
		testing.expect(t, slice.equal(handlers[i].params, e.params), loc = loc)
	}
}

@(test)
a_behaviours_handlers_are_in_the_index_with_their_parameters :: proc(t: ^testing.T) {
	tree := make_tree(
		t,
		{
			{
				"content/guard.luau",
				`
local Guard = Behaviour.define("Guard", {})
local Helper = {}
function Guard:on_alarm(level: number, loud: boolean?, at: WorldPosition, by: Entity, why)
end
function Guard.on_wave(self, toward: vector, line: string)
end
function Guard:on_look_begin(target: Entity) end
function Guard:on_look_end() end
function Guard:on_scene_ready(scene: Asset, n: { number }) end
function Guard:on_enable() end
function Guard:on_destroy() end
function Guard:update(dt: number) end
function Guard.on_static(x: number) end
function Helper:on_not_a_class() end
return Guard`,
			},
		},
	)
	defer remove_tree(tree)
	options := tree_options(tree)
	// Sorted by name, without on_, the lifecycle methods, a method of another table, or a . method without self.
	expected := []Expected_Handler {
		{
			"alarm",
			4,
			{
				{"level", .Number},
				{"loud", .Bool},
				{"at", .Position},
				{"by", .Entity},
				{"why", .Untyped},
			},
		},
		{"look_begin", 8, {{"target", .Entity}}},
		{"look_end", 9, {}},
		{"scene_ready", 10, {{"scene", .Asset}, {"n", .Untyped}}},
		{"wave", 6, {{"toward", .Vector}, {"line", .String}}},
	}
	pass := cook(options, {.Script})
	testing.expect(t, pass.ok)
	for a in pass.assets {
		expect_handlers(t, a.handlers, expected)
	}
	// An up to date script reads its handlers from the source again, since the blob does not hold them.
	pass = cook(options, {.Script})
	testing.expect_value(t, pass.current[.Script], 1)
	for a in pass.assets {
		expect_handlers(t, a.handlers, expected)
	}
	index: Index
	index_build(&index, pass, options.roots[:])
	defer index_destroy(&index)
	for _, a in index.assets {
		expect_handlers(t, a.handlers, expected)
	}
}

@(test)
actions_get_their_parameters_in_the_blob :: proc(t: ^testing.T) {
	tree := make_tree(
		t,
		{
			{
				"content/bark.luau",
				`
local Bark = Action.define("bark", {
	line = Param.string("hey"),
	loud = Param.boolean(),
	at = Param.entity(),
	toward = Param.position(),
})
function Bark:tick(dt) return "succeeded" end
return Bark`,
			},
		},
	)
	defer remove_tree(tree)
	options := tree_options(tree)
	pass := cook(options, {.Script})
	testing.expect(t, pass.ok)
	data := tree_blob(t, tree, tree_guid(t, tree, "bark.luau"))
	blob, ok := format.script_view(data)
	testing.expect(t, ok)
	if !ok {
		return
	}
	// An action is not a behaviour, so the editor does not offer it as one.
	testing.expect_value(t, blob.flags, format.Script_Flags{.Action})
	testing.expect_value(t, format.blob_string(data, blob.class_name), "bark")
	// The index has the action's name and its parameters sorted by name, from the cook and from an up to date script.
	expected := []cook_link.Action_Param {
		{"at", .Entity},
		{"line", .String},
		{"loud", .Boolean},
		{"toward", .Position},
	}
	for a in pass.assets {
		testing.expect_value(t, a.behaviour, "")
		testing.expect_value(t, a.action, "bark")
		testing.expect(t, slice.equal(a.params, expected))
	}
	pass = cook(options, {.Script})
	testing.expect_value(t, pass.current[.Script], 1)
	for a in pass.assets {
		testing.expect_value(t, a.action, "bark")
		testing.expect(t, slice.equal(a.params, expected))
	}
	index: Index
	index_build(&index, pass, options.roots[:])
	defer index_destroy(&index)
	for _, a in index.assets {
		testing.expect_value(t, a.action, "bark")
		testing.expect(t, slice.equal(a.params, expected))
	}
	params := format.script_fields(data, blob)
	testing.expect_value(t, len(params), 4)
	if len(params) == 4 {
		// Sorted by name: at, line, loud, toward.
		testing.expect_value(t, params[0].kind, format.Script_Field_Kind.Entity)
		testing.expect_value(t, format.blob_string(data, params[1].text), "hey")
		testing.expect_value(t, params[2].kind, format.Script_Field_Kind.Boolean)
		testing.expect_value(t, params[3].kind, format.Script_Field_Kind.Position)
	}
}

@(test)
a_behaviour_top_level_that_calls_the_engine_is_an_error :: proc(t: ^testing.T) {
	tree := make_tree(
		t,
		{
			{
				"content/eager.luau",
				`local Eager = Behaviour.define("Eager") World.spawn() return Eager`,
			},
			{"content/stuck.luau", `local Stuck = Behaviour.define("Stuck") while true do end`},
		},
	)
	defer remove_tree(tree)
	errors: Errors
	context.logger = capture_errors(&errors)
	defer release_errors(&errors)
	testing.expect(t, !cook(tree_options(tree), {.Script}).ok)
	expect_error(
		t,
		&errors,
		"eager.luau: a behaviour or action script's top level runs when it is cooked",
	)
	expect_error(
		t,
		&errors,
		"game/eager.luau:1: World is not available when the cooker reads a behaviour's fields",
	)
	expect_error(t, &errors, "the top level ran for more than 2 seconds")
}

// The engine's definitions, with the parts that host.exe --emit-script-types generates cut down to what the tests
// use.
@(private)
TEST_DEFINITIONS ::
	#load("../../lib/engine/script/engine.d.luau", string) +
	`
declare extern type Entity with
	function is_alive(self): boolean
end
`

@(private)
typed_options :: proc(t: ^testing.T, tree: Tree, definitions := TEST_DEFINITIONS) -> Cook_Options {
	options := tree_options(tree)
	options.definitions = fmt.tprintf("%s/types.d.luau", tree.dir)
	testing.expect(
		t,
		os.write_entire_file(options.definitions, transmute([]byte)definitions) == nil,
	)
	return options
}

@(test)
native_scripts_are_flagged :: proc(t: ^testing.T) {
	tree := make_tree(
		t,
		{
			{"content/comment.luau", "--!native\nreturn 1"},
			{"content/meta.luau", "return 2"},
			{"content/meta.luau.meta", "guid = 00112233445566778899aabbccddee01\nnative = true\n"},
			{"content/plain.luau", "-- not --!native\nreturn 3"},
		},
	)
	defer remove_tree(tree)
	testing.expect(t, cook(tree_options(tree), {.Script}).ok)
	Case :: struct {
		name:   string,
		native: bool,
	}
	for c in ([]Case{{"comment.luau", true}, {"meta.luau", true}, {"plain.luau", false}}) {
		data := tree_blob(t, tree, tree_guid(t, tree, c.name))
		blob, ok := format.script_view(data)
		testing.expectf(
			t,
			ok && (.Native in blob.flags) == c.native,
			"%s: native should be %v",
			c.name,
			c.native,
		)
	}
}

@(test)
type_errors_fail_the_cook :: proc(t: ^testing.T) {
	tree := make_tree(
		t,
		{
			// A nonstrict module's exports are loosely typed, so this one is strict.
			{"content/m.luau", "--!strict\nreturn {x = 1}"},
			{
				"content/a.luau",
				"--!strict\nlocal alive: number = World.spawn():is_alive()\nreturn alive",
			},
			{
				"content/b.luau",
				"--!strict\nlocal m = require('./m')\nlocal s: string = m.x\nreturn s",
			},
			{
				"content/fine.luau",
				"--!strict\nlocal q = Quaternion.euler(vector.create(0, 90, 0)) * vector.create(0, 0, 1)\nreturn q.x",
			},
		},
	)
	defer remove_tree(tree)
	errors: Errors
	context.logger = capture_errors(&errors)
	defer release_errors(&errors)
	testing.expect(t, !cook(typed_options(t, tree), {.Script}).ok)
	expect_error(t, &errors, "a.luau:2:")
	expect_error(t, &errors, "Expected this to be 'number', but got 'boolean'")
	// Types flow through require.
	expect_error(t, &errors, "b.luau:3:")
	testing.expect_value(t, len(errors.messages), 2)
	// A script with type errors gets no blob.
	buffer: [32]u8
	testing.expect(
		t,
		!os.exists(
			fmt.tprintf(
				"%s/cache/%s.blob",
				tree.dir,
				format.guid_format(tree_guid(t, tree, "a.luau"), &buffer),
			),
		),
	)
	testing.expect(
		t,
		os.exists(
			fmt.tprintf(
				"%s/cache/%s.blob",
				tree.dir,
				format.guid_format(tree_guid(t, tree, "fine.luau"), &buffer),
			),
		),
	)
}

@(test)
luaurc_sets_the_default_mode :: proc(t: ^testing.T) {
	tree := make_tree(
		t,
		{
			{"content/.luaurc", `{"languageMode": "nocheck"}`},
			{"content/unchecked.luau", "local n: number = 'text'\nreturn n"},
			{"content/checked.luau", "--!strict\nlocal n: number = 'text'\nreturn n"},
		},
	)
	defer remove_tree(tree)
	errors: Errors
	context.logger = capture_errors(&errors)
	defer release_errors(&errors)
	testing.expect(t, !cook(typed_options(t, tree), {.Script}).ok)
	testing.expect_value(t, len(errors.messages), 1)
	expect_error(t, &errors, "checked.luau:2:")
}

@(test)
without_definitions_the_cook_does_not_type_check :: proc(t: ^testing.T) {
	tree := make_tree(t, {{"content/a.luau", "--!strict\nlocal n: number = 'text'\nreturn n"}})
	defer remove_tree(tree)
	options := tree_options(tree)
	options.definitions = fmt.tprintf("%s/missing.d.luau", tree.dir)
	testing.expect(t, cook(options, {.Script}).ok)
	// The definition file's hash is in the key, so the script is checked once the file exists.
	errors: Errors
	context.logger = capture_errors(&errors)
	defer release_errors(&errors)
	testing.expect(t, !cook(typed_options(t, tree), {.Script}).ok)
	expect_error(t, &errors, "a.luau:2:")
}

@(test)
a_broken_definition_file_fails_the_cook :: proc(t: ^testing.T) {
	tree := make_tree(t, {{"content/a.luau", "return 1"}})
	defer remove_tree(tree)
	errors: Errors
	context.logger = capture_errors(&errors)
	defer release_errors(&errors)
	testing.expect(t, !cook(typed_options(t, tree, "declare World: {"), {.Script}).ok)
	expect_error(t, &errors, "is not a valid definition file")
}

// The definition file's hash is in every script's key, so a broken one makes every script dirty, and none of them
// cooks: not only the first, which opens the type checker (#325).
@(test)
a_broken_definition_file_fails_every_dirty_script :: proc(t: ^testing.T) {
	tree := make_tree(
		t,
		{
			{"content/a.luau", "return 1"},
			{"content/b.luau", "return 2"},
			{"content/c.luau", "return 3"},
		},
	)
	defer remove_tree(tree)
	testing.expect(t, cook(typed_options(t, tree), ALL_KINDS, log_problems = false).ok)
	options := typed_options(t, tree, "declare World: {")
	pass := cook(options, ALL_KINDS, log_problems = false)
	testing.expect(t, !pass.ok)
	index: Index
	index_build(&index, pass, options.roots[:])
	defer index_destroy(&index)
	testing.expect_value(t, len(index.assets), 3)
	for _, a in index.assets {
		testing.expectf(
			t,
			a.status == .Failed && a.errors == 1,
			"%s is %v with %d errors",
			a.path,
			a.status,
			a.errors,
		)
	}
}
