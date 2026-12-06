package physics_host

import "base:runtime"
import "core:log"
import "core:testing"

import physics "cinnabar:core/physics"

// A backend's line reaches the host's logger at its level, as the backend wrote it, with no temporary allocator: a
// backend logs from its own threads and from jobs (see host_context). A line with a level out of range is dropped.
@(test)
a_backend_line_reaches_the_logger :: proc(t: ^testing.T) {
	Heard :: struct {
		levels: [8]log.Level,
		texts:  [8]string,
		count:  int,
		temp:   bool,
	}
	hear :: proc(
		data: rawptr,
		level: log.Level,
		text: string,
		options: log.Options,
		location := #caller_location,
	) {
		h := (^Heard)(data)
		h.levels[h.count], h.texts[h.count] = level, text
		h.count += 1
		if context.temp_allocator.procedure != nil {
			h.temp = true
		}
	}
	heard: Heard
	host: physics.Host
	{
		context.logger = {
			procedure    = hear,
			data         = &heard,
			lowest_level = .Debug,
		}
		host = table(runtime.heap_allocator())
	}
	for level in physics.Log_Level {
		host.log(level, "a line")
	}
	host.log(physics.Log_Level(7), "a level out of range")
	testing.expect_value(t, heard.count, 4)
	testing.expect_value(
		t,
		heard.levels,
		[8]log.Level{0 = .Debug, 1 = .Info, 2 = .Warning, 3 = .Error},
	)
	testing.expect_value(t, heard.texts[3], "a line")
	testing.expect(t, !heard.temp)
}
