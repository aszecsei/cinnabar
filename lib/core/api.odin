package core

import "base:runtime"
import "core:time"

import audio "cinnabar:core/audio"
import "cinnabar:core/gpu"
import "cinnabar:core/jobs"
import "cinnabar:core/layout"
import "cinnabar:core/luau"
import physics "cinnabar:core/physics"
import "cinnabar:core/profile"
import script_host "cinnabar:core/script"

// Platform_API is everything core provides to the game side (host -> game).
// It is the complete porting surface.
Platform_API :: struct {
	// Allocators are built by the host, so their procedures stay valid across reloads.
	permanent_allocator:             runtime.Allocator,
	frame_allocator:                 runtime.Allocator,
	// The Level arena: memory that lives as long as the loaded level, such as the world's scene (see
	// docs/core/jobs-and-memory.md#level-memory). level_unload frees all of it at once and destroys the GPU resources in
	// the Level scope; call it between frames, when no job holds level memory. level_generation counts the unloads, so a
	// holder of level data keeps the generation that it allocated in, and its data is gone once the generation changes.
	// A soft restart unloads the level.
	level_allocator:                 runtime.Allocator,
	level_unload:                    proc(),
	level_generation:                proc() -> u64,
	// The memory of each loaded scene, beside the level's (see docs/core/jobs-and-memory.md#scene-memory).
	// scene_memory_open gives a scene its own arena and GPU scope, or false when MAX_SCENE_MEMORY scenes have one.
	// scene_memory_close frees the arena and destroys the GPU resources in the scope, and the handle is then not alive,
	// so a holder of scene data keeps the handle and drops its pointers once scene_memory_alive is false.
	// scene_memory_allocator is the nil allocator for a handle that is not alive. level_unload closes every scene's
	// memory. Open and close them between frames, when no job holds the scene's memory.
	scene_memory_open:               proc() -> (Scene_Memory, bool),
	scene_memory_close:              proc(m: Scene_Memory),
	scene_memory_alive:              proc(m: Scene_Memory) -> bool,
	scene_memory_allocator:          proc(m: Scene_Memory) -> runtime.Allocator,
	scene_memory_scope:              proc(m: Scene_Memory) -> gpu.Scope,
	// A general-purpose allocator for loaded assets, which can free. Its memory is the host's.
	asset_allocator:                 runtime.Allocator,
	// A general-purpose allocator for other game-side state that grows and shrinks, such as the editor's view of the
	// world. Its memory is the host's.
	heap_allocator:                  runtime.Allocator,

	// Where the game's files are, as absolute paths in the host's memory: the loose cache of cooked blobs, and the
	// project's settings file (see docs/overview/building-and-running.md#build-layout). The host fills them from its
	// command line, else from the executable's directory: <exe>/content and <exe>/project.settings.
	content_dir:                     string,
	project_path:                    string,
	// The user's settings file, whose values replace the project's on one machine, as an absolute path in the host's
	// memory. The game reads it and writes the player's choices to it. The development host's is beside project_path,
	// project.user.settings; a release's is in save_dir, so the install folder can stay read-only.
	user_settings_path:              string,
	// The folder for the player's data, such as records and options, as an absolute path in the host's memory. It
	// exists when the game starts. The development host's is build/save in the project's folder; a release's is
	// %LOCALAPPDATA%\<game.name> (see docs/overview/building-and-running.md#build-layout).
	save_dir:                        string,

	// Virtual memory for game-side stores that must not move, such as world storage. Reserved memory is usable only
	// after it is committed, and committed memory starts zeroed. Committing a range again is allowed. core releases
	// every reservation that the game still holds at a soft restart.
	memory_reserve:                  proc(size: int) -> rawptr,
	memory_commit:                   proc(ptr: rawptr, size: int) -> bool,
	memory_release:                  proc(ptr: rawptr, size: int),
	time_seconds:                    proc() -> f64,
	// The keyboard, the mouse, the gamepads and the typed text at the start of the frame. In shared mode the window is
	// hidden, so the input is empty until the editor link sends input.
	input:                           proc() -> Input,
	// gamepad_rumble runs a pad's motors for a time (see docs/core/input.md#gamepads). slot counts from 0, low is the
	// low-frequency (left) motor and high the high-frequency (right) one, each from 0 to 1, and seconds is cut to
	// MAX_RUMBLE_SECONDS. A new call replaces the slot's rumble, and a call of 0 seconds ends it. The host owns the
	// motors and stops them when the window loses the focus, when the pad goes, at a soft restart and at shutdown.
	gamepad_rumble:                  proc(slot: int, low, high: f32, seconds: f64),
	// set_mouse_locked asks the host to hold the mouse for the game, or to stop: the cursor hides and stays, and
	// Input.mouse_delta is the mouse's raw motion (see docs/core/input.md#mouse-lock). It takes effect from a later
	// frame, when Input.mouse_locked says so. The host owns the lock and ends it when the window loses the focus, and in
	// the editor's Game view on Esc, Pause and Stop too; the game asks again, as on a click. A request while the window
	// is in the background does nothing.
	set_mouse_locked:                proc(locked: bool),
	// File I/O for the asset runtime. The game's own files are at content_dir and project_path, which are absolute; a
	// relative path is relative to the working directory. file_read reads a whole file into
	// memory from allocator, at the given alignment. file_modified is the file's modification time in nanoseconds,
	// or 0 if it does not exist. file_write replaces a whole file, such as the user's settings, so a reader never sees
	// half of it. file_read_range reads part of a file into a buffer, and returns how many bytes it read.
	file_read:                       proc(
		path: string,
		align: int,
		allocator: runtime.Allocator,
	) -> (
		[]byte,
		bool,
	),
	file_read_range:                 proc(path: string, offset: i64, buffer: []byte) -> int,
	file_modified:                   proc(path: string) -> i64,
	// file_size is a file's size in bytes. ok is false if the file does not exist.
	file_size:                       proc(path: string) -> (size: i64, ok: bool),
	file_write:                      proc(path: string, data: []byte) -> bool,
	// Reads of file ranges that go on across frames, on the host's threads (see docs/core/platform.md#file-reads).
	// file_read_begin starts one, and returns its ticket, or 0 if it cannot start. file_read_result is the read's bytes
	// once it is Done, in the host's memory, valid until file_read_end, which frees the read and cancels one that is
	// still Pending. A read of more bytes than the file has fails. core ends every read that the game still holds at a
	// soft restart.
	file_read_begin:                 proc(path: string, offset: i64, size: int) -> File_Read,
	file_read_result:                proc(read: File_Read) -> ([]byte, File_Read_State),
	file_read_end:                   proc(read: File_Read),
	// The client area size at the start of the frame. The frame target has this size. It is zero while minimized.
	window_size:                     proc() -> [2]i32,
	set_window_title:                proc(title: string),
	// How the window is shown (see docs/gpu/presentation.md#window-modes). display_resolutions is the distinct sizes of the
	// window's monitor's display modes, largest first, in allocator. display_state is the window's mode and sizes, and
	// whether the display is in HDR now. set_window_mode shows the window in a mode: Windowed with a client size,
	// Borderless over the monitor, which keeps size for Windowed, and Fullscreen with a display mode, which must be one
	// of display_resolutions. The frame target follows from the next frame. It returns false, and changes nothing, when
	// the change did not succeed, and in shared mode, which ignores it.
	display_resolutions:             proc(allocator: runtime.Allocator) -> [][2]i32,
	display_state:                   proc() -> Display_State,
	set_window_mode:                 proc(mode: Window_Mode, size: [2]i32) -> bool,
	// The most frames a second from the next frame on, which display_state gives back, or 0 for no limit, which is the
	// start (see docs/gpu/presentation.md#pacing). Frames start on the display's vblanks, so a limit that a whole number
	// of vblanks gives, such as 60 or 120 on a 240 Hz display, holds each frame for the same number of them.
	set_frame_rate_limit:            proc(fps: i32),

	// Frame jobs run on fibers and must finish before the frame ends. Wait from a job or from the game's frame code.
	// Call these, not the jobs package: the DLL's copy of the scheduler is not running.
	jobs_run:                        proc(job_list: []jobs.Job, counter: ^jobs.Counter),
	jobs_wait:                       proc(counter: ^jobs.Counter),
	// A fiber-aware lock: a fiber that waits for it suspends and frees its thread, so the holder may wait on
	// counters while it holds the lock. Use it only from jobs and the frame code.
	jobs_lock:                       proc(mutex: ^jobs.Mutex),
	jobs_unlock:                     proc(mutex: ^jobs.Mutex),
	// The number of threads that run jobs, including the main thread.
	jobs_worker_count:               proc() -> int,

	// The profiler's zones (see docs/core/profiling.md#zones). Zone through the profile package's front-end, which
	// compiles to nothing with -define:PROFILE=false: profile.scope(&platform.profile, name).
	profile:                         profile.Procs,

	// The audio device (see docs/core/audio.md#audio). audio_write queues 48 kHz stereo frames and returns how many fit,
	// from one thread at a time. It opens the device on its first frames. The device takes one writer: once the audio
	// backend's mixer writes, the game's writes are refused and return 0, and the other way round. audio_status is safe from any thread.
	// audio_test_tone is whether CINNABAR_TEST_TONE asks the game to play the test tone.
	audio_write:                     proc(frames: []Audio_Frame) -> int,
	audio_status:                    proc() -> Audio_Status,
	audio_test_tone:                 bool,
	gpu_features:                    proc() -> gpu.Features,
	// The device that the backend chose (see docs/gpu/interface.md#adapter).
	gpu_adapter:                     proc() -> gpu.Adapter,
	// gpu_video_memory is the adapter's local video memory in use and the budget that the OS gives this process, in bytes. It is 0, 0
	// when the backend does not know. It resets nothing, and the main thread can call it at any time.
	gpu_video_memory:                proc() -> (used, budget: u64),
	// The frame target is in the render target layout when the frame starts, and the game must leave it there.
	// Its contents are undefined at the start of each frame.
	gpu_frame_target:                proc() -> gpu.Texture,
	// The frame's output: how the frame target's colors reach the display, the frame target's format, which follows
	// from it, and the display (see docs/gpu/presentation.md#presentation). gpu_request_output asks for an output mode from the
	// next frame on; Auto, the default, is HDR10 while the display is in HDR mode. Shared mode is always Sdr.
	gpu_output:                      proc() -> gpu.Output,
	gpu_request_output:              proc(request: gpu.Output_Request),
	// The editor's previews render into shared targets of their own beside the frame target (see
	// docs/rendering/materials.md#material-previews). gpu_preview_target gives target id's texture for this frame at a size, at
	// most gpu.MAX_PREVIEW_SIZE on a side, in the render target layout, which the game must leave it in; the frame's end
	// gives it to the reader. It gives false outside shared mode, and while the reader may still read the texture that
	// the frame would draw into. id is below gpu.MAX_PREVIEW_TARGETS. gpu_release_preview_target releases a target's
	// shared objects.
	gpu_preview_target:              proc(id: int, size: [2]u32) -> (gpu.Preview_Target, bool),
	gpu_release_preview_target:      proc(id: int),
	// The editor's viewports have shared targets of the same kind (see docs/editor/viewport.md#views):
	// gpu_viewport_target gives viewport id's texture for this frame, at most gpu.MAX_VIEWPORT_SIZE on a side, as
	// gpu_preview_target gives a preview's, but every frame: a frame that the editor may still be reading goes to the
	// target's scratch texture, which nothing reads. gpu_release_viewport_target releases its shared objects. id is
	// below gpu.MAX_VIEWPORT_TARGETS.
	gpu_viewport_target:             proc(id: int, size: [2]u32) -> (gpu.Preview_Target, bool),
	gpu_release_viewport_target:     proc(id: int),
	// gpu_capture_texture asks for a copy of a texture at this frame's end, which the host gets with the ticket, as the
	// content browser's thumbnails do. The texture must end the frame in the render target layout. It is false when the
	// backend has no room this frame, so ask again next frame.
	gpu_capture_texture:             proc(texture: gpu.Texture, ticket: u32) -> bool,
	// gpu_submit runs the command buffers on a queue, in order after the queue's earlier submissions in the frame.
	// They start after the earlier submissions of the wait_for queues finish. It returns false if the backend
	// rejected the command buffers. See docs/gpu/queues-streaming-readback.md#queues.
	gpu_submit:                      proc(
		buffers: []gpu.Command_Buffer,
		queue := gpu.Queue.Graphics,
		wait_for := gpu.Queues{},
	) -> bool,
	// gpu_upload allocates memory in the frame's upload ring. It returns false when the ring is full.
	gpu_upload:                      proc(size, align: int) -> (gpu.Upload, bool),
	// Streaming copies data into a resource on the copy queue, beside the frame's work. The data is copied before the
	// call returns. Use the resource once gpu_transfer_done is true. A texture needs the Streamed usage, is streamed
	// once, and takes its whole mip chain. A failed stream logs an error and returns the zero Transfer.
	gpu_stream_buffer:               proc(
		buffer: gpu.Buffer,
		offset: u32,
		data: []byte,
	) -> gpu.Transfer,
	gpu_stream_texture:              proc(texture: gpu.Texture, data: []byte) -> gpu.Transfer,
	gpu_transfer_done:               proc(transfer: gpu.Transfer) -> bool,
	// gpu_read_buffer returns a Readback buffer's memory, or false while the GPU has not finished a frame that copies
	// into it. The memory is the backend's: read it during the frame, and keep no pointer into it. See
	// docs/gpu/queues-streaming-readback.md#readback.
	gpu_read_buffer:                 proc(buffer: gpu.Buffer) -> ([]byte, bool),

	// Creation returns the nil handle on failure. data may be nil. The backend copies the description and the data.
	gpu_create_buffer:               proc(desc: gpu.Buffer_Desc, data: []byte) -> gpu.Buffer,
	gpu_create_texture:              proc(desc: gpu.Texture_Desc, data: []byte) -> gpu.Texture,
	gpu_create_texture_view:         proc(desc: gpu.Texture_View_Desc) -> gpu.Texture,
	gpu_create_sampler:              proc(desc: gpu.Sampler_Desc) -> gpu.Sampler,
	gpu_create_graphics_pipeline:    proc(desc: gpu.Graphics_Pipeline_Desc) -> gpu.Pipeline,
	gpu_create_compute_pipeline:     proc(desc: gpu.Compute_Pipeline_Desc) -> gpu.Pipeline,
	// An update compiles a new version and keeps the current one in use until the new one is ready. It keeps the
	// handle and the scope. It returns false, and changes nothing, if the new version changes the attachment
	// formats or the topology: create a new pipeline for those.
	gpu_update_graphics_pipeline:    proc(
		pipeline: gpu.Pipeline,
		desc: gpu.Graphics_Pipeline_Desc,
	) -> bool,
	gpu_update_compute_pipeline:     proc(
		pipeline: gpu.Pipeline,
		desc: gpu.Compute_Pipeline_Desc,
	) -> bool,
	// Where a pipeline's latest version is: Compiling, Ready, so draws with it draw, or Failed, which a caller need not
	// wait for (see gpu.Pipeline_Status).
	gpu_pipeline_status:             proc(pipeline: gpu.Pipeline) -> gpu.Pipeline_Status,
	// Ray tracing pipelines need Ray_Tracing_Pipeline.
	gpu_create_ray_tracing_pipeline: proc(desc: gpu.Ray_Tracing_Pipeline_Desc) -> gpu.Pipeline,
	gpu_update_ray_tracing_pipeline: proc(
		pipeline: gpu.Pipeline,
		desc: gpu.Ray_Tracing_Pipeline_Desc,
	) -> bool,
	// Acceleration structures need Ray_Query or Ray_Tracing_Pipeline. The reference goes in Accel_Instance records.
	gpu_create_accel:                proc(desc: gpu.Accel_Struct_Desc) -> gpu.Accel_Struct,
	gpu_accel_reference:             proc(accel: gpu.Accel_Struct) -> u64,
	// The vendors' upscalers that the device runs, whose libraries the backend found (see docs/gpu/upscalers.md#upscalers).
	// Creation compiles the upscaler's pipelines before it returns, which can take a moment.
	gpu_upscalers:                   proc() -> gpu.Upscaler_Kinds,
	gpu_create_upscaler:             proc(desc: gpu.Upscaler_Desc) -> gpu.Upscaler,
	// The vendors' denoisers that the device runs, whose libraries the backend found (see docs/gpu/denoisers.md#denoisers).
	// Creation compiles the denoiser's pipelines before it returns, which can take a moment.
	gpu_denoisers:                   proc() -> gpu.Denoiser_Kinds,
	gpu_create_denoiser:             proc(desc: gpu.Denoiser_Desc) -> gpu.Denoiser,
	// Destruction invalidates the handle at once and releases the resource when the GPU no longer uses it.
	gpu_destroy_buffer:              proc(buffer: gpu.Buffer),
	gpu_destroy_texture:             proc(texture: gpu.Texture),
	gpu_destroy_sampler:             proc(sampler: gpu.Sampler),
	gpu_destroy_pipeline:            proc(pipeline: gpu.Pipeline),
	gpu_destroy_accel:               proc(accel: gpu.Accel_Struct),
	gpu_destroy_upscaler:            proc(upscaler: gpu.Upscaler),
	gpu_destroy_denoiser:            proc(denoiser: gpu.Denoiser),
	// Destroys every resource in the scope and returns how many there were. See gpu.Scope.
	gpu_destroy_scope:               proc(scope: gpu.Scope) -> int,

	// The script VM lives in host memory, and every function pointer that it stores is host code (see
	// docs/scripting/embedding.md#host-trampolines). bindings must stay at the same address until script_close, and on_reload
	// must register every binding again. The VM opens with the built-in libraries. A soft restart closes the VMs
	// that the game left open.
	script_open:                     proc(bindings: ^script_host.Bindings) -> ^luau.State,
	script_close:                    proc(L: ^luau.State),
	// Pushes a closure that calls the binding with this name. It stays valid across code reloads.
	script_push_binding:             proc(L: ^luau.State, name: string),
	// Interns a method or field name and returns its atom, or -1 if the interner is full. Atoms never change meaning.
	script_atom:                     proc(name: string) -> i16,
	// Makes the VM call Bindings.direct for a userdata tag (see docs/scripting/embedding.md#direct-field-access). It returns
	// false when the host was built without LUAU_DIRECT_ACCESS.
	script_direct_access:            proc(L: ^luau.State, tag: i32) -> bool,

	// The physics backend that the build chose, or the null backend (see docs/physics/design.md#the-boundary). Its
	// procedures are host code. world_destroy_all and shutdown are the host's; a soft restart destroys the worlds that
	// the game left.
	physics:                         physics.Physics_API,

	// The audio backend that the project chose, or the null backend (see docs/audio/backends.md#the-contract). Its
	// procedures are host code, and its voices keep playing through a code reload. reset and shutdown are the host's; a
	// soft restart stops what the game left playing.
	audio:                           audio.Audio_API,

	// The host's writer of a render out's files (see docs/editor/cutscene-editor.md#render-out). Its procedures are
	// nil in a host that cannot write them.
	render_out:                      Render_Out_Procs,
}

// The format of a render out's frames: 8-bit sRGB PNG, or half-float linear EXR.
Render_Out_Format :: enum u8 {
	Png,
	Exr,
}

// Render_Out_Desc is what a render out writes: its frames to folder, each named by pattern, in which {name} is name
// and {frame} the frame's number, from first_frame, six digits wide; each frame size pixels; and with audio, its
// sound to <folder>/<name>.wav. run names the render out in the calls that follow.
Render_Out_Desc :: struct {
	run:         u64,
	folder:      string,
	name:        string,
	pattern:     string,
	format:      Render_Out_Format,
	size:        [2]u32,
	first_frame: i32,
	audio:       bool,
}

// Render_Out_Answer is what the host did with a frame or with sound: took it, has no room for it yet, so ask again
// next frame, or has no render out of that run open.
Render_Out_Answer :: enum u8 {
	Not_Open,
	No_Room,
	Accepted,
}

// Render_Out_Status is where a run's files are: nil for a run that the host does not have, Writing with the frames
// that it took and those that it wrote, or Closed once it has written every one, or could not.
Render_Out_Status :: union {
	Render_Out_Writing,
	Render_Out_Closed,
}

Render_Out_Writing :: struct {
	accepted: i32,
	written:  i32,
}

// reason is in the host's memory, valid until the next call.
Render_Out_Closed :: struct {
	ok:     bool,
	reason: string,
}

// Render_Out_Procs is the host's writer of render outs, one at a time:
// - open starts writing a run's files, or gives the reason why it cannot.
// - room is whether a frame given this frame would be taken.
// - audio mixes frames frames of the game's sound, 48000 a second, into the run's sound file.
// - frame writes texture, the run's frame with that number, from its copy at this frame's end. texture must end the
//   frame in the render target layout.
// - close stops taking frames, writes those that it took, and keeps or deletes the sound file.
// - status says where the run's files are.
Render_Out_Procs :: struct {
	open:   proc(desc: Render_Out_Desc) -> (ok: bool, reason: string),
	room:   proc(run: u64) -> Render_Out_Answer,
	audio:  proc(run: u64, frames: int) -> Render_Out_Answer,
	frame:  proc(run: u64, frame: i32, texture: gpu.Texture) -> Render_Out_Answer,
	close:  proc(run: u64, keep: bool),
	status: proc(run: u64) -> Render_Out_Status,
}

// Game_API is what the game side provides to the host (game -> host).
// `state` always points at the game's root Game_State, which the host owns.
Game_API :: struct {
	init:          proc(state: rawptr, platform: ^Platform_API),
	// dt is fixed-point (integer nanoseconds), so accumulated world time does not drift.
	update:        proc(state: rawptr, dt: time.Duration) -> (keep_running: bool),
	shutdown:      proc(state: rawptr),
	on_reload:     proc(state: rawptr, platform: ^Platform_API),
	state_size:    proc() -> int,
	layout_hash:   proc() -> u64,
	// pointer_audit returns every value in the state that points into image, the old DLL's, by its field path. The
	// host calls it after on_reload in debug builds (see docs/overview/hot-reload.md#rules). nil for a game without one.
	pointer_audit: proc(
		state: rawptr,
		image: layout.Range,
		allocator: runtime.Allocator,
	) -> []layout.Finding,
	// The host refuses a DLL whose abi_hash differs from its own: a different GPU command format (see
	// docs/gpu/command-buffers.md#command-buffers), physics format (see docs/physics/design.md#the-boundary), audio format
	// (see docs/audio/backends.md#the-contract) or Platform_API.
	abi_hash:      proc() -> u64,
	// script_types returns the Luau definition file of the game's scripts, for host.exe --emit-script-types. It
	// must not need init: it makes its own script runtime. See docs/scripting/tooling-and-hot-reload.md#types-and-tooling.
	script_types:  proc(platform: ^Platform_API) -> string,
	// The game's side of the editor link (see docs/editor/link.md#editor-link). The host calls it between frames with
	// the editor's messages for the game, and the game appends its own messages, framed, to out. connection changes
	// for each editor, and is 0 while none is linked. A game without editor support leaves it nil.
	editor_poll:   proc(
		state: rawptr,
		connection: u64,
		incoming: []Editor_Message,
		out: ^[dynamic]byte,
	),
}

// File_Read is the ticket of a read that file_read_begin started. 0 is no read.
File_Read :: distinct u64

// Scene_Memory names one scene's memory and GPU scope (see Platform_API.scene_memory_open). The zero value names
// nothing, and a handle of memory that closed stays dead when its slot opens again.
Scene_Memory :: struct {
	slot:       u16,
	generation: u16,
}

// File_Read_State is where a read is. The zero value is a failure, so a ticket that names no read never reads as done.
File_Read_State :: enum u8 {
	Failed,
	Pending,
	Done,
}

// Editor_Message is a message of the editor link that the host does not handle, still encoded. The payload is valid
// during the call.
Editor_Message :: struct {
	kind:    u16,
	request: u32,
	payload: []byte,
}

// abi_hash identifies what both sides of the DLL boundary must agree on: the GPU command format, the physics and audio
// formats, Platform_API's layout and Input's. Input crosses the boundary by value in a procedure type, which
// layout.hash does not follow into.
abi_hash :: proc() -> u64 {
	return(
		gpu.format_hash() ~
		physics.format_hash() ~
		audio.format_hash() ~
		layout.hash(Platform_API) ~
		layout.hash(Input) \
	)
}

// The game DLL exports a `proc() -> Game_API` under this name.
GAME_API_SYMBOL :: "cinnabar_game_api"

GAME_STATE_ALIGN :: 64
