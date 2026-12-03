package asset

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

import "cinnabar:core"
import format "cinnabar:engine/asset/format"

@(private)
Fixture :: struct {
	platform: core.Platform_API,
	frame:    virtual.Arena,
	dir:      string,
	assets:   Assets,
	errors:   [dynamic]string,
	runner:   log.Logger,
}

@(private)
setup :: proc(t: ^testing.T) -> ^Fixture {
	f := new(Fixture)
	testing.expect(t, virtual.arena_init_growing(&f.frame) == nil)
	f.platform = {
		frame_allocator = virtual.arena_allocator(&f.frame),
		asset_allocator = runtime.heap_allocator(),
		file_read       = core.file_read,
		file_read_range = core.file_read_range,
		file_modified   = core.file_modified,
	}
	temp, err := os.make_directory_temp("", "asset_test_*", context.allocator)
	testing.expect(t, err == nil)
	f.dir = temp
	f.errors = make([dynamic]string)
	init(&f.assets, &f.platform, loose_cache(f.dir))
	return f
}

@(private)
teardown :: proc(f: ^Fixture) {
	destroy(&f.assets)
	os.remove_all(f.dir)
	delete(f.dir)
	for e in f.errors {
		delete(e)
	}
	delete(f.errors)
	virtual.arena_destroy(&f.frame)
	free(f)
}

// capture_errors records errors in the fixture instead of failing the test.
@(private)
capture_errors :: proc(f: ^Fixture) -> log.Logger {
	f.runner = context.logger
	return {
		procedure = proc(
			data: rawptr,
			level: log.Level,
			text: string,
			options: log.Options,
			location := #caller_location,
		) {
			f := (^Fixture)(data)
			// testing.expect reports a failure as an error log from the test file. It must reach the test runner.
			if strings.has_suffix(location.file_path, "_test.odin") {
				f.runner.procedure(f.runner.data, level, text, options, location)
				return
			}
			append(&f.errors, strings.clone(text))
		},
		data = f,
		lowest_level = .Error,
	}
}

@(private)
test_guid :: proc(n: u8) -> format.Guid {
	return {0 = n, 15 = 0xaa}
}

// write_blob cooks a script blob into the loose cache, for the given GUID and key. modified sets its modification
// time, so a rewrite within the clock's resolution still looks new.
@(private)
write_blob :: proc(
	t: ^testing.T,
	f: ^Fixture,
	guid: format.Guid,
	key: u64,
	modified: time.Time,
	blob_guid := format.Guid{},
) {
	blob := format.script_write(
		{
			guid = blob_guid == {} ? guid : blob_guid,
			key = key,
			bytecode = {1},
			source_path = "x.luau",
		},
		context.temp_allocator,
	)
	buffer: [32]u8
	path := fmt.tprintf("%s/%s.blob", f.dir, format.guid_format(guid, &buffer))
	testing.expect(t, os.write_entire_file(path, blob) == nil)
	testing.expect(t, os.change_times(path, modified, modified) == nil)
}

// write_generation writes the cache's generation file, as a cook does after its blobs. modified sets its modification
// time, as in write_blob.
@(private)
write_generation :: proc(t: ^testing.T, f: ^Fixture, modified: time.Time) {
	path := fmt.tprintf("%s/%s", f.dir, format.GENERATION_FILE)
	testing.expect(t, os.write_entire_file(path, transmute([]byte)string("1")) == nil)
	testing.expect(t, os.change_times(path, modified, modified) == nil)
}

@(private)
blob_key :: proc(f: ^Fixture, h: Handle) -> u64 {
	data, ok := data(&f.assets, h)
	if !ok {
		return 0
	}
	header, _ := format.blob_header(data)
	return header.key
}

@(test)
loading_twice_gives_the_same_handle :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	write_blob(t, f, test_guid(1), 7, time.now())
	a, ok := load(&f.assets, test_guid(1))
	testing.expect(t, ok)
	b, _ := load(&f.assets, test_guid(1))
	testing.expect_value(t, a, b)
	testing.expect_value(t, blob_key(f, a), 7)
	testing.expect_value(t, guid(&f.assets, a), test_guid(1))
}

// A paged mesh's blob is its head and then the pages that stream, and a fume's is its head and then the frames that
// stream. Only the head is loaded.
@(test)
a_paged_mesh_and_a_fume_load_only_their_heads :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	stream := make([]byte, 4096, context.temp_allocator)
	root := make([]byte, 48, context.temp_allocator)
	blob := format.mesh_write(
		{
			guid = test_guid(4),
			key = 11,
			flags = {.Paged},
			vertex_count = 3,
			index_count = 3,
			meshlet_count = 2,
			submeshes = {{name = "s", meshlet_count = 2}},
			pages = {
				{
					record = {size = 64, meshlet_count = 1, level0_meshlets = 1, vertex_count = 3},
					compressed = stream,
					dependencies = {1},
				},
				{
					record = {size = 64, first_meshlet = 1, meshlet_count = 1, flags = {.Root}},
					compressed = root,
				},
			},
		},
		context.temp_allocator,
	)
	whole, whole_ok := format.mesh_view(blob)
	testing.expect(t, whole_ok, "the test's blob is a paged mesh")
	if !whole_ok {
		return
	}
	testing.expect(t, int(whole.head_size) + len(stream) <= len(blob))
	buffer: [32]u8
	path := fmt.tprintf("%s/%s.blob", f.dir, format.guid_format(test_guid(4), &buffer))
	testing.expect(t, os.write_entire_file(path, blob) == nil)

	h, ok := load(&f.assets, test_guid(4))
	testing.expect(t, ok)
	head, _ := data(&f.assets, h)
	testing.expect_value(t, len(head), int(whole.head_size))
	view, view_ok := format.mesh_view(head)
	testing.expect(t, view_ok, "the head alone is a mesh blob")
	if view_ok {
		pages := format.mesh_pages(head, view)
		testing.expect_value(t, len(pages), 2)
		// The root is in the head, and the other page is past what was loaded.
		testing.expect(t, int(pages[1].offset + pages[1].compressed_size) <= len(head))
		testing.expect(t, int(pages[0].offset) >= len(head))
	}
	testing.expect_value(t, modified(&f.assets, h), f.platform.file_modified(path))
	testing.expect_value(t, modified(&f.assets, {}), 0)

	layout := format.fume_frame_layout({1, 1, 1}, 1, false)
	frame := format.Fume_Frame {
		brick_count = 1,
		extent      = {1, 1, 1},
		size        = u32(layout.size),
		groups      = u32(layout.groups),
		bricks      = u32(layout.bricks),
		ranges      = u32(layout.ranges),
		occlusion   = u32(layout.occlusion),
	}
	fume := format.fume_write(
		{
			guid = test_guid(5),
			frame_count = 1,
			mip_count = 1,
			rate = 30,
			voxel = 0.1,
			frames = {{frame, make([]byte, 4096, context.temp_allocator)}},
		},
		context.temp_allocator,
	)
	fume_path := fmt.tprintf("%s/%s.blob", f.dir, format.guid_format(test_guid(5), &buffer))
	testing.expect(t, os.write_entire_file(fume_path, fume) == nil)
	fume_handle, fume_ok := load(&f.assets, test_guid(5))
	testing.expect(t, fume_ok)
	fume_head, _ := data(&f.assets, fume_handle)
	fume_blob, fume_view_ok := format.fume_view(fume_head)
	testing.expect(t, fume_view_ok, "the head alone is a fume blob")
	if fume_view_ok {
		testing.expect_value(t, len(fume_head), int(fume_blob.head_size))
		testing.expect_value(t, fume_blob.file_size, u64(len(fume)))
	}

	// A blob that is not a paged mesh loads whole.
	write_blob(t, f, test_guid(1), 7, time.now())
	script, _ := load(&f.assets, test_guid(1))
	script_data, _ := data(&f.assets, script)
	_, script_ok := format.script_view(script_data)
	testing.expect(t, script_ok)
}

@(test)
an_unloaded_handle_is_detected :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	write_blob(t, f, test_guid(1), 7, time.now())
	old, _ := load(&f.assets, test_guid(1))
	unload(&f.assets, old)
	_, ok := data(&f.assets, old)
	testing.expect(t, !ok)
	// The record is used again, with another generation.
	again, _ := load(&f.assets, test_guid(1))
	testing.expect_value(t, again.index, old.index)
	testing.expect(t, again != old)
	_, ok = data(&f.assets, Handle{})
	testing.expect(t, !ok)
}

@(test)
missing_and_mismatched_blobs_do_not_load :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	context.logger = capture_errors(f)
	_, ok := load(&f.assets, test_guid(9))
	testing.expect(t, !ok)
	// A blob under another asset's name.
	write_blob(t, f, test_guid(2), 7, time.now(), blob_guid = test_guid(3))
	_, ok = load(&f.assets, test_guid(2))
	testing.expect(t, !ok)
	testing.expect_value(t, len(f.errors), 2)
}

@(test)
a_missing_blob_is_reported_once_until_it_reads :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	context.logger = capture_errors(f)
	// A caller that tries on each frame, as a pipeline whose shader is not cooked yet does.
	for _ in 0 ..< 100 {
		_, ok := load(&f.assets, test_guid(1))
		testing.expect(t, !ok)
		_, _, ok = read(&f.assets, test_guid(2))
		testing.expect(t, !ok)
	}
	testing.expect_value(t, len(f.errors), 2)
	// Once cooked, it loads, and a failure after that is new, so it is reported again.
	write_blob(t, f, test_guid(1), 7, time.now())
	h, ok := load(&f.assets, test_guid(1))
	testing.expect(t, ok)
	unload(&f.assets, h)
	os.remove(loose_path(&f.assets, test_guid(1)))
	_, ok = load(&f.assets, test_guid(1))
	testing.expect(t, !ok)
	testing.expect_value(t, len(f.errors), 3)
	// Past the most it remembers, the oldest failure is forgotten, and reported again.
	for i in 0 ..< MAX_UNREADABLE {
		_, _, _ = read(&f.assets, {0 = u8(i), 1 = u8(i >> 8), 15 = 0xbb})
	}
	testing.expect_value(t, f.assets.unreadable_count, MAX_UNREADABLE)
	testing.expect_value(t, len(f.errors), 3 + MAX_UNREADABLE)
}

@(test)
poll_swaps_a_rewritten_blob :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	start := time.now()
	write_blob(t, f, test_guid(1), 7, start)
	write_blob(t, f, test_guid(2), 8, start)
	h, _ := load(&f.assets, test_guid(1))
	other, _ := load(&f.assets, test_guid(2))

	write_generation(t, f, start)
	testing.expect_value(t, len(poll(&f.assets)), 0)

	write_blob(t, f, test_guid(1), 9, time.time_add(start, time.Second))
	// poll waits for the cook to write its generation.
	testing.expect_value(t, len(poll(&f.assets)), 0)
	write_generation(t, f, time.time_add(start, time.Second))
	changed := poll(&f.assets)
	testing.expect_value(t, len(changed), 1)
	if len(changed) == 1 {
		testing.expect_value(t, changed[0], h)
	}
	testing.expect_value(t, blob_key(f, h), 9)
	testing.expect_value(t, version(&f.assets, h), 2)
	testing.expect_value(t, version(&f.assets, other), 1)
}

// Two users of one asset share its handle. One unloads, and the other's handle stays valid and takes the next hot
// reload. The last unload frees the asset.
@(test)
a_shared_asset_stays_loaded_until_its_last_user_unloads :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	start := time.now()
	write_blob(t, f, test_guid(1), 7, start)
	write_generation(t, f, start)
	a, _ := load(&f.assets, test_guid(1))
	b, _ := load(&f.assets, test_guid(1))
	unload(&f.assets, a)
	_, ok := data(&f.assets, b)
	testing.expect(t, ok, "the other user's handle stays valid")

	write_blob(t, f, test_guid(1), 9, time.time_add(start, time.Second))
	write_generation(t, f, time.time_add(start, time.Second))
	changed := poll(&f.assets)
	testing.expect_value(t, len(changed), 1)
	if len(changed) == 1 {
		testing.expect_value(t, changed[0], b)
	}
	testing.expect_value(t, version(&f.assets, b), 2)
	testing.expect_value(t, blob_key(f, b), 9)

	unload(&f.assets, b)
	_, ok = data(&f.assets, b)
	testing.expect(t, !ok, "the last unload frees the asset")
}

// A stale handle's version is 0, and a live asset's version is never 0, so a stale handle never looks current.
@(test)
a_stale_handle_has_no_version :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	write_blob(t, f, test_guid(1), 7, time.now())
	old, _ := load(&f.assets, test_guid(1))
	testing.expect_value(t, version(&f.assets, old), 1)
	unload(&f.assets, old)
	testing.expect_value(t, version(&f.assets, old), 0)
	again, _ := load(&f.assets, test_guid(1))
	testing.expect_value(t, again.index, old.index)
	testing.expect_value(t, version(&f.assets, again), 1)
	testing.expect_value(t, version(&f.assets, old), 0)
	testing.expect_value(t, version(&f.assets, Handle{}), 0)
}

// An asset whose users reach the most that the count holds stays loaded for the session.
@(test)
an_asset_at_the_most_users_stays_loaded :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	write_blob(t, f, test_guid(1), 7, time.now())
	h, _ := load(&f.assets, test_guid(1))
	f.assets.records[h.index].users = max(u32)
	load(&f.assets, test_guid(1))
	testing.expect_value(t, f.assets.records[h.index].users, max(u32))
	unload(&f.assets, h)
	_, ok := data(&f.assets, h)
	testing.expect(t, ok)
}

// A live blob takes an asset's place as a new version, which poll leaves alone; clear_live loads the cooked blob
// again. A live blob of an asset that is not cooked loads it, and stays until a cook writes one.
@(test)
live_blobs_replace_the_cooked_one :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	start := time.now()
	write_blob(t, f, test_guid(1), 7, start)
	h, ok := load(&f.assets, test_guid(1))
	testing.expect(t, ok)
	live := format.script_write(
		{guid = test_guid(1), key = 9, bytecode = {1}},
		context.temp_allocator,
	)
	testing.expect(t, set_live(&f.assets, test_guid(1), live))
	testing.expect_value(t, blob_key(f, h), 9)
	testing.expect_value(t, version(&f.assets, h), 2)
	testing.expect(t, is_live(&f.assets, test_guid(1)))
	other := format.script_write(
		{guid = test_guid(2), key = 9, bytecode = {1}},
		context.temp_allocator,
	)
	testing.expect(
		t,
		!set_live(&f.assets, test_guid(1), other),
		"a blob of another GUID is refused",
	)

	write_blob(t, f, test_guid(1), 8, time.time_add(start, time.Second))
	write_generation(t, f, time.time_add(start, time.Second))
	testing.expect_value(t, len(poll(&f.assets)), 0)
	testing.expect_value(t, blob_key(f, h), 9)

	clear_live(&f.assets, test_guid(1))
	testing.expect(t, !is_live(&f.assets, test_guid(1)))
	testing.expect_value(t, blob_key(f, h), 8)
	testing.expect_value(t, version(&f.assets, h), 3)

	fresh := format.script_write(
		{guid = test_guid(3), key = 5, bytecode = {1}},
		context.temp_allocator,
	)
	testing.expect(t, set_live(&f.assets, test_guid(3), fresh))
	made, found := find(&f.assets, test_guid(3))
	testing.expect(t, found, "a live blob loads an asset that is not cooked")
	testing.expect_value(t, blob_key(f, made), 5)
	{
		// It has no cooked blob to load, which the log says.
		context.logger = capture_errors(f)
		clear_live(&f.assets, test_guid(3))
	}
	testing.expect_value(t, len(f.errors), 1)
	testing.expect_value(t, blob_key(f, made), 5)
	write_blob(t, f, test_guid(3), 6, time.time_add(start, 2 * time.Second))
	write_generation(t, f, time.time_add(start, 2 * time.Second))
	changed := poll(&f.assets)
	testing.expect_value(t, len(changed), 1)
	testing.expect_value(t, blob_key(f, made), 6)
}
