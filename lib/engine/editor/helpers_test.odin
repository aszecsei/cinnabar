package editor

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:testing"

import "cinnabar:core"
import "cinnabar:engine/ai"
import "cinnabar:engine/asset"
import format "cinnabar:engine/asset/format"
import "cinnabar:engine/cut"
import "cinnabar:engine/debug"
import "cinnabar:engine/ecs"
import "cinnabar:engine/editor/link"
import "cinnabar:engine/nav"
import "cinnabar:engine/render"
import "cinnabar:engine/scene"
import "cinnabar:engine/volume"

@(private = "file")
Helper_Fixture :: struct {
	platform: core.Platform_API,
	frame:    virtual.Arena,
	world:    ecs.World,
	editor:   Editor,
	lines:    debug.Draw,
	nav:      nav.State,
}

@(private = "file")
helper_setup :: proc(t: ^testing.T) -> ^Helper_Fixture {
	f := new(Helper_Fixture)
	testing.expect(t, virtual.arena_init_growing(&f.frame) == nil)
	f.platform = {
		frame_allocator = virtual.arena_allocator(&f.frame),
		heap_allocator = runtime.heap_allocator(),
		time_seconds = proc() -> f64 {return 0},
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
	volume.register_components(&f.world.registry)
	cut.register_components(&f.world.registry)
	render.register_components(&f.world.registry)
	scene.register_components(&f.world.registry)
	nav.register_components(&f.world.registry)
	ai.register_components(&f.world.registry)
	init(&f.editor, &f.platform, nil, navigation = &f.nav)
	debug.init(&f.lines, runtime.heap_allocator())
	// Linked, as an editor's first poll makes it, with a scene view open, whose settings choose the helpers.
	f.editor.session.connection = 1
	f.editor.session.view.viewports[0].open = Viewport_Open {
		kind = .Scene,
		size = {64, 64},
	}
	return f
}

@(private = "file")
helper_teardown :: proc(f: ^Helper_Fixture) {
	debug.destroy(&f.lines)
	destroy(&f.editor)
	ecs.destroy(&f.world)
	virtual.arena_destroy(&f.frame)
	free(f)
}

@(private = "file")
spawn_with :: proc(f: ^Helper_Fixture, component: $T) -> ecs.Entity {
	e := ecs.spawn(&f.world)
	ecs.add(&f.world, e, ecs.TRANSFORM_IDENTITY)
	ecs.add(&f.world, e, component)
	return e
}

// line_count draws the helpers and counts their lines.
@(private = "file")
line_count :: proc(f: ^Helper_Fixture) -> int {
	debug.end_frame(&f.lines)
	draw_helpers(&f.editor, &f.world, &f.lines)
	return len(debug.frame_lines(&f.lines))
}

@(test)
helpers_draw_the_shapes_of_the_selection_or_of_everything :: proc(t: ^testing.T) {
	when !debug.DEBUG_DRAW {
		return
	}
	f := helper_setup(t)
	defer helper_teardown(f)
	spot := spawn_with(f, render.Spot_Light{intensity = 1, inner_angle = 0.2})
	quad := spawn_with(f, render.Quad_Light{intensity = 1})
	box := spawn_with(f, volume.Volume{shape = .Box, blend_distance = 1})
	spawn_with(f, volume.Volume{shape = .Global})

	// Without a selection, the default draws nothing; with None, nothing draws even for the selection.
	testing.expect_value(t, line_count(f), 0)
	f.editor.session.view.viewports[0].settings.helpers = .Selected
	append(&f.editor.session.view.selection, quad)
	// A quad's four edges and its normal's arrow.
	quad_lines := line_count(f)
	testing.expect(t, quad_lines > 4)

	clear(&f.editor.session.view.selection)
	append(&f.editor.session.view.selection, box)
	// A box of 12 edges, and its blend's.
	testing.expect_value(t, line_count(f), 24)

	// All: the spot light's cones, the quad and the box too. The global volume has no shape.
	f.editor.session.view.viewports[0].settings.helpers = .All
	all := line_count(f)
	testing.expect(t, all > 24 + quad_lines)
	// A hidden entity has none.
	append(&f.editor.session.view.hidden, spot)
	testing.expect(t, line_count(f) < all)
	f.editor.session.view.viewports[0].settings.helpers = link.Helper_Mode.None
	testing.expect_value(t, line_count(f), 0)
}

// The shapes are the frame's debug lines, so the open scene view with the lowest number chooses them for all: a closed
// view, the Game view and a higher number choose nothing.
@(test)
the_helpers_take_the_mode_of_the_lowest_open_scene_view :: proc(t: ^testing.T) {
	when !debug.DEBUG_DRAW {
		return
	}
	f := helper_setup(t)
	defer helper_teardown(f)
	spawn_with(f, render.Quad_Light{intensity = 1})
	viewports := &f.editor.session.view.viewports
	// Viewport 0 is open as a scene view with no helpers, viewport 1 is the Game view, and 2 and 3 are scene views.
	viewports[0].settings.helpers = .None
	viewports[1].open = Viewport_Open {
		kind = .Game,
	}
	viewports[1].settings.helpers = .All
	viewports[2].open = Viewport_Open {
		kind = .Scene,
	}
	viewports[2].settings.helpers = .All
	viewports[3].open = Viewport_Open {
		kind = .Scene,
	}
	viewports[3].settings.helpers = .Selected
	testing.expect_value(t, line_count(f), 0)

	// Without viewport 0, the next scene view chooses; the Game view never does.
	viewports[0].open = nil
	all := line_count(f)
	testing.expect(t, all > 0)
	viewports[2].open = nil
	testing.expect_value(t, line_count(f), 0)
	// The viewport is open only as a Game view, or none: no shapes.
	viewports[3].open = nil
	testing.expect_value(t, line_count(f), 0)
	// A viewport that is closed keeps its settings, which an open one takes again.
	viewports[2].open = Viewport_Open {
		kind = .Scene,
	}
	testing.expect_value(t, line_count(f), all)
}

// A reflection probe draws its influence box, the fade inside it with a blend, and its projection box with box
// projection.
@(test)
a_reflection_probe_draws_its_boxes :: proc(t: ^testing.T) {
	when !debug.DEBUG_DRAW {
		return
	}
	f := helper_setup(t)
	defer helper_teardown(f)
	probe := spawn_with(f, render.Reflection_Probe{extent = {2, 1, 3}})
	f.editor.session.view.viewports[0].settings.helpers = .All
	testing.expect_value(t, line_count(f), 12)
	ecs.get(&f.world, probe, render.Reflection_Probe).blend_distance = 0.5
	testing.expect_value(t, line_count(f), 24)
	ecs.get(&f.world, probe, render.Reflection_Probe).box_projection = true
	// Not selected, the three boxes are grey; with Selected, only the selection has them.
	testing.expect_value(t, line_count(f), 36)
	f.editor.session.view.viewports[0].settings.helpers = .Selected
	testing.expect_value(t, line_count(f), 0)
	append(&f.editor.session.view.selection, probe)
	testing.expect_value(t, line_count(f), 36)
}

// A decal draws its box and an arrow along its projection, and none while its box has no size.
@(test)
a_decal_draws_its_box_and_projection :: proc(t: ^testing.T) {
	when !debug.DEBUG_DRAW {
		return
	}
	f := helper_setup(t)
	defer helper_teardown(f)
	decal := spawn_with(f, render.DEFAULT_DECAL)
	f.editor.session.view.viewports[0].settings.helpers = .All
	testing.expect(t, line_count(f) > 12)
	ecs.get(&f.world, decal, render.Decal).extent.z = 0
	testing.expect_value(t, line_count(f), 0)
}

// A fume renderer draws the box of its sequence's every frame, once the renderer has loaded its fume.
@(test)
a_fume_renderer_draws_its_sequences_box :: proc(t: ^testing.T) {
	when !debug.DEBUG_DRAW {
		return
	}
	f := helper_setup(t)
	defer helper_teardown(f)
	dir, err := os.make_directory_temp("", "helpers_test_*", context.temp_allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(dir)
	f.platform.asset_allocator = runtime.heap_allocator()
	f.platform.file_read, f.platform.file_modified = core.file_read, core.file_modified
	assets: asset.Assets
	asset.init(&assets, &f.platform, asset.loose_cache(dir))
	defer asset.destroy(&assets)
	f.editor.assets = &assets
	defer f.editor.assets = nil

	guid := format.Guid {
		0 = 0x46,
	}
	blob := format.fume_write(
		{
			guid = guid,
			key = 1,
			frame_count = 1,
			mip_count = 1,
			rate = 30,
			voxel = 0.1,
			bounds_min = {-1, 0, -1},
			bounds_max = {1, 2, 1},
			frames = {{}},
			source_path = "game/fumes/test.fume",
		},
		context.temp_allocator,
	)
	buffer: [32]u8
	path := fmt.tprintf("%s/%s.blob", dir, format.guid_format(guid, &buffer))
	testing.expect(t, os.write_entire_file(path, blob) == nil)
	spawn_with(f, render.Fume_Renderer{fume = guid})
	f.editor.session.view.viewports[0].settings.helpers = .All
	testing.expect_value(t, line_count(f), 0)
	h, loaded := asset.load(&assets, guid)
	testing.expect(t, loaded)
	defer asset.unload(&assets, h)
	testing.expect_value(t, line_count(f), 12)
}

@(test)
icons_mark_lights_volumes_and_cameras :: proc(t: ^testing.T) {
	f := helper_setup(t)
	defer helper_teardown(f)
	lamp := spawn_with(f, render.Point_Light{color = {1, 0.5, 0}, intensity = 1})
	sun := spawn_with(f, render.Directional_Light{intensity = 1})
	spawn_with(f, volume.Volume{})
	spawn_with(f, render.Camera{})
	spawn_with(f, render.DEFAULT_DECAL)
	// A plain entity has no icon.
	plain := ecs.spawn(&f.world)
	ecs.add(&f.world, plain, ecs.TRANSFORM_IDENTITY)

	icons := icon_instances(&f.world, {}, context.temp_allocator)
	testing.expect_value(t, len(icons), 5)
	testing.expect_value(t, icons[0].entity, lamp)
	decals := 0
	for icon in icons {
		decals += icon.kind == .Decal ? 1 : 0
	}
	testing.expect_value(t, decals, 1)
	testing.expect_value(t, icons[0].kind, Icon_Kind.Point_Light)
	testing.expect_value(t, icons[0].color, [3]f32{1, 0.5, 0})
	// A color of 0 is white.
	testing.expect_value(t, icons[1].color, [3]f32{1, 1, 1})

	append(&f.editor.session.view.hidden, sun)
	icons = icon_instances(&f.world, visibility(&f.editor, &f.world), context.temp_allocator)
	testing.expect_value(t, len(icons), 4)
	for icon in icons {
		testing.expect(t, icon.entity != sun)
	}

	// A reflection probe's icon has its cube, once captured, and none before or without a renderer.
	probe := spawn_with(f, render.Reflection_Probe{})
	icons = icon_instances(&f.world, {}, context.temp_allocator)
	testing.expect_value(t, icons[len(icons) - 1].kind, Icon_Kind.Reflection_Probe)
	testing.expect_value(t, icons[len(icons) - 1].cube, -1)
	renderer := new(render.Renderer)
	defer free(renderer)
	renderer.reflection_probes.params.probes = 1
	renderer.reflection_probes.slots[0] = {
		used   = true,
		entity = probe,
	}
	icons = icon_instances(&f.world, {}, context.temp_allocator, renderer)
	testing.expect_value(t, icons[len(icons) - 1].cube, -1)
	renderer.reflection_probes.slots[0].cube = render.Reflection_Probe_Cube {
		index = 1,
	}
	icons = icon_instances(&f.world, {}, context.temp_allocator, renderer)
	testing.expect_value(t, icons[len(icons) - 1].entity, probe)
	testing.expect_value(t, icons[len(icons) - 1].cube, 1)
}

@(test)
a_pick_covers_the_scenes_pixels_under_it :: proc(t: ^testing.T) {
	frame := Viewport_Frame {
		size        = {640, 360},
		output_size = {1280, 720},
	}
	// A click at a pixel picks the scene's pixel under it.
	testing.expect_value(
		t,
		scale_pick({id = 3, x = 101, y = 51, width = 1, height = 1}, frame),
		link.Pick_Request{id = 3, x = 50, y = 25, width = 1, height = 1},
	)
	// A box covers every scene pixel that it touches.
	testing.expect_value(
		t,
		scale_pick({x = 101, y = 50, width = 4, height = 2}, frame),
		link.Pick_Request{x = 50, y = 25, width = 3, height = 1},
	)
	// At the frame's size, the pick is as it was.
	same := Viewport_Frame {
		size        = {1280, 720},
		output_size = {1280, 720},
	}
	testing.expect_value(
		t,
		scale_pick({x = 7, y = 9, width = 1, height = 1}, same),
		link.Pick_Request{x = 7, y = 9, width = 1, height = 1},
	)
}

// A navmesh of the volume 0x100 for the agent type 0: a floor of two 1 m squares from x = 0 to 2, z = 0 to 1, which
// meet at x = 1, in one tile.
@(private = "file")
nav_floor :: proc(f: ^Helper_Fixture) {
	square :: proc(x: f32) -> [4][3]f32 {
		return {{x, 0, 0}, {x, 0, 1}, {x + 1, 0, 1}, {x + 1, 0, 0}}
	}
	vertices := make([dynamic][3]f32, context.temp_allocator)
	left, right := square(0), square(1)
	append(&vertices, ..left[:])
	append(&vertices, ..right[:])
	none := u16(format.NAV_NONE)
	data := format.nav_mesh_write(
		{
			agent = {
				name = "Human",
				radius = 0.25,
				height = 1.8,
				step_height = 0.3,
				max_slope = 45,
			},
			cell_size = 0.25,
			cell_height = 0.1,
			tile_size = 2,
			tiles_x = 1,
			tiles_z = 1,
			bounds_min = {0, -1, 0},
			bounds_max = {2, 1, 1},
			tiles = {
				{
					bounds_min = {0, -1, 0},
					bounds_max = {2, 1, 1},
					vertex_count = 8,
					polygon_count = 2,
					detail_vertex_count = 8,
					detail_triangle_count = 4,
				},
			},
			vertices = vertices[:],
			polygons = {
				{
					vertices = {0, 1, 2, 3, 0, 0},
					neighbors = {none, none, 1, none, 0, 0},
					vertex_count = 4,
				},
				{
					vertices = {4, 5, 6, 7, 0, 0},
					neighbors = {0, none, none, none, 0, 0},
					vertex_count = 4,
				},
			},
			details = {{0, 4, 0, 2}, {4, 4, 2, 2}},
			detail_vertices = vertices[:],
			detail_triangles = {{0, 1, 2, 0}, {0, 2, 3, 0}, {0, 1, 2, 0}, {0, 2, 3, 0}},
		},
		context.temp_allocator,
	)
	aligned, _ := mem.alloc_bytes_non_zeroed(len(data), format.BLOB_ALIGN, context.temp_allocator)
	copy(aligned, data)
	view, ok := nav.view_of(aligned, {handle = {1, 1}, version = 1}, {}, 0x100)
	assert(ok)
	views := make([]nav.Mesh_View, 1, context.temp_allocator)
	views[0] = view
	f.nav.frame = views
}

// A selected navigation volume draws its navmesh: the floor's 6 walls, the edge between its squares, and its tile.
@(test)
a_selected_volume_draws_its_navmesh :: proc(t: ^testing.T) {
	when !debug.DEBUG_DRAW {
		return
	}
	f := helper_setup(t)
	defer helper_teardown(f)
	nav_floor(f)
	e := spawn_with(f, volume.Volume{shape = .Box})
	ecs.add(&f.world, e, nav.Nav_Mesh_Volume{})
	ecs.add(&f.world, e, scene.Scene_Entity{id = 0x100})
	f.editor.session.view.viewports[0].settings.helpers = .Selected
	append(&f.editor.session.view.selection, e)
	testing.expect_value(t, line_count(f), 12 + 6 + 1 + 4)
	// Another volume's navmeshes are not its own.
	ecs.get_write(&f.world, e, scene.Scene_Entity).id = 0x200
	testing.expect_value(t, line_count(f), 12)
}

// The Navigation Path tool's points draw as spheres, and with a goal, the path between them for each agent type; a
// selected agent draws its path to the goal.
@(test)
the_nav_probe_draws_paths :: proc(t: ^testing.T) {
	when !debug.DEBUG_DRAW {
		return
	}
	f := helper_setup(t)
	defer helper_teardown(f)
	nav_floor(f)
	f.editor.session.view.viewports[0].settings.helpers = .Selected
	probe := &f.editor.session.view.nav_probe
	testing.expect_value(t, line_count(f), 0)
	append(probe, ecs.World_Position{}, ecs.position_from_meters({1.5, 0, 0.5}))
	spheres := 2 * 3 * debug.CIRCLE_SEGMENTS
	// A straight path of two corners: its leg and a cross at each.
	testing.expect_value(t, line_count(f), spheres + 5)
	// Off the floor: the spheres only.
	probe[0] = ecs.position_from_meters({-9, 0, -9})
	testing.expect_value(t, line_count(f), spheres)
	// A selected agent's path, from where it stands to the goal.
	agent := spawn_with(f, nav.Nav_Path{})
	ecs.get_write(&f.world, agent, ecs.Transform).position = ecs.position_from_meters(
		{0.5, 0, 0.5},
	)
	append(&f.editor.session.view.selection, agent)
	testing.expect_value(t, line_count(f), spheres + 5)
}

// A selected perceiver draws its cone in Edit: the circle at its range and its four edges, or a sphere for a cone wider
// than a half sphere. One that is not selected draws none.
@(test)
a_selected_perceiver_draws_its_cone :: proc(t: ^testing.T) {
	when !debug.DEBUG_DRAW {
		return
	}
	f := helper_setup(t)
	defer helper_teardown(f)
	f.editor.session.view.viewports[0].settings.helpers = .All
	e := spawn_with(f, ai.DEFAULT_PERCEIVER)
	testing.expect_value(t, line_count(f), 0)
	append(&f.editor.session.view.selection, e)
	testing.expect_value(t, line_count(f), debug.CIRCLE_SEGMENTS + 4)
	ecs.get_write(&f.world, e, ai.Perceiver).half_angle = 120
	testing.expect_value(t, line_count(f), 3 * debug.CIRCLE_SEGMENTS)
}

// While the game plays, a selected perceiver draws its cone, the rays of its last sight check and what it remembers,
// and no other helper draws. One that is not selected draws nothing.
@(test)
a_playing_perceiver_draws_its_rays_and_memory :: proc(t: ^testing.T) {
	when !debug.DEBUG_DRAW {
		return
	}
	f := helper_setup(t)
	defer helper_teardown(f)
	f.editor.session.view.viewports[0].settings.helpers = .All
	e := spawn_with(f, ai.DEFAULT_PERCEIVER)
	spawn_with(f, render.Point_Light{})
	// The AI's pool, with the perceiver in its first slot, as the ai perceive system leaves it.
	agents: ai.State
	agents.world = &f.world
	memory := ai.Perception_Memory {
		count     = 2,
		ray_count = 2,
	}
	memory.entries[0] = {
		entity = 7,
		seen   = true,
	}
	memory.entries[1] = {
		entity   = 8,
		position = ecs.position_from_meters({0, 0, 3}),
	}
	memory.rays[0] = {
		to = ecs.position_from_meters({0, 1, 5}),
	}
	memory.rays[1] = {
		to      = ecs.position_from_meters({1, 1, 5}),
		blocked = true,
	}
	agents.agents.slots = make([dynamic]ai.Agent_Slot, context.temp_allocator)
	agents.agents.generations = make([dynamic]u32, context.temp_allocator)
	append(
		&agents.agents.slots,
		ai.Agent_Slot{entity = e, phase = ai.Agent_Ready{perception = &memory}},
	)
	append(&agents.agents.generations, 1)
	ecs.add(&f.world, e, ai.Agent_State{agent = {0, 1}})
	f.editor.ai = &agents
	f.editor.session.mode = Mode_Play{}
	testing.expect_value(t, line_count(f), 0)
	append(&f.editor.session.view.selection, e)
	spheres := 2 * 3 * debug.CIRCLE_SEGMENTS
	testing.expect_value(t, line_count(f), debug.CIRCLE_SEGMENTS + 4 + 2 + spheres)
	f.editor.session.mode = Mode_Paused{}
	testing.expect_value(t, line_count(f), debug.CIRCLE_SEGMENTS + 4 + 2 + spheres)
	f.editor.session.view.viewports[0].settings.helpers = .None
	testing.expect_value(t, line_count(f), 0)
}

// A selected agent of the crowd draws its avoidance radius in Edit. One that is not selected draws none.
@(test)
a_selected_nav_agent_draws_its_radius :: proc(t: ^testing.T) {
	when !debug.DEBUG_DRAW {
		return
	}
	f := helper_setup(t)
	defer helper_teardown(f)
	f.editor.session.view.viewports[0].settings.helpers = .All
	e := spawn_with(f, nav.DEFAULT_NAV_AGENT)
	testing.expect_value(t, line_count(f), 0)
	append(&f.editor.session.view.selection, e)
	testing.expect_value(t, line_count(f), debug.CIRCLE_SEGMENTS)
}

// While the game plays, a selected agent of the crowd draws its last tick: its corners, a line to each neighbor, and
// its desired and chosen velocities as arrows. One that is not selected draws nothing.
@(test)
a_playing_nav_agent_draws_its_corners_neighbors_and_velocities :: proc(t: ^testing.T) {
	when !debug.DEBUG_DRAW {
		return
	}
	f := helper_setup(t)
	defer helper_teardown(f)
	f.editor.session.view.viewports[0].settings.helpers = .All
	e := spawn_with(f, nav.DEFAULT_NAV_AGENT)
	other := spawn_with(f, nav.DEFAULT_NAV_AGENT)
	ecs.get_write(&f.world, other, ecs.Transform).position = ecs.position_from_meters({1, 0, 0})
	// The crowd's pool, with the agent in its first slot, as the crowd system leaves it.
	info := nav.Crowd_Debug {
		corners = {
			0 = ecs.position_from_meters({0, 0, 0}),
			1 = ecs.position_from_meters({0, 0, 4}),
		},
		corner_count = 2,
		neighbor_count = 1,
		desired = {0, 0, 2},
		velocity = {0.5, 0, 1.5},
	}
	info.neighbors[0] = other
	f.nav.crowd.slots = make([dynamic]nav.Crowd_Slot, context.temp_allocator)
	f.nav.crowd.generations = make([dynamic]u32, context.temp_allocator)
	append(
		&f.nav.crowd.slots,
		nav.Crowd_Slot{entity = e, phase = nav.Crowd_Arrived{}, debug = info},
	)
	append(&f.nav.crowd.generations, 1)
	ecs.add(&f.world, e, nav.Nav_Agent_State{crowd = {0, 1}})
	f.editor.session.mode = Mode_Play{}
	testing.expect_value(t, line_count(f), 0)
	append(&f.editor.session.view.selection, e)
	// The path between the corners and a cross at each, the neighbor's line, and two arrows of a line and a head of four.
	want := 1 + 2 * 2 + 1 + 2 * 5
	testing.expect_value(t, line_count(f), want)
	f.editor.session.mode = Mode_Paused{}
	testing.expect_value(t, line_count(f), want)
	f.editor.session.view.viewports[0].settings.helpers = .None
	testing.expect_value(t, line_count(f), 0)
}

// The world view draws each scene that is not persistent as its bounds and a box at its load distance, the active scene
// in its own color, in Edit and in Play, and the preview as a sphere. With no helpers, it draws nothing.
@(test)
the_world_view_draws_the_bounds_of_its_scenes :: proc(t: ^testing.T) {
	when !debug.DEBUG_DRAW {
		return
	}
	f := helper_setup(t)
	defer helper_teardown(f)
	f.editor.session.view.viewports[0].settings.helpers = .Selected
	far := ecs.position_from_meters({1.5e11, 0, 0})
	near := ecs.position_offset(far, {40, 10, 20})
	scenes := []link.World_View_Scene {
		{min = far.raw, max = near.raw, load_distance = 25, active = true},
		{min = far.raw, max = near.raw},
		{persistent = true},
	}
	handle_world_view(&f.editor.session.view, {scenes = scenes})
	testing.expect_value(t, line_count(f), 3 * 12)
	lines := debug.frame_lines(&f.lines)
	// The bounds: from the minimum corner to the maximum, exact far from the origin.
	testing.expect_value(t, ecs.position_sub(near, far), [3]f32{40, 10, 20})
	testing.expect(t, lines[0].color != lines[24].color)
	testing.expect(t, lines[12].color.a < lines[0].color.a)

	f.editor.session.mode = Mode_Play{}
	testing.expect_value(t, line_count(f), 3 * 12)

	preview := []link.Nav_Probe_Point{{position = far.raw}}
	handle_world_view(&f.editor.session.view, {scenes = scenes, preview = preview})
	testing.expect_value(t, line_count(f), 3 * 12 + 3 * debug.CIRCLE_SEGMENTS)

	f.editor.session.view.viewports[0].settings.helpers = .None
	testing.expect_value(t, line_count(f), 0)
	handle_world_view(&f.editor.session.view, {})
	f.editor.session.view.viewports[0].settings.helpers = .All
	testing.expect_value(t, line_count(f), 0)
}

@(test)
a_selected_cutter_draws_its_box_at_its_scale :: proc(t: ^testing.T) {
	when !debug.DEBUG_DRAW {
		return
	}
	f := helper_setup(t)
	defer helper_teardown(f)
	cutter := spawn_with(f, format.DEFAULT_MESH_CUTTER)
	ecs.get(&f.world, cutter, ecs.Transform).scale = {2, 4, 1}
	f.editor.session.view.viewports[0].settings.helpers = .Selected
	testing.expect_value(t, line_count(f), 0)

	// The default extents, 0.5 each way, times the scale: a box of 2 by 4 by 1 m in 12 edges.
	append(&f.editor.session.view.selection, cutter)
	testing.expect_value(t, line_count(f), 12)
	lo, hi := [3]f64{max(f64), max(f64), max(f64)}, [3]f64{min(f64), min(f64), min(f64)}
	for l in debug.frame_lines(&f.lines) {
		for p in ([2]ecs.World_Position{l.a, l.b}) {
			m := ecs.position_to_meters(p)
			lo, hi =
				{min(lo.x, m.x), min(lo.y, m.y), min(lo.z, m.z)},
				{max(hi.x, m.x), max(hi.y, m.y), max(hi.z, m.z)}
		}
	}
	size := hi - lo
	testing.expectf(
		t,
		abs(size.x - 2) < 1e-4 && abs(size.y - 4) < 1e-4 && abs(size.z - 1) < 1e-4,
		"size %v",
		size,
	)
}
