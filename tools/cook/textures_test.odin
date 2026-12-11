package cook

import "base:runtime"
import "core:bytes"
import "core:c"
import "core:encoding/endian"
import "core:fmt"
import "core:hash"
import "core:math"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"

import stbi "vendor:stb/image"

import format "cinnabar:engine/asset/format"

// write_test_image writes a width x height image into the tree: a PNG of RGBA8 gradients, or an HDR file whose values
// pass 1.
@(private)
write_test_image :: proc(t: ^testing.T, tree: Tree, path: string, width, height: int) {
	if strings.has_suffix(path, ".hdr") {
		pixels := make([]f32, width * height * 3, context.temp_allocator)
		for &v, i in pixels {
			v = f32(i % 7) * 0.75
		}
		write_image(t, tree, path, hdr_encode(pixels, width, height))
	} else {
		pixels := make([]u8, width * height * 4, context.temp_allocator)
		for &v, i in pixels {
			v = u8(i * 37 % 256)
		}
		write_image(t, tree, path, png_encode(pixels, {width, height}, context.temp_allocator))
	}
}

// write_image writes an encoded image into the tree through core:os. stb's file writers open the file through the C
// runtime, with a handle that lets no other handle open the file and that passes to any process that starts while it is
// open. Other tests start DXC to cook shaders at the same time, and a DXC that gets the handle keeps the image locked
// until it exits, so a cook that reads the image before then fails.
@(private)
write_image :: proc(t: ^testing.T, tree: Tree, path: string, encoded: []byte) {
	full := fmt.tprintf("%s/content/%s", tree.dir, path)
	testing.expectf(
		t,
		len(encoded) > 0 && os.write_entire_file(full, encoded) == nil,
		"cannot write %s",
		path,
	)
}

// hdr_encode is RGB float pixels as a Radiance HDR file.
@(private = "file")
hdr_encode :: proc(pixels: []f32, width, height: int) -> []byte {
	Sink :: struct {
		out:      [dynamic]byte,
		context_: runtime.Context,
	}
	sink := Sink{make([dynamic]byte, context.temp_allocator), context}
	stbi.write_hdr_to_func(proc "c" (data: rawptr, bytes: rawptr, count: c.int) {
			sink := (^Sink)(data)
			context = sink.context_
			append(&sink.out, ..([^]byte)(bytes)[:count])
		}, &sink, c.int(width), c.int(height), 3, raw_data(pixels))
	return sink.out[:]
}

texture_blob :: proc(
	t: ^testing.T,
	tree: Tree,
	path: string,
) -> (
	data: []byte,
	blob: ^format.Texture_Blob,
	ok: bool,
) {
	data = tree_blob(t, tree, tree_guid(t, tree, path))
	blob, ok = format.texture_view(data)
	testing.expectf(t, ok, "%s did not cook into a texture blob", path)
	return
}

@(test)
a_new_textures_usage_comes_from_its_name :: proc(t: ^testing.T) {
	testing.expect_value(t, texture_usage_for("content/sky.hdr"), "hdr")
	testing.expect_value(t, texture_usage_for("content/sky.EXR"), "hdr")
	testing.expect_value(t, texture_usage_for("content/bricks_n.png"), "normal")
	testing.expect_value(t, texture_usage_for("content/bricks_Normal.png"), "normal")
	testing.expect_value(t, texture_usage_for("content/bricks_height.png"), "mask")
	testing.expect_value(t, texture_usage_for("content/island_hole.png"), "mask")
	testing.expect_value(t, texture_usage_for("content/sponza_weather.png"), "data")
	testing.expect_value(t, texture_usage_for("content/weather.png"), "color")
	testing.expect_value(t, texture_usage_for("content/bricks.png"), "color")
}

@(test)
textures_cook_by_usage_with_their_mips :: proc(t: ^testing.T) {
	tree := make_tree(t, {})
	defer remove_tree(tree)
	os.make_directory_all(fmt.tprintf("%s/content", tree.dir))
	// 18x10 is not whole blocks, so it grows to 20x12.
	write_test_image(t, tree, "albedo.png", 18, 10)
	write_test_image(t, tree, "bricks_n.png", 16, 16)
	write_test_image(t, tree, "rough_r.PNG", 8, 8)
	write_test_image(t, tree, "sky.hdr", 8, 4)
	options := tree_options(tree)

	pass := cook(options, {.Texture})
	testing.expect(t, pass.ok)
	testing.expect_value(t, pass.cooked[.Texture], 4)

	// The usage comes from the name, and stays in the .meta file.
	meta, _ := os.read_entire_file(
		fmt.tprintf("%s/content/bricks_n.png.meta", tree.dir),
		context.temp_allocator,
	)
	testing.expect(t, strings.contains(string(meta), "usage = normal"))

	if data, blob, ok := texture_blob(t, tree, "albedo.png"); ok {
		testing.expect_value(t, blob.format, format.Texture_Format.BC7_Unorm_Srgb)
		testing.expect_value(t, blob.size, [2]u32{20, 12})
		// 20x12, 10x6, 5x3, 2x1, 1x1.
		testing.expect_value(t, blob.mip_count, 5)
		testing.expect_value(t, format.blob_string(data, blob.source_path), "game/albedo.png")
	}
	if _, blob, ok := texture_blob(t, tree, "bricks_n.png"); ok {
		testing.expect_value(t, blob.format, format.Texture_Format.BC5_Unorm)
	}
	if _, blob, ok := texture_blob(t, tree, "rough_r.PNG"); ok {
		testing.expect_value(t, blob.format, format.Texture_Format.BC4_Unorm)
	}
	if _, blob, ok := texture_blob(t, tree, "sky.hdr"); ok {
		testing.expect_value(t, blob.format, format.Texture_Format.BC6H_Ufloat)
		testing.expect_value(t, blob.usage, format.Texture_Usage.HDR)
	}
	testing.expect_value(t, cook(options, {.Texture}).current[.Texture], 4)
}

// write_gray16_png writes a 16-bit grayscale PNG into the tree, which stb_image_write cannot: its zlib stream holds the
// rows in stored blocks.
@(private = "file")
write_gray16_png :: proc(
	t: ^testing.T,
	tree: Tree,
	path: string,
	width, height: int,
	values: []u16,
) {
	raw: bytes.Buffer
	bytes.buffer_init_allocator(&raw, 0, 0, context.temp_allocator)
	for y in 0 ..< height {
		bytes.buffer_write_byte(&raw, 0)
		for x in 0 ..< width {
			v := values[y * width + x]
			bytes.buffer_write(&raw, {u8(v >> 8), u8(v)})
		}
	}
	rows := bytes.buffer_to_bytes(&raw)

	be32 :: proc(b: ^bytes.Buffer, v: u32) {
		out: [4]u8
		endian.put_u32(out[:], .Big, v)
		bytes.buffer_write(b, out[:])
	}
	stream: bytes.Buffer
	bytes.buffer_init_allocator(&stream, 0, 0, context.temp_allocator)
	bytes.buffer_write(&stream, {0x78, 0x01})
	for start := 0; start == 0 || start < len(rows); start += 65535 {
		block := rows[start:min(start + 65535, len(rows))]
		last := start + len(block) >= len(rows)
		n := u16(len(block))
		bytes.buffer_write(&stream, {last ? 1 : 0, u8(n), u8(n >> 8), u8(~n), u8(~n >> 8)})
		bytes.buffer_write(&stream, block)
	}
	be32(&stream, hash.adler32(rows))

	png: bytes.Buffer
	bytes.buffer_init_allocator(&png, 0, 0, context.temp_allocator)
	bytes.buffer_write(&png, {0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'})
	chunk :: proc(png: ^bytes.Buffer, kind: string, data: []byte) {
		be32(png, u32(len(data)))
		body := make([]byte, 4 + len(data), context.temp_allocator)
		copy(body, kind)
		copy(body[4:], data)
		bytes.buffer_write(png, body)
		be32(png, hash.crc32(body))
	}
	header: [13]u8
	endian.put_u32(header[0:], .Big, u32(width))
	endian.put_u32(header[4:], .Big, u32(height))
	header[8] = 16 // Bit depth; color type 0 is gray.
	chunk(&png, "IHDR", header[:])
	chunk(&png, "IDAT", bytes.buffer_to_bytes(&stream))
	chunk(&png, "IEND", nil)
	testing.expect(
		t,
		os.write_entire_file(
			fmt.tprintf("%s/content/%s", tree.dir, path),
			bytes.buffer_to_bytes(&png),
		) ==
		nil,
	)
}

@(test)
height_textures_cook_16_bit_pngs_to_r16 :: proc(t: ^testing.T) {
	tree := make_tree(
		t,
		{
			{
				"content/ground_height.png.meta",
				"guid = 0f1e2d3c4b5a69788796a5b4c3d2e1f0\nusage = height\n",
			},
		},
	)
	defer remove_tree(tree)
	WIDTH :: 6
	HEIGHT :: 5
	// Steps of 37 are finer than 1/255, so an 8-bit decode or format would merge them.
	values: [WIDTH * HEIGHT]u16
	for &v, i in values {
		v = u16(20000 + i * 37)
	}
	write_gray16_png(t, tree, "ground_height.png", WIDTH, HEIGHT, values[:])

	testing.expect(t, cook(tree_options(tree), {.Texture}).ok)
	if data, blob, ok := texture_blob(t, tree, "ground_height.png"); ok {
		testing.expect_value(t, blob.format, format.Texture_Format.R16_Unorm)
		testing.expect_value(t, blob.usage, format.Texture_Usage.Height)
		// Not padded to 4x4 blocks, and the full chain.
		testing.expect_value(t, blob.size, [2]u32{WIDTH, HEIGHT})
		testing.expect_value(t, blob.mip_count, 3)
		mips := format.blob_bytes(data, blob.mips)
		testing.expect_value(t, len(mips), (6 * 5 + 3 * 2 + 1 * 1) * 2)
		for v, i in values {
			got, _ := endian.get_u16(mips[i * 2:], .Little)
			testing.expectf(t, got == v, "texel %d is %d, not %d", i, got, v)
		}
	}
}

@(test)
texture_settings_size_and_store_textures :: proc(t: ^testing.T) {
	tree := make_tree(
		t,
		{
			{
				"content/ui.png.meta",
				"guid = 00112233445566778899aabbccddeeff\nusage = data\nmax_size = 256\n" +
				NO_MIPS,
			},
		},
	)
	defer remove_tree(tree)
	write_test_image(t, tree, "ui.png", 600, 300)

	testing.expect(t, cook(tree_options(tree), {.Texture}).ok)
	if data, blob, ok := texture_blob(t, tree, "ui.png"); ok {
		// Halved twice to fit 256, not compressed, and one mip.
		testing.expect_value(t, blob.format, format.Texture_Format.RGBA8_Unorm)
		testing.expect_value(t, blob.size, [2]u32{150, 75})
		testing.expect_value(t, blob.mip_count, 1)
		testing.expect_value(t, len(format.blob_bytes(data, blob.mips)), 150 * 75 * 4)
	}
}

@(test)
a_texture_that_does_not_decode_fails :: proc(t: ^testing.T) {
	tree := make_tree(t, {{"content/broken.png", "not a png"}})
	defer remove_tree(tree)
	errors: Errors
	context.logger = capture_errors(&errors)
	defer release_errors(&errors)
	testing.expect(t, !cook(tree_options(tree), {.Texture}).ok)
	expect_error(t, &errors, "broken.png: cannot decode")
}

@(test)
resampling_keeps_flat_images_flat :: proc(t: ^testing.T) {
	image := Image{6, 4, make([][4]f32, 24, context.temp_allocator)}
	for &p in image.pixels {
		p = {0.25, 0.5, 0.75, 1}
	}
	for wrap in format.Texture_Wrap {
		for size in ([][2]int{{3, 2}, {12, 8}, {1, 1}}) {
			resized := resample(image, size.x, size.y, wrap)
			for p in resized.pixels {
				testing.expectf(
					t,
					abs(p.g - 0.5) < 1e-4,
					"a flat image changed when resized to %v",
					size,
				)
			}
		}
	}
}

// write_foliage_image writes a PNG that a masked material's foliage might read: each texel is fully set or clear, as a
// seeded hash against a density that rises across the image, so filtered alpha approaches the density and little of it
// stays above 0.5. The density's slant keeps whole columns of texels from crossing a cutoff together in small mips.
@(private = "file")
write_foliage_image :: proc(t: ^testing.T, tree: Tree, path: string, size: int) {
	pixels := make([][4]u8, size * size, context.temp_allocator)
	state := u32(2166136261)
	for &p, i in pixels {
		state = state * 1664525 + 1013904223
		x, y := f32(i % size) / f32(size), f32(i / size) / f32(size)
		set := f32(state >> 8) / f32(1 << 24) < 0.55 * (0.7 * x + 0.3 * y)
		p = {40, 120, 30, set ? 255 : 0}
	}
	write_image(
		t,
		tree,
		path,
		png_encode(mem.slice_to_bytes(pixels), {size, size}, context.temp_allocator),
	)
}

// mip_coverages decodes a cooked color texture's mips, and gives the coverage of each at a cutoff, to the last mip that
// is at least 16 texels wide, where a texel's share of the mip is small beside a test's tolerance.
@(private = "file")
mip_coverages :: proc(
	t: ^testing.T,
	data: []byte,
	blob: ^format.Texture_Blob,
	cutoff: f32,
) -> []f32 {
	coverages := make([dynamic]f32, context.temp_allocator)
	mips := format.blob_bytes(data, blob.mips)
	width, height := blob.size.x, blob.size.y
	offset := 0
	for _ in 0 ..< blob.mip_count {
		if width < 16 {
			break
		}
		decoded := make([][4]u8, int(width * height), context.temp_allocator)
		testing.expect_value(
			t,
			cn_decompress(.BC7, raw_data(mips[offset:]), width, height, raw_data(decoded)),
			0,
		)
		covered := 0
		for p in decoded {
			if f32(p.a) / 255 >= cutoff {
				covered += 1
			}
		}
		append(&coverages, f32(covered) / f32(len(decoded)))
		offset += format.texture_mip_size(blob.format, width, height)
		width, height = max(width / 2, 1), max(height / 2, 1)
	}
	return coverages[:]
}

@(test)
alpha_coverage_holds_down_the_mips_with_the_setting_on :: proc(t: ^testing.T) {
	tree := make_tree(
		t,
		{
			{
				"content/off.png.meta",
				"guid = 00112233445566778899aabbccddee00\nusage = color\n[streaming]\nvirtual = false\n",
			},
			{
				"content/on.png.meta",
				"guid = 00112233445566778899aabbccddee01\nusage = color\nalpha_coverage = true\n[streaming]\nvirtual = false\n",
			},
			{
				"content/low.png.meta",
				"guid = 00112233445566778899aabbccddee02\nusage = color\nalpha_coverage = true\nalpha_cutoff = 0.25\n[streaming]\nvirtual = false\n",
			},
		},
	)
	defer remove_tree(tree)
	cases := []struct {
		name:   string,
		cutoff: f32,
		kept:   bool,
	}{{"off", 0.5, false}, {"on", 0.5, true}, {"low", 0.25, true}}
	for test in cases {
		write_foliage_image(t, tree, fmt.tprintf("%s.png", test.name), 256)
	}
	testing.expect(t, cook(tree_options(tree), {.Texture}).ok)

	for test in cases {
		data, blob, ok := texture_blob(t, tree, fmt.tprintf("%s.png", test.name))
		if !ok {
			continue
		}
		coverages := mip_coverages(t, data, blob, test.cutoff)
		// 256 to 16.
		testing.expect_value(t, len(coverages), 5)
		first, last := coverages[0], coverages[len(coverages) - 1]
		testing.expectf(t, first > 0.1, "%s: mip 0's coverage is %v", test.name, first)
		if test.kept {
			for coverage, mip in coverages {
				testing.expectf(
					t,
					abs(coverage - first) <= 0.02,
					"%s: mip %d covers %v, and mip 0 %v",
					test.name,
					mip,
					coverage,
					first,
				)
			}
		} else {
			testing.expectf(
				t,
				last < first / 2,
				"%s: the last mip covers %v, and mip 0 %v",
				test.name,
				last,
				first,
			)
		}
	}
}

@(test)
the_coverage_search_finds_the_scale :: proc(t: ^testing.T) {
	// A ramp of alpha from 0 to 0.5: half of its texels reach 0.25, and at a scale of 2, half reach 0.5.
	ramp := Image{256, 1, make([][4]f32, 256, context.temp_allocator)}
	for &p, i in ramp.pixels {
		p = {0, 0, 0, f32(i) / 512}
	}
	scale := alpha_coverage_scale(ramp, 0.5, 0.5)
	testing.expectf(
		t,
		abs(alpha_coverage(ramp, 0.5, scale) - 0.5) <= 1.0 / 256,
		"a scale of %v covers %v",
		scale,
		alpha_coverage(ramp, 0.5, scale),
	)
	testing.expectf(t, abs(scale - 2) < 0.05, "the scale is %v", scale)

	// An opaque image already has its coverage, so its alpha stays.
	opaque := Image{4, 4, make([][4]f32, 16, context.temp_allocator)}
	for &p in opaque.pixels {
		p = {0, 0, 0, 1}
	}
	testing.expect_value(t, alpha_coverage_scale(opaque, 0.5, 1), 1)

	testing.expect_value(t, scale_alpha(ramp, 4).pixels[255].a, 1)
}

@(test)
alpha_coverage_is_only_for_color_textures :: proc(t: ^testing.T) {
	a := Asset_Source {
		meta = {
			settings = {{"usage", "mask"}, {"alpha_coverage", "true"}, {"alpha_cutoff", "0.25"}},
		},
	}
	testing.expect_value(t, texture_cook_of(a).coverage_cutoff, 0)
	a.meta.settings[0].value = "color"
	testing.expect_value(t, texture_cook_of(a).coverage_cutoff, 0.25)
}

@(test)
alpha_coverage_settings_are_in_the_key_and_checked :: proc(t: ^testing.T) {
	META :: "guid = 00112233445566778899aabbccddeeff\nusage = color\n"
	tree := make_tree(t, {{"content/leaf.png.meta", META}})
	defer remove_tree(tree)
	write_test_image(t, tree, "leaf.png", 16, 16)
	options := tree_options(tree)
	testing.expect_value(t, cook(options, {.Texture}).cooked[.Texture], 1)

	meta_path := fmt.tprintf("%s/content/leaf.png.meta", tree.dir)
	testing.expect(
		t,
		os.write_entire_file(
			meta_path,
			transmute([]byte)string(META + "alpha_coverage = true\n"),
		) ==
		nil,
	)
	testing.expect_value(t, cook(options, {.Texture}).cooked[.Texture], 1)

	errors: Errors
	context.logger = capture_errors(&errors)
	defer release_errors(&errors)
	testing.expect(
		t,
		os.write_entire_file(meta_path, transmute([]byte)string(META + "alpha_cutoff = 2\n")) ==
		nil,
	)
	testing.expect(t, !cook(options, {.Texture}).ok)
	expect_error(t, &errors, "alpha_cutoff must be")
}

// A distinct color for each of a cube's faces, in the order of its layers.
@(private = "file")
FACE_COLORS := [6][4]u8 {
	{255, 0, 0, 255},
	{0, 255, 255, 255},
	{0, 255, 0, 255},
	{255, 0, 255, 255},
	{0, 0, 255, 255},
	{255, 255, 0, 255},
}

// A .meta file of a texture that keeps its values and its one mip, so a test reads its blob's texels as they are: its
// usage, then the section that turns its mips off. A section lasts to the end of the file, so other settings go
// between the two.
@(private = "file")
RAW_USAGE :: "usage = data\n"
@(private = "file")
NO_MIPS :: "[mip_map]\nenabled = false\n"
@(private = "file")
RAW_SETTINGS :: RAW_USAGE + NO_MIPS

@(private = "file")
write_pixels :: proc(
	t: ^testing.T,
	tree: Tree,
	path: string,
	width, height: int,
	pixels: [][4]u8,
) {
	write_image(
		t,
		tree,
		path,
		png_encode(mem.slice_to_bytes(pixels), {width, height}, context.temp_allocator),
	)
}

@(private = "file")
write_flat :: proc(t: ^testing.T, tree: Tree, path: string, width, height: int, color: [4]u8) {
	pixels := make([][4]u8, width * height, context.temp_allocator)
	for &p in pixels {
		p = color
	}
	write_pixels(t, tree, path, width, height, pixels)
}

// write_cross writes a cross of faces of a size, each flat in its face's color but for a gray top-left texel, in cells
// given by the layer order.
@(private = "file")
write_cross :: proc(
	t: ^testing.T,
	tree: Tree,
	path: string,
	size, across, down: int,
	cells: [6][2]int,
	marks: [6][2]int,
) {
	pixels := make([][4]u8, size * across * size * down, context.temp_allocator)
	for cell, face in cells {
		for y in 0 ..< size {
			for x in 0 ..< size {
				pixels[(cell.y * size + y) * size * across + cell.x * size + x] = FACE_COLORS[face]
			}
		}
		mark := marks[face]
		pixels[(cell.y * size + mark.y) * size * across + cell.x * size + mark.x] = {
			128,
			128,
			128,
			255,
		}
	}
	write_pixels(t, tree, path, size * across, size * down, pixels)
}

// layer_pixels is the texels of a raw texture's layer, one mip each.
@(private = "file")
layer_pixels :: proc(data: []byte, blob: ^format.Texture_Blob, layer: int) -> [][4]u8 {
	bytes := format.blob_bytes(data, blob.mips)
	size := int(blob.size.x * blob.size.y) * 4
	return mem.slice_data_cast([][4]u8, bytes[layer * size:][:size])
}

@(test)
a_cross_cooks_into_a_cube_with_its_faces_in_place :: proc(t: ^testing.T) {
	META :: RAW_USAGE + "layout = cube_cross\n" + NO_MIPS
	tree := make_tree(
		t,
		{
			{"content/across.png.meta", "guid = 00112233445566778899aabbccddee10\n" + META},
			{"content/down.png.meta", "guid = 00112233445566778899aabbccddee11\n" + META},
		},
	)
	defer remove_tree(tree)
	SIZE :: 4
	top_left := [6][2]int{}
	// +x, -x, +y, -y, +z, -z. In the vertical cross, -z is below -y, turned by half a turn, so the texel that ends at its
	// top left starts at its bottom right.
	write_cross(
		t,
		tree,
		"across.png",
		SIZE,
		4,
		3,
		{{2, 1}, {0, 1}, {1, 0}, {1, 2}, {1, 1}, {3, 1}},
		top_left,
	)
	turned := top_left
	turned[5] = {SIZE - 1, SIZE - 1}
	write_cross(
		t,
		tree,
		"down.png",
		SIZE,
		3,
		4,
		{{2, 1}, {0, 1}, {1, 0}, {1, 2}, {1, 1}, {1, 3}},
		turned,
	)
	testing.expect(t, cook(tree_options(tree), {.Texture}).ok)

	for name in ([]string{"across.png", "down.png"}) {
		data, blob, ok := texture_blob(t, tree, name)
		if !ok {
			continue
		}
		testing.expect_value(t, blob.dimension, format.Texture_Dimension.Cube)
		testing.expect_value(t, blob.layer_count, 6)
		testing.expect_value(t, blob.size, [2]u32{SIZE, SIZE})
		for color, face in FACE_COLORS {
			pixels := layer_pixels(data, blob, face)
			testing.expectf(
				t,
				pixels[0] == {128, 128, 128, 255},
				"%s: face %d's top-left texel is %v",
				name,
				face,
				pixels[0],
			)
			testing.expectf(
				t,
				pixels[len(pixels) - 1] == color,
				"%s: face %d's last texel is %v",
				name,
				face,
				pixels[len(pixels) - 1],
			)
		}
	}
}

@(test)
a_cross_of_the_wrong_shape_fails :: proc(t: ^testing.T) {
	tree := make_tree(
		t,
		{
			{
				"content/square.png.meta",
				"guid = 00112233445566778899aabbccddee12\n" +
				RAW_USAGE +
				"layout = cube_cross\n" +
				NO_MIPS,
			},
		},
	)
	defer remove_tree(tree)
	write_flat(t, tree, "square.png", 8, 8, {0, 0, 0, 255})
	errors: Errors
	context.logger = capture_errors(&errors)
	defer release_errors(&errors)
	testing.expect(t, !cook(tree_options(tree), {.Texture}).ok)
	expect_error(t, &errors, "a cross is 4 faces across")
}

@(test)
an_equirectangular_image_cooks_into_a_cube_as_the_sky_maps_it :: proc(t: ^testing.T) {
	tree := make_tree(
		t,
		{
			{
				"content/sky.png.meta",
				"guid = 00112233445566778899aabbccddee13\n" +
				RAW_USAGE +
				"layout = cube_equirect\n" +
				NO_MIPS,
			},
		},
	)
	defer remove_tree(tree)
	// Each texel in the color of the axis nearest to its direction, by texture_direction in sky_texture.hlsli.
	WIDTH, HEIGHT :: 128, 64
	pixels := make([][4]u8, WIDTH * HEIGHT, context.temp_allocator)
	for &p, i in pixels {
		azimuth := ((f32(i % WIDTH) + 0.5) / WIDTH - 0.5) * 2 * math.PI
		polar := (f32(i / WIDTH) + 0.5) / HEIGHT * math.PI
		d := [3]f32 {
			math.sin(polar) * math.sin(azimuth),
			math.cos(polar),
			math.sin(polar) * math.cos(azimuth),
		}
		axis := 0
		for k in 1 ..< 3 {
			if abs(d[k]) > abs(d[axis]) {
				axis = k
			}
		}
		p = FACE_COLORS[axis * 2 + (d[axis] < 0 ? 1 : 0)]
	}
	write_pixels(t, tree, "sky.png", WIDTH, HEIGHT, pixels)
	testing.expect(t, cook(tree_options(tree), {.Texture}).ok)

	data, blob, ok := texture_blob(t, tree, "sky.png")
	if !ok {
		return
	}
	testing.expect_value(t, blob.dimension, format.Texture_Dimension.Cube)
	testing.expect_value(t, blob.layer_count, 6)
	// A quarter of its width.
	testing.expect_value(t, blob.size, [2]u32{32, 32})
	for color, face in FACE_COLORS {
		middle := layer_pixels(data, blob, face)[16 * 32 + 16]
		testing.expectf(t, middle == color, "face %d's middle is %v, not %v", face, middle, color)
	}
}

@(test)
an_equirectangular_image_is_twice_as_wide_as_it_is_tall :: proc(t: ^testing.T) {
	tree := make_tree(
		t,
		{
			{
				"content/sky.png.meta",
				"guid = 00112233445566778899aabbccddee14\n" +
				RAW_USAGE +
				"layout = cube_equirect\n" +
				NO_MIPS,
			},
		},
	)
	defer remove_tree(tree)
	write_flat(t, tree, "sky.png", 8, 8, {0, 0, 0, 255})
	errors: Errors
	context.logger = capture_errors(&errors)
	defer release_errors(&errors)
	testing.expect(t, !cook(tree_options(tree), {.Texture}).ok)
	expect_error(t, &errors, "twice as wide")
}

@(test)
a_strip_cooks_into_an_array :: proc(t: ^testing.T) {
	tree := make_tree(
		t,
		{
			{
				"content/strip.png.meta",
				"guid = 00112233445566778899aabbccddee15\n" +
				RAW_USAGE +
				"layout = array_strip\n" +
				NO_MIPS,
			},
			{
				"content/uneven.png.meta",
				"guid = 00112233445566778899aabbccddee16\n" +
				RAW_USAGE +
				"layout = array_strip\n" +
				NO_MIPS,
			},
		},
	)
	defer remove_tree(tree)
	pixels := make([][4]u8, 4 * 12, context.temp_allocator)
	for &p, i in pixels {
		p = FACE_COLORS[i / (4 * 4)]
	}
	write_pixels(t, tree, "strip.png", 4, 12, pixels)
	write_flat(t, tree, "uneven.png", 4, 10, {0, 0, 0, 255})
	errors: Errors
	context.logger = capture_errors(&errors)
	defer release_errors(&errors)
	testing.expect(t, !cook(tree_options(tree), {.Texture}).ok)
	expect_error(t, &errors, "a strip is square layers")

	data, blob, ok := texture_blob(t, tree, "strip.png")
	if !ok {
		return
	}
	testing.expect_value(t, blob.dimension, format.Texture_Dimension.D2_Array)
	testing.expect_value(t, blob.layer_count, 3)
	testing.expect_value(t, blob.size, [2]u32{4, 4})
	for layer in 0 ..< 3 {
		testing.expect_value(t, layer_pixels(data, blob, layer)[5], FACE_COLORS[layer])
	}
}

// set_face_tree is a tree with six flat images, one for each of a cube's faces, of GUIDs that end in 0 to 5, and the
// text of a .texture_set that names them.
@(private = "file")
SET_GUIDS := [6]string {
	"aabbccddeeff00112233445566778800",
	"aabbccddeeff00112233445566778801",
	"aabbccddeeff00112233445566778802",
	"aabbccddeeff00112233445566778803",
	"aabbccddeeff00112233445566778804",
	"aabbccddeeff00112233445566778805",
}
@(private = "file")
SET_GUID :: "guid = aabbccddeeff00112233445566778810\n"
@(private = "file")
SET_META :: SET_GUID + RAW_SETTINGS
@(private = "file")
CUBE_SET :: "# The faces.\npx = $aabbccddeeff00112233445566778800\nnx = $aabbccddeeff00112233445566778801\npy = $aabbccddeeff00112233445566778802\nny = $aabbccddeeff00112233445566778803\n\npz = $aabbccddeeff00112233445566778804\nnz = $aabbccddeeff00112233445566778805\n"

@(private = "file")
write_set_images :: proc(t: ^testing.T, tree: Tree, child_settings: string, size := 4) {
	for guid, i in SET_GUIDS {
		name := fmt.tprintf("face%d.png", i)
		testing.expect(
			t,
			os.write_entire_file(
				fmt.tprintf("%s/content/%s.meta", tree.dir, name),
				transmute([]byte)fmt.tprintf("guid = %s\n%s", guid, child_settings),
			) ==
			nil,
		)
		write_flat(t, tree, name, size, size, FACE_COLORS[i])
	}
}

@(test)
a_texture_set_cooks_the_images_that_it_names :: proc(t: ^testing.T) {
	tree := make_tree(
		t,
		{
			{"content/sky.texture_set", CUBE_SET},
			{"content/sky.texture_set.meta", SET_META},
			{
				"content/row.texture_set",
				"layer = $aabbccddeeff00112233445566778802\nlayer = $aabbccddeeff00112233445566778800\n",
			},
			{
				"content/row.texture_set.meta",
				"guid = aabbccddeeff00112233445566778811\nusage = data\n",
			},
		},
	)
	defer remove_tree(tree)
	write_set_images(t, tree, "usage = data\n")
	options := tree_options(tree)
	pass := cook(options, {.Texture})
	testing.expect(t, pass.ok)
	// The six images, which are textures of their own, and the two sets.
	testing.expect_value(t, pass.cooked[.Texture], 8)

	data, blob, ok := texture_blob(t, tree, "sky.texture_set")
	if ok {
		testing.expect_value(t, blob.dimension, format.Texture_Dimension.Cube)
		testing.expect_value(t, blob.layer_count, 6)
		testing.expect_value(t, blob.size, [2]u32{4, 4})
		testing.expect_value(t, format.blob_string(data, blob.source_path), "game/sky.texture_set")
		for color, face in FACE_COLORS {
			testing.expect_value(t, layer_pixels(data, blob, face)[0], color)
		}
	}
	// Each layer has a whole chain of its own: 4x4, 2x2 and 1x1.
	data, blob, ok = texture_blob(t, tree, "row.texture_set")
	if ok {
		testing.expect_value(t, blob.dimension, format.Texture_Dimension.D2_Array)
		testing.expect_value(t, blob.layer_count, 2)
		testing.expect_value(t, blob.mip_count, 3)
		chain := format.texture_chain_size(.RGBA8_Unorm, {4, 4}, 3)
		testing.expect_value(t, chain, (16 + 4 + 1) * 4)
		bytes := format.blob_bytes(data, blob.mips)
		testing.expect_value(t, len(bytes), chain * 2)
		for color, layer in ([2][4]u8{FACE_COLORS[2], FACE_COLORS[0]}) {
			pixels := mem.slice_data_cast([][4]u8, bytes[layer * chain:][:chain])
			for offset in ([]int{0, 16, 20}) {
				testing.expectf(
					t,
					pixels[offset] == color,
					"layer %d at texel %d is %v",
					layer,
					offset,
					pixels[offset],
				)
			}
		}
	}

	// The index says what a set depends on.
	for a in pass.assets {
		if strings.has_suffix(a.path, "row.texture_set") {
			testing.expect_value(t, len(a.dependencies), 2)
		}
	}

	testing.expect_value(t, cook(options, {.Texture}).cooked[.Texture], 0)
	// A new image cooks itself and the sets that name it: face0 is in both.
	write_flat(t, tree, "face0.png", 4, 4, {9, 9, 9, 255})
	testing.expect_value(t, cook(options, {.Texture}).cooked[.Texture], 3)
	data, blob, ok = texture_blob(t, tree, "sky.texture_set")
	if ok {
		testing.expect_value(t, layer_pixels(data, blob, 0)[0], [4]u8{9, 9, 9, 255})
	}
	// An image's settings are not the set's, so they do not cook it again.
	face := fmt.tprintf("%s/content/face1.png.meta", tree.dir)
	testing.expect(
		t,
		os.write_entire_file(
			face,
			transmute([]byte)fmt.tprintf(
				"guid = %s\nusage = data\nmax_size = 256\n",
				SET_GUIDS[1],
			),
		) ==
		nil,
	)
	testing.expect_value(t, cook(options, {.Texture}).cooked[.Texture], 1)
}

@(test)
a_set_of_hdr_images_is_bc6h_with_a_chain_for_each_face :: proc(t: ^testing.T) {
	tree := make_tree(
		t,
		{
			{
				"content/sky.hdr.meta",
				"guid = 00112233445566778899aabbccddee17\nusage = hdr\nlayout = cube_cross\n",
			},
		},
	)
	defer remove_tree(tree)
	write_test_image(t, tree, "sky.hdr", 32, 24)
	testing.expect(t, cook(tree_options(tree), {.Texture}).ok)
	if data, blob, ok := texture_blob(t, tree, "sky.hdr"); ok {
		testing.expect_value(t, blob.format, format.Texture_Format.BC6H_Ufloat)
		testing.expect_value(t, blob.dimension, format.Texture_Dimension.Cube)
		testing.expect_value(t, blob.mip_count, 4)
		testing.expect_value(
			t,
			len(format.blob_bytes(data, blob.mips)),
			format.texture_chain_size(.BC6H_Ufloat, {8, 8}, 4) * 6,
		)
	}
}

@(test)
a_bad_texture_set_says_what_is_wrong :: proc(t: ^testing.T) {
	LAYER :: "layer = $aabbccddeeff00112233445566778800\n"
	cases := []struct {
		text, meta, error: string,
	} {
		{CUBE_SET + LAYER, "", "has both a cube's faces and an array's layers"},
		{"px = $aabbccddeeff00112233445566778800\n", "", "has no nx"},
		{"# Nothing.\n", "", "names no images"},
		{"up = $aabbccddeeff00112233445566778800\n", "", "unknown key \"up\""},
		{"layer\n", "", "needs `key = $guid`"},
		{"layer = aabbccddeeff00112233445566778800\n", "", "GUID after $"},
		{"layer = $aabb\n", "", "32 hex digits"},
		{"layer = $00000000000000000000000000000abc\n", "", "no asset has the GUID"},
		{"layer = $aabbccddeeff00112233445566778810\n", "", "is not an image"},
		{
			"px = $aabbccddeeff00112233445566778800\npx = $aabbccddeeff00112233445566778800\n",
			"",
			"has px twice",
		},
		{LAYER, "layout = cube_cross\n", "layout is for one image"},
		{LAYER, "standalone = false\n", "standalone cannot be false"},
	}
	for test in cases {
		tree := make_tree(
			t,
			{
				{"content/set.texture_set", test.text},
				{
					"content/set.texture_set.meta",
					fmt.tprintf("%s%s%s%s", SET_GUID, RAW_USAGE, test.meta, NO_MIPS),
				},
			},
		)
		defer remove_tree(tree)
		write_set_images(t, tree, "usage = data\n")
		errors: Errors
		context.logger = capture_errors(&errors)
		defer release_errors(&errors)
		testing.expectf(t, !cook(tree_options(tree), {.Texture}).ok, "%q cooked", test.text)
		expect_error(t, &errors, test.error)
	}
}

@(test)
a_set_takes_plain_images_of_one_size :: proc(t: ^testing.T) {
	// One image of another size.
	{
		tree := make_tree(
			t,
			{{"content/sky.texture_set", CUBE_SET}, {"content/sky.texture_set.meta", SET_META}},
		)
		defer remove_tree(tree)
		write_set_images(t, tree, "usage = data\n")
		write_flat(t, tree, "face3.png", 8, 8, {0, 0, 0, 255})
		errors: Errors
		context.logger = capture_errors(&errors)
		defer release_errors(&errors)
		testing.expect(t, !cook(tree_options(tree), {.Texture}).ok)
		expect_error(t, &errors, "a set's images are one size")
	}
	// Faces that are not square. An array's layers can be any one size.
	{
		tree := make_tree(
			t,
			{
				{"content/sky.texture_set", CUBE_SET},
				{"content/sky.texture_set.meta", SET_META},
				{"content/row.texture_set", "layer = $aabbccddeeff00112233445566778800\n"},
				{
					"content/row.texture_set.meta",
					"guid = aabbccddeeff00112233445566778811\n" + RAW_SETTINGS,
				},
			},
		)
		defer remove_tree(tree)
		write_set_images(t, tree, "usage = data\n")
		for i in 0 ..< 6 {
			write_flat(t, tree, fmt.tprintf("face%d.png", i), 8, 4, FACE_COLORS[i])
		}
		errors: Errors
		context.logger = capture_errors(&errors)
		defer release_errors(&errors)
		testing.expect(t, !cook(tree_options(tree), {.Texture}).ok)
		expect_error(t, &errors, "a cube's faces are square")
		if _, blob, ok := texture_blob(t, tree, "row.texture_set"); ok {
			testing.expect_value(t, blob.size, [2]u32{8, 4})
		}
	}
	// An image that is laid out as layers of its own.
	{
		tree := make_tree(
			t,
			{
				{"content/row.texture_set", "layer = $aabbccddeeff00112233445566778812\n"},
				{"content/row.texture_set.meta", SET_META},
				{
					"content/strip.png.meta",
					"guid = aabbccddeeff00112233445566778812\nusage = data\nlayout = array_strip\n",
				},
			},
		)
		defer remove_tree(tree)
		write_flat(t, tree, "strip.png", 4, 8, {0, 0, 0, 255})
		errors: Errors
		context.logger = capture_errors(&errors)
		defer release_errors(&errors)
		testing.expect(t, !cook(tree_options(tree), {.Texture}).ok)
		expect_error(t, &errors, "a set's image is one layer")
	}
}

@(test)
an_image_whose_usage_is_not_its_sets_is_a_warning :: proc(t: ^testing.T) {
	tree := make_tree(
		t,
		{{"content/sky.texture_set", CUBE_SET}, {"content/sky.texture_set.meta", SET_META}},
	)
	defer remove_tree(tree)
	write_set_images(t, tree, "usage = hdr\n")
	pass := cook(tree_options(tree), {.Texture}, log_problems = false)
	testing.expect(t, pass.ok)
	expect_warning(t, pass, "has the usage hdr, and this set cooks it as data")
}

@(private = "file")
expect_warning :: proc(t: ^testing.T, pass: Pass, fragment: string, loc := #caller_location) {
	for p in pass.problems.list {
		if !p.error && strings.contains(p.text, fragment) {
			return
		}
	}
	testing.expectf(
		t,
		false,
		"no warning contains %q: %v",
		fragment,
		pass.problems.list,
		loc = loc,
	)
}

@(test)
an_image_that_is_not_standalone_cooks_only_in_its_set :: proc(t: ^testing.T) {
	tree := make_tree(
		t,
		{{"content/sky.texture_set", CUBE_SET}, {"content/sky.texture_set.meta", SET_META}},
	)
	defer remove_tree(tree)
	write_set_images(t, tree, "usage = data\n")
	options := tree_options(tree)
	// Six images and the set, with a blob each.
	testing.expect_value(t, cook(options, {.Texture}).cooked[.Texture], 7)
	blob_of :: proc(tree: Tree, guid_text: string) -> string {
		return fmt.tprintf("%s/cache/%s.blob", tree.dir, guid_text)
	}
	testing.expect(t, os.exists(blob_of(tree, SET_GUIDS[0])))

	// Turning it off deletes the image's blobs, so that none can keep drawing, and the set does not cook again.
	write_set_images(t, tree, "usage = data\nstandalone = false\n")
	pass := cook(options, {.Texture})
	testing.expect(t, pass.ok)
	testing.expect_value(t, pass.cooked[.Texture], 0)
	// The set, and the six images, which have nothing to cook.
	testing.expect_value(t, pass.current[.Texture], 7)
	for guid in SET_GUIDS {
		testing.expectf(t, !os.exists(blob_of(tree, guid)), "%s kept its blob", guid)
	}
	for a in pass.assets {
		if strings.has_suffix(a.path, ".png") {
			testing.expect_value(t, a.size, [2]u32{})
			testing.expect_value(t, a.result, Asset_Result.Current)
		}
	}
	if data, blob, ok := texture_blob(t, tree, "sky.texture_set"); ok {
		testing.expect_value(t, layer_pixels(data, blob, 2)[0], FACE_COLORS[2])
	}

	// The set still sees its images change.
	write_flat(t, tree, "face2.png", 4, 4, {7, 7, 7, 255})
	testing.expect_value(t, cook(options, {.Texture}).cooked[.Texture], 1)
	if data, blob, ok := texture_blob(t, tree, "sky.texture_set"); ok {
		testing.expect_value(t, layer_pixels(data, blob, 2)[0], [4]u8{7, 7, 7, 255})
	}

	// Turning it on again cooks the images.
	write_set_images(t, tree, "usage = data\nstandalone = true\n")
	testing.expect_value(t, cook(options, {.Texture}).cooked[.Texture], 7)
	testing.expect(t, os.exists(blob_of(tree, SET_GUIDS[0])))
}

@(test)
an_image_that_is_not_standalone_and_in_no_set_is_a_warning :: proc(t: ^testing.T) {
	tree := make_tree(
		t,
		{
			{
				"content/lost.png.meta",
				"guid = 00112233445566778899aabbccddee18\nstandalone = false\n",
			},
		},
	)
	defer remove_tree(tree)
	write_flat(t, tree, "lost.png", 4, 4, {0, 0, 0, 255})
	pass := cook(tree_options(tree), {.Texture}, log_problems = false)
	testing.expect(t, pass.ok)
	testing.expect_value(t, pass.cooked[.Texture], 0)
	expect_warning(t, pass, "no .texture_set or .sprite_sheet names it")
}

@(test)
compressed_mips_decode_close_to_their_source :: proc(t: ^testing.T) {
	// A smooth image, as most textures are, in values from 0.1 to 0.9.
	width, height :: 16, 8
	image := Image{width, height, make([][4]f32, width * height, context.temp_allocator)}
	for &p, i in image.pixels {
		x, y := f32(i % width) / width, f32(i / width) / height
		p = {0.1 + 0.8 * x, 0.1 + 0.8 * y, 0.5, 1}
	}
	cases := []struct {
		usage:      format.Texture_Usage,
		compressed: Compressed_Format,
		// The channels that the format keeps, and how far a decoded one may be from its source, out of 255.
		channels:   int,
		tolerance:  int,
	}{{.Color, .BC7, 3, 8}, {.Normal, .BC5, 2, 8}, {.Mask, .BC4, 1, 8}}
	for test in cases {
		source := image
		if test.usage == .Normal {
			source = Image{width, height, make([][4]f32, width * height, context.temp_allocator)}
			for p, i in image.pixels {
				source.pixels[i] = {p.x * 2 - 1, p.y * 2 - 1, 0, 1}
			}
		}
		block := format.texture_mip_size(texture_format_of(test.usage), width, height)
		encoded := make([]byte, block, context.temp_allocator)
		testing.expect(t, encode_mip(source, test.usage, DEV_TEXTURE_QUALITY, encoded))
		decoded := make([][4]u8, width * height, context.temp_allocator)
		testing.expect_value(
			t,
			cn_decompress(test.compressed, raw_data(encoded), width, height, raw_data(decoded)),
			0,
		)
		worst := 0
		for p, i in image.pixels {
			for ch in 0 ..< test.channels {
				want := p[ch]
				if test.usage == .Color {
					want = linear_to_srgb(want)
				}
				worst = max(worst, abs(int(decoded[i][ch]) - int(want * 255 + 0.5)))
			}
		}
		testing.expectf(
			t,
			worst <= test.tolerance,
			"%v decodes %d away from its source",
			test.usage,
			worst,
		)
	}

	// BC6H interpolates the endpoints' half-float bits, which are close to logarithmic, so a block that reaches 0 has
	// coarse steps in between. These values stay within one order of magnitude of each other in every block.
	hdr := Image{width, height, make([][4]f32, width * height, context.temp_allocator)}
	for &p, i in hdr.pixels {
		p = {1 + f32(i % width) * 0.5, 4, 0.5, 1}
	}
	encoded := make(
		[]byte,
		format.texture_mip_size(.BC6H_Ufloat, width, height),
		context.temp_allocator,
	)
	testing.expect(t, encode_mip(hdr, .HDR, DEV_TEXTURE_QUALITY, encoded))
	decoded := make([][4]f16, width * height, context.temp_allocator)
	testing.expect_value(
		t,
		cn_decompress(.BC6H, raw_data(encoded), width, height, raw_data(decoded)),
		0,
	)
	for p, i in hdr.pixels {
		for ch in 0 ..< 3 {
			testing.expectf(
				t,
				abs(f32(decoded[i][ch]) - p[ch]) < p[ch] * 0.05,
				"BC6H decodes %v for %v",
				decoded[i][ch],
				p[ch],
			)
		}
	}
}

// mip_pixels is the texels of one mip of a raw texture's layer 0.
@(private = "file")
mip_pixels :: proc(
	data: []byte,
	blob: ^format.Texture_Blob,
	mip: int,
) -> (
	pixels: [][4]u8,
	width: int,
) {
	bytes := format.blob_bytes(data, blob.mips)
	offset := 0
	for m in 0 ..< mip {
		offset += int(max(blob.size.x >> uint(m), 1) * max(blob.size.y >> uint(m), 1)) * 4
	}
	width = int(max(blob.size.x >> uint(mip), 1))
	size := width * int(max(blob.size.y >> uint(mip), 1)) * 4
	return mem.slice_data_cast([][4]u8, bytes[offset:][:size]), width
}

@(test)
moved_texture_settings_say_where_they_went :: proc(t: ^testing.T) {
	tree := make_tree(
		t,
		{
			{
				"content/old.png.meta",
				"guid = 00112233445566778899aabbccddee30\nusage = data\nmips = false\nwrap = clamp\nfilter = box\n",
			},
		},
	)
	defer remove_tree(tree)
	write_test_image(t, tree, "old.png", 8, 8)
	errors: Errors
	context.logger = capture_errors(&errors)
	defer release_errors(&errors)
	testing.expect(t, !cook(tree_options(tree), {.Texture}).ok)
	expect_error(t, &errors, "mips is now enabled in [mip_map]")
	expect_error(t, &errors, "wrap is now wrap in [sampler]")
	expect_error(t, &errors, "filter is now kernel in [mip_map]")
}

@(test)
a_textures_sampler_settings_go_into_its_blob :: proc(t: ^testing.T) {
	tree := make_tree(
		t,
		{
			{"content/plain.png.meta", "guid = 00112233445566778899aabbccddee31\n"},
			{
				"content/pixel.png.meta",
				"guid = 00112233445566778899aabbccddee32\n[sampler]\nwrap = mirror\nfilter = nearest\nmip_filter = nearest\nanisotropy = 1\n",
			},
		},
	)
	defer remove_tree(tree)
	write_test_image(t, tree, "plain.png", 8, 8)
	write_test_image(t, tree, "pixel.png", 8, 8)
	testing.expect(t, cook(tree_options(tree), {.Texture}).ok)
	if _, blob, ok := texture_blob(t, tree, "plain.png"); ok {
		testing.expect_value(t, blob.sampler, format.Texture_Sampler{anisotropy = 8})
	}
	if _, blob, ok := texture_blob(t, tree, "pixel.png"); ok {
		testing.expect_value(
			t,
			blob.sampler,
			format.Texture_Sampler {
				wrap = .Mirror,
				filter = .Nearest,
				mip_filter = .Nearest,
				anisotropy = 1,
			},
		)
	}
}

@(test)
border_mips_keep_the_edges_color :: proc(t: ^testing.T) {
	SIZE :: 8
	pixels := make([][4]u8, SIZE * SIZE, context.temp_allocator)
	for y in 0 ..< SIZE {
		for x in 0 ..< SIZE {
			edge := x == 0 || y == 0 || x == SIZE - 1 || y == SIZE - 1
			pixels[y * SIZE + x] = edge ? {255, 0, 0, 255} : {0, 0, 255, 255}
		}
	}
	tree := make_tree(
		t,
		{
			{
				"content/frame.png.meta",
				"guid = 00112233445566778899aabbccddee33\nusage = data\n[mip_map]\nkernel = box\nborder = true\n[sampler]\nwrap = clamp\n",
			},
		},
	)
	defer remove_tree(tree)
	write_pixels(t, tree, "frame.png", SIZE, SIZE, pixels)
	testing.expect(t, cook(tree_options(tree), {.Texture}).ok)
	data, blob, ok := texture_blob(t, tree, "frame.png")
	if !ok {
		return
	}
	testing.expect_value(t, blob.mip_count, 4)
	for mip in 1 ..< int(blob.mip_count) {
		texels, width := mip_pixels(data, blob, mip)
		height := len(texels) / width
		for y in 0 ..< height {
			for x in 0 ..< width {
				if x == 0 || y == 0 || x == width - 1 || y == height - 1 {
					testing.expectf(
						t,
						texels[y * width + x] == {255, 0, 0, 255},
						"mip %d's edge at %d, %d is %v",
						mip,
						x,
						y,
						texels[y * width + x],
					)
				}
			}
		}
	}
	// Inside, mip 1 averages only the inside of mip 0.
	texels, width := mip_pixels(data, blob, 1)
	testing.expect_value(t, texels[1 * width + 1], [4]u8{0, 0, 255, 255})
}

@(test)
fadeout_takes_the_mips_to_a_neutral_value :: proc(t: ^testing.T) {
	tree := make_tree(
		t,
		{
			{
				"content/fade.png.meta",
				"guid = 00112233445566778899aabbccddee34\nusage = data\n[mip_map]\nfadeout = true\nfade_start = 1\nfade_end = 3\n",
			},
		},
	)
	defer remove_tree(tree)
	write_flat(t, tree, "fade.png", 16, 16, {200, 40, 10, 255})
	testing.expect(t, cook(tree_options(tree), {.Texture}).ok)
	data, blob, ok := texture_blob(t, tree, "fade.png")
	if !ok {
		return
	}
	near :: proc(a, b: [4]u8) -> bool {
		for ch in 0 ..< 4 {
			if abs(int(a[ch]) - int(b[ch])) > 1 {
				return false
			}
		}
		return true
	}
	expected := [5][4]u8 {
		{200, 40, 10, 255},
		{200, 40, 10, 255},
		{164, 84, 69, 255},
		{128, 128, 128, 255},
		{128, 128, 128, 255},
	}
	for mip in 0 ..< int(blob.mip_count) {
		texels, _ := mip_pixels(data, blob, mip)
		testing.expectf(
			t,
			near(texels[0], expected[mip]),
			"mip %d is %v, not %v",
			mip,
			texels[0],
			expected[mip],
		)
	}
}

@(test)
mip_settings_that_cannot_work_together_fail :: proc(t: ^testing.T) {
	tree := make_tree(
		t,
		{
			{
				"content/backwards.png.meta",
				"guid = 00112233445566778899aabbccddee35\n[mip_map]\nfadeout = true\nfade_start = 3\nfade_end = 2\n",
			},
			{
				"content/sky.hdr.meta",
				"guid = 00112233445566778899aabbccddee36\nusage = hdr\n[mip_map]\nfadeout = true\n",
			},
		},
	)
	defer remove_tree(tree)
	write_test_image(t, tree, "backwards.png", 8, 8)
	write_test_image(t, tree, "sky.hdr", 8, 8)
	errors: Errors
	context.logger = capture_errors(&errors)
	defer release_errors(&errors)
	testing.expect(t, !cook(tree_options(tree), {.Texture}).ok)
	expect_error(t, &errors, "fade_end must be after fade_start")
	expect_error(t, &errors, "fadeout is not for hdr")
}

@(test)
gamma_mips_keep_a_color_textures_srgb_values :: proc(t: ^testing.T) {
	a := Asset_Source {
		meta = {settings = {{"mip_map.linear", "false"}}},
	}
	cook := texture_cook_of(a)
	testing.expect(t, cook.gamma_mips)
	image := Image{2, 1, {{0.5, 0.5, 0.5, 1}, {0.5, 0.5, 0.5, 1}}}
	convert_image(&image, cook, false)
	testing.expect_value(t, image.pixels[0].r, 0.5)
	// A linear source goes into sRGB, so its mips filter in gamma space too.
	convert_image(&image, cook, true)
	testing.expect(t, abs(image.pixels[0].r - linear_to_srgb(0.5)) < 1e-6)
	// Only color textures filter in gamma space.
	a.meta.settings = {{"mip_map.linear", "false"}, {"usage", "mask"}}
	testing.expect(t, !texture_cook_of(a).gamma_mips)
}
