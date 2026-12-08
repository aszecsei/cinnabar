package render

import "core:slice"
import "core:testing"

import format "cinnabar:engine/asset/format"

// A mesh's level buckets: each submesh's first meshlet of each bucket's level, at its last level past it, and each
// level's largest parent error and its parents' reach, F32_MAX past the mesh's last level.
@(test)
mesh_levels_bucket_each_submeshs_meshlets :: proc(t: ^testing.T) {
	meshlet :: proc(
		depth: u8,
		parent_error: f32,
		parent_center: [3]f32 = {},
		parent_radius: f32 = 0,
	) -> format.Meshlet {
		return {
			depth = depth,
			parent_error = parent_error,
			parent_center = parent_center,
			parent_radius = parent_radius,
		}
	}
	meshlets := []format.Meshlet {
		// Submesh 0: two levels.
		meshlet(0, 0.5, {1, 0, 0}, 1),
		meshlet(0, 0.25, {0, 2, 0}, 1),
		meshlet(1, max(f32)),
		// Submesh 1: three levels.
		meshlet(0, 0.1),
		meshlet(1, 2, {0, 0, 0}, 4),
		meshlet(2, max(f32)),
	}
	m: Resident_Mesh
	m.submesh_count = 2
	m.submeshes[0] = {
		first_meshlet = 0,
		meshlet_count = 3,
	}
	m.submeshes[1] = {
		first_meshlet = 3,
		meshlet_count = 3,
	}
	mesh_levels(&m, meshlets)
	testing.expect_value(t, m.level_first[0][0], 0)
	testing.expect_value(t, m.level_first[0][1], 2)
	testing.expect_value(t, m.level_first[0][INSTANCE_LEVEL_BUCKETS - 1], 2)
	testing.expect_value(t, m.level_first[1][1], 1)
	testing.expect_value(t, m.level_first[1][2], 2)
	testing.expect_value(t, m.level_first[1][5], 2)
	testing.expect_value(t, m.levels[0], [2]f32{0.5, 3})
	testing.expect_value(t, m.levels[1], [2]f32{max(f32), 4})
	testing.expect_value(t, m.levels[2][0], max(f32))
	testing.expect_value(t, m.levels[3][0], max(f32))

	// A mesh deeper than the buckets: the last bucket starts at its level, and every level has its errors.
	deep := make([]format.Meshlet, 12, context.temp_allocator)
	for &c, depth in deep {
		c = meshlet(u8(depth), depth == 11 ? max(f32) : f32(depth + 1))
	}
	d: Resident_Mesh
	d.submesh_count = 1
	d.submeshes[0] = {
		first_meshlet = 0,
		meshlet_count = 12,
	}
	mesh_levels(&d, deep)
	testing.expect_value(
		t,
		d.level_first[0][INSTANCE_LEVEL_BUCKETS - 1],
		INSTANCE_LEVEL_BUCKETS - 1,
	)
	testing.expect_value(t, d.levels[INSTANCE_LEVEL_BUCKETS - 1][0], INSTANCE_LEVEL_BUCKETS)
}

// A mesh's meshlet order: each submesh's meshlets by their groups, the trees' leaves, from the smallest error to the
// largest; bucket b starts after the groups that leave at most 1 / 2^b of the mesh's meshlets after them, and its
// error is the next bucket's, with the margin; the reach leaves out the roots. A paged mesh's leaves count from their
// pages, and a mesh without trees, or whose leaves do not hold each meshlet once, has no order.
@(test)
mesh_level_order_sorts_meshlets_by_their_groups :: proc(t: ^testing.T) {
	leaf :: proc(
		first, count: u32,
		error: f32,
		center: [3]f32 = {},
		radius: f32 = 1,
		page: u32 = 0,
	) -> format.Meshlet_Node {
		return {
			center = center,
			radius = radius,
			error = error,
			first = first,
			count = count | format.MESHLET_NODE_LEAF,
			page = page,
		}
	}
	nodes := []format.Meshlet_Node {
		// Submesh 0: a parent, which is not a group, and four groups.
		{radius = 10, error = max(f32), first = 1, count = 4},
		leaf(0, 4, 1, {3, 0, 0}),
		leaf(4, 2, 4, {}, 2),
		leaf(6, 1, 2, {0, 5, 0}),
		leaf(7, 1, max(f32), {0, 100, 0}),
		// Submesh 1: two groups.
		leaf(0, 1, 3),
		leaf(1, 1, max(f32)),
	}
	submeshes := []Resident_Submesh {
		{first_meshlet = 0, meshlet_count = 8, first_node = 0, node_count = 5},
		{first_meshlet = 8, meshlet_count = 2, first_node = 5, node_count = 2},
	}
	order, ok := mesh_level_order(submeshes, nodes, nil, {}, context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, len(order.meshlets), 10)
	testing.expect(t, slice.equal(order.meshlets, []u32{0, 1, 2, 3, 6, 4, 5, 7, 8, 9}))
	// Of the 10 meshlets, bucket 1 leaves 5 after it, at error 2; bucket 2 leaves 2, at 4; and the roots stay.
	testing.expect_value(
		t,
		order.level_first[0],
		[INSTANCE_LEVEL_BUCKETS]u32{0, 5, 7, 7, 7, 7, 7, 7},
	)
	testing.expect_value(
		t,
		order.level_first[1],
		[INSTANCE_LEVEL_BUCKETS]u32{0, 0, 1, 1, 1, 1, 1, 1},
	)
	margin := f32(LEVEL_ORDER_MARGIN)
	testing.expect_value(t, order.levels[0], [2]f32{2 * margin, 6})
	testing.expect_value(t, order.levels[1], [2]f32{4 * margin, 6})
	testing.expect_value(t, order.levels[INSTANCE_LEVEL_BUCKETS - 2], [2]f32{4 * margin, 6})
	testing.expect_value(t, order.levels[INSTANCE_LEVEL_BUCKETS - 1], [2]f32{max(f32), 6})

	// A paged mesh's leaf counts from its page's first meshlet.
	pages := []format.Mesh_Page{{first_meshlet = 0}, {first_meshlet = 2}}
	paged_nodes := []format.Meshlet_Node{leaf(0, 1, 1, page = 1), leaf(0, 2, max(f32), page = 0)}
	paged := []Resident_Submesh {
		{first_meshlet = 0, meshlet_count = 3, first_node = 0, node_count = 2},
	}
	order, ok = mesh_level_order(paged, paged_nodes, pages, {}, context.temp_allocator)
	testing.expect(t, ok)
	testing.expect(t, slice.equal(order.meshlets, []u32{2, 0, 1}))
	testing.expect_value(t, order.level_first[0][1], 1)

	// No trees, a meshlet in two leaves, and a meshlet in none.
	_, ok = mesh_level_order(submeshes, nil, nil, {}, context.temp_allocator)
	testing.expect(t, !ok)
	twice := []format.Meshlet_Node{leaf(0, 2, 1), leaf(1, 2, max(f32))}
	three := []Resident_Submesh {
		{first_meshlet = 0, meshlet_count = 3, first_node = 0, node_count = 2},
	}
	_, ok = mesh_level_order(three, twice, nil, {}, context.temp_allocator)
	testing.expect(t, !ok)
	short := []format.Meshlet_Node{leaf(0, 1, 1), leaf(1, 1, max(f32))}
	_, ok = mesh_level_order(three, short, nil, {}, context.temp_allocator)
	testing.expect(t, !ok)
}

// A slot keeps its cells while its set's count of cells holds, so their visibility bits carry over; a freed range is
// taken again by a set that fits in it, and merges with its neighbours, and a range at the end gives its cells back.
@(test)
instance_cells_are_kept_and_given_back :: proc(t: ^testing.T) {
	s := new(Gpu_Scene)
	defer free(s)
	s.cell_free = make([dynamic]Cell_Range)
	defer delete(s.cell_free)

	a, a_ok := scene_cells(s, 0, 10)
	b, _ := scene_cells(s, 1, 5)
	c, _ := scene_cells(s, 2, 7)
	testing.expect(t, a_ok)
	testing.expect_value(t, a, Cell_Range{0, 10})
	testing.expect_value(t, b, Cell_Range{10, 5})
	testing.expect_value(t, c, Cell_Range{15, 7})
	again, _ := scene_cells(s, 0, 10)
	testing.expect_value(t, again, a)

	// Slot 0's set grows: it moves to the end, and its old cells are free.
	grown, _ := scene_cells(s, 0, 12)
	testing.expect_value(t, grown, Cell_Range{22, 12})
	testing.expect_value(t, len(s.cell_free), 1)
	fits, _ := scene_cells(s, 3, 4)
	testing.expect_value(t, fits, Cell_Range{0, 4})

	// Freeing slot 1 merges its cells with the free ones before them.
	free_cells(s, 1)
	testing.expect_value(t, len(s.cell_free), 1)
	testing.expect_value(t, s.cell_free[0], Cell_Range{4, 11})

	// The last range gives its cells back to the end, and with them the free range before it.
	free_cells(s, 2)
	testing.expect_value(t, s.cell_high, 34)
	free_cells(s, 0)
	testing.expect_value(t, s.cell_high, 4)
	testing.expect_value(t, len(s.cell_free), 0)
	free_cells(s, 3)
	testing.expect_value(t, s.cell_high, 0)
}
