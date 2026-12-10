package core

import "base:runtime"
import "core:log"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:reflect"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"

import audio_boundary "cinnabar:core/audio"
import audio_host "cinnabar:core/audio/host"
import audio_plugin "cinnabar:core/audio/plugin"
import "cinnabar:core/gpu"
import "cinnabar:core/jobs"
import physics "cinnabar:core/physics"
import physics_host "cinnabar:core/physics/host"
import physics_null "cinnabar:core/physics/null"
import "cinnabar:core/profile"
import script_host "cinnabar:core/script"

// A comma-separated list of gpu.Feature names that core hides from the game, to test fallback paths on hardware
// that has the features. For example: CINNABAR_DISABLE_FEATURES=Mesh_Shaders.
DISABLE_FEATURES_VARIABLE :: "CINNABAR_DISABLE_FEATURES"
// A gpu.Output_Request name that replaces the game's requests, to see an output mode without the game's settings. For
// example: CINNABAR_OUTPUT=Scrgb.
OUTPUT_VARIABLE :: "CINNABAR_OUTPUT"
// 1 asks the game to play the audio device's test tone (see docs/core/audio.md#test-tone).
TEST_TONE_VARIABLE :: "CINNABAR_TEST_TONE"
// A number of frames that each streamed transfer goes on reporting that it is not done after the backend finished it,
// to test what waits for streaming, such as a render out's frames (see docs/editor/cutscene-editor.md#render-out). For
// example: CINNABAR_STREAM_DELAY_FRAMES=30.
STREAM_DELAY_VARIABLE :: "CINNABAR_STREAM_DELAY_FRAMES"

// Stream_Delay holds the transfers that the backend finished while STREAM_DELAY_VARIABLE delays them, by the frame that
// the backend first reported each done.
@(private = "file")
Stream_Delay :: struct {
	frames: u64,
	done:   map[gpu.Transfer]u64,
	mutex:  sync.Mutex,
}

@(private = "file")
stream_delay: Stream_Delay

// transfer_done is the backend's answer, held back by STREAM_DELAY_VARIABLE's frames when it is set.
@(private = "file")
transfer_done :: proc(transfer: gpu.Transfer) -> bool {
	if !backend.transfer_done(transfer) {
		return false
	}
	d := &stream_delay
	if d.frames == 0 {
		return true
	}
	sync.guard(&d.mutex)
	first, seen := d.done[transfer]
	if !seen {
		d.done[transfer] = platform.frame_index
		return false
	}
	// The entry stays, so a transfer that is asked again, with others of its stream, stays done.
	return platform.frame_index - first >= d.frames
}

// The build selects the GPU backend by pointing this collection at a backend package.
import backend "gpu_backend:."
// And the physics backend's loader the same way: a backend that the build links, or the plugin loader, which loads the
// project's choice (see docs/physics/backends.md#loading).
import physics_backend "physics_backend:."

PERMANENT_RESERVE :: 4 * mem.Gigabyte
FRAME_RESERVE :: 256 * mem.Megabyte
LEVEL_RESERVE :: 1 * mem.Gigabyte

@(private)
Platform :: struct {
	permanent:          virtual.Arena,
	frame:              [FRAME_ARENAS]virtual.Arena,
	level:              virtual.Arena,
	// How many times level_unload freed the level arena.
	level_generation:   u64,
	// With RETIRED_MEMORY_FAULTS, the Level arenas that level_unload retired.
	retired_levels:     Retired_Levels,
	// The memory of each loaded scene, which level_unload closes too.
	scenes:             Scene_Memories,
	frame_index:        u64,
	start:              time.Tick,
	last_frame:         time.Tick,
	// Read once per frame, so the game and the GPU backend agree on it.
	window_size:        [2]i32,
	// In shared mode, the size that the reader asked for, which replaces the hidden window's. Zero until it asks.
	shared_size:        [2]i32,
	disabled_features:  gpu.Features,
	// From OUTPUT_VARIABLE, which then ignores the game's requests.
	output_override:    Maybe(gpu.Output_Request),
	// The output that the game asked for last, or the override's: what Display_State reports.
	output_request:     gpu.Output_Request,
	frame_rate_limit:   i32,
	// The host renders into shared textures for the editor, with the window hidden, so window modes do not apply. A
	// mode change in it is logged once.
	shared_mode:        bool,
	mode_ignored:       bool,
	// The game's virtual memory reservations, released at a soft restart.
	reservations:       [dynamic][]byte,
	reservations_mutex: sync.Mutex,
	// The game's reads of file ranges, ended at a soft restart.
	file_reads:         File_Reads,
	// The most that a frame's arena used since memory_stats last read it.
	frame_peak:         uint,
	// The most that the main thread's temporary memory held when begin_frame freed it, since memory_stats last read it.
	temp_peak:          uint,
	// Each user's operations on the heap since memory_stats last read them (see counted_heap).
	heap:               [Heap_User]Heap_Counts,
	// The frame arenas' allocations by call site, and those of the frame that used the most since memory_stats last
	// read them.
	frame_sites:        Frame_Sites,
	// Input from the editor, for the next frame.
	input_queue:        [dynamic]Input_Event,
	// What the pads' motors were asked to do and were last told. begin_frame and the game's gamepad_rumble change it.
	rumble:             Rumbles,
	// What the game asked of the mouse lock in this frame, which only set_mouse_locked writes. The next begin_frame
	// takes it to the window, or in shared mode, take_mouse_lock_request takes it for the editor first.
	mouse_lock_request: Maybe(bool),
	// What the physics backend calls. The backend keeps its address.
	physics_host:       physics.Host,
	// What the audio backend calls. The backend keeps its address.
	audio_host:         audio_boundary.Host,
	audio:              Audio_Device,
	api:                Platform_API,
}

@(private)
platform: Platform

// A non-empty shared_target renders into shared textures for another process, such as the editor, with the window
// hidden (see docs/gpu/presentation.md#presentation). A non-zero adapter is the LUID of the GPU to use. content_dir and
// project_path are where the game's files are; empty, they are beside the executable (see game_paths). physics is the
// physics backend's name; empty, it is the project's physics.backend, or jolt. audio is the audio backend's name; empty,
// it is the project's audio.backend, or the mixer. save_dir is the folder for the player's data (see
// Platform_API.save_dir); empty, it is save beside the executable. init creates it. user_settings_path is the user's
// settings file (see Platform_API.user_settings_path); empty, it is the one beside the project's.
init :: proc(
	title: string,
	width: i32 = 1280,
	height: i32 = 720,
	shared_target := "",
	adapter: u64 = 0,
	content_dir := "",
	project_path := "",
	physics_backend_name := "",
	audio_backend_name := "",
	save_dir := "",
	user_settings_path := "",
) -> bool {
	if err := virtual.arena_init_static(&platform.permanent, PERMANENT_RESERVE); err != nil {
		log.errorf("core: permanent arena: %v", err)
		return false
	}
	exe_dir, exe_err := os.get_executable_directory(context.temp_allocator)
	if exe_err != nil {
		log.errorf("core: cannot find the executable's directory: %v", exe_err)
		return false
	}
	// From the heap, not the permanent arena, which a soft restart frees: the next game reads them too.
	content, project, user := game_paths(
		exe_dir,
		content_dir,
		project_path,
		user_settings_path,
		runtime.heap_allocator(),
	)
	save := save_dir
	if save == "" {
		save, _ = filepath.join({exe_dir, "save"}, context.temp_allocator)
	}
	save = absolute(save, runtime.heap_allocator())
	if err := os.make_directory_all(save); err != nil && !os.exists(save) {
		log.warnf("core: cannot create the save folder %s: %v", save, err)
	}
	for &arena in platform.frame {
		if err := virtual.arena_init_static(&arena, FRAME_RESERVE); err != nil {
			log.errorf("core: frame arena: %v", err)
			return false
		}
	}
	frame_sites_init(&platform.frame_sites, &platform.frame)
	if err := virtual.arena_init_static(&platform.level, LEVEL_RESERVE); err != nil {
		log.errorf("core: level arena: %v", err)
		return false
	}
	when RETIRED_MEMORY_FAULTS {
		_retired_faults_watch()
		log.info(
			"core: retired frame and level memory faults (see docs/core/jobs-and-memory.md#retired-memory)",
		)
	}
	if !profile.init() {
		log.error("core: failed to start the profiler")
		return false
	}
	// The jobs start with this context, so their heap memory is counted too.
	context.allocator = counted_heap(.Other)
	if !jobs.init() {
		log.error("core: failed to start the job system")
		return false
	}
	platform.physics_host = physics_host.table(counted_heap(.Physics))
	backend_name :=
		physics_backend_name if physics_backend_name != "" else physics_host.backend_setting(project, user, context.temp_allocator)
	physics_api := load_physics(&platform.physics_host, backend_name)
	physics_host.bind(physics_api)
	info := physics_api.info()
	log.infof("core: physics %s %s", info.name, info.version)
	platform.audio_host = audio_host.table(audio_device_write, audio_device_status)
	audio_name :=
		audio_backend_name if audio_backend_name != "" else audio_host.backend_setting(project, user, context.temp_allocator)
	audio_api := audio_plugin.load(&platform.audio_host, audio_name)
	audio_info := audio_api.info()
	log.infof("core: audio %s %s", audio_info.name, audio_info.version)
	if !_window_open(title, width, height, visible = shared_target == "") {
		log.error("core: failed to open window")
		return false
	}
	platform.window_size = _window_size()
	platform.shared_mode = shared_target != ""
	{
		// The backend keeps the context's allocator for its own memory.
		context.allocator = counted_heap(.Gpu)
		if !backend.init(_window_native_handle(), platform.window_size, shared_target, adapter) {
			log.error("core: failed to initialize the GPU backend")
			return false
		}
	}

	platform.disabled_features = read_disabled_features()
	platform.output_override = read_output_override()
	if request, ok := platform.output_override.?; ok {
		backend.request_output(request)
		platform.output_request = request
	}
	platform.reservations = make([dynamic][]byte)
	audio_init(&platform.audio)

	platform.start = time.tick_now()
	platform.last_frame = platform.start
	if frames, set := strconv.parse_u64(os.get_env(STREAM_DELAY_VARIABLE, context.temp_allocator));
	   set && frames > 0 {
		log.warnf(
			"core: %s holds each streamed transfer back %d frames",
			STREAM_DELAY_VARIABLE,
			frames,
		)
		stream_delay = {
			frames = frames,
			done   = make(map[gpu.Transfer]u64, runtime.heap_allocator()),
		}
	}
	platform.api = {
		permanent_allocator             = virtual.arena_allocator(&platform.permanent),
		frame_allocator                 = frame_sites_allocator(
			&platform.frame_sites,
			&platform.frame,
			0,
		),
		level_allocator                 = virtual.arena_allocator(&platform.level),
		level_unload                    = level_unload,
		level_generation                = level_generation,
		scene_memory_open               = scene_memory_open,
		scene_memory_close              = scene_memory_close,
		scene_memory_alive              = scene_memory_alive,
		scene_memory_allocator          = scene_memory_allocator,
		scene_memory_scope              = scene_memory_scope,
		asset_allocator                 = counted_heap(.Assets),
		heap_allocator                  = counted_heap(.Game),
		content_dir                     = content,
		project_path                    = project,
		user_settings_path              = user,
		save_dir                        = save,
		memory_reserve                  = memory_reserve,
		memory_commit                   = memory_commit,
		memory_release                  = memory_release,
		time_seconds                    = time_seconds,
		input                           = _window_input,
		gamepad_rumble                  = gamepad_rumble,
		set_mouse_locked                = set_mouse_locked,
		file_read                       = file_read,
		file_read_range                 = file_read_range,
		file_modified                   = file_modified,
		file_size                       = file_size,
		file_write                      = file_write,
		file_read_begin                 = file_read_begin,
		file_read_result                = file_read_result,
		file_read_end                   = file_read_end,
		window_size                     = window_size,
		set_window_title                = _window_set_title,
		display_resolutions             = display_resolutions,
		display_state                   = display_state,
		set_window_mode                 = set_window_mode,
		set_frame_rate_limit            = set_frame_rate_limit,
		jobs_run                        = jobs.run,
		jobs_wait                       = jobs.wait,
		jobs_lock                       = jobs.lock,
		jobs_unlock                     = jobs.unlock,
		jobs_worker_count               = jobs.worker_count,
		profile                         = profile.procs(),
		audio_write                     = audio_write,
		audio_status                    = audio_status,
		audio_test_tone                 = os.get_env(
			TEST_TONE_VARIABLE,
			context.temp_allocator,
		) == "1",
		gpu_features                    = gpu_features,
		gpu_adapter                     = backend.adapter,
		gpu_video_memory                = backend.video_memory,
		gpu_frame_target                = backend.frame_target,
		gpu_output                      = backend.output,
		gpu_request_output              = gpu_request_output,
		gpu_preview_target              = backend.preview_target,
		gpu_release_preview_target      = backend.release_preview_target,
		gpu_viewport_target             = backend.viewport_target,
		gpu_release_viewport_target     = backend.release_viewport_target,
		gpu_capture_texture             = backend.request_texture_capture,
		gpu_pipeline_status             = backend.pipeline_status,
		gpu_submit                      = backend.submit,
		gpu_upload                      = backend.upload,
		gpu_stream_buffer               = backend.stream_buffer,
		gpu_stream_texture              = backend.stream_texture,
		gpu_transfer_done               = transfer_done,
		gpu_read_buffer                 = backend.read_buffer,
		gpu_create_buffer               = backend.create_buffer,
		gpu_create_texture              = backend.create_texture,
		gpu_create_texture_view         = backend.create_texture_view,
		gpu_create_sampler              = backend.create_sampler,
		gpu_create_graphics_pipeline    = backend.create_graphics_pipeline,
		gpu_create_compute_pipeline     = backend.create_compute_pipeline,
		gpu_update_graphics_pipeline    = backend.update_graphics_pipeline,
		gpu_update_compute_pipeline     = backend.update_compute_pipeline,
		gpu_create_ray_tracing_pipeline = backend.create_ray_tracing_pipeline,
		gpu_update_ray_tracing_pipeline = backend.update_ray_tracing_pipeline,
		gpu_create_accel                = backend.create_accel,
		gpu_accel_reference             = backend.accel_reference,
		gpu_upscalers                   = backend.upscalers,
		gpu_create_upscaler             = backend.create_upscaler,
		gpu_denoisers                   = backend.denoisers,
		gpu_create_denoiser             = backend.create_denoiser,
		gpu_destroy_buffer              = backend.destroy_buffer,
		gpu_destroy_texture             = backend.destroy_texture,
		gpu_destroy_sampler             = backend.destroy_sampler,
		gpu_destroy_pipeline            = backend.destroy_pipeline,
		gpu_destroy_accel               = backend.destroy_accel,
		gpu_destroy_upscaler            = backend.destroy_upscaler,
		gpu_destroy_denoiser            = backend.destroy_denoiser,
		gpu_destroy_scope               = backend.destroy_scope,
		script_open                     = script_host.open,
		script_close                    = script_host.close,
		script_push_binding             = script_host.push_binding,
		script_atom                     = script_host.atom,
		script_direct_access            = script_host.direct_access,
		physics                         = physics_api^,
		audio                           = audio_api^,
	}
	return true
}

// load_physics loads the named physics backend and checks that it has this build's API version and layouts, or gives
// the null backend, with an error, so that the game runs without physics rather than not at all.
@(private = "file")
load_physics :: proc(host: ^physics.Host, name: string) -> ^physics.Physics_API {
	api := physics_backend.load(host, name)
	if api == nil {
		log.errorf("core: physics backend %q did not load, so the game runs without physics", name)
		return physics_null.load(host)
	}
	info := api.info()
	if info.api_version != physics.API_VERSION || info.layout != physics.layout_signature() {
		log.errorf(
			"core: physics backend %q has physics API version %d and layout %x, not %d and %x, so the game runs without physics",
			name,
			info.api_version,
			info.layout,
			physics.API_VERSION,
			physics.layout_signature(),
		)
		return physics_null.load(host)
	}
	return api
}

// game_paths resolves where the game's files are: content_dir, project_path and user_settings_path as given, or content
// and project.settings in the executable's directory and the user file beside the project's when empty. All come back
// absolute, so a change of the working directory later cannot move them, and in allocator.
game_paths :: proc(
	exe_dir, content_dir, project_path, user_settings_path: string,
	allocator: runtime.Allocator,
) -> (
	content, project, user: string,
) {
	content, project, user = content_dir, project_path, user_settings_path
	if content == "" {
		content, _ = filepath.join({exe_dir, "content"}, context.temp_allocator)
	}
	if project == "" {
		project, _ = filepath.join({exe_dir, "project.settings"}, context.temp_allocator)
	}
	if user == "" {
		user = user_settings_beside(project, context.temp_allocator)
	}
	return absolute(content, allocator), absolute(project, allocator), absolute(user, allocator)
}

// The user file's name is the project file's with USER_SUFFIX before its extension.
USER_SUFFIX :: ".user"

// user_settings_beside is the user file beside a project file: project.settings has project.user.settings. Version
// control ignores it. It comes back in allocator.
user_settings_beside :: proc(project_path: string, allocator: runtime.Allocator) -> string {
	dot := strings.last_index_byte(project_path, '.')
	slash := max(
		strings.last_index_byte(project_path, '/'),
		strings.last_index_byte(project_path, '\\'),
	)
	if dot <= slash {
		return strings.concatenate({project_path, USER_SUFFIX}, allocator)
	}
	return strings.concatenate({project_path[:dot], USER_SUFFIX, project_path[dot:]}, allocator)
}

// dev_save_dir is the development host's save folder: build/save in the directory of the project's settings file,
// which the project's gitignored build folder holds. It comes back in allocator.
dev_save_dir :: proc(project_path: string, allocator: runtime.Allocator) -> string {
	dir, _ := filepath.join({filepath.dir(project_path), "build", "save"}, allocator)
	return dir
}

@(private)
absolute :: proc(path: string, allocator: runtime.Allocator) -> string {
	if full, err := os.get_absolute_path(path, allocator); err == nil {
		return full
	}
	return strings.clone(path, allocator)
}

shutdown :: proc() {
	delete(stream_delay.done)
	stream_delay = {}
	rumble_send(rumble_stop_all(&platform.rumble))
	// The backend first: it writes to the device from its own thread.
	platform.api.audio.shutdown()
	audio_shutdown(&platform.audio)
	platform.api.physics.shutdown()
	backend.shutdown()
	_window_close()
	// Its jobs must be done before the job system stops: a read's job frees what an ended read left.
	file_reads_end_all(&platform.file_reads)
	file_reads_wait(&platform.file_reads)
	jobs.shutdown()
	profile.shutdown()
	release_reservations()
	delete(platform.reservations)
	delete(platform.api.content_dir, runtime.heap_allocator())
	delete(platform.api.project_path, runtime.heap_allocator())
	delete(platform.api.user_settings_path, runtime.heap_allocator())
	delete(platform.api.save_dir, runtime.heap_allocator())
	delete(platform.input_queue)
	when RETIRED_MEMORY_FAULTS {
		_retired_faults_unwatch()
	}
	frame_sites_destroy(&platform.frame_sites)
	for &arena in platform.frame {
		virtual.arena_destroy(&arena)
	}
	scene_memories_close_all(&platform.scenes)
	virtual.arena_destroy(&platform.level)
	retired_levels_release(&platform.retired_levels)
	virtual.arena_destroy(&platform.permanent)
}

platform_api :: proc() -> ^Platform_API {
	return &platform.api
}

// begin_frame frees the main thread's temporary memory, polls platform events, waits for the GPU backend to accept a
// new frame and swaps the frame arena. It returns false when the window was closed.
begin_frame :: proc() -> (dt: time.Duration, keep_running: bool) {
	// The runtime's context.temp_allocator on the main thread, which the frame code on the main fiber, the game's
	// included, and the host's code between frames allocate from. Jobs have their own (see jobs.fiber_main).
	temp := &runtime.global_default_temp_allocator_data.arena
	platform.temp_peak = max(platform.temp_peak, temp.total_used)
	runtime.arena_free_all(temp)
	profile.frame_boundary()
	profile.zone_text("Begin frame", .Frame)
	// In shared mode the editor holds the mouse, and a request that the host did not take for it ends here.
	mouse_lock := platform.mouse_lock_request
	platform.mouse_lock_request = nil
	keep_running = _window_poll(nil if platform.shared_mode else mouse_lock)
	_window_apply_input(platform.input_queue[:])
	clear(&platform.input_queue)
	rumble_frame()
	platform.window_size = platform.shared_size if platform.shared_size != {} else _window_size()
	backend.begin_frame(platform.window_size)

	now := time.tick_now()
	dt = time.tick_diff(platform.last_frame, now)
	platform.last_frame = now

	platform.frame_index += 1
	index := int(platform.frame_index % len(platform.frame))
	frame := &platform.frame[index]
	peak := frame.total_used > platform.frame_peak
	platform.frame_peak = max(platform.frame_peak, frame.total_used)
	frame_sites_reset(&platform.frame_sites, index, peak)
	frame_arena_reuse(&platform.frame, index)
	platform.api.frame_allocator = frame_sites_allocator(
		&platform.frame_sites,
		&platform.frame,
		index,
	)
	return
}

// end_frame presents the frame. The GPU backend paces frames to vsync.
end_frame :: proc() {
	profile.zone_text("End frame", .Frame)
	if !drain_jobs() {
		log.error(
			"core: jobs ran past the end of the frame. Wait for every counter before the frame ends.",
		)
	}
	backend.end_frame()
}

@(private = "file")
drain_jobs :: proc() -> bool {
	profile.zone_text("Drain jobs", .Frame)
	return jobs.drain_frame()
}

// alloc_game_state allocates zeroed root game state from the permanent arena.
alloc_game_state :: proc(size: int) -> rawptr {
	ptr, err := mem.alloc(size, GAME_STATE_ALIGN, platform.api.permanent_allocator)
	if err != nil {
		log.panicf("core: failed to allocate %d bytes of game state: %v", size, err)
	}
	return ptr
}

// level_unload is Platform_API.level_unload: it closes every scene's memory, frees the level arena and destroys the
// GPU resources in the Level scope. With RETIRED_MEMORY_FAULTS, it retires the level arena and continues in a new one.
@(private = "file")
level_unload :: proc() {
	if count := scene_memories_close_all(&platform.scenes, destroy_scene_scope); count > 0 {
		log.debugf("core: closed the memory of %d scenes", count)
	}
	when RETIRED_MEMORY_FAULTS {
		level_retire(&platform.retired_levels, &platform.level, platform.level_generation)
	} else {
		virtual.arena_free_all(&platform.level)
	}
	if count := backend.destroy_scope(.Level); count > 0 {
		log.debugf("core: destroyed %d GPU resources in the Level scope", count)
	}
	platform.level_generation += 1
}

// scene_memory_open is Platform_API.scene_memory_open.
@(private = "file")
scene_memory_open :: proc() -> (Scene_Memory, bool) {
	return scene_memories_open(&platform.scenes)
}

// scene_memory_close is Platform_API.scene_memory_close: it frees the scene's arena and destroys the GPU resources in
// its scope.
@(private = "file")
scene_memory_close :: proc(m: Scene_Memory) {
	if slot, ok := scene_memories_close(&platform.scenes, m); ok {
		destroy_scene_scope(slot)
	}
}

// scene_memory_alive is Platform_API.scene_memory_alive.
@(private = "file")
scene_memory_alive :: proc(m: Scene_Memory) -> bool {
	return scene_memories_alive(&platform.scenes, m)
}

// scene_memory_allocator is Platform_API.scene_memory_allocator.
@(private = "file")
scene_memory_allocator :: proc(m: Scene_Memory) -> runtime.Allocator {
	return scene_memories_allocator(&platform.scenes, m)
}

// Each slot of the scenes' memory has a GPU scope, and a scope is a u8.
#assert(gpu.FIRST_SCENE_SCOPE + MAX_SCENE_MEMORY <= 256)

// scene_memory_scope is Platform_API.scene_memory_scope.
@(private = "file")
scene_memory_scope :: proc(m: Scene_Memory) -> gpu.Scope {
	return gpu.scene_scope(int(m.slot))
}

@(private = "file")
destroy_scene_scope :: proc(slot: int) {
	if count := backend.destroy_scope(gpu.scene_scope(slot)); count > 0 {
		log.debugf(
			"core: destroyed %d GPU resources in the scope of the scene memory %d",
			count,
			slot,
		)
	}
}

// level_generation is Platform_API.level_generation.
@(private = "file")
level_generation :: proc() -> u64 {
	return platform.level_generation
}

// soft_restart runs between the old game's shutdown and the new game's init. It unloads the level, destroys the GPU
// resources in the Game scope, the virtual memory reservations, the file reads, the script VMs, the physics worlds and
// the audio backend's voices, sounds and buses, which the old game may have left, and frees all permanent allocations.
soft_restart :: proc() {
	rumble_send(rumble_stop_all(&platform.rumble))
	// The new game did not ask for the mouse. In shared mode the editor ends its lock when the game restarts.
	platform.mouse_lock_request = nil
	_window_unlock_mouse()
	if count := platform.api.audio.reset(); count > 0 {
		log.debugf("core: stopped %d audio voices that the game left playing", count)
	}
	if count := script_host.close_all(); count > 0 {
		log.debugf("core: closed %d script VMs that the game left open", count)
	}
	if count := platform.api.physics.world_destroy_all(); count > 0 {
		log.debugf("core: destroyed %d physics worlds that the game left", count)
	}
	level_unload()
	if count := backend.destroy_scope(.Game); count > 0 {
		log.debugf("core: destroyed %d GPU resources that the game left in the Game scope", count)
	}
	if count := release_reservations(); count > 0 {
		log.debugf("core: released %d memory reservations that the game left", count)
	}
	if count := file_reads_end_all(&platform.file_reads); count > 0 {
		log.debugf("core: ended %d file reads that the game left", count)
	}
	virtual.arena_free_all(&platform.permanent)
}

// gamepad_rumble is Platform_API.gamepad_rumble.
@(private = "file")
gamepad_rumble :: proc(slot: int, low, high: f32, seconds: f64) {
	rumble_set(&platform.rumble, slot, low, high, seconds, time.tick_now())
}

// set_mouse_locked is Platform_API.set_mouse_locked. The last request of a frame is the one that counts.
@(private = "file")
set_mouse_locked :: proc(locked: bool) {
	platform.mouse_lock_request = locked
}

// take_mouse_lock_request gives the host what the game asked of the mouse lock in this frame, in shared mode, where
// the editor's Game view holds the mouse (see docs/core/input.md#mouse-lock). Outside shared mode the window takes the
// request, and this gives nothing.
take_mouse_lock_request :: proc() -> (locked, ok: bool) {
	if !platform.shared_mode {
		return
	}
	locked, ok = platform.mouse_lock_request.?
	platform.mouse_lock_request = nil
	return
}

// rumble_frame ends the rumbles that are over and tells the pads whose motors changed. Only the foreground window
// vibrates a pad, as only it reads one, and only a connected pad does.
@(private = "file")
rumble_frame :: proc() {
	active: [MAX_GAMEPADS]bool
	if _window_has_focus() {
		for pad, slot in _window_input().gamepads {
			active[slot] = pad.connected
		}
	}
	rumble_send(rumble_update(&platform.rumble, time.tick_now(), active))
}

@(private = "file")
rumble_send :: proc(changes: [MAX_GAMEPADS]Maybe(Motors)) {
	for change, slot in changes {
		if motors, ok := change.?; ok {
			xinput_set_motors(slot, motors)
		}
	}
}

// gpu_features is the backend's optional features without those that CINNABAR_DISABLE_FEATURES hides.
gpu_features :: proc() -> gpu.Features {
	return backend.features() - platform.disabled_features
}

@(private = "file")
gpu_request_output :: proc(request: gpu.Output_Request) {
	if platform.output_override == nil {
		backend.request_output(request)
		platform.output_request = request
	}
}

// display_resolutions is the distinct sizes of the display modes of the window's monitor, largest first, in allocator.
@(private = "file")
display_resolutions :: proc(allocator: runtime.Allocator) -> [][2]i32 {
	if platform.shared_mode {
		return nil
	}
	return _window_resolutions(allocator)
}

// display_state is how the window is shown, and whether the display is in HDR.
@(private = "file")
display_state :: proc() -> Display_State {
	state := _window_display_state()
	state.hdr_available = backend.output().display.hdr
	state.output = platform.output_request
	state.frame_rate_limit = platform.frame_rate_limit
	return state
}

// set_frame_rate_limit makes fps the most frames a second from the next frame on, in shared mode as in a window, or
// lifts the limit with 0 (see docs/gpu/presentation.md#pacing). It clamps fps to MAX_FRAME_RATE_LIMIT.
@(private = "file")
set_frame_rate_limit :: proc(fps: i32) {
	platform.frame_rate_limit = clamp(fps, 0, MAX_FRAME_RATE_LIMIT)
	backend.set_frame_rate_limit(int(platform.frame_rate_limit))
}

// set_window_mode shows the window in a mode and a size, from the next frame on (see
// docs/gpu/presentation.md#window-modes). The swapchain follows the window's size when the frame starts. It returns
// false, with the window as it was, when the display mode or the window did not change, and always in shared mode,
// where the editor owns the window's size.
@(private = "file")
set_window_mode :: proc(mode: Window_Mode, size: [2]i32) -> bool {
	if platform.shared_mode {
		if !platform.mode_ignored {
			platform.mode_ignored = true
			log.info("core: shared mode ignores window mode changes")
		}
		return false
	}
	return _window_set_mode(mode, size)
}

@(private = "file")
read_output_override :: proc() -> Maybe(gpu.Output_Request) {
	value := strings.trim_space(os.get_env(OUTPUT_VARIABLE, context.temp_allocator))
	if value == "" {
		return nil
	}
	request, ok := reflect.enum_from_name(gpu.Output_Request, value)
	if !ok {
		log.warnf("core: %s: unknown output %q", OUTPUT_VARIABLE, value)
		return nil
	}
	log.infof("core: output %v", request)
	return request
}

@(private = "file")
read_disabled_features :: proc() -> (disabled: gpu.Features) {
	value := os.get_env(DISABLE_FEATURES_VARIABLE, context.temp_allocator)
	for name in strings.split_iterator(&value, ",") {
		trimmed := strings.trim_space(name)
		if feature, ok := reflect.enum_from_name(gpu.Feature, trimmed); ok {
			disabled += {feature}
		} else if trimmed != "" {
			log.warnf("core: %s: unknown feature %q", DISABLE_FEATURES_VARIABLE, trimmed)
		}
	}
	if disabled != {} {
		log.infof("core: hiding GPU features %v", disabled)
	}
	return
}

// queue_input adds input that does not come from the window, such as the editor's, to the next frame's. Call it from
// the main thread between frames.
queue_input :: proc(events: []Input_Event) {
	append(&platform.input_queue, ..events)
}

// The largest shared target side. A reader that asks for more gets this.
MAX_SHARED_SIZE :: 8192

// resize_shared_target sets the size of the shared target from the next frame (see docs/editor/viewport.md#viewport). The
// game sees it as the window size.
resize_shared_target :: proc(size: [2]i32) {
	platform.shared_size = {clamp(size.x, 1, MAX_SHARED_SIZE), clamp(size.y, 1, MAX_SHARED_SIZE)}
}

// shared_target is the shared target's current generation: its object name prefix, in temporary memory, its
// generation number and its size. It is empty outside shared mode.
shared_target :: backend.shared_target

// gpu_stats is the GPU backend's resource counts and memory, for the host's stats. Call it between frames.
gpu_stats :: backend.stats

// Memory_Stats is the host's memory, for the editor's resource monitor (see docs/core/jobs-and-memory.md#measuring-memory).
Memory_Stats :: struct {
	// The process's private memory. It grows with any leak, of the heap, an arena or a thread's temporary memory.
	private:            u64,
	// The private memory less the pages that the arenas, the scenes, the fibers' scratch and the game's reservations
	// committed: the heap, every thread's temporary memory, the driver's memory and the stacks. A leak that no other
	// line counts makes it grow.
	uncounted:          u64,
	// The permanent and Level arenas' bytes in use.
	permanent:          u64,
	level:              u64,
	// The most that a frame's arena and the main thread's temporary memory used since the last call.
	frame_max:          u64,
	temp_max:           u64,
	// Each open scene memory's bytes in use.
	scenes:             []Scene_Memory_Use,
	// What the fibers' scratch arenas hold: the most that one holds, and all of them.
	scratch_max:        u64,
	scratch_total:      u64,
	// The game's virtual memory reservations: the addresses that they reserve, and the pages that it committed.
	reserved:           u64,
	reserved_committed: u64,
	// Each user's operations on the heap since the last call, and the bytes that they asked for, or 0 without
	// MEMORY_STATS.
	heap:               [Heap_User]Heap_Counts,
	// The largest call sites of the frame that used the most of its arena, which frame_max reports, or none without
	// MEMORY_STATS.
	frame_sites:        []Frame_Site,
}

// memory_stats is the host's memory now, and the most that frames used since the last call. The scenes and the frame's
// sites come from the allocator. Call it between frames.
memory_stats :: proc(allocator := context.allocator) -> (s: Memory_Stats) {
	s.private = _private_bytes()
	s.permanent = u64(platform.permanent.total_used)
	s.level = u64(platform.level.total_used)
	s.frame_max, s.temp_max = u64(platform.frame_peak), u64(platform.temp_peak)
	platform.frame_peak, platform.temp_peak = 0, 0
	s.frame_sites = frame_sites_take(&platform.frame_sites, allocator)
	scenes_committed: u64
	s.scenes, scenes_committed = scene_memories_stats(&platform.scenes, allocator)
	s.scratch_max, s.scratch_total = jobs.scratch_stats()
	s.heap = heap_take()
	{
		sync.guard(&platform.reservations_mutex)
		for r in platform.reservations {
			s.reserved += u64(len(r))
			s.reserved_committed += _committed_bytes(r)
		}
	}
	counted :=
		arena_committed(&platform.permanent) +
		arena_committed(&platform.level) +
		scenes_committed +
		s.scratch_total +
		s.reserved_committed
	for &arena in platform.frame {
		counted += arena_committed(&arena)
	}
	s.uncounted = s.private - min(counted, s.private)
	return
}

// The pages that a static arena committed. A static arena keeps them when it is freed.
@(private)
arena_committed :: proc(arena: ^virtual.Arena) -> u64 {
	return u64(arena.curr_block.committed) if arena.curr_block != nil else 0
}

// Frame captures copy a frame's final frame target, or an editor viewport's target, to CPU memory (see
// docs/gpu/presentation.md#frame-capture). The host drives them for its screenshots and history ring; the game has no
// part in them. request_frame_capture asks for this frame's with a ticket, poll_frame_capture returns a finished or
// cancelled one with its ticket, and release_frame_capture frees its slot, from any thread. set_capture_source chooses
// the viewport whose target the next requests copy, or with nil the frame target, and capture_source says which.
request_frame_capture :: backend.request_frame_capture
poll_frame_capture :: backend.poll_frame_capture
release_frame_capture :: backend.release_frame_capture
set_capture_source :: backend.set_capture_source
capture_source :: backend.capture_source

// pace_shared_frames turns the reader's back-pressure on or off (see docs/editor/viewport.md#viewport).
pace_shared_frames :: backend.pace_shared_frames

// acknowledge_preview_frame records that the reader has finished with a frame of a generation of a preview target
// (see docs/rendering/materials.md#material-previews).
acknowledge_preview_frame :: backend.acknowledge_preview_frame

// acknowledge_viewport_frame records that the reader has finished with a frame of a generation of a viewport's target
// (see docs/editor/viewport.md#views).
acknowledge_viewport_frame :: backend.acknowledge_viewport_frame

// window_size is the client area size at the start of the frame. It is zero while the window is minimized.
window_size :: proc() -> [2]i32 {
	return platform.window_size
}

time_seconds :: proc() -> f64 {
	return time.duration_seconds(time.tick_since(platform.start))
}

@(private = "file")
file_read_begin :: proc(path: string, offset: i64, size: int) -> File_Read {
	return file_reads_begin(&platform.file_reads, path, offset, size)
}

@(private = "file")
file_read_result :: proc(read: File_Read) -> ([]byte, File_Read_State) {
	return file_reads_result(&platform.file_reads, read)
}

@(private = "file")
file_read_end :: proc(read: File_Read) {
	file_reads_end(&platform.file_reads, read)
}

@(private = "file")
memory_reserve :: proc(size: int) -> rawptr {
	data, err := virtual.reserve(uint(size))
	if err != nil {
		log.errorf("core: cannot reserve %d bytes: %v", size, err)
		return nil
	}
	sync.guard(&platform.reservations_mutex)
	append(&platform.reservations, data)
	return raw_data(data)
}

@(private = "file")
memory_commit :: proc(ptr: rawptr, size: int) -> bool {
	if err := virtual.commit(ptr, uint(size)); err != nil {
		log.errorf("core: cannot commit %d bytes: %v", size, err)
		return false
	}
	return true
}

@(private = "file")
memory_release :: proc(ptr: rawptr, size: int) {
	sync.guard(&platform.reservations_mutex)
	for r, i in platform.reservations {
		if raw_data(r) == ptr {
			assert(len(r) == size, "core: released size differs from the reserved size")
			virtual.release(ptr, uint(size))
			unordered_remove(&platform.reservations, i)
			return
		}
	}
	log.error("core: released memory that was not reserved")
}

@(private = "file")
release_reservations :: proc() -> int {
	sync.guard(&platform.reservations_mutex)
	count := len(platform.reservations)
	for r in platform.reservations {
		virtual.release(raw_data(r), uint(len(r)))
	}
	clear(&platform.reservations)
	return count
}
