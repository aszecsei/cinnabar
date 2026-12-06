// Package physics_host is the host's side of the physics boundary: the Host table that a backend calls, built from the
// host's heap, job system and log. It is host code, like the backend. See docs/physics/design.md#the-boundary.
package physics_host

import "base:runtime"
import "core:log"
import "core:mem"

import "cinnabar:core/jobs"
import physics "cinnabar:core/physics"

// The host is one per process, so its state is too. The game never imports this package.
@(private)
state: struct {
	ctx:       runtime.Context,
	// The backend's memory, from the host's heap.
	allocator: runtime.Allocator,
	run_job:   proc "c" (data: rawptr),
}

// table returns the procedures to give a backend's loader. They run with the calling context's logger, and the
// backend's memory comes from the allocator, which is host code and outlives the backend, as the heap does. bind must
// follow with the loaded table before the backend runs a job.
table :: proc(allocator: runtime.Allocator) -> physics.Host {
	state.ctx = context
	state.allocator = allocator
	return {
		allocate = allocate,
		reallocate = reallocate,
		free = free,
		jobs_run = jobs_run,
		jobs_wait = jobs_wait,
		worker_count = worker_count,
		log = log_message,
	}
}

// host_context is the host's context for the backend's calls. They come from the backend's threads and the job system's
// fibers too, so the temporary allocator is none: the one that table's caller had is its thread's own.
@(private)
host_context :: proc "contextless" () -> runtime.Context {
	ctx := state.ctx
	ctx.temp_allocator = {}
	return ctx
}

// bind tells the host which procedure runs the backend's jobs.
bind :: proc(api: ^physics.Physics_API) {
	state.run_job = api.run_job if api != nil else nil
}

@(private)
allocate :: proc "c" (size, align: uint) -> rawptr {
	context = host_context()
	data, _ := mem.alloc_bytes_non_zeroed(int(size), int(align), state.allocator)
	return raw_data(data)
}

@(private)
reallocate :: proc "c" (ptr: rawptr, old_size, new_size, align: uint) -> rawptr {
	context = host_context()
	data, _ := mem.resize_bytes_non_zeroed(
		([^]byte)(ptr)[:old_size],
		int(new_size),
		int(align),
		state.allocator,
	)
	return raw_data(data)
}

@(private)
free :: proc "c" (ptr: rawptr) {
	context = host_context()
	mem.free(ptr, state.allocator)
}

@(private)
run_backend_job :: proc(data: rawptr) {
	state.run_job(data)
}

// jobs.run copies the jobs, so they go in batches from the stack: the backend calls this from many jobs at once, and
// no allocator here is safe for that.
@(private)
jobs_run :: proc "c" (data: [^]rawptr, count: u32, counter: ^jobs.Counter) {
	context = host_context()
	BATCH :: 64
	batch: [BATCH]jobs.Job
	for start := 0; start < int(count); start += BATCH {
		n := min(BATCH, int(count) - start)
		for i in 0 ..< n {
			batch[i] = {run_backend_job, data[start + i]}
		}
		jobs.run(batch[:n], counter)
	}
}

@(private)
jobs_wait :: proc "c" (counter: ^jobs.Counter) {
	context = host_context()
	jobs.wait(counter)
}

@(private)
worker_count :: proc "c" () -> u32 {
	context = host_context()
	return u32(jobs.worker_count())
}

// The backend's log levels as log's.
@(private = "file", rodata)
LEVELS := [physics.Log_Level]log.Level {
	.Debug   = .Debug,
	.Info    = .Info,
	.Warning = .Warning,
	.Error   = .Error,
}

// log_message gives the line to the logger as it is. log.log would copy it into the temporary allocator, which this
// thread does not have (see host_context).
@(private)
log_message :: proc "c" (level: physics.Log_Level, message: cstring) {
	context = host_context()
	// A line with a level out of range is dropped.
	if level < .Debug || level > .Error {
		return
	}
	logger := context.logger
	if logger.procedure != nil && LEVELS[level] >= logger.lowest_level {
		logger.procedure(logger.data, LEVELS[level], string(message), logger.options)
	}
}
