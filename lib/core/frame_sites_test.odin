package core

import "base:runtime"
import "core:mem"
import "core:mem/virtual"
import "core:sync"
import "core:testing"
import "core:thread"

// A frame allocator over its own arena and table, as begin_frame gives one.
@(private = "file")
Counted_Arena :: struct {
	arena: virtual.Arena,
	table: Site_Table,
	slot:  Frame_Memory,
}

@(private = "file")
counted_arena_init :: proc(c: ^Counted_Arena) -> runtime.Allocator {
	_ = virtual.arena_init_static(&c.arena, 1 << 20)
	site_table_init(&c.table)
	c.slot = {&c.arena, &c.table}
	return {frame_allocator_proc, &c.slot}
}

@(private = "file")
counted_arena_destroy :: proc(c: ^Counted_Arena) {
	site_table_destroy(&c.table)
	virtual.arena_destroy(&c.arena)
}

// Each call site's allocations add up in its own row, and the largest come first, with the site's procedure and line.
@(test)
frame_memory_adds_up_by_call_site :: proc(t: ^testing.T) {
	when !MEMORY_STATS {
		return
	}
	c: Counted_Arena
	frame := counted_arena_init(&c)
	defer counted_arena_destroy(&c)
	for _ in 0 ..< 3 {
		_ = make([]byte, 100, frame)
	}
	big_line := #location().line + 1
	_ = make([]byte, 1000, frame)

	sites := site_table_top(&c.table, FRAME_SITES_SENT, context.temp_allocator)
	testing.expect_value(t, len(sites), 2)
	testing.expect_value(t, sites[0].bytes, 1000)
	testing.expect_value(t, sites[0].count, 1)
	testing.expect_value(t, sites[0].line, big_line)
	testing.expect_value(t, sites[0].procedure, "frame_memory_adds_up_by_call_site")
	testing.expect_value(t, sites[1].bytes, 300)
	testing.expect_value(t, sites[1].count, 3)
	site_table_clear(&c.table)
	testing.expect_value(
		t,
		len(site_table_top(&c.table, FRAME_SITES_SENT, context.temp_allocator)),
		0,
	)
}

// A resize that grows in place counts only its growth, a shrink counts nothing, and one that moves counts its size:
// what the arena took.
@(test)
a_frame_resize_counts_what_the_arena_took :: proc(t: ^testing.T) {
	when !MEMORY_STATS {
		return
	}
	c: Counted_Arena
	frame := counted_arena_init(&c)
	defer counted_arena_destroy(&c)
	// Sizes that keep the allocations aligned, so the arena takes no padding between them.
	data, _ := mem.alloc_bytes(96, allocator = frame)
	data, _ = mem.resize_bytes(data, 288, allocator = frame)
	data, _ = mem.resize_bytes(data, 48, allocator = frame)
	_, _ = mem.alloc_bytes(16, allocator = frame)
	// No longer the last allocation, so the arena copies it.
	data, _ = mem.resize_bytes(data, 512, allocator = frame)

	total: u64
	for site in site_table_top(&c.table, FRAME_SITES_SENT, context.temp_allocator) {
		total += site.bytes
	}
	testing.expect_value(t, total, 96 + 192 + 0 + 16 + 512)
}

// Sites past a table's room add up in its overflow, which the top list shows with no file, and no allocation is lost.
@(test)
frame_sites_past_the_table_go_to_its_overflow :: proc(t: ^testing.T) {
	table: Site_Table
	site_table_init(&table)
	defer site_table_destroy(&table)
	SITES :: SITE_ROWS + 1000
	for line in 1 ..= i32(SITES) {
		site_table_record(
			&table,
			{file_path = "frame_sites_test.odin", procedure = "p", line = line},
			1,
		)
	}
	testing.expect(t, table.overflow.count >= SITES - SITE_ROWS)
	testing.expect_value(t, u64(table.used) + table.overflow.count, SITES)
	sites := site_table_top(&table, FRAME_SITES_SENT, context.temp_allocator)
	testing.expect_value(t, sites[0].file, "")
	testing.expect_value(t, sites[0].bytes, table.overflow.count)
}

// Threads that record the same sites at once lose no allocation.
@(test)
frame_sites_count_every_thread :: proc(t: ^testing.T) {
	THREADS :: 8
	RECORDS :: 20_000
	SITES :: 50
	Shared :: struct {
		table: Site_Table,
		start: sync.Barrier,
	}
	shared: Shared
	site_table_init(&shared.table)
	defer site_table_destroy(&shared.table)
	sync.barrier_init(&shared.start, THREADS)
	record :: proc(data: rawptr) {
		shared := (^Shared)(data)
		sync.barrier_wait(&shared.start)
		for i in 0 ..< RECORDS {
			line := i32(i % SITES) + 1
			site_table_record(
				&shared.table,
				{file_path = "frame_sites_test.odin", procedure = "record", line = line},
				2,
			)
		}
	}
	threads: [THREADS]^thread.Thread
	for &th in threads {
		th = thread.create_and_start_with_data(&shared, record)
	}
	for th in threads {
		thread.join(th)
		thread.destroy(th)
	}
	testing.expect_value(t, shared.table.used, SITES)
	testing.expect_value(t, shared.table.overflow.count, 0)
	for i in shared.table.claimed[:shared.table.used] {
		row := shared.table.rows[i]
		testing.expect(t, row.ready)
		testing.expect_value(t, row.count, THREADS * RECORDS / SITES)
		testing.expect_value(t, row.bytes, 2 * THREADS * RECORDS / SITES)
	}
}
