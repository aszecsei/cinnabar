package editor

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"

import "cinnabar:core"
import "cinnabar:core/gpu"
import "cinnabar:core/testlog"
import "cinnabar:engine/asset"
import format "cinnabar:engine/asset/format"
import "cinnabar:engine/debug"
import "cinnabar:engine/ecs"
import "cinnabar:engine/editor/link"
import "cinnabar:engine/render"
import "cinnabar:engine/scene"
import "cinnabar:engine/script"
import "cinnabar:engine/streaming"

// LIVE_BOX is a 1 m box as a mesh file: the cooker's template, with every edge sharp.
@(private = "file")
LIVE_BOX :: `mesh 1
v 0 0 0
v 1 0 0
v 1 0 1
v 0 0 1
v 0 1 0
v 1 1 0
v 1 1 1
v 0 1 1
f 0 0 1 2 3
map 1 0 0 0 0 -1 1 1 0 0 0
f 0 4 7 6 5
map 1 0 0 0 0 -1 1 1 0 0 0
f 0 0 4 5 1
map 1 0 0 0 -1 0 1 1 0 0 0
f 0 2 6 7 3
map 1 0 0 0 -1 0 1 1 0 0 0
f 0 3 7 4 0
map 0 0 1 0 -1 0 1 1 0 0 0
f 0 1 5 6 2
map 0 0 1 0 -1 0 1 1 0 0 0
e 0 1 sharp
e 1 2 sharp
e 2 3 sharp
e 3 0 sharp
e 4 5 sharp
e 5 6 sharp
e 6 7 sharp
e 7 4 sharp
e 0 4 sharp
e 1 5 sharp
e 2 6 sharp
e 3 7 sharp
`

Mode :: enum u8 {
	Idle,
	Busy = 5,
}

Inner :: struct {
	amount: f32 `editor:"range=0,10"`,
	hidden: rawptr,
}

Tuned :: struct {
	mode:   Mode,
	inner:  Inner,
	secret: i32 `editor:"-"`,
	locked: [3]f32 `editor:"read color"`,
}

@(private = "file")
Fixture :: struct {
	t:         ^testing.T,
	platform:  core.Platform_API,
	frame:     virtual.Arena,
	world:     ecs.World,
	editor:    Editor,
	out:       [dynamic]byte,
	// The renderer that the viewports' view states are made with, or nil (see with_renderer).
	renderer:  ^render.Renderer,
	// Whether the last poll despawned entities that the game's systems must forget.
	despawned: bool,
}

// Each poll sees a clock one second later, so every interval has passed.
@(private = "file")
clock: f64

@(private = "file")
setup :: proc(t: ^testing.T) -> ^Fixture {
	f := new(Fixture)
	testing.expect(t, virtual.arena_init_growing(&f.frame) == nil)
	f.platform = {
		frame_allocator = virtual.arena_allocator(&f.frame),
		heap_allocator = runtime.heap_allocator(),
		time_seconds = proc() -> f64 {
			clock += 1
			return clock
		},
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
	}
	use_test_level(&f.platform)
	testing.expect(t, ecs.init(&f.world, &f.platform))
	ecs.register_engine_components(&f.world.registry)
	scene.register_components(&f.world.registry)
	ecs.register_component(&f.world.registry, Tuned)
	init(&f.editor, &f.platform, nil)
	return f
}

@(private = "file")
teardown :: proc(f: ^Fixture) {
	destroy(&f.editor)
	free(f.renderer)
	ecs.destroy(&f.world)
	delete(f.out)
	virtual.arena_destroy(&f.frame)
	free(f)
}

// step polls once, with the given messages from the editor, and returns what the game sent, without the stats and the
// command list, which every poll here sends.
@(private = "file")
step :: proc(f: ^Fixture, connection: u64 = 1, incoming: ..link.Message) -> []link.Message {
	messages := make([dynamic]link.Message, context.temp_allocator)
	for m in step_all(f, connection, ..incoming) {
		#partial switch _ in m {
		case link.Game_Stats, link.Game_Commands, link.Agent_Actions:
		case:
			append(&messages, m)
		}
	}
	return messages[:]
}

@(private = "file")
step_all :: proc(f: ^Fixture, connection: u64 = 1, incoming: ..link.Message) -> []link.Message {
	encoded := make([dynamic]core.Editor_Message, context.temp_allocator)
	for m in incoming {
		buf := make([dynamic]byte, context.temp_allocator)
		link.write_message(&buf, m)
		header, _ := link.read_header(buf[:])
		append(&encoded, core.Editor_Message{kind = header.kind, payload = buf[link.HEADER_SIZE:]})
	}
	clear(&f.out)
	f.despawned = poll(&f.editor, &f.world, nil, connection, encoded[:], &f.out, f)
	messages := make([dynamic]link.Message, context.temp_allocator)
	for rest := f.out[:]; len(rest) > 0; {
		header, _ := link.read_header(rest)
		m, ok := link.decode_message(
			header.kind,
			rest[link.HEADER_SIZE:][:header.length],
			context.temp_allocator,
		)
		if ok {
			append(&messages, m)
		}
		rest = rest[link.HEADER_SIZE + int(header.length):]
	}
	return messages[:]
}

@(private = "file")
spawn :: proc(f: ^Fixture, tuned: Tuned) -> ecs.Entity {
	e := ecs.spawn(&f.world)
	ecs.add(&f.world, e, ecs.TRANSFORM_IDENTITY)
	ecs.add(&f.world, e, tuned)
	return e
}

@(test)
a_new_editor_gets_the_types_and_a_snapshot :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	a := spawn(f, {})
	b := ecs.spawn(&f.world)
	ecs.add(&f.world, b, ecs.Parent{a})

	messages := step(f)

	testing.expect_value(t, len(messages), 2)
	types := messages[0].(link.Component_Types)
	testing.expect(t, len(types.types) == f.world.registry.count)
	snapshot := messages[1].(link.Entity_Snapshot)
	testing.expect_value(t, len(snapshot.entities), 2)
	for info in snapshot.entities {
		if ecs.Entity(info.entity) == b {
			testing.expect_value(t, ecs.Entity(info.parent), a)
			testing.expect(t, info.active)
		}
	}
}

@(test)
fields_are_flattened_tagged_and_hidden :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)

	types := step(f)[0].(link.Component_Types)

	tuned: link.Component_Type
	for c in types.types {
		if c.name == "Tuned" {
			tuned = c
		}
	}
	names := make([dynamic]string, context.temp_allocator)
	for field in tuned.fields {
		append(&names, field.name)
	}
	testing.expectf(
		t,
		slice.equal(names[:], []string{"mode", "inner.amount", "locked"}),
		"fields %v",
		names[:],
	)
	mode, amount, locked := tuned.fields[0], tuned.fields[1], tuned.fields[2]
	testing.expect_value(t, mode.kind, link.Field_Kind.Enum)
	testing.expect_value(t, mode.enum_base, link.Field_Kind.U8)
	testing.expect_value(t, len(mode.enum_values), 2)
	testing.expect_value(t, mode.enum_values[1].value, i64(5))
	testing.expect_value(t, amount.offset, u32(offset_of(Tuned, inner) + offset_of(Inner, amount)))
	testing.expect(t, amount.has_range && amount.range_max == 10)
	testing.expect_value(t, locked.kind, link.Field_Kind.Vector3)
	testing.expect(t, locked.read_only && locked.color)
}

@(test)
deltas_carry_only_changes :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	a := spawn(f, {})
	b := spawn(f, {})
	step(f)

	testing.expect_value(t, len(step(f)), 0)

	ecs.despawn(&f.world, a)
	ecs.add(&f.world, b, ecs.Disabled{})
	ecs.update_activity(&f.world)
	c := ecs.spawn(&f.world)
	delta := step(f)[0].(link.Entity_Delta)

	testing.expect(t, slice.equal(delta.destroyed, []u64{u64(a)}))
	testing.expect_value(t, len(delta.changed), 2)
	for info in delta.changed {
		switch ecs.Entity(info.entity) {
		case b:
			testing.expect(t, !info.active)
		case c:
			testing.expect_value(t, len(info.components), 0)
		case:
			testing.expectf(t, false, "%v did not change", info.entity)
		}
	}
}

// A scan visits only the chunks that changed, so a write that no one marks is not seen until its chunk changes.
@(test)
a_scan_skips_chunks_that_did_not_change :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	e := spawn(f, {})
	ecs.add(&f.world, e, ecs.intern(&f.world, "door"))
	step(f)

	// A write through get is not stamped (and is not in the name index, which this test does not use).
	ecs.get(&f.world, e, ecs.Name)^ = ecs.intern(&f.world, "gate")
	testing.expect_value(t, len(step(f)), 0)

	ecs.mark_changed(&f.world, e, ecs.NAME_ID)
	delta := step(f)[0].(link.Entity_Delta)
	testing.expect_value(t, len(delta.changed), 1)
	testing.expect_value(t, delta.changed[0].name, "gate")
	testing.expect_value(t, len(step(f)), 0)
}

// What the editor knows of an entity can change in place, with no move to another archetype.
@(test)
deltas_see_names_and_parents_written_in_place :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	door := spawn(f, {})
	wall := spawn(f, {})
	hinge := spawn(f, {})
	ecs.add(&f.world, hinge, ecs.Parent{door})
	ecs.add(&f.world, hinge, ecs.intern(&f.world, "hinge"))
	step(f)

	// Components that the delta does not carry stay out of it.
	ecs.get_write(&f.world, hinge, Tuned).inner.amount = 2
	testing.expect_value(t, len(step(f)), 0)

	ecs.add(&f.world, hinge, ecs.Parent{wall})
	delta := step(f)[0].(link.Entity_Delta)
	testing.expect_value(t, len(delta.changed), 1)
	testing.expect_value(t, delta.changed[0].parent, u64(wall))

	ecs.add(&f.world, hinge, ecs.intern(&f.world, "latch"))
	delta = step(f)[0].(link.Entity_Delta)
	testing.expect_value(t, len(delta.changed), 1)
	testing.expect_value(t, delta.changed[0].name, "latch")
}

// A new entity in the slot of one that died is one that is gone and one that came.
@(test)
a_reused_slot_is_a_death_and_a_birth :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	a := spawn(f, {})
	step(f)

	ecs.despawn(&f.world, a)
	b := spawn(f, {})
	testing.expect_value(t, ecs.entity_index(a), ecs.entity_index(b))
	delta := step(f)[0].(link.Entity_Delta)
	testing.expect(t, slice.equal(delta.destroyed, []u64{u64(a)}))
	testing.expect_value(t, len(delta.changed), 1)
	testing.expect_value(t, delta.changed[0].entity, u64(b))
	testing.expect_value(t, len(step(f)), 0)
}

// apply brings a mirror of the world up to date with a message, as the editor does: a snapshot replaces it, and a delta
// removes the destroyed entities before it adds the changed ones, as a reused slot is in both.
@(private = "file")
apply :: proc(mirror: ^map[u64]link.Entity_Info, messages: []link.Message) {
	for m in messages {
		#partial switch v in m {
		case link.Entity_Snapshot:
			clear(mirror)
			for info in v.entities {
				mirror[info.entity] = info
			}
		case link.Entity_Delta:
			for entity in v.destroyed {
				delete_key(mirror, entity)
			}
			for info in v.changed {
				mirror[info.entity] = info
			}
		}
	}
}

// full_scan is what a new editor gets: the snapshot of a second editor, which scans every entity.
@(private = "file")
full_scan :: proc(f: ^Fixture) -> map[u64]link.Entity_Info {
	other: Editor
	init(&other, &f.platform, nil)
	defer destroy(&other)
	out: [dynamic]byte
	defer delete(out)
	poll(&other, &f.world, nil, 1, nil, &out, f)
	scanned := make(map[u64]link.Entity_Info, context.temp_allocator)
	for rest := out[:]; len(rest) > 0; {
		header, _ := link.read_header(rest)
		m, ok := link.decode_message(
			header.kind,
			rest[link.HEADER_SIZE:][:header.length],
			context.temp_allocator,
		)
		if ok {
			apply(&scanned, {m})
		}
		rest = rest[link.HEADER_SIZE + int(header.length):]
	}
	return scanned
}

@(private = "file")
expect_mirror :: proc(
	t: ^testing.T,
	f: ^Fixture,
	mirror: map[u64]link.Entity_Info,
	round: string,
) {
	scanned := full_scan(f)
	testing.expectf(
		t,
		len(mirror) == len(scanned),
		"%s: %d entities, a full scan has %d",
		round,
		len(mirror),
		len(scanned),
	)
	for entity, want in scanned {
		got, found := mirror[entity]
		if !found {
			testing.expectf(t, false, "%s: %v is not in the mirror", round, entity)
			continue
		}
		testing.expectf(
			t,
			got.name == want.name &&
			got.scene_id == want.scene_id &&
			got.scene == want.scene &&
			got.parent == want.parent &&
			got.active == want.active &&
			slice.equal(got.components, want.components),
			"%s: %v is %v, a full scan has %v",
			round,
			entity,
			got,
			want,
		)
	}
}

// The mirror that the deltas keep is the world that a full scan sees, after changes in place, moves to other archetypes,
// deaths and births in reused slots, over many chunks.
@(test)
a_mirror_from_deltas_matches_a_full_scan :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	w := &f.world
	ROOTS :: 8
	alive := make([dynamic]ecs.Entity, context.temp_allocator)
	for _ in 0 ..< ROOTS {
		append(&alive, spawn(f, {}))
	}
	for i in ROOTS ..< 2000 {
		e: ecs.Entity
		switch i % 4 {
		case 0:
			e = spawn(f, {})
		case 1:
			e = spawn(f, {})
			ecs.add(w, e, ecs.intern(w, fmt.tprintf("e%d", i)))
		case 2:
			e = ecs.spawn(w)
			ecs.add(w, e, ecs.TRANSFORM_IDENTITY)
			ecs.add(w, e, ecs.Parent{alive[i % ROOTS]})
		case 3:
			e = ecs.spawn(w)
		}
		append(&alive, e)
	}
	mirror := make(map[u64]link.Entity_Info, context.temp_allocator)
	apply(&mirror, step(f))
	expect_mirror(t, f, mirror, "snapshot")

	// The roots are parents, and stay, so that a death takes no children.
	for i := ROOTS; i < len(alive); i += 37 {
		if ecs.has(w, alive[i], Tuned) {
			ecs.remove(w, alive[i], Tuned)
		} else {
			ecs.add(w, alive[i], Tuned{})
		}
	}
	apply(&mirror, step(f))
	expect_mirror(t, f, mirror, "moves")

	// Alone, so that no move marks their chunks.
	for i := ROOTS + 1; i < len(alive); i += 43 {
		if name := ecs.get_write(w, alive[i], ecs.Name); name != nil {
			name^ = ecs.intern(w, fmt.tprintf("renamed %d", i))
		}
	}
	apply(&mirror, step(f))
	expect_mirror(t, f, mirror, "names in place")

	for i := ROOTS; i < len(alive); i += 41 {
		ecs.add(w, alive[i], ecs.Parent{alive[(i / 41) % ROOTS]})
	}
	for i := ROOTS + 2; i < len(alive); i += 47 {
		if !ecs.has(w, alive[i], ecs.Name) {
			ecs.add(w, alive[i], ecs.intern(w, fmt.tprintf("named %d", i)))
		}
	}
	apply(&mirror, step(f))
	expect_mirror(t, f, mirror, "parents and names")

	for i := ROOTS; i < len(alive); i += 29 {
		ecs.add(w, alive[i], ecs.Disabled{})
	}
	ecs.update_activity(w)
	apply(&mirror, step(f))
	expect_mirror(t, f, mirror, "activity")

	births := 0
	for i := len(alive) - 1; i >= ROOTS; i -= 31 {
		ecs.despawn(w, alive[i])
		unordered_remove(&alive, i)
		births += 1
	}
	for _ in 0 ..< births {
		append(&alive, spawn(f, {}))
	}
	apply(&mirror, step(f))
	expect_mirror(t, f, mirror, "deaths and births")

	// Components that the delta does not carry change nothing in it.
	for e in alive {
		if tuned := ecs.get_write(w, e, Tuned); tuned != nil {
			tuned.inner.amount += 1
		}
	}
	testing.expect_value(t, len(step(f)), 0)
	expect_mirror(t, f, mirror, "values")

	for e in alive {
		ecs.remove(w, e, ecs.Disabled)
		ecs.remove(w, e, ecs.Parent)
	}
	ecs.update_activity(w)
	apply(&mirror, step(f))
	expect_mirror(t, f, mirror, "undone")
}

@(test)
watched_values_go_out_when_they_change :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	e := spawn(f, {mode = .Busy})
	step(f)

	values := step(f, 1, link.Watch_Entity{u64(e)})[0].(link.Entity_Values)
	testing.expect_value(t, ecs.Entity(values.entity), e)
	tuned_id := ecs.registry_find_type(&f.world.registry, Tuned).id
	for c in values.components {
		if ecs.Component_Id(c.id) == tuned_id {
			testing.expect_value(t, (^Tuned)(raw_data(c.data)).mode, Mode.Busy)
		}
	}

	testing.expect_value(t, len(step(f)), 0)
	ecs.get(&f.world, e, Tuned).inner.amount = 3
	testing.expect_value(t, len(step(f)), 1)

	step(f, 1, link.Unwatch_Entity{u64(e)})
	ecs.get(&f.world, e, Tuned).inner.amount = 4
	testing.expect_value(t, len(step(f)), 0)
}

@(test)
another_connection_starts_over :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	e := spawn(f, {})
	step(f, 1, link.Watch_Entity{u64(e)})

	testing.expect_value(t, len(step(f, 0)), 0)
	messages := step(f, 2)

	testing.expect_value(t, len(messages), 2)
	_, is_snapshot := messages[1].(link.Entity_Snapshot)
	testing.expect(t, is_snapshot)
}

// A new connection ends the old one's session, so the new editor inherits none of what the old one sent.
@(test)
another_connection_has_a_session_of_its_own :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	f.platform.gpu_release_preview_target = proc(id: int) {}
	e := spawn(f, {})
	step(
		f,
		1,
		link.Watch_Entity{u64(e)},
		link.Editor_Camera{rotation = {0, 0, 0, 1}, vertical_fov = 1, near = 0.05},
		link.Set_Selection{entities = {u64(e)}},
		link.Set_Hidden{entities = {u64(e)}},
		link.Gizmo_State{kind = .Translate, rotation = {0, 0, 0, 1}, size = 1},
		link.Set_Viewport_Settings{settings = {no_bloom = true}},
		link.Open_Viewport{viewport = 0, kind = .Scene, width = 8, height = 8},
		link.Pick_Request{id = 1, width = 1, height = 1},
		link.Open_Preview{id = 1},
		link.Set_Mode{mode = .Paused},
		link.Step_Frame{},
	)
	s := &f.editor.session
	testing.expect(t, s.previews[1].open)
	testing.expect(t, s.view.viewports[0].camera != nil)
	testing.expect_value(t, len(s.view.picks), 1)
	testing.expect_value(t, s.mode.(Mode_Paused).steps, 1)

	step(f, 2)

	testing.expect_value(t, s.connection, 2)
	testing.expect_value(t, len(s.watched), 0)
	testing.expect(t, s.view.viewports[0].camera == nil)
	testing.expect(t, s.view.viewports[0].open == nil)
	testing.expect_value(t, len(s.view.selection), 0)
	testing.expect_value(t, len(s.view.hidden), 0)
	testing.expect_value(t, s.view.viewports[0].gizmo.kind, link.Gizmo_Kind.None)
	testing.expect(t, !s.view.viewports[0].settings.no_bloom)
	testing.expect_value(t, len(s.view.picks), 0)
	testing.expect(t, !s.previews[1].open)
	testing.expect_value(t, s.next_preview, 0)
	_, editing := s.mode.(Mode_Edit)
	testing.expect(t, editing)
}

@(test)
a_scene_from_the_editor_replaces_the_world :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	old := spawn(f, {})
	step(f, 1, link.Watch_Entity{u64(old)})

	position := link.Scene_Value {
		kind    = .Number,
		count   = 3,
		integer = 0b111,
		ints    = {16777216, 0, 0, 0},
	}
	load := link.Load_Scene {
		scenes = {
			{
				entities = {
					{
						id = 0xa1,
						name = "Door",
						active = true,
						components = {
							{
								id = u64(ecs.TRANSFORM_ID),
								name = "Transform",
								fields = {{name = "position", value = position}},
							},
						},
					},
					{id = 0xb2, name = "Hinge", parent = 0xa1, active = true},
				},
			},
		},
	}
	messages := step(f, 1, load)

	testing.expect_value(t, len(messages), 2)
	problems := messages[0].(link.Edit_Problems)
	testing.expect(t, problems.snapshot && len(problems.problems) == 0)
	snapshot := messages[1].(link.Entity_Snapshot)
	testing.expect_value(t, len(snapshot.entities), 2)
	door: ecs.Entity
	for info in snapshot.entities {
		if info.scene_id == 0xa1 {
			door = ecs.Entity(info.entity)
			testing.expect_value(t, info.name, "Door")
		}
	}
	testing.expect(t, door != 0 && !ecs.is_alive(&f.world, old))
	testing.expect_value(t, ecs.get(&f.world, door, ecs.Transform).position.raw.x, 16777216)
	for info in snapshot.entities {
		if info.scene_id == 0xb2 {
			testing.expect_value(t, info.name, "Hinge")
			testing.expect_value(t, ecs.Entity(info.parent), door)
		}
	}
	// The old entity was watched, and its watch went with it.
	testing.expect_value(t, len(f.editor.session.watched), 0)
}

@(private = "file")
number :: proc(values: ..f64) -> link.Scene_Value {
	v := link.Scene_Value {
		kind  = .Number,
		count = u8(len(values)),
	}
	for x, i in values {
		v.floats[i] = x
		if x == f64(i64(x)) {
			v.ints[i] = i64(x)
			v.integer |= 1 << u8(i)
		}
	}
	return v
}

@(private = "file")
DOOR :: 0xa1
@(private = "file")
HINGE :: 0xb2

// load_door loads a door with a Tuned component and a hinge, and returns the entities that they became.
@(private = "file")
load_door :: proc(f: ^Fixture) -> (door, hinge: ecs.Entity) {
	tuned := u64(ecs.registry_find_type(&f.world.registry, Tuned).id)
	step(f)
	step(
		f,
		1,
		link.Load_Scene {
			scenes = {
				{
					entities = {
						{
							id = DOOR,
							name = "Door",
							active = true,
							components = {{id = tuned, name = "Tuned"}},
						},
						{id = HINGE, active = true},
					},
				},
			},
		},
	)
	return scene.find(
		f.editor.scenes,
		&f.world,
		0,
		DOOR,
	), scene.find(f.editor.scenes, &f.world, 0, HINGE)
}

@(test)
operations_edit_the_world :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	door, hinge := load_door(f)
	tuned := u64(ecs.registry_find_type(&f.world.registry, Tuned).id)

	ops := []link.Operation {
		{kind = .Rename, entity = DOOR, name = "Front Door"},
		{kind = .Set_Parent, entity = HINGE, parent = DOOR},
		{kind = .Set_Active, entity = DOOR, active = false},
		{
			kind = .Set_Field,
			entity = DOOR,
			component = tuned,
			fields = {{name = "inner.amount", value = number(2.5)}},
		},
		{
			kind = .Set_Field,
			entity = DOOR,
			component = tuned,
			fields = {{name = "mode", value = {kind = .Name, text = "Busy"}}},
		},
		{
			kind = .Add_Component,
			entity = HINGE,
			components = {
				{
					id = u64(ecs.TRANSFORM_ID),
					name = "Transform",
					fields = {{name = "scale", value = number(1, 2, 3)}},
				},
			},
		},
		{
			kind = .Create_Entity,
			created = {{id = 0xc3, name = "Knob", parent = DOOR, active = true}},
		},
	}
	messages := step(f, 1, link.Apply_Operations{operations = ops})

	for m in messages {
		_, refused := m.(link.Edit_Problems)
		testing.expectf(t, !refused, "refused: %v", m)
	}
	testing.expect_value(t, ecs.name_of(&f.world, door), "Front Door")
	testing.expect_value(t, ecs.get(&f.world, hinge, ecs.Parent).entity, door)
	testing.expect(
		t,
		ecs.has(&f.world, door, ecs.Disabled) && ecs.has(&f.world, hinge, ecs.Inactive),
	)
	testing.expect_value(t, ecs.get(&f.world, door, Tuned).inner.amount, 2.5)
	testing.expect_value(t, ecs.get(&f.world, door, Tuned).mode, Mode.Busy)
	testing.expect_value(t, ecs.get(&f.world, hinge, ecs.Transform).scale, [3]f32{1, 2, 3})
	knob := scene.find(f.editor.scenes, &f.world, 0, 0xc3)
	testing.expect(t, knob != 0)
	testing.expect_value(t, ecs.get(&f.world, knob, ecs.Parent).entity, door)

	undo := []link.Operation {
		{
			kind = .Reset_Field,
			entity = DOOR,
			component = tuned,
			fields = {{name = "inner.amount"}},
		},
		{kind = .Remove_Component, entity = HINGE, component = u64(ecs.TRANSFORM_ID)},
		{kind = .Set_Active, entity = DOOR, active = true},
		{kind = .Set_Parent, entity = HINGE},
		{kind = .Destroy_Entity, entity = 0xc3},
	}
	step(f, 1, link.Apply_Operations{operations = undo})

	testing.expect_value(t, ecs.get(&f.world, door, Tuned).inner.amount, 0)
	testing.expect(
		t,
		!ecs.has(&f.world, hinge, ecs.Transform) && !ecs.has(&f.world, hinge, ecs.Parent),
	)
	testing.expect(t, !ecs.has(&f.world, door, ecs.Inactive))
	testing.expect(t, !ecs.is_alive(&f.world, knob))
}

@(test)
operations_that_the_game_cannot_apply_come_back :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	load_door(f)
	tuned := u64(ecs.registry_find_type(&f.world.registry, Tuned).id)

	ops := []link.Operation {
		{
			kind = .Set_Field,
			entity = DOOR,
			component = tuned,
			fields = {{name = "removed", value = number(1)}},
		},
		{
			kind = .Set_Field,
			entity = DOOR,
			component = tuned,
			fields = {{name = "mode", value = number(1.5)}},
		},
		{kind = .Rename, entity = 0x99, name = "Ghost"},
		{kind = .Remove_Component, entity = DOOR, component = u64(scene.SCENE_ENTITY_ID)},
	}
	messages := step(f, 1, link.Apply_Operations{operations = ops})

	problems: link.Edit_Problems
	for m in messages {
		if p, ok := m.(link.Edit_Problems); ok {
			problems = p
		}
	}
	testing.expect(t, !problems.snapshot)
	testing.expect_value(t, len(problems.problems), 4)
	entities := [4]u64{DOOR, DOOR, 0x99, DOOR}
	for p, i in problems.problems {
		testing.expect_value(t, p.entity, entities[i])
	}
}

@(test)
the_games_own_scene_is_found_by_scene_id :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	e := ecs.spawn(&f.world)
	ecs.add(&f.world, e, scene.Scene_Entity{id = 0x51})
	step(f)

	step(
		f,
		1,
		link.Apply_Operations{operations = {{kind = .Rename, entity = 0x51, name = "Found"}}},
	)

	testing.expect_value(t, ecs.name_of(&f.world, e), "Found")
}

@(test)
the_editor_sets_the_view_and_the_selection :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	a := spawn(f, {})
	step(f)
	testing.expect(t, f.editor.session.view.viewports[0].camera == nil)

	camera := link.Editor_Camera {
		position     = {1 << 24, 0, -(2 << 24)},
		rotation     = {0, 0, 0, 1},
		vertical_fov = 1,
		near         = 0.05,
	}
	step(f, 1, camera, link.Set_Selection{entities = {u64(a)}})
	stored, ok := f.editor.session.view.viewports[0].camera.?
	testing.expect(t, ok)
	v := camera_view(stored)
	testing.expect_value(t, v.position.raw, [3]i64{1 << 24, 0, -(2 << 24)})
	testing.expect_value(t, v.projection, render.Perspective{1, 0.05})
	testing.expect_value(t, len(f.editor.session.view.selection), 1)
	// An orthographic camera gives an orthographic view, with its height and its far plane.
	camera.projection, camera.orthographic_height, camera.far = .Orthographic, 12, 500
	step(f, 1, camera)
	stored, _ = f.editor.session.view.viewports[0].camera.?
	testing.expect_value(t, camera_view(stored).projection, render.Orthographic{12, 0.05, 500})

	// Another editor has its own camera and selection.
	step(f, 2)
	testing.expect(t, f.editor.session.view.viewports[0].camera == nil)
	testing.expect_value(t, len(f.editor.session.view.selection), 0)
}

@(test)
picks_read_their_entities_from_the_results :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	w := &f.world
	a := spawn(f, {})
	ecs.spawn(w)
	c := spawn(f, {})
	ecs.add(w, c, scene.Scene_Entity{id = 0x77})
	gone := ecs.spawn(w)
	ecs.despawn(w, gone)

	// The corner pixel shows c's third submesh.
	words := []u32{9, entity_id(c) | 2 << render.ID_ENTITY_BITS, transmute(u32)f32(0.5), 0, 0}
	for e in ([]ecs.Entity{c, a, gone}) {
		index := ecs.entity_index(e)
		words[4 + index / 32] |= 1 << (index % 32)
	}
	result := pick_result(
		w,
		{id = 3, width = 1, height = 1},
		words,
		render.Perspective{1, 0.1},
		render.Perspective{1, 0.01},
		context.temp_allocator,
	)
	testing.expect_value(t, result.id, 3)
	// The dead entity's slot finds nothing, and the others come in slot order.
	testing.expect_value(t, len(result.hits), 2)
	testing.expect_value(t, result.hits[0].entity, u64(a))
	testing.expect_value(t, result.hits[1], link.Pick_Hit{entity = u64(c), scene_id = 0x77})
	// A depth of 0.5 is twice the near plane.
	testing.expect(t, abs(result.depth - 0.2) < 1e-6)
	testing.expect_value(t, result.submesh, 2)

	// On the view model's stencil bit, the depth is the view model's near plane's.
	words[3] = render.VIEW_MODEL_STENCIL
	model := pick_result(
		w,
		{id = 5, width = 1, height = 1},
		words,
		render.Perspective{1, 0.1},
		render.Perspective{1, 0.01},
		context.temp_allocator,
	)
	testing.expect(t, abs(model.depth - 0.02) < 1e-6)

	rect := pick_result(
		w,
		{id = 4, width = 8, height = 8},
		words,
		render.Perspective{1, 0.1},
		render.Perspective{1, 0.01},
		context.temp_allocator,
	)
	testing.expect_value(t, rect.depth, 0)
	testing.expect_value(t, rect.submesh, -1)

	// An orthographic view's depth is even from its near plane to its far plane: a depth of 0.5 is halfway.
	words[3] = 0
	flat := pick_result(
		w,
		{id = 7, width = 1, height = 1},
		words,
		render.Orthographic{10, 1, 101},
		render.Orthographic{10, 1, 101},
		context.temp_allocator,
	)
	testing.expect(t, abs(flat.depth - 51) < 1e-4)

	// Nothing at the corner has no submesh.
	words[1] = 0
	empty := pick_result(
		w,
		{id = 6, width = 1, height = 1},
		words,
		render.Perspective{1, 0.1},
		render.Perspective{1, 0.01},
		context.temp_allocator,
	)
	testing.expect_value(t, empty.submesh, -1)
}

@(test)
selected_parents_outline_their_children :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	w := &f.world
	parent := spawn(f, {})
	child := spawn(f, {})
	grandchild := spawn(f, {})
	other := spawn(f, {})
	ecs.add(w, child, ecs.Parent{parent})
	ecs.add(w, grandchild, ecs.Parent{child})

	bits := make([]u32, (ecs.slot_count(w) + 31) / 32, context.temp_allocator)
	with_descendants(w, {parent}, bits)
	is_set :: proc(bits: []u32, e: ecs.Entity) -> bool {
		i := ecs.entity_index(e)
		return bits[i / 32] & (1 << (i % 32)) != 0
	}
	testing.expect(t, is_set(bits, parent) && is_set(bits, child) && is_set(bits, grandchild))
	testing.expect(t, !is_set(bits, other))
	with_descendants(w, {child}, bits)
	testing.expect(t, !is_set(bits, parent) && is_set(bits, grandchild))
}

@(test)
gizmos_are_triangles_with_the_hot_part_highlighted :: proc(t: ^testing.T) {
	v := render.View {
		rotation   = 1,
		projection = render.Perspective{1, 0.05},
	}
	hot := pack_color({GIZMO_HOT.r, GIZMO_HOT.g, GIZMO_HOT.b, 1})
	for kind in ([]link.Gizmo_Kind{.Translate, .Rotate, .Scale}) {
		vertices := make([dynamic]Gizmo_Vertex, context.temp_allocator)
		gizmo_vertices(
			{kind = kind, position = {0, 0, 5 << 24}, rotation = {0, 0, 0, 1}, size = 1, hot = .Y},
			v,
			&vertices,
		)
		testing.expect(t, len(vertices) > 0 && len(vertices) % 3 == 0)
		highlighted := 0
		for vertex in vertices {
			highlighted += int(vertex.color == hot)
			// Everything is near the gizmo, 5 m ahead of the view.
			testing.expect(t, abs(vertex.position.z - 5) < 1.5)
		}
		testing.expectf(t, highlighted > 0, "%v has no highlighted part", kind)
	}
	none := make([dynamic]Gizmo_Vertex, context.temp_allocator)
	gizmo_vertices({}, v, &none)
	testing.expect_value(t, len(none), 0)
}

// The box handles are a cube each, about their positions, in their box's color, and the hot one in the gizmo's highlight.
// The game keeps the last Box_Handles, and an empty one clears them.
@(test)
a_ribbon_faces_an_orthographic_view_along_its_axis :: proc(t: ^testing.T) {
	// A segment along x, off to the side and above: a perspective view sees it from the origin, so its ribbon tilts,
	// and an orthographic view looks along z at every point, so its ribbon is flat in the xy plane.
	from, to := [3]f32{4, 3, 10}, [3]f32{6, 3, 10}
	width_along :: proc(view: render.View, from, to: [3]f32) -> (y, z: f32) {
		out := make([dynamic]Gizmo_Vertex, context.temp_allocator)
		b := gizmo_builder(&out, view)
		ribbon(&b, from, to, 2, 0)
		low, high := out[0].position, out[0].position
		for v in out {
			low, high = linalg.min(low, v.position), linalg.max(high, v.position)
		}
		return high.y - low.y, high.z - low.z
	}
	y, z := width_along({rotation = 1, projection = render.Orthographic{10, 0.1, 100}}, from, to)
	testing.expect(t, abs(y - 2) < 1e-5 && abs(z) < 1e-5)
	y, z = width_along({rotation = 1, projection = render.Perspective{1, 0.05}}, from, to)
	testing.expect(t, z > 0.1 && y < 2)
}

@(test)
box_handles_are_cubes_with_the_hot_one_highlighted :: proc(t: ^testing.T) {
	v := render.View {
		rotation   = 1,
		projection = render.Perspective{1, 0.05},
	}
	hot := pack_color({GIZMO_HOT.r, GIZMO_HOT.g, GIZMO_HOT.b, 1})
	handles := []link.Box_Handle {
		{position = {0, 0, 5 << 24}, kind = .Influence},
		{position = {1 << 24, 0, 5 << 24}, kind = .Projection, hot = true},
	}
	vertices := make([dynamic]Gizmo_Vertex, context.temp_allocator)
	box_handle_vertices(handles, 0.2, v, &vertices)
	// 6 faces of 2 triangles each.
	testing.expect_value(t, len(vertices), 2 * 36)
	for vertex, i in vertices {
		testing.expect_value(t, vertex.color == hot, i >= 36)
		center := i < 36 ? [3]f32{0, 0, 5} : [3]f32{1, 0, 5}
		testing.expect(
			t,
			linalg.length(vertex.position - center) <= 0.1 * math.sqrt(f32(3)) + 1e-4,
		)
	}

	f := setup(t)
	defer teardown(f)
	step(f, 1, link.Box_Handles{size = 0.2, handles = handles})
	testing.expect_value(t, len(f.editor.session.view.viewports[0].handles), 2)
	testing.expect_value(t, f.editor.session.view.viewports[0].handle_size, 0.2)
	step(f, 1, link.Box_Handles{})
	testing.expect_value(t, len(f.editor.session.view.viewports[0].handles), 0)
}

// probe_views are the Reflection_Probe_Views among a poll's messages.
@(private = "file")
probe_views :: proc(messages: []link.Message) -> []link.Reflection_Probe_View {
	views := make([dynamic]link.Reflection_Probe_View, context.temp_allocator)
	for m in messages {
		if view, ok := m.(link.Reflection_Probe_View); ok {
			append(&views, view)
		}
	}
	return views[:]
}

// A capture that the editor asks for forces the probe's slot, or every slot with none. A watched probe's state goes out
// when it changes, but for its age, and once as None when the probe goes. The stats have the reflections' memory.
@(test)
reflection_probes_capture_when_asked_and_report_their_state :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	render.register_components(&f.world.registry)
	renderer := new(render.Renderer)
	defer free(renderer)
	f.editor.renderer = renderer
	rp := &renderer.reflection_probes
	probe := ecs.spawn(&f.world)
	ecs.add(&f.world, probe, ecs.TRANSFORM_IDENTITY)
	ecs.add(&f.world, probe, render.Reflection_Probe{})
	other := ecs.spawn(&f.world)
	ecs.add(&f.world, other, ecs.TRANSFORM_IDENTITY)
	ecs.add(&f.world, other, render.Reflection_Probe{})
	step(f)

	// The reflections are off: the cubes are not made, so the view is None, which goes out once after the watch, so
	// the editor drops any view that it kept from an earlier watch.
	views := probe_views(step(f, 1, link.Watch_Entity{u64(probe)}))
	testing.expect_value(t, len(views), 1)
	testing.expect_value(t, views[0], link.Reflection_Probe_View{entity = u64(probe)})
	testing.expect_value(t, len(probe_views(step(f))), 0)
	rp.params = render.REFLECTION_PARAMS[.Probes][.Low]
	rp.params.probes = 2
	rp.cubes.texture = gpu.Texture {
		index = 1,
	}
	views = probe_views(step(f))
	testing.expect_value(t, len(views), 1)
	testing.expect_value(
		t,
		views[0],
		link.Reflection_Probe_View{entity = u64(probe), status = .No_Slot},
	)
	testing.expect_value(t, len(probe_views(step(f))), 0)

	rp.slots[0] = {
		used   = true,
		entity = probe,
	}
	rp.slots[1] = {
		used   = true,
		entity = other,
	}
	views = probe_views(step(f))
	testing.expect_value(t, views[0].status, link.Reflection_Probe_Status.Waiting)
	views = probe_views(step(f, 1, link.Capture_Reflection_Probes{entities = {u64(probe)}}))
	testing.expect(t, rp.slots[0].forced && !rp.slots[1].forced)
	testing.expect(t, len(views) == 1 && views[0].capturing)

	// The capture finishes, provisional: Captured, with its age, which alone does not send it again.
	rp.slots[0].forced = false
	rp.slots[0].cube = render.Reflection_Probe_Cube {
		index = 1,
		time  = clock,
	}
	views = probe_views(step(f))
	testing.expect_value(t, len(views), 1)
	testing.expect(t, views[0].status == .Captured && !views[0].complete && !views[0].capturing)
	testing.expect(t, views[0].age >= 1)
	testing.expect_value(t, len(probe_views(step(f))), 0)
	// Another capture's time sends it again.
	rp.slots[0].cube = render.Reflection_Probe_Cube {
		index    = 2,
		time     = clock,
		complete = true,
	}
	views = probe_views(step(f))
	testing.expect(t, len(views) == 1 && views[0].complete)

	// None asks for every probe that holds a slot.
	step(f, 1, link.Capture_Reflection_Probes{})
	testing.expect(t, rp.slots[0].forced && rp.slots[1].forced)

	// The stats have the probes' cubes.
	stats: link.Game_Stats
	for m in step_all(f) {
		if s, ok := m.(link.Game_Stats); ok {
			stats = s
		}
	}
	testing.expect_value(t, stats.reflection_memory, render.reflection_probe_memory(rp.params))

	// The probe goes: one None view, then none.
	ecs.remove(&f.world, probe, render.Reflection_Probe)
	views = probe_views(step(f))
	testing.expect_value(t, len(views), 1)
	testing.expect_value(t, views[0], link.Reflection_Probe_View{entity = u64(probe)})
	testing.expect_value(t, len(probe_views(step(f))), 0)
	// Watched again, it sends None again, whatever the last watch sent.
	step(f, 1, link.Unwatch_Entity{u64(probe)})
	views = probe_views(step(f, 1, link.Watch_Entity{u64(probe)}))
	testing.expect_value(t, len(views), 1)
	testing.expect_value(t, views[0].status, link.Reflection_Probe_Status.None)
}

@(test)
hidden_entities_hide_their_descendants :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	w := &f.world
	parent := spawn(f, {})
	child := spawn(f, {})
	other := spawn(f, {})
	ecs.add(w, child, ecs.Parent{parent})

	step(f)
	testing.expect(t, editor_visible(f, other) && editor_visible(f, child))
	step(f, 1, link.Set_Hidden{entities = {u64(parent)}})
	testing.expect(t, !editor_visible(f, parent) && !editor_visible(f, child))
	testing.expect(t, editor_visible(f, other))
	// Without an editor, nothing is hidden.
	step(f, 0)
	testing.expect(t, editor_visible(f, child))
}

@(private = "file")
editor_visible :: proc(f: ^Fixture, entity: ecs.Entity) -> bool {
	return is_visible(visibility(&f.editor, &f.world), entity)
}

@(test)
simulation_says_run_edit_wait_or_hold :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	w := &f.world
	frame := 16 * time.Millisecond

	// Without an editor, the world runs.
	what, dt := simulation(&f.editor, w, frame)
	testing.expect(t, what == .Run && dt == frame)
	// A new editor starts in Edit, where nothing runs until its scene is the world.
	step(f, 1)
	what, _ = simulation(&f.editor, w, frame)
	testing.expect_value(t, what, Simulation.Hold)
	step(f, 1, link.Load_Scene{ticket = 4})
	what, _ = simulation(&f.editor, w, frame)
	testing.expect_value(t, what, Simulation.Edit)
	testing.expect_value(t, f.editor.session.mirror.?.scene, 4)

	step(f, 1, link.Set_Mode{mode = .Play})
	what, dt = simulation(&f.editor, w, frame)
	testing.expect(t, what == .Run && dt == frame)
	testing.expect(t, f.editor.session.mirror == nil)

	// Paused, each step runs one frame of one tick.
	step(f, 1, link.Set_Mode{mode = .Paused}, link.Step_Frame{}, link.Step_Frame{})
	for _ in 0 ..< 2 {
		what, dt = simulation(&f.editor, w, frame)
		testing.expect(t, what == .Run && dt == ecs.tick_length(w))
	}
	what, _ = simulation(&f.editor, w, frame)
	testing.expect_value(t, what, Simulation.Hold)

	// Stop is Edit, and the world is the play world until the editor's scene comes again.
	step(f, 1, link.Set_Mode{mode = .Edit})
	what, _ = simulation(&f.editor, w, frame)
	testing.expect_value(t, what, Simulation.Hold)
}

@(test)
the_edit_phase_waits_for_the_answer_and_ignores_a_stale_ticket :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	w := &f.world
	step(f, 1, link.Load_Scene{ticket = 1})
	m := &f.editor.session.mirror.?
	m.batch = Batch_Sent{3}
	what, _ := simulation(&f.editor, w, 0)
	testing.expect_value(t, what, Simulation.Wait)

	step(f, 1, link.Behaviour_Operations_Answer{ticket = 2, applied = true})
	what, _ = simulation(&f.editor, w, 0)
	testing.expect_value(t, what, Simulation.Wait)

	// A refusal holds the phase for a second, or until the editor's next edit.
	step(f, 1, link.Behaviour_Operations_Answer{ticket = 3, applied = false})
	_, refused := f.editor.session.mirror.?.batch.(Batch_Refused)
	testing.expect(t, refused)
	step(f, 1, link.Apply_Operations{})
	what, _ = simulation(&f.editor, w, 0)
	testing.expect_value(t, what, Simulation.Edit)

	m = &f.editor.session.mirror.?
	m.batch = Batch_Sent{4}
	step(f, 1, link.Behaviour_Operations_Answer{ticket = 4, applied = true})
	what, _ = simulation(&f.editor, w, 0)
	testing.expect_value(t, what, Simulation.Edit)

	// A new scene forgets the edits that went to the old one.
	m = &f.editor.session.mirror.?
	m.batch = Batch_Sent{5}
	step(f, 1, link.Load_Scene{ticket = 2})
	what, _ = simulation(&f.editor, w, 0)
	testing.expect_value(t, what, Simulation.Edit)
}

@(test)
recorded_edits_become_operations_that_apply_to_the_world :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	w := &f.world
	step(f, 1, link.Load_Scene{ticket = 1})
	door := ecs.spawn(w)
	ecs.add(w, door, scene.Scene_Entity{id = 0x10})
	ecs.add(w, door, ecs.TRANSFORM_IDENTITY)
	ecs.add(w, door, Tuned{mode = .Busy})
	moved := ecs.TRANSFORM_IDENTITY
	moved.position = ecs.position_from_meters({0, 3, 0})
	before := ecs.TRANSFORM_IDENTITY
	unchanged := Tuned {
		mode = .Busy,
	}
	// A draft under the door, with a component of its own.
	draft := ecs.spawn(w)
	ecs.add(w, draft, ecs.TRANSFORM_IDENTITY)
	ecs.add(w, draft, ecs.Parent{door})
	ecs.add(w, draft, ecs.LOCAL_TRANSFORM_IDENTITY)
	ecs.add(w, draft, Tuned{inner = {amount = 7}})
	ecs.add(w, draft, ecs.intern(w, "Spoke"))

	edits: script.Edits
	edits.components = make([dynamic]script.Edited_Component, context.temp_allocator)
	edits.list = make([dynamic]script.Edit, context.temp_allocator)
	append(
		&edits.components,
		script.Edited_Component {
			entity = door,
			id = ecs.TRANSFORM_ID,
			before = mem.ptr_to_bytes(&before),
			after = mem.ptr_to_bytes(&moved),
		},
		script.Edited_Component {
			entity = door,
			id = ecs.registry_find_type(&w.registry, Tuned).id,
			before = mem.ptr_to_bytes(&unchanged),
			after = mem.ptr_to_bytes(&unchanged),
		},
	)
	append(
		&edits.list,
		script.Edit_Component{0},
		script.Edit_Component{1},
		script.Edit_Active{door, false},
		script.Edit_Rename{door, "Gate"},
		script.Edit_Spawn{entity = draft},
	)
	ops := operations_of(w, edits, context.temp_allocator)
	// The draft first, then the pose's field, nothing for the write that changed nothing, the active state and the
	// name.
	testing.expect_value(t, len(ops), 4)
	if len(ops) != 4 {
		return
	}
	testing.expect_value(t, ops[0].kind, link.Operation_Kind.Create_Entity)
	testing.expect_value(t, ops[0].created[0].parent, 0x10)
	testing.expect_value(t, ops[0].created[0].name, "Spoke")
	testing.expect_value(t, ops[1].kind, link.Operation_Kind.Set_Field)
	testing.expect_value(t, ops[1].fields[0].name, "position")
	testing.expect_value(t, ops[2].kind, link.Operation_Kind.Set_Active)
	testing.expect_value(t, ops[3].kind, link.Operation_Kind.Rename)
	testing.expect_value(t, ops[3].entity, 0x10)
	testing.expect_value(t, ops[3].name, "Gate")

	// As the editor sends them back, they apply to the world.
	ecs.despawn(w, draft)
	problems := make([dynamic]link.Edit_Problem, context.temp_allocator)
	apply_operations(&f.editor, w, nil, ops, &problems)
	testing.expectf(t, len(problems) == 0, "problems: %v", problems[:])
	testing.expect(t, ecs.get(w, door, ecs.Transform).position == moved.position)
	testing.expect(t, ecs.has(w, door, ecs.Disabled))
	testing.expect_value(t, ecs.name_of(w, door), "Gate")
	made := scene.find(f.editor.scenes, w, 0, ops[0].entity)
	testing.expect(t, made != 0)
	if made != 0 {
		testing.expect_value(t, ecs.get(w, made, Tuned).inner.amount, 7)
		testing.expect_value(t, ecs.name_of(w, made), "Spoke")
		testing.expect_value(t, ecs.get(w, made, ecs.Parent).entity, door)
	}
}

@(test)
the_editors_overlays_and_the_debug_layer_draw_only_while_editing :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	w := &f.world
	render.register_components(&w.registry)
	lamp := ecs.spawn(w)
	ecs.add(w, lamp, ecs.TRANSFORM_IDENTITY)
	ecs.add(w, lamp, render.Point_Light{intensity = 1, range = 2})
	lines: debug.Draw
	debug.init(&lines, context.allocator)
	defer debug.destroy(&lines)

	// Without an editor, the game is not editing, and its debug layer shows.
	testing.expect(t, !editing(&f.editor) && debug_shown(&f.editor))
	// A new editor starts in Edit, where both show.
	step(f, 1, link.Set_Viewport_Settings{settings = {helpers = .All}}, open_viewport(0, .Scene))
	testing.expect(t, editing(&f.editor) && debug_shown(&f.editor))
	draw_helpers(&f.editor, w, &lines)
	testing.expect(t, len(debug.frame_lines(&lines)) > 0, "the helpers drew nothing in Edit")
	debug.end_frame(&lines)

	// Play and Paused show the game's frame alone.
	for mode in ([]link.Set_Mode{{mode = .Play}, {mode = .Paused}}) {
		step(f, 1, mode)
		testing.expectf(t, !editing(&f.editor) && !debug_shown(&f.editor), "overlays in %v", mode)
		draw_helpers(&f.editor, w, &lines)
		testing.expectf(t, len(debug.frame_lines(&lines)) == 0, "the helpers drew in %v", mode)
	}
	// Stop sets Edit, and they are back.
	step(f, 1, link.Set_Mode{mode = .Edit})
	testing.expect(t, editing(&f.editor) && debug_shown(&f.editor))
}

@(test)
game_commands_go_with_the_types_and_return_operations :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	e := spawn(f, {})
	ecs.add(&f.world, e, scene.Scene_Entity{id = 0x51})
	register_command(&f.editor, {
		id = "test.rename",
		label = "Rename",
		tab = "Test",
		group = "Names",
		edits = true,
		procedure = proc(ctx: ^Command_Context) {
			f := (^Fixture)(ctx.user)
			testing.expect_value(f.t, len(ctx.selection), 1)
			for entity in ctx.selection {
				append(
					&ctx.operations,
					link.Operation {
						kind = .Rename,
						entity = scene_id(ctx.world, entity),
						name = "Renamed",
					},
				)
			}
			ctx.message = "renamed"
		},
	})
	f.t = t

	commands: link.Game_Commands
	stats: link.Game_Stats
	for m in step_all(f) {
		#partial switch v in m {
		case link.Game_Commands:
			commands = v
		case link.Game_Stats:
			stats = v
		}
	}
	testing.expect_value(t, len(commands.commands), 1)
	testing.expect_value(t, commands.commands[0].tab, "Test")
	testing.expect_value(t, stats.entities, 1)

	result: link.Game_Command_Result
	for m in step(f, 1, link.Set_Selection{entities = {u64(e)}}, link.Run_Game_Command{id = "test.rename"}) {
		if r, ok := m.(link.Game_Command_Result); ok {
			result = r
		}
	}
	testing.expect_value(t, result.message, "renamed")
	testing.expect_value(t, len(result.operations), 1)
	testing.expect_value(t, result.operations[0].entity, 0x51)
	// The game does not apply them itself: the editor sends them back.
	testing.expect_value(t, ecs.name_of(&f.world, e), "")

	// A code reload forgets the commands, whose procedures were the old DLL's.
	reload(&f.editor, &f.platform)
	testing.expect_value(t, len(f.editor.commands), 0)
}

@(test)
previews_draw_when_what_they_show_changes :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	assets: asset.Assets
	f.platform.file_modified = proc(path: string) -> i64 {return 0}
	// The preview looks for the material's blob to tell an effect, and the cache has none: it says so once, and does
	// not read the disk again in every frame.
	f.platform.file_read = core.file_read
	missing := Counted_Log {
		text = "no blob for",
		next = context.logger,
	}
	context.logger = {count_log, &missing, .Debug, {}}
	asset.init(&assets, &f.platform, asset.loose_cache("missing"))
	f.editor.assets = &assets
	f.platform.gpu_preview_target = proc(id: int, size: [2]u32) -> (gpu.Preview_Target, bool) {
		return {texture = {index = 7, generation = 1}, prefix = "test.preview0.g0", size = size},
			id == 0
	}
	f.platform.gpu_release_preview_target = proc(id: int) {}
	gold := [16]u8 {
		0xf6,
		0xd3,
		0xde,
		0x31,
		0x90,
		0xe2,
		0xdf,
		0xb9,
		0x7d,
		0x68,
		0x34,
		0xed,
		0x51,
		0x01,
		0xc4,
		0xc0,
	}
	step(
		f,
		1,
		link.Open_Preview{id = 0, material = gold},
		link.Preview_Settings {
			id = 0,
			mesh = .Cube,
			pitch = 0.5,
			distance = 3,
			width = 128,
			height = 64,
		},
	)

	descs := previews(&f.editor)
	testing.expect_value(t, len(descs), 1)
	if len(descs) == 1 {
		testing.expect_value(t, descs[0].mesh, render.preview_mesh(.Cube))
		testing.expect_value(t, descs[0].size, [2]u32{128, 64})
		testing.expect_value(t, descs[0].distance, 3)
		testing.expect(t, descs[0].material == format.Guid(gold))
		testing.expect(t, descs[0].data == nil)
	}
	// Until a drawing is complete, the preview draws again; then it stops.
	descs = previews(&f.editor)
	testing.expect_value(t, len(descs), 1)
	descs[0].complete^ = true
	testing.expect_value(t, len(previews(&f.editor)), 0)
	// The editor hears of the target at the next poll.
	targets := 0
	for m in step(f) {
		if target, is_target := m.(link.Preview_Target); is_target {
			targets += 1
			testing.expect_value(t, target.prefix, "test.preview0.g0")
			testing.expect_value(t, target.width, 128)
		}
	}
	testing.expect_value(t, targets, 1)
	// A new camera draws it again, and a closed preview draws no more.
	step(
		f,
		1,
		link.Preview_Settings {
			id = 0,
			mesh = .Cube,
			pitch = 0.2,
			distance = 3,
			width = 128,
			height = 64,
		},
	)
	testing.expect_value(t, len(previews(&f.editor)), 1)
	step(f, 1, link.Close_Preview{id = 0})
	testing.expect_value(t, len(previews(&f.editor)), 0)
	testing.expect_value(t, missing.count, 1)
}

// A fume opens in a preview of its own kind, which the renderer draws as an effect's preview with the fume in place of
// the particles, and which plays: it draws again in every frame, also once a drawing is complete. Another asset on the
// open preview gives back what the renderer kept for the old one, its fume's clock with its posed mesh, which stands
// for it here, and the same asset again, as when the host links again, keeps it.
@(test)
a_fume_opens_in_a_preview_that_plays :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	cache, err := os.make_directory_temp("", "editor_fume_preview_test_*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		os.remove_all(cache)
		delete(cache)
	}
	f.platform.file_read = core.file_read
	f.platform.file_modified = core.file_modified
	f.platform.asset_allocator = runtime.heap_allocator()
	assets: asset.Assets
	asset.init(&assets, &f.platform, asset.loose_cache(cache))
	defer asset.destroy(&assets)
	f.editor.assets = &assets
	f.platform.gpu_preview_target = proc(id: int, size: [2]u32) -> (gpu.Preview_Target, bool) {
		return {texture = {index = 7, generation = 1}, prefix = "test.preview1.g0", size = size},
			true
	}
	f.platform.gpu_release_preview_target = proc(id: int) {}
	fume := format.Guid {
		0  = 0x46,
		15 = 0x21,
	}
	other := fume
	other[15] = 0x22
	for guid in ([]format.Guid{fume, other}) {
		blob := format.fume_write(
			{
				guid = guid,
				key = 1,
				rate = 30,
				voxel = 0.0625,
				source_path = "game/fumes/puff.fume",
			},
			context.temp_allocator,
		)
		buffer: [32]u8
		testing.expect(
			t,
			os.write_entire_file(
				fmt.tprintf("%s/%s.blob", cache, format.guid_format(guid, &buffer)),
				blob,
			) ==
			nil,
		)
	}
	step(
		f,
		1,
		link.Open_Preview{id = 1, material = ([16]u8)(fume)},
		link.Preview_Settings {
			id = 1,
			mesh = .Plane,
			pitch = 0.3,
			distance = 4,
			width = 96,
			height = 64,
		},
	)
	for _ in 0 ..< 2 {
		descs := previews(&f.editor)
		testing.expect_value(t, len(descs), 1)
		if len(descs) != 1 {
			return
		}
		testing.expect(t, descs[0].fume && !descs[0].effect && !descs[0].animated)
		testing.expect(t, descs[0].material == fume)
		testing.expect_value(t, descs[0].id, 1)
		descs[0].complete^ = true
	}
	testing.expect_value(t, f.editor.session.previews[1].kind, Preview_Kind.Fume)

	f.platform.gpu_destroy_buffer = proc(buffer: gpu.Buffer) {}
	f.renderer = new(render.Renderer)
	f.renderer.platform = &f.platform
	f.editor.renderer = f.renderer
	f.renderer.previews.skins.instances[1] = {}
	step(f, 1, link.Open_Preview{id = 1, material = ([16]u8)(fume)})
	testing.expect(
		t,
		1 in f.renderer.previews.skins.instances,
		"the same asset released the preview",
	)
	step(f, 1, link.Open_Preview{id = 1, material = ([16]u8)(other)})
	testing.expect(
		t,
		1 not_in f.renderer.previews.skins.instances,
		"another asset kept what the renderer kept for the old one",
	)
	delete(f.renderer.previews.skins.instances)
	f.renderer.previews.skins.instances = nil
}

// Counted_Log counts the log's messages that contain a text, such as the asset runtime's "no blob for" of a blob that
// is not cooked, and passes every other message to the test's logger, through which the test's expectations fail.
@(private)
Counted_Log :: struct {
	text:  string,
	count: int,
	next:  log.Logger,
}

@(private)
count_log :: proc(
	data: rawptr,
	level: log.Level,
	text: string,
	options: log.Options,
	location: runtime.Source_Code_Location,
) {
	m := (^Counted_Log)(data)
	if strings.contains(text, m.text) {
		m.count += 1
	} else if level >= m.next.lowest_level {
		m.next.procedure(m.next.data, level, text, options, location)
	}
}

@(test)
the_viewports_settings_reach_the_frame_while_an_editor_is_linked :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)

	step(f)
	testing.expect_value(t, render_overrides(&f.editor, 0), Render_Overrides{})
	step(
		f,
		1,
		link.Set_Viewport_Settings {
			settings = {
				debug_view = .Normals,
				no_bloom = true,
				no_shadows = true,
				exposure_offset = -1.5,
				shading_stats = true,
			},
		},
	)
	o := render_overrides(&f.editor, 0)
	testing.expect_value(t, o.debug_view, render.Debug_View.Normals)
	testing.expect_value(t, o.disable, render.Features{.Bloom, .Shadows})
	testing.expect_value(t, o.exposure_offset, -1.5)
	testing.expect(t, o.shading_stats)
	// Without an editor, the frame is the game's own.
	step(f, 0)
	testing.expect_value(t, render_overrides(&f.editor, 0), Render_Overrides{})
}

@(test)
the_viewports_quality_replaces_the_games_where_it_chooses :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	// A Renderer is too large for the stack.
	renderer := new(render.Renderer)
	defer free(renderer)
	renderer.caps = {
		upscalers = {.Fsr},
	}
	renderer.quality = render.preset_quality(.High, renderer.caps)
	renderer.quality.aa, renderer.quality.render_scale = .Smaa, 0.75

	step(f)
	_, ok := viewport_quality(&f.editor, renderer.quality, renderer.caps, 0)
	testing.expect(t, !ok, "the viewport keeps the game's quality")
	// A preset sets the features, and the anti-aliasing and the render scale stay the game's.
	step(f, 1, link.Set_Viewport_Settings{settings = {quality_preset = .Low}})
	q: render.Quality
	q, ok = viewport_quality(&f.editor, renderer.quality, renderer.caps, 0)
	testing.expect(t, ok)
	testing.expect_value(t, q.shadows.level, render.Quality_Level.Low)
	testing.expect_value(t, q.aa, render.Aa_Technique.Smaa)
	testing.expect_value(t, q.render_scale, 0.75)
	step(f, 1, link.Set_Viewport_Settings{settings = {anti_aliasing = .Fsr, render_scale = 0.5}})
	q, ok = viewport_quality(&f.editor, renderer.quality, renderer.caps, 0)
	testing.expect(t, ok)
	testing.expect_value(t, q.shadows.level, render.Quality_Level.High)
	testing.expect_value(t, q.aa, render.Aa_Technique.Fsr)
	testing.expect_value(t, q.render_scale, 0.5)
	// The device limits it: without FSR, temporal AA.
	renderer.caps = {}
	q, _ = viewport_quality(&f.editor, renderer.quality, renderer.caps, 0)
	testing.expect_value(t, q.aa, render.Aa_Technique.Taa)
	// The global illumination's technique replaces the game's, at its level, and the device limits it too: without
	// Ray_Query, the split cascades are the screen cascades.
	renderer.caps = {
		ray_query = true,
	}
	step(f, 1, link.Set_Viewport_Settings{settings = {global_illumination = .Voxel_Cones}})
	q, ok = viewport_quality(&f.editor, renderer.quality, renderer.caps, 0)
	testing.expect(t, ok)
	testing.expect_value(t, q.gi.technique, render.Gi_Technique.Voxel_Cones)
	testing.expect_value(t, q.gi.level, render.Quality_Level.High)
	testing.expect_value(t, q.aa, render.Aa_Technique.Smaa)
	step(
		f,
		1,
		link.Set_Viewport_Settings {
			settings = {quality_preset = .Low, global_illumination = .Split_Cascades},
		},
	)
	q, _ = viewport_quality(&f.editor, renderer.quality, renderer.caps, 0)
	testing.expect_value(t, q.gi, render.Gi_Quality{technique = .Split_Cascades, level = .Low})
	step(f, 1, link.Set_Viewport_Settings{settings = {global_illumination = .Restir}})
	q, _ = viewport_quality(&f.editor, renderer.quality, renderer.caps, 0)
	testing.expect_value(t, q.gi.technique, render.Gi_Technique.Restir)
	renderer.caps = {}
	q, _ = viewport_quality(&f.editor, renderer.quality, renderer.caps, 0)
	testing.expect_value(t, q.gi.technique, render.Gi_Technique.Screen_Cascades)
	step(f, 1, link.Set_Viewport_Settings{settings = {global_illumination = .Off}})
	q, _ = viewport_quality(&f.editor, renderer.quality, renderer.caps, 0)
	testing.expect_value(t, q.gi.technique, render.Gi_Technique.Off)
	// The denoiser replaces the game's; a device without it takes the technique's own filter.
	step(f, 1, link.Set_Viewport_Settings{settings = {denoiser = .Relax}})
	q, ok = viewport_quality(&f.editor, renderer.quality, {denoisers = {.Relax}}, 0)
	testing.expect(t, ok)
	testing.expect_value(t, q.denoiser, render.Denoiser_Technique.Relax)
	q, _ = viewport_quality(&f.editor, renderer.quality, renderer.caps, 0)
	testing.expect_value(t, q.denoiser, render.Denoiser_Technique.Engine)
	// The reflections' technique and level each replace the game's, or the preset's, on their own; without Ray_Query,
	// the traced reflections are the screen-space ones.
	game := renderer.quality.reflections
	step(f, 1, link.Set_Viewport_Settings{settings = {reflections = .Probes}})
	q, ok = viewport_quality(&f.editor, renderer.quality, renderer.caps, 0)
	testing.expect(t, ok)
	testing.expect_value(
		t,
		q.reflections,
		render.Reflection_Quality{technique = .Probes, level = game.level},
	)
	step(f, 1, link.Set_Viewport_Settings{settings = {reflections_level = .Ultra}})
	q, ok = viewport_quality(&f.editor, renderer.quality, renderer.caps, 0)
	testing.expect(t, ok)
	testing.expect_value(
		t,
		q.reflections,
		render.Reflection_Quality{technique = game.technique, level = .Ultra},
	)
	step(
		f,
		1,
		link.Set_Viewport_Settings {
			settings = {
				quality_preset = .Ultra,
				reflections = .Ray_Traced,
				reflections_level = .Low,
			},
		},
	)
	q, _ = viewport_quality(&f.editor, renderer.quality, renderer.caps, 0)
	testing.expect_value(
		t,
		q.reflections,
		render.Reflection_Quality{technique = .Screen, level = .Low},
	)
	renderer.caps = {
		ray_query = true,
	}
	q, _ = viewport_quality(&f.editor, renderer.quality, renderer.caps, 0)
	testing.expect_value(t, q.reflections.technique, render.Reflection_Technique.Ray_Traced)
	step(f, 1, link.Set_Viewport_Settings{settings = {reflections = .Off}})
	q, _ = viewport_quality(&f.editor, renderer.quality, renderer.caps, 0)
	testing.expect_value(t, q.reflections.technique, render.Reflection_Technique.Off)
	step(f, 0)
	_, ok = viewport_quality(&f.editor, renderer.quality, renderer.caps, 0)
	testing.expect(t, !ok, "without an editor, the game's quality")
}
// A fake GPU for the live meshes' residency, whose transfers are done at once.
@(private = "file")
live_buffers: int

@(test)
live_meshes_bake_and_draw_in_place_of_their_assets :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	live_buffers = 0
	// Letting go of a live mesh loads its asset, which reads a file.
	f.platform.file_read = core.file_read
	f.platform.file_modified = core.file_modified
	f.platform.asset_allocator = runtime.heap_allocator()
	f.platform.gpu_create_buffer = proc(desc: gpu.Buffer_Desc, data: []byte) -> gpu.Buffer {
		live_buffers += 1
		return transmute(gpu.Buffer)[2]u32{u32(live_buffers), 1}
	}
	f.platform.gpu_destroy_buffer = proc(buffer: gpu.Buffer) {
		if buffer != {} {
			live_buffers -= 1
		}
	}
	f.platform.gpu_stream_buffer = proc(
		buffer: gpu.Buffer,
		offset: u32,
		data: []byte,
	) -> gpu.Transfer {return 1}
	f.platform.gpu_transfer_done = proc(transfer: gpu.Transfer) -> bool {return true}
	assets: asset.Assets
	asset.init(&assets, &f.platform, asset.loose_cache("missing"))
	defer asset.destroy(&assets)
	residency := new(render.Residency)
	defer free(residency)
	render.residency_init(residency, &f.platform, &assets)
	defer render.residency_destroy(residency)
	f.editor.residency = residency
	// The residency goes before the editor does.
	defer f.editor.residency = nil

	box, _, parsed := format.mesh_text_parse(LIVE_BOX, context.temp_allocator)
	testing.expect(t, parsed)
	guid := format.guid_parse("3b7f2c9e4d1a4f6b8c0d2e4f6a8b0c1d") or_else {}

	// A Live_Mesh bakes as the cooker does and streams in place of the asset, which is not even cooked.
	step(f, 1, live_message(guid, box, context.temp_allocator))
	testing.expect(t, render.is_live(residency, guid))
	testing.expect_value(t, len(f.editor.session.live_meshes), 1)
	render.residency_update(residency)
	mesh, ready := render.resident_mesh(residency, guid)
	testing.expect(t, ready)
	testing.expect_value(t, mesh.vertex_count, 24)
	testing.expect_value(t, mesh.index_count, 36)
	testing.expect_value(t, mesh.index_format, gpu.Index_Format.U16)
	testing.expect_value(t, mesh.submesh_count, 1)
	testing.expect_value(t, mesh.submeshes[0].meshlet_count, 1)
	testing.expect_value(t, mesh.bounds.max, [3]f32{1, 1, 1})
	testing.expect_value(t, live_buffers, 6)

	// A drag's step moves the vertices, and the mesh bakes again where they are.
	positions := make([]f32, 24, context.temp_allocator)
	for v, i in box.vertices {
		positions[i * 3], positions[i * 3 + 1], positions[i * 3 + 2] = v.x * 2, v.y * 2, v.z * 2
	}
	step(f, 1, link.Live_Mesh_Vertices{guid = ([16]u8)(guid), positions = positions})
	render.residency_update(residency)
	mesh, _ = render.resident_mesh(residency, guid)
	testing.expect_value(t, mesh.bounds.max, [3]f32{2, 2, 2})
	testing.expect_value(t, live_buffers, 6)
	// A step of the wrong count is refused.
	context.logger = testlog.expected_errors()
	step(f, 1, link.Live_Mesh_Vertices{guid = ([16]u8)(guid), positions = positions[:6]})
	render.residency_update(residency)
	mesh, _ = render.resident_mesh(residency, guid)
	testing.expect_value(t, mesh.bounds.max, [3]f32{2, 2, 2})

	// Letting go leaves the asset, which is not cooked, so nothing draws.
	step(f, 1, link.Release_Live_Mesh{guid = ([16]u8)(guid)})
	testing.expect(t, !render.is_live(residency, guid))
	testing.expect_value(t, len(f.editor.session.live_meshes), 0)
	render.residency_update(residency)
	_, ready = render.resident_mesh(residency, guid)
	testing.expect(t, !ready)

	// A new editor's connection drops what the old one sent.
	step(f, 1, live_message(guid, box, context.temp_allocator))
	testing.expect(t, render.is_live(residency, guid))
	step(f, 2)
	testing.expect(t, !render.is_live(residency, guid))
	testing.expect_value(t, len(f.editor.session.live_meshes), 0)
}

@(test)
a_live_blob_is_the_cookers_mesh_without_its_levels :: proc(t: ^testing.T) {
	box, _, parsed := format.mesh_text_parse(LIVE_BOX, context.temp_allocator)
	testing.expect(t, parsed)
	guid := format.guid_parse("3b7f2c9e4d1a4f6b8c0d2e4f6a8b0c1d") or_else {}
	blob, problems, _ := live_blob(guid, box, context.temp_allocator)
	testing.expect_value(t, len(problems), 0)
	view, ok := format.mesh_view(blob)
	testing.expect(t, ok)
	if !ok {
		return
	}
	testing.expect_value(t, view.header.guid, guid)
	testing.expect_value(t, view.vertex_count, 24)
	testing.expect_value(t, view.index_count, 36)
	testing.expect_value(t, view.flags, format.Mesh_Flags{})
	submeshes := format.mesh_submeshes(blob, view)
	testing.expect_value(t, len(submeshes), 1)
	meshlets := format.mesh_meshlets(blob, view)
	testing.expect_value(t, len(meshlets), 1)
	testing.expect(
		t,
		meshlets[0].depth == 0 && meshlets[0].error == 0 && meshlets[0].cone_cutoff == 127,
	)
	testing.expect_value(t, view.bounds.center, [3]f32{0.5, 0.5, 0.5})

	// A mesh with no faces that bake gives no blob, with the faces' problems.
	bad := box
	bad.faces = {{slot = 0, corners = {0, 1, 1}, mapping = box.faces[0].mapping, line = 0}}
	blob, problems, _ = live_blob(guid, bad, context.temp_allocator)
	testing.expect(t, blob == nil)
	testing.expect_value(t, len(problems), 1)
}

@(test)
the_mesh_overlay_draws_edges_vertices_fills_and_the_grid :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	box, _, parsed := format.mesh_text_parse(LIVE_BOX, context.temp_allocator)
	testing.expect(t, parsed)
	guid := format.guid_parse("3b7f2c9e4d1a4f6b8c0d2e4f6a8b0c1d") or_else {}
	entity := ecs.spawn(&f.world)
	ecs.add(&f.world, entity, ecs.TRANSFORM_IDENTITY)
	view := render.View {
		position   = {{0, 0, -5 * (1 << 24)}},
		rotation   = 1,
		projection = render.Perspective{1, 0.05},
	}
	count :: proc(f: ^Fixture, view: render.View) -> int {
		vertices := make([dynamic]Gizmo_Vertex, context.temp_allocator)
		mesh_overlay_vertices(&f.editor, &f.world, view, 900, &vertices)
		return len(vertices)
	}

	// Without a live mesh, or with an inactive overlay, nothing draws.
	overlay := link.Mesh_Overlay {
		active  = true,
		element = .Edges,
		meshes  = {
			{guid = ([16]u8)(guid), entity = u64(entity), hovered_vertex = -1, hovered_face = -1},
		},
	}
	step(f, 1, overlay)
	testing.expect_value(t, count(f, view), 0)
	step(f, 1, live_message(guid, box, context.temp_allocator))
	// The box's twelve edges, each a ribbon of two triangles.
	edges := count(f, view)
	testing.expect_value(t, edges, 12 * 6)
	// In the vertices kind, eight squares of two triangles more.
	overlay.element = .Vertices
	step(f, 1, overlay)
	testing.expect_value(t, count(f, view), edges + 8 * 6)
	// In the faces kind, a selected face fills with its two triangles, and a hovered one too.
	overlay.element = .Faces
	overlay.meshes[0].selected_faces = {1}
	overlay.meshes[0].hovered_face = 2
	step(f, 1, overlay)
	testing.expect_value(t, count(f, view), edges + 2 * 3 + 2 * 3)
	// The grid is 81 lines each way, and two marks are two squares.
	overlay.grid, overlay.grid_size = true, 0.25
	overlay.meshes[0].marks = {0, 0, 0, 1, 1, 1}
	step(f, 1, overlay)
	testing.expect_value(t, count(f, view), edges + 12 + 81 * 2 * 6 + 2 * 6)
	// Off again, and gone with a new connection.
	step(f, 1, link.Mesh_Overlay{})
	testing.expect_value(t, count(f, view), 0)
	step(f, 1, overlay)
	testing.expect(t, f.editor.session.mesh_overlay.active)
	step(f, 2)
	testing.expect(t, !f.editor.session.mesh_overlay.active)
}

// Viewports (see docs/editor/viewport.md#views): a scene view draws from its own camera and the Game view from the game's,
// each into a target of its own while it is open, and each viewport has its own gizmo, settings and picks.

// The backend's targets for the viewports, by the test: each id's generation, whether its reader is still reading it, and
// what was released.
@(private = "file")
Viewport_Targets :: struct {
	generation: [gpu.MAX_VIEWPORT_TARGETS]u32,
	busy:       [gpu.MAX_VIEWPORT_TARGETS]bool,
	released:   [gpu.MAX_VIEWPORT_TARGETS]int,
}

// A copy for each test, as the tests run on threads of their own.
@(private = "file", thread_local)
targets: Viewport_Targets

@(private = "file")
with_targets :: proc(f: ^Fixture) {
	targets = {}
	f.platform.gpu_viewport_target = proc(id: int, size: [2]u32) -> (gpu.Preview_Target, bool) {
		return {
				texture = {index = u32(20 + id), generation = 1},
				prefix = "test.viewport",
				generation = targets.generation[id],
				size = size,
			},
			!targets.busy[id]
	}
	f.platform.gpu_release_viewport_target = proc(id: int) {
		targets.released[id] += 1
	}
}

// The GPU objects that the renderer's view states made and freed.
@(private = "file")
View_Objects :: struct {
	made:  int,
	freed: int,
}

@(private = "file", thread_local)
objects: View_Objects

// with_renderer gives the editor a renderer that makes the view states of the viewports, over a platform that counts their
// GPU objects. A Renderer is too large for the stack.
@(private = "file")
with_renderer :: proc(f: ^Fixture) {
	objects = {}
	f.renderer = new(render.Renderer)
	f.renderer.platform = &f.platform
	f.renderer.caps = {
		upscalers = {.Fsr},
	}
	f.renderer.quality = render.preset_quality(.High, f.renderer.caps)
	f.renderer.quality.aa, f.renderer.quality.render_scale = .Smaa, 0.75
	f.platform.gpu_create_buffer = proc(desc: gpu.Buffer_Desc, data: []byte) -> gpu.Buffer {
		objects.made += 1
		return {index = u32(objects.made), generation = 1}
	}
	f.platform.gpu_destroy_buffer = proc(buffer: gpu.Buffer) {
		if buffer != {} {
			objects.freed += 1
		}
	}
	f.platform.gpu_destroy_texture = proc(_: gpu.Texture) {}
	f.platform.gpu_destroy_sampler = proc(_: gpu.Sampler) {}
	f.platform.gpu_destroy_accel = proc(_: gpu.Accel_Struct) {}
	f.platform.gpu_destroy_upscaler = proc(_: gpu.Upscaler) {}
	f.platform.gpu_destroy_pipeline = proc(_: gpu.Pipeline) {}
	f.editor.renderer = f.renderer
}

@(private = "file")
viewport_camera :: proc(viewport: u32, x: i64) -> link.Editor_Camera {
	return {
		viewport = viewport,
		position = {x, 0, 0},
		rotation = {0, 0, 0, 1},
		vertical_fov = 1,
		near = 0.05,
	}
}

@(private = "file")
open_viewport :: proc(
	viewport: u32,
	kind: link.Viewport_Kind,
	width := i32(64),
	height := i32(64),
) -> link.Open_Viewport {
	return {viewport = viewport, kind = kind, width = width, height = height}
}

// expect_viewports expects the viewports that a frame draws, by number, in this order.
@(private = "file")
expect_viewports :: proc(
	t: ^testing.T,
	views: []Frame_Viewport,
	want: ..int,
	loc := #caller_location,
) {
	got := make([dynamic]int, context.temp_allocator)
	for v in views {
		append(&got, v.viewport)
	}
	testing.expectf(
		t,
		slice.equal(got[:], want),
		"the frame draws viewports %v, want %v",
		got[:],
		want,
		loc = loc,
	)
}

@(test)
viewports_of_both_kinds_open_resize_and_close :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	with_targets(f)
	with_renderer(f)
	step(f, 1, viewport_camera(1, 5 << 24))
	testing.expect_value(t, len(frame_viewports(&f.editor, &f.world)), 0)

	// A scene view and the Game view, each with the target of its own number.
	step(f, 1, open_viewport(1, .Scene, 640, 360), open_viewport(2, .Game, 320, 180))
	views := frame_viewports(&f.editor, &f.world)
	testing.expect_value(t, len(views), 2)
	if len(views) == 2 {
		// The Game view is the frame's own view, so it is first.
		testing.expect_value(t, views[0].viewport, 2)
		testing.expect_value(t, views[0].kind, link.Viewport_Kind.Game)
		testing.expect_value(t, views[0].size, [2]u32{320, 180})
		testing.expect_value(t, views[0].target, gpu.Texture{index = 22, generation = 1})
		testing.expect(t, views[0].view == nil, "the Game view has the game's camera")
		testing.expect_value(t, views[1].viewport, 1)
		testing.expect_value(t, views[1].kind, link.Viewport_Kind.Scene)
		testing.expect_value(t, views[1].size, [2]u32{640, 360})
		testing.expect_value(t, views[1].target, gpu.Texture{index = 21, generation = 1})
		camera, has_camera := views[1].view.?
		testing.expect(t, has_camera)
		testing.expect_value(t, camera.position.raw.x, 5 << 24)
		testing.expect(
			t,
			views[0].state != nil && views[1].state != nil && views[0].state != views[1].state,
			"each viewport has a state of its own",
		)
	}

	// The editor hears of each target once, and of a new generation when the backend makes one, as a new size does.
	told := [MAX_VIEWPORTS]int{}
	for m in step(f, 1) {
		if target, is_target := m.(link.Viewport_Target); is_target {
			told[target.viewport] += 1
			testing.expect_value(t, target.prefix, "test.viewport")
		}
	}
	testing.expect_value(t, told, [MAX_VIEWPORTS]int{0, 1, 1, 0, 0})
	frame_viewports(&f.editor, &f.world)
	for m in step(f, 1) {
		_, is_target := m.(link.Viewport_Target)
		testing.expect(t, !is_target)
	}
	targets.generation[1] = 1
	step(f, 1, open_viewport(1, .Scene, 800, 600))
	views = frame_viewports(&f.editor, &f.world)
	testing.expect_value(t, len(views), 2)
	if len(views) == 2 {
		testing.expect_value(t, views[1].size, [2]u32{800, 600})
	}
	generation: Maybe(u32)
	for m in step(f, 1) {
		if target, is_target := m.(link.Viewport_Target); is_target {
			testing.expect_value(t, target.viewport, 1)
			generation = target.generation
		}
	}
	testing.expect_value(t, generation, 1)

	// A side beyond the largest is clamped, and a size of nothing is a pixel.
	step(f, 1, open_viewport(3, .Game, gpu.MAX_VIEWPORT_SIZE + 5, 0))
	views = frame_viewports(&f.editor, &f.world)
	testing.expect_value(t, len(views), 3)
	for v in views {
		if v.viewport == 3 {
			testing.expect_value(t, v.size, [2]u32{gpu.MAX_VIEWPORT_SIZE, 1})
		}
	}

	// Closing a viewport ends its drawing, releases its target and frees its state, and nothing else's.
	freed := objects.freed
	step(f, 1, link.Close_Viewport{viewport = 1})
	expect_viewports(t, frame_viewports(&f.editor, &f.world)[:], 2, 3)
	testing.expect_value(t, targets.released, [gpu.MAX_VIEWPORT_TARGETS]int{0, 1, 0, 0, 0})
	testing.expect_value(t, objects.freed, freed + 1)
	// A viewport that is not open, and one that is not there, close nothing.
	step(
		f,
		1,
		link.Close_Viewport{viewport = 1},
		link.Close_Viewport{viewport = 0},
		link.Close_Viewport{viewport = 9},
	)
	testing.expect_value(t, targets.released, [gpu.MAX_VIEWPORT_TARGETS]int{0, 1, 0, 0, 0})
	testing.expect_value(t, objects.freed, freed + 1)

	// A new editor's session has none of the old one's viewports: their targets go, and so do their states.
	step(f, 2)
	testing.expect_value(t, targets.released, [gpu.MAX_VIEWPORT_TARGETS]int{0, 1, 1, 1, 0})
	testing.expect_value(t, objects.freed, objects.made)
	testing.expect_value(t, len(frame_viewports(&f.editor, &f.world)), 0)
}

@(test)
a_scene_view_needs_a_camera_and_the_game_view_does_not :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	with_targets(f)
	with_renderer(f)

	// Open without a camera, and a camera without being open, draw nothing; the Game view draws from the game's camera.
	step(f, 1, open_viewport(0, .Scene), viewport_camera(2, 7), open_viewport(3, .Game))
	views := frame_viewports(&f.editor, &f.world)
	expect_viewports(t, views, 3)
	step(f, 1, viewport_camera(0, 0))
	expect_viewports(t, frame_viewports(&f.editor, &f.world), 3, 0)

	// The camera is a scene view's: the Game view stores the editor's messages for it, and draws without them.
	step(f, 1, viewport_camera(3, 9), link.Gizmo_State{viewport = 3, kind = .Scale, size = 2})
	views = frame_viewports(&f.editor, &f.world)
	testing.expect(t, len(views) == 2 && views[0].view == nil)
	testing.expect_value(t, f.editor.session.view.viewports[3].gizmo.kind, link.Gizmo_Kind.Scale)

	// The editor's cameras draw in every mode, so in Play the scene views show the game from outside.
	for mode in ([]link.Editor_Mode{.Play, .Paused, .Edit}) {
		step(f, 1, link.Set_Mode{mode = mode})
		expect_viewports(t, frame_viewports(&f.editor, &f.world), 3, 0)
	}

	// A viewport of another kind is another camera, with a state of its own.
	freed := objects.freed
	step(f, 1, open_viewport(0, .Game))
	testing.expect_value(t, objects.freed, freed + 1)
	views = frame_viewports(&f.editor, &f.world)
	expect_viewports(t, views, 0, 3)
	testing.expect(t, views[0].view == nil)
}

@(test)
the_first_viewport_that_draws_is_the_frames_own_and_the_others_follow :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	with_targets(f)
	with_renderer(f)
	step(f, 1, viewport_camera(0, 0), viewport_camera(1, 0), viewport_camera(3, 0))

	// Scene views alone are in viewport order, the first one being the frame's own.
	step(f, 1, open_viewport(3, .Scene), open_viewport(1, .Scene))
	expect_viewports(t, frame_viewports(&f.editor, &f.world), 1, 3)
	// The Game view takes the role, as the view model and the particles' collisions are the game camera's; the others keep
	// their order.
	step(f, 1, open_viewport(2, .Game), open_viewport(0, .Scene))
	expect_viewports(t, frame_viewports(&f.editor, &f.world), 2, 0, 1, 3)
	// The Game view with the lowest number, when there are two.
	step(f, 1, open_viewport(3, .Game))
	expect_viewports(t, frame_viewports(&f.editor, &f.world), 2, 0, 1, 3)
	step(f, 1, link.Close_Viewport{viewport = 2})
	expect_viewports(t, frame_viewports(&f.editor, &f.world), 3, 0, 1)
	step(f, 1, link.Close_Viewport{viewport = 3})
	expect_viewports(t, frame_viewports(&f.editor, &f.world), 0, 1)

	// A viewport whose target the editor still reads skips the frame, and the next one is the frame's own.
	targets.busy[0] = true
	expect_viewports(t, frame_viewports(&f.editor, &f.world), 1)
	targets.busy[0] = false
	expect_viewports(t, frame_viewports(&f.editor, &f.world), 0, 1)

	// No linked editor, and no renderer, draw no viewport: the game draws its own camera into the frame target.
	f.editor.renderer = nil
	testing.expect_value(t, len(frame_viewports(&f.editor, &f.world)), 0)
	f.editor.renderer = f.renderer
	step(f, 0)
	testing.expect_value(t, len(frame_viewports(&f.editor, &f.world)), 0)
}

@(test)
a_viewport_keeps_its_view_state_while_the_others_open_and_close :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	with_targets(f)
	with_renderer(f)
	step(
		f,
		1,
		viewport_camera(0, 0),
		viewport_camera(1, 0),
		open_viewport(0, .Scene),
		open_viewport(1, .Scene),
	)

	views := frame_viewports(&f.editor, &f.world)
	testing.expect_value(t, len(views), 2)
	first, second := views[0].state, views[1].state
	testing.expect_value(t, objects.made, 2)

	// The states are made once, when a viewport first draws, and last while it is open, whichever viewport is the frame's own.
	step(f, 1, open_viewport(2, .Game))
	views = frame_viewports(&f.editor, &f.world)
	expect_viewports(t, views, 2, 0, 1)
	testing.expect(
		t,
		views[1].state == first && views[2].state == second,
		"a state moved when another viewport opened",
	)
	step(f, 1, link.Close_Viewport{viewport = 2})
	views = frame_viewports(&f.editor, &f.world)
	testing.expect(
		t,
		views[0].state == first && views[1].state == second,
		"a state moved when another viewport closed",
	)
	testing.expect_value(t, objects.made, 3)
	testing.expect_value(t, objects.freed, 1)

	// A viewport that the editor still reads skips a frame and keeps its state.
	targets.busy[1] = true
	testing.expect_value(t, len(frame_viewports(&f.editor, &f.world)), 1)
	targets.busy[1] = false
	views = frame_viewports(&f.editor, &f.world)
	testing.expect(t, views[1].state == second)
	testing.expect_value(t, objects.made, 3)

	// Closed and open again, it starts anew; the end of the session frees the rest.
	step(f, 1, link.Close_Viewport{viewport = 0}, open_viewport(0, .Scene))
	views = frame_viewports(&f.editor, &f.world)
	testing.expect_value(t, objects.made, 4)
	testing.expect_value(t, objects.freed, 2)
	destroy(&f.editor)
	testing.expect_value(t, objects.freed, objects.made)
	// The fixture's teardown destroys an editor that is destroyed already.
	init(&f.editor, &f.platform, nil)
}

@(test)
each_viewport_has_its_own_gizmo_handles_and_settings :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	step(
		f,
		1,
		link.Gizmo_State{viewport = 0, kind = .Translate, size = 1},
		link.Gizmo_State{viewport = 2, kind = .Rotate, size = 4},
		link.Box_Handles{viewport = 2, size = 0.5, handles = {{kind = .Influence}}},
		link.Set_Viewport_Settings {
			viewport = 0,
			settings = {debug_view = .Albedo, show_icons = true},
		},
		link.Set_Viewport_Settings {
			viewport = 2,
			settings = {debug_view = .Normals, no_fog = true},
		},
		// A viewport that the game does not have is dropped.
		link.Gizmo_State{viewport = MAX_VIEWPORTS, kind = .Scale},
	)
	viewports := &f.editor.session.view.viewports

	testing.expect_value(t, viewports[0].gizmo.kind, link.Gizmo_Kind.Translate)
	testing.expect_value(t, viewports[2].gizmo.size, 4)
	testing.expect_value(t, viewports[1].gizmo.kind, link.Gizmo_Kind.None)
	testing.expect_value(t, len(viewports[0].handles), 0)
	testing.expect_value(t, len(viewports[2].handles), 1)
	testing.expect_value(t, render_overrides(&f.editor, 0).debug_view, render.Debug_View.Albedo)
	testing.expect_value(t, render_overrides(&f.editor, 2).debug_view, render.Debug_View.Normals)
	testing.expect(t, .Fog in render_overrides(&f.editor, 2).disable)
	testing.expect(t, .Fog not_in render_overrides(&f.editor, 0).disable)
	testing.expect(t, icons_shown(&f.editor, 0))
	testing.expect(t, !icons_shown(&f.editor, 2))
	// No such viewport, no overrides.
	testing.expect_value(t, render_overrides(&f.editor, MAX_VIEWPORTS), Render_Overrides{})
	testing.expect_value(t, render_overrides(&f.editor, -1), Render_Overrides{})
}

// The game's frame, as the game describes it. Its hooks have data of their own, and every view of the frame runs them.
@(private = "file")
Game_Frame :: struct {
	data:    i32,
	hidden:  [1]u32,
	skins:   [1]render.Skin_Pose,
	extra:   [1]render.Extra_View,
	quality: render.Quality,
}

@(private = "file")
game_hook :: proc(_: ^render.Frame) {}

@(private = "file")
game_ui :: proc(_: ^render.Frame) {}

@(private = "file")
game_debug :: proc(_: ^render.Frame) {}

@(private = "file")
game_desc :: proc(g: ^Game_Frame, settings: ^render.Frame_Settings = nil) -> render.Frame_Desc {
	return {
		view = {rotation = 1, projection = render.Perspective{2, 0.5}},
		size = {1280, 720},
		settings = settings,
		disable = {.Bloom},
		exposure_offset = 0.5,
		hooks = {data = &g.data, before_world = game_hook, ui = game_ui, debug = game_debug},
		delta = 0.25,
		skins = g.skins[:],
	}
}

@(test)
without_an_editor_the_frame_is_the_games_as_it_is :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	with_targets(f)
	with_renderer(f)
	g: Game_Frame
	g.hidden = {0b11}
	desc := game_desc(&g)
	desc.hidden = g.hidden[:]
	// No editor is linked, whatever the viewports a past one opened.
	step(f, 0)
	out := plan_frame(&f.editor, &f.world, desc, nil, f.renderer.quality, f.renderer.caps)
	testing.expect_value(t, out.view, desc.view)
	testing.expect_value(t, out.size, desc.size)
	testing.expect_value(t, out.target, gpu.Texture{})
	testing.expect(t, out.state == nil && out.quality == nil && out.overlay.draw == nil)
	testing.expect(
		t,
		out.hooks.data == desc.hooks.data &&
		out.hooks.ui == game_ui &&
		out.hooks.debug == game_debug,
	)
	testing.expect(t, raw_data(out.hidden) == raw_data(desc.hidden) && len(out.hidden) == 1)
	testing.expect(t, len(out.previews) == 0 && len(out.playing) == 0 && len(out.extra_views) == 0)
	testing.expect(t, !out.no_debug && !out.keep_ids)
	testing.expect_value(t, out.disable, render.Features{.Bloom})
	testing.expect_value(t, out.exposure_offset, 0.5)
	testing.expect(t, raw_data(out.skins) == raw_data(desc.skins))
}

@(test)
the_game_view_draws_the_frame_as_described_and_a_scene_view_adds_the_editor :: proc(
	t: ^testing.T,
) {
	f := setup(t)
	defer teardown(f)
	with_targets(f)
	with_renderer(f)
	g: Game_Frame
	settings: render.Frame_Settings
	desc := game_desc(&g, &settings)
	step(
		f,
		1,
		viewport_camera(1, 3 << 24),
		open_viewport(1, .Scene, 16, 8),
		open_viewport(2, .Game, 32, 16),
		link.Set_Viewport_Settings {
			viewport = 1,
			settings = {
				debug_view = .Normals,
				no_fog = true,
				exposure_offset = -1,
				quality_preset = .Low,
				shading_stats = true,
			},
		},
		link.Set_Viewport_Settings {
			viewport = 2,
			settings = {no_bloom = true, exposure_offset = 2, anti_aliasing = .Fxaa},
		},
	)
	out := plan_frame(
		&f.editor,
		&f.world,
		desc,
		frame_viewports(&f.editor, &f.world),
		f.renderer.quality,
		f.renderer.caps,
	)

	// The Game view is the frame's own: the game's camera, hooks, UI and settings, at the viewport's size, in its target.
	testing.expect_value(t, out.view, desc.view)
	testing.expect_value(t, out.size, [2]u32{32, 16})
	testing.expect_value(t, out.target, gpu.Texture{index = 22, generation = 1})
	testing.expect(t, out.state != nil)
	testing.expect(
		t,
		out.hooks.data == desc.hooks.data &&
		out.hooks.ui == game_ui &&
		out.hooks.debug == game_debug &&
		out.hooks.before_world == game_hook,
	)
	testing.expect(t, out.settings == &settings)
	testing.expect_value(t, out.delta, 0.25)
	testing.expect(t, raw_data(out.skins) == raw_data(desc.skins))
	// No tools, no IDs for picks and no debug layer, as a player sees it.
	testing.expect(t, out.overlay.draw == nil && !out.keep_ids && out.no_debug)
	// Its own settings join the game's: the features and the exposure.
	testing.expect_value(t, out.disable, render.Features{.Bloom})
	testing.expect_value(t, out.exposure_offset, 2.5)
	testing.expect_value(t, out.debug_view, render.Debug_View.Lit)
	if testing.expect(t, out.quality != nil) {
		testing.expect_value(t, out.quality.aa, render.Aa_Technique.Fxaa)
	}
	testing.expect(t, !out.shading_stats)

	// The scene view is an extra view of the same frame, from the editor's camera, in its own target and state.
	if !testing.expect_value(t, len(out.extra_views), 1) {
		return
	}
	scene := out.extra_views[0]
	testing.expect_value(t, scene.view.position.raw.x, 3 << 24)
	testing.expect_value(t, scene.size, [2]u32{16, 8})
	testing.expect_value(t, scene.target, gpu.Texture{index = 21, generation = 1})
	testing.expect(t, scene.state != nil && scene.state != out.state)
	testing.expect(t, scene.settings == &settings)
	// The game's hooks, the same data and passes, minus the UI.
	testing.expect(
		t,
		scene.hooks.data == desc.hooks.data &&
		scene.hooks.before_world == game_hook &&
		scene.hooks.debug == game_debug,
	)
	testing.expect(t, scene.hooks.ui == nil)
	// The editor's tools as its overlay, the IDs for the picks, and the debug layer in Edit.
	testing.expect(t, scene.overlay.draw != nil && scene.overlay.data != nil)
	testing.expect(t, scene.keep_ids && !scene.no_debug)
	testing.expect_value(t, scene.debug_view, render.Debug_View.Normals)
	testing.expect_value(t, scene.disable, render.Features{.Bloom, .Fog})
	testing.expect_value(t, scene.exposure_offset, -0.5)
	if testing.expect(t, scene.quality != nil, "a view always has its quality") {
		testing.expect_value(t, scene.quality.aa, f.renderer.quality.aa)
	}
	// The own view's shading stats are the viewport's that is the own view.
	step(f, 1, link.Close_Viewport{viewport = 2})
	out = plan_frame(
		&f.editor,
		&f.world,
		desc,
		frame_viewports(&f.editor, &f.world),
		f.renderer.quality,
		f.renderer.caps,
	)
	testing.expect(t, out.shading_stats)
	testing.expect_value(t, out.view.position.raw.x, 3 << 24)
	testing.expect_value(t, len(out.extra_views), 0)
	// A scene view as the frame's own view has no UI either.
	testing.expect(t, out.hooks.ui == nil && out.overlay.draw != nil)

	// Outside Edit, a scene view keeps its debug layer, where a selected perceiver shows what it perceives, and its tools for
	// the picks.
	step(f, 1, open_viewport(2, .Game, 32, 16), link.Set_Mode{mode = .Play})
	out = plan_frame(
		&f.editor,
		&f.world,
		desc,
		frame_viewports(&f.editor, &f.world),
		f.renderer.quality,
		f.renderer.caps,
	)
	testing.expect(
		t,
		len(out.extra_views) == 1 &&
		!out.extra_views[0].no_debug &&
		out.extra_views[0].overlay.draw != nil &&
		out.extra_views[0].keep_ids,
	)

	// An orthographic scene view stands back from what it shows, so it draws no fog, whatever its settings say. A
	// perspective one draws it.
	step(f, 1, link.Set_Viewport_Settings{viewport = 1, settings = {}})
	out = plan_frame(
		&f.editor,
		&f.world,
		desc,
		frame_viewports(&f.editor, &f.world),
		f.renderer.quality,
		f.renderer.caps,
	)
	testing.expect(t, len(out.extra_views) == 1 && .Fog not_in out.extra_views[0].disable)
	flat := viewport_camera(1, 3 << 24)
	flat.projection, flat.orthographic_height, flat.far = .Orthographic, 10, 1000
	step(f, 1, flat)
	out = plan_frame(
		&f.editor,
		&f.world,
		desc,
		frame_viewports(&f.editor, &f.world),
		f.renderer.quality,
		f.renderer.caps,
	)
	if testing.expect_value(t, len(out.extra_views), 1) {
		testing.expect(t, .Fog in out.extra_views[0].disable)
		testing.expect(t, render.is_orthographic(out.extra_views[0].view))
	}
}

@(test)
the_frame_with_no_viewport_to_draw_is_the_games_with_the_editors_additions :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	with_targets(f)
	with_renderer(f)
	g: Game_Frame
	desc := game_desc(&g)
	desc.extra_views = g.extra[:]
	g.extra[0] = {
		size = {4, 4},
	}
	a := spawn(f, {})
	// Linked, in Edit, with nothing open: the game's frame into the frame target, with the debug layer.
	step(f, 1, link.Set_Selection{entities = {u64(a)}})
	out := plan_frame(
		&f.editor,
		&f.world,
		desc,
		frame_viewports(&f.editor, &f.world),
		f.renderer.quality,
		f.renderer.caps,
	)
	testing.expect_value(t, out.view, desc.view)
	testing.expect_value(t, out.size, desc.size)
	testing.expect_value(t, out.target, gpu.Texture{})
	testing.expect(t, out.state == nil && out.hooks.ui == game_ui && out.overlay.draw == nil)
	testing.expect(t, !out.no_debug)
	testing.expect_value(t, len(out.extra_views), 1)
	// The systems that the editor plays, the selection, are the game's.
	testing.expect_value(t, len(out.playing), 1)
	// In Play there is no debug layer, as in any viewport.
	step(f, 1, link.Set_Mode{mode = .Play})
	out = plan_frame(
		&f.editor,
		&f.world,
		desc,
		frame_viewports(&f.editor, &f.world),
		f.renderer.quality,
		f.renderer.caps,
	)
	testing.expect(t, out.no_debug)

	// Viewports that are open but cannot draw, as their targets are still read, leave the same frame.
	step(f, 1, open_viewport(2, .Game, 32, 16))
	targets.busy[2] = true
	out = plan_frame(
		&f.editor,
		&f.world,
		desc,
		frame_viewports(&f.editor, &f.world),
		f.renderer.quality,
		f.renderer.caps,
	)
	testing.expect_value(t, out.size, desc.size)
	testing.expect_value(t, out.target, gpu.Texture{})
}

@(test)
the_games_hidden_entities_and_the_editors_are_together_in_every_view :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	with_targets(f)
	with_renderer(f)
	g: Game_Frame
	desc := game_desc(&g)
	a := spawn(f, {})
	b := spawn(f, {})
	step(f, 1, open_viewport(2, .Game), open_viewport(0, .Scene), viewport_camera(0, 0))
	plan :: proc(f: ^Fixture, desc: render.Frame_Desc) -> render.Frame_Desc {
		return plan_frame(
			&f.editor,
			&f.world,
			desc,
			frame_viewports(&f.editor, &f.world),
			f.renderer.quality,
			f.renderer.caps,
		)
	}
	// Nothing hidden by either.
	testing.expect_value(t, len(plan(f, desc).hidden), 0)

	// The editor's alone, with the entity's descendants.
	step(f, 1, link.Set_Hidden{entities = {u64(a)}})
	out := plan(f, desc)
	testing.expect(t, !render.is_hidden(out.hidden, b) && render.is_hidden(out.hidden, a))

	// The game's alone is the game's own list, and with both, one list that hides what either does.
	step(f, 1, link.Set_Hidden{})
	g.hidden = {1 << (ecs.entity_index(b) % 32)}
	desc.hidden = g.hidden[:]
	out = plan(f, desc)
	testing.expect(t, raw_data(out.hidden) == raw_data(desc.hidden))
	step(f, 1, link.Set_Hidden{entities = {u64(a)}})
	out = plan(f, desc)
	testing.expect(
		t,
		render.is_hidden(out.hidden, a) && render.is_hidden(out.hidden, b),
		"the list hides what either hides",
	)
	// The game's list is not changed.
	testing.expect(t, !render.is_hidden(desc.hidden, a))
}

@(test)
a_view_starts_from_the_games_quality_when_it_has_one :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	with_targets(f)
	with_renderer(f)
	g: Game_Frame
	g.quality = render.preset_quality(.High, f.renderer.caps)
	g.quality.aa = .Taa
	desc := game_desc(&g)
	desc.quality = &g.quality
	step(
		f,
		1,
		open_viewport(2, .Game),
		open_viewport(0, .Scene),
		viewport_camera(0, 0),
		link.Set_Viewport_Settings{viewport = 0, settings = {render_scale = 0.5}},
	)
	out := plan_frame(
		&f.editor,
		&f.world,
		desc,
		frame_viewports(&f.editor, &f.world),
		f.renderer.quality,
		f.renderer.caps,
	)
	// The Game view keeps the game's, and the scene view changes only what it chooses.
	if testing.expect(
		t,
		out.quality != nil && len(out.extra_views) == 1 && out.extra_views[0].quality != nil,
	) {
		testing.expect_value(t, out.quality.aa, render.Aa_Technique.Taa)
		testing.expect_value(t, out.extra_views[0].quality.aa, render.Aa_Technique.Taa)
		testing.expect_value(t, out.extra_views[0].quality.render_scale, 0.5)
		testing.expect(t, out.quality != desc.quality, "a view's quality is its own copy")
	}
}

@(test)
a_pick_of_the_game_view_or_a_viewport_that_cannot_draw_answers_with_no_hits :: proc(
	t: ^testing.T,
) {
	f := setup(t)
	defer teardown(f)
	with_targets(f)
	// Viewport 1 is closed, 2 is the Game view, and 3 is a scene view without a camera: their picks would never run, and
	// would hold up the pick behind them.
	messages := step(
		f,
		1,
		open_viewport(2, .Game),
		open_viewport(3, .Scene),
		viewport_camera(0, 0),
		open_viewport(0, .Scene),
		link.Pick_Request{id = 4, viewport = 1, width = 1, height = 1},
		link.Pick_Request{id = 5, viewport = 2, width = 1, height = 1},
		link.Pick_Request{id = 6, viewport = 3, width = 1, height = 1},
		link.Pick_Request{id = 7, viewport = 0, width = 1, height = 1},
	)

	answered := make([dynamic]u32, context.temp_allocator)
	for m in messages {
		if result, is_result := m.(link.Pick_Result); is_result {
			append(&answered, result.id)
			testing.expect_value(t, len(result.hits), 0)
			testing.expect_value(t, result.submesh, -1)
		}
	}
	testing.expect(t, slice.equal(answered[:], []u32{4, 5, 6}), "the picks that were answered")
	// A scene view with a camera runs its pick in a frame of its own.
	testing.expect_value(t, len(f.editor.session.view.picks), 1)
	testing.expect_value(t, f.editor.session.view.picks[0].id, 7)
	testing.expect(
		t,
		pickable(&f.editor, 0) &&
		!pickable(&f.editor, 2) &&
		!pickable(&f.editor, 3) &&
		!pickable(&f.editor, 1),
	)
}

// The editor's scene document names its GUID, which the world keeps, so the game finds what its cooked blob lists.
@(test)
a_loaded_scene_gives_the_world_its_guid :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	step(f)
	step(
		f,
		1,
		link.Load_Scene {
			scenes = {
				{
					scene = 1,
					guid = {0 = 0xab, 15 = 1},
					entities = {{id = DOOR, name = "Door", active = true}},
				},
				{scene = 2, guid = {0 = 0xcd}, entities = {{id = HINGE, active = true}}},
			},
		},
	)
	// Both scenes' GUIDs are the world's, in their order.
	testing.expect_value(t, len(ecs.world_scenes(&f.world)), 2)
	testing.expect_value(t, ecs.world_scenes(&f.world)[0], format.Guid{0 = 0xab, 15 = 1})
	testing.expect_value(t, ecs.world_scenes(&f.world)[1], format.Guid{0 = 0xcd})
	step(f, 1, link.Load_Scene{})
	testing.expect_value(t, len(ecs.world_scenes(&f.world)), 0)
}

// Two scenes can have the same scene IDs: each entity is its scene's, an operation names its scene, and a parent or a
// reference resolves in the operation's scene (see docs/editor/document-and-scenes.md#several-scenes).
@(test)
several_scenes_keep_their_own_scene_ids :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	step(f)
	messages := step(
		f,
		1,
		link.Load_Scene {
			scenes = {
				{scene = 1, entities = {{id = DOOR, name = "North", active = true}}},
				{
					scene = 2,
					entities = {
						{id = DOOR, name = "South", active = true},
						{id = HINGE, name = "Hinge", active = true},
					},
				},
			},
		},
	)
	snapshot: link.Entity_Snapshot
	for m in messages {
		if s, ok := m.(link.Entity_Snapshot); ok {
			snapshot = s
		}
	}
	testing.expect_value(t, len(snapshot.entities), 3)
	for info in snapshot.entities {
		switch info.name {
		case "North":
			testing.expect_value(t, info.scene, 1)
		case "South", "Hinge":
			testing.expect_value(t, info.scene, 2)
		}
	}
	north := scene.find(f.editor.scenes, &f.world, 1, DOOR)
	south := scene.find(f.editor.scenes, &f.world, 2, DOOR)
	hinge := scene.find(f.editor.scenes, &f.world, 2, HINGE)
	testing.expect(t, north != 0 && south != 0 && north != south)
	testing.expect_value(t, scene.find(f.editor.scenes, &f.world, 1, HINGE), 0)

	messages = step(
	f,
	1,
	link.Apply_Operations {
		operations = {
			{kind = .Rename, scene = 2, entity = DOOR, name = "South Door"},
			{kind = .Set_Parent, scene = 2, entity = HINGE, parent = DOOR},
			// Scene 1 has no hinge.
			{kind = .Set_Active, scene = 1, entity = HINGE, active = false},
		},
	},
	)
	testing.expect_value(t, ecs.name_of(&f.world, north), "North")
	testing.expect_value(t, ecs.name_of(&f.world, south), "South Door")
	testing.expect_value(t, ecs.get(&f.world, hinge, ecs.Parent).entity, south)
	problems: link.Edit_Problems
	for m in messages {
		if p, ok := m.(link.Edit_Problems); ok {
			problems = p
		}
	}
	testing.expect_value(t, len(problems.problems), 1)
	if len(problems.problems) == 1 {
		testing.expect_value(t, problems.problems[0].scene, 1)
		testing.expect_value(t, problems.problems[0].entity, HINGE)
	}
}

// A scene that opens beside the others joins the world, and the other scenes' entities keep their handles, their
// selection and what the editor hides. The editor gets a delta, and no problems that would replace the others'.
@(test)
an_added_scene_keeps_the_other_scenes_entities :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	step(f)
	step(
		f,
		1,
		link.Load_Scene {
			scenes = {{scene = 1, entities = {{id = DOOR, name = "North", active = true}}}},
		},
	)
	north := scene.find(f.editor.scenes, &f.world, 1, DOOR)
	testing.expect(t, north != 0)
	step(
		f,
		1,
		link.Set_Selection{entities = {u64(north)}},
		link.Set_Hidden{entities = {u64(north)}},
	)

	messages := step(
		f,
		1,
		link.Add_Scene {
			scene = {
				scene = 2,
				guid = {0 = 0xcd},
				entities = {
					{id = DOOR, name = "South", active = true},
					{id = HINGE, name = "Hinge", active = true},
				},
			},
			ticket = 2,
		},
	)
	testing.expect_value(t, scene.find(f.editor.scenes, &f.world, 1, DOOR), north)
	testing.expect(t, ecs.is_alive(&f.world, north))
	south := scene.find(f.editor.scenes, &f.world, 2, DOOR)
	testing.expect(t, south != 0 && south != north)
	testing.expect_value(t, ecs.name_of(&f.world, south), "South")
	testing.expect_value(t, len(ecs.world_scenes(&f.world)), 1)
	testing.expect(t, !f.despawned)
	testing.expect_value(t, len(f.editor.session.view.selection), 1)
	testing.expect_value(t, len(f.editor.session.view.hidden), 1)
	delta: link.Entity_Delta
	for m in messages {
		#partial switch v in m {
		case link.Entity_Delta:
			delta = v
		case link.Entity_Snapshot:
			testing.fail_now(t, "an added scene sends a delta, not a snapshot")
		case link.Edit_Problems:
			testing.fail_now(t, "a scene without problems sends none")
		}
	}
	testing.expect_value(t, len(delta.changed), 2)
	testing.expect_value(t, len(delta.destroyed), 0)
	for info in delta.changed {
		testing.expect_value(t, info.scene, 2)
	}
}

// A scene whose number is loaded already adds nothing, and is a problem of that scene, which leaves the others'.
@(test)
an_added_scene_with_a_loaded_number_is_a_problem :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	step(f)
	step(f, 1, link.Load_Scene{scenes = {{scene = 1, entities = {{id = DOOR, active = true}}}}})
	before := ecs.entity_count(&f.world)
	messages := step(
		f,
		1,
		link.Add_Scene{scene = {scene = 1, entities = {{id = HINGE, active = true}}}},
	)
	testing.expect_value(t, ecs.entity_count(&f.world), before)
	problems: link.Edit_Problems
	for m in messages {
		if p, ok := m.(link.Edit_Problems); ok {
			problems = p
		}
	}
	testing.expect(t, !problems.snapshot)
	testing.expect_value(t, len(problems.problems), 1)
	if len(problems.problems) == 1 {
		testing.expect_value(t, problems.problems[0].scene, 1)
	}
}

// A scene that closes leaves the world with what its entities own, and only it: the other scenes' entities keep their
// handles, and the game forgets the closed scene's entities in its selection and what it hides.
@(test)
a_removed_scene_takes_only_its_entities :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	step(f)
	step(
		f,
		1,
		link.Load_Scene {
			scenes = {
				{
					scene = 1,
					entities = {
						{id = DOOR, name = "North", active = true},
						{id = HINGE, name = "Hinge", parent = DOOR, active = true},
					},
				},
				{scene = 2, entities = {{id = DOOR, name = "South", active = true}}},
			},
		},
	)
	north := scene.find(f.editor.scenes, &f.world, 1, DOOR)
	hinge := scene.find(f.editor.scenes, &f.world, 1, HINGE)
	south := scene.find(f.editor.scenes, &f.world, 2, DOOR)
	testing.expect(t, north != 0 && hinge != 0 && south != 0)
	step(
		f,
		1,
		link.Set_Selection{entities = {u64(north), u64(south)}},
		link.Set_Hidden{entities = {u64(hinge), u64(south)}},
	)

	messages := step(f, 1, link.Remove_Scene{scene = 1, ticket = 2})
	testing.expect(t, f.despawned)
	testing.expect(t, !ecs.is_alive(&f.world, north))
	testing.expect(t, !ecs.is_alive(&f.world, hinge))
	testing.expect(t, ecs.is_alive(&f.world, south))
	testing.expect_value(t, scene.find(f.editor.scenes, &f.world, 2, DOOR), south)
	testing.expect(t, !scene.is_loaded(f.editor.scenes, 1))
	testing.expect_value(t, len(f.editor.session.view.selection), 1)
	testing.expect_value(t, f.editor.session.view.selection[0], south)
	testing.expect_value(t, len(f.editor.session.view.hidden), 1)
	testing.expect_value(t, f.editor.session.view.hidden[0], south)
	delta: link.Entity_Delta
	for m in messages {
		if d, ok := m.(link.Entity_Delta); ok {
			delta = d
		}
	}
	testing.expect_value(t, len(delta.destroyed), 2)
	testing.expect_value(t, len(delta.changed), 0)
}

// The game keeps the Navigation Path tool's last points, at most two, and a new editor's session starts with none.
@(test)
the_nav_probe_is_the_sessions :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	step(
		f,
		1,
		link.Nav_Probe {
			points = {{position = {1, 2, 3}}, {position = {4, 5, 6}}, {position = {7, 8, 9}}},
		},
	)
	probe := f.editor.session.view.nav_probe[:]
	testing.expect_value(t, len(probe), 2)
	if len(probe) == 2 {
		testing.expect_value(t, probe[1], ecs.World_Position{raw = {4, 5, 6}})
	}
	step(f, 1, link.Nav_Probe{points = {{position = {1, 2, 3}}}})
	testing.expect_value(t, len(f.editor.session.view.nav_probe), 1)
	step(f, 2)
	testing.expect_value(t, len(f.editor.session.view.nav_probe), 0)
}

// A Live_Texture puts a blob of its texels, with their mips, in the asset runtime in place of the asset's, which is not
// even cooked; a region replaces a rectangle of them, and one outside them is refused; Release_Live_Texture ends it,
// and so does a new connection. The brush is the session's too.
@(test)
live_textures_take_their_assets_place :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	f.platform.file_read = core.file_read
	f.platform.file_modified = core.file_modified
	f.platform.asset_allocator = runtime.heap_allocator()
	assets: asset.Assets
	asset.init(&assets, &f.platform, asset.loose_cache("missing"))
	defer asset.destroy(&assets)
	f.editor.assets = &assets
	defer f.editor.assets = nil
	guid := format.guid_parse("5c1e9a7b3d2f4e6a8b0c1d2e3f4a5b6c") or_else {}

	texels := []u16{0, 100, 200, 300, 400, 500, 600, 700}
	step(
		f,
		1,
		link.Live_Texture{guid = ([16]u8)(guid), usage = .Height, size = {4, 2}, texels = texels},
	)
	testing.expect(t, asset.is_live(&assets, guid))
	texel :: proc(assets: ^asset.Assets, guid: format.Guid, i: int) -> u16 {
		h, _ := asset.find(assets, guid)
		data, _ := asset.data(assets, h)
		blob, ok := format.texture_view(data)
		if !ok {
			return 0
		}
		return ([^]u16)(&data[blob.mips.offset])[i]
	}
	h, _ := asset.find(&assets, guid)
	data, _ := asset.data(&assets, h)
	blob, ok := format.texture_view(data)
	testing.expect(t, ok)
	testing.expect_value(t, blob.format, format.Texture_Format.R16_Unorm)
	testing.expect_value(t, blob.usage, format.Texture_Usage.Height)
	testing.expect_value(t, blob.mip_count, 3)
	testing.expect_value(t, texel(&assets, guid, 5), 500)
	version := asset.version(&assets, h)

	region := []u16{9, 9}
	step(
		f,
		1,
		link.Live_Texture_Region {
			guid = ([16]u8)(guid),
			origin = {1, 1},
			size = {2, 1},
			texels = region,
		},
	)
	testing.expect_value(t, texel(&assets, guid, 5), 9)
	testing.expect_value(t, texel(&assets, guid, 6), 9)
	testing.expect_value(t, texel(&assets, guid, 7), 700)
	testing.expect_value(t, asset.version(&assets, h), version + 1)
	context.logger = testlog.expected_errors()
	step(
		f,
		1,
		link.Live_Texture_Region {
			guid = ([16]u8)(guid),
			origin = {3, 1},
			size = {2, 1},
			texels = region,
		},
	)
	testing.expect_value(t, asset.version(&assets, h), version + 1)

	step(f, 1, link.Landscape_Overlay{visible = true, radius = 4, falloff = 0.5, up = {0, 1, 0}})
	testing.expect(t, f.editor.session.brush.visible)
	step(f, 1, link.Release_Live_Texture{guid = ([16]u8)(guid)})
	testing.expect(t, !asset.is_live(&assets, guid))
	testing.expect_value(t, len(f.editor.session.live_textures), 0)

	step(
		f,
		1,
		link.Live_Texture{guid = ([16]u8)(guid), usage = .Mask, size = {4, 2}, texels = texels},
	)
	testing.expect(t, asset.is_live(&assets, guid))
	step(f, 2)
	testing.expect(t, !asset.is_live(&assets, guid))
	testing.expect_value(t, len(f.editor.session.live_textures), 0)
	testing.expect(t, !f.editor.session.brush.visible, "a new connection hides the brush")
}

// A rectangle of texels goes into an image at its place, and one that is not inside it is refused.
@(test)
texels_patch_into_an_image :: proc(t: ^testing.T) {
	image := make([]u16, 6, context.temp_allocator)
	testing.expect(t, patch_texels(image, {3, 2}, {1, 0}, {2, 2}, {1, 2, 3, 4}))
	testing.expect_value(t, image[1], 1)
	testing.expect_value(t, image[2], 2)
	testing.expect_value(t, image[4], 3)
	testing.expect_value(t, image[5], 4)
	testing.expect(t, !patch_texels(image, {3, 2}, {2, 0}, {2, 2}, {1, 2, 3, 4}))
	testing.expect(t, !patch_texels(image, {3, 2}, {0, 0}, {2, 2}, {1, 2, 3}))
}

// A layer map's texels are four values each: a region patches all four, and its blob is an RGBA8 data texture.
@(test)
live_layer_maps_are_rgba8_data_textures :: proc(t: ^testing.T) {
	image := make([]u16, 2 * 2 * 4, context.temp_allocator)
	testing.expect(t, patch_texels(image, {2, 2}, {1, 1}, {1, 1}, {1, 2, 3, 4}, channels = 4))
	testing.expect_value(t, image[12], 1)
	testing.expect_value(t, image[15], 4)
	testing.expect(t, !patch_texels(image, {2, 2}, {1, 1}, {1, 1}, {1, 2, 3}, channels = 4))

	texels := []u16{65535, 0, 0, 0, 0, 65535, 0, 0, 0, 0, 65535, 0, 0, 0, 0, 65535}
	guid := format.guid_parse("6d2f0a1b3c4e5f60718293a4b5c6d7e8") or_else {}
	written := live_texture_blob(guid, .Layers, {2, 2}, texels, context.temp_allocator)
	data, _ := mem.alloc_bytes(len(written), format.BLOB_ALIGN, context.temp_allocator)
	copy(data, written)
	blob, ok := format.texture_view(data)
	testing.expect(t, ok)
	if ok {
		testing.expect_value(t, blob.format, format.Texture_Format.RGBA8_Unorm)
		testing.expect_value(t, blob.usage, format.Texture_Usage.Data)
		testing.expect_value(t, blob.mip_count, 2)
		testing.expect_value(t, data[blob.mips.offset + 5], 255)
	}
}

// A Live_Instances puts an instance set blob of its poses in place of the asset's; arrays of different instances are
// refused, and Release_Live_Instances ends it.
@(test)
live_instances_take_their_assets_place :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	f.platform.file_read = core.file_read
	f.platform.file_modified = core.file_modified
	f.platform.asset_allocator = runtime.heap_allocator()
	assets: asset.Assets
	asset.init(&assets, &f.platform, asset.loose_cache("missing"))
	defer asset.destroy(&assets)
	f.editor.assets = &assets
	defer f.editor.assets = nil
	guid := format.guid_parse("7e3a1b2c4d5f60718293a4b5c6d7e8f9") or_else {}

	positions := []f32{0, 0, 0, 4, 1, 0, -2, 0, 3}
	rotations := []f32{0, 0, 0, 1, 0, 0.7071068, 0, 0.7071068, 0, 0, 0, 2}
	scales := []f32{1, 1, 1, 2, 2, 2, 0.5, 0.5, 0.5}
	step(
		f,
		1,
		link.Live_Instances {
			guid = ([16]u8)(guid),
			positions = positions,
			rotations = rotations,
			scales = scales,
		},
	)
	testing.expect(t, asset.is_live(&assets, guid))
	h, _ := asset.find(&assets, guid)
	data, _ := asset.data(&assets, h)
	blob, ok := format.instance_set_view(data)
	testing.expect(t, ok)
	if ok {
		testing.expect_value(t, blob.count, 3)
		testing.expect_value(t, blob.max_scale, 2)
	}
	version := asset.version(&assets, h)
	context.logger = testlog.expected_errors()
	step(
		f,
		1,
		link.Live_Instances {
			guid = ([16]u8)(guid),
			positions = positions,
			rotations = rotations[:4],
			scales = scales,
		},
	)
	testing.expect_value(t, asset.version(&assets, h), version)
	step(f, 1, link.Release_Live_Instances{guid = ([16]u8)(guid)})
	testing.expect(t, !asset.is_live(&assets, guid))
}

// The game keeps the world view's last scenes and preview, and a new editor's session starts with none.
@(test)
the_world_view_is_the_sessions :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	step(
		f,
		1,
		link.World_View {
			scenes = {{min = {1, 2, 3}, max = {4, 5, 6}, load_distance = 25}, {persistent = true}},
			preview = {{position = {7, 8, 9}}},
		},
	)
	testing.expect_value(t, len(f.editor.session.view.world_scenes), 2)
	testing.expect_value(
		t,
		f.editor.session.view.world_preview,
		Maybe(ecs.World_Position)(ecs.World_Position{raw = {7, 8, 9}}),
	)
	step(f, 1, link.World_View{})
	testing.expect_value(t, len(f.editor.session.view.world_scenes), 0)
	testing.expect(t, f.editor.session.view.world_preview == nil)
	step(f, 1, link.World_View{scenes = {{persistent = true}}})
	step(f, 2)
	testing.expect_value(t, len(f.editor.session.view.world_scenes), 0)
}

// The game sends its streamed scenes when the streaming policy changes them, once for each change, and again to a new
// editor.
@(test)
streamed_scenes_go_out_when_they_change :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	state: streaming.State
	f.editor.streaming = &state
	count :: proc(messages: []link.Message) -> (n: int) {
		for m in messages {
			if _, ok := m.(link.Streamed_Scenes); ok {
				n += 1
			}
		}
		return
	}
	testing.expect_value(t, count(step(f, 1)), 0)
	state.changes += 1
	testing.expect_value(t, count(step(f, 1)), 1)
	testing.expect_value(t, count(step(f, 1)), 0)
	testing.expect_value(t, count(step(f, 2)), 1)
}

// A scene with two sublevels is three scenes in the game's world: its base, and a part of each sublevel that names the
// base. An edit that names a part reaches its entity there (see docs/editor/document-and-scenes.md#parts).
@(test)
a_scenes_sublevels_are_parts_of_its_base :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	step(f)
	messages := step(
		f,
		1,
		link.Load_Scene {
			scenes = {
				{
					scene = 1,
					guid = {0 = 0xba},
					entities = {{id = DOOR, name = "Door", active = true}},
				},
				{
					scene = 2,
					guid = {0 = 0x11},
					base = 1,
					sublevel = "night",
					entities = {{id = HINGE, name = "Lamp", active = true}},
				},
				{
					scene = 3,
					guid = {0 = 0x22},
					base = 1,
					sublevel = "dusk",
					entities = {{id = 0xc3, name = "Glow", active = true}},
				},
			},
		},
	)
	testing.expect_value(t, len(scene.loaded_scenes(f.editor.scenes)), 3)
	testing.expect_value(t, scene.base_of(f.editor.scenes, 2) or_else 0, 1)
	testing.expect_value(t, scene.base_of(f.editor.scenes, 3) or_else 0, 1)
	testing.expect_value(t, scene.part_number(f.editor.scenes, 1, "night") or_else 0, 2)
	for m in messages {
		if p, ok := m.(link.Edit_Problems); ok {
			testing.expect_value(t, len(p.problems), 0)
		}
	}

	step(
		f,
		1,
		link.Apply_Operations {
			operations = {{kind = .Rename, scene = 2, entity = HINGE, name = "Night Lamp"}},
		},
	)
	lamp := scene.find(f.editor.scenes, &f.world, 2, HINGE)
	testing.expect_value(t, ecs.name_of(&f.world, lamp), "Night Lamp")
	testing.expect_value(t, scene.find(f.editor.scenes, &f.world, 1, HINGE), 0)

	// A part whose base is not loaded is a problem of the part.
	messages = step(
		f,
		1,
		link.Add_Scene{scene = {scene = 9, base = 8, sublevel = "night"}, ticket = 2},
	)
	problems: link.Edit_Problems
	for m in messages {
		if p, ok := m.(link.Edit_Problems); ok {
			problems = p
		}
	}
	testing.expect_value(t, len(problems.problems), 1)
	testing.expect(t, !scene.is_loaded(f.editor.scenes, 9))

	// Closing the scene takes its parts.
	step(f, 1, link.Remove_Scene{scene = 1, ticket = 3})
	testing.expect_value(t, len(scene.loaded_scenes(f.editor.scenes)), 0)
}

// Set_Sublevel moves an entity and its children to another part and keeps their handles. The part that it leaves
// unloads once it is empty, and moving back loads a part with a new number, as undo does.
@(test)
set_sublevel_keeps_the_handle_and_its_inverse_puts_it_back :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	step(f)
	step(
		f,
		1,
		link.Load_Scene {
			scenes = {
				{
					scene = 1,
					guid = {0 = 0xba},
					entities = {{id = DOOR, name = "Door", active = true}},
				},
				{
					scene = 2,
					guid = {0 = 0x11},
					base = 1,
					sublevel = "night",
					entities = {
						{id = HINGE, name = "Lamp", active = true},
						{id = 0xc3, name = "Bulb", parent = HINGE, active = true},
					},
				},
			},
		},
	)
	lamp := scene.find(f.editor.scenes, &f.world, 2, HINGE)
	bulb := scene.find(f.editor.scenes, &f.world, 2, 0xc3)
	testing.expect(t, lamp != 0 && bulb != 0)

	messages := step(
		f,
		1,
		link.Apply_Operations {
			operations = {
				{kind = .Set_Sublevel, scene = 2, entity = HINGE, target = 1, guid = {0 = 0xba}},
			},
		},
	)
	testing.expect_value(t, scene.find(f.editor.scenes, &f.world, 1, HINGE), lamp)
	testing.expect_value(t, scene.find(f.editor.scenes, &f.world, 1, 0xc3), bulb)
	testing.expect(t, !scene.is_loaded(f.editor.scenes, 2))
	testing.expect(t, f.despawned)
	for m in messages {
		#partial switch v in m {
		case link.Edit_Problems:
			testing.expectf(t, len(v.problems) == 0, "problems: %v", v.problems)
		case link.Entity_Delta:
			testing.expect_value(t, len(v.destroyed), 0)
		}
	}

	// The inverse: back to the night, in a part with a new number, which loads with the lamp's first move.
	step(
		f,
		1,
		link.Apply_Operations {
			operations = {
				{
					kind = .Set_Sublevel,
					scene = 1,
					entity = HINGE,
					target = 4,
					sublevel = "night",
					guid = {0 = 0x11},
				},
			},
		},
	)
	testing.expect_value(t, scene.find(f.editor.scenes, &f.world, 4, HINGE), lamp)
	testing.expect_value(t, scene.find(f.editor.scenes, &f.world, 4, 0xc3), bulb)
	testing.expect_value(t, scene.base_of(f.editor.scenes, 4) or_else 0, 1)
	testing.expect(t, ecs.is_alive(&f.world, lamp))
	// The base keeps its door, so it stays.
	testing.expect(t, scene.is_loaded(f.editor.scenes, 1))
	testing.expect(t, !f.despawned)
}

// A game in two views side by side: the Game view shows both, its own view in the left half of the viewport and the
// game's second view in the right half, scaled from the game's window to the viewport, before the scene view. The game's
// view in a rect takes the Game view's settings over its own.
@(test)
the_game_view_draws_the_games_views_in_rects_before_the_scene_views :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	with_targets(f)
	with_renderer(f)
	g: Game_Frame
	state: render.View_State
	desc := game_desc(&g)
	desc.size = {640, 720}
	desc.rect = render.Target_Rect {
		target_size = {1280, 720},
	}
	desc.cut = true
	g.extra[0] = {
		view = {position = ecs.position_offset({}, {9, 0, 0}), rotation = 1},
		size = {640, 720},
		state = &state,
		hooks = desc.hooks,
		rect = render.Target_Rect{target_size = {1280, 720}, origin = {640, 0}},
	}
	desc.extra_views = g.extra[:]
	step(
		f,
		1,
		viewport_camera(1, 3 << 24),
		open_viewport(1, .Scene, 16, 8),
		open_viewport(2, .Game, 32, 18),
		link.Set_Viewport_Settings{viewport = 2, settings = {exposure_offset = 2}},
	)
	out := plan_frame(
		&f.editor,
		&f.world,
		desc,
		frame_viewports(&f.editor, &f.world),
		f.renderer.quality,
		f.renderer.caps,
	)
	testing.expect_value(t, out.size, [2]u32{16, 18})
	testing.expect_value(
		t,
		out.rect,
		Maybe(render.Target_Rect)(render.Target_Rect{target_size = {32, 18}}),
	)
	testing.expect(t, out.cut)
	if !testing.expect_value(t, len(out.extra_views), 2) {
		return
	}
	second := out.extra_views[0]
	testing.expect_value(t, second.view, g.extra[0].view)
	testing.expect_value(t, second.size, [2]u32{16, 18})
	testing.expect_value(
		t,
		second.rect,
		Maybe(render.Target_Rect)(render.Target_Rect{target_size = {32, 18}, origin = {16, 0}}),
	)
	testing.expect_value(t, second.target, gpu.Texture{})
	testing.expect(t, second.state == &state && second.no_debug)
	testing.expect_value(t, second.exposure_offset, 2)
	testing.expect(t, second.quality != nil)
	// The scene view comes after the game's views.
	testing.expect_value(t, out.extra_views[1].view.position.raw.x, 3 << 24)
}

// Without a Game view to draw into, the game's views in rects have no target: they are dropped, and the own view fills
// its viewport.
@(test)
without_a_game_view_the_games_views_in_rects_are_dropped :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	with_targets(f)
	with_renderer(f)
	g: Game_Frame
	state: render.View_State
	desc := game_desc(&g)
	desc.size = {640, 720}
	desc.rect = render.Target_Rect {
		target_size = {1280, 720},
	}
	g.extra[0] = {
		size = {640, 720},
		state = &state,
		rect = render.Target_Rect{target_size = {1280, 720}, origin = {640, 0}},
	}
	desc.extra_views = g.extra[:]
	step(f, 1, viewport_camera(1, 3 << 24), open_viewport(1, .Scene, 16, 8))
	out := plan_frame(
		&f.editor,
		&f.world,
		desc,
		frame_viewports(&f.editor, &f.world),
		f.renderer.quality,
		f.renderer.caps,
	)
	testing.expect_value(t, out.size, [2]u32{16, 8})
	testing.expect_value(t, out.rect, Maybe(render.Target_Rect)(nil))
	testing.expect_value(t, len(out.extra_views), 0)
}
