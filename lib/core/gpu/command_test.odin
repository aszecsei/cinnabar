package gpu

import "core:mem/virtual"
import "core:testing"

@(private = "file")
TARGET :: Texture {
	index      = 0,
	generation = 1,
}
@(private = "file")
SMALL_TARGET :: Texture {
	index      = 1,
	generation = 1,
}
@(private = "file")
DEPTH :: Texture {
	index      = 2,
	generation = 1,
}
@(private = "file")
SAMPLED :: Texture {
	index      = 3,
	generation = 1,
}
@(private = "file")
MULTI :: Texture {
	index      = 4,
	generation = 1,
}
@(private = "file")
STORAGE :: Texture {
	index      = 5,
	generation = 1,
}
// ATLAS is a two-layer BC7 array of 272x272 texels with three mips.
@(private = "file")
ATLAS :: Texture {
	index      = 6,
	generation = 1,
}
@(private = "file")
STREAMED :: Texture {
	index      = 7,
	generation = 1,
}
// EDGE has mips whose sides are not multiples of 4: 36, 18 and 9.
@(private = "file")
EDGE :: Texture {
	index      = 8,
	generation = 1,
}
// UPLOAD holds 64 KiB.
@(private = "file")
UPLOAD :: Buffer {
	index      = 4,
	generation = 1,
}
@(private = "file")
INDICES :: Buffer {
	index      = 0,
	generation = 1,
}
@(private = "file")
PLAIN :: Buffer {
	index      = 1,
	generation = 1,
}
@(private = "file")
INDIRECT :: Buffer {
	index      = 2,
	generation = 1,
}
@(private = "file")
READBACK :: Buffer {
	index      = 3,
	generation = 1,
}
@(private = "file")
COLOR_PIPELINE :: Pipeline {
	index      = 0,
	generation = 1,
}
@(private = "file")
DEPTH_PIPELINE :: Pipeline {
	index      = 1,
	generation = 1,
}
@(private = "file")
COMPUTE_PIPELINE :: Pipeline {
	index      = 2,
	generation = 1,
}
@(private = "file")
MESH_PIPELINE :: Pipeline {
	index      = 3,
	generation = 1,
}
@(private = "file")
RT_PIPELINE :: Pipeline {
	index      = 4,
	generation = 1,
}
@(private = "file")
BLAS :: Accel_Struct {
	index      = 0,
	generation = 1,
}
@(private = "file")
UPDATABLE_BLAS :: Accel_Struct {
	index      = 1,
	generation = 1,
}
@(private = "file")
TLAS :: Accel_Struct {
	index      = 2,
	generation = 1,
}
@(private = "file")
STALE_BLAS :: Accel_Struct {
	index      = 3,
	generation = 1,
}
@(private = "file")
COMPACTABLE_BLAS :: Accel_Struct {
	index      = 4,
	generation = 1,
}
// COMPACTABLE_BLAS's compaction's destination.
@(private = "file")
COMPACTED_BLAS :: Accel_Struct {
	index      = 5,
	generation = 1,
}
@(private = "file")
UPSCALER :: Upscaler {
	index      = 0,
	generation = 1,
}

DENOISER :: Denoiser {
	index      = 0,
	generation = 1,
}


@(private = "file")
RESOURCES :: Resources {
	texture = proc(texture: Texture) -> (Texture_Desc, bool) {
		switch texture {
		case TARGET:
			return {size = {64, 64}, format = FRAME_TARGET_FORMAT, usage = {.Render_Target}}, true
		case SMALL_TARGET:
			return {size = {32, 32}, format = FRAME_TARGET_FORMAT, usage = {.Render_Target}}, true
		case DEPTH:
			return {size = {64, 64}, format = .D32_Float, usage = {.Depth_Stencil}}, true
		case SAMPLED:
			return {size = {64, 64}, format = .RGBA8_Unorm, usage = {.Sampled}}, true
		case MULTI:
			return {
					size = {64, 64},
					format = FRAME_TARGET_FORMAT,
					usage = {.Sampled, .Render_Target},
				},
				true
		case STORAGE:
			return {size = {64, 64}, format = .RGBA16_Float, usage = {.Sampled, .Storage}}, true
		case ATLAS:
			return {
					size = {272, 272},
					layers = 2,
					mip_count = 3,
					format = .BC7_Unorm,
					usage = {.Sampled},
				},
				true
		case STREAMED:
			return {size = {64, 64}, format = .BC7_Unorm, usage = {.Sampled, .Streamed}}, true
		case EDGE:
			return {size = {36, 36}, mip_count = 3, format = .BC7_Unorm, usage = {.Sampled}}, true
		}
		return {}, false
	},
	buffer = proc(buffer: Buffer) -> (Buffer_Desc, bool) {
		switch buffer {
		case INDICES:
			return {size = 64, usage = {.Index}}, true
		case PLAIN:
			return {size = 64}, true
		case INDIRECT:
			return {size = 96, usage = {.Storage, .Indirect}}, true
		case READBACK:
			return {size = 64, usage = {.Readback}}, true
		case UPLOAD:
			return {size = 65536}, true
		}
		return {}, false
	},
	pipeline = proc(pipeline: Pipeline) -> (Pipeline_Info, bool) {
		switch pipeline {
		case COLOR_PIPELINE:
			return pipeline_info({colors = {{format = FRAME_TARGET_FORMAT}}}), true
		case DEPTH_PIPELINE:
			return pipeline_info(
					{colors = {{format = FRAME_TARGET_FORMAT}}, depth_format = .D32_Float},
				),
				true
		case COMPUTE_PIPELINE:
			return {kind = .Compute}, true
		case MESH_PIPELINE:
			return pipeline_info({mesh = {0}, colors = {{format = FRAME_TARGET_FORMAT}}}), true
		case RT_PIPELINE:
			return {kind = .Ray_Tracing}, true
		}
		return {}, false
	},
	accel = proc(accel: Accel_Struct) -> (Accel_Info, bool) {
		switch accel {
		case BLAS:
			return {kind = .Bottom, inputs_valid = true}, true
		case UPDATABLE_BLAS:
			return {kind = .Bottom, flags = {.Allow_Update}, inputs_valid = true}, true
		case TLAS:
			return {kind = .Top, max_instances = 2, inputs_valid = true}, true
		case STALE_BLAS:
			return {kind = .Bottom}, true
		case COMPACTABLE_BLAS:
			return {kind = .Bottom, flags = {.Allow_Compaction}, inputs_valid = true}, true
		case COMPACTED_BLAS:
			return {kind = .Bottom, compact_source = COMPACTABLE_BLAS, inputs_valid = true}, true
		}
		return {}, false
	},
	upscaler = proc(upscaler: Upscaler) -> (Upscaler_Desc, bool) {
		if upscaler == UPSCALER {
			return {max_render_size = {32, 32}, output_size = {64, 64}}, true
		}
		return {}, false
	},
	denoiser = proc(denoiser: Denoiser) -> (Denoiser_Desc, bool) {
		if denoiser == DENOISER {
			return {kind = .Relax, signals = {.Diffuse}, size = {64, 64}}, true
		}
		return {}, false
	},
}

@(test)
packets_round_trip :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)

	cb := command_buffer(virtual.arena_allocator(&arena))
	cmd_begin_marker(&cb, "frame", timed = true)
	cmd_begin_pass(&cb, {{texture = TARGET, load = .Clear, clear = {0.25, 0.5, 0.75, 1}}})
	cmd_end_pass(&cb)
	cmd_end_marker(&cb)

	it := packet_iterator(cb)
	kinds: [dynamic; 8]Packet_Kind
	for p in next_packet(&it) {
		append(&kinds, p.kind)
		#partial switch p.kind {
		case .Begin_Marker:
			testing.expect_value(t, marker_label(p), "frame")
			testing.expect(t, marker_timed(p))
		case .Begin_Pass:
			pass := payload(p, Begin_Pass)
			testing.expect_value(t, pass.color_count, 1)
			testing.expect_value(t, pass.colors[0].texture, TARGET)
			testing.expect_value(t, pass.colors[0].load, Load_Op.Clear)
			testing.expect_value(t, pass.colors[0].clear, [4]f32{0.25, 0.5, 0.75, 1})
		}
	}
	testing.expect_value(t, len(kinds), 4)
	testing.expect_value(t, kinds[0], Packet_Kind.Begin_Marker)
	testing.expect_value(t, kinds[3], Packet_Kind.End_Marker)
}

@(test)
packets_span_chunks :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)

	COUNT :: 1000
	cb := command_buffer(virtual.arena_allocator(&arena))
	for _ in 0 ..< COUNT {
		cmd_begin_pass(&cb, {{texture = TARGET}})
		cmd_end_pass(&cb)
	}
	testing.expect(t, cb.first != cb.last, "expected more than one chunk")

	count := 0
	it := packet_iterator(cb)
	for p in next_packet(&it) {
		testing.expect_value(
			t,
			p.kind,
			count % 2 == 0 ? Packet_Kind.Begin_Pass : Packet_Kind.End_Pass,
		)
		count += 1
	}
	testing.expect_value(t, count, 2 * COUNT)
}

@(test)
empty_buffer_has_no_packets :: proc(t: ^testing.T) {
	cb := command_buffer({})
	it := packet_iterator(cb)
	_, ok := next_packet(&it)
	testing.expect(t, !ok)
	err, _ := validate(cb, RESOURCES)
	testing.expect_value(t, err, Validation_Error.None)
}

@(test)
a_validation_error_names_the_marker_that_it_is_in :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)

	// As the render graph records a pass: its name as a marker around its packets.
	cb := command_buffer(virtual.arena_allocator(&arena))
	cmd_begin_marker(&cb, "frame")
	cmd_end_marker(&cb)
	cmd_begin_marker(&cb, "post", timed = true)
	cmd_set_pipeline(&cb, {})
	cmd_end_marker(&cb)

	err, packet := validate(cb, RESOURCES)
	testing.expect_value(t, err, Validation_Error.Invalid_Pipeline)
	testing.expect_value(t, packet, 3)
	testing.expect_value(t, marker_at(cb, packet), "post")
	// Outside every marker, and past the buffer's end.
	testing.expect_value(t, marker_at(cb, 0), "")
	testing.expect_value(t, marker_at(cb, 2), "")
	testing.expect_value(t, marker_at(cb, 100), "")
}

@(test)
long_labels_are_truncated :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)

	long: [MAX_LABEL_LENGTH + 10]byte
	cb := command_buffer(virtual.arena_allocator(&arena))
	cmd_begin_marker(&cb, string(long[:]))
	it := packet_iterator(cb)
	p, _ := next_packet(&it)
	testing.expect_value(t, len(marker_label(p)), MAX_LABEL_LENGTH)
}

@(test)
push_constants_round_trip :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)

	constants := [3]u32{7, 8, 9}
	cb := command_buffer(virtual.arena_allocator(&arena))
	cmd_push_constants(&cb, &constants)
	it := packet_iterator(cb)
	p, _ := next_packet(&it)
	data := push_constants_data(p)
	testing.expect_value(t, len(data), size_of(constants))
	testing.expect_value(t, (^[3]u32)(raw_data(data))^, constants)
}

@(test)
pool_handles :: proc(t: ^testing.T) {
	pool: Pool(Buffer, int)
	pool_init(&pool, 2)
	defer pool_destroy(&pool)

	a := pool_add(&pool, 1)
	b := pool_add(&pool, 2)
	testing.expect_value(t, pool_add(&pool, 3), Buffer{})
	testing.expect_value(t, pool_get(&pool, a)^, 1)

	item, ok := pool_remove(&pool, a)
	testing.expect(t, ok && item == 1)
	testing.expect(t, pool_get(&pool, a) == nil, "removed handle is still valid")
	testing.expect_value(t, pool_add(&pool, 3), Buffer{})

	pool_free(&pool, a.index)
	c := pool_add(&pool, 4)
	testing.expect_value(t, c.index, a.index)
	testing.expect(t, pool_get(&pool, a) == nil, "stale handle matches a reused slot")
	testing.expect_value(t, pool_get(&pool, c)^, 4)
	testing.expect_value(t, pool_get(&pool, b)^, 2)
	testing.expect(t, pool_get(&pool, Buffer{}) == nil, "nil handle is valid")
}

@(test)
validate_rules :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)

	Case :: struct {
		record: proc(cb: ^Command_Buffer),
		err:    Validation_Error,
		packet: int,
	}
	cases := []Case{{proc(cb: ^Command_Buffer) {
				cmd_begin_marker(cb, "outer")
				cmd_begin_pass(cb, {{texture = TARGET}})
				cmd_begin_marker(cb, "inner")
				cmd_end_marker(cb)
				cmd_end_pass(cb)
				cmd_end_marker(cb)
			}, .None, 6}, {proc(cb: ^Command_Buffer) {cmd_begin_pass(cb, {{texture = TARGET}}); cmd_begin_pass(cb, {{texture = TARGET}})}, .Nested_Pass, 1}, {proc(cb: ^Command_Buffer) {cmd_end_pass(cb)}, .End_Pass_Outside_Pass, 0}, {proc(cb: ^Command_Buffer) {cmd_begin_pass(cb, {{texture = TARGET}})}, .Unclosed_Pass, 1}, {proc(cb: ^Command_Buffer) {cmd_begin_pass(cb, {})}, .Bad_Attachment_Count, 0}, {proc(cb: ^Command_Buffer) {cmd_begin_pass(cb, {}, size = {64, 64}); cmd_end_pass(cb)}, .None, 2}, {proc(cb: ^Command_Buffer) {cmd_begin_pass(cb, {{texture = TARGET}}, size = {64, 64})}, .Bad_Attachment_Count, 0}, {proc(cb: ^Command_Buffer) {cmd_begin_pass(cb, {{texture = {}}})}, .Invalid_Texture, 0}, {proc(cb: ^Command_Buffer) {cmd_end_marker(cb)}, .End_Marker_Without_Begin, 0}, {proc(cb: ^Command_Buffer) {cmd_begin_pass(cb, {{texture = TARGET}}); cmd_begin_marker(cb, "a", timed = true); cmd_end_marker(cb); cmd_end_pass(cb)}, .None, 4}, {proc(cb: ^Command_Buffer) {push(cb, .Begin_Marker, Begin_Marker{flags = transmute(Marker_Flags)u16(2)}); cmd_end_marker(cb)}, .Unknown_Marker_Flags, 0}, {proc(cb: ^Command_Buffer) {cmd_begin_marker(cb, "a")}, .Unclosed_Marker, 1}, {proc(cb: ^Command_Buffer) {cmd_begin_marker(cb, "a"); cmd_begin_pass(cb, {{texture = TARGET}}); cmd_end_marker(cb)}, .Marker_Crosses_Pass, 2}, {proc(cb: ^Command_Buffer) {cmd_begin_pass(cb, {{texture = TARGET}}); cmd_begin_marker(cb, "a"); cmd_end_pass(cb)}, .Marker_Crosses_Pass, 2}, {proc(cb: ^Command_Buffer) {
				constants := [4]u32{1, 2, 3, 4}
				cmd_begin_pass(cb, {{texture = TARGET}}, {texture = DEPTH})
				cmd_set_pipeline(cb, DEPTH_PIPELINE)
				cmd_push_constants(cb, &constants)
				cmd_set_index_buffer(cb, INDICES, .U16)
				cmd_set_viewport(cb, {0, 0}, {32, 32})
				cmd_set_scissor(cb, {0, 0}, {32, 32})
				cmd_draw(cb, 3)
				cmd_draw_indexed(cb, 3)
				cmd_end_pass(cb)
				cmd_set_pipeline(cb, COMPUTE_PIPELINE)
				cmd_dispatch(cb, {1, 1, 1})
			}, .None, 11}, {proc(cb: ^Command_Buffer) {cmd_begin_pass(cb, {{texture = SAMPLED}})}, .Bad_Attachment_Usage, 0}, {proc(cb: ^Command_Buffer) {cmd_begin_pass(cb, {{texture = TARGET}}, {texture = TARGET})}, .Bad_Attachment_Usage, 0}, {proc(cb: ^Command_Buffer) {cmd_begin_pass(cb, {{texture = TARGET}, {texture = SMALL_TARGET}})}, .Attachment_Size_Mismatch, 0}, {proc(cb: ^Command_Buffer) {cmd_begin_pass(cb, {}, {texture = DEPTH}); cmd_end_pass(cb)}, .None, 2}, {proc(cb: ^Command_Buffer) {cmd_begin_pass(cb, {{texture = TARGET}}); cmd_set_pipeline(cb, {})}, .Invalid_Pipeline, 1}, {proc(cb: ^Command_Buffer) {cmd_begin_pass(cb, {{texture = TARGET}}); cmd_set_pipeline(cb, COMPUTE_PIPELINE)}, .Wrong_Pipeline_Kind, 1}, {proc(cb: ^Command_Buffer) {cmd_set_pipeline(cb, COLOR_PIPELINE)}, .Wrong_Pipeline_Kind, 0}, {proc(cb: ^Command_Buffer) {cmd_begin_pass(cb, {{texture = TARGET}}); cmd_set_pipeline(cb, DEPTH_PIPELINE)}, .Pipeline_Pass_Mismatch, 1}, {proc(cb: ^Command_Buffer) {cmd_begin_pass(cb, {{texture = TARGET}}); cmd_draw(cb, 3)}, .No_Pipeline, 1}, {proc(cb: ^Command_Buffer) {
				cmd_begin_pass(cb, {{texture = TARGET}})
				cmd_set_pipeline(cb, COLOR_PIPELINE)
				cmd_end_pass(cb)
				cmd_begin_pass(cb, {{texture = TARGET}})
				cmd_draw(cb, 3)
			}, .No_Pipeline, 4}, {proc(cb: ^Command_Buffer) {cmd_set_pipeline(cb, COMPUTE_PIPELINE); cmd_draw(cb, 3)}, .Draw_Outside_Pass, 1}, {proc(cb: ^Command_Buffer) {cmd_begin_pass(cb, {{texture = TARGET}}); cmd_dispatch(cb, {1, 1, 1})}, .Dispatch_Inside_Pass, 1}, {proc(cb: ^Command_Buffer) {cmd_dispatch(cb, {1, 1, 1})}, .No_Pipeline, 0}, {proc(cb: ^Command_Buffer) {cmd_begin_pass(cb, {{texture = TARGET}}); cmd_set_pipeline(cb, COLOR_PIPELINE); cmd_draw_indexed(cb, 3)}, .No_Index_Buffer, 2}, {proc(cb: ^Command_Buffer) {cmd_begin_pass(cb, {{texture = TARGET}}); cmd_set_index_buffer(cb, PLAIN, .U16)}, .Bad_Buffer_Usage, 1}, {proc(cb: ^Command_Buffer) {cmd_set_index_buffer(cb, INDICES, .U16)}, .State_Outside_Pass, 0}, {proc(cb: ^Command_Buffer) {cmd_set_scissor(cb, {}, {1, 1})}, .State_Outside_Pass, 0}, {proc(cb: ^Command_Buffer) {cmd_set_stencil_reference(cb, 1)}, .State_Outside_Pass, 0}, {proc(cb: ^Command_Buffer) {cmd_set_pass_constants(cb, {buffer = {index = 9, generation = 1}})}, .Invalid_Buffer, 0}}
	for c, i in cases {
		cb := command_buffer(allocator)
		c.record(&cb)
		err, packet := validate(cb, RESOURCES)
		testing.expectf(
			t,
			err == c.err && packet == c.packet,
			"case %d: got %v at %d, want %v at %d",
			i,
			err,
			packet,
			c.err,
			c.packet,
		)
	}
}

@(test)
barriers_split_into_packets :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)

	COUNT :: MAX_PACKET_BARRIERS + 10
	buffers: [COUNT]Buffer_Barrier
	textures: [COUNT]Texture_Barrier
	for i in 0 ..< COUNT {
		buffers[i] = {
			buffer = {index = u32(i), generation = 1},
			access_after = {.Shader_Resource},
		}
		textures[i] = {
			texture = {index = u32(i), generation = 1},
			layout_after = .Shader_Resource,
		}
	}
	cb := command_buffer(virtual.arena_allocator(&arena))
	cmd_barriers(&cb, buffers[:], textures[:])

	packets := 0
	got_buffers, got_textures: [dynamic]u32
	got_buffers.allocator, got_textures.allocator = cb.allocator, cb.allocator
	it := packet_iterator(cb)
	for p in next_packet(&it) {
		packets += 1
		b, tx, _ := barrier_data(p)
		testing.expect(t, len(b) + len(tx) <= MAX_PACKET_BARRIERS)
		for x in b {
			append(&got_buffers, x.buffer.index)
		}
		for x in tx {
			testing.expect_value(t, x.layout_after, Texture_Layout.Shader_Resource)
			append(&got_textures, x.texture.index)
		}
	}
	testing.expect_value(t, packets, 3)
	testing.expect_value(t, len(got_buffers), COUNT)
	testing.expect_value(t, len(got_textures), COUNT)
	for i in 0 ..< min(COUNT, len(got_buffers), len(got_textures)) {
		testing.expect_value(t, got_buffers[i], u32(i))
		testing.expect_value(t, got_textures[i], u32(i))
	}
}

@(test)
validate_barriers :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)

	Case :: struct {
		buffers:  []Buffer_Barrier,
		textures: []Texture_Barrier,
		err:      Validation_Error,
	}
	TO_SAMPLED :: Texture_Barrier {
		texture      = SAMPLED,
		sync_after   = {.Pixel_Shading},
		access_after = {.Shader_Resource},
		layout_after = .Shader_Resource,
	}
	cases := []Case {
		{textures = {TO_SAMPLED}, err = .None},
		{
			buffers = {
				{buffer = INDICES, sync_after = {.Index_Input}, access_after = {.Index_Buffer}},
			},
			err = .None,
		},
		{
			buffers = {
				{buffer = PLAIN, sync_after = {.Index_Input}, access_after = {.Index_Buffer}},
			},
			err = .Bad_Barrier,
		},
		{buffers = {{buffer = PLAIN, access_after = {.Shader_Resource}}}, err = .Bad_Barrier},
		{buffers = {{buffer = {index = 9, generation = 1}}}, err = .Invalid_Buffer},
		{
			textures = {{texture = {index = 9, generation = 1}, layout_after = .Shader_Resource}},
			err = .Invalid_Texture,
		},
		{textures = {{texture = SAMPLED, layout_after = .Render_Target}}, err = .Bad_Barrier},
		{textures = {{texture = SAMPLED, layout_before = .Shader_Resource}}, err = .Bad_Barrier},
		{
			textures = {
				{
					texture = TARGET,
					sync_after = {.Render_Target},
					access_after = {.Shader_Resource},
					layout_after = .Render_Target,
				},
			},
			err = .Bad_Barrier,
		},
		{
			textures = {
				{
					texture = DEPTH,
					sync_after = {.Depth_Stencil},
					access_after = {.Depth_Stencil_Write},
					layout_after = .Depth_Stencil_Write,
				},
			},
			err = .None,
		},
	}
	for c, i in cases {
		cb := command_buffer(allocator)
		cmd_barriers(&cb, c.buffers, c.textures)
		err, _ := validate(cb, RESOURCES)
		testing.expectf(t, err == c.err, "case %d: got %v, want %v", i, err, c.err)
	}

	inside := command_buffer(allocator)
	cmd_begin_pass(&inside, {{texture = TARGET}})
	cmd_barriers(&inside, nil, {TO_SAMPLED})
	cmd_end_pass(&inside)
	err, packet := validate(inside, RESOURCES)
	testing.expect_value(t, err, Validation_Error.Barrier_Inside_Pass)
	testing.expect_value(t, packet, 1)
}

@(test)
validate_tracks_layouts :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)

	layouts: Layout_Tracker
	layout_tracker_init(&layouts)
	defer layout_tracker_destroy(&layouts)
	track_layout(&layouts, MULTI, .Render_Target)

	TO_SAMPLED :: Texture_Barrier {
		texture       = MULTI,
		sync_before   = {.Render_Target},
		sync_after    = {.Pixel_Shading},
		access_before = {.Render_Target},
		access_after  = {.Shader_Resource},
		layout_before = .Render_Target,
		layout_after  = .Shader_Resource,
	}
	TO_TARGET :: Texture_Barrier {
		texture       = MULTI,
		sync_before   = {.Pixel_Shading},
		sync_after    = {.Render_Target},
		access_before = {.Shader_Resource},
		access_after  = {.Render_Target},
		layout_before = .Shader_Resource,
		layout_after  = .Render_Target,
	}

	mismatch := command_buffer(allocator)
	cmd_barriers(&mismatch, nil, {TO_TARGET})
	err, _ := validate(mismatch, RESOURCES, &layouts)
	testing.expect_value(t, err, Validation_Error.Layout_Mismatch)

	sampled_pass := command_buffer(allocator)
	cmd_barriers(&sampled_pass, nil, {TO_SAMPLED})
	cmd_begin_pass(&sampled_pass, {{texture = MULTI}})
	cmd_end_pass(&sampled_pass)
	err, _ = validate(sampled_pass, RESOURCES, &layouts)
	testing.expect_value(t, err, Validation_Error.Attachment_Layout)

	back := command_buffer(allocator)
	cmd_barriers(&back, nil, {TO_TARGET})
	cmd_begin_pass(&back, {{texture = MULTI}})
	cmd_end_pass(&back)
	err, _ = validate(back, RESOURCES, &layouts)
	testing.expect_value(t, err, Validation_Error.None)

	// Undefined as the layout before is valid in any layout.
	discard := command_buffer(allocator)
	cmd_barriers(
		&discard,
		nil,
		{
			{
				texture = MULTI,
				sync_after = {.Pixel_Shading},
				access_after = {.Shader_Resource},
				layout_after = .Shader_Resource,
			},
		},
	)
	err, _ = validate(discard, RESOURCES, &layouts)
	testing.expect_value(t, err, Validation_Error.None)
	layout, _ := tracked_layout(&layouts, MULTI)
	testing.expect_value(t, layout, Texture_Layout.Shader_Resource)
}

@(test)
validate_split_passes :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)

	LOADED :: Color_Attachment {
		texture = TARGET,
		load    = .Load,
	}
	Case :: struct {
		record: proc(cb: ^Command_Buffer),
		err:    Validation_Error,
	}
	cases := []Case {
		{proc(cb: ^Command_Buffer) {cmd_begin_pass(cb, {{texture = TARGET}}, flags = {.Suspending})
				cmd_end_pass(cb)}, .None},
		{proc(cb: ^Command_Buffer) {cmd_begin_pass(cb, {LOADED}, flags = {.Resuming})
				cmd_end_pass(cb)}, .None},
		{
			proc(cb: ^Command_Buffer) {cmd_begin_pass(
					cb,
					{{texture = TARGET, load = .Clear}},
					flags = {.Resuming},
				)
				cmd_end_pass(cb)},
			.Bad_Resume,
		},
		{
			proc(cb: ^Command_Buffer) {cmd_begin_pass(
					cb,
					{{texture = TARGET, store = .Discard}},
					flags = {.Suspending},
				)
				cmd_end_pass(cb)},
			.Bad_Suspend,
		},
		{
			proc(cb: ^Command_Buffer) {cmd_begin_marker(cb, "a"); cmd_begin_pass(
					cb,
					{LOADED},
					flags = {.Resuming},
				)
				cmd_end_pass(cb)
				cmd_end_marker(cb)},
			.Bad_Resume,
		},
		{
			proc(cb: ^Command_Buffer) {cmd_begin_marker(cb, "a"); cmd_begin_pass(
					cb,
					{{texture = TARGET}},
					flags = {.Suspending},
				)
				cmd_end_pass(cb)
				cmd_end_marker(cb)},
			.Bad_Suspend,
		},
	}
	for c, i in cases {
		cb := command_buffer(allocator)
		c.record(&cb)
		err, _ := validate(cb, RESOURCES)
		testing.expectf(t, err == c.err, "case %d: got %v, want %v", i, err, c.err)
	}

	first := command_buffer(allocator)
	cmd_begin_pass(
		&first,
		{{texture = TARGET, load = .Clear}},
		{texture = DEPTH, load = .Clear},
		{.Suspending},
	)
	cmd_end_pass(&first)
	middle := command_buffer(allocator)
	cmd_begin_pass(&middle, {LOADED}, {texture = DEPTH, load = .Load}, {.Resuming, .Suspending})
	cmd_end_pass(&middle)
	last := command_buffer(allocator)
	cmd_begin_pass(&last, {LOADED}, {texture = DEPTH, load = .Load}, {.Resuming})
	cmd_end_pass(&last)
	no_depth := command_buffer(allocator)
	cmd_begin_pass(&no_depth, {LOADED}, flags = {.Resuming})
	cmd_end_pass(&no_depth)
	plain := command_buffer(allocator)
	cmd_begin_pass(&plain, {{texture = TARGET}})
	cmd_end_pass(&plain)

	Chain :: struct {
		buffers: []Command_Buffer,
		err:     Validation_Error,
		buffer:  int,
	}
	chains := []Chain {
		{{plain, first, middle, last, plain}, .None, 5},
		{{first, last}, .None, 2},
		{{middle, last}, .Bad_Resume, 0},
		{{first, middle}, .Bad_Suspend, 1},
		{{first, plain}, .Bad_Suspend, 0},
		{{first, no_depth}, .Bad_Resume, 1},
	}
	for c, i in chains {
		err, buffer, _ := validate_submission(c.buffers, RESOURCES)
		testing.expectf(
			t,
			err == c.err && buffer == c.buffer,
			"chain %d: got %v in %d, want %v in %d",
			i,
			err,
			buffer,
			c.err,
			c.buffer,
		)
	}
}

@(test)
validate_indirect_and_queues :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)

	Case :: struct {
		record: proc(cb: ^Command_Buffer),
		queue:  Queue,
		err:    Validation_Error,
	}
	cases := []Case {
		// INDIRECT holds 96 bytes: four indexed records, or a count at offset 92.
		{proc(cb: ^Command_Buffer) {
				cmd_begin_pass(cb, {{texture = TARGET}})
				cmd_set_pipeline(cb, COLOR_PIPELINE)
				cmd_set_index_buffer(cb, INDICES, .U16)
				cmd_draw_indexed_indirect(cb, INDIRECT, 0, 3, INDIRECT, 92)
				cmd_draw_indirect(cb, INDIRECT, 16, 4)
				cmd_end_pass(cb)
				cmd_set_pipeline(cb, COMPUTE_PIPELINE)
				cmd_dispatch_indirect(cb, INDIRECT, 84)
			}, .Graphics, .None},
		{
			proc(cb: ^Command_Buffer) {cmd_begin_pass(cb, {{texture = TARGET}}); cmd_set_pipeline(
					cb,
					COLOR_PIPELINE,
				)
				cmd_draw_indirect(cb, INDIRECT, 0, 5)},
			.Graphics,
			.Bad_Indirect,
		},
		{
			proc(cb: ^Command_Buffer) {cmd_begin_pass(cb, {{texture = TARGET}}); cmd_set_pipeline(
					cb,
					COLOR_PIPELINE,
				)
				cmd_draw_indirect(cb, INDIRECT, 2, 1)},
			.Graphics,
			.Bad_Indirect,
		},
		{
			proc(cb: ^Command_Buffer) {cmd_begin_pass(cb, {{texture = TARGET}}); cmd_set_pipeline(
					cb,
					COLOR_PIPELINE,
				)
				cmd_draw_indirect(cb, PLAIN, 0, 1)},
			.Graphics,
			.Bad_Buffer_Usage,
		},
		{proc(cb: ^Command_Buffer) {
				cmd_begin_pass(cb, {{texture = TARGET}})
				cmd_set_pipeline(cb, COLOR_PIPELINE)
				cmd_draw_indirect(cb, INDIRECT, 0, 1, INDIRECT, 96)
			}, .Graphics, .Bad_Indirect},
		{
			proc(cb: ^Command_Buffer) {cmd_begin_pass(cb, {{texture = TARGET}}); cmd_set_pipeline(
					cb,
					COLOR_PIPELINE,
				)
				cmd_draw_indexed_indirect(cb, INDIRECT, 0, 1)},
			.Graphics,
			.No_Index_Buffer,
		},
		{
			proc(cb: ^Command_Buffer) {cmd_set_pipeline(cb, COMPUTE_PIPELINE); cmd_draw_indirect(
					cb,
					INDIRECT,
					0,
					1,
				)},
			.Graphics,
			.Draw_Outside_Pass,
		},
		{proc(cb: ^Command_Buffer) {cmd_dispatch_indirect(cb, INDIRECT)}, .Graphics, .No_Pipeline},
		{proc(cb: ^Command_Buffer) {cmd_set_pipeline(cb, COMPUTE_PIPELINE)
				cmd_dispatch_indirect(cb, INDIRECT, 88)}, .Graphics, .Bad_Indirect},
		{proc(cb: ^Command_Buffer) {cmd_set_pipeline(cb, COMPUTE_PIPELINE)
				cmd_dispatch_indirect(cb, INDIRECT)}, .Compute, .None},
		{
			proc(cb: ^Command_Buffer) {cmd_begin_pass(cb, {{texture = TARGET}}); cmd_end_pass(cb)},
			.Compute,
			.Wrong_Queue,
		},
		{proc(cb: ^Command_Buffer) {
				barrier := Buffer_Barrier {
					buffer        = INDIRECT,
					sync_before   = {.Compute_Shading},
					access_before = {.Unordered_Access},
					sync_after    = {.Execute_Indirect},
					access_after  = {.Indirect_Argument},
				}
				cmd_barriers(cb, {barrier}, nil)
			}, .Compute, .None},
		{
			proc(cb: ^Command_Buffer) {cmd_barriers(
					cb,
					{
						{
							buffer = INDIRECT,
							sync_before = {.Pixel_Shading},
							access_before = {.Shader_Resource},
						},
					},
					nil,
				)},
			.Compute,
			.Bad_Barrier,
		},
		{proc(cb: ^Command_Buffer) {
				cmd_barriers(
					cb,
					nil,
					{
						{
							texture = TARGET,
							sync_after = {.Render_Target},
							access_after = {.Render_Target},
							layout_after = .Render_Target,
						},
					},
				)
			}, .Compute, .Bad_Barrier},
		{
			proc(cb: ^Command_Buffer) {cmd_barriers(
					cb,
					{
						{
							buffer = PLAIN,
							sync_after = {.Execute_Indirect},
							access_after = {.Indirect_Argument},
						},
					},
					nil,
				)},
			.Graphics,
			.Bad_Barrier,
		},
	}
	for c, i in cases {
		cb := command_buffer(allocator)
		c.record(&cb)
		err, _ := validate(cb, RESOURCES, queue = c.queue)
		testing.expectf(t, err == c.err, "case %d: got %v, want %v", i, err, c.err)
	}
}

@(test)
validate_mesh_draws :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)

	Case :: struct {
		record: proc(cb: ^Command_Buffer),
		err:    Validation_Error,
	}
	cases := []Case {
		// INDIRECT holds 96 bytes: six mesh records.
		{proc(cb: ^Command_Buffer) {
				cmd_begin_pass(cb, {{texture = TARGET}})
				cmd_set_pipeline(cb, MESH_PIPELINE)
				cmd_draw_mesh(cb, {4, 1, 1})
				cmd_draw_mesh_indirect(cb, INDIRECT, 0, 5, INDIRECT, 92)
				cmd_set_pipeline(cb, COLOR_PIPELINE)
				cmd_draw(cb, 3)
				cmd_end_pass(cb)
			}, .None},
		{
			proc(cb: ^Command_Buffer) {cmd_begin_pass(cb, {{texture = TARGET}}); cmd_set_pipeline(
					cb,
					MESH_PIPELINE,
				)
				cmd_draw(cb, 3)},
			.Wrong_Pipeline_Kind,
		},
		{
			proc(cb: ^Command_Buffer) {cmd_begin_pass(cb, {{texture = TARGET}}); cmd_set_pipeline(
					cb,
					COLOR_PIPELINE,
				)
				cmd_draw_mesh(cb, {1, 1, 1})},
			.Wrong_Pipeline_Kind,
		},
		{
			proc(cb: ^Command_Buffer) {cmd_begin_pass(cb, {{texture = TARGET}}); cmd_draw_mesh(
					cb,
					{1, 1, 1},
				)},
			.No_Pipeline,
		},
		{proc(cb: ^Command_Buffer) {cmd_set_pipeline(cb, MESH_PIPELINE)}, .Wrong_Pipeline_Kind},
		{proc(cb: ^Command_Buffer) {cmd_begin_pass(cb, {{texture = TARGET}}, {texture = DEPTH})
				cmd_set_pipeline(cb, MESH_PIPELINE)}, .Pipeline_Pass_Mismatch},
		{
			proc(cb: ^Command_Buffer) {cmd_begin_pass(cb, {{texture = TARGET}}); cmd_set_pipeline(
					cb,
					MESH_PIPELINE,
				)
				cmd_draw_mesh_indirect(cb, INDIRECT, 0, 7)},
			.Bad_Indirect,
		},
		{
			proc(cb: ^Command_Buffer) {cmd_set_pipeline(cb, COMPUTE_PIPELINE); cmd_draw_mesh(
					cb,
					{1, 1, 1},
				)},
			.Draw_Outside_Pass,
		},
	}
	for c, i in cases {
		cb := command_buffer(allocator)
		c.record(&cb)
		err, _ := validate(cb, RESOURCES)
		testing.expectf(t, err == c.err, "case %d: got %v, want %v", i, err, c.err)
	}

	shader := []byte{0}
	colors := []Color_Target{{format = FRAME_TARGET_FORMAT}}
	testing.expect_value(
		t,
		validate_graphics_pipeline_desc({mesh = shader, pixel = shader, colors = colors}),
		Desc_Error.None,
	)
	testing.expect_value(
		t,
		validate_graphics_pipeline_desc(
			{amplification = shader, mesh = shader, pixel = shader, colors = colors},
		),
		Desc_Error.None,
	)
	testing.expect_value(
		t,
		validate_graphics_pipeline_desc(
			{vertex = shader, mesh = shader, pixel = shader, colors = colors},
		),
		Desc_Error.Bad_Stages,
	)
	testing.expect_value(
		t,
		validate_graphics_pipeline_desc(
			{vertex = shader, amplification = shader, pixel = shader, colors = colors},
		),
		Desc_Error.Bad_Stages,
	)
	testing.expect_value(
		t,
		validate_graphics_pipeline_desc({amplification = shader, pixel = shader, colors = colors}),
		Desc_Error.Missing_Shader,
	)
	testing.expect_value(t, pipeline_info({mesh = shader}).kind, Pipeline_Kind.Mesh)
	// A stencil test or stencil writes need a depth format with a stencil.
	stencil := Stencil_State {
		compare   = .Equal,
		read_mask = 1,
	}
	testing.expect_value(
		t,
		validate_graphics_pipeline_desc(
			{vertex = shader, depth_format = .D32_Float, stencil = stencil},
		),
		Desc_Error.Bad_Format,
	)
	testing.expect_value(
		t,
		validate_graphics_pipeline_desc(
			{vertex = shader, depth_format = .D32_Float_S8_Uint, stencil = stencil},
		),
		Desc_Error.None,
	)
	testing.expect_value(
		t,
		validate_graphics_pipeline_desc(
			{vertex = shader, depth_format = .D32_Float, stencil = {read_mask = 1}},
		),
		Desc_Error.None,
	)
}

@(test)
validate_accel_builds :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)

	Case :: struct {
		record: proc(cb: ^Command_Buffer),
		queue:  Queue,
		err:    Validation_Error,
	}
	cases := []Case {
		// INDIRECT holds 96 bytes: one instance at offset 16.
		{proc(cb: ^Command_Buffer) {
				cmd_build_accel(cb, BLAS)
				cmd_build_accel(cb, UPDATABLE_BLAS, update = true)
				barrier := Accel_Barrier {
					accel         = BLAS,
					sync_before   = {.Build_Accel},
					access_before = {.Accel_Write},
					sync_after    = {.Build_Accel},
					access_after  = {.Accel_Read},
				}
				cmd_barriers(cb, nil, nil, {barrier})
				cmd_build_top_accel(cb, TLAS, INDIRECT, 16, 1)
			}, .Compute, .None},
		{
			proc(cb: ^Command_Buffer) {cmd_build_accel(cb, {index = 9, generation = 1})},
			.Graphics,
			.Invalid_Accel,
		},
		{
			proc(cb: ^Command_Buffer) {cmd_build_accel(cb, BLAS, update = true)},
			.Graphics,
			.Bad_Accel_Build,
		},
		{proc(cb: ^Command_Buffer) {cmd_build_accel(cb, STALE_BLAS)}, .Graphics, .Invalid_Buffer},
		{proc(cb: ^Command_Buffer) {cmd_build_accel(cb, TLAS)}, .Graphics, .Invalid_Buffer},
		{
			proc(cb: ^Command_Buffer) {cmd_build_top_accel(cb, BLAS, INDIRECT, 0, 1)},
			.Graphics,
			.Bad_Accel_Build,
		},
		{
			proc(cb: ^Command_Buffer) {cmd_build_top_accel(cb, TLAS, INDIRECT, 8, 1)},
			.Graphics,
			.Bad_Accel_Build,
		},
		{
			proc(cb: ^Command_Buffer) {cmd_build_top_accel(cb, TLAS, INDIRECT, 0, 3)},
			.Graphics,
			.Bad_Accel_Build,
		},
		{
			proc(cb: ^Command_Buffer) {cmd_build_top_accel(cb, TLAS, INDIRECT, 48, 1)},
			.Graphics,
			.Bad_Accel_Build,
		},
		{
			proc(cb: ^Command_Buffer) {cmd_begin_pass(cb, {{texture = TARGET}}); cmd_build_accel(
					cb,
					BLAS,
				)},
			.Graphics,
			.Build_Inside_Pass,
		},
		{
			proc(cb: ^Command_Buffer) {cmd_barriers(
					cb,
					nil,
					nil,
					{
						{
							accel = BLAS,
							sync_after = {.Compute_Shading},
							access_after = {.Shader_Resource},
						},
					},
				)},
			.Graphics,
			.Bad_Barrier,
		},
		{
			proc(cb: ^Command_Buffer) {cmd_barriers(
					cb,
					nil,
					nil,
					{{accel = BLAS, sync_after = {.Pixel_Shading}, access_after = {.Accel_Read}}},
				)},
			.Compute,
			.Bad_Barrier,
		},
	}
	for c, i in cases {
		cb := command_buffer(allocator)
		c.record(&cb)
		err, _ := validate(cb, RESOURCES, queue = c.queue)
		testing.expectf(t, err == c.err, "case %d: got %v, want %v", i, err, c.err)
	}

	instance := accel_instance(
		{{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}},
		0xabc,
		id = 0x1234567,
		mask = 0x0f,
		hit_group_offset = 2,
		flags = {.Force_Opaque},
	)
	testing.expect_value(t, instance.id_and_mask, 0x0f234567)
	testing.expect_value(t, instance.hit_group_offset_flags, 0x04000002)
	testing.expect_value(t, instance.accel, 0xabc)

	shared := Accel_Geometry {
		vertices      = PLAIN,
		vertex_stride = 8,
		vertex_count  = 3,
	}
	testing.expect_value(
		t,
		validate_accel_desc({kind = .Bottom, geometries = {shared}}),
		Desc_Error.None,
	)
	testing.expect_value(t, validate_accel_desc({kind = .Top, max_instances = 4}), Desc_Error.None)
	testing.expect_value(t, validate_accel_desc({kind = .Top}), Desc_Error.Bad_Geometry)
	testing.expect_value(t, validate_accel_desc({kind = .Bottom}), Desc_Error.Bad_Geometry)
	bad := shared
	bad.vertex_count = 4
	testing.expect_value(
		t,
		validate_accel_desc({kind = .Bottom, geometries = {bad}}),
		Desc_Error.Bad_Geometry,
	)
	bad = shared
	bad.vertex_format = .RGB32_Float
	testing.expect_value(
		t,
		validate_accel_desc({kind = .Bottom, geometries = {bad}}),
		Desc_Error.Bad_Geometry,
	)
	bad = shared
	bad.indices, bad.index_count = INDICES, 4
	testing.expect_value(
		t,
		validate_accel_desc({kind = .Bottom, geometries = {bad}}),
		Desc_Error.Bad_Geometry,
	)
}

@(test)
validate_accel_compactions :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)

	Case :: struct {
		record: proc(cb: ^Command_Buffer),
		queue:  Queue,
		err:    Validation_Error,
	}
	cases := []Case {
		// INDIRECT is a Storage buffer of 96 bytes.
		{proc(cb: ^Command_Buffer) {
				cmd_write_accel_size(cb, COMPACTABLE_BLAS, INDIRECT, 88)
				barrier := Accel_Barrier {
					accel         = COMPACTED_BLAS,
					sync_before   = {.Copy_Accel},
					access_before = {.Accel_Write},
					sync_after    = {.Build_Accel},
					access_after  = {.Accel_Read},
				}
				cmd_compact_accel(cb, COMPACTED_BLAS, COMPACTABLE_BLAS)
				cmd_barriers(cb, nil, nil, {barrier})
			}, .Compute, .None},
		{
			proc(cb: ^Command_Buffer) {cmd_write_accel_size(
					cb,
					{index = 9, generation = 1},
					INDIRECT,
					0,
				)},
			.Graphics,
			.Invalid_Accel,
		},
		{
			proc(cb: ^Command_Buffer) {cmd_write_accel_size(
					cb,
					COMPACTABLE_BLAS,
					{index = 9, generation = 1},
					0,
				)},
			.Graphics,
			.Invalid_Buffer,
		},
		{
			proc(cb: ^Command_Buffer) {cmd_write_accel_size(cb, BLAS, INDIRECT, 0)},
			.Graphics,
			.Bad_Accel_Size,
		},
		{
			proc(cb: ^Command_Buffer) {cmd_write_accel_size(cb, COMPACTABLE_BLAS, PLAIN, 0)},
			.Graphics,
			.Bad_Accel_Size,
		},
		{
			proc(cb: ^Command_Buffer) {cmd_write_accel_size(cb, COMPACTABLE_BLAS, INDIRECT, 4)},
			.Graphics,
			.Bad_Accel_Size,
		},
		{
			proc(cb: ^Command_Buffer) {cmd_write_accel_size(cb, COMPACTABLE_BLAS, INDIRECT, 96)},
			.Graphics,
			.Bad_Accel_Size,
		},
		{proc(cb: ^Command_Buffer) {cmd_begin_pass(cb, {{texture = TARGET}})
				cmd_write_accel_size(
					cb,
					COMPACTABLE_BLAS,
					INDIRECT,
					0,
				)}, .Graphics, .Build_Inside_Pass},
		{
			proc(cb: ^Command_Buffer) {cmd_compact_accel(
					cb,
					COMPACTED_BLAS,
					{index = 9, generation = 1},
				)},
			.Graphics,
			.Invalid_Accel,
		},
		{
			proc(cb: ^Command_Buffer) {cmd_compact_accel(cb, COMPACTED_BLAS, BLAS)},
			.Graphics,
			.Bad_Compaction,
		},
		{
			proc(cb: ^Command_Buffer) {cmd_compact_accel(cb, BLAS, COMPACTABLE_BLAS)},
			.Graphics,
			.Bad_Compaction,
		},
		{
			proc(cb: ^Command_Buffer) {cmd_begin_pass(cb, {{texture = TARGET}}); cmd_compact_accel(
					cb,
					COMPACTED_BLAS,
					COMPACTABLE_BLAS,
				)},
			.Graphics,
			.Build_Inside_Pass,
		},
		// A compaction's destination is never built.
		{
			proc(cb: ^Command_Buffer) {cmd_build_accel(cb, COMPACTED_BLAS)},
			.Graphics,
			.Bad_Accel_Build,
		},
	}
	for c, i in cases {
		cb := command_buffer(allocator)
		c.record(&cb)
		err, _ := validate(cb, RESOURCES, queue = c.queue)
		testing.expectf(t, err == c.err, "case %d: got %v, want %v", i, err, c.err)
	}

	triangle := Accel_Geometry {
		vertices      = PLAIN,
		vertex_stride = 12,
		vertex_count  = 3,
	}
	testing.expect_value(
		t,
		validate_accel_desc(
			{kind = .Bottom, flags = {.Allow_Compaction}, geometries = {triangle}},
		),
		Desc_Error.None,
	)
	testing.expect_value(
		t,
		validate_accel_desc({kind = .Top, flags = {.Allow_Compaction}, max_instances = 4}),
		Desc_Error.Bad_Compaction,
	)
	testing.expect_value(
		t,
		validate_accel_desc({kind = .Bottom, compact = COMPACTABLE_BLAS, compacted_size = 256}),
		Desc_Error.None,
	)
	testing.expect_value(
		t,
		validate_accel_desc({kind = .Bottom, compact = COMPACTABLE_BLAS}),
		Desc_Error.Bad_Compaction,
	)
	testing.expect_value(
		t,
		validate_accel_desc({kind = .Bottom, compacted_size = 256}),
		Desc_Error.Bad_Compaction,
	)
	testing.expect_value(
		t,
		validate_accel_desc({kind = .Top, compact = COMPACTABLE_BLAS, compacted_size = 256}),
		Desc_Error.Bad_Compaction,
	)
	testing.expect_value(
		t,
		validate_accel_desc(
			{
				kind = .Bottom,
				flags = {.Allow_Compaction},
				compact = COMPACTABLE_BLAS,
				compacted_size = 256,
			},
		),
		Desc_Error.Bad_Compaction,
	)
	testing.expect_value(
		t,
		validate_accel_desc(
			{
				kind = .Bottom,
				geometries = {triangle},
				compact = COMPACTABLE_BLAS,
				compacted_size = 256,
			},
		),
		Desc_Error.Bad_Compaction,
	)
}

@(test)
validate_ray_dispatches :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)

	Case :: struct {
		record: proc(cb: ^Command_Buffer),
		err:    Validation_Error,
	}
	cases := []Case {
		{
			proc(cb: ^Command_Buffer) {cmd_set_pipeline(cb, RT_PIPELINE); cmd_dispatch_rays(
					cb,
					{64, 64, 1},
				)},
			.None,
		},
		{proc(cb: ^Command_Buffer) {cmd_dispatch_rays(cb, {1, 1, 1})}, .No_Pipeline},
		{
			proc(cb: ^Command_Buffer) {cmd_set_pipeline(cb, COMPUTE_PIPELINE); cmd_dispatch_rays(
					cb,
					{1, 1, 1},
				)},
			.Wrong_Pipeline_Kind,
		},
		{
			proc(cb: ^Command_Buffer) {cmd_set_pipeline(cb, RT_PIPELINE); cmd_dispatch(
					cb,
					{1, 1, 1},
				)},
			.Wrong_Pipeline_Kind,
		},
		{
			proc(cb: ^Command_Buffer) {cmd_begin_pass(cb, {{texture = TARGET}}); cmd_set_pipeline(
					cb,
					RT_PIPELINE,
				)},
			.Wrong_Pipeline_Kind,
		},
		{
			proc(cb: ^Command_Buffer) {cmd_begin_pass(cb, {{texture = TARGET}}); cmd_dispatch_rays(
					cb,
					{1, 1, 1},
				)},
			.Dispatch_Inside_Pass,
		},
	}
	for c, i in cases {
		cb := command_buffer(allocator)
		c.record(&cb)
		err, _ := validate(cb, RESOURCES)
		testing.expectf(t, err == c.err, "case %d: got %v, want %v", i, err, c.err)
	}

	library := []byte{0}
	desc := Ray_Tracing_Pipeline_Desc {
		library          = library,
		ray_generation   = "ray_generation",
		miss             = {"miss"},
		hit_groups       = {{name = "hit", closest_hit = "closest_hit"}},
		max_payload_size = 4,
	}
	testing.expect_value(t, validate_ray_tracing_pipeline_desc(desc), Desc_Error.None)
	bad := desc
	bad.ray_generation = ""
	testing.expect_value(t, validate_ray_tracing_pipeline_desc(bad), Desc_Error.Missing_Shader)
	bad = desc
	bad.hit_groups = {{name = "hit"}}
	testing.expect_value(t, validate_ray_tracing_pipeline_desc(bad), Desc_Error.Missing_Shader)
	bad = desc
	bad.max_payload_size = 6
	testing.expect_value(t, validate_ray_tracing_pipeline_desc(bad), Desc_Error.Bad_Stages)
	bad = desc
	bad.max_recursion = 32
	testing.expect_value(t, validate_ray_tracing_pipeline_desc(bad), Desc_Error.Bad_Stages)
}

@(test)
validate_upscales :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)

	UPSCALE :: Upscale {
		upscaler    = UPSCALER,
		color       = SAMPLED,
		depth       = SAMPLED,
		motion      = SAMPLED,
		output      = STORAGE,
		render_size = {32, 32},
	}
	Case :: struct {
		upscale: Upscale,
		in_pass: bool,
		queue:   Queue,
		err:     Validation_Error,
	}
	cases := []Case {
		{UPSCALE, false, .Graphics, .None},
		{UPSCALE, true, .Graphics, .Dispatch_Inside_Pass},
		{UPSCALE, false, .Compute, .Wrong_Queue},
		{
			{
				upscaler = {index = 9, generation = 1},
				color = SAMPLED,
				depth = SAMPLED,
				motion = SAMPLED,
				output = STORAGE,
				render_size = {32, 32},
			},
			false,
			.Graphics,
			.Invalid_Upscaler,
		},
		// Larger than the upscaler's renders, or empty.
		{
			{
				upscaler = UPSCALER,
				color = SAMPLED,
				depth = SAMPLED,
				motion = SAMPLED,
				output = STORAGE,
				render_size = {48, 32},
			},
			false,
			.Graphics,
			.Bad_Upscale,
		},
		{
			{
				upscaler = UPSCALER,
				color = SAMPLED,
				depth = SAMPLED,
				motion = SAMPLED,
				output = STORAGE,
			},
			false,
			.Graphics,
			.Bad_Upscale,
		},
		// An input that is not sampled, and an output that is not storage or not the output's size.
		{
			{
				upscaler = UPSCALER,
				color = TARGET,
				depth = SAMPLED,
				motion = SAMPLED,
				output = STORAGE,
				render_size = {32, 32},
			},
			false,
			.Graphics,
			.Bad_Upscale,
		},
		{
			{
				upscaler = UPSCALER,
				color = SAMPLED,
				depth = SAMPLED,
				motion = SAMPLED,
				output = SAMPLED,
				render_size = {32, 32},
			},
			false,
			.Graphics,
			.Bad_Upscale,
		},
		{
			{
				upscaler = UPSCALER,
				color = SAMPLED,
				depth = SAMPLED,
				motion = SMALL_TARGET,
				output = STORAGE,
				render_size = {32, 32},
			},
			false,
			.Graphics,
			.Bad_Upscale,
		},
		// The masks are optional, and sampled where they are given.
		{
			{
				upscaler = UPSCALER,
				color = SAMPLED,
				depth = SAMPLED,
				motion = SAMPLED,
				reactive = SAMPLED,
				transparency = STORAGE,
				output = STORAGE,
				render_size = {32, 32},
			},
			false,
			.Graphics,
			.None,
		},
		{
			{
				upscaler = UPSCALER,
				color = SAMPLED,
				depth = SAMPLED,
				motion = SAMPLED,
				reactive = SMALL_TARGET,
				output = STORAGE,
				render_size = {32, 32},
			},
			false,
			.Graphics,
			.Bad_Upscale,
		},
		{
			{
				upscaler = UPSCALER,
				color = SAMPLED,
				depth = SAMPLED,
				motion = SAMPLED,
				transparency = TARGET,
				output = STORAGE,
				render_size = {32, 32},
			},
			false,
			.Graphics,
			.Bad_Upscale,
		},
		{
			{
				upscaler = UPSCALER,
				color = SAMPLED,
				depth = SAMPLED,
				motion = SAMPLED,
				reactive = {index = 9, generation = 1},
				output = STORAGE,
				render_size = {32, 32},
			},
			false,
			.Graphics,
			.Invalid_Texture,
		},
	}
	for c, i in cases {
		cb := command_buffer(allocator)
		if c.in_pass {
			cmd_begin_pass(&cb, {{texture = TARGET}})
		}
		cmd_upscale(&cb, c.upscale)
		if c.in_pass {
			cmd_end_pass(&cb)
		}
		err, _ := validate(cb, RESOURCES, nil, c.queue)
		testing.expectf(t, err == c.err, "case %d: got %v, want %v", i, err, c.err)
	}

	// The upscale leaves the upscaler's pipelines bound, so a dispatch after it binds its own.
	cb := command_buffer(allocator)
	cmd_set_pipeline(&cb, COMPUTE_PIPELINE)
	cmd_upscale(&cb, UPSCALE)
	cmd_dispatch(&cb, {1, 1, 1})
	err, _ := validate(cb, RESOURCES)
	testing.expect_value(t, err, Validation_Error.No_Pipeline)

	// With layouts, the inputs are sampled and the output is written.
	layouts: Layout_Tracker
	layout_tracker_init(&layouts)
	defer layout_tracker_destroy(&layouts)
	track_layout(&layouts, SAMPLED, .Shader_Resource)
	track_layout(&layouts, STORAGE, .Shader_Resource)
	cb = command_buffer(allocator)
	cmd_upscale(&cb, UPSCALE)
	err, _ = validate(cb, RESOURCES, &layouts)
	testing.expect_value(t, err, Validation_Error.Layout_Mismatch)
	track_layout(&layouts, STORAGE, .Unordered_Access)
	err, _ = validate(cb, RESOURCES, &layouts)
	testing.expect_value(t, err, Validation_Error.None)

	// So are the masks.
	masked := UPSCALE
	masked.reactive, masked.transparency = SAMPLED, MULTI
	track_layout(&layouts, MULTI, .Render_Target)
	cb = command_buffer(allocator)
	cmd_upscale(&cb, masked)
	err, _ = validate(cb, RESOURCES, &layouts)
	testing.expect_value(t, err, Validation_Error.Layout_Mismatch)
	track_layout(&layouts, MULTI, .Shader_Resource)
	err, _ = validate(cb, RESOURCES, &layouts)
	testing.expect_value(t, err, Validation_Error.None)

	testing.expect_value(
		t,
		validate_upscaler_desc({max_render_size = {32, 32}, output_size = {64, 64}}),
		Desc_Error.None,
	)
	testing.expect_value(
		t,
		validate_upscaler_desc({max_render_size = {64, 65}, output_size = {64, 64}}),
		Desc_Error.Bad_Size,
	)
	testing.expect_value(t, validate_upscaler_desc({output_size = {64, 64}}), Desc_Error.Bad_Size)
}

@(test)
a_denoise_takes_its_denoisers_signals_outside_a_pass_on_either_queue :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)

	DENOISE :: Denoise {
		denoiser         = DENOISER,
		view_z           = SAMPLED,
		normal_roughness = SAMPLED,
		motion           = SAMPLED,
		diffuse          = SAMPLED,
		diffuse_output   = STORAGE,
	}
	with_specular := DENOISE
	with_specular.specular, with_specular.specular_output = SAMPLED, STORAGE
	stale := DENOISE
	stale.denoiser = {
		index      = 9,
		generation = 1,
	}
	no_output := DENOISE
	no_output.diffuse_output = {}
	sampled_output := DENOISE
	sampled_output.diffuse_output = SAMPLED
	depth_guide := DENOISE
	depth_guide.view_z = DEPTH
	Case :: struct {
		denoise: Denoise,
		in_pass: bool,
		queue:   Queue,
		err:     Validation_Error,
	}
	cases := []Case {
		{DENOISE, false, .Graphics, .None},
		{DENOISE, false, .Compute, .None},
		{DENOISE, true, .Graphics, .Dispatch_Inside_Pass},
		{stale, false, .Graphics, .Invalid_Denoiser},
		// The denoiser does not denoise specular light.
		{with_specular, false, .Graphics, .Bad_Denoise},
		{no_output, false, .Graphics, .Invalid_Texture},
		{sampled_output, false, .Graphics, .Bad_Denoise},
		{depth_guide, false, .Graphics, .Bad_Denoise},
	}
	for c, i in cases {
		cb := command_buffer(allocator)
		if c.in_pass {
			cmd_begin_pass(&cb, {{texture = TARGET}})
		}
		cmd_denoise(&cb, c.denoise)
		if c.in_pass {
			cmd_end_pass(&cb)
		}
		err, _ := validate(cb, RESOURCES, nil, c.queue)
		testing.expectf(t, err == c.err, "case %d: got %v, want %v", i, err, c.err)
	}

	// The denoise leaves the denoiser's pipelines bound, so a dispatch after it binds its own.
	cb := command_buffer(allocator)
	cmd_set_pipeline(&cb, COMPUTE_PIPELINE)
	cmd_denoise(&cb, DENOISE)
	cmd_dispatch(&cb, {1, 1, 1})
	err, _ := validate(cb, RESOURCES)
	testing.expect_value(t, err, Validation_Error.No_Pipeline)

	// With layouts, the guides and the signal are sampled and the output is written.
	layouts: Layout_Tracker
	layout_tracker_init(&layouts)
	defer layout_tracker_destroy(&layouts)
	track_layout(&layouts, SAMPLED, .Shader_Resource)
	track_layout(&layouts, STORAGE, .Shader_Resource)
	cb = command_buffer(allocator)
	cmd_denoise(&cb, DENOISE)
	err, _ = validate(cb, RESOURCES, &layouts)
	testing.expect_value(t, err, Validation_Error.Layout_Mismatch)
	track_layout(&layouts, STORAGE, .Unordered_Access)
	err, _ = validate(cb, RESOURCES, &layouts)
	testing.expect_value(t, err, Validation_Error.None)
}

@(test)
a_denoiser_denoises_some_signals_at_a_size_of_at_least_a_pixel :: proc(t: ^testing.T) {
	testing.expect_value(
		t,
		validate_denoiser_desc({signals = {.Diffuse}, size = {64, 64}}),
		Desc_Error.None,
	)
	testing.expect_value(
		t,
		validate_denoiser_desc({signals = {.Diffuse}, size = {0, 64}}),
		Desc_Error.Bad_Size,
	)
	testing.expect_value(t, validate_denoiser_desc({size = {64, 64}}), Desc_Error.No_Signals)
}

@(test)
validate_copies_and_streams :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)

	Case :: struct {
		record: proc(cb: ^Command_Buffer),
		queue:  Queue,
		err:    Validation_Error,
	}
	cases := []Case {
		// PLAIN holds 64 bytes and INDIRECT 96.
		{
			proc(cb: ^Command_Buffer) {cmd_copy_buffer(cb, INDIRECT, 32, PLAIN, 0, 64)},
			.Compute,
			.None,
		},
		{
			proc(cb: ^Command_Buffer) {cmd_copy_buffer(cb, PLAIN, 0, PLAIN, 32, 16)},
			.Graphics,
			.Bad_Copy,
		},
		{
			proc(cb: ^Command_Buffer) {cmd_copy_buffer(cb, INDIRECT, 0, PLAIN, 0, 68)},
			.Graphics,
			.Bad_Copy,
		},
		{
			proc(cb: ^Command_Buffer) {cmd_copy_buffer(cb, INDIRECT, 2, PLAIN, 0, 4)},
			.Graphics,
			.Bad_Copy,
		},
		// A readback buffer is only a copy's destination.
		{
			proc(cb: ^Command_Buffer) {cmd_copy_buffer(cb, INDIRECT, 0, READBACK, 0, 64)},
			.Compute,
			.None,
		},
		{
			proc(cb: ^Command_Buffer) {cmd_copy_buffer(cb, READBACK, 0, PLAIN, 0, 4)},
			.Graphics,
			.Bad_Copy,
		},
		{
			proc(cb: ^Command_Buffer) {cmd_copy_buffer(
					cb,
					{index = 9, generation = 1},
					0,
					PLAIN,
					0,
					4,
				)},
			.Graphics,
			.Invalid_Buffer,
		},
		{
			proc(cb: ^Command_Buffer) {cmd_begin_pass(cb, {{texture = TARGET}}); cmd_copy_buffer(
					cb,
					INDIRECT,
					0,
					PLAIN,
					0,
					4,
				)},
			.Graphics,
			.Copy_Inside_Pass,
		},
		{
			proc(cb: ^Command_Buffer) {cmd_barriers(
					cb,
					{
						{
							buffer = PLAIN,
							sync_before = {.Copy},
							access_before = {.Copy_Dest},
							sync_after = {.Copy},
							access_after = {.Copy_Source},
						},
					},
					nil,
				)},
			.Compute,
			.None,
		},
	}
	for c, i in cases {
		cb := command_buffer(allocator)
		c.record(&cb)
		err, _ := validate(cb, RESOURCES, queue = c.queue)
		testing.expectf(t, err == c.err, "case %d: got %v, want %v", i, err, c.err)
	}

	streamed := Texture_Desc {
		size      = {16, 8},
		format    = .RGBA8_Unorm,
		mip_count = 5,
		usage     = {.Sampled, .Streamed},
	}
	// 16x8, 8x4, 4x2, 2x1 and 1x1 texels of 4 bytes.
	testing.expect_value(t, mip_chain_size(streamed), (128 + 32 + 8 + 2 + 1) * 4)
	testing.expect_value(t, validate_texture_desc(streamed, nil), Desc_Error.None)
	bad := streamed
	bad.usage = {.Sampled, .Streamed, .Render_Target}
	testing.expect_value(t, validate_texture_desc(bad, nil), Desc_Error.Bad_Usage)
	bad.usage = {.Streamed}
	testing.expect_value(t, validate_texture_desc(bad, nil), Desc_Error.Bad_Usage)

	// A 3D texture is only sampled and written in shaders, with one mip.
	volume := Texture_Desc {
		size   = {16, 8},
		depth  = 4,
		format = .RGBA16_Float,
		usage  = {.Sampled, .Storage},
	}
	testing.expect_value(t, validate_texture_desc(volume, nil), Desc_Error.None)
	bad = volume
	bad.usage += {.Render_Target}
	testing.expect_value(t, validate_texture_desc(bad, nil), Desc_Error.Bad_Usage)
	bad = volume
	bad.mip_count = 2
	testing.expect_value(t, validate_texture_desc(bad, nil), Desc_Error.Bad_Mip_Count)

	// An atlas is a layered texture that only copies fill.
	atlas := Texture_Desc {
		size      = {272, 272},
		layers    = 2,
		mip_count = 3,
		format    = .BC7_Unorm,
		usage     = {.Sampled},
	}
	testing.expect_value(t, validate_texture_desc(atlas, nil), Desc_Error.None)
	testing.expect_value(
		t,
		validate_texture_desc(atlas, make([]byte, 272 * 272, allocator)),
		Desc_Error.Bad_Usage,
	)

	// An array's and a cube's stream has every layer's chain. They are only streamed in and sampled.
	array := streamed
	array.layers = 3
	testing.expect_value(t, validate_texture_desc(array, nil), Desc_Error.None)
	testing.expect_value(t, mip_chain_size(array), mip_chain_size(streamed) * 3)
	one_layer := streamed
	one_layer.layers = 1
	testing.expect_value(t, validate_texture_desc(one_layer, nil), Desc_Error.None)
	testing.expect_value(t, mip_chain_size(one_layer), mip_chain_size(streamed))
	bad = array
	bad.layers = MAX_TEXTURE_LAYERS + 1
	testing.expect_value(t, validate_texture_desc(bad, nil), Desc_Error.Bad_Layers)
	bad = volume
	bad.layers = 2
	testing.expect_value(t, validate_texture_desc(bad, nil), Desc_Error.Bad_Layers)
	testing.expect_value(
		t,
		validate_texture_desc(
			{size = {16, 8}, layers = 2, format = .RGBA8_Unorm, usage = {.Sampled}},
			make([]byte, 16 * 8 * 4, allocator),
		),
		Desc_Error.Bad_Usage,
	)
	testing.expect_value(
		t,
		validate_texture_desc(
			{
				size = {16, 8},
				layers = 2,
				format = .RGBA8_Unorm,
				usage = {.Sampled, .Render_Target},
			},
			nil,
		),
		Desc_Error.Bad_Usage,
	)
	cube := Texture_Desc {
		size      = {16, 16},
		layers    = 6,
		cube      = true,
		format    = .RGBA8_Unorm,
		mip_count = 5,
		usage     = {.Sampled, .Streamed},
	}
	testing.expect_value(t, validate_texture_desc(cube, nil), Desc_Error.None)
	testing.expect_value(
		t,
		validate_stream_texture(cube, false, make([]byte, mip_chain_size(cube), allocator)),
		Desc_Error.None,
	)
	testing.expect_value(
		t,
		validate_stream_texture(cube, false, make([]byte, mip_chain_size(cube) / 6, allocator)),
		Desc_Error.Bad_Data_Size,
	)
	bad = cube
	bad.layers = 5
	testing.expect_value(t, validate_texture_desc(bad, nil), Desc_Error.Bad_Layers)
	bad = cube
	bad.size = {16, 8}
	bad.mip_count = 1
	testing.expect_value(t, validate_texture_desc(bad, nil), Desc_Error.Bad_Layers)

	// Or shaders write a cube or an array, which then has no data, and its views write each mip.
	storage_cube := cube
	storage_cube.format, storage_cube.usage = .RGBA16_Float, {.Sampled, .Storage}
	testing.expect_value(t, validate_texture_desc(storage_cube, nil), Desc_Error.None)
	storage_array := storage_cube
	storage_array.cube, storage_array.layers = false, 3
	testing.expect_value(t, validate_texture_desc(storage_array, nil), Desc_Error.None)
	testing.expect_value(
		t,
		validate_texture_desc(storage_cube, make([]byte, 16 * 16 * 8, allocator)),
		Desc_Error.Bad_Usage,
	)
	bad = storage_cube
	bad.usage = {.Sampled, .Storage, .Render_Target}
	testing.expect_value(t, validate_texture_desc(bad, nil), Desc_Error.Bad_Usage)
	testing.expect_value(t, validate_texture_view({mip = 4}, storage_cube, false), Desc_Error.None)
	testing.expect_value(
		t,
		validate_texture_view({mip = 5}, storage_cube, false),
		Desc_Error.Bad_Mip_Count,
	)
	testing.expect_value(t, validate_texture_view({}, storage_cube, true), Desc_Error.Bad_Usage)
	// A cube array is a whole number of cubes, whose views write each mip of every cube.
	cube_array := storage_cube
	cube_array.layers = 18
	testing.expect_value(t, validate_texture_desc(cube_array, nil), Desc_Error.None)
	testing.expect_value(t, validate_texture_view({mip = 4}, cube_array, false), Desc_Error.None)
	for layers in ([]u32{3, 8, 13}) {
		bad = cube_array
		bad.layers = layers
		testing.expect_value(t, validate_texture_desc(bad, nil), Desc_Error.Bad_Layers)
	}
	testing.expect_value(t, validate_texture_view({}, cube, false), Desc_Error.Bad_Usage)
	testing.expect_value(t, validate_texture_view({}, volume, false), Desc_Error.None)

	data := make([]byte, mip_chain_size(streamed), allocator)
	testing.expect_value(t, validate_stream_texture(streamed, false, data), Desc_Error.None)
	testing.expect_value(t, validate_stream_texture(streamed, true, data), Desc_Error.Bad_Usage)
	testing.expect_value(
		t,
		validate_stream_texture(streamed, false, data[1:]),
		Desc_Error.Bad_Data_Size,
	)
	plain := streamed
	plain.usage = {.Sampled}
	testing.expect_value(t, validate_stream_texture(plain, false, data), Desc_Error.Bad_Usage)

	testing.expect_value(
		t,
		validate_buffer_desc({size = 64, usage = {.Readback}}, nil),
		Desc_Error.None,
	)
	testing.expect_value(
		t,
		validate_buffer_desc({size = 64, usage = {.Readback, .Storage}}, nil),
		Desc_Error.Bad_Usage,
	)
	testing.expect_value(
		t,
		validate_buffer_desc({size = 64, usage = {.Readback}}, data[:4]),
		Desc_Error.Bad_Usage,
	)

	buffer := Buffer_Desc {
		size = 64,
	}
	testing.expect_value(t, validate_stream_buffer(buffer, 32, data[:32]), Desc_Error.None)
	testing.expect_value(
		t,
		validate_stream_buffer(buffer, 48, data[:32]),
		Desc_Error.Bad_Data_Size,
	)
	testing.expect_value(t, validate_stream_buffer(buffer, 2, data[:8]), Desc_Error.Bad_Data_Size)
}

@(test)
block_formats_count_whole_blocks :: proc(t: ^testing.T) {
	testing.expect(t, is_block_format(.BC7_Unorm_Srgb) && is_srgb_format(.BC7_Unorm_Srgb))
	testing.expect(t, !is_block_format(.RGBA8_Unorm))
	testing.expect_value(t, surface_size(.BC1_Unorm, 8, 8), 4 * 8)
	testing.expect_value(t, surface_size(.BC7_Unorm, 8, 8), 4 * 16)
	// A mip smaller than a block takes a whole block.
	testing.expect_value(t, surface_size(.BC5_Unorm, 2, 1), 16)
	bc7 := Texture_Desc {
		size      = {16, 8},
		format    = .BC7_Unorm,
		mip_count = 5,
		usage     = {.Sampled, .Streamed},
	}
	// 16x8, 8x4, 4x2, 2x1 and 1x1: 8, 2, 1, 1 and 1 blocks.
	testing.expect_value(t, mip_chain_size(bc7), (8 + 2 + 1 + 1 + 1) * 16)
	testing.expect_value(t, validate_texture_desc(bc7, nil), Desc_Error.None)

	render_target := bc7
	render_target.usage = {.Sampled, .Render_Target}
	testing.expect_value(t, validate_texture_desc(render_target, nil), Desc_Error.Bad_Usage)
	partial := Texture_Desc {
		size   = {10, 8},
		format = .BC4_Unorm,
		usage  = {.Sampled},
	}
	testing.expect_value(t, validate_texture_desc(partial, nil), Desc_Error.Bad_Size)
	with_data := Texture_Desc {
		size   = {8, 8},
		format = .BC4_Unorm,
		usage  = {.Sampled},
	}
	data: [4 * 8]byte
	testing.expect_value(t, validate_texture_desc(with_data, data[:]), Desc_Error.None)
	testing.expect_value(t, validate_texture_desc(with_data, data[:16]), Desc_Error.Bad_Data_Size)
}

@(test)
output_modes_follow_the_request_and_the_display :: proc(t: ^testing.T) {
	sdr, hdr := Display{}, Display {
			hdr           = true,
			max_luminance = 1000,
		}
	testing.expect_value(t, output_mode(.Auto, sdr), Output_Mode.Sdr)
	testing.expect_value(t, output_mode(.Auto, hdr), Output_Mode.Hdr10)
	testing.expect_value(t, output_mode(.Sdr, hdr), Output_Mode.Sdr)
	testing.expect_value(t, output_mode(.Scrgb, sdr), Output_Mode.Scrgb)
	testing.expect_value(t, output_format(.Sdr), FRAME_TARGET_FORMAT)
	testing.expect_value(t, output_format(.Hdr10), Format.RGB10A2_Unorm)
	testing.expect_value(t, output_format(.Scrgb), Format.RGBA16_Float)
}

// TILE_PITCH is the row pitch of a 136x136 BC7 tile: 34 blocks of 16 bytes, aligned to 256.
@(private = "file")
TILE_PITCH :: 768

@(private = "file")
to_copy_dest :: proc(cb: ^Command_Buffer, texture: Texture) {
	cmd_barriers(
		cb,
		nil,
		{
			{
				texture = texture,
				sync_after = {.Copy},
				access_after = {.Copy_Dest},
				layout_after = .Copy_Dest,
			},
		},
	)
}

@(private = "file")
record_copy :: proc(
	cb: ^Command_Buffer,
	offset, row_pitch: u32,
	texture: Texture,
	mip, layer: u32,
	origin, size: [2]u32,
) {
	cmd_copy_buffer_to_texture(cb, UPLOAD, offset, row_pitch, texture, mip, layer, origin, size)
}

@(test)
validate_texture_copies :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)

	Case :: struct {
		name:      string,
		offset:    u32,
		row_pitch: u32,
		texture:   Texture,
		mip:       u32,
		layer:     u32,
		origin:    [2]u32,
		size:      [2]u32,
		err:       Validation_Error,
	}
	cases := []Case {
		{"tile", 0, TILE_PITCH, ATLAS, 0, 0, {136, 0}, {136, 136}, .None},
		{"tile in layer 1", 1024, TILE_PITCH, ATLAS, 0, 1, {0, 136}, {136, 136}, .None},
		{"whole mip 1", 0, TILE_PITCH, ATLAS, 1, 1, {0, 0}, {136, 136}, .None},
		{"whole mip 2", 0, 512, ATLAS, 2, 0, {0, 0}, {68, 68}, .None},
		{"edge: whole mip", 0, 256, EDGE, 1, 0, {0, 0}, {18, 18}, .None},
		{"edge: last block", 0, 256, EDGE, 1, 0, {16, 16}, {2, 2}, .None},
		{"edge: short of the edge", 0, 256, EDGE, 1, 0, {0, 0}, {10, 18}, .Bad_Copy},
		{"edge: past the edge", 0, 256, EDGE, 1, 0, {16, 0}, {4, 4}, .Bad_Copy},
		{"misaligned offset", 256, TILE_PITCH, ATLAS, 0, 0, {0, 0}, {136, 136}, .Bad_Copy},
		{"misaligned pitch", 0, 800, ATLAS, 0, 0, {0, 0}, {136, 136}, .Bad_Copy},
		{"pitch below row", 0, 512, ATLAS, 0, 0, {0, 0}, {136, 136}, .Bad_Copy},
		{"BC origin", 0, TILE_PITCH, ATLAS, 0, 0, {2, 0}, {136, 136}, .Bad_Copy},
		{"BC size", 0, TILE_PITCH, ATLAS, 0, 0, {0, 0}, {134, 136}, .Bad_Copy},
		{"out of mip", 0, TILE_PITCH, ATLAS, 0, 0, {140, 0}, {136, 136}, .Bad_Copy},
		{"out of mip 1", 0, TILE_PITCH, ATLAS, 1, 0, {4, 0}, {136, 136}, .Bad_Copy},
		{"empty", 0, TILE_PITCH, ATLAS, 0, 0, {0, 0}, {0, 136}, .Bad_Copy},
		{"bad layer", 0, TILE_PITCH, ATLAS, 0, 2, {0, 0}, {136, 136}, .Bad_Copy},
		{"bad mip", 0, TILE_PITCH, ATLAS, 3, 0, {0, 0}, {4, 4}, .Bad_Copy},
		{"past the buffer", 65536 - 512, TILE_PITCH, ATLAS, 0, 0, {0, 0}, {136, 136}, .Bad_Copy},
		{"streamed", 0, TILE_PITCH, STREAMED, 0, 0, {0, 0}, {64, 64}, .Bad_Copy},
		{"depth", 0, 256, DEPTH, 0, 0, {0, 0}, {16, 16}, .Bad_Copy},
		{"texels", 0, 512, SAMPLED, 0, 0, {3, 5}, {16, 4}, .None},
		{"texels past the mip", 0, 512, SAMPLED, 0, 0, {3, 5}, {64, 4}, .Bad_Copy},
	}
	for c in cases {
		layouts: Layout_Tracker
		layout_tracker_init(&layouts, allocator)
		track_layout(&layouts, c.texture, .Shader_Resource)
		cb := command_buffer(allocator)
		to_copy_dest(&cb, c.texture)
		record_copy(&cb, c.offset, c.row_pitch, c.texture, c.mip, c.layer, c.origin, c.size)
		err, _ := validate(cb, RESOURCES, &layouts)
		testing.expectf(t, err == c.err, "%s: got %v, want %v", c.name, err, c.err)
	}

	// A copy is outside render passes and on the graphics queue, and names valid handles.
	in_pass := command_buffer(allocator)
	cmd_begin_pass(&in_pass, {{texture = TARGET}})
	record_copy(&in_pass, 0, TILE_PITCH, ATLAS, 0, 0, {0, 0}, {136, 136})
	err, _ := validate(in_pass, RESOURCES)
	testing.expect_value(t, err, Validation_Error.Copy_Inside_Pass)
	on_compute := command_buffer(allocator)
	record_copy(&on_compute, 0, TILE_PITCH, ATLAS, 0, 0, {0, 0}, {136, 136})
	err, _ = validate(on_compute, RESOURCES, queue = .Compute)
	testing.expect_value(t, err, Validation_Error.Wrong_Queue)
	missing := command_buffer(allocator)
	record_copy(&missing, 0, TILE_PITCH, {index = 9, generation = 1}, 0, 0, {0, 0}, {4, 4})
	err, _ = validate(missing, RESOURCES)
	testing.expect_value(t, err, Validation_Error.Invalid_Texture)

	// The texture must be in Copy_Dest, which a barrier does, and back to sampling after the copies.
	layouts: Layout_Tracker
	layout_tracker_init(&layouts, allocator)
	track_layout(&layouts, ATLAS, .Shader_Resource)
	bare := command_buffer(allocator)
	record_copy(&bare, 0, TILE_PITCH, ATLAS, 0, 0, {0, 0}, {136, 136})
	err, _ = validate(bare, RESOURCES, &layouts)
	testing.expect_value(t, err, Validation_Error.Layout_Mismatch)

	round_trip := command_buffer(allocator)
	to_copy_dest(&round_trip, ATLAS)
	record_copy(&round_trip, 0, TILE_PITCH, ATLAS, 0, 0, {0, 0}, {136, 136})
	cmd_barriers(
		&round_trip,
		nil,
		{
			{
				texture = ATLAS,
				sync_before = {.Copy},
				access_before = {.Copy_Dest},
				sync_after = {.Pixel_Shading},
				access_after = {.Shader_Resource},
				layout_before = .Copy_Dest,
				layout_after = .Shader_Resource,
			},
		},
	)
	err, _ = validate(round_trip, RESOURCES, &layouts)
	testing.expect_value(t, err, Validation_Error.None)
	layout, _ := tracked_layout(&layouts, ATLAS)
	testing.expect_value(t, layout, Texture_Layout.Shader_Resource)
}
