#+private
package core

import win "core:sys/windows"

// _private_bytes is the process's private memory: what it committed that no other process shares, the heap and every
// arena's committed pages included. It is 0 when Windows cannot say.
_private_bytes :: proc() -> u64 {
	counters := win.PROCESS_MEMORY_COUNTERS_EX {
		cb = size_of(win.PROCESS_MEMORY_COUNTERS_EX),
	}
	if !win.GetProcessMemoryInfo(win.GetCurrentProcess(), &counters.counter, counters.cb) {
		return 0
	}
	return u64(counters.PrivateUsage)
}
