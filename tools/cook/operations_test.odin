package cook

import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import win "core:sys/windows"
import "core:testing"

import cook_link "cinnabar:engine/asset/cook_link"
import format "cinnabar:engine/asset/format"

// Ops is a content tree with the daemon's index of it, which each operation updates as the daemon's pass does.
@(private = "file")
Ops :: struct {
	tree:    Tree,
	options: Cook_Options,
	index:   Index,
	pass:    Pass,
	force:   map[format.Guid]bool,
}

@(private = "file")
ops_open :: proc(t: ^testing.T, files: []struct {
		path, text: string,
	}, typed := false) -> (o: Ops) {
	o.tree = make_tree(t, files)
	o.options = typed ? typed_options(t, o.tree) : tree_options(o.tree)
	ops_pass(&o)
	return
}

@(private = "file")
ops_close :: proc(o: ^Ops) {
	index_destroy(&o.index)
	remove_tree(o.tree)
}

@(private = "file")
ops_pass :: proc(o: ^Ops) {
	o.pass = cook(o.options, ALL_KINDS, log_problems = false, force = o.force)
	o.force = nil
	index_destroy(&o.index)
	index_build(&o.index, o.pass, o.options.roots[:])
}

@(private = "file")
operate :: proc(o: ^Ops, message: cook_link.Message) -> cook_link.Operation_Result {
	force := make(map[format.Guid]bool, context.temp_allocator)
	result, is_operation := run_operation(o.options.roots[:], &o.index, message, &force)
	assert(is_operation)
	o.force = force
	ops_pass(o)
	return result
}

@(private = "file")
guid_at :: proc(o: ^Ops, path: string) -> string {
	for guid, a in o.index.assets {
		if a.path == path {
			// The index's strings go with it at the next pass.
			return strings.clone(guid, context.temp_allocator)
		}
	}
	return ""
}

@(private = "file")
exists :: proc(o: ^Ops, path: string) -> bool {
	return os.exists(fmt.tprintf("%s/content/%s", o.tree.dir, path))
}

@(test)
templates_make_assets_that_cook :: proc(t: ^testing.T) {
	o := ops_open(t, {{"content/scripts/keep.luau", "return 1"}}, typed = true)
	defer ops_close(&o)

	module := operate(
		&o,
		cook_link.Create_Asset {
			template = .Script,
			root = "game",
			folder = "scripts",
			name = "util",
		},
	)
	behaviour := operate(
		&o,
		cook_link.Create_Asset {
			template = .Behaviour,
			root = "game",
			folder = "scripts",
			name = "door bell",
		},
	)
	scene := operate(
		&o,
		cook_link.Create_Asset{template = .Scene, root = "game", folder = "", name = "hall.scene"},
	)
	for r in ([]cook_link.Operation_Result{module, behaviour, scene}) {
		testing.expectf(t, r.error == "" && len(r.guids) == 1, "%v", r)
	}
	testing.expect(t, o.pass.ok)
	testing.expect_value(t, guid_at(&o, "scripts/util.luau"), module.guids[0])
	testing.expect_value(t, o.index.assets[behaviour.guids[0]].behaviour, "Door_Bell")
	testing.expect_value(t, o.index.assets[scene.guids[0]].path, "hall.scene")
	testing.expect_value(t, o.index.assets[scene.guids[0]].kind, cook_link.Asset_Kind.Scene)
}

@(test)
a_failed_operation_changes_nothing :: proc(t: ^testing.T) {
	o := ops_open(
		t,
		{
			{"content/a.luau", "return 1"},
			{"content/b.luau", "return 2"},
			{"content/sub/b.luau", "return 3"},
		},
	)
	defer ops_close(&o)
	a, b := guid_at(&o, "a.luau"), guid_at(&o, "b.luau")

	for message in ([]cook_link.Message{cook_link.Create_Asset{template = .Script, root = "game", name = "a"}, cook_link.Create_Asset{template = .Script, root = "game", name = "con"}, cook_link.Create_Asset{template = .Script, root = "game", name = "x/y"}, cook_link.Create_Asset{template = .Script, root = "game", folder = "../outside", name = "x"}, cook_link.Create_Asset{template = .Script, root = "nowhere", name = "x"}, cook_link.Create_Folder{root = "game", path = "sub"}, cook_link.Create_Folder{root = "game", path = ".hidden"}, cook_link.Rename_Asset{guid = a, name = "b"}, cook_link.Rename_Folder{root = "game", path = "", name = "x"}, cook_link.Move_Assets{guids = {a, b}, root = "game", folder = "sub"}, cook_link.Move_Assets{guids = {a}, root = "game", folder = "missing"}, cook_link.Delete_Assets{folders = {{"game", ""}}}, cook_link.Delete_Assets{guids = {"00000000000000000000000000000000"}}, cook_link.Set_Import_Settings{assets = {{guid = a, settings = {{"native", "maybe"}}}}}, cook_link.Set_Import_Settings{assets = {{guid = a, settings = {{"colour", "red"}}}}}, cook_link.Reimport{guids = {"nope"}}}) {
		result := operate(&o, message)
		testing.expectf(t, result.error != "", "%v succeeded", message)
	}
	testing.expect(t, exists(&o, "a.luau") && exists(&o, "a.luau.meta"))
	testing.expect(t, !exists(&o, "sub/a.luau") && !exists(&o, "sub/a.luau.meta"))
	testing.expect_value(t, len(o.index.assets), 3)
	testing.expect_value(t, guid_at(&o, "a.luau"), a)
}

@(test)
moves_and_renames_keep_the_guid :: proc(t: ^testing.T) {
	o := ops_open(t, {{"content/a.luau", "return 1"}, {"content/sub/keep.luau", "return 2"}})
	defer ops_close(&o)
	a := guid_at(&o, "a.luau")

	testing.expect_value(
		t,
		operate(&o, cook_link.Move_Assets{guids = {a}, root = "game", folder = "sub"}).error,
		"",
	)
	testing.expect_value(t, guid_at(&o, "sub/a.luau"), a)
	testing.expect(t, !exists(&o, "a.luau.meta") && exists(&o, "sub/a.luau.meta"))

	testing.expect_value(t, operate(&o, cook_link.Rename_Asset{guid = a, name = "b"}).error, "")
	testing.expect_value(t, guid_at(&o, "sub/b.luau"), a)
	// Only the case changes, and the file is its own destination.
	testing.expect_value(t, operate(&o, cook_link.Rename_Asset{guid = a, name = "B"}).error, "")
	testing.expect_value(t, guid_at(&o, "sub/B.luau"), a)

	testing.expect_value(
		t,
		operate(&o, cook_link.Create_Folder{root = "game", path = "sub/deep"}).error,
		"",
	)
	testing.expect_value(
		t,
		operate(&o, cook_link.Rename_Folder{root = "game", path = "sub", name = "moved"}).error,
		"",
	)
	testing.expect_value(t, guid_at(&o, "moved/B.luau"), a)
	testing.expect(t, slice_has_folder(o.index.folders, {"game", "moved/deep"}))
	testing.expect_value(t, len(o.pass.problems.list), 0)
}

// A module, a script that requires it by a relative path, one that requires it by an alias, and a folder module that
// requires its part by @self. The alias is in a .luaurc above the root, as luau-lsp reads it.
@(private = "file")
open_modules :: proc(t: ^testing.T) -> Ops {
	return ops_open(
		t,
		{
			{".luaurc", `{"aliases": {"Lib": "./content/lib"}}`},
			{"content/lib/helper.luau", "return 2"},
			{"content/lib/util.luau", "local helper = require(\"./helper\")\nreturn {x = helper}"},
			{
				"content/door.luau",
				"-- The door.\nlocal util = require(\"./lib/util\")\nreturn util.x",
			},
			{"content/gate.luau", "local util = require('@Lib/util') -- by alias\nreturn util.x"},
			{"content/thing/init.luau", "return {part = require(\"@self/part\")}"},
			{"content/thing/part.luau", "return 3"},
		},
	)
}

@(private = "file")
read_content :: proc(o: ^Ops, path: string) -> string {
	data, _ := os.read_entire_file(
		fmt.tprintf("%s/content/%s", o.tree.dir, path),
		context.temp_allocator,
	)
	return string(data)
}

@(private = "file")
expect_cooks :: proc(t: ^testing.T, o: ^Ops, location := #caller_location) {
	testing.expect(t, o.pass.ok, loc = location)
	for p in o.pass.problems.list {
		testing.expectf(t, false, "%s", problem_text(p), loc = location)
	}
}

@(test)
moving_a_module_rewrites_its_requires :: proc(t: ^testing.T) {
	o := open_modules(t)
	defer ops_close(&o)
	expect_cooks(t, &o)
	util := guid_at(&o, "lib/util.luau")

	testing.expect_value(
		t,
		operate(&o, cook_link.Create_Folder{root = "game", path = "lib/core"}).error,
		"",
	)
	result := operate(
		&o,
		cook_link.Move_Assets {
			guids = {util},
			root = "game",
			folder = "lib/core",
			rewrite_requires = true,
		},
	)
	testing.expect_value(t, result.error, "")
	// Only the literals change, each in the form that it had: the dependents' relative path and alias, and the moved
	// module's own relative require.
	testing.expect_value(
		t,
		read_content(&o, "door.luau"),
		"-- The door.\nlocal util = require(\"./lib/core/util\")\nreturn util.x",
	)
	testing.expect_value(
		t,
		read_content(&o, "gate.luau"),
		"local util = require('@Lib/core/util') -- by alias\nreturn util.x",
	)
	testing.expect_value(
		t,
		read_content(&o, "lib/core/util.luau"),
		"local helper = require(\"../helper\")\nreturn {x = helper}",
	)
	expected := []cook_link.Rewritten_Require {
		{path = "game/door.luau", line = 2, old = "./lib/util", new = "./lib/core/util"},
		{path = "game/gate.luau", line = 1, old = "@Lib/util", new = "@Lib/core/util"},
		{path = "game/lib/core/util.luau", line = 1, old = "./helper", new = "../helper"},
	}
	testing.expect_value(t, len(result.rewritten), len(expected))
	for r, i in result.rewritten {
		if i < len(expected) {
			testing.expect_value(t, r, expected[i])
		}
	}
	testing.expect_value(t, len(result.not_rewritten), 0)
	expect_cooks(t, &o)

	// A rename is a move too.
	renamed := operate(
		&o,
		cook_link.Rename_Asset{guid = util, name = "tools", rewrite_requires = true},
	)
	testing.expect_value(t, renamed.error, "")
	testing.expect_value(t, len(renamed.rewritten), 2)
	testing.expect(
		t,
		strings.contains(read_content(&o, "door.luau"), `require("./lib/core/tools")`),
	)
	testing.expect(
		t,
		strings.contains(read_content(&o, "gate.luau"), `require('@Lib/core/tools')`),
	)
	expect_cooks(t, &o)

	// A part of a folder module keeps its @self require.
	testing.expect_value(
		t,
		operate(&o, cook_link.Create_Folder{root = "game", path = "thing/inner"}).error,
		"",
	)
	part := operate(
		&o,
		cook_link.Move_Assets {
			guids = {guid_at(&o, "thing/part.luau")},
			root = "game",
			folder = "thing/inner",
			rewrite_requires = true,
		},
	)
	testing.expect_value(t, part.error, "")
	testing.expect_value(
		t,
		read_content(&o, "thing/init.luau"),
		"return {part = require(\"@self/inner/part\")}",
	)
	expect_cooks(t, &o)
}

@(test)
renaming_a_folder_rewrites_requires :: proc(t: ^testing.T) {
	o := open_modules(t)
	defer ops_close(&o)

	result := operate(
		&o,
		cook_link.Rename_Folder {
			root = "game",
			path = "lib",
			name = "shared",
			rewrite_requires = true,
		},
	)
	testing.expect_value(t, result.error, "")
	testing.expect(t, strings.contains(read_content(&o, "door.luau"), `require("./shared/util")`))
	// The alias names the old folder, so the require becomes relative.
	testing.expect(t, strings.contains(read_content(&o, "gate.luau"), `require('./shared/util')`))
	// The module and its helper moved together, so its require stays.
	testing.expect(
		t,
		strings.contains(read_content(&o, "shared/util.luau"), `require("./helper")`),
	)
	testing.expect_value(t, len(result.rewritten), 2)
	expect_cooks(t, &o)
}

@(test)
a_move_without_rewrite_requires_leaves_them :: proc(t: ^testing.T) {
	o := open_modules(t)
	defer ops_close(&o)
	before := read_content(&o, "door.luau")

	operate(&o, cook_link.Create_Folder{root = "game", path = "lib/core"})
	result := operate(
		&o,
		cook_link.Move_Assets {
			guids = {guid_at(&o, "lib/util.luau")},
			root = "game",
			folder = "lib/core",
		},
	)
	testing.expect_value(t, result.error, "")
	testing.expect_value(t, len(result.rewritten), 0)
	testing.expect_value(t, read_content(&o, "door.luau"), before)
	// The next pass reports the broken requires.
	testing.expect(t, !o.pass.ok)
}

@(test)
a_failed_rewrite_moves_back :: proc(t: ^testing.T) {
	o := open_modules(t)
	defer ops_close(&o)
	util := guid_at(&o, "lib/util.luau")
	door_before, gate_before := read_content(&o, "door.luau"), read_content(&o, "gate.luau")
	operate(&o, cook_link.Create_Folder{root = "game", path = "lib/core"})

	// A read-only file cannot be replaced, so the write of gate.luau fails after door.luau's.
	gate := fmt.tprintf("%s/content/gate.luau", o.tree.dir)
	wide := win.utf8_to_wstring(gate, context.temp_allocator)
	testing.expect(t, bool(win.SetFileAttributesW(wide, win.FILE_ATTRIBUTE_READONLY)))
	defer win.SetFileAttributesW(wide, win.FILE_ATTRIBUTE_NORMAL)

	result: cook_link.Operation_Result
	{
		context.logger = log.nil_logger()
		result = operate(
			&o,
			cook_link.Move_Assets {
				guids = {util},
				root = "game",
				folder = "lib/core",
				rewrite_requires = true,
			},
		)
	}
	testing.expect(t, strings.contains(result.error, "gate.luau"))
	testing.expect_value(t, guid_at(&o, "lib/util.luau"), util)
	testing.expect(t, !exists(&o, "lib/core/util.luau") && exists(&o, "lib/util.luau.meta"))
	testing.expect_value(t, read_content(&o, "door.luau"), door_before)
	testing.expect_value(t, read_content(&o, "gate.luau"), gate_before)
	testing.expect_value(
		t,
		read_content(&o, "lib/util.luau"),
		"local helper = require(\"./helper\")\nreturn {x = helper}",
	)
	expect_cooks(t, &o)
}

@(test)
new_require_paths_keep_their_form :: proc(t: ^testing.T) {
	Case :: struct {
		old, requirer, target, expected: string,
	}
	for c in ([]Case {
			{"./util", "/c/door.luau", "/c/lib/util.luau", "./lib/util"},
			{"../util", "/c/a/door.luau", "/c/a/b/util.luau", "./b/util"},
			{"./util", "/c/a/b/door.luau", "/c/util.luau", "../../util"},
			// A folder module is named by its folder.
			{"./thing", "/c/door.luau", "/c/x/thing/init.luau", "./x/thing"},
			// init.luau's parent is its folder's parent.
			{"./util", "/c/a/init.luau", "/c/a/util.luau", "./a/util"},
			{"@self/part", "/c/a/init.luau", "/c/a/b/part.luau", "@self/b/part"},
			// The part left the module, so the require becomes relative.
			{"@SELF/part", "/c/a/init.luau", "/c/part.luau", "./part"},
			// The module is the requirer's own folder.
			{"./a", "/c/a/b.luau", "/c/a/init.luau", "../a"},
		}) {
		testing.expectf(
			t,
			new_require_path(c.old, c.requirer, c.target) == c.expected,
			"%v gave %q",
			c,
			new_require_path(c.old, c.requirer, c.target),
		)
	}
	literal :: proc(old, text: string) -> string {
		s, _ := literal_with(old, text)
		return s
	}
	testing.expect_value(t, literal(`"./a"`, "./b"), `"./b"`)
	testing.expect_value(t, literal(`'./a'`, "./it's"), `'./it\'s'`)
	testing.expect_value(t, literal(`[==[./a]==]`, "./b"), `[==[./b]==]`)
	_, ok := literal_with(`[[./a]]`, "./]]")
	testing.expect(t, !ok)
}

@(private = "file")
slice_has_folder :: proc(folders: []cook_link.Folder, f: cook_link.Folder) -> bool {
	for g in folders {
		if g == f {
			return true
		}
	}
	return false
}

@(test)
a_duplicate_has_a_new_guid_and_the_settings :: proc(t: ^testing.T) {
	o := ops_open(
		t,
		{
			{"content/a.luau", "return 1"},
			{"content/a.luau.meta", "guid = 00112233445566778899aabbccddee01\nnative = true\n"},
		},
	)
	defer ops_close(&o)
	a := guid_at(&o, "a.luau")

	first := operate(&o, cook_link.Duplicate_Assets{guids = {a}})
	second := operate(&o, cook_link.Duplicate_Assets{guids = {a}})
	testing.expect(t, first.error == "" && second.error == "")
	testing.expect_value(t, guid_at(&o, "a_copy.luau"), first.guids[0])
	testing.expect_value(t, guid_at(&o, "a_copy_2.luau"), second.guids[0])
	testing.expect(t, first.guids[0] != a)
	copy := o.index.assets[first.guids[0]]
	testing.expect(
		t,
		len(copy.settings) == 1 && copy.settings[0] == cook_link.Setting{"native", "true"},
	)
	testing.expect(t, o.pass.ok)
}

@(test)
import_settings_are_checked_and_cook_again :: proc(t: ^testing.T) {
	meta := "# a comment that stays\nguid = 00112233445566778899aabbccddee01\nold = 1\n"
	o := ops_open(t, {{"content/a.luau", "return 1"}, {"content/a.luau.meta", meta}})
	defer ops_close(&o)
	a := guid_at(&o, "a.luau")

	// A setting that the importer does not know stays as the file has it.
	result := operate(
		&o,
		cook_link.Set_Import_Settings {
			assets = {{guid = a, settings = {{"old", "1"}, {"native", "true"}}}},
		},
	)
	testing.expect_value(t, result.error, "")
	testing.expect_value(t, o.pass.cooked[.Script], 1)
	text, _ := os.read_entire_file(
		fmt.tprintf("%s/content/a.luau.meta", o.tree.dir),
		context.temp_allocator,
	)
	testing.expect_value(
		t,
		string(text),
		"# a comment that stays\nguid = 00112233445566778899aabbccddee01\nold = 1\nnative = true\n",
	)

	testing.expect_value(
		t,
		operate(&o, cook_link.Set_Import_Settings{assets = {{guid = a}}}).error,
		"",
	)
	testing.expect_value(t, len(o.index.assets[a].settings), 0)
}

@(test)
set_import_settings_is_all_or_nothing :: proc(t: ^testing.T) {
	o := ops_open(t, {{"content/a.luau", "return 1"}, {"content/b.luau", "return 2"}})
	defer ops_close(&o)
	a, b := guid_at(&o, "a.luau"), guid_at(&o, "b.luau")
	meta_a := fmt.tprintf("%s/content/a.luau.meta", o.tree.dir)
	before, _ := os.read_entire_file(meta_a, context.temp_allocator)

	// A bad setting on the second asset leaves the first's .meta file as it was.
	result := operate(
		&o,
		cook_link.Set_Import_Settings {
			assets = {
				{guid = a, settings = {{"native", "true"}}},
				{guid = b, settings = {{"native", "maybe"}}},
			},
		},
	)
	testing.expect(t, result.error != "")
	after, _ := os.read_entire_file(meta_a, context.temp_allocator)
	testing.expect_value(t, string(after), string(before))
	testing.expect_value(t, o.pass.cooked[.Script], 0)

	// With both good, both change, and one pass cooks them.
	result = operate(
		&o,
		cook_link.Set_Import_Settings {
			assets = {
				{guid = a, settings = {{"native", "true"}}},
				{guid = b, settings = {{"native", "true"}}},
			},
		},
	)
	testing.expect_value(t, result.error, "")
	testing.expect_value(t, o.pass.cooked[.Script], 2)
	testing.expect_value(t, len(o.index.assets[a].settings), 1)
	testing.expect_value(t, len(o.index.assets[b].settings), 1)
}

@(test)
a_failed_write_restores_the_meta_files :: proc(t: ^testing.T) {
	o := ops_open(t, {{"content/a.luau", "return 1"}, {"content/b.luau", "return 2"}})
	defer ops_close(&o)
	a, b := guid_at(&o, "a.luau"), guid_at(&o, "b.luau")
	meta_a := fmt.tprintf("%s/content/a.luau.meta", o.tree.dir)
	meta_b := fmt.tprintf("%s/content/b.luau.meta", o.tree.dir)
	before_a, _ := os.read_entire_file(meta_a, context.temp_allocator)
	before_b, _ := os.read_entire_file(meta_b, context.temp_allocator)

	// A read-only file cannot be replaced, so the second write fails once the first has happened.
	wide_b := win.utf8_to_wstring(meta_b, context.temp_allocator)
	testing.expect(t, bool(win.SetFileAttributesW(wide_b, win.FILE_ATTRIBUTE_READONLY)))
	defer win.SetFileAttributesW(wide_b, win.FILE_ATTRIBUTE_NORMAL)

	// The failed write logs its error, which is what the test makes happen. Only that goes quiet: a test's expects report
	// through the logger too.
	result: cook_link.Operation_Result
	{
		context.logger = log.nil_logger()
		result = operate(
			&o,
			cook_link.Set_Import_Settings {
				assets = {
					{guid = a, settings = {{"native", "true"}}},
					{guid = b, settings = {{"native", "true"}}},
				},
			},
		)
	}
	testing.expect(t, strings.contains(result.error, "b.luau.meta"))
	after_a, _ := os.read_entire_file(meta_a, context.temp_allocator)
	after_b, _ := os.read_entire_file(meta_b, context.temp_allocator)
	testing.expect_value(t, string(after_a), string(before_a))
	testing.expect_value(t, string(after_b), string(before_b))
}

@(test)
a_reimport_cooks_an_up_to_date_asset :: proc(t: ^testing.T) {
	o := ops_open(t, {{"content/a.luau", "return 1"}, {"content/b.scene", "scene 1\n"}})
	defer ops_close(&o)
	ops_pass(&o)
	testing.expect_value(t, o.pass.cooked[.Script] + o.pass.cooked[.Scene], 0)

	result := operate(
		&o,
		cook_link.Reimport{guids = {guid_at(&o, "a.luau"), guid_at(&o, "b.scene")}},
	)
	testing.expect_value(t, result.error, "")
	testing.expect_value(t, o.pass.cooked[.Script], 1)
	testing.expect_value(t, o.pass.cooked[.Scene], 1)
}

@(test)
a_meta_file_without_its_asset_is_a_warning :: proc(t: ^testing.T) {
	o := ops_open(t, {{"content/moved.luau.meta", "guid = 00112233445566778899aabbccddee01\n"}})
	defer ops_close(&o)
	testing.expect(t, o.pass.ok)
	problems := o.index.problems[""]
	testing.expect(
		t,
		len(problems) == 1 &&
		!problems[0].error &&
		strings.has_suffix(problems[0].file, "moved.luau.meta"),
	)
}

@(test)
names_follow_windows_and_luau :: proc(t: ^testing.T) {
	for name in ([]string{"door", "door bell", "a.b", "com10"}) {
		testing.expectf(t, valid_name(name), "%q is a name", name)
	}
	for name in ([]string{"", ".hidden", "trailing.", " lead", "a/b", "a:b", "CON", "nul.txt", "com1", "LPT9"}) {
		testing.expectf(t, !valid_name(name), "%q is not a name", name)
	}
	testing.expect_value(t, class_name("door bell"), "Door_Bell")
	testing.expect_value(t, class_name("player_controller"), "Player_Controller")
	testing.expect_value(t, class_name("2d-camera"), "B2d_Camera")
	testing.expect_value(t, class_name("..."), "Behaviour")
}

@(test)
the_blackboard_and_decision_templates_make_assets_that_cook_once_a_blackboard_is_named :: proc(
	t: ^testing.T,
) {
	o := ops_open(t, {{"content/keep.luau", "return 1"}})
	defer ops_close(&o)

	board := operate(
		&o,
		cook_link.Create_Asset{template = .Blackboard, root = "game", name = "guard"},
	)
	testing.expectf(t, board.error == "" && len(board.guids) == 1, "%v", board)
	testing.expect(t, o.pass.ok)
	testing.expect_value(t, o.index.assets[board.guids[0]].kind, cook_link.Asset_Kind.Blackboard)
	testing.expect_value(t, o.index.assets[board.guids[0]].status, cook_link.Asset_Status.Current)

	templates := [?]cook_link.Asset_Template {
		.Decision_Behavior_Tree,
		.Decision_Utility,
		.Decision_Goap,
		.Decision_Htn,
	}
	techniques := [?]string{"behavior_tree", "utility", "goap", "htn"}
	for template, i in templates {
		result := operate(
			&o,
			cook_link.Create_Asset{template = template, root = "game", name = techniques[i]},
		)
		testing.expectf(t, result.error == "" && len(result.guids) == 1, "%v", result)
		if len(result.guids) != 1 {
			continue
		}
		decision := o.index.assets[result.guids[0]]
		testing.expect_value(t, decision.kind, cook_link.Asset_Kind.Decision)
		testing.expect_value(t, decision.path, fmt.tprintf("%s.decision", techniques[i]))
		// It is a problem until the author names a blackboard. The planners' planning keys are unknown without one too.
		testing.expect_value(t, decision.status, cook_link.Asset_Status.Failed)
		problems := o.index.problems[decision.guid]
		testing.expectf(
			t,
			len(problems) > 0 &&
			problems[0].line == 1 &&
			strings.contains(problems[0].text, "names its blackboard"),
			"%v",
			problems,
		)
	}
}

@(test)
the_cutscene_template_makes_an_asset_that_cooks :: proc(t: ^testing.T) {
	o := ops_open(t, {{"content/keep.luau", "return 1"}})
	defer ops_close(&o)
	result := operate(
		&o,
		cook_link.Create_Asset{template = .Cutscene, root = "game", name = "intro"},
	)
	testing.expectf(t, result.error == "" && len(result.guids) == 1, "%v", result)
	if len(result.guids) != 1 {
		return
	}
	testing.expect(t, o.pass.ok)
	cutscene := o.index.assets[result.guids[0]]
	testing.expect_value(t, cutscene.kind, cook_link.Asset_Kind.Cutscene)
	testing.expect_value(t, cutscene.path, "intro.cutscene")
	testing.expect_value(t, cutscene.status, cook_link.Asset_Status.Current)
}

@(test)
the_decision_templates_are_good_once_they_name_a_blackboard :: proc(t: ^testing.T) {
	board, board_problems := blackboard_parse("blackboard 1\nbool done\n", context.temp_allocator)
	testing.expect_value(t, len(board_problems), 0)
	texts := [?]string{BEHAVIOR_TREE_TEMPLATE, UTILITY_TEMPLATE, GOAP_TEMPLATE, HTN_TEMPLATE}
	for text in texts {
		named := fmt.tprintf("%sblackboard = $0123456789abcdef0123456789abcdef\n", text)
		_, problems := decision_parse(named, board.keys, TECHNIQUE_READERS, context.temp_allocator)
		testing.expectf(t, len(problems) == 0, "%s: %v", text, problems)
	}
}

// New Fume sends the frames that it found from the files that the author picked, and the fume cooks from them.
@(test)
the_fume_template_names_its_frames :: proc(t: ^testing.T) {
	when OPENVDB_VERSION == "" {
		return
	}
	o := ops_open(
		t,
		{
			{
				"content/fumes/tiny/tiny_0001.vdb",
				#load("testdata/fumes/tiny/tiny_0001.vdb", string),
			},
			{
				"content/fumes/tiny/tiny_0002.vdb",
				#load("testdata/fumes/tiny/tiny_0002.vdb", string),
			},
		},
	)
	defer ops_close(&o)
	result := operate(
		&o,
		cook_link.Create_Asset {
			template = .Fume,
			root = "game",
			folder = "fumes",
			name = "tiny",
			frames = "tiny/tiny_####.vdb 1 2",
		},
	)
	testing.expectf(t, result.error == "" && len(result.guids) == 1, "%v", result)
	if len(result.guids) != 1 {
		return
	}
	fume := o.index.assets[result.guids[0]]
	testing.expect_value(t, fume.kind, cook_link.Asset_Kind.Fume)
	testing.expect_value(t, fume.path, "fumes/tiny.fume")
	testing.expect_value(t, fume.status, cook_link.Asset_Status.Current)
}
