package script

import "core:c"
import "core:reflect"
import "core:time"

import "cinnabar:core"
import "cinnabar:core/luau"
import "cinnabar:engine/ecs"

// begin_phase starts the script phase: it sets Time and Input for this frame. Call it before resuming scripts, and
// end_phase after.
begin_phase :: proc(r: ^Runtime, dt: time.Duration, input: core.Input) {
	r.bindings.ctx = context
	r.frame += 1
	r.input = input
	enter_phase(r, .Variable)
	// A frame that ran no fixed tick keeps its input edges for the next tick (see
	// docs/world/time.md#fixed-and-variable-rate).
	if !r.fixed_ran {
		r.pending_pressed += input.pressed
		r.pending_released += input.released
		for pad, i in input.gamepads {
			r.pending_gamepad_pressed[i] += pad.pressed
			r.pending_gamepad_released[i] += pad.released
			r.pending_direction_pressed[i] += pad.direction_pressed
			r.pending_direction_released[i] += pad.direction_released
		}
		core.input_text_append(&r.pending_text, core.input_text_string(&r.input.text))
	}
	r.fixed_ran = false
	world_time := time.duration_seconds(r.world.clock.time) if r.world != nil else 0
	set_time(r, time.duration_seconds(dt), world_time, false)
	pop_orphaned_contexts(r)
	set_input(r, input)
}

// set_frame_time gives Time.real_delta and Time.scale for the frame: the frame's real duration and the game's time
// scale. Call it before the ticks, which are Time's first reader. The pause is not part of the scale.
set_frame_time :: proc(r: ^Runtime, real_delta: time.Duration, scale: f32) {
	r.frame_time = {time.duration_seconds(real_delta), f64(scale)}
}

// set_time fills the Time table: the step's delta and world time, and whether a fixed step runs.
@(private)
set_time :: proc(r: ^Runtime, delta, world_time: f64, in_fixed: bool) {
	L := r.L
	luau.getref(L, r.time_table)
	luau.setreadonly(L, -1, false)
	set_number(L, "delta", delta)
	set_number(L, "real_time", r.platform.time_seconds())
	set_number(L, "real_delta", r.frame_time.real_delta)
	set_number(L, "scale", r.frame_time.scale)
	set_number(L, "frame", f64(r.frame))
	if r.world != nil {
		clock := &r.world.clock
		set_number(L, "time", world_time)
		set_number(L, "fixed_delta", 1 / f64(clock.tick_rate))
		set_number(L, "alpha", f64(clock.alpha))
	}
	luau.pushboolean(L, b32(in_fixed))
	luau.rawsetfield(L, -2, "in_fixed")
	luau.setreadonly(L, -1, true)
	luau.pop(L, 1)
}

// set_input fills the Input table's values. The bindings read r.input.
@(private)
set_input :: proc(r: ^Runtime, input: core.Input) {
	r.input = input
	settle_contexts(r)
	L := r.L
	luau.getref(L, r.input_table)
	luau.setreadonly(L, -1, false)
	push_vector(L, {input.mouse_position.x, input.mouse_position.y, 0})
	luau.rawsetfield(L, -2, "mouse_position")
	push_vector(L, {input.mouse_delta.x, input.mouse_delta.y, 0})
	luau.rawsetfield(L, -2, "mouse_delta")
	luau.pushboolean(L, b32(input.mouse_locked))
	luau.rawsetfield(L, -2, "mouse_locked")
	set_number(L, "scroll", f64(input.scroll))
	luau.pushodinstring(L, core.input_text_string(&r.input.text))
	luau.rawsetfield(L, -2, "text")
	luau.pushodinstring(L, core.input_text_string(&r.input.composition))
	luau.rawsetfield(L, -2, "composition")
	set_number(L, "composition_cursor", f64(input.composition_cursor))
	luau.setreadonly(L, -1, true)
	luau.pop(L, 1)
}

// end_phase applies the scripts' structural changes, such as entity:destroy, and runs the callbacks for them: phase
// 6 of the frame. The phase ends before the callbacks, so a destroy in them applies at once. Then it runs the
// collector's step for the frame.
end_phase :: proc(r: ^Runtime) {
	leave_phase(r, .Variable)
	drain_log(r)
	settle_contexts(r)
	step(r)
}

// enter_phase starts a script step, whose entity:destroy calls go into a buffer in frame memory. No step may run.
@(private)
enter_phase :: proc(r: ^Runtime, kind: Phase) {
	assert(kind != .None)
	assert(r.phase == .None, "script: a script step began while another runs")
	assert(
		len(r.commands.data) == 0,
		"script: structural changes were recorded outside a script step",
	)
	r.phase = kind
	r.commands = ecs.commands(frame(r))
}

// leave_phase ends the step that enter_phase began and applies its structural changes. It runs no callbacks.
@(private)
leave_phase :: proc(r: ^Runtime, kind: Phase) {
	assert(r.phase == kind, "script: a script step ended that does not run")
	commands := r.commands
	r.commands = {}
	r.phase = .None
	if r.world != nil {
		ecs.apply(r.world, {commands})
	}
}

@(private = "file")
set_number :: proc(L: ^luau.State, key: cstring, value: f64) {
	luau.pushnumber(L, value)
	luau.rawsetfield(L, -2, key)
}

// create_frame_values makes the Time, Input, Key, GamepadButton, GamepadAxis and GamepadDirection tables. Time and Input change every
// frame, so they are in format.script_mutable_globals, and the compiler reads their fields each time. The others never
// change.
@(private)
create_frame_values :: proc(r: ^Runtime) {
	L := r.L
	luau.newtable(L)
	luau.pushvalue(L, -1)
	r.time_table = luau.ref(L, -1)
	r.frame_time = {0, 1}
	luau.pop(L, 1)
	set_path(r, "Time")

	luau.newtable(L)
	luau.pushvalue(L, -1)
	r.input_table = luau.ref(L, -1)
	luau.pop(L, 1)
	set_path(r, "Input")

	push_enum_values(r, core.Key, skip = 1)
	set_path(r, "Key")
	push_enum_values(r, core.Gamepad_Button)
	set_path(r, "GamepadButton")
	push_enum_values(r, core.Gamepad_Axis)
	set_path(r, "GamepadAxis")
	push_enum_values(r, core.Gamepad_Direction)
	set_path(r, "GamepadDirection")
}

// push_enum_values pushes a table of an enum's values by their script names, without the first skip of them.
@(private = "file")
push_enum_values :: proc(r: ^Runtime, Enum: typeid, skip := 0) {
	L := r.L
	luau.newtable(L)
	values := reflect.enum_field_values(Enum)
	for name, i in reflect.enum_field_names(Enum)[skip:] {
		buffer: [32]u8
		luau.pushnumber(L, f64(values[i + skip]))
		luau.rawsetfield(L, -2, cstring_of(r, script_name(name, buffer[:])))
	}
}

@(private)
register_frame :: proc(r: ^Runtime) {
	define(r, "Input.is_down", proc(L: ^luau.State) -> c.int {
		luau.pushboolean(L, b32(check_key(L, 1) in runtime_of(L).input.down))
		return 1
	})
	define(r, "Input.was_pressed", proc(L: ^luau.State) -> c.int {
		luau.pushboolean(L, b32(check_key(L, 1) in runtime_of(L).input.pressed))
		return 1
	})
	define(r, "Input.was_released", proc(L: ^luau.State) -> c.int {
		luau.pushboolean(L, b32(check_key(L, 1) in runtime_of(L).input.released))
		return 1
	})
	define(r, "Input.gamepad_connected", proc(L: ^luau.State) -> c.int {
		luau.pushboolean(L, b32(check_gamepad(L, 1).connected))
		return 1
	})
	define(r, "Input.gamepad_is_down", proc(L: ^luau.State) -> c.int {
		luau.pushboolean(L, b32(check_gamepad_button(L, 2) in check_gamepad(L, 1).down))
		return 1
	})
	define(r, "Input.gamepad_was_pressed", proc(L: ^luau.State) -> c.int {
		luau.pushboolean(L, b32(check_gamepad_button(L, 2) in check_gamepad(L, 1).pressed))
		return 1
	})
	define(r, "Input.gamepad_was_released", proc(L: ^luau.State) -> c.int {
		luau.pushboolean(L, b32(check_gamepad_button(L, 2) in check_gamepad(L, 1).released))
		return 1
	})
	define(r, "Input.gamepad_axis", proc(L: ^luau.State) -> c.int {
		n := luau.L_checkinteger(L, 2)
		if n < 0 || n > c.int(max(core.Gamepad_Axis)) {
			luau.L_argerrorL(L, 2, "a GamepadAxis value expected")
		}
		luau.pushnumber(L, f64(check_gamepad(L, 1).axes[core.Gamepad_Axis(n)]))
		return 1
	})
	define(r, "Input.gamepad_direction_down", proc(L: ^luau.State) -> c.int {
		luau.pushboolean(
			L,
			b32(check_gamepad_direction(L, 2) in check_gamepad(L, 1).direction_down),
		)
		return 1
	})
	define(r, "Input.gamepad_direction_pressed", proc(L: ^luau.State) -> c.int {
		luau.pushboolean(
			L,
			b32(check_gamepad_direction(L, 2) in check_gamepad(L, 1).direction_pressed),
		)
		return 1
	})
	define(r, "Input.gamepad_rumble", proc(L: ^luau.State) -> c.int {
		slot := check_gamepad_slot(L, 1)
		low := luau.L_checknumber(L, 2)
		high := luau.L_checknumber(L, 3)
		seconds := luau.L_checknumber(L, 4)
		platform := runtime_of(L).platform
		if platform.gamepad_rumble != nil {
			platform.gamepad_rumble(slot, f32(low), f32(high), seconds)
		}
		return 0
	})
	define(r, "Input.set_mouse_locked", proc(L: ^luau.State) -> c.int {
		luau.L_checktype(L, 1, .BOOLEAN)
		locked := bool(luau.toboolean(L, 1))
		platform := runtime_of(L).platform
		if platform.set_mouse_locked != nil {
			platform.set_mouse_locked(locked)
		}
		return 0
	})
	register_input_actions(r)
}

@(private = "file")
check_gamepad_direction :: proc(L: ^luau.State, idx: c.int) -> core.Gamepad_Direction {
	n := luau.L_checkinteger(L, idx)
	if n < 0 || n > c.int(max(core.Gamepad_Direction)) {
		luau.L_argerrorL(L, idx, "a GamepadDirection value expected")
	}
	return core.Gamepad_Direction(n)
}

// check_gamepad is the pad in a slot, which scripts count from 1.
@(private = "file")
check_gamepad :: proc(L: ^luau.State, idx: c.int) -> ^core.Gamepad {
	return &runtime_of(L).input.gamepads[check_gamepad_slot(L, idx)]
}

// check_gamepad_slot is the 0-based slot of the pad that the argument names.
@(private = "file")
check_gamepad_slot :: proc(L: ^luau.State, idx: c.int) -> int {
	n := luau.L_checkinteger(L, idx)
	if n < 1 || n > core.MAX_GAMEPADS {
		luau.L_argerrorL(L, idx, "a gamepad slot from 1 to 4 expected")
	}
	return int(n - 1)
}

@(private = "file")
check_gamepad_button :: proc(L: ^luau.State, idx: c.int) -> core.Gamepad_Button {
	n := luau.L_checkinteger(L, idx)
	if n < 0 ||
	   n > c.int(max(core.Gamepad_Button)) ||
	   core.Gamepad_Button(n) not_in core.GAMEPAD_BUTTONS {
		luau.L_argerrorL(L, idx, "a GamepadButton value expected")
	}
	return core.Gamepad_Button(n)
}

@(private = "file")
check_key :: proc(L: ^luau.State, idx: c.int) -> core.Key {
	n := luau.L_checkinteger(L, idx)
	if n <= 0 || n > c.int(max(core.Key)) {
		luau.L_argerrorL(L, idx, "a Key value expected")
	}
	return core.Key(n)
}
