// A project's settings (see docs/overview/architecture.md#project-settings): a text file of `key = value` lines, beside the
// game, that the editor edits, and a user file beside it whose values replace the project's on one machine. The game
// reads both when it starts, and again when either changes, so a running game takes an edit at once.
package project

import "core:fmt"
import "core:log"
import "core:reflect"
import "core:strconv"
import "core:strings"
import "core:time"

import "cinnabar:core"
import "cinnabar:core/gpu"
import "cinnabar:engine/ai"
import format "cinnabar:engine/asset/format"
import "cinnabar:engine/audio"
import "cinnabar:engine/physics"
import "cinnabar:engine/render"

// The user file is the project file's name with .user before its extension: project.settings has
// project.user.settings. Version control ignores it.
USER_SUFFIX :: ".user"

// The editor's default mesh material and texel density, as the settings file names them.
MESH_DEFAULT_MATERIAL_KEY :: "mesh.default_material"
MESH_TEXEL_DENSITY_KEY :: "mesh.texel_density"
// The physics layers' names, and the pairs of them that do not collide (see docs/physics/design.md#layers).
PHYSICS_LAYERS_KEY :: "physics.layers"
PHYSICS_IGNORE_KEY :: "physics.ignore"
// The physics backend, which the host reads before the game starts (see docs/physics/backends.md#choosing); the game
// only knows the key.
PHYSICS_BACKEND_KEY :: "physics.backend"
// The audio backend, which the host reads before the game starts (see docs/audio/backends.md#choosing); the game only
// knows the key.
AUDIO_BACKEND_KEY :: "audio.backend"
// The buses that sounds mix into, besides Master (see docs/audio/design.md#buses-and-effects).
AUDIO_BUSES_KEY :: "audio.buses"
// The tags that perceivers notice, in order (see docs/ai/perception.md#tags).
PERCEPTION_TAGS_KEY :: "perception.tags"
// What multiplies the UI's scale, which the output's height gives (see docs/ui/design.md#scale).
UI_SCALE_KEY :: "ui.scale"
// The action that a player holds to skip a cutscene, and how long, in seconds (see
// docs/cinematics/skipping.md#input).
CUTSCENE_SKIP_ACTION_KEY :: "cutscene.skip_action"
CUTSCENE_SKIP_HOLD_KEY :: "cutscene.skip_hold"
// The longest hold that cutscene.skip_hold takes, in seconds.
MAX_CUTSCENE_SKIP_HOLD :: 10
// How far a cutscene's sound can drift from the cutscene's time before its audio track seeks it, in seconds (see
// docs/cinematics/tracks.md#audio-tracks), and the range that it takes.
CUTSCENE_AUDIO_DRIFT_KEY :: "cutscene.audio_drift"
MIN_CUTSCENE_AUDIO_DRIFT :: 0.001
MAX_CUTSCENE_AUDIO_DRIFT :: 0.5
// The cutscene overlay's UI document, by GUID, and the color of its letterbox bars (see
// docs/cinematics/tracks.md#presentation-tracks).
CUTSCENE_OVERLAY_KEY :: "cutscene.overlay"
CUTSCENE_LETTERBOX_COLOR_KEY :: "cutscene.letterbox_color"
// The player's subtitle settings: whether subtitles show, a scale of their size, and the opacity of their backs (see
// docs/cinematics/tracks.md#presentation-tracks), which the user file keeps.
SUBTITLES_ENABLED_KEY :: "subtitles.enabled"
SUBTITLES_SIZE_KEY :: "subtitles.size"
SUBTITLES_BACKGROUND_KEY :: "subtitles.background"
MIN_SUBTITLES_SIZE :: 0.5
MAX_SUBTITLES_SIZE :: 2
// The game's name, which a release's executable and window take, and its icon, a .ico file relative to the settings
// file, which the export writes into the executable. The game only knows the keys.
NAME_KEY :: "game.name"
ICON_KEY :: "game.icon"
// The scene that the standard game loads when it starts, by GUID (see docs/world/game-package.md#settings).
MAIN_SCENE_KEY :: "game.main_scene"
// The engine checkout that builds the project, which only the user file gives, because it is a path on one machine
// (see docs/world/game-package.md#settings). The game only knows the key.
ENGINE_PATH_KEY :: "engine.path"
// The engine version that made the project, which cinnabar.exe warns about when another builds it (see
// docs/overview/getting-started.md#the-engine). The game only knows the key.
ENGINE_VERSION_KEY :: "engine.version"

// Settings are a project's settings. A key that no file gives keeps its default.
Settings :: struct {
	// The window's output mode (see docs/rendering/layers-and-output.md#hdr-output). Auto is HDR10 on a display in HDR, and SDR
	// otherwise. CINNABAR_OUTPUT replaces it.
	output:                gpu.Output_Request,
	// The render quality (see docs/rendering/quality.md#saved-quality): a preset, and the keys that replace its
	// features. The keys that no file gives come from the device's default_quality (see quality).
	quality_given:         Quality_Keys,
	preset:                render.Quality_Preset,
	quality:               render.Quality,
	// The material of new faces in the editor's mesh mode, by GUID, or zero for the engine's dev_gray (see
	// docs/editor/mesh-editing.md#dev-materials). The editor reads it; the game only knows the key.
	mesh_default_material: format.Guid,
	// The texel density of the editor's texture tools, in texels per meter, or 0 for the editor's default (see
	// docs/editor/mesh-editing.md#texture-tools). The editor reads it; the game only knows the key.
	mesh_texel_density:    f32,
	// The physics layers, or none for physics.default_layers.
	physics_layers:        physics.Layers,
	// The audio buses besides Master.
	audio_buses:           audio.Bus_Names,
	// The perception tags, which Perceivables' tags index.
	perception_tags:       ai.Tag_Names,
	// What multiplies the UI's scale, or 0 for 1.
	ui_scale:              f32,
	// The scene that the game starts with, or zero for none.
	main_scene:            format.Guid,
	// The declared sublevels, and which of them each level starts with (see docs/world/sublevels.md#the-active-set).
	sublevels:             format.Sublevel_Defaults,
	// How the window is shown, and the paper white of HDR output (see docs/gpu/presentation.md#window-modes).
	display:               Display_Settings,
	// The name of the action that skips a cutscene, or empty for the cutscenes' own default, and how long it is held,
	// or nil for theirs (see docs/cinematics/skipping.md#input).
	skip_action:           [core.INPUT_ACTION_NAME_CAPACITY]u8,
	skip_action_length:    u8,
	skip_hold:             Maybe(time.Duration),
	// How far a cutscene's sound drifts before its track seeks it, in seconds, or nil for the cutscenes' own default.
	audio_drift:           Maybe(f64),
	// The cutscene overlay's document, or zero for the engine's, and its letterbox bars' color, sRGB-encoded, black by
	// default.
	cutscene_overlay:      format.Guid,
	letterbox_color:       [3]u8,
	// The player's subtitle settings. A key that no file gives is nil, for the cutscenes' own default.
	subtitles:             Subtitle_Keys,
}

// physics_layers gives the layers that settings name, or the default ones.
physics_layers :: proc(settings: Settings) -> physics.Layers {
	return(
		settings.physics_layers if settings.physics_layers.count > 0 else physics.default_layers() \
	)
}

// Quality_Key is a render quality key of the settings files, by its name in QUALITY_KEY_NAMES.
Quality_Key :: enum u8 {
	Preset,
	Shadows,
	Ray_Traced_Shadows,
	Ao,
	Ao_Level,
	Gi,
	Gi_Level,
	Fog,
	Aa,
	Render_Scale,
	Lod_Error,
	Mesh_Pool,
	Texture_Pool,
	Texture_Anisotropy,
	Residency_Budget,
	Residency_Idle,
	Texture_Mip_Bias,
	Virtual_Shadows,
	Reflections,
	Reflections_Level,
	Clouds,
	Virtual_Shadow_Cache,
	Atlas_Shadow_Cache,
	Depth_Of_Field,
	Denoiser,
	Fumes,
	Fume_Pool,
}

Quality_Keys :: bit_set[Quality_Key]

@(rodata)
QUALITY_KEY_NAMES := [Quality_Key]string {
	.Preset               = "quality.preset",
	.Shadows              = "quality.shadows",
	.Ray_Traced_Shadows   = "quality.shadows.ray_traced",
	.Ao                   = "quality.ao",
	.Ao_Level             = "quality.ao.level",
	.Gi                   = "quality.gi",
	.Gi_Level             = "quality.gi.level",
	.Fog                  = "quality.fog",
	.Aa                   = "quality.aa",
	.Render_Scale         = "quality.render_scale",
	.Lod_Error            = "quality.lod_error",
	.Mesh_Pool            = "quality.mesh_pool",
	.Texture_Pool         = "quality.texture_pool",
	.Texture_Anisotropy   = "quality.texture_anisotropy",
	.Residency_Budget     = "quality.residency_budget",
	.Residency_Idle       = "quality.residency_idle",
	.Texture_Mip_Bias     = "quality.texture_mip_bias",
	.Virtual_Shadows      = "quality.shadows.virtual",
	.Reflections          = "quality.reflections",
	.Reflections_Level    = "quality.reflections.level",
	.Clouds               = "quality.clouds",
	.Virtual_Shadow_Cache = "quality.shadows.virtual_cache",
	.Atlas_Shadow_Cache   = "quality.shadows.atlas_cache",
	.Depth_Of_Field       = "quality.depth_of_field",
	.Denoiser             = "quality.denoiser",
	.Fumes                = "quality.fumes",
	.Fume_Pool            = "quality.fume_pool",
}

// Watch is a project's settings and when their files last changed. It is plain data, so a code reload keeps it.
Watch :: struct {
	settings: Settings,
	// The files' modification times when they were read, 0 for a file that does not exist.
	project:  i64,
	user:     i64,
	read:     bool,
}

// user_path is the user file beside a project file.
user_path :: proc(path: string, allocator := context.temp_allocator) -> string {
	dot := strings.last_index_byte(path, '.')
	slash := max(strings.last_index_byte(path, '/'), strings.last_index_byte(path, '\\'))
	if dot <= slash {
		return strings.concatenate({path, USER_SUFFIX}, allocator)
	}
	return strings.concatenate({path[:dot], USER_SUFFIX, path[dot:]}, allocator)
}

// parse applies a settings file's lines to settings: `key = value`, with blank lines and `#` comments. An unknown key
// or a value that does not fit is a problem, and the setting keeps what it had.
parse :: proc(text: string, settings: ^Settings, problems: ^[dynamic]string = nil) {
	problem :: proc(problems: ^[dynamic]string, line: int, format: string, args: ..any) {
		if problems != nil {
			append(problems, fmt.tprintf("%d: %s", line, fmt.tprintf(format, ..args)))
		}
	}
	// enum_value parses an enum's value by its name into value, or says which names it takes.
	enum_value :: proc(
		problems: ^[dynamic]string,
		line: int,
		key, text: string,
		value: ^$T,
	) -> bool {
		if v, ok := reflect.enum_from_name(T, text); ok {
			value^ = v
			return true
		}
		problem(
			problems,
			line,
			"%s takes %s, not %q",
			key,
			strings.join(reflect.enum_field_names(T), ", ", context.temp_allocator),
			text,
		)
		return false
	}
	// physics.ignore names layers, which physics.layers may give after it, so its pairs are read at the end.
	Ignore :: struct {
		line:  int,
		value: string,
	}
	ignores := make([dynamic]Ignore, context.temp_allocator)
	rest := text
	line := 0
	for raw in strings.split_lines_iterator(&rest) {
		line += 1
		key, value, is_setting := format.settings_line(raw)
		if !is_setting {
			continue
		}
		if key == "output" {
			if output, ok := reflect.enum_from_name(gpu.Output_Request, value); ok {
				settings.output = output
			} else {
				problem(problems, line, "output takes Auto, Sdr, Hdr10 or Scrgb, not %q", value)
			}
			continue
		}
		if key == MESH_DEFAULT_MATERIAL_KEY {
			if guid, ok := format.guid_parse(value); ok {
				settings.mesh_default_material = guid
			} else {
				problem(
					problems,
					line,
					"%s takes a material's GUID of 32 hex digits, not %q",
					key,
					value,
				)
			}
			continue
		}
		if key == MAIN_SCENE_KEY {
			if guid, ok := format.guid_parse(value); ok {
				settings.main_scene = guid
			} else {
				problem(
					problems,
					line,
					"%s takes a scene's GUID of 32 hex digits, not %q",
					key,
					value,
				)
			}
			continue
		}
		if key == NAME_KEY ||
		   key == ICON_KEY ||
		   key == ENGINE_PATH_KEY ||
		   key == ENGINE_VERSION_KEY {
			if value == "" {
				problem(problems, line, "%s takes a value", key)
			}
			continue
		}
		if key == PHYSICS_LAYERS_KEY {
			layers: physics.Layers
			ok := true
			for part in strings.split(value, ",", context.temp_allocator) {
				name := strings.trim_space(part)
				if !physics.add_layer(&layers, name) {
					problem(
						problems,
						line,
						"%s: %q is empty, longer than %d, given twice, or past %d layers",
						key,
						name,
						physics.MAX_LAYER_NAME,
						physics.MAX_LAYERS,
					)
					ok = false
				}
			}
			if ok {
				settings.physics_layers = layers
			}
			continue
		}
		if key == PHYSICS_IGNORE_KEY {
			append(&ignores, Ignore{line, value})
			continue
		}
		// The game starts each level with the sublevels that are active here (see docs/world/sublevels.md#the-active-set).
		if format.sublevel_is_setting(key) {
			name, active, p := format.sublevel_parse_setting(key, value)
			if p != "" {
				problem(problems, line, "%s", p)
			} else if !format.sublevel_default(&settings.sublevels, name, active) {
				problem(problems, line, "%s: past %d sublevels", key, format.MAX_SUBLEVELS)
			}
			continue
		}
		// The cooker reads them (see docs/content/kinds/nav-meshes.md#agent-types); the game only checks each line.
		if format.nav_is_setting(key) {
			if p := format.nav_check_setting(key, value); p != "" {
				problem(problems, line, "%s", p)
			}
			continue
		}
		// The package step reads it (see docs/content/blobs-and-loading.md#bundles); the game only knows the key.
		if key == format.BUNDLE_GLOBAL_SCENES_KEY {
			if _, ok := format.bundle_parse_scenes(value, context.temp_allocator); !ok {
				problem(
					problems,
					line,
					"%s takes scenes' GUIDs of 32 hex digits between commas, not %q",
					key,
					value,
				)
			}
			continue
		}
		if key == PHYSICS_BACKEND_KEY {
			if value == "" {
				problem(problems, line, "%s takes a backend's name, such as jolt or none", key)
			}
			continue
		}
		if key == AUDIO_BACKEND_KEY {
			if value == "" {
				problem(problems, line, "%s takes a backend's name, such as mixer or none", key)
			}
			continue
		}
		if key == AUDIO_BUSES_KEY {
			buses: audio.Bus_Names
			ok := true
			for part in strings.split(value, ",", context.temp_allocator) {
				name := strings.trim_space(part)
				if !audio.add_bus_name(&buses, name) {
					problem(
						problems,
						line,
						"%s: %q is empty, longer than %d, %s, given twice, or past %d buses",
						key,
						name,
						audio.MAX_BUS_NAME,
						audio.MASTER_NAME,
						audio.MAX_BUSES,
					)
					ok = false
				}
			}
			if ok {
				settings.audio_buses = buses
			}
			continue
		}
		if key == PERCEPTION_TAGS_KEY {
			tags: ai.Tag_Names
			ok := true
			for part in strings.split(value, ",", context.temp_allocator) {
				name := strings.trim_space(part)
				if !ai.add_tag_name(&tags, name) {
					problem(
						problems,
						line,
						"%s: %q is empty, longer than %d, given twice, or past %d tags",
						key,
						name,
						ai.MAX_TAG_NAME,
						ai.MAX_TAGS,
					)
					ok = false
				}
			}
			if ok {
				settings.perception_tags = tags
			}
			continue
		}
		if key == UI_SCALE_KEY {
			if scale, ok := strconv.parse_f32(value); ok && scale >= 0.25 && scale <= 4 {
				settings.ui_scale = scale
			} else {
				problem(problems, line, "%s takes a number from 0.25 to 4, not %q", key, value)
			}
			continue
		}
		if key == CUTSCENE_SKIP_ACTION_KEY {
			if value != "" && len(value) <= core.INPUT_ACTION_NAME_CAPACITY {
				settings.skip_action_length = u8(copy(settings.skip_action[:], value))
			} else {
				problem(
					problems,
					line,
					"%s takes the name of an action, at most %d bytes, not %q",
					key,
					core.INPUT_ACTION_NAME_CAPACITY,
					value,
				)
			}
			continue
		}
		if key == CUTSCENE_SKIP_HOLD_KEY {
			if seconds, ok := strconv.parse_f64(value);
			   ok && seconds >= 0 && seconds <= MAX_CUTSCENE_SKIP_HOLD {
				settings.skip_hold = time.Duration(seconds * f64(time.Second))
			} else {
				problem(
					problems,
					line,
					"%s takes a number of seconds from 0 to %d, not %q",
					key,
					MAX_CUTSCENE_SKIP_HOLD,
					value,
				)
			}
			continue
		}
		if key == CUTSCENE_OVERLAY_KEY {
			if guid, ok := format.guid_parse(strings.trim_prefix(value, "$")); ok {
				settings.cutscene_overlay = guid
			} else {
				problem(
					problems,
					line,
					"%s takes a UI document's GUID of 32 hex digits, not %q",
					key,
					value,
				)
			}
			continue
		}
		if key == CUTSCENE_LETTERBOX_COLOR_KEY {
			if color, ok := format.ui_parse_color(value);
			   ok && color.a == 255 && (len(value) == 4 || len(value) == 7) {
				settings.letterbox_color = color.rgb
			} else {
				problem(problems, line, "%s takes a color, #rrggbb or #rgb, not %q", key, value)
			}
			continue
		}
		if key == SUBTITLES_ENABLED_KEY {
			switch value {
			case "true":
				settings.subtitles.enabled = true
			case "false":
				settings.subtitles.enabled = false
			case:
				problem(problems, line, "%s takes true or false, not %q", key, value)
			}
			continue
		}
		if key == SUBTITLES_SIZE_KEY {
			if size, ok := strconv.parse_f32(value);
			   ok && size >= MIN_SUBTITLES_SIZE && size <= MAX_SUBTITLES_SIZE {
				settings.subtitles.size = size
			} else {
				problem(
					problems,
					line,
					"%s takes a number from %v to %v, not %q",
					key,
					MIN_SUBTITLES_SIZE,
					MAX_SUBTITLES_SIZE,
					value,
				)
			}
			continue
		}
		if key == SUBTITLES_BACKGROUND_KEY {
			if opacity, ok := strconv.parse_f32(value); ok && opacity >= 0 && opacity <= 1 {
				settings.subtitles.background = opacity
			} else {
				problem(problems, line, "%s takes a number from 0 to 1, not %q", key, value)
			}
			continue
		}
		if key == CUTSCENE_AUDIO_DRIFT_KEY {
			if seconds, ok := strconv.parse_f64(value);
			   ok && seconds >= MIN_CUTSCENE_AUDIO_DRIFT && seconds <= MAX_CUTSCENE_AUDIO_DRIFT {
				settings.audio_drift = seconds
			} else {
				problem(
					problems,
					line,
					"%s takes a number of seconds from %v to %v, not %q",
					key,
					MIN_CUTSCENE_AUDIO_DRIFT,
					MAX_CUTSCENE_AUDIO_DRIFT,
					value,
				)
			}
			continue
		}
		if key == MESH_TEXEL_DENSITY_KEY {
			if density, ok := strconv.parse_f32(value); ok && density > 0 {
				settings.mesh_texel_density = density
			} else {
				problem(
					problems,
					line,
					"%s takes a number of texels per meter above 0, not %q",
					key,
					value,
				)
			}
			continue
		}
		if known, message := parse_display_key(settings, key, value); known {
			if message != "" {
				problem(problems, line, "%s", message)
			}
			continue
		}
		found := false
		for name, k in QUALITY_KEY_NAMES {
			if name != key {
				continue
			}
			found = true
			q := &settings.quality
			ok: bool
			switch k {
			case .Preset:
				ok = enum_value(problems, line, key, value, &settings.preset)
			case .Shadows:
				ok = enum_value(problems, line, key, value, &q.shadows.level)
			case .Ray_Traced_Shadows:
				switch value {
				case "true":
					q.shadows.ray_traced, ok = true, true
				case "false":
					q.shadows.ray_traced, ok = false, true
				case:
					problem(problems, line, "%s takes true or false, not %q", key, value)
				}
			case .Ao:
				ok = enum_value(problems, line, key, value, &q.ao.technique)
			case .Ao_Level:
				ok = enum_value(problems, line, key, value, &q.ao.level)
			case .Gi:
				// World_Probes was the split cascades' technique's name, and older files keep it.
				if value == "World_Probes" {
					q.gi.technique, ok = .Split_Cascades, true
				} else {
					ok = enum_value(problems, line, key, value, &q.gi.technique)
				}
			case .Gi_Level:
				ok = enum_value(problems, line, key, value, &q.gi.level)
			case .Fog:
				ok = enum_value(problems, line, key, value, &q.fog)
			case .Aa:
				ok = enum_value(problems, line, key, value, &q.aa)
			case .Denoiser:
				ok = enum_value(problems, line, key, value, &q.denoiser)
			case .Render_Scale:
				scale: f32
				scale, ok = strconv.parse_f32(value)
				if ok {
					q.render_scale = scale
				} else {
					problem(
						problems,
						line,
						"%s takes a number from %v to 1, not %q",
						key,
						render.MIN_RENDER_SCALE,
						value,
					)
				}
			case .Lod_Error:
				error: f32
				error, ok = strconv.parse_f32(value)
				if ok {
					q.lod_error = error
				} else {
					problem(
						problems,
						line,
						"%s takes a number of pixels from %v to %v, not %q",
						key,
						render.MIN_LOD_ERROR,
						render.MAX_LOD_ERROR,
						value,
					)
				}
			case .Mesh_Pool:
				megabytes: uint
				megabytes, ok = strconv.parse_uint(value, 10)
				if ok && megabytes <= render.MAX_MESH_POOL {
					q.mesh_pool = u32(megabytes)
				} else {
					ok = false
					problem(
						problems,
						line,
						"%s takes a whole number of MiB from %v to %v, not %q",
						key,
						render.MIN_MESH_POOL,
						render.MAX_MESH_POOL,
						value,
					)
				}
			case .Texture_Pool:
				megabytes: uint
				megabytes, ok = strconv.parse_uint(value, 10)
				if ok && megabytes <= render.MAX_TEXTURE_POOL {
					q.texture_pool = u32(megabytes)
				} else {
					ok = false
					problem(
						problems,
						line,
						"%s takes a whole number of MiB from %v to %v, not %q",
						key,
						render.MIN_TEXTURE_POOL,
						render.MAX_TEXTURE_POOL,
						value,
					)
				}
			case .Texture_Anisotropy:
				taps: uint
				taps, ok = strconv.parse_uint(value, 10)
				if ok && taps >= 1 && taps <= format.MAX_TEXTURE_ANISOTROPY {
					q.texture_anisotropy = u8(taps)
				} else {
					ok = false
					problem(
						problems,
						line,
						"%s takes a whole number from 1 to %v, not %q",
						key,
						format.MAX_TEXTURE_ANISOTROPY,
						value,
					)
				}
			case .Residency_Budget:
				megabytes: uint
				megabytes, ok = strconv.parse_uint(value, 10)
				if ok && megabytes <= render.MAX_RESIDENCY_BUDGET {
					q.residency_budget = u32(megabytes)
				} else {
					ok = false
					problem(
						problems,
						line,
						"%s takes a whole number of MiB from %v to %v, not %q",
						key,
						render.MIN_RESIDENCY_BUDGET,
						render.MAX_RESIDENCY_BUDGET,
						value,
					)
				}
			case .Residency_Idle:
				frames: uint
				frames, ok = strconv.parse_uint(value, 10)
				if ok && frames <= render.MAX_RESIDENCY_IDLE {
					q.residency_idle = u32(frames)
				} else {
					ok = false
					problem(
						problems,
						line,
						"%s takes a whole number of frames from %v to %v, not %q",
						key,
						render.MIN_RESIDENCY_IDLE,
						render.MAX_RESIDENCY_IDLE,
						value,
					)
				}
			case .Texture_Mip_Bias:
				bias: int
				bias, ok = strconv.parse_int(value, 10)
				if ok &&
				   bias >= render.MIN_TEXTURE_MIP_BIAS &&
				   bias <= render.MAX_TEXTURE_MIP_BIAS {
					q.texture_mip_bias = i8(bias)
				} else {
					ok = false
					problem(
						problems,
						line,
						"%s takes a whole number from %v to %v, not %q",
						key,
						render.MIN_TEXTURE_MIP_BIAS,
						render.MAX_TEXTURE_MIP_BIAS,
						value,
					)
				}
			case .Virtual_Shadows:
				switch value {
				case "true":
					q.shadows.virtual, ok = true, true
				case "false":
					q.shadows.virtual, ok = false, true
				case:
					problem(problems, line, "%s takes true or false, not %q", key, value)
				}
			case .Virtual_Shadow_Cache:
				switch value {
				case "true":
					q.shadows.virtual_cache, ok = true, true
				case "false":
					q.shadows.virtual_cache, ok = false, true
				case:
					problem(problems, line, "%s takes true or false, not %q", key, value)
				}
			case .Atlas_Shadow_Cache:
				switch value {
				case "true":
					q.shadows.atlas_cache, ok = true, true
				case "false":
					q.shadows.atlas_cache, ok = false, true
				case:
					problem(problems, line, "%s takes true or false, not %q", key, value)
				}
			case .Reflections:
				ok = enum_value(problems, line, key, value, &q.reflections.technique)
			case .Reflections_Level:
				ok = enum_value(problems, line, key, value, &q.reflections.level)
			case .Clouds:
				ok = enum_value(problems, line, key, value, &q.clouds)
			case .Depth_Of_Field:
				ok = enum_value(problems, line, key, value, &q.depth_of_field)
			case .Fumes:
				ok = enum_value(problems, line, key, value, &q.fumes)
			case .Fume_Pool:
				megabytes: uint
				megabytes, ok = strconv.parse_uint(value, 10)
				if ok && megabytes <= render.MAX_FUME_POOL {
					q.fume_pool = u32(megabytes)
				} else {
					ok = false
					problem(
						problems,
						line,
						"%s takes a whole number of MiB from %v to %v, not %q",
						key,
						render.MIN_FUME_POOL,
						render.MAX_FUME_POOL,
						value,
					)
				}
			}
			if ok {
				settings.quality_given += {k}
			}
		}
		if !found {
			problem(problems, line, "there is no setting %q", key)
		}
	}
	for ig in ignores {
		layers := physics_layers(settings^)
		ok := true
		for pair in strings.split(ig.value, ",", context.temp_allocator) {
			a, _, b := strings.partition(pair, ":")
			ia, found_a := physics.layer_index(layers, strings.trim_space(a))
			ib, found_b := physics.layer_index(layers, strings.trim_space(b))
			if !found_a || !found_b {
				problem(
					problems,
					ig.line,
					"%s takes pairs of layers that physics.layers names, as A:B, not %q",
					PHYSICS_IGNORE_KEY,
					strings.trim_space(pair),
				)
				ok = false
				continue
			}
			physics.ignore(&layers, ia, ib)
		}
		if ok {
			settings.physics_layers = layers
		}
	}
}

// quality is the render quality that settings give on a device: the preset's, or the device's default without one,
// with each key that a file gave in place of the preset's.
quality :: proc(settings: Settings, caps: render.Caps) -> render.Quality {
	return with_keys(render.default_quality(caps), settings, caps)
}

// with_keys is a quality with the keys that settings give in place of its own: the preset's features, unless it is
// Custom, and then each other key.
with_keys :: proc(q: render.Quality, settings: Settings, caps: render.Caps) -> render.Quality {
	q := q
	if .Preset in settings.quality_given && settings.preset != .Custom {
		q = render.preset_quality(settings.preset, caps)
	}
	given, s := settings.quality_given, settings.quality
	if .Shadows in given {q.shadows.level = s.shadows.level}
	if .Ray_Traced_Shadows in given {q.shadows.ray_traced = s.shadows.ray_traced}
	if .Ao in given {q.ao.technique = s.ao.technique}
	if .Ao_Level in given {q.ao.level = s.ao.level}
	if .Gi in given {q.gi.technique = s.gi.technique}
	if .Gi_Level in given {q.gi.level = s.gi.level}
	if .Fog in given {q.fog = s.fog}
	if .Aa in given {q.aa = s.aa}
	if .Render_Scale in given {q.render_scale = s.render_scale}
	if .Lod_Error in given {q.lod_error = s.lod_error}
	if .Mesh_Pool in given {q.mesh_pool = s.mesh_pool}
	if .Texture_Pool in given {q.texture_pool = s.texture_pool}
	if .Texture_Anisotropy in given {q.texture_anisotropy = s.texture_anisotropy}
	if .Residency_Budget in given {q.residency_budget = s.residency_budget}
	if .Residency_Idle in given {q.residency_idle = s.residency_idle}
	if .Texture_Mip_Bias in given {q.texture_mip_bias = s.texture_mip_bias}
	if .Virtual_Shadows in given {q.shadows.virtual = s.shadows.virtual}
	if .Reflections in given {q.reflections.technique = s.reflections.technique}
	if .Reflections_Level in given {q.reflections.level = s.reflections.level}
	if .Clouds in given {q.clouds = s.clouds}
	if .Virtual_Shadow_Cache in given {q.shadows.virtual_cache = s.shadows.virtual_cache}
	if .Atlas_Shadow_Cache in given {q.shadows.atlas_cache = s.shadows.atlas_cache}
	if .Depth_Of_Field in given {q.depth_of_field = s.depth_of_field}
	if .Denoiser in given {q.denoiser = s.denoiser}
	if .Fumes in given {q.fumes = s.fumes}
	if .Fume_Pool in given {q.fume_pool = s.fume_pool}
	return render.clamp_quality(q, caps)
}

// quality_values are a quality's keys and values, every key, as a settings file holds them.
quality_values :: proc(q: render.Quality, caps: render.Caps) -> (values: [Quality_Key]string) {
	name :: proc(value: $T) -> string {
		n, _ := reflect.enum_name_from_value(value)
		return n
	}
	values = {
		.Preset               = name(render.quality_preset(q, caps)),
		.Shadows              = name(q.shadows.level),
		.Ray_Traced_Shadows   = q.shadows.ray_traced ? "true" : "false",
		.Ao                   = name(q.ao.technique),
		.Ao_Level             = name(q.ao.level),
		.Gi                   = name(q.gi.technique),
		.Gi_Level             = name(q.gi.level),
		.Fog                  = name(q.fog),
		.Aa                   = name(q.aa),
		.Render_Scale         = fmt.tprintf("%v", q.render_scale),
		.Lod_Error            = fmt.tprintf("%v", q.lod_error),
		.Mesh_Pool            = fmt.tprintf("%v", q.mesh_pool),
		.Texture_Pool         = fmt.tprintf("%v", q.texture_pool),
		.Texture_Anisotropy   = fmt.tprintf("%v", q.texture_anisotropy),
		.Residency_Budget     = fmt.tprintf("%v", q.residency_budget),
		.Residency_Idle       = fmt.tprintf("%v", q.residency_idle),
		.Texture_Mip_Bias     = fmt.tprintf("%v", q.texture_mip_bias),
		.Virtual_Shadows      = q.shadows.virtual ? "true" : "false",
		.Reflections          = name(q.reflections.technique),
		.Reflections_Level    = name(q.reflections.level),
		.Clouds               = name(q.clouds),
		.Virtual_Shadow_Cache = q.shadows.virtual_cache ? "true" : "false",
		.Atlas_Shadow_Cache   = q.shadows.atlas_cache ? "true" : "false",
		.Depth_Of_Field       = name(q.depth_of_field),
		.Denoiser             = name(q.denoiser),
		.Fumes                = name(q.fumes),
		.Fume_Pool            = fmt.tprintf("%v", q.fume_pool),
	}
	return
}

// set_value is a settings file's text with a key set to a value: its last line with the key replaced, and its other
// lines with the key removed, or a line added at the end. The other lines stay as they were, comments too, as the
// editor's ProjectSettings.Set keeps them.
set_value :: proc(text, key, value: string, allocator := context.temp_allocator) -> string {
	line_key :: proc(line: string) -> string {
		key, _, _ := format.settings_line(line)
		return key
	}
	lines := make([dynamic]string, context.temp_allocator)
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		append(&lines, line)
	}
	last := -1
	for line, i in lines {
		if line_key(line) == key {
			last = i
		}
	}
	b := strings.builder_make(allocator)
	for line, i in lines {
		switch {
		case i == last:
			fmt.sbprintf(&b, "%s = %s\n", key, value)
		case line_key(line) != key:
			fmt.sbprintf(&b, "%s\n", line)
		}
	}
	if last < 0 {
		fmt.sbprintf(&b, "%s = %s\n", key, value)
	}
	return strings.to_string(b)
}

// save_quality writes a quality to the user file beside a project file, every key of it, so the user file alone gives
// it. The file's other lines stay. The next refresh reads it back. It returns false if it could not write the file.
save_quality :: proc(
	platform: ^core.Platform_API,
	path: string,
	q: render.Quality,
	caps: render.Caps,
) -> bool {
	user := user_path(path, platform.frame_allocator)
	text := ""
	if data, ok := platform.file_read(user, 1, platform.frame_allocator); ok {
		text = string(data)
	}
	for value, k in quality_values(q, caps) {
		text = set_value(text, QUALITY_KEY_NAMES[k], value, platform.frame_allocator)
	}
	if !platform.file_write(user, transmute([]byte)text) {
		log.errorf("project: could not write %s", user)
		return false
	}
	return true
}

// write is a settings file that holds settings, for the editor's tests and tools.
write :: proc(settings: Settings, allocator := context.allocator) -> string {
	name, _ := reflect.enum_name_from_value(settings.output)
	return strings.concatenate(
		{
			"# Project settings (see docs/overview/architecture.md#project-settings).\noutput = ",
			name,
			"\n",
		},
		allocator,
	)
}

// refresh reads the project file and its user file the first time, and again when either changed. It returns true
// when it read them.
refresh :: proc(w: ^Watch, platform: ^core.Platform_API, path: string) -> (changed: bool) {
	user := user_path(path, platform.frame_allocator)
	project_time, user_time := platform.file_modified(path), platform.file_modified(user)
	if w.read && project_time == w.project && user_time == w.user {
		return false
	}
	w.read, w.project, w.user = true, project_time, user_time
	settings: Settings
	for file in ([]string{path, user}) {
		data, ok := platform.file_read(file, 1, platform.frame_allocator)
		if !ok {
			continue
		}
		problems := make([dynamic]string, platform.frame_allocator)
		parse(string(data), &settings, &problems)
		for p in problems {
			log.warnf("project: %s:%s", file, p)
		}
	}
	w.settings = settings
	return true
}
