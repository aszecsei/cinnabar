package core

import "base:runtime"
import "core:mem/virtual"
import "core:strings"
import "core:sync"

// Frame memory by call site, for the editor's resource monitor (see docs/core/jobs-and-memory.md#measuring-memory).
// Frame memory is never freed piece by piece, so a table of bytes and counts for each call site, cleared with its
// arena, says where a frame's memory went. Without MEMORY_STATS, the frame allocator is the plain arena's.

// Each table has this many rows, a power of two. A frame's sites beyond its room add to the table's overflow.
SITE_ROWS :: 4096
// The rows that a site tries before it adds to the overflow.
SITE_PROBES :: 64
// The sites that memory_stats gives, the largest first.
FRAME_SITES_SENT :: 10

// Frame_Site is a call site's part of a frame's memory: its allocations and the bytes that they took. The overflow of
// sites that found no row has no file.
Frame_Site :: struct {
	file:      string,
	procedure: string,
	line:      i32,
	count:     u64,
	bytes:     u64,
}

// Site_Row is one call site's allocations. The thread that claims a row by its key copies the site's names into the
// table, then sets ready. Every thread adds to count and bytes with atomics.
@(private)
Site_Row :: struct {
	key:       u64,
	ready:     bool,
	file:      string,
	procedure: string,
	line:      i32,
	count:     u64,
	bytes:     u64,
}

// Site_Table adds up a frame arena's allocations by call site. A row's names are copies in the table's own memory, not
// the caller's strings, which can be in the game DLL's image, so a reload does not change them.
@(private)
Site_Table :: struct {
	rows:     []Site_Row,
	// The rows that sites claimed, in order, so a clear and a read visit only them.
	claimed:  []u16,
	used:     int,
	overflow: Site_Row,
	text:     virtual.Arena,
}

// Frame_Memory is a frame arena and the table that counts it. The frame allocator's data is the slot, so an allocator
// always counts in its own arena's table, whichever table that is now.
@(private)
Frame_Memory :: struct {
	arena: ^virtual.Arena,
	table: ^Site_Table,
}

when MEMORY_STATS {
	// Frame_Sites is a slot and a table for each frame arena, and one more table, peak, which holds the sites of the
	// frame that used the most since memory_stats last read them.
	@(private)
	Frame_Sites :: struct {
		slots:  [FRAME_ARENAS]Frame_Memory,
		tables: [FRAME_ARENAS + 1]Site_Table,
		peak:   ^Site_Table,
	}
} else {
	@(private)
	Frame_Sites :: struct {}
}

@(private)
frame_sites_init :: proc(fs: ^Frame_Sites, arenas: ^[FRAME_ARENAS]virtual.Arena) {
	when MEMORY_STATS {
		for &t in fs.tables {
			site_table_init(&t)
		}
		for &slot, i in fs.slots {
			slot = {&arenas[i], &fs.tables[i]}
		}
		fs.peak = &fs.tables[FRAME_ARENAS]
	}
}

@(private)
frame_sites_destroy :: proc(fs: ^Frame_Sites) {
	when MEMORY_STATS {
		for &t in fs.tables {
			site_table_destroy(&t)
		}
		fs^ = {}
	}
}

// frame_sites_allocator is the frame arena's allocator, which counts by call site with MEMORY_STATS.
@(private)
frame_sites_allocator :: proc(
	fs: ^Frame_Sites,
	arenas: ^[FRAME_ARENAS]virtual.Arena,
	index: int,
) -> runtime.Allocator {
	when MEMORY_STATS {
		return {frame_allocator_proc, &fs.slots[index]}
	} else {
		return virtual.arena_allocator(&arenas[index])
	}
}

// frame_sites_reset is for the arena that begin_frame frees. When its frame used the most since the last read, its
// table becomes the peak, and the old peak's table, cleared, counts the arena from now on. Otherwise its table is
// cleared.
@(private)
frame_sites_reset :: proc(fs: ^Frame_Sites, index: int, peak: bool) {
	when MEMORY_STATS {
		slot := &fs.slots[index]
		if peak {
			slot.table, fs.peak = fs.peak, slot.table
		}
		site_table_clear(slot.table)
	}
}

// frame_sites_take is the largest sites of the frame that used the most since the last call, with their names from the
// allocator. It clears them, as memory_stats starts the next interval.
@(private)
frame_sites_take :: proc(fs: ^Frame_Sites, allocator := context.allocator) -> []Frame_Site {
	when MEMORY_STATS {
		sites := site_table_top(fs.peak, FRAME_SITES_SENT, allocator)
		site_table_clear(fs.peak)
		return sites
	} else {
		return nil
	}
}

@(private)
site_table_init :: proc(t: ^Site_Table, allocator := context.allocator) {
	t.rows = make([]Site_Row, SITE_ROWS, allocator)
	t.claimed = make([]u16, SITE_ROWS, allocator)
}

@(private)
site_table_destroy :: proc(t: ^Site_Table) {
	delete(t.rows)
	delete(t.claimed)
	virtual.arena_destroy(&t.text)
	t^ = {}
}

// site_table_clear empties the table. Nothing may record in it at the time.
@(private)
site_table_clear :: proc(t: ^Site_Table) {
	for i in t.claimed[:min(t.used, len(t.claimed))] {
		t.rows[i] = {}
	}
	t.used = 0
	t.overflow = {}
	virtual.arena_free_all(&t.text)
}

// site_table_record adds an allocation of bytes at loc, from any thread.
@(private)
site_table_record :: proc(t: ^Site_Table, loc: runtime.Source_Code_Location, bytes: u64) {
	key := site_key(loc)
	mask := u64(len(t.rows) - 1)
	for probe in 0 ..< u64(SITE_PROBES) {
		index := (key + probe) & mask
		row := &t.rows[index]
		found := sync.atomic_load_explicit(&row.key, .Acquire)
		if found == 0 {
			ok: bool
			found, ok = sync.atomic_compare_exchange_strong(&row.key, 0, key)
			if ok {
				text := virtual.arena_allocator(&t.text)
				row.file = strings.clone(loc.file_path, text)
				row.procedure = strings.clone(loc.procedure, text)
				row.line = loc.line
				sync.atomic_store_explicit(&row.ready, true, .Release)
				t.claimed[sync.atomic_add(&t.used, 1)] = u16(index)
				found = key
			}
		}
		if found == key {
			sync.atomic_add_explicit(&row.count, 1, .Relaxed)
			sync.atomic_add_explicit(&row.bytes, bytes, .Relaxed)
			return
		}
	}
	sync.atomic_add_explicit(&t.overflow.count, 1, .Relaxed)
	sync.atomic_add_explicit(&t.overflow.bytes, bytes, .Relaxed)
}

// site_table_top is the table's count largest sites, the overflow among them, with their names from the allocator.
// Nothing may record in the table at the time.
@(private)
site_table_top :: proc(
	t: ^Site_Table,
	count: int,
	allocator := context.allocator,
) -> []Frame_Site {
	best: [FRAME_SITES_SENT]Frame_Site
	n := 0
	keep := min(count, len(best))
	if keep <= 0 {
		return nil
	}
	consider :: proc(best: []Frame_Site, n: ^int, site: Frame_Site) {
		if n^ == len(best) && site.bytes <= best[n^ - 1].bytes {
			return
		}
		i := min(n^, len(best) - 1)
		for i > 0 && best[i - 1].bytes < site.bytes {
			best[i] = best[i - 1]
			i -= 1
		}
		best[i] = site
		n^ = min(n^ + 1, len(best))
	}
	for i in t.claimed[:min(t.used, len(t.claimed))] {
		row := &t.rows[i]
		if row.ready {
			consider(best[:keep], &n, {row.file, row.procedure, row.line, row.count, row.bytes})
		}
	}
	if t.overflow.count > 0 {
		consider(best[:keep], &n, {count = t.overflow.count, bytes = t.overflow.bytes})
	}
	sites := make([]Frame_Site, n, allocator)
	for site, i in best[:n] {
		sites[i] = site
		sites[i].file = strings.clone(site.file, allocator)
		sites[i].procedure = strings.clone(site.procedure, allocator)
	}
	return sites
}

// A site's key: its file's string, which is one per file in an image, its line and its column, mixed. Never 0, which
// marks a free row.
@(private = "file")
site_key :: proc(loc: runtime.Source_Code_Location) -> u64 {
	h := u64(uintptr(raw_data(loc.file_path)))
	h ~= (u64(u32(loc.line)) << 32 | u64(u32(loc.column))) * 0x9E3779B97F4A7C15
	h = (h ~ (h >> 30)) * 0xBF58476D1CE4E5B9
	h = (h ~ (h >> 27)) * 0x94D049BB133111EB
	h ~= h >> 31
	return max(h, 1)
}

// frame_allocator_proc allocates from the slot's arena, and adds what the arena took to the slot's table: the size of
// an allocation, and of a resize that moved, or the growth of one in place. A resize that takes nothing, as a shrink in
// place, adds no site.
@(private)
frame_allocator_proc :: proc(
	allocator_data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	runtime.Allocator_Error,
) {
	slot := (^Frame_Memory)(allocator_data)
	data, err := virtual.arena_allocator_proc(
		slot.arena,
		mode,
		size,
		alignment,
		old_memory,
		old_size,
		loc,
	)
	if err != nil || size == 0 {
		return data, err
	}
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		site_table_record(slot.table, loc, u64(size))
	case .Resize, .Resize_Non_Zeroed:
		taken := size
		if old_memory != nil && raw_data(data) == old_memory {
			taken = max(size - old_size, 0)
		}
		if taken > 0 {
			site_table_record(slot.table, loc, u64(taken))
		}
	}
	return data, err
}
