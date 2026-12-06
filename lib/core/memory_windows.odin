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

// _committed_bytes is the part of a reserved range whose pages are committed. The game commits its reservations itself,
// so core asks Windows. Each run of pages in one state is one step of the walk.
_committed_bytes :: proc(region: []byte) -> (committed: u64) {
	start := uintptr(raw_data(region))
	end := start + uintptr(len(region))
	for at := start; at < end; {
		info: win.MEMORY_BASIC_INFORMATION
		if win.VirtualQuery(rawptr(at), &info, size_of(info)) == 0 {
			break
		}
		run_end := min(uintptr(info.BaseAddress) + uintptr(info.RegionSize), end)
		if info.State == win.MEM_COMMIT {
			committed += u64(run_end - at)
		}
		at = run_end
	}
	return
}
