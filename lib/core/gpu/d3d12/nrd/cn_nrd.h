// The C interface of cinnabar_nrd.dll, which runs NVIDIA's ReLAX through NRD's integration layer on the D3D12
// backend's device (see docs/gpu/denoisers.md#nrd). lib/core/gpu/d3d12/nrd.odin declares the same structs.
#pragma once

#include <stddef.h>
#include <stdint.h>

#ifndef CN_NRD_EXPORT
#    define CN_NRD_EXPORT extern "C"
#endif

// The backend refuses a library whose version is not its own.
#define CN_NRD_API_VERSION 1

struct ID3D12Device;
struct ID3D12CommandQueue;
struct ID3D12GraphicsCommandList;
struct ID3D12Resource;

typedef struct Cn_Nrd Cn_Nrd;

enum {
    CN_NRD_DIFFUSE = 1u << 0,
    CN_NRD_SPECULAR = 1u << 1,
};

enum {
    CN_NRD_INFO = 0,
    CN_NRD_WARNING = 1,
    CN_NRD_ERROR = 2,
};

typedef void (*Cn_Nrd_Log)(void* user, uint32_t level, const char* message);

typedef struct Cn_Nrd_Create {
    ID3D12Device* device;
    ID3D12CommandQueue* graphics_queue;
    ID3D12CommandQueue* compute_queue;
    uint32_t width;
    uint32_t height;
    // CN_NRD_DIFFUSE and CN_NRD_SPECULAR.
    uint32_t signals;
    // The frames that the backend records ahead of the GPU.
    uint32_t frames_in_flight;
    Cn_Nrd_Log log;
    void* log_user;
} Cn_Nrd_Create;

// A texture in the state that the backend's barriers left it in: SHADER_RESOURCE for inputs, UNORDERED_ACCESS for
// outputs, in the common layouts. The library leaves it in that state.
typedef struct Cn_Nrd_Texture {
    ID3D12Resource* resource;
    // The DXGI_FORMAT of the texture's views.
    uint32_t format;
    uint32_t output;
} Cn_Nrd_Texture;

typedef struct Cn_Nrd_Frame {
    Cn_Nrd_Texture view_z;
    Cn_Nrd_Texture normal_roughness;
    Cn_Nrd_Texture motion;
    Cn_Nrd_Texture diffuse;
    Cn_Nrd_Texture diffuse_output;
    Cn_Nrd_Texture specular;
    Cn_Nrd_Texture specular_output;
    // Column-major, unjittered.
    float world_to_view[16];
    float view_to_clip[16];
    float previous_world_to_view[16];
    float previous_view_to_clip[16];
    // In the render's pixels.
    float jitter[2];
    float previous_jitter[2];
    // pixel_uv_previous = pixel_uv + motion * motion_scale.
    float motion_scale[2];
    float denoising_range;
    uint32_t frame_index;
    uint32_t reset;
} Cn_Nrd_Frame;

typedef struct Cn_Nrd_Api {
    uint32_t version;
    // Compiles NRD's pipelines before it returns. Null on failure, which it logs.
    Cn_Nrd* (*create)(const Cn_Nrd_Create* desc);
    // Records the frame's denoise into the list, and returns 0 on failure, which it logs. Binds its own descriptor heap,
    // root signature and pipelines.
    uint32_t (*denoise)(Cn_Nrd* nrd, ID3D12GraphicsCommandList* list, const Cn_Nrd_Frame* frame);
    // The GPU must have finished the work that uses it.
    void (*destroy)(Cn_Nrd* nrd);
    // NRD's own textures, in bytes.
    uint64_t (*memory)(Cn_Nrd* nrd);
} Cn_Nrd_Api;

CN_NRD_EXPORT const Cn_Nrd_Api* cinnabar_nrd_api(void);

#ifdef __cplusplus
// lib/core/gpu/d3d12/nrd.odin asserts the same layout.
static_assert(sizeof(Cn_Nrd_Texture) == 16 && sizeof(Cn_Nrd_Create) == 56, "layout");
static_assert(offsetof(Cn_Nrd_Frame, world_to_view) == 112 && sizeof(Cn_Nrd_Frame) == 408, "layout");
static_assert(sizeof(Cn_Nrd_Api) == 40, "layout");
#endif
