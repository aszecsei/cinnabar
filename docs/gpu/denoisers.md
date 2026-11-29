# Denoisers

**In this document:** [Denoising](#denoising) · [Guides](#guides) · [NRD](#nrd) · [Other vendors](#other-vendors)

A vendor's denoiser of traced light as a resource type (`Denoiser`), which the backend runs through the vendor's library. It takes signals at a render size: the light of one kind at each pixel, with the distance to the hit that it came from, such as the diffuse light of ReSTIR GI. It keeps its own history, and writes each signal denoised, before the frame composes the light. The engine uses it in the place of ReSTIR GI's own filter (see [Global illumination](../rendering/global-illumination.md#denoising)).

- **Kinds:** `Denoiser_Kind` lists the vendors' denoisers. `Relax` is the only kind now. `gpu_denoisers` gives the kinds that the device runs: the backend found the vendor's library, and the library runs on the device. A denoiser is optional, as a feature is, and the engine's own filters are the fallback on every device.
- **Signals:** `Denoiser_Signal` is `Diffuse` or `Specular`. A denoiser denoises the signals of its description, and each has its own input and output.
- **Creation:** `gpu_create_denoiser` takes a `Denoiser_Desc`: the kind, the signals, at least one, and the size, at least a pixel. The library compiles its pipelines and allocates its history before the call returns, which can take a moment. So the engine makes a denoiser only when the size or the kind changes.
- **Destruction:** `gpu_destroy_denoiser` invalidates the handle at once. The library's instance is released once the GPU has finished the frames that use it, as for every resource. Scopes destroy denoisers too.
- **Validation:** `validate_denoiser_desc` checks the size and the signals (`No_Signals`). The null backend makes denoisers of every kind, so the engine's denoising path runs in the tests as it does on a device.

## Denoising

`cmd_denoise` records a `Denoise` packet: the denoiser, the guides, each signal's input and output, and the camera.

| Field | What it is |
|---|---|
| `view_z`, `normal_roughness`, `motion` | The [guides](#guides): sampled textures in the `Shader_Resource` layout |
| `diffuse`, `specular` | Each signal's input, as the guides are: radiance in rgb and the hit distance in world units in alpha, linear. Nil for a signal that the denoiser does not denoise |
| `diffuse_output`, `specular_output` | Each signal's output: a storage texture in the `Unordered_Access` layout. The denoiser writes only the pixels that it denoises, so a pixel past the range keeps what the output held |
| `world_to_view`, `view_to_clip` | The camera, unjittered and column-major, in the space that the positions are relative to. The view looks down +z |
| `previous_world_to_view`, `previous_view_to_clip` | Last frame's camera, in this frame's space: with camera-relative positions, its view includes the camera's motion since then |
| `jitter`, `previous_jitter` | The camera's jitter in the render's pixels, y down, this frame's and last frame's |
| `motion_scale` | Scales `motion`'s texels into the way, in UV, from where a pixel's surface is to where it was last frame |
| `denoising_range` | The view depth past which a pixel has nothing to denoise |
| `frame_index` | A count that grows by one each frame |
| `reset` | The history is not this frame's: a cut, the first frame, or a frame after one that did not denoise |

- **Rules:** a denoise is compute work, outside a render pass, on the graphics or the compute queue. Validation checks the textures' usages and sizes against the denoiser, the signals against its description (`Bad_Denoise`), that no texture is a depth texture, and, with layout tracking, their layouts. The render graph declares it as a compute pass that reads the guides and the inputs and writes the outputs, so its barriers are a dispatch's.
- **Bindings:** the library binds its own descriptor heap, root signature and pipelines. So after a denoise, no pipeline, push constants or pass constants are bound. The D3D12 backend binds its heaps and root signature again for the list's queue, and validation asks for a pipeline before the next dispatch.

## Guides

The guides are the same for every kind, so a vendor's denoiser takes the place of another without changes to the engine.

- **`view_z`** (`R32_Float`): the view-space depth of each pixel's surface, positive. A pixel with no surface to denoise, such as the sky, has a depth past `denoising_range`.
- **`normal_roughness`** (`RGBA16_Float`): the surface's world-space normal in rgb, of any length but 0, and its perceptual roughness in alpha, whose square is the GGX alpha.
- **`motion`**: two channels, in UV. The engine passes its velocity, this frame's UV less last frame's, with a `motion_scale` of −1.

## NRD

NVIDIA's ReLAX, from the [NVIDIA Real-Time Denoisers](https://github.com/NVIDIA-RTX/NRD) v4.17.3, through NRD's integration layer on NRI's wrapper of the backend's device (`lib/core/gpu/d3d12/denoisers.odin`, with the library's interface in `nrd.odin`).

- **The library:** NRD is under the NVIDIA RTX SDKs license, not MIT, so it is opt-in (see `vendor/nrd/README.md`). `just install-nrd` clones it into `build/vendor/nrd`. Then `just nrd` builds `cinnabar_nrd.dll` from it and from cinnabar's shim, `lib/core/gpu/d3d12/nrd/cn_nrd.cpp`. The build copies the DLL next to the executables, with NVIDIA's license as `nvidia_nrd_LICENSE.txt`, and `cinnabar export` copies them into a release when they are there. The backend loads the DLL with `LoadLibraryExW` from the default directories, and checks the version of its interface (`NRD_API_VERSION`). A missing DLL means no ReLAX.
- **An integration per denoiser:** the shim wraps the D3D12 device and both queues with NRI, and makes an `nrd::Integration` with `RELAX_DIFFUSE`, and `RELAX_SPECULAR` for a specular signal, for the backend's frames in flight. Its settings are ReLAX's defaults. The log says how much memory the instance's own textures take.
- **States:** the shim gives NRD the textures in the common `SHADER_RESOURCE` and `UNORDERED_ACCESS` layouts that the graph's barriers left them in, with `restoreInitialState`. So NRD's barriers on them, which are enhanced barriers as the backend's are, return them to those states.
- **Encodings:** the shim builds NRD with `NRD_NORMAL_ENCODING` 4, a plain normal and roughness, and `NRD_ROUGHNESS_ENCODING` 1, linear roughness, which is perceptual roughness. Those are the [guides](#guides). The packet's camera, jitter, motion scale and range are NRD's `CommonSettings`, and `reset` is `AccumulationMode::RESTART`.
- **Why v4.17.3:** v4.18.0's ReLAX does not compile with any normal encoding but NRD's own 10:10:10 packing, which would make the guide NRD's own.
- **Tested:** `just gpu-bench` runs `relax_denoises_on_the_device`, which records ReLAX on the compute queue for a few frames on the real device, with NRD's and NRI's errors as the test's. gpu-bench builds without `-debug`, so it has no validation and no debug layer: a debug build of the test beside the Agility SDK's layers has both, and passed with neither reporting anything.

## Other vendors

A vendor's denoiser sits in one of two places in the frame.

- **A signal denoiser,** as ReLAX and AMD's FSR Ray Regeneration are, takes the light of each kind before the frame composes it, at the render size. It is a `Denoiser_Kind`. The guides and the packet do not change.
- **A denoiser in the upscaler,** as NVIDIA's DLSS Ray Reconstruction is, takes the composed noisy frame with its guides and denoises it as it upscales. It would be an `Upscaler_Kind` whose `Upscale` carries the guides. The engine would then skip the signal denoiser and its own filters, and leave the light noisy for it.
