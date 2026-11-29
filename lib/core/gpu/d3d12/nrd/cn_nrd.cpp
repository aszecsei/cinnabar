// cinnabar_nrd.dll: NVIDIA's ReLAX, through NRD's integration layer on NRI's wrapper of the backend's D3D12 device
// (see docs/gpu/denoisers.md#nrd). NRD and NRI are not in cinnabar's repository: just install-nrd fetches them.
//
// This software contains source code provided by NVIDIA Corporation.

#define CN_NRD_EXPORT extern "C" __declspec(dllexport)
#include "cn_nrd.h"

#include <d3d12.h>

#include <stdio.h>
#include <string.h>

#include "NRI.h"
#include "Extensions/NRIHelper.h"
#include "Extensions/NRIWrapperD3D12.h"

#include "NRD.h"
#include "NRDIntegration.hpp"

struct Cn_Nrd {
    nrd::Integration integration;
    uint32_t width;
    uint32_t height;
    uint32_t signals;
    Cn_Nrd_Log log;
    void* log_user;
};

namespace {

// The denoisers' identifiers in the integration.
constexpr nrd::Identifier DIFFUSE = 0;
constexpr nrd::Identifier SPECULAR = 1;

void log_message(Cn_Nrd_Log log, void* user, uint32_t level, const char* message) {
    if (log) {
        log(user, level, message);
    }
}

void NRI_CALL on_nri_message(nri::Message type, const char* file, uint32_t line, const char* message, void* user) {
    (void)file;
    (void)line;
    const Cn_Nrd* nrd = (const Cn_Nrd*)user;
    uint32_t level = type == nri::Message::ERROR ? CN_NRD_ERROR : type == nri::Message::WARNING ? CN_NRD_WARNING : CN_NRD_INFO;
    log_message(nrd->log, nrd->log_user, level, message);
}

void copy_matrix(float* dest, const float* source) {
    memcpy(dest, source, 16 * sizeof(float));
}

// The backend's inputs are in the common SHADER_RESOURCE layout, and its outputs in UNORDERED_ACCESS.
nrd::Resource resource(const Cn_Nrd_Texture& texture) {
    nrd::Resource r = {};
    r.d3d12.resource = texture.resource;
    r.d3d12.format = (DXGIFormat)texture.format;
    if (texture.output) {
        r.state = {nri::AccessBits::SHADER_RESOURCE_STORAGE, nri::Layout::SHADER_RESOURCE_STORAGE, nri::StageBits::COMPUTE_SHADER};
    } else {
        r.state = {nri::AccessBits::SHADER_RESOURCE, nri::Layout::SHADER_RESOURCE, nri::StageBits::COMPUTE_SHADER};
    }
    return r;
}

Cn_Nrd* create(const Cn_Nrd_Create* desc) {
    if (!desc || !desc->device || desc->width == 0 || desc->height == 0 || desc->width > 0xffff || desc->height > 0xffff ||
        (desc->signals & (CN_NRD_DIFFUSE | CN_NRD_SPECULAR)) == 0) {
        log_message(desc ? desc->log : nullptr, desc ? desc->log_user : nullptr, CN_NRD_ERROR, "nrd: bad description");
        return nullptr;
    }
    Cn_Nrd* nrd = new Cn_Nrd();
    nrd->width = desc->width;
    nrd->height = desc->height;
    nrd->signals = desc->signals;
    nrd->log = desc->log;
    nrd->log_user = desc->log_user;

    nrd::DenoiserDesc denoisers[2] = {};
    uint32_t denoiser_count = 0;
    if (desc->signals & CN_NRD_DIFFUSE) {
        denoisers[denoiser_count++] = {DIFFUSE, nrd::Denoiser::RELAX_DIFFUSE};
    }
    if (desc->signals & CN_NRD_SPECULAR) {
        denoisers[denoiser_count++] = {SPECULAR, nrd::Denoiser::RELAX_SPECULAR};
    }
    nrd::InstanceCreationDesc instance = {};
    instance.denoisers = denoisers;
    instance.denoisersNum = denoiser_count;

    nrd::IntegrationCreationDesc integration = {};
    memcpy(integration.name, "cinnabar", sizeof("cinnabar"));
    integration.resourceWidth = (uint16_t)desc->width;
    integration.resourceHeight = (uint16_t)desc->height;
    integration.queuedFrameNum = (uint8_t)(desc->frames_in_flight ? desc->frames_in_flight : 3);
    // The backend destroys a denoiser once the GPU has finished its frames, so nothing needs to wait.
    integration.autoWaitForIdle = false;

    ID3D12CommandQueue* graphics[] = {desc->graphics_queue};
    ID3D12CommandQueue* compute[] = {desc->compute_queue};
    nri::QueueFamilyD3D12Desc families[2] = {};
    uint32_t family_count = 0;
    if (desc->graphics_queue) {
        families[family_count++] = {graphics, 1, nri::QueueType::GRAPHICS};
    }
    if (desc->compute_queue) {
        families[family_count++] = {compute, 1, nri::QueueType::COMPUTE};
    }
    nri::DeviceCreationD3D12Desc device = {};
    device.d3d12Device = desc->device;
    device.queueFamilies = families;
    device.queueFamilyNum = family_count;
    device.callbackInterface.MessageCallback = on_nri_message;
    device.callbackInterface.userArg = nrd;
#ifdef _DEBUG
    device.enableNRIValidation = true;
#endif
    // The backend does not use NVAPI.
    device.disableNVAPIInitialization = true;

    nrd::Result result = nrd->integration.RecreateD3D12(integration, instance, device);
    if (result != nrd::Result::SUCCESS) {
        char message[128];
        snprintf(message, sizeof(message), "nrd: the integration failed: %u", (uint32_t)result);
        log_message(desc->log, desc->log_user, CN_NRD_ERROR, message);
        delete nrd;
        return nullptr;
    }
    return nrd;
}

uint32_t denoise(Cn_Nrd* nrd, ID3D12GraphicsCommandList* list, const Cn_Nrd_Frame* frame) {
    nrd::CommonSettings common = {};
    copy_matrix(common.worldToViewMatrix, frame->world_to_view);
    copy_matrix(common.viewToClipMatrix, frame->view_to_clip);
    copy_matrix(common.worldToViewMatrixPrev, frame->previous_world_to_view);
    copy_matrix(common.viewToClipMatrixPrev, frame->previous_view_to_clip);
    common.motionVectorScale[0] = frame->motion_scale[0];
    common.motionVectorScale[1] = frame->motion_scale[1];
    common.motionVectorScale[2] = 0.0f;
    common.cameraJitter[0] = frame->jitter[0];
    common.cameraJitter[1] = frame->jitter[1];
    common.cameraJitterPrev[0] = frame->previous_jitter[0];
    common.cameraJitterPrev[1] = frame->previous_jitter[1];
    common.resourceSize[0] = common.resourceSizePrev[0] = common.rectSize[0] = common.rectSizePrev[0] = (uint16_t)nrd->width;
    common.resourceSize[1] = common.resourceSizePrev[1] = common.rectSize[1] = common.rectSizePrev[1] = (uint16_t)nrd->height;
    common.denoisingRange = frame->denoising_range;
    common.frameIndex = frame->frame_index;
    common.accumulationMode = frame->reset ? nrd::AccumulationMode::RESTART : nrd::AccumulationMode::CONTINUE;
    common.isMotionVectorInWorldSpace = false;

    nrd->integration.NewFrame();
    if (nrd->integration.SetCommonSettings(common) != nrd::Result::SUCCESS) {
        log_message(nrd->log, nrd->log_user, CN_NRD_ERROR, "nrd: SetCommonSettings failed");
        return 0;
    }

    nrd::Identifier identifiers[2] = {};
    uint32_t identifier_count = 0;
    // ReLAX's defaults.
    nrd::RelaxSettings settings = {};
    if (nrd->signals & CN_NRD_DIFFUSE) {
        nrd->integration.SetDenoiserSettings(DIFFUSE, &settings);
        identifiers[identifier_count++] = DIFFUSE;
    }
    if (nrd->signals & CN_NRD_SPECULAR) {
        nrd->integration.SetDenoiserSettings(SPECULAR, &settings);
        identifiers[identifier_count++] = SPECULAR;
    }

    nrd::ResourceSnapshot snapshot;
    // The backend's barriers expect the textures back in the states that they came in.
    snapshot.restoreInitialState = true;
    snapshot.SetResource(nrd::ResourceType::IN_VIEWZ, resource(frame->view_z));
    snapshot.SetResource(nrd::ResourceType::IN_NORMAL_ROUGHNESS, resource(frame->normal_roughness));
    snapshot.SetResource(nrd::ResourceType::IN_MV, resource(frame->motion));
    if (nrd->signals & CN_NRD_DIFFUSE) {
        snapshot.SetResource(nrd::ResourceType::IN_DIFF_RADIANCE_HITDIST, resource(frame->diffuse));
        snapshot.SetResource(nrd::ResourceType::OUT_DIFF_RADIANCE_HITDIST, resource(frame->diffuse_output));
    }
    if (nrd->signals & CN_NRD_SPECULAR) {
        snapshot.SetResource(nrd::ResourceType::IN_SPEC_RADIANCE_HITDIST, resource(frame->specular));
        snapshot.SetResource(nrd::ResourceType::OUT_SPEC_RADIANCE_HITDIST, resource(frame->specular_output));
    }

    nri::CommandBufferD3D12Desc command_buffer = {};
    command_buffer.d3d12CommandList = list;
    nrd->integration.DenoiseD3D12(identifiers, identifier_count, command_buffer, snapshot);
    return 1;
}

void destroy(Cn_Nrd* nrd) {
    delete nrd;
}

uint64_t memory(Cn_Nrd* nrd) {
    return (uint64_t)(nrd->integration.GetTotalMemoryUsageInMb() * 1024.0 * 1024.0);
}

const Cn_Nrd_Api API = {CN_NRD_API_VERSION, create, denoise, destroy, memory};

} // namespace

CN_NRD_EXPORT const Cn_Nrd_Api* cinnabar_nrd_api(void) {
    return &API;
}
