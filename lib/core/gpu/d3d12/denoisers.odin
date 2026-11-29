package gpu_d3d12

import "base:runtime"
import "core:log"
import win "core:sys/windows"

import "cinnabar:core/gpu"

// The denoisers (see docs/gpu/denoisers.md#denoisers): ReLAX through cinnabar_nrd.dll, which init_denoisers looks for
// next to the executable. A denoiser is an NRD integration, which records its own compute passes into the command
// list at Denoise.

@(private)
Denoiser_Entry :: struct {
	desc: gpu.Denoiser_Desc,
	nrd:  Cn_Nrd,
}

@(private)
Denoisers :: struct {
	denoiser_pool:  gpu.Pool(gpu.Denoiser, Denoiser_Entry),
	nrd_module:     win.HMODULE,
	nrd:            ^Cn_Nrd_Api,
	// The denoisers that this device can run.
	denoiser_kinds: gpu.Denoiser_Kinds,
}

// init_denoisers loads cinnabar_nrd.dll. Without it, or with another version of its interface, there is no ReLAX.
@(private)
init_denoisers :: proc() {
	gpu.pool_init(&dev.denoiser_pool, gpu.MAX_DENOISERS, dev.allocator)
	module := win.LoadLibraryExW(win.L(NRD_DLL), nil, {.LOAD_LIBRARY_SEARCH_DEFAULT_DIRS})
	if module == nil {
		log.infof("d3d12: no ReLAX: %s is missing", NRD_DLL)
		return
	}
	get_api := Cn_Nrd_Get_Api(win.GetProcAddress(module, "cinnabar_nrd_api"))
	api := get_api != nil ? get_api() : nil
	if api == nil || api.version != NRD_API_VERSION {
		log.errorf(
			"d3d12: no ReLAX: %s is not version %d of its interface",
			NRD_DLL,
			NRD_API_VERSION,
		)
		win.FreeLibrary(module)
		return
	}
	dev.nrd_module, dev.nrd = module, api
	dev.denoiser_kinds += {.Relax}
	log.info("d3d12: ReLAX, from NVIDIA's NRD")
}

// shutdown_denoisers destroys the live denoisers and unloads the library. The GPU must be idle.
@(private)
shutdown_denoisers :: proc() {
	for i in 0 ..< dev.denoiser_pool.count {
		if denoiser, ok := gpu.pool_handle(&dev.denoiser_pool, i); ok {
			destroy_nrd(dev.denoiser_pool.items[i].nrd)
			gpu.pool_remove(&dev.denoiser_pool, denoiser)
		}
	}
	gpu.pool_destroy(&dev.denoiser_pool)
	if dev.nrd_module != nil {
		win.FreeLibrary(dev.nrd_module)
	}
	dev.nrd_module, dev.nrd = nil, nil
	dev.denoiser_kinds = {}
}

denoisers :: proc() -> gpu.Denoiser_Kinds {
	return dev.denoiser_kinds
}

// create_denoiser makes an NRD integration, which compiles ReLAX's pipelines and allocates its history before it
// returns.
create_denoiser :: proc(desc: gpu.Denoiser_Desc) -> gpu.Denoiser {
	if err := gpu.validate_denoiser_desc(desc); err != .None {
		log.errorf("gpu: denoiser %q: %v", desc.label, err)
		return {}
	}
	if desc.kind not_in dev.denoiser_kinds {
		log.errorf("gpu: denoiser %q: the device cannot run %v", desc.label, desc.kind)
		return {}
	}
	signals: u32
	if .Diffuse in desc.signals {
		signals |= CN_NRD_DIFFUSE
	}
	if .Specular in desc.signals {
		signals |= CN_NRD_SPECULAR
	}
	create := Cn_Nrd_Create {
		device           = dev.device,
		graphics_queue   = dev.queue,
		compute_queue    = dev.compute_queue,
		width            = desc.size.x,
		height           = desc.size.y,
		signals          = signals,
		frames_in_flight = FRAMES_IN_FLIGHT,
		log              = on_nrd_message,
	}
	nrd := dev.nrd.create(&create)
	if nrd == nil {
		log.errorf("gpu: denoiser %q: NRD failed", desc.label)
		return {}
	}
	stored := desc
	stored.label = ""
	denoiser := gpu.pool_add(&dev.denoiser_pool, Denoiser_Entry{stored, nrd})
	if denoiser == {} {
		log.errorf("gpu: denoiser %q: the pool is full", desc.label)
		destroy_nrd(nrd)
		return {}
	}
	log.infof(
		"gpu: denoiser %q: %v at %v, %.1f MB",
		desc.label,
		desc.kind,
		desc.size,
		f64(dev.nrd.memory(nrd)) / (1024 * 1024),
	)
	return denoiser
}

destroy_denoiser :: proc(denoiser: gpu.Denoiser) {
	if entry, ok := gpu.pool_remove(&dev.denoiser_pool, denoiser); ok {
		defer_release_denoiser(entry.nrd, denoiser.index)
	}
}

@(private)
destroy_nrd :: proc(nrd: Cn_Nrd) {
	dev.nrd.destroy(nrd)
}

// denoise records a Denoise. The integration leaves its own descriptor heap, root signature and pipeline bound, and
// the textures in the states that they came in, so the translation binds the backend's again.
@(private)
denoise :: proc(list: rawptr, d: ^gpu.Denoise) {
	entry := gpu.pool_get(&dev.denoiser_pool, d.denoiser)
	assert(entry != nil, "gpu: invalid denoiser handle")
	frame := Cn_Nrd_Frame {
		view_z                 = nrd_texture(d.view_z, false),
		normal_roughness       = nrd_texture(d.normal_roughness, false),
		motion                 = nrd_texture(d.motion, false),
		diffuse                = nrd_texture(d.diffuse, false),
		diffuse_output         = nrd_texture(d.diffuse_output, true),
		specular               = nrd_texture(d.specular, false),
		specular_output        = nrd_texture(d.specular_output, true),
		world_to_view          = d.world_to_view,
		view_to_clip           = d.view_to_clip,
		previous_world_to_view = d.previous_world_to_view,
		previous_view_to_clip  = d.previous_view_to_clip,
		jitter                 = d.jitter,
		previous_jitter        = d.previous_jitter,
		motion_scale           = d.motion_scale,
		denoising_range        = d.denoising_range,
		frame_index            = d.frame_index,
		reset                  = d.reset,
	}
	if !dev.nrd.denoise(entry.nrd, list, &frame) {
		log.error("d3d12: the denoise failed")
	}
}

// nrd_texture describes a texture to the library with the format of its views, or no texture for none. Validation has
// checked that none is a depth texture, whose resource is typeless.
@(private = "file")
nrd_texture :: proc(texture: gpu.Texture, output: bool) -> Cn_Nrd_Texture {
	if texture == {} {
		return {}
	}
	entry := gpu.pool_get(&dev.textures, texture)
	assert(entry != nil, "gpu: invalid texture handle")
	return {
		resource = entry.resource,
		format = u32(view_format(entry.desc.format)),
		output = b32(output),
	}
}

// on_nrd_message logs what NRD and NRI report.
@(private = "file")
on_nrd_message :: proc "c" (user: rawptr, level: u32, message: cstring) {
	context = runtime.default_context()
	context.logger = dev.logger
	switch level {
	case CN_NRD_ERROR:
		log.errorf("nrd: %s", message)
	case CN_NRD_WARNING:
		log.warnf("nrd: %s", message)
	case:
		log.infof("nrd: %s", message)
	}
}
