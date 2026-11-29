# NRD

NVIDIA's [Real-Time Denoisers](https://github.com/NVIDIA-RTX/NRD), release `v4.17.3`. The D3D12 backend runs their ReLAX through `cinnabar_nrd.dll` (see [Denoisers](../../docs/gpu/denoisers.md#nrd)). Nothing of NRD is in this folder or in the repository.

- **Opt-in:** NRD is under the NVIDIA RTX SDKs license, not MIT. That license allows its distribution only as object code inside an application, and forbids any use that would bring it under an open-source license. So `just install` does not fetch it. `just install-nrd` clones it into `build/vendor/nrd`. Then `just nrd` builds `cinnabar_nrd.dll` from it, with `lib/core/gpu/d3d12/nrd/`, and the build copies the DLL next to the executables. Without the clone, the build skips the DLL, and the backend has no ReLAX.
- **What the build fetches:** NRD's own CMake project downloads the versions that it pins of NRI (v179, which wraps the backend's device and command lists), ShaderMake, MathLib, the DXC that compiles NRD's shaders, and the Agility SDK's headers. NRI is MIT. All of it is built into the one DLL.
- **Why not v4.18.0:** v4.18.0's ReLAX does not compile with any normal encoding but NRD's own 10:10:10 packing. Its `RELAX_TemporalAccumulation.cs.hlsl` wraps `CompareMaterials`, which is a scalar `true` without material IDs, in a `float3`, and DXC's HLSL 2021 refuses that. Encoding 4 keeps the guide a plain normal and roughness, which another vendor's denoiser can read too.
- **The shim** (`lib/core/gpu/d3d12/nrd/cn_nrd.cpp` and `cn_nrd.h`) is cinnabar's own code, under cinnabar's license. It uses NRD's integration layer, `Integration/NRDIntegration.hpp`. `lib/core/gpu/d3d12/nrd.odin` declares its C interface.
- **Updating:**
  1. Change `nrd_version` in the justfile, and run `just install-nrd`, which removes the old build.
  2. Check `Integration/NRDIntegration.h` and `Include/NRDSettings.h` against `cn_nrd.cpp`.
  3. Check that ReLAX still compiles with `NRD_NORMAL_ENCODING` 4, and that `NRD_FrontEnd_UnpackNormalAndRoughness` in `Shaders/NRD.hlsli` still reads a plain normal and linear roughness (see [Denoisers](../../docs/gpu/denoisers.md#guides)).
  4. Check `LICENSE.txt` for changes to the terms.
  5. If the interface changes, raise `CN_NRD_API_VERSION` in `cn_nrd.h` and `NRD_API_VERSION` in `nrd.odin` together.
- **Shipping:** a game that ships `cinnabar_nrd.dll` ships NVIDIA's license with it. The build copies it next to the DLL as `nvidia_nrd_LICENSE.txt`. The license also asks the game to pass on terms at least as protective of NVIDIA's rights, so check its terms before you ship.
