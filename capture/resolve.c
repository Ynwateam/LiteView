#include "resolve.h"
#include "resolve_commands.h"
#include <stdalign.h>

enum { CommandBytes = 0x10000, ResolveBudgetUs = 35000 };

static NvGpuChannel g_channel;
static NvAddressSpace g_space;
static NvMap g_command_map;
static iova_t g_command_iova;
static bool g_gpu_inited;
alignas(CommandBytes) static uint32_t g_commands[CommandBytes / sizeof(uint32_t)];

void lv_resolve_close(void) {
    nvGpuChannelClose(&g_channel);
    if (g_command_iova) nvAddressSpaceUnmap(&g_space, g_command_iova);
    g_command_iova = 0;
    if (g_command_map.has_init) nvMapClose(&g_command_map);
    nvAddressSpaceClose(&g_space);
    if (g_gpu_inited) nvGpuExit();
    g_gpu_inited = false;
}

static Result open_channel(void) {
    if (g_command_iova) return 0;
    Result rc = nvGpuInit();
    if (R_FAILED(rc)) return rc;
    g_gpu_inited = true;
    const nvioctl_gpu_characteristics *gpu = nvGpuGetCharacteristics();
    rc = nvAddressSpaceCreate(&g_space, gpu->big_page_size);
    if (R_SUCCEEDED(rc)) rc = nvGpuChannelCreate(&g_channel, &g_space, NvChannelPriority_Low);
    if (R_SUCCEEDED(rc)) rc = nvMapCreate(&g_command_map, g_commands, sizeof(g_commands), CommandBytes, NvKind_Pitch, true);
    if (R_SUCCEEDED(rc)) rc = nvAddressSpaceMap(&g_space, nvMapGetHandle(&g_command_map), true, NvKind_Pitch, &g_command_iova);
    if (R_SUCCEEDED(rc) && (!g_command_iova || g_command_iova >= (UINT64_C(1) << 40)))
        rc = MAKERESULT(Module_Libnx, LibnxError_BadInput);
    if (R_FAILED(rc)) lv_resolve_close();
    return rc;
}

static Result submit_copy(const LvResolveBlit *blit, bool *submitted) {
    const unsigned words = lv_gpu_resolve_commands(g_commands, blit);
    armDCacheClean(g_commands, words * sizeof(g_commands[0]));
    nvioctl_gpfifo_entry entry = {.desc = g_command_iova};
    entry.desc32[1] |= words << 10;
    NvFence increment = {.value = LV_RESOLVE_SYNCPOINT_INCREMENTS};
    // One submission attempt. nvGpuChannelKickoff retries Busy for 100 ms at a time.
    Result rc = nvioctlChannel_KickoffPb(g_channel.base.fd, &entry, 1, BIT(2) | BIT(8), &increment);
    if (R_FAILED(rc)) return rc;
    *submitted = true;
    g_channel.fence.value += LV_RESOLVE_SYNCPOINT_INCREMENTS;
    rc = nvFenceWait(&g_channel.fence, ResolveBudgetUs);
    NvNotification error;
    if (R_SUCCEEDED(rc) && R_SUCCEEDED(nvGpuChannelGetErrorNotification(&g_channel, &error)))
        rc = MAKERESULT(Module_Libnx, LibnxError_IoError);
    return rc;
}

Result lv_resolve_c32(const LvViFrame *request, const LvCaptureSurface *surface,
                     void *destination, size_t capacity, LvResolveStage *stage) {
    const LvCapFrame *frame = &request->frame;
    *stage = LvResolveRange;
    const Result invalid = MAKERESULT(Module_Libnx, LibnxError_BadInput);
    if (!destination || ((uintptr_t)destination & (CommandBytes - 1)) || capacity > UINT32_MAX ||
        (capacity & (CommandBytes - 1)) || !surface->pitch_linear || capacity < surface->span ||
        !frame->nvmap_id || frame->block_height_log2 > 5 || frame->syncpt_id != NvKind_C32_2CRA ||
        (frame->offset & 255) || !request->fence_count || request->fence_count > LV_VI_MAX_FENCES)
        return invalid;

    NvMap source = {0}, output = {0};
    iova_t source_iova = 0, output_iova = 0;
    *stage = LvResolveImport;
    Result rc = nvMapLoadRemote(&source, frame->nvmap_id);
    if (R_FAILED(rc)) return rc;

    *stage = LvResolveRange;
    const u32 rows = 8u << frame->block_height_log2;
    const u64 span = (u64)frame->pitch * ((frame->height + rows - 1) & ~(rows - 1));
    if (span + frame->offset > nvMapGetSize(&source)) {
        rc = invalid;
        goto cleanup;
    }

    *stage = LvResolveChannel;
    rc = open_channel();
    if (R_FAILED(rc)) goto cleanup;

    *stage = LvResolveMap;
    rc = nvAddressSpaceMap(&g_space, nvMapGetHandle(&source), true, NvKind_C32_2CRA, &source_iova);
    if (R_SUCCEEDED(rc))
        rc = nvMapCreate(&output, destination, (u32)capacity, CommandBytes, NvKind_Pitch, true);
    if (R_SUCCEEDED(rc))
        rc = nvAddressSpaceMap(&g_space, nvMapGetHandle(&output), true, NvKind_Pitch, &output_iova);
    if (R_FAILED(rc)) goto cleanup;
    if (!source_iova || !output_iova || source_iova + frame->offset + span > (UINT64_C(1) << 40) ||
        output_iova + surface->span > (UINT64_C(1) << 40) ||
        nvGpuChannelGetSyncpointId(&g_channel) > 0xfff) {
        rc = invalid;
        goto cleanup;
    }

    *stage = LvResolveFence;
    const u64 start = armGetSystemTick();
    for (u32 i = 0; i < request->fence_count; ++i) {
        NvFence fence = {request->fences[i].id, request->fences[i].value};
        const u64 elapsed = armTicksToNs(armGetSystemTick() - start) / 1000;
        rc = nvFenceWait(&fence, elapsed < ResolveBudgetUs ? (s32)(ResolveBudgetUs - elapsed) : 0);
        if (R_FAILED(rc)) goto cleanup;
    }

    *stage = LvResolveSubmit;
    armDCacheFlush(destination, surface->span);
    const LvResolveBlit blit = {
        .source = source_iova + frame->offset, .destination = output_iova,
        .width = surface->width, .height = surface->height, .pitch = surface->pitch,
        .block_height_log2 = frame->block_height_log2, .syncpoint = nvGpuChannelGetSyncpointId(&g_channel),
    };
    bool submitted = false;
    rc = submit_copy(&blit, &submitted);
    if (submitted) {
        *stage = LvResolveWait;
        if (R_FAILED(rc)) {
            // Close the channel before releasing either mapping after a failed fence.
            lv_resolve_close();
        } else {
            armDCacheFlush(destination, surface->span);
        }
    }

cleanup:
    if (g_space.has_init && output_iova) nvAddressSpaceUnmap(&g_space, output_iova);
    if (g_space.has_init && source_iova) nvAddressSpaceUnmap(&g_space, source_iova);
    if (output.has_init) nvMapClose(&output);
    nvMapClose(&source);
    return rc;
}
