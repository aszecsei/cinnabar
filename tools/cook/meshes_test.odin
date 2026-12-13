package cook

import "core:encoding/base64"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

import format "cinnabar:engine/asset/format"

// test_gltf is a model of two meshes. Panel is a quad in the xy plane, counterclockwise from +z, in the Stone
// material, and a triangle in the Glass material. Wedge is a triangle that two nodes use. Panel's node is 5 m along +x,
// and Wedge's second node is 2 m up.
@(private = "file")
test_gltf :: proc(wedge_name := "Wedge") -> string {
	positions := [?][3]f32{{0, 0, 0}, {1, 0, 0}, {1, 1, 0}, {0, 1, 0}}
	indices := [?]u16{0, 1, 2, 0, 2, 3}
	triangle := [?][3]f32{{0, 0, 0}, {1, 0, 0}, {0, 1, 0}}
	buffer := make([dynamic]byte, context.temp_allocator)
	append(&buffer, ..mem.slice_to_bytes(positions[:]))
	append(&buffer, ..mem.slice_to_bytes(indices[:]))
	append(&buffer, ..mem.slice_to_bytes(triangle[:]))
	encoded := base64.encode(buffer[:], allocator = context.temp_allocator)
	return fmt.tprintf(
		`{{
  "asset": {{"version": "2.0"}},
  "buffers": [{{"byteLength": %d, "uri": "data:application/octet-stream;base64,%s"}}],
  "bufferViews": [
    {{"buffer": 0, "byteOffset": 0, "byteLength": 48}},
    {{"buffer": 0, "byteOffset": 48, "byteLength": 12}},
    {{"buffer": 0, "byteOffset": 60, "byteLength": 36}}
  ],
  "accessors": [
    {{"bufferView": 0, "componentType": 5126, "count": 4, "type": "VEC3", "min": [0, 0, 0], "max": [1, 1, 0]}},
    {{"bufferView": 1, "componentType": 5123, "count": 6, "type": "SCALAR"}},
    {{"bufferView": 2, "componentType": 5126, "count": 3, "type": "VEC3", "min": [0, 0, 0], "max": [1, 1, 0]}}
  ],
  "materials": [{{"name": "Stone"}}, {{"name": "Glass"}}],
  "meshes": [
    {{"name": "Panel", "primitives": [
      {{"attributes": {{"POSITION": 0}}, "indices": 1, "material": 0}},
      {{"attributes": {{"POSITION": 2}}, "material": 1}}
    ]}},
    {{"name": "%s", "primitives": [{{"attributes": {{"POSITION": 2}}, "material": 0}}]}}
  ],
  "nodes": [
    {{"mesh": 0, "translation": [5, 0, 0]}},
    {{"mesh": 1}},
    {{"mesh": 1, "translation": [0, 2, 0]}}
  ],
  "scenes": [{{"nodes": [0, 1, 2]}}],
  "scene": 0
}}`,
		len(buffer),
		encoded,
		wedge_name,
	)
}

@(private)
read_meta :: proc(t: ^testing.T, tree: Tree, path: string) -> format.Meta {
	text, err := os.read_entire_file(
		fmt.tprintf("%s/content/%s.meta", tree.dir, path),
		context.temp_allocator,
	)
	testing.expect(t, err == nil)
	meta, ok := format.meta_parse(string(text), context.temp_allocator)
	testing.expect(t, ok)
	return meta
}

@(private)
mesh_blob :: proc(
	t: ^testing.T,
	tree: Tree,
	guid: format.Guid,
) -> (
	data: []byte,
	blob: ^format.Mesh_Blob,
	ok: bool,
) {
	data = tree_blob(t, tree, guid)
	blob, ok = format.mesh_view(data)
	testing.expect(t, ok, "a mesh did not cook into a mesh blob")
	return
}

@(test)
each_gltf_mesh_is_a_subasset_in_its_own_space :: proc(t: ^testing.T) {
	tree := make_tree(t, {{"content/kit.gltf", test_gltf()}})
	defer remove_tree(tree)
	options := tree_options(tree)

	pass := cook(options, {.Model})
	testing.expect(t, pass.ok)
	testing.expect_value(t, pass.cooked[.Mesh], 2)
	meta := read_meta(t, tree, "kit.gltf")
	panel, panel_found := format.meta_subasset(meta, format.MESH_KIND, "Panel")
	_, wedge_found := format.meta_subasset(meta, format.MESH_KIND, "Wedge")
	testing.expect(t, panel_found && wedge_found)

	data, blob, ok := mesh_blob(t, tree, panel)
	if !ok {
		return
	}
	testing.expect_value(t, format.blob_string(data, blob.name), "Panel")
	submeshes := format.mesh_submeshes(data, blob)
	testing.expect_value(t, len(submeshes), 2)
	if len(submeshes) == 2 {
		testing.expect_value(t, format.blob_string(data, submeshes[0].name), "Stone")
		testing.expect_value(t, submeshes[0].index_count, 6)
		testing.expect_value(t, format.blob_string(data, submeshes[1].name), "Glass")
		testing.expect_value(t, submeshes[1].index_count, 3)
		testing.expect(t, submeshes[0].meshlet_count == 1 && submeshes[1].meshlet_count == 1)
	}
	// The node's translation is not baked in, and x is mirrored into the engine's axes.
	testing.expect_value(t, blob.bounds.min, [3]f32{-1, 0, 0})
	testing.expect_value(t, blob.bounds.max, [3]f32{0, 1, 0})
	// The quad's corners weld into 4 vertices, and the triangle shares 3 positions but not its faces' normal.
	testing.expect(t, blob.vertex_count >= 4)

	// Without normals in the file, faces get their own, and the quad still faces +z.
	attributes := format.blob_bytes(data, blob.attributes)
	normal := (^format.Mesh_Attributes)(&attributes[0]).normal
	testing.expect_value(t, normal, encode_normal({0, 0, 1}))

	again := cook(options, {.Model})
	testing.expect_value(t, again.current[.Model], 1)
	testing.expect_value(t, again.cooked[.Mesh], 0)
}

@(test)
combine_bakes_the_scene_into_one_mesh :: proc(t: ^testing.T) {
	tree := make_tree(
		t,
		{
			{"content/kit.gltf", test_gltf()},
			{"content/kit.gltf.meta", "guid = 00112233445566778899aabbccddeeff\ncombine = true\n"},
		},
	)
	defer remove_tree(tree)
	testing.expect(t, cook(tree_options(tree), {.Model}).ok)
	meta := read_meta(t, tree, "kit.gltf")
	testing.expect_value(t, len(meta.subassets), 1)
	guid, found := format.meta_subasset(meta, format.MESH_KIND, "kit")
	testing.expect(t, found)
	if _, blob, ok := mesh_blob(t, tree, guid); ok {
		// Panel's quad and triangle, and Wedge twice.
		testing.expect_value(t, blob.index_count, (2 + 1 + 1 + 1) * 3)
		// Panel's node moves it to x = 5, which the mirror makes -5, and Wedge's second node lifts it to y = 3.
		testing.expect_value(t, blob.bounds.min, [3]f32{-6, 0, 0})
		testing.expect_value(t, blob.bounds.max, [3]f32{0, 3, 0})
	}
}

@(test)
a_renamed_mesh_gets_a_new_guid_and_reimport_forgets_the_old :: proc(t: ^testing.T) {
	tree := make_tree(t, {{"content/kit.gltf", test_gltf()}})
	defer remove_tree(tree)
	options := tree_options(tree)
	testing.expect(t, cook(options, {.Model}).ok)
	wedge, _ := format.meta_subasset(read_meta(t, tree, "kit.gltf"), format.MESH_KIND, "Wedge")

	errors: Errors
	context.logger = capture_errors(&errors)
	defer release_errors(&errors)
	testing.expect(
		t,
		os.write_entire_file(
			fmt.tprintf("%s/content/kit.gltf", tree.dir),
			transmute([]byte)test_gltf("Ramp"),
		) ==
		nil,
	)
	pass := cook(options, {.Model})
	testing.expect(t, pass.ok)
	meta := read_meta(t, tree, "kit.gltf")
	ramp, ramp_found := format.meta_subasset(meta, format.MESH_KIND, "Ramp")
	old, old_found := format.meta_subasset(meta, format.MESH_KIND, "Wedge")
	testing.expect(t, ramp_found && ramp != wedge)
	// The old line stays, so a rename back restores the GUID.
	testing.expect(t, old_found && old == wedge)
	found_warning := false
	for p in pass.problems.list {
		found_warning ||= strings.contains(p.text, "mesh.Wedge is no longer in the file")
	}
	testing.expect(t, found_warning)

	force := make(map[format.Guid]bool, context.temp_allocator)
	force[meta.guid] = true
	testing.expect(t, cook(options, {.Model}, force = force).ok)
	_, still_there := format.meta_subasset(
		read_meta(t, tree, "kit.gltf"),
		format.MESH_KIND,
		"Wedge",
	)
	testing.expect(t, !still_there)
}

@(test)
octahedral_vectors_round_trip :: proc(t: ^testing.T) {
	decode :: proc(p: [2]f32) -> [3]f32 {
		n := [3]f32{p.x, p.y, 1 - abs(p.x) - abs(p.y)}
		if n.z < 0 {
			sign := [2]f32{n.x >= 0 ? 1 : -1, n.y >= 0 ? 1 : -1}
			n.xy = (1 - [2]f32{abs(n.y), abs(n.x)}) * sign
		}
		return linalg.normalize(n)
	}
	for n in ([][3]f32{{0, 0, 1}, {0, 0, -1}, {1, 0, 0}, {-0.48, 0.6, -0.64}, {0.267, -0.534, 0.801}}) {
		unit := linalg.normalize(n)
		back := decode(octahedral(unit))
		testing.expectf(t, linalg.length(back - unit) < 1e-4, "%v came back as %v", unit, back)
	}
	// The bitangent's sign is the second component's lowest bit.
	testing.expect_value(t, encode_tangent({1, 0, 0, -1}).y & 1, 1)
	testing.expect_value(t, encode_tangent({1, 0, 0, 1}).y & 1, 0)
}

// tangent_gltf is a model of two meshes of the same quad, which shows its image upright from +z. Own has the tangents that
// glTF asks for, whose bitangent is up the image, and Made has none.
@(private = "file")
tangent_gltf :: proc() -> string {
	positions := [?][3]f32{{0, 0, 0}, {1, 0, 0}, {1, 1, 0}, {0, 1, 0}}
	uvs := [?][2]f32{{0, 1}, {1, 1}, {1, 0}, {0, 0}}
	normals: [4][3]f32 = {
		0 ..= 3 = {0, 0, 1},
	}
	tangents: [4][4]f32 = {
		0 ..= 3 = {1, 0, 0, 1},
	}
	indices := [?]u16{0, 1, 2, 0, 2, 3}
	buffer := make([dynamic]byte, context.temp_allocator)
	append(&buffer, ..mem.slice_to_bytes(positions[:]))
	append(&buffer, ..mem.slice_to_bytes(uvs[:]))
	append(&buffer, ..mem.slice_to_bytes(normals[:]))
	append(&buffer, ..mem.slice_to_bytes(tangents[:]))
	append(&buffer, ..mem.slice_to_bytes(indices[:]))
	encoded := base64.encode(buffer[:], allocator = context.temp_allocator)
	return fmt.tprintf(
		`{{
  "asset": {{"version": "2.0"}},
  "buffers": [{{"byteLength": %d, "uri": "data:application/octet-stream;base64,%s"}}],
  "bufferViews": [
    {{"buffer": 0, "byteOffset": 0, "byteLength": 48}},
    {{"buffer": 0, "byteOffset": 48, "byteLength": 32}},
    {{"buffer": 0, "byteOffset": 80, "byteLength": 48}},
    {{"buffer": 0, "byteOffset": 128, "byteLength": 64}},
    {{"buffer": 0, "byteOffset": 192, "byteLength": 12}}
  ],
  "accessors": [
    {{"bufferView": 0, "componentType": 5126, "count": 4, "type": "VEC3", "min": [0, 0, 0], "max": [1, 1, 0]}},
    {{"bufferView": 1, "componentType": 5126, "count": 4, "type": "VEC2"}},
    {{"bufferView": 2, "componentType": 5126, "count": 4, "type": "VEC3"}},
    {{"bufferView": 3, "componentType": 5126, "count": 4, "type": "VEC4"}},
    {{"bufferView": 4, "componentType": 5123, "count": 6, "type": "SCALAR"}}
  ],
  "meshes": [
    {{"name": "Own", "primitives": [
      {{"attributes": {{"POSITION": 0, "TEXCOORD_0": 1, "NORMAL": 2, "TANGENT": 3}}, "indices": 4}}
    ]}},
    {{"name": "Made", "primitives": [
      {{"attributes": {{"POSITION": 0, "TEXCOORD_0": 1, "NORMAL": 2}}, "indices": 4}}
    ]}}
  ],
  "nodes": [{{"mesh": 0}}, {{"mesh": 1}}],
  "scenes": [{{"nodes": [0, 1]}}],
  "scene": 0
}}`,
		len(buffer),
		encoded,
	)
}

// A mesh's bitangent is along v, down the image, whether the file has tangents or the cooker makes them, so a normal map
// looks the same on both.
@(test)
a_files_tangents_and_made_ones_give_the_same_frame :: proc(t: ^testing.T) {
	tree := make_tree(t, {{"content/quad.gltf", tangent_gltf()}})
	defer remove_tree(tree)
	testing.expect(t, cook(tree_options(tree), {.Model}).ok)
	meta := read_meta(t, tree, "quad.gltf")
	for name in ([]string{"Own", "Made"}) {
		guid, found := format.meta_subasset(meta, format.MESH_KIND, name)
		testing.expect(t, found)
		data, blob, ok := mesh_blob(t, tree, guid)
		if !ok {
			continue
		}
		attributes := (^format.Mesh_Attributes)(&format.blob_bytes(data, blob.attributes)[0])
		// The mirrored u axis is -x, and cross(+z, -x) is -y, down the image.
		testing.expectf(
			t,
			attributes.tangent == encode_tangent({-1, 0, 0, 1}),
			"%s's tangent is %v",
			name,
			attributes.tangent,
		)
	}
}

// grid_gltf is a mesh of one gently bumpy square of size by size quads, which simplifies into several levels. Without
// normals, the cooker makes flat ones, which give each corner a vertex of its own. With them, the quads share their
// vertices, so a meshlet fills to its most triangles before its most vertices.
@(private)
grid_gltf :: proc(size: int, normals := false) -> string {
	positions := make([dynamic][3]f32, context.temp_allocator)
	for y in 0 ..= size {
		for x in 0 ..= size {
			fx, fy := f32(x) / f32(size), f32(y) / f32(size)
			append(&positions, [3]f32{fx, fy, 0.05 * math.sin(fx * 7) * math.cos(fy * 5)})
		}
	}
	indices := make([dynamic]u32, context.temp_allocator)
	row := u32(size + 1)
	for y in 0 ..< u32(size) {
		for x in 0 ..< u32(size) {
			i := y * row + x
			append(&indices, i, i + 1, i + row + 1, i, i + row + 1, i + row)
		}
	}
	buffer := make([dynamic]byte, context.temp_allocator)
	append(&buffer, ..mem.slice_to_bytes(positions[:]))
	append(&buffer, ..mem.slice_to_bytes(indices[:]))
	position_bytes := len(positions) * 12
	normal_view, normal_accessor, normal_attribute: string
	if normals {
		up := make([][3]f32, len(positions), context.temp_allocator)
		slice.fill(up, [3]f32{0, 0, 1})
		normal_view = fmt.tprintf(
			`, {{"buffer": 0, "byteOffset": %d, "byteLength": %d}}`,
			len(buffer),
			position_bytes,
		)
		normal_accessor = fmt.tprintf(
			`, {{"bufferView": 2, "componentType": 5126, "count": %d, "type": "VEC3"}}`,
			len(positions),
		)
		normal_attribute = `, "NORMAL": 2`
		append(&buffer, ..mem.slice_to_bytes(up))
	}
	encoded := base64.encode(buffer[:], allocator = context.temp_allocator)
	return fmt.tprintf(
		`{{
  "asset": {{"version": "2.0"}},
  "buffers": [{{"byteLength": %d, "uri": "data:application/octet-stream;base64,%s"}}],
  "bufferViews": [
    {{"buffer": 0, "byteOffset": 0, "byteLength": %d}},
    {{"buffer": 0, "byteOffset": %d, "byteLength": %d}}%s
  ],
  "accessors": [
    {{"bufferView": 0, "componentType": 5126, "count": %d, "type": "VEC3", "min": [0, 0, -0.05], "max": [1, 1, 0.05]}},
    {{"bufferView": 1, "componentType": 5125, "count": %d, "type": "SCALAR"}}%s
  ],
  "meshes": [{{"name": "Grid", "primitives": [{{"attributes": {{"POSITION": 0%s}}, "indices": 1}}]}}],
  "nodes": [{{"mesh": 0}}],
  "scenes": [{{"nodes": [0]}}],
  "scene": 0
}}`,
		len(buffer),
		encoded,
		position_bytes,
		position_bytes,
		len(indices) * 4,
		normal_view,
		len(positions),
		len(indices),
		normal_accessor,
		normal_attribute,
	)
}

// Grid_Mesh is a cooked grid's meshlets, as the tests below read them.
@(private = "file")
Grid_Mesh :: struct {
	data:      []byte,
	blob:      ^format.Mesh_Blob,
	meshlets:  []format.Meshlet,
	vertices:  []u32,
	triangles: []u8,
	positions: [][3]f32,
}

@(private = "file")
cook_grid :: proc(t: ^testing.T, meta: string) -> (grid: Grid_Mesh, ok: bool) {
	// The hierarchy's tests read the mesh's own streams, which a mesh with pages does not have (see mesh_pages_test.odin).
	tree := make_tree(
		t,
		{
			{"content/grid.gltf", grid_gltf(48)},
			{
				"content/grid.gltf.meta",
				strings.concatenate({meta, "pages = false\n"}, context.temp_allocator),
			},
		},
	)
	defer remove_tree(tree)
	testing.expect(t, cook(tree_options(tree), {.Model}).ok)
	guid, found := format.meta_subasset(read_meta(t, tree, "grid.gltf"), format.MESH_KIND, "Grid")
	testing.expect(t, found)
	grid.data, grid.blob = mesh_blob(t, tree, guid) or_return
	grid.meshlets = format.mesh_meshlets(grid.data, grid.blob)
	grid.vertices = slice.reinterpret(
		[]u32,
		format.blob_bytes(grid.data, grid.blob.meshlet_vertices),
	)
	grid.triangles = format.blob_bytes(grid.data, grid.blob.meshlet_triangles)
	grid.positions = slice.reinterpret([][3]f32, format.blob_bytes(grid.data, grid.blob.positions))
	return grid, true
}

// meshlet_area is the area of a meshlet's triangles.
@(private = "file")
meshlet_area :: proc(grid: Grid_Mesh, m: format.Meshlet) -> f32 {
	area: f32
	for i in 0 ..< int(m.triangle_count) {
		corners := format.meshlet_triangle(m, grid.triangles, i)
		a := grid.positions[format.meshlet_vertex(m, grid.vertices, int(corners[0]))]
		b := grid.positions[format.meshlet_vertex(m, grid.vertices, int(corners[1]))]
		c := grid.positions[format.meshlet_vertex(m, grid.vertices, int(corners[2]))]
		area += linalg.length(linalg.cross(b - a, c - a)) / 2
	}
	return area
}

@(test)
cluster_lod_builds_a_hierarchy_whose_every_cut_covers_the_mesh :: proc(t: ^testing.T) {
	grid, ok := cook_grid(t, "guid = 00112233445566778899aabbccddeeff\n")
	if !ok {
		return
	}
	submeshes := format.mesh_submeshes(grid.data, grid.blob)
	testing.expect_value(t, len(submeshes), 1)
	testing.expect_value(t, int(submeshes[0].meshlet_count), len(grid.meshlets))

	deepest := 0
	for m, i in grid.meshlets {
		testing.expectf(
			t,
			m.vertex_count <= format.MESHLET_MAX_VERTICES &&
			m.triangle_count <= format.MESHLET_MAX_TRIANGLES,
			"meshlet %d has %d vertices and %d triangles",
			i,
			m.vertex_count,
			m.triangle_count,
		)
		for k in 0 ..< int(m.triangle_count) {
			for corner in format.meshlet_triangle(m, grid.triangles, k) {
				testing.expect(t, corner < u32(m.vertex_count))
			}
		}
		// A mesh this small always has short refs. The culling sphere holds the meshlet's vertices.
		testing.expect_value(t, m.short_refs, 1)
		center, radius := format.meshlet_sphere(m)
		for k in 0 ..< int(m.vertex_count) {
			v := format.meshlet_vertex(m, grid.vertices, k)
			testing.expect(t, v < grid.blob.vertex_count)
			testing.expectf(
				t,
				linalg.distance(grid.positions[v], center) <= radius * (1 + 1e-5),
				"meshlet %d's sphere does not hold its vertex %d",
				i,
				k,
			)
		}
		// The submesh's own triangles have no error, and errors grow a level up, so each view draws one level of each
		// part of the mesh.
		testing.expect(t, m.depth != 0 || m.error == 0)
		testing.expectf(
			t,
			m.error <= m.parent_error,
			"meshlet %d's error %v is over its parent's %v",
			i,
			m.error,
			m.parent_error,
		)
		if i > 0 {
			testing.expect(t, m.depth >= grid.meshlets[i - 1].depth)
		}
		deepest = max(deepest, int(m.depth))
	}
	testing.expectf(t, deepest >= 2, "the grid simplified to only %d levels", deepest + 1)
	testing.expect_value(t, grid.meshlets[len(grid.meshlets) - 1].parent_error, math.F32_MAX)

	// The cut at any threshold is a whole mesh: its area is the grid's, without holes or overlaps.
	full: f32
	for m in grid.meshlets {
		if m.depth == 0 {
			full += meshlet_area(grid, m)
		}
	}
	for threshold in ([]f32{0, 1e-4, 1e-3, 1e-2, 0.1, math.F32_MAX / 2}) {
		area: f32
		triangles := 0
		for m in grid.meshlets {
			if m.error <= threshold && m.parent_error > threshold {
				area += meshlet_area(grid, m)
				triangles += int(m.triangle_count)
			}
		}
		testing.expectf(
			t,
			abs(area - full) < full * 0.02,
			"the cut at %v has an area of %v, not %v",
			threshold,
			area,
			full,
		)
		testing.expect(t, triangles > 0)
	}
}

// projected_error is an error at a sphere in pixels, as select_meshlets.hlsl and as_cluster project it from an eye.
@(private = "file")
projected_error :: proc(center: [3]f32, radius, error: f32, eye: [3]f32, lod_scale: f32) -> f32 {
	return error / max(linalg.distance(center, eye) - radius, 1e-3) * lod_scale
}

@(test)
meshlet_nodes_lead_to_every_meshlet_of_each_cut :: proc(t: ^testing.T) {
	grid, ok := cook_grid(t, "guid = 00112233445566778899aabbccddeeff\n")
	if !ok {
		return
	}
	s := format.mesh_submeshes(grid.data, grid.blob)[0]
	nodes := format.mesh_meshlet_nodes(grid.data, grid.blob)[s.first_node:][:s.node_count]
	meshlets := grid.meshlets[s.first_meshlet:][:s.meshlet_count]
	testing.expect_value(t, int(s.root_count), int(meshlets[len(meshlets) - 1].depth) + 1)
	testing.expect(t, s.node_count > s.root_count)

	// Each meshlet is under one leaf, of its own level's tree, whose bounds are its group's.
	leaves := make([]int, len(meshlets), context.temp_allocator)
	visit :: proc(
		t: ^testing.T,
		nodes: []format.Meshlet_Node,
		meshlets: []format.Meshlet,
		leaves: []int,
		level: u8,
		i: u32,
	) {
		n := nodes[i]
		count := n.count & ~format.MESHLET_NODE_LEAF
		testing.expect(t, count > 0)
		if n.count & format.MESHLET_NODE_LEAF != 0 {
			for m, k in meshlets[n.first:][:count] {
				leaves[int(n.first) + k] += 1
				testing.expect_value(t, m.depth, level)
				testing.expect(
					t,
					m.parent_center == n.center &&
					m.parent_radius == n.radius &&
					m.parent_error == n.error,
				)
			}
			return
		}
		for c in nodes[n.first:][:count] {
			testing.expectf(
				t,
				c.error <= n.error,
				"node %d's error %v is under its child's %v",
				i,
				n.error,
				c.error,
			)
			testing.expectf(
				t,
				linalg.distance(c.center, n.center) + c.radius <= n.radius * (1 + 1e-6),
				"node %d does not hold its child",
				i,
			)
		}
		for k in n.first ..< n.first + count {
			visit(t, nodes, meshlets, leaves, level, k)
		}
	}
	for root in 0 ..< s.root_count {
		visit(t, nodes, meshlets, leaves, u8(root), root)
	}
	for count, i in leaves {
		testing.expectf(t, count == 1, "meshlet %d is under %d leaves", i, count)
	}

	// From near and far, at many levels of detail, the walk finds each meshlet that the view draws, and fewer than all.
	walk :: proc(
		nodes: []format.Meshlet_Node,
		roots: u32,
		eye: [3]f32,
		lod_scale: f32,
		found: []bool,
	) {
		queue := make([dynamic]u32, context.temp_allocator)
		for root in 0 ..< roots {
			append(&queue, root)
		}
		for len(queue) > 0 {
			n := nodes[pop(&queue)]
			if projected_error(n.center, n.radius, n.error, eye, lod_scale) <= 1 {
				continue
			}
			count := n.count & ~format.MESHLET_NODE_LEAF
			for k in n.first ..< n.first + count {
				if n.count & format.MESHLET_NODE_LEAF != 0 {
					found[k] = true
				} else {
					append(&queue, k)
				}
			}
		}
	}
	center, radius := s.bounds.center, s.bounds.radius
	fewest := len(meshlets)
	for distance in ([]f32{0, 0.1, 1, 4, 20}) {
		for lod_scale in ([]f32{1, 10, 100, 1e3, 1e4, 1e5}) {
			eye := center + {0.3, 1, 0.2} * radius * distance
			found := make([]bool, len(meshlets), context.temp_allocator)
			walk(nodes, s.root_count, eye, lod_scale, found)
			candidates := 0
			for m, i in meshlets {
				drawn :=
					projected_error(m.error_center, m.error_radius, m.error, eye, lod_scale) <=
						1 &&
					projected_error(
						m.parent_center,
						m.parent_radius,
						m.parent_error,
						eye,
						lod_scale,
					) >
						1
				testing.expectf(
					t,
					!drawn || found[i],
					"from %v at %v, the walk misses meshlet %d",
					distance,
					lod_scale,
					i,
				)
				candidates += int(found[i])
			}
			fewest = min(fewest, candidates)
		}
	}
	testing.expectf(
		t,
		fewest < len(meshlets) / 2,
		"the walk found at least %d of %d meshlets",
		fewest,
		len(meshlets),
	)
}

@(test)
without_cluster_lod_meshlets_are_the_mesh_itself :: proc(t: ^testing.T) {
	grid, ok := cook_grid(t, "guid = 00112233445566778899aabbccddeeff\ncluster_lod = false\n")
	if !ok {
		return
	}
	triangles := 0
	for m in grid.meshlets {
		testing.expect(t, m.depth == 0 && m.error == 0 && m.parent_error == math.F32_MAX)
		triangles += int(m.triangle_count)
	}
	testing.expect_value(t, triangles, int(grid.blob.index_count / 3))
	testing.expect_value(t, format.mesh_submeshes(grid.data, grid.blob)[0].node_count, 0)
}

// The 80-byte record and whole u32 vertices that the mesh would take without short refs and the f16 sphere: its streams
// are smaller than those.
@(test)
meshlets_take_less_than_their_wide_layout :: proc(t: ^testing.T) {
	grid, ok := cook_grid(t, "guid = 00112233445566778899aabbccddeeff\n")
	if !ok {
		return
	}
	wide := 80 * len(grid.meshlets)
	for m in grid.meshlets {
		wide += 4 * int(m.vertex_count)
	}
	compact := int(grid.blob.meshlets.size) + int(grid.blob.meshlet_vertices.size)
	testing.expectf(
		t,
		compact * 10 < wide * 7,
		"the records and vertices take %d bytes, against %d in the wide layout",
		compact,
		wide,
	)
}

// A mesh over 16 bits of vertices gets them in the order that its meshlets use them, so nearly all of its meshlets still
// have short refs, and its meshlets and its indices still draw the same triangles of the same positions.
@(test)
a_large_meshs_vertices_are_in_meshlet_order :: proc(t: ^testing.T) {
	size := 260
	tree := make_tree(
		t,
		{
			{"content/grid.gltf", grid_gltf(size)},
			{
				"content/grid.gltf.meta",
				"guid = 00112233445566778899aabbccddeeff\ncluster_lod = false\n",
			},
		},
	)
	defer remove_tree(tree)
	testing.expect(t, cook(tree_options(tree), {.Model}).ok)
	guid, found := format.meta_subasset(read_meta(t, tree, "grid.gltf"), format.MESH_KIND, "Grid")
	testing.expect(t, found)
	data, blob, ok := mesh_blob(t, tree, guid)
	if !ok {
		return
	}
	testing.expectf(
		t,
		blob.vertex_count > 65535,
		"the grid has only %d vertices",
		blob.vertex_count,
	)
	testing.expect(t, .Index32 in blob.flags)
	meshlets := format.mesh_meshlets(data, blob)
	stream := slice.reinterpret([]u32, format.blob_bytes(data, blob.meshlet_vertices))
	triangles := format.blob_bytes(data, blob.meshlet_triangles)
	indices := slice.reinterpret([]u32, format.blob_bytes(data, blob.indices))
	positions := slice.reinterpret([][3]f32, format.blob_bytes(data, blob.positions))

	sorted :: proc(a, b, c: u32) -> [3]u32 {
		t := [3]u32{a, b, c}
		slice.sort(t[:])
		return t
	}
	drawn := make(map[[3]u32]int, allocator = context.temp_allocator)
	long := 0
	for m in meshlets {
		long += m.short_refs == 0 ? 1 : 0
		for k in 0 ..< int(m.triangle_count) {
			local := format.meshlet_triangle(m, triangles, k)
			corner := [3]u32 {
				format.meshlet_vertex(m, stream, int(local[0])),
				format.meshlet_vertex(m, stream, int(local[1])),
				format.meshlet_vertex(m, stream, int(local[2])),
			}
			drawn[sorted(corner.x, corner.y, corner.z)] += 1
		}
	}
	testing.expectf(
		t,
		long * 10 < len(meshlets),
		"%d of %d meshlets have long refs",
		long,
		len(meshlets),
	)

	// A renumbering that left the positions behind would stretch triangles across the grid.
	quad := 1 / f32(size)
	area: f32
	for i := 0; i + 3 <= len(indices); i += 3 {
		key := sorted(indices[i], indices[i + 1], indices[i + 2])
		testing.expect(t, drawn[key] > 0)
		drawn[key] -= 1
		a, b, c := positions[indices[i]], positions[indices[i + 1]], positions[indices[i + 2]]
		testing.expect(
			t,
			linalg.distance(a, b) < 2 * quad &&
			linalg.distance(b, c) < 2 * quad &&
			linalg.distance(c, a) < 2 * quad,
		)
		area += linalg.length(linalg.cross(b - a, c - a)) / 2
	}
	testing.expectf(t, abs(area - 1) < 0.05, "the grid's area is %v", area)
}
