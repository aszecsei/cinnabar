package render

import "core:math"
import "core:math/linalg"
import "core:slice"

import "cinnabar:core/gpu"
import format "cinnabar:engine/asset/format"
import "cinnabar:engine/ecs"

// Material previews (see docs/rendering/materials.md#material-previews): a frame can draw a material on one mesh into a target of
// its own, as the editor's material editor shows it. A preview draws no world: its mesh, lit by one directional light
// and the ambient light, with the material's prepass and forward pipelines, then the output pass's tone mapping
// through the frame's lookup table. Its records are relative to its camera, which orbits the mesh's middle. It has no
// shadows, no clusters, no history and no exposure.

// The engine's preview meshes, a sphere, a cube and a plane, each 1 m across (lib/engine/content/models/preview.gltf),
// by their .meta file.
PREVIEW_MESHES :: #load("../content/models/preview.gltf.meta", string)

Preview_Shape :: enum {
	Sphere,
	Cube,
	Plane,
}

// An effect preview's ground, a side in meters, and the height above it that its camera orbits (see
// docs/rendering/particles.md#previews).
EFFECT_PREVIEW_GROUND :: 6
EFFECT_PREVIEW_HEIGHT :: 0.75
// The radius, in meters, of a fume's box that the editor's starting distance of 4 m frames. A larger fume's camera is
// farther by its box's radius over this, so the whole fume shows at first and the orbit's zoom keeps its steps (see
// docs/rendering/fumes.md#previews).
FUME_PREVIEW_RADIUS :: 1.5
// The seconds that a preview stays at the end of a sequence that holds or clears before it plays it again, since
// nothing else starts it again (see docs/rendering/fumes.md#previews).
FUME_PREVIEW_REST :: 1.0

// The preview's camera, its light and its background.
PREVIEW_FOV :: math.PI / 4
PREVIEW_NEAR :: 0.01
PREVIEW_LIGHT_COLOR :: [3]f32{3, 2.9, 2.75}
PREVIEW_BACKGROUND :: [4]f32{0.02, 0.022, 0.026, 1}

// Preview_Desc is a preview that a frame draws, in frame memory.
Preview_Desc :: struct {
	// The target, in FRAME_TARGET_FORMAT, in the render target layout, as gpu_preview_target gives it.
	target:     gpu.Texture,
	size:       [2]u32,
	// Which preview this is, below gpu.MAX_PREVIEW_TARGETS: it keeps the pipelines of its unsaved material.
	id:         int,
	// The material or instance, or with effect the effect, or with fume the fume. With data, its blob instead of the
	// cooked one, as the editor's unsaved graph cooks it, and a version that changes with the data.
	material:   format.Guid,
	effect:     bool,
	fume:       bool,
	data:       []byte,
	version:    u32,
	mesh:       format.Guid,
	// The camera turns about the mesh's middle, at a distance in meters.
	rotation:   quaternion128,
	distance:   f32,
	// If not nil, draw_frame sets it when the mesh, the material's pipelines and its textures were ready, so the
	// preview shows the material as it is. A preview that is not complete draws again in a later frame.
	complete:   ^bool,
	// An animation graph's preview (see docs/editor/animation-graph-editor.md#preview): the mesh, in the default material, and
	// posed by this palette when it has one and the mesh a skin. The palette is in frame memory.
	animated:   bool,
	palette:    [][3][4]f32,
	// A preview of many meshes, in place of the mesh and the material, each with its own pose and materials, which a
	// distance of 0 frames (see add_preview_item_passes).
	items:      []Preview_Item,
	// A thumbnail: what it makes resident is not the world's, and can go when it is done. When complete, draw_frame asks
	// for a copy of the target with this ticket, and sets captured if the backend has room.
	capture:    u32,
	captured:   ^bool,
	// A UI document's preview (see docs/editor/ui-editor.md#the-games-side), in place of the mesh and the material: the
	// background, in linear light, or PREVIEW_BACKGROUND if its alpha is 0, and over it what this hook draws into
	// Frame.ui of a frame at the target's size, whose data is ui_data. The hook gives whether all of it drew.
	ui:         proc(f: ^Frame) -> bool,
	ui_data:    rawptr,
	background: [4]f32,
}

// Previews is the previews' state between frames, in the Renderer: the records of the one that a frame draws, and the
// pipelines of each preview's unsaved material.
Previews :: struct {
	instances: gpu.Buffer,
	draws:     gpu.Buffer,
	arguments: gpu.Buffer,
	unsaved:   [gpu.MAX_PREVIEW_TARGETS]Material_Pipeline,
	// Each animated preview's posed copy of its mesh, by the preview's ID.
	skins:     Skin_State,
}

// Preview_Frame is what one preview's passes need, in frame memory.
@(private)
Preview_Frame :: struct {
	renderer:       ^Renderer,
	frame:          ^Frame,
	desc:           ^Preview_Desc,
	pipeline:       ^Material_Pipeline,
	draw_count:     u32,
	records:        gpu.Upload,
	constants:      gpu.Upload,
	instances:      Buffer,
	draws:          Buffer,
	arguments:      Buffer,
	scene:          Texture,
	depth:          Texture,
	target:         Texture,
	// A UI preview's layer, which the output pass puts over the scene, or 0.
	ui:             Texture,
	instance_at:    u32,
	draws_at:       u32,
	args_at:        u32,
	// The camera, relative to the preview's origin.
	camera:         [3]f32,
	// A posed preview: its copy of its mesh, the pass's constants, and its buffers in the graph.
	posed:          bool,
	skin:           Skinned_Instance,
	skin_upload:    gpu.Upload,
	skin_buffers:   [3]Buffer,
	// A preview of many meshes: its runs of draws, and its instances. 0 instances means one.
	bins:           []Preview_Bin,
	instance_count: u32,
}

// preview_mesh is the GUID of one of the engine's preview meshes.
preview_mesh :: proc(shape: Preview_Shape) -> format.Guid {
	meta, _ := format.meta_parse(PREVIEW_MESHES, context.temp_allocator)
	names := [Preview_Shape]string {
		.Sphere = "Sphere",
		.Cube   = "Cube",
		.Plane  = "Plane",
	}
	guid, _ := format.meta_subasset(meta, "mesh", names[shape])
	return guid
}

previews_init :: proc(p: ^Previews, r: ^Renderer) {
	platform := r.platform
	p.instances = platform.gpu_create_buffer(
		{size = MAX_PREVIEW_ITEMS * size_of(Instance_Record), label = "preview instance"},
		nil,
	)
	p.draws = platform.gpu_create_buffer(
		{size = MAX_PREVIEW_DRAWS * size_of(Draw_Record), label = "preview draws"},
		nil,
	)
	p.arguments = platform.gpu_create_buffer(
		{
			size = MAX_PREVIEW_DRAWS * size_of(gpu.Draw_Indirect_Args),
			usage = {.Storage, .Indirect},
			label = "preview arguments",
		},
		nil,
	)
	p.skins.instances = make(map[u32]Skinned_Instance, platform.heap_allocator)
}

previews_destroy :: proc(p: ^Previews, r: ^Renderer) {
	platform := r.platform
	for b in ([]gpu.Buffer{p.instances, p.draws, p.arguments}) {
		platform.gpu_destroy_buffer(b)
	}
	for &u in p.unsaved {
		material_pipeline_destroy(&u, platform)
	}
	for id in 0 ..< u32(gpu.MAX_PREVIEW_TARGETS) {
		skin_release(&p.skins, platform, id)
	}
	delete(p.skins.instances)
	p^ = {}
}

// preview_release gives back what a preview that closed, or that shows another asset, kept between its frames: its posed
// mesh and its fume's clock.
preview_release :: proc(r: ^Renderer, id: int) {
	skin_release(&r.previews.skins, r.platform, u32(id))
	if id >= 0 && id < gpu.MAX_PREVIEW_TARGETS {
		set_fume_preview(&r.fumes, id, nil)
	}
}

// pose_preview readies a preview's posed copy of its mesh and uploads its one job, once the skinning pipeline has
// compiled. A preview that cannot draws its mesh at rest.
@(private = "file")
pose_preview :: proc(f: ^Frame, pf: ^Preview_Frame, mesh: ^Resident_Mesh) {
	r := f.renderer
	platform := r.platform
	desc := pf.desc
	if len(desc.palette) == 0 ||
	   .Skinned not_in mesh.flags ||
	   !pipeline_ready(platform, &r.scene.skins.pipeline) {
		return
	}
	instance, reset, made := skin_instance(
		&r.previews.skins,
		platform,
		r.scene.frame,
		u32(desc.id),
		0,
		mesh.positions,
		mesh.vertex_count,
		mesh.attribute_stride,
	)
	if !made {
		return
	}
	job := Skin_Job {
		rest_positions  = gpu.read_index(mesh.positions),
		rest_attributes = gpu.read_index(mesh.attributes),
		skin            = gpu.read_index(mesh.skin),
		attribute_words = mesh.attribute_stride / 4,
		positions       = gpu.write_index(instance.positions),
		previous        = gpu.write_index(instance.previous),
		attributes      = gpu.write_index(instance.attributes),
		vertex_count    = mesh.vertex_count,
		joint_count     = u32(len(desc.palette)),
		flags           = reset ? SKIN_RESET : 0,
	}
	jobs, jobs_ok := upload_bytes(platform, slice.bytes_from_ptr(&job, size_of(job)))
	palette, palette_ok := upload_bytes(platform, slice.to_bytes(desc.palette))
	if !(jobs_ok && palette_ok) {
		return
	}
	groups := min((mesh.vertex_count + SKIN_GROUP_SIZE - 1) / SKIN_GROUP_SIZE, SKIN_MAX_GROUPS)
	constants := Skin_Constants {
		jobs           = gpu.read_index(jobs.buffer),
		jobs_offset    = jobs.offset,
		palette        = gpu.read_index(palette.buffer),
		palette_offset = palette.offset,
		job_count      = 1,
		stride         = groups * SKIN_GROUP_SIZE,
	}
	upload, ok := upload_bytes(
		platform,
		slice.bytes_from_ptr(&constants, size_of(constants)),
		gpu.PASS_CONSTANTS_ALIGN,
	)
	if !ok {
		return
	}
	pf.posed, pf.skin, pf.skin_upload = true, instance, upload
}

// preview_use gives a preview's material as its frame draws it: from its unsaved blob, with the pipelines that the
// preview keeps for it, or as the scene draws a material.
@(private = "file")
preview_use :: proc(
	r: ^Renderer,
	table: ^Material_Table,
	desc: ^Preview_Desc,
) -> (
	pipeline: ^Material_Pipeline,
	block: u32,
	ok: bool,
) {
	if desc.data == nil {
		use := use_material(r, table, desc.material) or_return
		return &r.materials.pipelines[use.pipeline], use.block, true
	}
	blob := format.material_view(desc.data) or_return
	b := material_block(desc.data, desc.material) or_return
	main := format.material_main_pass(blob)
	if format.material_code(desc.data, blob, b.switches, main, .Vertex) == nil {
		return
	}
	p := &r.previews.unsaved[desc.id]
	if p.material != desc.material ||
	   p.version != desc.version ||
	   p.pipelines[main] == {} && p.over[1] == {} {
		make_pipelines(r, p, desc.data, blob, b.switches)
		p.material, p.version = desc.material, desc.version
	}
	return p, add_block(r, table, b), true
}

// add_preview_passes adds a preview's passes to the frame: one that writes its records, its prepass and its forward
// pass, and the output pass into its target. Without its mesh or its material, it clears the target to the background.
@(private)
add_preview_passes :: proc(f: ^Frame, desc: ^Preview_Desc) {
	if desc.items != nil {
		add_preview_item_passes(f, desc)
		return
	}
	if desc.effect || desc.fume {
		add_effect_preview_passes(f, desc)
		return
	}
	if desc.ui != nil {
		add_ui_preview_passes(f, desc)
		return
	}
	r := f.renderer
	g := f.graph
	platform := r.platform
	desc := desc
	if desc.animated {
		// What an animated preview shows is a mesh's pose, in the default material.
		animated := new(Preview_Desc, platform.frame_allocator)
		animated^ = desc^
		animated.material, animated.data = r.materials.default_guid, nil
		desc = animated
	}
	pf := new(Preview_Frame, platform.frame_allocator)
	pf.renderer, pf.desc, pf.frame = r, desc, f
	size := desc.size
	aspect := f32(size.x) / f32(max(size.y, 1))
	view := View {
		rotation   = desc.rotation,
		projection = Perspective{PREVIEW_FOV, PREVIEW_NEAR},
	}
	view_projection := view_projection(view, aspect)

	table := Material_Table {
		uses  = make(map[format.Guid]Material_Use, platform.frame_allocator),
		bytes = make([dynamic]byte, platform.frame_allocator),
	}
	mesh, mesh_ready := resident_whole_mesh(&r.residency, desc.mesh)
	pipeline, block, material_ok := preview_use(r, &table, desc)
	// A ribbon material draws ribbons, which a preview has none of, so its preview is the background.
	material_ok &&= !pipeline.ribbon
	// A patches material draws one patch in the mesh's place (see docs/rendering/surfaces.md#surfaces).
	patches := material_ok && pipeline.patches
	if (mesh_ready || patches) && material_ok {
		pf.pipeline = pipeline
		pf.draw_count = patches ? 1 : mesh.submesh_count
		// A pipeline that failed is as settled as one that compiled: the preview will not change until its shader does.
		settled := platform.gpu_pipeline_status != nil
		pipelines, count := preview_pipelines(pipeline)
		for p in pipelines[:count] {
			settled &&= p != {} && handle_status(platform, p) != .Compiling
		}
		if desc.complete != nil {
			// The output pass tone maps with the lookup table only once it is baked.
			desc.complete^ = settled && !table.waiting && lut_ready(f) && !desc.animated
		}
		if desc.animated && !patches {
			pose_preview(f, pf, mesh)
		}
		write_preview_records(f, pf, patches ? nil : mesh, block, &table, view_projection)
	}

	pf.target = import_texture(g, desc.target, .Color)
	pf.scene = create_texture(g, {size = size, format = SCENE_FORMAT, label = "preview scene"})
	if pf.constants.data != nil {
		pf.depth = create_texture(g, {size = size, format = DEPTH_FORMAT, label = "preview depth"})
		normals := create_texture(
			g,
			{size = size, format = NORMAL_FORMAT, label = "preview normals"},
		)
		velocity := create_texture(
			g,
			{size = size, format = VELOCITY_FORMAT, label = "preview velocity"},
		)
		roughness := create_texture(
			g,
			{size = size, format = ROUGHNESS_FORMAT, label = "preview roughness"},
		)
		ids := create_texture(g, {size = size, format = ID_FORMAT, label = "preview ids"})
		pf.instances = import_buffer(g, r.previews.instances)
		pf.draws = import_buffer(g, r.previews.draws)
		pf.arguments = import_buffer(g, r.previews.arguments)
		if pf.posed {
			pf.skin_buffers = {
				import_buffer(g, pf.skin.positions),
				import_buffer(g, pf.skin.previous),
				import_buffer(g, pf.skin.attributes),
			}
			skin_pass := add_compute_pass(g, "skin preview", proc(ctx: ^Pass_Context) {
					pf := (^Preview_Frame)(ctx.data)
					pipeline := pf.renderer.scene.skins.pipeline.pipeline
					if pipeline == {} {
						return
					}
					groups := min(
						(pf.skin.vertex_count + SKIN_GROUP_SIZE - 1) / SKIN_GROUP_SIZE,
						SKIN_MAX_GROUPS,
					)
					gpu.cmd_set_pipeline(ctx.cb, pipeline)
					gpu.cmd_set_pass_constants(ctx.cb, pf.skin_upload)
					gpu.cmd_dispatch(ctx.cb, {max(groups, 1), 1, 1})
				}, pf)
			for buffer in pf.skin_buffers {
				write(g, skin_pass, buffer)
			}
		}
		p := add_compute_pass(g, "update preview", update_preview, pf)
		copy_dest(g, p, pf.instances)
		copy_dest(g, p, pf.draws)
		copy_dest(g, p, pf.arguments)
		p = add_render_pass(
			g,
			"preview prepass",
			proc(ctx: ^Pass_Context) {draw_preview(ctx, .Prepass)},
			pf,
		)
		color(g, p, normals, .Clear, store = .Discard)
		color(g, p, velocity, .Clear, store = .Discard)
		color(g, p, roughness, .Clear, {ROUGHNESS_NONE, 0, 0, 0}, .Discard)
		depth(g, p, pf.depth, .Clear)
		declare_preview_draws(g, p, pf)
		if pf.pipeline != nil && material_group(pf.pipeline) != .Opaque {
			// A transparent material's preview blends over the background, as a sorted draw does: it has no moments.
			p = add_render_pass(
				g,
				"preview",
				proc(ctx: ^Pass_Context) {draw_preview(ctx, .Transparent)},
				pf,
			)
			color(g, p, pf.scene, .Clear, PREVIEW_BACKGROUND)
		} else {
			p = add_render_pass(
				g,
				"preview",
				proc(ctx: ^Pass_Context) {draw_preview(ctx, .Forward)},
				pf,
			)
			color(g, p, pf.scene, .Clear, PREVIEW_BACKGROUND)
			color(g, p, ids, .Clear, store = .Discard)
		}
		depth(g, p, pf.depth, .Load, store = .Discard)
		declare_preview_draws(g, p, pf)
	} else {
		p := add_render_pass(g, "preview background", proc(_: ^Pass_Context) {}, pf)
		color(g, p, pf.scene, .Clear, PREVIEW_BACKGROUND)
	}
	p := add_render_pass(g, "preview output", draw_preview_output, pf)
	read(g, p, pf.scene)
	read(g, p, f.lut)
	color(g, p, pf.target, .Discard)
}

// add_ui_preview_passes adds a UI document's preview's passes: the background, a UI layer of the target's size that the
// hook draws into, and the output pass, which puts the layer over the background as a frame's output does.
@(private = "file")
add_ui_preview_passes :: proc(f: ^Frame, desc: ^Preview_Desc) {
	r := f.renderer
	g := f.graph
	platform := r.platform
	pf := new(Preview_Frame, platform.frame_allocator)
	pf.renderer, pf.desc, pf.frame = r, desc, f
	size := desc.size
	pf.target = import_texture(g, desc.target, .Color)
	pf.scene = create_texture(g, {size = size, format = SCENE_FORMAT, label = "preview scene"})
	pf.ui = create_texture(g, {size = size, format = UI_FORMAT, label = "preview ui"})
	background := desc.background.a > 0 ? desc.background : PREVIEW_BACKGROUND
	p := add_render_pass(g, "preview background", proc(_: ^Pass_Context) {}, pf)
	color(g, p, pf.scene, .Clear, background)
	p = add_render_pass(g, "clear preview ui", proc(_: ^Pass_Context) {}, pf)
	color(g, p, pf.ui, .Clear)
	sub := new(Frame, platform.frame_allocator)
	sub^ = {
		renderer    = r,
		graph       = g,
		data        = desc.ui_data,
		size        = size,
		output_size = size,
		scene_size  = size,
		scene       = pf.scene,
		ui          = pf.ui,
		lut         = f.lut,
	}
	ready := desc.ui(sub)
	if desc.complete != nil {
		desc.complete^ = ready && lut_ready(f)
	}
	p = add_render_pass(g, "preview output", draw_preview_output, pf)
	read(g, p, pf.scene)
	read(g, p, pf.ui)
	read(g, p, f.lut)
	color(g, p, pf.target, .Discard)
}

// add_effect_preview_passes adds an effect preview's passes (see docs/rendering/particles.md#previews): a ground of the
// default material under the effect, drawn as a material preview draws its mesh, then the effect's particles and
// sprites with the moments and their composite, on a frame of the preview's own, then the output pass into its
// target. The preview's sprites have buffers of their own, since the frame's are in use, and its particles a history.
// A fume's preview is the same, with the fume's volume, which begin_fumes played, in place of the particles, its box
// on the ground, and the camera about the box's middle once the fume's head is read (see
// docs/rendering/fumes.md#previews).
@(private = "file")
add_effect_preview_passes :: proc(f: ^Frame, desc: ^Preview_Desc) {
	r := f.renderer
	g := f.graph
	platform := r.platform
	ground := new(Preview_Desc, platform.frame_allocator)
	ground^ = desc^
	ground.material, ground.data, ground.mesh = r.materials.default_guid, nil, preview_mesh(.Plane)
	pf := new(Preview_Frame, platform.frame_allocator)
	pf.renderer, pf.desc, pf.frame = r, ground, f
	size := desc.size
	view := View {
		rotation   = desc.rotation,
		projection = Perspective{PREVIEW_FOV, PREVIEW_NEAR},
	}
	aspect := f32(size.x) / f32(max(size.y, 1))
	view_projection := view_projection(view, aspect)
	orbit := [3]f32{0, EFFECT_PREVIEW_HEIGHT, 0}
	ground_scale := f32(EFFECT_PREVIEW_GROUND)
	fume: Maybe(Fume_Preview_View)
	if desc.fume && f.fume_previews != nil && desc.id >= 0 && desc.id < len(f.fume_previews) {
		fume = f.fume_previews[desc.id]
	}
	if v, has_fume := fume.?; has_fume {
		extent := v.bounds_max - v.bounds_min
		orbit = {0, extent.y * 0.5, 0}
		ground_scale = max(ground_scale, 2 * max(extent.x, extent.z))
		ground.distance *= max(1, linalg.length(extent) * 0.5 / FUME_PREVIEW_RADIUS)
	}
	table := Material_Table {
		uses  = make(map[format.Guid]Material_Use, platform.frame_allocator),
		bytes = make([dynamic]byte, platform.frame_allocator),
	}
	// The effect plays before its ground is ready, over the background.
	mesh, mesh_ready := resident_whole_mesh(&r.residency, ground.mesh)
	pipeline, block, material_ok := preview_use(r, &table, ground)
	if mesh_ready && material_ok {
		pf.pipeline = pipeline
		pf.draw_count = mesh.submesh_count
	}
	write_preview_records(
		f,
		pf,
		mesh if pf.draw_count > 0 else nil,
		block,
		&table,
		view_projection,
		orbit,
		ground_scale,
	)
	if desc.complete != nil {
		// An effect or a fume plays, so its preview draws again in every frame that it can.
		desc.complete^ = false
	}
	pf.target = import_texture(g, desc.target, .Color)
	pf.scene = create_texture(g, {size = size, format = SCENE_FORMAT, label = "preview scene"})
	if pf.constants.data == nil {
		p := add_render_pass(g, "preview background", proc(_: ^Pass_Context) {}, pf)
		color(g, p, pf.scene, .Clear, PREVIEW_BACKGROUND)
		p = add_render_pass(g, "preview output", draw_preview_output, pf)
		read(g, p, pf.scene)
		read(g, p, f.lut)
		color(g, p, pf.target, .Discard)
		return
	}

	// The preview's own frame, with the preview's constants as its camera's, and no lights but the preview's one.
	pf.depth = create_texture(g, {size = size, format = DEPTH_FORMAT, label = "preview depth"})
	sub := new(Frame, platform.frame_allocator)
	sub^ = {
		renderer        = r,
		graph           = g,
		view            = view,
		size            = size,
		output_size     = size,
		scene_size      = size,
		view_projection = view_projection,
		projection      = projection_constants(view, aspect),
		scene           = pf.scene,
		depth           = pf.depth,
		normals         = create_texture(
			g,
			{size = size, format = NORMAL_FORMAT, label = "preview normals"},
		),
		exposure        = import_buffer(g, r.post.unit_exposure),
		lut             = f.lut,
	}
	sub.lights = new(Light_Frame, platform.frame_allocator)
	sub.shadows = new(Shadow_Frame, platform.frame_allocator)
	sf := new(Scene_Frame, platform.frame_allocator)
	sf.view_constants = make([]gpu.Upload, 2, platform.frame_allocator)
	sf.view_constants[VIEW_CAMERA], sf.view_constants[VIEW_VIEW_MODEL] = pf.constants, pf.constants
	sub.scene_frame = sf
	if desc.fume {
		// The preview marches at the frame's own view's level, whatever its viewport's toggle, with no shadow views, no
		// clusters and no global illumination: the preview's one light and the ambient light.
		sub.fume_settings = {
			level = f.fume_settings.level,
		}
		if v, has_fume := fume.?; has_fume {
			if shown, has_shown := v.shown.?; has_shown {
				camera := ecs.position_from_meters(
					{f64(pf.camera.x), f64(pf.camera.y), f64(pf.camera.z)},
				)
				fume_view_draws(sub, {shown}, camera)
			}
		}
	} else {
		begin_sprites(sub, nil, &r.sprites.preview)
		begin_preview_particles(sub, desc, pf.camera)
		add_particle_passes(sub)
	}

	velocity := create_texture(
		g,
		{size = size, format = VELOCITY_FORMAT, label = "preview velocity"},
	)
	roughness := create_texture(
		g,
		{size = size, format = ROUGHNESS_FORMAT, label = "preview roughness"},
	)
	ids := create_texture(g, {size = size, format = ID_FORMAT, label = "preview ids"})
	pf.instances = import_buffer(g, r.previews.instances)
	pf.draws = import_buffer(g, r.previews.draws)
	pf.arguments = import_buffer(g, r.previews.arguments)
	p := add_compute_pass(g, "update preview", update_preview, pf)
	copy_dest(g, p, pf.instances)
	copy_dest(g, p, pf.draws)
	copy_dest(g, p, pf.arguments)
	p = add_render_pass(
		g,
		"preview prepass",
		proc(ctx: ^Pass_Context) {draw_preview(ctx, .Prepass)},
		pf,
	)
	color(g, p, sub.normals, .Clear)
	color(g, p, velocity, .Clear, store = .Discard)
	color(g, p, roughness, .Clear, {ROUGHNESS_NONE, 0, 0, 0}, .Discard)
	depth(g, p, pf.depth, .Clear)
	declare_preview_draws(g, p, pf)
	add_particle_history_pass(sub)
	p = add_render_pass(g, "preview", proc(ctx: ^Pass_Context) {draw_preview(ctx, .Forward)}, pf)
	color(g, p, pf.scene, .Clear, PREVIEW_BACKGROUND)
	color(g, p, ids, .Clear, store = .Discard)
	depth(g, p, pf.depth, .Load)
	declare_preview_draws(g, p, pf)
	add_transparency_passes(sub)
	p = add_render_pass(g, "preview output", draw_preview_output, pf)
	read(g, p, pf.scene)
	read(g, p, f.lut)
	color(g, p, pf.target, .Discard)
}

// write_preview_records uploads the preview's records: its instance, relative to its camera, a draw for each submesh,
// the mesh's record, the material table, its light, and its Frame_Constants. Without a mesh, the preview is a
// patches material's one patch, with a surface record in the mesh record's place.
// An effect's preview orbits a point over the preview's origin, with its ground there, scale meters a side.
@(private = "file")
write_preview_records :: proc(
	f: ^Frame,
	pf: ^Preview_Frame,
	mesh: ^Resident_Mesh,
	block: u32,
	table: ^Material_Table,
	view_projection: matrix[4, 4]f32,
	orbit: Maybe([3]f32) = nil,
	scale: f32 = 1,
) {
	r := f.renderer
	platform := r.platform
	desc := pf.desc
	// The mesh's middle is at the orbit's center, and the camera is distance behind it along its own +z.
	center: [3]f32
	if mesh != nil {
		center = mesh.bounds.center
	}
	if o, ok := orbit.?; ok {
		center = o
	}
	camera := linalg.quaternion128_mul_vector3(desc.rotation, [3]f32{0, 0, -desc.distance})
	pf.camera = center + camera
	origin := orbit != nil ? pf.camera : camera
	offset := -center - camera
	rows := [3][4]f32{{scale, 0, 0, offset.x}, {0, scale, 0, offset.y}, {0, 0, scale, offset.z}}
	instance := Instance_Record {
		rows          = rows,
		previous_rows = rows,
	}
	draws := make([]Draw_Record, pf.draw_count, platform.frame_allocator)
	arguments := make([]gpu.Draw_Indirect_Args, pf.draw_count, platform.frame_allocator)
	record: Mesh_Record
	surface: Surface_Record
	if pf.draw_count == 0 {
		// An effect's preview without its ground draws nothing of its own.
	} else if mesh == nil {
		draws[0] = {
			instance = 0,
			mesh     = 0,
			first    = 0,
			material = block,
			count    = SURFACE_PATCH_VERTICES,
		}
		arguments[0] = {
			draw_id        = 0,
			vertex_count   = SURFACE_PATCH_VERTICES,
			instance_count = 1,
		}
		surface = preview_surface(r, pf.pipeline.displacement_bound)
	} else {
		for s in 0 ..< pf.draw_count {
			submesh := mesh.submeshes[s]
			draws[s] = {
				instance = 0,
				mesh     = 0,
				first    = submesh.first_index,
				material = block,
				count    = submesh.index_count,
			}
			arguments[s] = {
				draw_id        = s,
				vertex_count   = submesh.index_count,
				instance_count = 1,
			}
		}
		record = pf.posed ? skinned_mesh_record(mesh, pf.skin) : mesh_record(mesh)
	}
	// The light comes from over the camera's left shoulder, so it turns with the camera.
	direction := linalg.normalize(
		linalg.quaternion128_mul_vector3(desc.rotation, [3]f32{0.55, -0.6, 0.6}),
	)
	light := Light_Record {
		color     = PREVIEW_LIGHT_COLOR,
		type      = .Directional,
		direction = direction,
		shadow    = -1,
		mask      = -1,
	}

	// The records go in one upload, each at its own place. The instance and the draws are copied into the previews'
	// buffers, which the shaders read from their starts.
	bytes := make([dynamic]byte, platform.frame_allocator)
	place :: proc(bytes: ^[dynamic]byte, data: []byte) -> u32 {
		for len(bytes) % 16 != 0 {
			append(bytes, 0)
		}
		at := u32(len(bytes))
		append(bytes, ..data)
		return at
	}
	pf.instance_at = place(&bytes, slice.bytes_from_ptr(&instance, size_of(instance)))
	pf.draws_at = place(&bytes, slice.to_bytes(draws))
	pf.args_at = place(&bytes, slice.to_bytes(arguments))
	mesh_at := place(&bytes, slice.bytes_from_ptr(&record, size_of(record)))
	surface_at := place(&bytes, slice.bytes_from_ptr(&surface, size_of(surface)))
	table_at := place(&bytes, table.bytes[:])
	light_at := place(&bytes, slice.bytes_from_ptr(&light, size_of(light)))
	upload, ok := upload_bytes(platform, bytes[:])
	if !ok {
		return
	}
	pf.records = upload
	preview_write_constants(
		pf,
		r,
		desc,
		upload,
		view_projection,
		origin,
		PREVIEW_NEAR,
		mesh_at,
		surface_at,
		table_at,
		light_at,
	)
}

// preview_write_constants uploads a preview's Frame_Constants, whose records are at those places in its upload.
@(private)
preview_write_constants :: proc(
	pf: ^Preview_Frame,
	r: ^Renderer,
	desc: ^Preview_Desc,
	upload: gpu.Upload,
	view_projection: matrix[4, 4]f32,
	origin: [3]f32,
	near: f32,
	mesh_at, surface_at, table_at, light_at: u32,
) {
	platform := r.platform
	buffer := gpu.read_index(upload.buffer)
	right, up, _ := view_axes({rotation = desc.rotation})
	preview_view := View {
		rotation   = desc.rotation,
		projection = Perspective{PREVIEW_FOV, near},
	}
	constants := Frame_Constants {
		// A billboard faces the orbiting camera.
		camera_right             = {right.x, right.y, right.z, 0},
		camera_up                = {up.x, up.y, up.z, 0},
		previous_camera_right    = {right.x, right.y, right.z, 0},
		previous_camera_up       = {up.x, up.y, up.z, 0},
		view_projection          = view_projection,
		previous_view_projection = view_projection,
		cluster_view_projection  = view_projection,
		projection               = projection_constants(
			preview_view,
			f32(desc.size.x) / f32(max(desc.size.y, 1)),
		),
		// The preview's world has its origin at the mesh's middle, or an effect's at the effect.
		origin_offset            = {origin.x, origin.y, origin.z, 0},
		ambient                  = ambient_constants(DEFAULT_AMBIENT),
		instances                = gpu.read_index(r.previews.instances),
		draws                    = gpu.read_index(r.previews.draws),
		meshes                   = buffer,
		materials                = buffer,
		sampler_index            = gpu.sampler_index(r.materials.sampler),
		time                     = frame_time(r),
		previous_time            = frame_time(r),
		meshes_offset            = upload.offset + mesh_at,
		materials_offset         = upload.offset + table_at,
		surfaces                 = buffer,
		surfaces_offset          = upload.offset + surface_at,
		lights                   = buffer,
		lights_offset            = upload.offset + light_at,
		directional_count        = 1,
		near                     = near,
		shadow_sampler           = gpu.sampler_index(r.shadows.sampler),
		screen_size              = {f32(desc.size.x), f32(desc.size.y)},
		exposure                 = gpu.read_index(r.post.unit_exposure),
		ltc_matrix               = gpu.read_index(r.lights.ltc_matrix),
		ltc_amplitude            = gpu.read_index(r.lights.ltc_amplitude),
		ltc_sampler              = gpu.sampler_index(r.lights.ltc_sampler),
		// A preview samples the pool's pages and asks for none, so it has no feedback.
		texture_records          = gpu.read_index(r.residency.texture_pool.records),
		texture_pages            = gpu.read_index(r.residency.texture_pool.table),
	}
	constants_upload, ok := platform.gpu_upload(size_of(Frame_Constants), gpu.PASS_CONSTANTS_ALIGN)
	if !ok {
		return
	}
	pf.constants = constants_upload
	(^Frame_Constants)(raw_data(pf.constants.data))^ = constants
}

@(private)
declare_preview_draws :: proc(g: ^Graph, p: Pass, pf: ^Preview_Frame) {
	indirect_buffer(g, p, pf.arguments)
	read(g, p, pf.draws)
	read(g, p, pf.instances)
	declare_texture_pool_reads(g, p, pf.frame.texture_pool)
	if pf.posed {
		for buffer in pf.skin_buffers {
			read(g, p, buffer)
		}
	}
}

@(private)
update_preview :: proc(ctx: ^Pass_Context) {
	pf := (^Preview_Frame)(ctx.data)
	g := ctx.graph
	u := pf.records
	gpu.cmd_copy_buffer(
		ctx.cb,
		u.buffer,
		u.offset + pf.instance_at,
		gpu_buffer(g, pf.instances),
		0,
		max(pf.instance_count, 1) * size_of(Instance_Record),
	)
	if pf.draw_count == 0 {
		return
	}
	gpu.cmd_copy_buffer(
		ctx.cb,
		u.buffer,
		u.offset + pf.draws_at,
		gpu_buffer(g, pf.draws),
		0,
		pf.draw_count * size_of(Draw_Record),
	)
	gpu.cmd_copy_buffer(
		ctx.cb,
		u.buffer,
		u.offset + pf.args_at,
		gpu_buffer(g, pf.arguments),
		0,
		pf.draw_count * size_of(gpu.Draw_Indirect_Args),
	)
}

// preview_pipelines are the pipelines that a preview draws with: an opaque material's prepass and forward pass, or a
// transparent one's passes over the scene, its back faces first.
@(private)
preview_pipelines :: proc(p: ^Material_Pipeline) -> (pipelines: [2]gpu.Pipeline, count: int) {
	if material_group(p) == .Opaque {
		return {p.pipelines[.Prepass], p.pipelines[.Forward]}, 2
	}
	if p.two_sided {
		return p.over, 2
	}
	return {p.over[1], {}}, 1
}

@(private = "file")
draw_preview :: proc(ctx: ^Pass_Context, pass: format.Material_Pass) {
	pf := (^Preview_Frame)(ctx.data)
	if pf.draw_count == 0 {
		return
	}
	pipelines := [2]gpu.Pipeline{{}, pf.pipeline.pipelines[pass]}
	if pass == .Transparent {
		pipelines = pf.pipeline.over
	}
	cb := ctx.cb
	gpu.cmd_set_stencil_reference(cb, 0)
	for pipeline in pipelines {
		if pipeline == {} {
			continue
		}
		gpu.cmd_set_pipeline(cb, pipeline)
		gpu.cmd_set_pass_constants(cb, pf.constants)
		if pass == .Forward || pass == .Transparent {
			white := gpu.read_index(pf.renderer.materials.defaults[.White])
			push := Material_Push {
				shadow_atlas      = white,
				shadow_mask       = white,
				ambient_occlusion = white,
				fog               = white,
				gi_diffuse        = white,
				gi_specular       = white,
				aerial            = white,
			}
			gpu.cmd_push_constants(cb, &push)
		}
		gpu.cmd_draw_indirect(cb, gpu_buffer(ctx.graph, pf.arguments), 0, pf.draw_count)
	}
}

@(private)
draw_preview_output :: proc(ctx: ^Pass_Context) {
	pf := (^Preview_Frame)(ctx.data)
	g := ctx.graph
	output := pf.renderer.output_pipelines[.Sdr].pipeline
	if output == {} {
		return
	}
	push := output_push(pf.frame, gpu_texture(g, pf.scene), .Sdr)
	push.size, push.origin = pf.desc.size, {}
	if pf.ui != 0 {
		push.ui, push.has_ui = gpu.read_index(gpu_texture(g, pf.ui)), 1
	}
	gpu.cmd_set_pipeline(ctx.cb, output)
	gpu.cmd_push_constants(ctx.cb, &push)
	gpu.cmd_draw(ctx.cb, 3)
}
