#include "surface.h"
#include <stdlib.h>
#include <string.h>

enum { LV_GOB_BYTES = 64, LV_GOB_ROWS = 8, LV_PAGE_SIZE = 4096 };

static Result invalid_surface(void) {
    return MAKERESULT(Module_Libnx, LibnxError_BadInput);
}

bool lv_describe_surface(const NvGraphicBuffer *buffer, LvCaptureSurface *surface) {
    if (!buffer || buffer->magic != 0xDAFFCAFF || buffer->nvmap_id <= 0 ||
        buffer->num_planes != 1) return false;
    const NvSurface *plane = &buffer->planes[0];
    if (buffer->format != PIXEL_FORMAT_RGBA_8888 &&
        buffer->format != PIXEL_FORMAT_RGBX_8888 &&
        buffer->format != PIXEL_FORMAT_BGRA_8888) return false;
    if (plane->layout != NvLayout_BlockLinear || plane->kind != NvKind_Generic_16BX2 ||
        !plane->width || !plane->height || plane->block_height_log2 > 5 ||
        plane->width > 1920 || plane->height > 1080 ||
        plane->pitch < plane->width * 4 || plane->pitch % LV_GOB_BYTES ||
        plane->offset % LV_GOB_BYTES) return false;

    uint32_t tile_rows = LV_GOB_ROWS << plane->block_height_log2;
    uint32_t padded_rows = (plane->height + tile_rows - 1) & ~(tile_rows - 1);
    uint64_t span = (uint64_t)plane->pitch * padded_rows;
    if (span > plane->size || span + plane->offset > buffer->total_size) return false;

    *surface = (LvCaptureSurface){
        .width = plane->width, .height = plane->height, .pitch = plane->pitch,
        .offset = plane->offset, .span = (uint32_t)span, .block_height_log2 = plane->block_height_log2,
        .id = (uint32_t)buffer->nvmap_id
    };
    return true;
}

/* Probe a surface we own. This is intentionally a mapping test and never
 * submits GPU work; the cross-process case must be verified independently. */
Result lv_probe_surface(uint32_t width, uint32_t height, uint32_t *span, uint32_t *iova) {
    if (!width || !height || width > 1920 || height > 1080) return invalid_surface();
    const uint32_t height_log2 = 4;
    const uint32_t block_rows = LV_GOB_ROWS << height_log2;
    uint32_t pitch = (width * 4 + LV_GOB_BYTES - 1) & ~(LV_GOB_BYTES - 1);
    uint32_t rows = (height + block_rows - 1) & ~(block_rows - 1);
    uint32_t size = (pitch * rows + LV_PAGE_SIZE - 1) & ~(LV_PAGE_SIZE - 1);
    Result rc = nvInitialize();
    if (R_FAILED(rc)) return rc;
    rc = nvMapInit();
    if (R_FAILED(rc)) {
        nvExit();
        return rc;
    }

    void *pixels = aligned_alloc(LV_PAGE_SIZE, size);
    NvMap owner = {0}, imported = {0};
    uint32_t channel = 0;
    bool channel_open = false;
    if (!pixels) rc = MAKERESULT(Module_Libnx, LibnxError_OutOfMemory);
    if (R_SUCCEEDED(rc)) {
        memset(pixels, 0, size);
        armDCacheClean(pixels, size);
        rc = nvMapCreate(&owner, pixels, size, 0x10000, NvKind_Generic_16BX2, true);
    }
    NvGraphicBuffer input = {
        .nvmap_id = (s32)nvMapGetId(&owner),
        .magic = 0xDAFFCAFF, .format = PIXEL_FORMAT_RGBA_8888,
        .total_size = size, .num_planes = 1,
        .planes = {{
            .width = width, .height = height, .layout = NvLayout_BlockLinear,
            .pitch = pitch, .kind = NvKind_Generic_16BX2, .block_height_log2 = height_log2,
            .size = (uint64_t)pitch * rows,
        }}
    };
    LvCaptureSurface geometry;
    if (R_SUCCEEDED(rc) && !lv_describe_surface(&input, &geometry)) rc = invalid_surface();
    bool use_owner = false;
    if (R_SUCCEEDED(rc)) {
        rc = nvMapLoadRemote(&imported, geometry.id);
        if (rc == MAKERESULT(Module_LibnxNvidia, LibnxNvidiaError_BadValue)) {
            /* Horizon NVMAP_IOC_FROM_ID rejects importing an ID owned by the caller process. */
            use_owner = true;
            rc = 0;
        }
    }
    if (R_SUCCEEDED(rc) && !use_owner && nvMapGetSize(&imported) < geometry.span) rc = invalid_surface();
    if (R_SUCCEEDED(rc)) {
        rc = nvOpen(&channel, "/dev/nvhost-vic");
        channel_open = R_SUCCEEDED(rc);
    }
    if (R_SUCCEEDED(rc)) rc = nvioctlChannel_SetNvmapFd(channel, nvMapGetFd());
    if (R_SUCCEEDED(rc)) {
        NvMap *src_map = use_owner ? &owner : &imported;
        nvioctl_command_buffer_map map = { .handle = nvMapGetHandle(src_map) };
        rc = nvioctlChannel_MapCommandBuffer(channel, &map, 1, false);
        if (R_SUCCEEDED(rc)) {
            *span = geometry.span;
            *iova = map.iova;
            rc = nvioctlChannel_UnmapCommandBuffer(channel, &map, 1, false);
        }
    }

    if (channel_open) nvClose(channel);
    if (imported.has_init) nvMapClose(&imported);
    if (owner.has_init) nvMapClose(&owner);
    free(pixels);
    nvMapExit();
    nvExit();
    return rc;
}
void lv_surface_release(uint32_t channel, LvSurfaceImport *source) {
    if (source->mapped) {
        nvioctl_command_buffer_map map = { .handle = nvMapGetHandle(&source->map), .iova = source->iova };
        nvioctlChannel_UnmapCommandBuffer(channel, &map, 1, false);
    }
    if (source->map.has_init) nvMapClose(&source->map);
    *source = (LvSurfaceImport){0};
}

Result lv_surface_import(uint32_t channel, const LvCaptureSurface *surface,
                         LvSurfaceImport *out, LvImportStage *stage, uint32_t *reported_iova) {
    *out = (LvSurfaceImport){0};
    *stage = LvImportFromId;
    *reported_iova = 0;
    const Result invalid = MAKERESULT(Module_Libnx, LibnxError_BadInput);
    if (!surface->id || !surface->span || (surface->offset & 255u)) return invalid;

    const uint32_t fd = nvMapGetFd();
    Result rc = nvioctlNvmap_FromId(fd, surface->id, &out->map.handle);
    if (R_FAILED(rc)) return rc;
    out->map.has_init = true;
    out->map.id = surface->id;

    // VIC uses the tiling from the registered surface. Only the allocation
    // size has to be queried from nvmap before pinning the imported buffer.
    *stage = LvImportSize;
    rc = nvioctlNvmap_Param(fd, out->map.handle, NvMapParam_Size, &out->map.size);
    if (R_SUCCEEDED(rc)) {
        *stage = LvImportBounds;
        if (surface->offset >= out->map.size || surface->span > out->map.size - surface->offset) rc = invalid;
    }
    if (R_SUCCEEDED(rc)) {
        *stage = LvImportMap;
        nvioctl_command_buffer_map map = { .handle = out->map.handle };
        rc = nvioctlChannel_MapCommandBuffer(channel, &map, 1, false);
        if (R_SUCCEEDED(rc)) {
            out->mapped = true;
            out->iova = map.iova;
            *reported_iova = map.iova;
            if (!map.iova || (map.iova & 255u) ||
                (uint64_t)map.iova + surface->offset + surface->span - 1u > UINT32_MAX) {
                *stage = LvImportAddress;
                rc = MAKERESULT(Module_LibnxNvidia, LibnxNvidiaError_InvalidAddress);
            }
        }
    }
    if (R_FAILED(rc)) lv_surface_release(channel, out);
    return rc;
}

