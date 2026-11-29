package gpu_d3d12

import "core:log"
import "core:mem/virtual"
import "core:testing"

import "cinnabar:core/gpu"
import "cinnabar:core/jobs"

// relax_denoises_on_the_device records ReLAX's denoise on the compute queue for a few frames, on the real device with
// cinnabar_nrd.dll beside the executable (see docs/gpu/denoisers.md#nrd). NRD and NRI, and in a debug build the
// validation and, with the SDK layers, D3D12, log what goes wrong as errors, which fail the test. It needs a GPU and
// the library, so it is not part of just test: just gpu-bench runs it. Without a device or the library it logs and
// passes.
@(test)
relax_denoises_on_the_device :: proc(t: ^testing.T) {
	// The backend translates command buffers on jobs.
	testing.expect(t, jobs.init(2))
	defer jobs.shutdown()
	if !init(nil, {64, 64}, "cinnabar-gpu-bench-nrd") {
		log.warn("gpu-bench: no D3D12 device, skipped")
		shutdown()
		return
	}
	defer shutdown()
	if .Relax not_in denoisers() {
		log.warnf("gpu-bench: no %s, skipped", NRD_DLL)
		return
	}
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)

	SIZE :: [2]u32{64, 32}
	input :: proc(format: gpu.Format, label: string) -> gpu.Texture {
		return create_texture(
			{size = SIZE, format = format, usage = {.Sampled}, label = label},
			nil,
		)
	}
	view_z := input(.R32_Float, "view z")
	normal_roughness := input(.RGBA16_Float, "normal roughness")
	motion := input(.RG16_Float, "motion")
	diffuse := input(.RGBA16_Float, "diffuse")
	output := create_texture(
		{size = SIZE, format = .RGBA16_Float, usage = {.Sampled, .Storage}, label = "denoised"},
		nil,
	)
	denoiser := create_denoiser({kind = .Relax, signals = {.Diffuse}, size = SIZE, label = "test"})
	testing.expect(t, denoiser != {})

	// A camera at the origin looking down +z, with a reversed, infinite projection.
	identity := matrix[4, 4]f32{
		1, 0, 0, 0,
		0, 1, 0, 0,
		0, 0, 1, 0,
		0, 0, 0, 1,
	}
	projection := matrix[4, 4]f32{
		1, 0, 0, 0,
		0, 2, 0, 0,
		0, 0, 0, 0.1,
		0, 0, 1, 0,
	}
	columns :: proc(m: matrix[4, 4]f32) -> [4][4]f32 {
		return transmute([4][4]f32)m
	}
	for frame in 0 ..< u32(FRAMES_IN_FLIGHT + 2) {
		begin_frame({64, 64})
		cb := gpu.command_buffer(virtual.arena_allocator(&arena))
		if frame == 0 {
			barriers: [dynamic]gpu.Texture_Barrier
			barriers.allocator = virtual.arena_allocator(&arena)
			for texture in ([]gpu.Texture{view_z, normal_roughness, motion, diffuse}) {
				append(
					&barriers,
					gpu.Texture_Barrier {
						texture = texture,
						sync_after = {.Compute_Shading},
						access_after = {.Shader_Resource},
						layout_before = .Undefined,
						layout_after = .Shader_Resource,
					},
				)
			}
			append(
				&barriers,
				gpu.Texture_Barrier {
					texture = output,
					sync_after = {.Compute_Shading},
					access_after = {.Unordered_Access},
					layout_before = .Undefined,
					layout_after = .Unordered_Access,
				},
			)
			gpu.cmd_barriers(&cb, nil, barriers[:])
		}
		gpu.cmd_denoise(
			&cb,
			{
				denoiser = denoiser,
				view_z = view_z,
				normal_roughness = normal_roughness,
				motion = motion,
				diffuse = diffuse,
				diffuse_output = output,
				world_to_view = columns(identity),
				view_to_clip = columns(projection),
				previous_world_to_view = columns(identity),
				previous_view_to_clip = columns(projection),
				motion_scale = {-1, -1},
				denoising_range = 1000,
				frame_index = frame,
				reset = frame == 0,
			},
		)
		testing.expect(t, submit({cb}, .Compute))
		end_frame()
	}
	wait_idle()
	destroy_denoiser(denoiser)
	for texture in ([]gpu.Texture{view_z, normal_roughness, motion, diffuse, output}) {
		destroy_texture(texture)
	}
}
