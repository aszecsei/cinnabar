#+private
package core

import "base:runtime"
import "core:fmt"
import win "core:sys/windows"

// The handler that _retired_faults_watch added, or nil.
@(private = "file")
fault_handler: rawptr

// _retired_faults_watch adds a handler that says, when an access violation is in retired memory, which memory it was:
// one line on stderr, which the editor shows. The fault goes on to the debugger, or ends the process, as before.
_retired_faults_watch :: proc() {
	fault_handler = win.AddVectoredExceptionHandler(1, report_retired_fault)
}

_retired_faults_unwatch :: proc() {
	if fault_handler != nil {
		win.RemoveVectoredExceptionHandler(fault_handler)
		fault_handler = nil
	}
}

@(private = "file")
report_retired_fault :: proc "system" (info: ^win.EXCEPTION_POINTERS) -> win.LONG {
	record := info.ExceptionRecord
	if record.ExceptionCode != win.EXCEPTION_ACCESS_VIOLATION || record.NumberParameters < 2 {
		return win.EXCEPTION_CONTINUE_SEARCH
	}
	context = runtime.default_context()
	address := uintptr(record.ExceptionInformation[1])
	fault := retired_fault(
		&platform.frame,
		platform.frame_index,
		&platform.retired_levels,
		platform.level_generation,
		address,
	)
	switch f in fault {
	case Retired_Frame:
		fmt.eprintfln(
			"core: the access violation at %p is in the memory of frame %d, %d frames ago. A pointer was kept past its frame (see docs/core/jobs-and-memory.md#retired-memory).",
			rawptr(address),
			f.frame,
			f.age,
		)
	case Retired_Level:
		fmt.eprintfln(
			"core: the access violation at %p is in the Level memory of generation %d, %d unloads ago. A pointer was kept past its level (see docs/core/jobs-and-memory.md#retired-memory).",
			rawptr(address),
			f.generation,
			f.unloads,
		)
	}
	return win.EXCEPTION_CONTINUE_SEARCH
}
