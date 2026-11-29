package gpu_d3d12

// The C interface of cinnabar_nrd.dll, which runs NVIDIA's ReLAX (see docs/gpu/denoisers.md#nrd), after
// lib/core/gpu/d3d12/nrd/cn_nrd.h. The library is cinnabar's own, built from NRD and NRI only when just install-nrd
// has fetched them, so the backend loads it at run time, and a machine without it has no ReLAX.

NRD_DLL :: "cinnabar_nrd.dll"
// CN_NRD_API_VERSION in cn_nrd.h.
NRD_API_VERSION :: 1

CN_NRD_DIFFUSE :: 1 << 0
CN_NRD_SPECULAR :: 1 << 1

CN_NRD_INFO :: 0
CN_NRD_WARNING :: 1
CN_NRD_ERROR :: 2

Cn_Nrd :: distinct rawptr

Cn_Nrd_Log :: #type proc "c" (user: rawptr, level: u32, message: cstring)

Cn_Nrd_Create :: struct {
	device:           rawptr,
	graphics_queue:   rawptr,
	compute_queue:    rawptr,
	width:            u32,
	height:           u32,
	signals:          u32,
	frames_in_flight: u32,
	log:              Cn_Nrd_Log,
	log_user:         rawptr,
}

Cn_Nrd_Texture :: struct {
	resource: rawptr,
	// A DXGI_FORMAT.
	format:   u32,
	output:   b32,
}

Cn_Nrd_Frame :: struct {
	view_z:                 Cn_Nrd_Texture,
	normal_roughness:       Cn_Nrd_Texture,
	motion:                 Cn_Nrd_Texture,
	diffuse:                Cn_Nrd_Texture,
	diffuse_output:         Cn_Nrd_Texture,
	specular:               Cn_Nrd_Texture,
	specular_output:        Cn_Nrd_Texture,
	world_to_view:          [4][4]f32,
	view_to_clip:           [4][4]f32,
	previous_world_to_view: [4][4]f32,
	previous_view_to_clip:  [4][4]f32,
	jitter:                 [2]f32,
	previous_jitter:        [2]f32,
	motion_scale:           [2]f32,
	denoising_range:        f32,
	frame_index:            u32,
	reset:                  b32,
}

Cn_Nrd_Api :: struct {
	version: u32,
	create:  proc "c" (desc: ^Cn_Nrd_Create) -> Cn_Nrd,
	denoise: proc "c" (nrd: Cn_Nrd, list: rawptr, frame: ^Cn_Nrd_Frame) -> b32,
	destroy: proc "c" (nrd: Cn_Nrd),
	memory:  proc "c" (nrd: Cn_Nrd) -> u64,
}

#assert(size_of(Cn_Nrd_Texture) == 16 && size_of(Cn_Nrd_Create) == 56)
#assert(offset_of(Cn_Nrd_Frame, world_to_view) == 112 && size_of(Cn_Nrd_Frame) == 408)
#assert(size_of(Cn_Nrd_Api) == 40)

Cn_Nrd_Get_Api :: #type proc "c" () -> ^Cn_Nrd_Api
