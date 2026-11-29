# Builds cinnabar_nrd.dll, which runs NVIDIA's ReLAX on the D3D12 backend's device (see docs/gpu/denoisers.md#nrd).
#
# NRD is under the NVIDIA RTX SDKs license, not MIT, so it is not in cinnabar's repository: just install-nrd clones it
# into build/vendor/nrd, and NRD's own build fetches the NRI, ShaderMake and MathLib versions that it pins. Without
# the DLL the backend has no ReLAX. The output goes in <build dir>/out.
cmake_minimum_required(VERSION 3.24)
project(cinnabar_nrd LANGUAGES C CXX)

set(NRD_DIR "" CACHE PATH "The NRD clone")
if(NOT EXISTS "${NRD_DIR}/Include/NRD.h")
    message(FATAL_ERROR "NRD_DIR must be an NRD clone: run just install-nrd")
endif()

# The DLL needs no runtime DLLs.
set(CMAKE_MSVC_RUNTIME_LIBRARY "MultiThreaded")

set(out "${CMAKE_BINARY_DIR}/out")
foreach(kind ARCHIVE LIBRARY RUNTIME)
    set(CMAKE_${kind}_OUTPUT_DIRECTORY "${out}")
    set(CMAKE_${kind}_OUTPUT_DIRECTORY_RELEASE "${out}")
endforeach()

# D3D12 and DXIL only. The guide's encodings are Denoise's (see lib/core/gpu/command.odin): the normal as
# RGBA16_SNORM or float, and roughness linear, as perceptual roughness is. NRD's shaders compile with the DXC that NRD
# pins.
set(NRD_STATIC_LIBRARY ON CACHE BOOL "" FORCE)
set(NRD_NRI ON CACHE BOOL "" FORCE)
set(NRD_EMBEDS_DXIL_SHADERS ON CACHE BOOL "" FORCE)
set(NRD_EMBEDS_SPIRV_SHADERS OFF CACHE BOOL "" FORCE)
set(NRD_EMBEDS_DXBC_SHADERS OFF CACHE BOOL "" FORCE)
set(NRD_NORMAL_ENCODING "4" CACHE STRING "" FORCE)
set(NRD_ROUGHNESS_ENCODING "1" CACHE STRING "" FORCE)
set(NRI_STATIC_LIBRARY ON CACHE BOOL "" FORCE)
set(NRI_ENABLE_D3D11_SUPPORT OFF CACHE BOOL "" FORCE)
set(NRI_ENABLE_VK_SUPPORT OFF CACHE BOOL "" FORCE)
set(NRI_ENABLE_IMGUI_EXTENSION OFF CACHE BOOL "" FORCE)
set(NRI_ENABLE_XLIB_SUPPORT OFF CACHE BOOL "" FORCE)
set(NRI_ENABLE_WAYLAND_SUPPORT OFF CACHE BOOL "" FORCE)
# NRD's own build sets its output directories when it is the top project only.
add_subdirectory("${NRD_DIR}" nrd EXCLUDE_FROM_ALL)

add_library(cinnabar_nrd SHARED cn_nrd.cpp)
target_compile_features(cinnabar_nrd PRIVATE cxx_std_17)
target_compile_definitions(cinnabar_nrd PRIVATE WIN32_LEAN_AND_MEAN NOMINMAX)
target_compile_options(cinnabar_nrd PRIVATE /W3)
target_link_libraries(cinnabar_nrd PRIVATE NRD NRDIntegration NRI d3d12 dxgi dxguid)
add_dependencies(cinnabar_nrd NRDShaders)
