package scene

import "base:runtime"
import "core:mem/virtual"
import "core:testing"

import "cinnabar:core"
import format "cinnabar:engine/asset/format"
import "cinnabar:engine/ecs"

Mode :: enum u8 {
	Idle,
	Busy = 5,
}

PROBE_ID :: ecs.Component_Id(100)

Probe :: struct {
	flag:   bool,
	small:  i8,
	big:    u64,
	ratio:  f32,
	mode:   Mode,
	dir:    [3]f32,
	turn:   quaternion128,
	at:     ecs.World_Position,
	target: ecs.Entity,
	model:  format.Guid `asset:"mesh"`,
	skins:  [2]format.Guid `asset:"material"`,
	inner:  struct {
		amount: f64,
	},
	hidden: i32 `editor:"-"`,
	span:   [2]f32,
	label:  ecs.Short_Text,
}

@(private = "file")
Fixture :: struct {
	platform: core.Platform_API,
	frame:    virtual.Arena,
	world:    ecs.World,
}

// The level unloads of the test's thread, which its platform counts.
@(private = "file", thread_local)
level_unloads: u64

@(private = "file")
setup :: proc(t: ^testing.T) -> ^Fixture {
	f := new(Fixture)
	testing.expect(t, virtual.arena_init_growing(&f.frame) == nil)
	f.platform = {
		frame_allocator = virtual.arena_allocator(&f.frame),
		heap_allocator = runtime.heap_allocator(),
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
		level_allocator = virtual.arena_allocator(&f.frame),
		level_unload = proc() {
			close_test_scene_memory()
			level_unloads += 1
		},
		level_generation = proc() -> u64 {
			return level_unloads
		},
	}
	use_test_scene_memory(&f.platform)
	testing.expect(t, ecs.init(&f.world, &f.platform))
	ecs.register_engine_components(&f.world.registry)
	register_components(&f.world.registry)
	ecs.register_component(&f.world.registry, Probe, PROBE_ID)
	return f
}

@(private = "file")
teardown :: proc(f: ^Fixture) {
	close_test_scene_memory()
	ecs.destroy(&f.world)
	virtual.arena_destroy(&f.frame)
	free(f)
}

@(private = "file")
parse :: proc(t: ^testing.T, text: string) -> format.Scene {
	s, problems, ok := format.scene_parse(text, context.temp_allocator)
	testing.expectf(t, ok, "problems: %v", problems)
	return s
}

// find is the entity that a scene ID became.
@(private = "file")
find :: proc(f: ^Fixture, id: u64) -> ecs.Entity {
	it := ecs.world_iter(&f.world)
	for e in ecs.world_next(&it) {
		if s := ecs.get(&f.world, e, Scene_Entity); s != nil && s.id == id {
			return e
		}
	}
	return 0
}

@(private = "file")
count :: proc(f: ^Fixture) -> int {
	n := 0
	it := ecs.world_iter(&f.world)
	for _ in ecs.world_next(&it) {
		n += 1
	}
	return n
}

@(test)
a_scene_replaces_the_world :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	old := ecs.spawn(&f.world)

	text := `scene 1
entity 00000000000000a1
name = "Root"
component 1 Transform
	position = [2516582400000000000, 0, -16777216]
	rotation = [0, 0, 0, 1]
	scale = [1, 1, 1]
component 4 Previous_Transform
entity 00000000000000b2
name = "Child"
parent = @00000000000000a1
active = false
component 100 Probe
	flag = true
	small = -5
	big = 18446744073709551615
	ratio = 0.25
	mode = Busy
	dir = [1, 2.5, 3]
	turn = [0, 0.7071068, 0, 0.7071068]
	at = [1, -2, 3]
	target = @00000000000000a1
	model = $9db8150cc7215ffc2708d20d77cf60bf
	skins.1 = $ffeeddccbbaa99887766554433221100
	inner.amount = 7
	span = [0.5, 2]
	label = "upper_arm.L"
`
	load(&f.world, nil, parse(t, text))

	testing.expect(t, !ecs.is_alive(&f.world, old))
	testing.expect_value(t, count(f), 2)
	root, child := find(f, 0xa1), find(f, 0xb2)
	testing.expect(t, root != 0 && child != 0)
	testing.expect_value(t, ecs.name_of(&f.world, root), "Root")
	testing.expect_value(t, ecs.name_of(&f.world, child), "Child")
	// The world takes the slots from the lowest up, so the handles follow the scene's order.
	testing.expect(t, ecs.entity_index(root) < ecs.entity_index(child))
	testing.expect_value(t, ecs.get(&f.world, child, ecs.Parent).entity, root)
	testing.expect(
		t,
		ecs.has(&f.world, child, ecs.Disabled) && ecs.has(&f.world, child, ecs.Inactive),
	)
	testing.expect(t, !ecs.has(&f.world, root, ecs.Inactive))

	pose := ecs.get(&f.world, root, ecs.Transform)
	testing.expect_value(t, pose.position.raw, [3]i64{2516582400000000000, 0, -16777216})
	testing.expect_value(t, pose.rotation, quaternion128(1))
	testing.expect_value(t, pose.scale, [3]f32{1, 1, 1})
	// Nothing interpolates from where the old world was.
	testing.expect_value(
		t,
		ecs.get(&f.world, root, ecs.Previous_Transform)^,
		ecs.Previous_Transform(pose^),
	)

	p := ecs.get(&f.world, child, Probe)
	testing.expect(t, p.flag)
	testing.expect_value(t, p.small, -5)
	testing.expect_value(t, p.big, max(u64))
	testing.expect_value(t, p.ratio, 0.25)
	testing.expect_value(t, p.mode, Mode.Busy)
	testing.expect_value(t, p.dir, [3]f32{1, 2.5, 3})
	testing.expect_value(t, imag(p.turn), 0)
	testing.expect_value(t, real(p.turn), 0.7071068)
	testing.expect_value(t, jmag(p.turn), 0.7071068)
	testing.expect_value(t, p.at.raw, [3]i64{1, -2, 3})
	testing.expect_value(t, p.target, root)
	testing.expect_value(
		t,
		p.model,
		format.guid_parse("9db8150cc7215ffc2708d20d77cf60bf") or_else {},
	)
	testing.expect_value(
		t,
		p.skins,
		[2]format.Guid{{}, format.guid_parse("ffeeddccbbaa99887766554433221100") or_else {}},
	)
	testing.expect_value(t, p.inner.amount, 7)
	testing.expect_value(t, p.span, [2]f32{0.5, 2})
	testing.expect_value(t, ecs.short_text_string(&p.label), "upper_arm.L")
}

@(test)
what_the_game_cannot_use_is_skipped :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)

	text := `scene 1
entity 0000000000000001
component 999 Gone
	x = 1
component 100 Probe
	small = 300
	ratio = "fast"
	mode = Asleep
	at = [1.5, 0, 0]
	hidden = 4
	removed = 1
	target = @0000000000000077
	big = 9
`
	load(&f.world, nil, parse(t, text))

	e := find(f, 1)
	testing.expect(t, e != 0)
	// The component that the game knows is still added, with the values that fit.
	p := ecs.get(&f.world, e, Probe)
	testing.expect(t, p != nil)
	testing.expect_value(t, p^, Probe{big = 9})
	testing.expect_value(t, len(ecs.entity_components(&f.world, e)), 2)
}

@(test)
fields_flatten_and_hide :: proc(t: ^testing.T) {
	fields := component_fields(Probe, context.temp_allocator)
	names := make([dynamic]string, context.temp_allocator)
	for field in fields {
		append(&names, field.name)
	}
	testing.expect_value(t, len(fields), 15)
	testing.expect_value(t, fields[14].kind, ecs.Field_Kind.Text)
	testing.expect_value(t, fields[13].kind, ecs.Field_Kind.Vector2)
	testing.expect_value(t, fields[12].name, "inner.amount")
	testing.expect_value(t, fields[12].offset, u32(offset_of(Probe, inner)))
	// An array of asset references is a field for each element.
	testing.expect_value(t, fields[11].name, "skins.1")
	testing.expect_value(t, fields[11].offset, u32(offset_of(Probe, skins) + size_of(format.Guid)))
	testing.expect_value(t, fields[11].asset_kind, "material")
	testing.expect_value(t, fields[9].kind, ecs.Field_Kind.Asset)
	testing.expect_value(t, fields[9].asset_kind, "mesh")
	testing.expect_value(t, fields[4].kind, ecs.Field_Kind.Enum)
	testing.expect_value(t, fields[4].enum_values[1], Enum_Value{"Busy", 5})
	testing.expect_value(t, fields[7].kind, ecs.Field_Kind.Position)
}

@(private = "file")
Tagged :: struct {
	tint:  [3]f32 `editor:"color range=0,1"`,
	speed: f32 `editor:"read range=-1,2"`,
	flat:  [2]f32 `editor:"color"`,
	gone:  f32 `editor:"read -"`,
}

@(test)
editor_tags_are_a_list :: proc(t: ^testing.T) {
	fields := component_fields(Tagged, context.temp_allocator)
	testing.expect_value(t, len(fields), 3)
	testing.expect(t, fields[0].color && fields[0].has_range && !fields[0].read_only)
	testing.expect_value(t, fields[0].range_max, 1)
	testing.expect(t, fields[1].read_only && fields[1].has_range)
	testing.expect_value(t, fields[1].range_min, -1)
	// Only a [3]f32 can be a color.
	testing.expect_value(t, fields[2].kind, ecs.Field_Kind.Vector2)
	testing.expect(t, !fields[2].color)
}
@(private = "file")
Setting :: struct($T: typeid) {
	override: bool,
	value:    T,
}

@(private = "file")
Knob :: struct {
	gain:  Setting(f32) `editor:"range=0,4"`,
	level: Setting([3]f32) `editor:"color"`,
}

@(private = "file")
KNOB_DEFAULTS :: Knob {
	gain = {value = 1},
	level = {value = {1, 1, 1}},
}

@(test)
a_setting_that_the_scene_sets_is_overridden :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	ecs.register_component(&f.world.registry, Knob, ecs.Component_Id(101), KNOB_DEFAULTS)

	fields := component_fields(Knob, context.temp_allocator)
	testing.expect_value(t, len(fields), 2)
	testing.expect_value(t, fields[0].name, "gain")
	testing.expect_value(t, fields[0].kind, ecs.Field_Kind.F32)
	testing.expect(t, fields[0].has_override && fields[0].has_range)
	testing.expect_value(
		t,
		fields[0].offset,
		u32(offset_of(Knob, gain) + offset_of(Setting(f32), value)),
	)
	testing.expect_value(t, fields[0].override_offset, u32(offset_of(Knob, gain)))
	testing.expect(t, fields[1].color && fields[1].has_override)

	// What the scene does not set has the defaults, not overridden. A value of 0 is 0.
	load(
		&f.world,
		nil,
		parse(t, "scene 1\nentity 0000000000000001\ncomponent 101 Knob\n\tgain = 0\n"),
	)
	e := find(f, 1)
	knob := ecs.get(&f.world, e, Knob)
	testing.expect_value(t, knob.gain, Setting(f32){true, 0})
	testing.expect_value(t, knob.level, Setting([3]f32){false, {1, 1, 1}})

	// Setting a value keeps the flag as it is: the editor sets the flag with it.
	level := format.Scene_Field {
		name = "level",
		hash = format.scene_field_hash("level"),
		value = {kind = .Number, count = 3, floats = {0.5, 0.5, 0.5, 0}},
	}
	knobs := ecs.query(&f.world, {ecs.changed(ecs.read(&f.world, Knob))})
	since := ecs.take_version(&f.world)
	testing.expect(t, set_field(&f.world, e, 1, 101, level, false, nil))
	testing.expect_value(
		t,
		ecs.get(&f.world, e, Knob).level,
		Setting([3]f32){false, {0.5, 0.5, 0.5}},
	)
	// The edit counts as a change, which is how the editor's scan and the GPU scene see it.
	changed_it := ecs.query_iter(&f.world, knobs, since = since)
	_, knob_changed := ecs.query_next(&changed_it)
	testing.expect(t, knob_changed)
	level_flag := format.Scene_Field {
		name = "level.override",
		hash = format.scene_field_hash("level.override"),
	}
	testing.expect(t, set_field(&f.world, e, 1, 101, level_flag, true, nil))
	testing.expect_value(
		t,
		ecs.get(&f.world, e, Knob).level,
		Setting([3]f32){true, {0.5, 0.5, 0.5}},
	)
	level_flag.value = {
		kind  = .Bool,
		count = 1,
	}
	testing.expect(t, set_field(&f.world, e, 1, 101, level_flag, false, nil))
	testing.expect_value(
		t,
		ecs.get(&f.world, e, Knob).level,
		Setting([3]f32){false, {0.5, 0.5, 0.5}},
	)

	// A reset goes back to the default, not overridden.
	gain := format.Scene_Field {
		name = "gain",
		hash = format.scene_field_hash("gain"),
	}
	testing.expect(t, set_field(&f.world, e, 1, 101, gain, true, nil))
	testing.expect_value(t, ecs.get(&f.world, e, Knob).gain, Setting(f32){false, 1})
}

@(test)
a_scene_keeps_a_setting_that_it_does_not_override :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	ecs.register_component(&f.world.registry, Knob, ecs.Component_Id(101), KNOB_DEFAULTS)

	// The flag can come before the value.
	load(
		&f.world,
		nil,
		parse(
			t,
			"scene 1\nentity 0000000000000001\ncomponent 101 Knob\n\tgain.override = false\n\tgain = 3\n\tlevel.override = true\n",
		),
	)
	knob := ecs.get(&f.world, find(f, 1), Knob)
	testing.expect_value(t, knob.gain, Setting(f32){false, 3})
	testing.expect_value(t, knob.level, Setting([3]f32){true, {1, 1, 1}})
}

// A probe with a value in every field that scenes set, and a target with a scene ID.
@(private = "file")
full_probe :: proc(f: ^Fixture) -> (probe: Probe, target: ecs.Entity) {
	target = ecs.spawn(&f.world)
	ecs.add(&f.world, target, Scene_Entity{id = 0x42})
	probe = {
		flag = true,
		small = -7,
		big = max(u64),
		ratio = 0.1,
		mode = .Busy,
		dir = {1, -2, 3.5},
		turn = quaternion(x = 0, y = 0.7071068, z = 0, w = 0.7071068),
		at = {raw = {1 << 40, -3, 99}},
		target = target,
		model = format.Guid{1 = 9},
		skins = {{2 = 7}, {}},
		span = {0.25, 4},
		label = ecs.short_text("hand.R"),
	}
	probe.inner.amount = 1e-9
	return
}

@(test)
an_encoded_component_loads_back_to_the_same_bytes :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	probe, target := full_probe(f)
	info := ecs.registry_find(&f.world.registry, PROBE_ID)
	fields := encode_fields(&f.world, info, &probe, nil, nil, context.temp_allocator)

	handles := make(map[u64]ecs.Entity, context.temp_allocator)
	handles[0x42] = target
	e := ecs.spawn(&f.world)
	problems := make([dynamic]Problem, context.temp_allocator)
	testing.expect(
		t,
		add_component(
			&f.world,
			e,
			1,
			{id = u64(PROBE_ID), name = "Probe", fields = fields},
			&handles,
			&problems,
		),
	)
	testing.expectf(t, len(problems) == 0, "problems: %v", problems[:])
	loaded := ecs.get(&f.world, e, Probe)
	testing.expect(t, loaded != nil && loaded^ == probe)

	// The defaults are no fields.
	testing.expect_value(
		t,
		len(encode_fields(&f.world, info, &Probe{}, nil, nil, context.temp_allocator)),
		0,
	)
}

@(test)
an_encoded_change_sets_back_to_the_same_bytes :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	before, _ := full_probe(f)
	e := ecs.spawn(&f.world)
	ecs.add(&f.world, e, before)
	after := before
	after.mode = .Idle
	after.at.raw.y += 1
	info := ecs.registry_find(&f.world.registry, PROBE_ID)
	fields := encode_fields(&f.world, info, &after, &before, nil, context.temp_allocator)
	testing.expect_value(t, len(fields), 2)
	handles := make(map[u64]ecs.Entity, context.temp_allocator)
	for field in fields {
		testing.expect(t, set_field(&f.world, e, 1, u64(PROBE_ID), field, false, &handles))
	}
	testing.expect(t, ecs.get(&f.world, e, Probe)^ == after)
}

// A scene replaces the level: load unloads the old one before it adds the scene's entities.
@(test)
loading_a_scene_unloads_the_level :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	before := f.platform.level_generation()
	text := `scene 1
entity 00000000000000a1
name = "Root"
`
	load(&f.world, nil, parse(t, text))
	testing.expect_value(t, f.platform.level_generation(), before + 1)
	testing.expect_value(t, count(f), 1)

	unload_level(&f.world)
	testing.expect_value(t, f.platform.level_generation(), before + 2)
	testing.expect_value(t, count(f), 0)
	testing.expect_value(t, len(ecs.world_scenes(&f.world)), 0)
}
