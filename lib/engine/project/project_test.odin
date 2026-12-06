package project

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:strings"
import "core:testing"
import "core:time"

import "cinnabar:core"
import "cinnabar:core/gpu"
import "cinnabar:engine/ai"
import format "cinnabar:engine/asset/format"
import "cinnabar:engine/audio"
import "cinnabar:engine/physics"
import "cinnabar:engine/render"

@(test)
settings_files_are_keys_and_values :: proc(t: ^testing.T) {
	s: Settings
	problems := make([dynamic]string, context.temp_allocator)
	parse("# The window.\n\noutput = Sdr\nspeed = 2\noutput = Bright\n", &s, &problems)
	testing.expect_value(t, s.output, gpu.Output_Request.Sdr)
	testing.expect_value(t, len(problems), 2)
	testing.expect_value(t, problems[0], `4: there is no setting "speed"`)

	written: Settings
	parse(write({output = .Hdr10}, context.temp_allocator), &written)
	testing.expect_value(t, written.output, gpu.Output_Request.Hdr10)
}

// The files of the fake platform, by path, and their modification times.
@(private = "file")
files: map[string]struct {
	text: string,
	time: i64,
}

@(test)
the_user_file_replaces_the_projects_and_a_change_reads_them_again :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	files = make(map[string]struct {
			text: string,
			time: i64,
		})
	defer delete(files)
	platform := core.Platform_API {
		frame_allocator = virtual.arena_allocator(&arena),
		file_read = proc(
			path: string,
			align: int,
			allocator: runtime.Allocator,
		) -> (
			[]byte,
			bool,
		) {
			f, ok := files[path]
			return transmute([]byte)f.text, ok
		},
		file_modified = proc(path: string) -> i64 {
			return files[path].time
		},
	}
	project :: "project.settings"
	user :: "project.user.settings"
	w: Watch
	// Without files, the defaults.
	testing.expect(t, refresh(&w, &platform, project, user))
	testing.expect_value(t, w.settings.output, gpu.Output_Request.Auto)
	testing.expect(t, !refresh(&w, &platform, project, user))

	files[project] = {"output = Hdr10\n", 1}
	testing.expect(t, refresh(&w, &platform, project, user))
	testing.expect_value(t, w.settings.output, gpu.Output_Request.Hdr10)

	files[user] = {"output = Sdr\n", 2}
	testing.expect(t, refresh(&w, &platform, project, user))
	testing.expect_value(t, w.settings.output, gpu.Output_Request.Sdr)

	// Removing the user file brings the project's back.
	delete_key(&files, user)
	testing.expect(t, refresh(&w, &platform, project, user))
	testing.expect_value(t, w.settings.output, gpu.Output_Request.Hdr10)
}

// The pool of virtual texture pages' budget is a quality key like the pool of mesh pages', with its own presets.
@(test)
the_texture_pool_is_a_quality_key :: proc(t: ^testing.T) {
	caps := render.Caps{}
	s: Settings
	problems := make([dynamic]string, context.temp_allocator)
	parse("quality.texture_pool = 512\nquality.texture_pool = lots\n", &s, &problems)
	testing.expect_value(t, len(problems), 1)
	testing.expect_value(
		t,
		problems[0],
		`2: quality.texture_pool takes a whole number of MiB from 16 to 3584, not "lots"`,
	)
	testing.expect_value(t, quality(s, caps).texture_pool, 512)
	testing.expect_value(t, render.preset_quality(.Low, caps).texture_pool, 256)
	testing.expect_value(
		t,
		render.preset_quality(.Ultra, render.Caps{video_memory = 4 << 30}).texture_pool,
		1024,
	)
	testing.expect_value(t, render.clamp_quality({texture_pool = 1}, caps).texture_pool, 16)
	testing.expect_value(t, render.clamp_quality({}, caps).texture_pool, 1024)
	testing.expect_value(
		t,
		quality_values(render.default_quality(caps), caps)[.Texture_Pool],
		"1024",
	)
}

@(test)
quality_keys_replace_the_presets_features :: proc(t: ^testing.T) {
	caps := render.Caps {
		ray_query = true,
	}
	// Without keys, the device's default.
	testing.expect_value(t, quality({}, caps), render.default_quality(caps))

	s: Settings
	problems := make([dynamic]string, context.temp_allocator)
	parse(
		"quality.preset = Low\nquality.ao = Off\nquality.shadows.ray_traced = true\nquality.fog = Loud\nquality.render_scale = 0.75\nquality.render_scale = half\nquality.lod_error = 3\nquality.mesh_pool = 512\nquality.mesh_pool = lots\nquality.texture_anisotropy = 4\nquality.texture_anisotropy = 17\n",
		&s,
		&problems,
	)
	testing.expect_value(t, len(problems), 4)
	testing.expect_value(
		t,
		problems[2],
		`9: quality.mesh_pool takes a whole number of MiB from 16 to 3584, not "lots"`,
	)
	testing.expect_value(
		t,
		problems[3],
		`11: quality.texture_anisotropy takes a whole number from 1 to 16, not "17"`,
	)
	testing.expect_value(
		t,
		problems[0],
		`4: quality.fog takes Low, Medium, High, Ultra, not "Loud"`,
	)
	testing.expect_value(
		t,
		problems[1],
		`6: quality.render_scale takes a number from 0.5 to 1, not "half"`,
	)
	q := quality(s, caps)
	testing.expect_value(t, q.render_scale, 0.75)
	testing.expect_value(t, q.lod_error, 3)
	testing.expect_value(t, q.mesh_pool, 512)
	// A preset's pool of mesh pages is its level's, and a device's at most a quarter of its video memory.
	testing.expect_value(t, render.preset_quality(.Low, caps).mesh_pool, 256)
	testing.expect_value(
		t,
		render.preset_quality(.Ultra, render.Caps{video_memory = 4 << 30}).mesh_pool,
		1024,
	)
	testing.expect_value(t, render.clamp_quality({mesh_pool = 1}, caps).mesh_pool, 16)
	testing.expect_value(t, render.clamp_quality({}, caps).mesh_pool, 1024)
	testing.expect_value(t, q.texture_anisotropy, 4)
	testing.expect_value(t, render.preset_quality(.Low, caps).texture_anisotropy, 2)
	testing.expect_value(t, render.preset_quality(.Ultra, caps).texture_anisotropy, 16)
	testing.expect_value(t, render.clamp_quality({}, caps).texture_anisotropy, 8)
	testing.expect_value(
		t,
		render.clamp_quality({texture_anisotropy = 99}, caps).texture_anisotropy,
		16,
	)
	testing.expect_value(t, q.shadows.level, render.Quality_Level.Low)
	testing.expect(t, q.shadows.ray_traced)
	testing.expect_value(t, q.ao.technique, render.Ao_Technique.Off)
	testing.expect_value(t, q.gi, render.preset_quality(.Low, caps).gi)
	// A device without Ray_Query has no traced shadows, whatever the file says.
	testing.expect(t, !quality(s, {}).shadows.ray_traced)

	// Every key that quality_values writes reads back as the same quality.
	written: Settings
	text := ""
	for value, k in quality_values(q, caps) {
		text = set_value(text, QUALITY_KEY_NAMES[k], value)
	}
	parse(text, &written)
	testing.expect_value(t, written.quality_given, ~Quality_Keys{})
	testing.expect_value(t, quality(written, caps), q)
}

@(test)
a_settings_file_from_before_the_virtual_shadow_map_reads_without_a_problem :: proc(t: ^testing.T) {
	caps := render.Caps{}
	s: Settings
	problems := make([dynamic]string, context.temp_allocator)
	parse(
		"quality.preset = High\nquality.shadows = High\nquality.shadows.ray_traced = false\n",
		&s,
		&problems,
	)
	testing.expect_value(t, len(problems), 0)
	testing.expect(t, quality(s, caps).shadows.virtual, "the preset's option stays")
	// The key turns it off, and a value that does not fit is a problem.
	s = {}
	parse(
		"quality.preset = High\nquality.shadows.virtual = false\nquality.shadows.virtual = maybe\n",
		&s,
		&problems,
	)
	testing.expect_value(t, len(problems), 1)
	testing.expect_value(
		t,
		problems[0],
		`3: quality.shadows.virtual takes true or false, not "maybe"`,
	)
	testing.expect(t, !quality(s, caps).shadows.virtual)
	free_all(context.temp_allocator)
}

// The virtual shadow map's cache is on in every preset with a virtual shadow map, since the pages under a caster that
// changed draw again (see docs/rendering/lighting-and-shadows.md#caching). Its key turns it off, a value that does not fit
// is a problem, and it is off without the virtual shadow map.
@(test)
the_virtual_shadow_cache_is_on_with_the_virtual_shadow_map_until_its_key_turns_it_off :: proc(
	t: ^testing.T,
) {
	caps := render.Caps{}
	for preset in render.Quality_Preset.Low ..= render.Quality_Preset.Ultra {
		q := render.preset_quality(preset, caps)
		testing.expect_value(t, q.shadows.virtual_cache, q.shadows.virtual)
	}
	s: Settings
	problems := make([dynamic]string, context.temp_allocator)
	parse(
		"quality.preset = High\nquality.shadows.virtual_cache = false\nquality.shadows.virtual_cache = often\n",
		&s,
		&problems,
	)
	testing.expect_value(t, len(problems), 1)
	testing.expect_value(
		t,
		problems[0],
		`3: quality.shadows.virtual_cache takes true or false, not "often"`,
	)
	q := quality(s, caps)
	testing.expect(t, !q.shadows.virtual_cache)
	testing.expect_value(t, quality_values(q, caps)[.Virtual_Shadow_Cache], "false")
	testing.expect_value(t, render.quality_preset(q, caps), render.Quality_Preset.Custom)
	s = {}
	parse(
		"quality.preset = High\nquality.shadows.virtual = false\nquality.shadows.virtual_cache = true\n",
		&s,
		&problems,
	)
	testing.expect(
		t,
		!quality(s, caps).shadows.virtual_cache,
		"the cache stayed on without the virtual shadow map",
	)
	free_all(context.temp_allocator)
}

// The shadow atlas's cache is on in every preset, since it draws its dynamic casters each frame (see
// docs/rendering/lighting-and-shadows.md#cached-shadow-maps). Its key turns it off, and a value that does not fit is a
// problem.
@(test)
the_atlas_shadow_cache_is_on_until_its_key_turns_it_off :: proc(t: ^testing.T) {
	caps := render.Caps{}
	for preset in render.Quality_Preset.Low ..= render.Quality_Preset.Ultra {
		testing.expect(t, render.preset_quality(preset, caps).shadows.atlas_cache)
	}
	s: Settings
	problems := make([dynamic]string, context.temp_allocator)
	parse(
		"quality.preset = High\nquality.shadows.atlas_cache = false\nquality.shadows.atlas_cache = seldom\n",
		&s,
		&problems,
	)
	testing.expect_value(t, len(problems), 1)
	testing.expect_value(
		t,
		problems[0],
		`3: quality.shadows.atlas_cache takes true or false, not "seldom"`,
	)
	q := quality(s, caps)
	testing.expect(t, !q.shadows.atlas_cache)
	testing.expect_value(t, quality_values(q, caps)[.Atlas_Shadow_Cache], "false")
	testing.expect_value(t, render.quality_preset(q, caps), render.Quality_Preset.Custom)
	free_all(context.temp_allocator)
}

@(test)
the_reflections_keys_read_write_and_may_be_missing :: proc(t: ^testing.T) {
	caps := render.Caps {
		ray_query = true,
	}
	// A file from before the reflections keeps the preset's.
	s: Settings
	problems := make([dynamic]string, context.temp_allocator)
	parse("quality.preset = Medium\nquality.gi = Screen_Cascades\n", &s, &problems)
	testing.expect_value(t, len(problems), 0)
	testing.expect(
		t,
		.Reflections not_in s.quality_given && .Reflections_Level not_in s.quality_given,
	)
	testing.expect_value(
		t,
		quality(s, caps).reflections,
		render.preset_quality(.Medium, caps).reflections,
	)

	// The keys replace the preset's, and a value that does not fit is a problem.
	s = {}
	parse(
		"quality.preset = Medium\nquality.reflections = Probes\nquality.reflections.level = Ultra\nquality.reflections = Mirror\n",
		&s,
		&problems,
	)
	testing.expect_value(t, len(problems), 1)
	testing.expect_value(
		t,
		problems[0],
		`4: quality.reflections takes Off, Probes, Screen, Ray_Traced, not "Mirror"`,
	)
	q := quality(s, caps)
	testing.expect_value(t, q.reflections, render.Reflection_Quality{.Probes, .Ultra})
	testing.expect_value(t, render.quality_preset(q, caps), render.Quality_Preset.Custom)

	// They write and read back.
	values := quality_values(q, caps)
	testing.expect_value(t, values[.Reflections], "Probes")
	testing.expect_value(t, values[.Reflections_Level], "Ultra")
	written: Settings
	text := ""
	for value, k in values {
		text = set_value(text, QUALITY_KEY_NAMES[k], value)
	}
	parse(text, &written)
	testing.expect_value(t, quality(written, caps), q)
	free_all(context.temp_allocator)
}

@(test)
the_clouds_key_reads_writes_and_may_be_missing :: proc(t: ^testing.T) {
	caps := render.Caps{}
	// A file from before the clouds keeps the preset's level.
	s: Settings
	problems := make([dynamic]string, context.temp_allocator)
	parse("quality.preset = Medium\n", &s, &problems)
	testing.expect_value(t, len(problems), 0)
	testing.expect(t, .Clouds not_in s.quality_given)
	testing.expect_value(t, quality(s, caps).clouds, render.Quality_Level.Medium)

	// The key replaces the preset's, Ultra included, and a value that does not fit is a problem.
	s = {}
	parse(
		"quality.preset = Medium\nquality.clouds = Ultra\nquality.clouds = Stormy\n",
		&s,
		&problems,
	)
	testing.expect_value(t, len(problems), 1)
	testing.expect_value(
		t,
		problems[0],
		`3: quality.clouds takes Low, Medium, High, Ultra, not "Stormy"`,
	)
	q := quality(s, caps)
	testing.expect_value(t, q.clouds, render.Quality_Level.Ultra)
	testing.expect_value(t, render.quality_preset(q, caps), render.Quality_Preset.Custom)

	// It writes and reads back.
	values := quality_values(q, caps)
	testing.expect_value(t, values[.Clouds], "Ultra")
	written: Settings
	text := ""
	for value, k in values {
		text = set_value(text, QUALITY_KEY_NAMES[k], value)
	}
	parse(text, &written)
	testing.expect_value(t, quality(written, caps), q)
	free_all(context.temp_allocator)
}

// The fumes' level and their pool's budget are quality keys, which a file from before them leaves at the preset's. The
// pool is from 16 MiB to 2048 MiB and a quarter of the video memory, 0 giving 256.
@(test)
the_fume_keys_read_write_and_may_be_missing :: proc(t: ^testing.T) {
	caps := render.Caps{}
	s: Settings
	problems := make([dynamic]string, context.temp_allocator)
	parse("quality.preset = Medium\n", &s, &problems)
	testing.expect_value(t, len(problems), 0)
	testing.expect(t, .Fumes not_in s.quality_given && .Fume_Pool not_in s.quality_given)
	q := quality(s, caps)
	testing.expect_value(t, q.fumes, render.Quality_Level.Medium)
	testing.expect_value(t, q.fume_pool, render.FUME_POOLS[.Medium])

	// The keys replace the preset's, and a value that does not fit is a problem.
	s = {}
	parse(
		"quality.preset = Medium\nquality.fumes = Ultra\nquality.fumes = Thick\nquality.fume_pool = 96\nquality.fume_pool = 4096\n",
		&s,
		&problems,
	)
	testing.expect_value(t, len(problems), 2)
	testing.expect_value(
		t,
		problems[0],
		`3: quality.fumes takes Low, Medium, High, Ultra, not "Thick"`,
	)
	testing.expect_value(
		t,
		problems[1],
		`5: quality.fume_pool takes a whole number of MiB from 16 to 2048, not "4096"`,
	)
	q = quality(s, caps)
	testing.expect_value(t, q.fumes, render.Quality_Level.Ultra)
	testing.expect_value(t, q.fume_pool, 96)
	testing.expect_value(t, render.quality_preset(q, caps), render.Quality_Preset.Custom)

	// The pool keeps to its bounds and to a quarter of the video memory, and each preset's fits that too.
	testing.expect_value(t, render.clamp_quality({fume_pool = 1}, caps).fume_pool, 16)
	testing.expect_value(t, render.clamp_quality({}, caps).fume_pool, 256)
	small := render.Caps {
		video_memory = 1 << 30,
	}
	testing.expect_value(t, render.clamp_quality({fume_pool = 2048}, small).fume_pool, 256)
	testing.expect_value(t, render.preset_quality(.Ultra, small).fume_pool, 256)
	testing.expect_value(t, render.preset_quality(.Low, small).fume_pool, 64)

	// They write and read back.
	values := quality_values(q, caps)
	testing.expect(t, values[.Fumes] == "Ultra" && values[.Fume_Pool] == "96")
	written: Settings
	text := ""
	for value, k in values {
		text = set_value(text, QUALITY_KEY_NAMES[k], value)
	}
	parse(text, &written)
	testing.expect_value(t, quality(written, caps), q)
	free_all(context.temp_allocator)
}

@(test)
a_saved_world_probes_technique_reads_as_the_split_cascades :: proc(t: ^testing.T) {
	// World_Probes was Split_Cascades' name: a file that a build before the rename saved reads without a problem, and
	// is written with the new name.
	caps := render.Caps {
		ray_query = true,
	}
	s: Settings
	problems := make([dynamic]string, context.temp_allocator)
	parse("quality.gi = World_Probes\n", &s, &problems)
	testing.expect_value(t, len(problems), 0)
	q := quality(s, caps)
	testing.expect_value(t, q.gi.technique, render.Gi_Technique.Split_Cascades)
	testing.expect_value(t, quality_values(q, caps)[.Gi], "Split_Cascades")
	free_all(context.temp_allocator)
}

@(test)
restir_gi_reads_and_writes_with_ray_queries :: proc(t: ^testing.T) {
	caps := render.Caps {
		ray_query = true,
	}
	s: Settings
	problems := make([dynamic]string, context.temp_allocator)
	parse("quality.gi = Restir\n", &s, &problems)
	testing.expect_value(t, len(problems), 0)
	q := quality(s, caps)
	testing.expect_value(t, q.gi.technique, render.Gi_Technique.Restir)
	testing.expect_value(t, quality_values(q, caps)[.Gi], "Restir")
	// Without them, it is the screen cascades.
	testing.expect_value(t, quality(s, {}).gi.technique, render.Gi_Technique.Screen_Cascades)
	free_all(context.temp_allocator)
}

@(test)
the_voxel_cones_read_and_write_on_any_device :: proc(t: ^testing.T) {
	// They need no ray queries, so a device without them keeps them.
	caps := render.Caps{}
	s: Settings
	problems := make([dynamic]string, context.temp_allocator)
	parse("quality.preset = High\nquality.gi = Voxel_Cones\n", &s, &problems)
	testing.expect_value(t, len(problems), 0)
	q := quality(s, caps)
	testing.expect_value(t, q.gi.technique, render.Gi_Technique.Voxel_Cones)
	testing.expect_value(t, quality_values(q, caps)[.Gi], "Voxel_Cones")
	free_all(context.temp_allocator)
}

@(test)
setting_a_value_keeps_the_files_other_lines :: proc(t: ^testing.T) {
	text := "# The player's.\noutput = Sdr\nquality.fog = Low\n\nquality.fog = High\n"
	testing.expect_value(
		t,
		set_value(text, "quality.fog", "Ultra"),
		"# The player's.\noutput = Sdr\n\nquality.fog = Ultra\n",
	)
	testing.expect_value(
		t,
		set_value(text, "quality.aa", "Taa"),
		"# The player's.\noutput = Sdr\nquality.fog = Low\n\nquality.fog = High\nquality.aa = Taa\n",
	)
	testing.expect_value(t, set_value("", "output", "Hdr10"), "output = Hdr10\n")
}

// The fake platform's files for a_saved_quality_is_the_user_files, apart from the other test's, which runs beside it.
@(private = "file")
saved_files: map[string]struct {
	text: string,
	time: i64,
}

@(test)
a_saved_quality_is_the_user_files :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	saved_files = make(map[string]struct {
			text: string,
			time: i64,
		})
	defer {
		for _, f in saved_files {
			delete(f.text)
		}
		delete(saved_files)
	}
	// The user file is where the platform says, as a release's is in its save folder, and not beside the project's.
	user :: "save/project.user.settings"
	saved_files["project.settings"] = {strings.clone("quality.preset = Ultra\n"), 1}
	saved_files[user] = {strings.clone("output = Sdr\n"), 1}
	platform := core.Platform_API {
		frame_allocator = virtual.arena_allocator(&arena),
		user_settings_path = user,
		file_read = proc(
			path: string,
			align: int,
			allocator: runtime.Allocator,
		) -> (
			[]byte,
			bool,
		) {
			f, ok := saved_files[path]
			return transmute([]byte)f.text, ok
		},
		file_modified = proc(path: string) -> i64 {
			return saved_files[path].time
		},
		file_write = proc(path: string, data: []byte) -> bool {
			old := saved_files[path]
			delete(old.text)
			saved_files[path] = {strings.clone(string(data)), old.time + 1}
			return true
		},
	}
	caps := render.Caps{}
	w: Watch
	testing.expect(t, refresh(&w, &platform, "project.settings", user))
	testing.expect_value(
		t,
		render.quality_preset(quality(w.settings, caps), caps),
		render.Quality_Preset.Ultra,
	)

	q := render.preset_quality(.Low, caps)
	q.aa = .Off
	testing.expect(t, save_quality(&platform, q, caps))
	testing.expect(t, refresh(&w, &platform, "project.settings", user))
	testing.expect_value(t, quality(w.settings, caps), q)
	// The user file keeps its own lines, and the project's is as it was.
	testing.expect(t, strings.has_prefix(saved_files[user].text, "output = Sdr\n"))
	testing.expect_value(t, w.settings.output, gpu.Output_Request.Sdr)
	testing.expect_value(t, saved_files["project.settings"].text, "quality.preset = Ultra\n")
	_, beside := saved_files["project.user.settings"]
	testing.expect(t, !beside, "nothing is written beside the project's file")
}

// audio.buses names the buses besides Master in order, and audio.backend is the host's: the game only knows the key.
@(test)
audio_buses_and_backend :: proc(t: ^testing.T) {
	s: Settings
	problems := make([dynamic]string, context.temp_allocator)
	parse("audio.buses = Music, Sfx\naudio.backend = none\n", &s, &problems)
	testing.expect_value(t, len(problems), 0)
	testing.expect_value(t, s.audio_buses.count, 2)
	testing.expect_value(t, audio.bus_name(&s.audio_buses, 1), "Sfx")

	// A list with a bad name keeps what the settings had, and says so.
	parse("audio.buses = Music, Master\naudio.backend =\n", &s, &problems)
	testing.expect_value(t, len(problems), 2)
	testing.expect_value(t, s.audio_buses.count, 2)
	testing.expect_value(t, audio.bus_name(&s.audio_buses, 0), "Music")
}

// perception.tags names the tags that Perceivables' tags index, in order.
@(test)
perception_tags :: proc(t: ^testing.T) {
	s: Settings
	problems := make([dynamic]string, context.temp_allocator)
	parse("perception.tags = Player, Enemy, Noise_Maker\n", &s, &problems)
	testing.expect_value(t, len(problems), 0)
	testing.expect_value(t, s.perception_tags.count, 3)
	testing.expect_value(t, ai.tag_name(&s.perception_tags, 2), "Noise_Maker")

	// A list with a name twice keeps what the settings had, and says so.
	parse("perception.tags = Player, Player\n", &s, &problems)
	testing.expect_value(t, len(problems), 1)
	testing.expect_value(t, s.perception_tags.count, 3)
}

// physics.layers names the layers in order, and physics.ignore the pairs that do not collide, wherever it is in the
// file. A name it does not know, and a bad layers line, are problems that keep what was there.
@(test)
physics_layers_and_ignored_pairs :: proc(t: ^testing.T) {
	s: Settings
	problems := make([dynamic]string, context.temp_allocator)
	parse(
		"physics.ignore = Debris:Player, Debris:Debris\nphysics.layers = Default, Player, Debris\n",
		&s,
		&problems,
	)
	testing.expect_value(t, len(problems), 0)
	l := physics_layers(s)
	testing.expect_value(t, l.count, 3)
	testing.expect_value(t, physics.layer_name(&l, 2), "Debris")
	testing.expect_value(t, l.collides[2] & (1 << 1), 0)
	testing.expect_value(t, l.collides[1] & (1 << 2), 0)
	testing.expect_value(t, l.collides[2] & (1 << 2), 0)
	testing.expect(t, l.collides[0] == max(u32) && l.collides[1] & 1 != 0)

	parse("physics.ignore = Debris:Ghost\nphysics.layers = Default, Default\n", &s, &problems)
	testing.expect_value(t, len(problems), 2)
	testing.expect_value(t, physics_layers(s).count, 3)

	none: Settings
	testing.expect_value(t, physics_layers(none).count, 1)
}

@(test)
the_ui_scale_is_a_number_from_a_quarter_to_four :: proc(t: ^testing.T) {
	s: Settings
	problems := make([dynamic]string, context.temp_allocator)
	parse("ui.scale = 1.5\n", &s, &problems)
	testing.expect_value(t, s.ui_scale, 1.5)
	testing.expect_value(t, len(problems), 0)
	parse("ui.scale = 9\nui.scale = big\n", &s, &problems)
	testing.expect_value(t, s.ui_scale, 1.5)
	testing.expect_value(t, len(problems), 2)
}

@(test)
the_cutscene_skip_is_an_action_and_a_hold_in_seconds :: proc(t: ^testing.T) {
	s: Settings
	problems := make([dynamic]string, context.temp_allocator)
	_, given := s.skip_hold.?
	testing.expect(t, !given, "no file gives the cutscenes' own hold")
	parse("cutscene.skip_action = cancel\ncutscene.skip_hold = 0.5\n", &s, &problems)
	testing.expect_value(t, len(problems), 0)
	testing.expect_value(t, string(s.skip_action[:s.skip_action_length]), "cancel")
	testing.expect_value(t, s.skip_hold.? or_else 0, 500 * time.Millisecond)
	parse(
		"cutscene.skip_hold = 11\ncutscene.skip_hold = -1\ncutscene.skip_action = an_action_name_of_25_byte\n",
		&s,
		&problems,
	)
	testing.expect_value(t, len(problems), 3)
	testing.expect_value(t, s.skip_hold.? or_else 0, 500 * time.Millisecond)
	testing.expect_value(t, string(s.skip_action[:s.skip_action_length]), "cancel")
}

@(test)
the_games_keys_name_its_main_scene :: proc(t: ^testing.T) {
	s: Settings
	problems := make([dynamic]string, context.temp_allocator)
	text := "game.name = Demo\ngame.icon = icon.ico\ngame.main_scene = 047ea7c35e4dbfb73d2dac450b79b9a8\nengine.path = E:/cinnabar\n"
	parse(text, &s, &problems)
	testing.expect_value(t, len(problems), 0)
	guid, _ := format.guid_parse("047ea7c35e4dbfb73d2dac450b79b9a8")
	testing.expect_value(t, s.main_scene, guid)
	testing.expect_value(t, format.settings_value(text, NAME_KEY), "Demo")
	testing.expect_value(
		t,
		format.settings_value("game.name = A\n# game.name = B\ngame.name = C\n", NAME_KEY),
		"C",
	)
	testing.expect_value(t, format.settings_value(text, "game.version"), "")

	parse("game.main_scene = main.scene\ngame.name =\n", &s, &problems)
	testing.expect_value(t, len(problems), 2)
	testing.expect_value(t, s.main_scene, guid)
}

@(test)
the_navigation_keys_are_checked_line_by_line :: proc(t: ^testing.T) {
	s: Settings
	problems := make([dynamic]string, context.temp_allocator)
	parse(
		"nav.agents = Human, Large\nnav.agent.Human.radius = 0.3\nnav.agent.Large.max_slope = 30\n",
		&s,
		&problems,
	)
	testing.expect_value(t, len(problems), 0)

	clear(&problems)
	parse(
		"nav.agents = Human, Hu man\nnav.agent.Human.width = 1\nnav.agent.Human.radius = -1\nnav.agent.Human.max_slope = 90\n",
		&s,
		&problems,
	)
	testing.expect_value(t, len(problems), 4)
	if len(problems) == 4 {
		testing.expect(t, strings.has_prefix(problems[0], "1: nav.agents takes names"))
		testing.expect_value(
			t,
			problems[1],
			`2: there is no setting "nav.agent.Human.width": an agent type has radius, height, step_height and max_slope`,
		)
		testing.expect(
			t,
			strings.has_prefix(problems[2], "3: nav.agent.Human.radius takes a number"),
		)
		testing.expect(
			t,
			strings.has_prefix(
				problems[3],
				"4: nav.agent.Human.max_slope takes a number above 0 and below 90",
			),
		)
	}
}

@(test)
the_sublevel_keys_are_checked_line_by_line :: proc(t: ^testing.T) {
	s: Settings
	problems := make([dynamic]string, context.temp_allocator)
	parse("sublevel.night = inactive\nsublevel.day = active\n", &s, &problems)
	testing.expect_value(t, len(problems), 0)
	testing.expect_value(t, s.sublevels.count, 2)
	testing.expect_value(t, format.sublevel_name_text(&s.sublevels.names[0]), "night")
	testing.expect_value(t, s.sublevels.active, bit_set[0 ..< format.MAX_SUBLEVELS]{1})

	clear(&problems)
	parse("sublevel.night = on\nsublevel.no-way = active\n", &s, &problems)
	testing.expect_value(t, len(problems), 2)
	if len(problems) == 2 {
		testing.expect_value(
			t,
			problems[0],
			`1: sublevel.night takes active or inactive, not "on"`,
		)
		testing.expect(t, strings.has_prefix(problems[1], "2: sublevel.no-way: a sublevel's name"))
	}
}

// A later line for a sublevel wins, as the user file's lines win over the project's, and a project declares at most
// MAX_SUBLEVELS.
@(test)
a_later_sublevel_line_wins_and_the_table_has_a_limit :: proc(t: ^testing.T) {
	s: Settings
	problems := make([dynamic]string, context.temp_allocator)
	parse("sublevel.night = inactive\nsublevel.night = active\n", &s, &problems)
	testing.expect_value(t, len(problems), 0)
	testing.expect_value(t, s.sublevels.count, 1)
	testing.expect_value(t, s.sublevels.active, bit_set[0 ..< format.MAX_SUBLEVELS]{0})

	text := strings.builder_make(context.temp_allocator)
	for i in 0 ..= format.MAX_SUBLEVELS {
		fmt.sbprintf(&text, "sublevel.s%d = active\n", i)
	}
	s = {}
	clear(&problems)
	parse(strings.to_string(text), &s, &problems)
	testing.expect_value(t, s.sublevels.count, format.MAX_SUBLEVELS)
	testing.expect_value(t, len(problems), 1)
}

// The residency's budget, its idle frames and the textures' mip bias are quality keys, each with its presets.
@(test)
the_residency_settings_are_quality_keys :: proc(t: ^testing.T) {
	caps := render.Caps{}
	s: Settings
	problems := make([dynamic]string, context.temp_allocator)
	parse(
		"quality.residency_budget = 512\nquality.residency_idle = 90\nquality.texture_mip_bias = -1\nquality.texture_mip_bias = 9\nquality.residency_idle = soon\n",
		&s,
		&problems,
	)
	testing.expect_value(t, len(problems), 2)
	testing.expect_value(
		t,
		problems[0],
		`4: quality.texture_mip_bias takes a whole number from -2 to 4, not "9"`,
	)
	testing.expect_value(
		t,
		problems[1],
		`5: quality.residency_idle takes a whole number of frames from 60 to 36000, not "soon"`,
	)
	q := quality(s, caps)
	testing.expect_value(t, q.residency_budget, 512)
	testing.expect_value(t, q.texture_mip_bias, -1)
	testing.expect_value(t, render.preset_quality(.Low, caps).residency_budget, 1024)
	testing.expect_value(
		t,
		render.preset_quality(.Ultra, render.Caps{video_memory = 4 << 30}).residency_budget,
		2048,
	)
	testing.expect_value(t, render.clamp_quality({}, caps).residency_idle, 1200)
	testing.expect_value(t, render.clamp_quality({residency_idle = 1}, caps).residency_idle, 60)
	values := quality_values(render.preset_quality(.Low, caps), caps)
	testing.expect_value(t, values[.Residency_Idle], "300")
	testing.expect_value(t, values[.Texture_Mip_Bias], "1")
}

@(test)
the_depth_of_field_key_reads_writes_and_may_be_missing :: proc(t: ^testing.T) {
	caps := render.Caps{}
	// A file from before the depth of field keeps the preset's technique: none at Low, the gather at Medium.
	s: Settings
	problems := make([dynamic]string, context.temp_allocator)
	parse("quality.preset = Medium\n", &s, &problems)
	testing.expect_value(t, len(problems), 0)
	testing.expect(t, .Depth_Of_Field not_in s.quality_given)
	testing.expect_value(t, quality(s, caps).depth_of_field, render.Dof_Technique.Gather)

	s = {}
	parse(
		"quality.preset = Low\nquality.depth_of_field = Bokeh\nquality.depth_of_field = Tilt\n",
		&s,
		&problems,
	)
	testing.expect_value(t, len(problems), 1)
	testing.expect_value(
		t,
		problems[0],
		`3: quality.depth_of_field takes Off, Gather, Bokeh, not "Tilt"`,
	)
	q := quality(s, caps)
	testing.expect_value(t, q.depth_of_field, render.Dof_Technique.Bokeh)
	testing.expect_value(t, render.quality_preset(q, caps), render.Quality_Preset.Custom)

	values := quality_values(q, caps)
	testing.expect_value(t, values[.Depth_Of_Field], "Bokeh")
	written: Settings
	text := ""
	for value, k in values {
		text = set_value(text, QUALITY_KEY_NAMES[k], value)
	}
	parse(text, &written)
	testing.expect_value(t, quality(written, caps), q)
	free_all(context.temp_allocator)
}

@(test)
the_cutscene_audio_drift_is_in_seconds :: proc(t: ^testing.T) {
	s: Settings
	problems := make([dynamic]string, context.temp_allocator)
	_, given := s.audio_drift.?
	testing.expect(t, !given, "no file gives the cutscenes' own drift")
	parse("cutscene.audio_drift = 0.01\n", &s, &problems)
	testing.expect_value(t, len(problems), 0)
	testing.expect_value(t, s.audio_drift.? or_else 0, 0.01)
	parse("cutscene.audio_drift = 0\ncutscene.audio_drift = 2\n", &s, &problems)
	testing.expect_value(t, len(problems), 2)
	testing.expect_value(t, s.audio_drift.? or_else 0, 0.01)
}

@(test)
the_cutscene_overlay_and_subtitles_parse_and_round_trip :: proc(t: ^testing.T) {
	s: Settings
	problems := make([dynamic]string, context.temp_allocator)
	_, given := s.subtitles.enabled.?
	testing.expect(t, !given, "no file gives the cutscenes' own subtitles")
	parse(
		"cutscene.overlay = $0b7c86066d9c4959af9913051f7ce296\ncutscene.letterbox_color = #102030\n",
		&s,
		&problems,
	)
	testing.expect_value(t, len(problems), 0)
	testing.expect_value(
		t,
		s.cutscene_overlay,
		format.guid_parse("0b7c86066d9c4959af9913051f7ce296") or_else {},
	)
	testing.expect_value(t, s.letterbox_color, [3]u8{0x10, 0x20, 0x30})
	parse(
		"cutscene.overlay = 12\ncutscene.letterbox_color = #10203040\nsubtitles.enabled = yes\nsubtitles.size = 3\nsubtitles.background = -1\n",
		&s,
		&problems,
	)
	testing.expect_value(t, len(problems), 5)
	testing.expect_value(t, s.letterbox_color, [3]u8{0x10, 0x20, 0x30})

	// The player's choice goes to the user file, and keeps its other lines.
	before := "# Mine.\nquality.preset = High\nsubtitles.size = 1.5\n"
	text := with_subtitles(before, {enabled = false, size = 1.25, background = 0.75})
	testing.expect(t, strings.has_prefix(text, "# Mine.\nquality.preset = High\n"))
	testing.expect_value(t, strings.count(text, "subtitles.size"), 1)
	chosen: Settings
	clear(&problems)
	parse(text, &chosen, &problems)
	testing.expect_value(t, len(problems), 0)
	testing.expect_value(t, chosen.subtitles.enabled.? or_else true, false)
	testing.expect_value(t, chosen.subtitles.size.? or_else 0, 1.25)
	testing.expect_value(t, chosen.subtitles.background.? or_else 0, 0.75)
}

@(test)
the_denoiser_key_reads_writes_and_falls_back_to_the_filter :: proc(t: ^testing.T) {
	caps := render.Caps {
		denoisers = {.Relax},
	}
	// A file from before the key keeps the preset's: the technique's own filter.
	s: Settings
	problems := make([dynamic]string, context.temp_allocator)
	parse("quality.preset = Ultra\n", &s, &problems)
	testing.expect(t, .Denoiser not_in s.quality_given)
	testing.expect_value(t, quality(s, caps).denoiser, render.Denoiser_Technique.Engine)

	s = {}
	parse(
		"quality.preset = Ultra\nquality.denoiser = Relax\nquality.denoiser = Oidn\n",
		&s,
		&problems,
	)
	testing.expect_value(t, len(problems), 1)
	testing.expect_value(t, problems[0], `3: quality.denoiser takes Engine, Relax, not "Oidn"`)
	q := quality(s, caps)
	testing.expect_value(t, q.denoiser, render.Denoiser_Technique.Relax)
	testing.expect_value(t, quality_values(q, caps)[.Denoiser], "Relax")
	// A device without ReLAX takes the filter.
	testing.expect_value(t, quality(s, {}).denoiser, render.Denoiser_Technique.Engine)
}
