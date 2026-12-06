#include "vic.h"
#include "vic_drv.h"
#include <stdlib.h>
#include <string.h>

enum {
    LV_VIC_CLASS_ID         = 0x5D,
    LV_VIC_SET_CONTROL      = 0x704,
    LV_VIC_SET_CONFIG       = 0x708,
    LV_VIC_SET_OUT_LUMA     = 0x720,
    LV_VIC_SET_OUT_CHROMA_U = 0x724,
    LV_VIC_SET_SLOT0_LUMA   = 0x400,
    LV_VIC_SET_SLOT1_LUMA   = 0x460,
    LV_VIC_EXECUTE          = 0x300,

    LV_VIC_BLEND_SRCFACTC_K1              = 0,
    LV_VIC_BLEND_SRCFACTC_K1_TIMES_SRC    = 3,
    LV_VIC_BLEND_DSTFACTC_NEG_K1_TIMES_SRC = 4,
    LV_VIC_BLEND_DSTFACTC_ZERO            = 5,
    LV_VIC_BLEND_SRCFACTA_K1              = 0,
    LV_VIC_BLEND_DSTFACTA_NEG_K1_TIMES_SRC = 1,
    LV_VIC_BLEND_DSTFACTA_ZERO            = 2,

    LV_VIC_FMT_A8B8G8R8     = 32, /* Little-endian RGBA8888 */
    LV_VIC_FMT_A8R8G8B8     = 31, /* Little-endian BGRA8888 */
    LV_VIC_FMT_X8B8G8R8     = 36, /* Little-endian RGBX8888 */
    LV_VIC_FMT_NV12         = 67,

    LV_VIC_BLK_PITCH        = 0,
    LV_VIC_BLK_16BX2        = 1,
    LV_VIC_ALPHA_OPAQUE     = 0,

    LV_THI_INCR_SYNCPT      = 0x00,
    LV_THI_METHOD0          = 0x40,

    LV_VIC_CFG_OFFSET       = 0x000,
    LV_VIC_CMD_OFFSET       = 0x700, /* 256-byte aligned past sizeof(VicConfigStruct) = 0x610 */
    LV_VIC_CTRL_BYTES       = 0x1000,
    LV_VIC_NVMAP_ALIGN      = 0x10000,
};

static inline uint32_t align_up(uint32_t v, uint32_t a) {
    return (v + a - 1) & ~(a - 1);
}

static inline uint64_t pack_s20(int32_t v) {
    return (uint64_t)((uint32_t)v & 0xFFFFFu);
}

static uint32_t *push_thi_method(uint32_t *w, uint32_t method, uint32_t value) {
    *w++ = (1u << 28) | ((LV_THI_METHOD0 >> 2) << 16) | 2u;
    *w++ = method >> 2;
    *w++ = value;
    return w;
}

static Result map_to_channel(uint32_t channel, uint32_t handle, uint32_t *iova_out) {
    nvioctl_command_buffer_map m = { .handle = handle };
    Result rc = nvioctlChannel_MapCommandBuffer(channel, &m, 1, false);
    if (R_SUCCEEDED(rc)) *iova_out = m.iova;
    return rc;
}

static void unmap_from_channel(uint32_t channel, uint32_t handle, uint32_t iova) {
    nvioctl_command_buffer_map m = { .handle = handle, .iova = iova };
    nvioctlChannel_UnmapCommandBuffer(channel, &m, 1, false);
}

static uint32_t vic_pixel_format(uint32_t pixel_format) {
    switch (pixel_format) {
        case PIXEL_FORMAT_BGRA_8888: return LV_VIC_FMT_A8R8G8B8;
        case PIXEL_FORMAT_RGBX_8888: return LV_VIC_FMT_X8B8G8R8;
        case PIXEL_FORMAT_RGBA_8888:
        default:                     return LV_VIC_FMT_A8B8G8R8;
    }
}

Result lv_vic_open_ex(LvVicContext *ctx, const char **stage_out) {
    if (!ctx) return MAKERESULT(Module_Libnx, LibnxError_BadInput);
    memset(ctx, 0, sizeof(*ctx));
    const char *st = "vicOpen";

    Result rc = nvOpen(&ctx->channel, "/dev/nvhost-vic");
    if (R_FAILED(rc)) { if (stage_out) *stage_out = st; return rc; }

    st = "setNvmap";
    rc = nvioctlChannel_SetNvmapFd(ctx->channel, nvMapGetFd());
    if (R_SUCCEEDED(rc)) {
        st = "getSyncpt";
        rc = nvioctlChannel_GetSyncpt(ctx->channel, 0, &ctx->syncpt);
    }
    if (R_SUCCEEDED(rc)) {
        st = "ctrlAlloc";
        ctx->ctrl_mem = aligned_alloc(4096, LV_VIC_CTRL_BYTES);
        if (!ctx->ctrl_mem) rc = MAKERESULT(Module_Libnx, LibnxError_OutOfMemory);
    }
    if (R_SUCCEEDED(rc)) {
        st = "ctrlNvmap";
        memset(ctx->ctrl_mem, 0, LV_VIC_CTRL_BYTES);
        armDCacheClean(ctx->ctrl_mem, LV_VIC_CTRL_BYTES);
        rc = nvMapCreate(&ctx->ctrl_map, ctx->ctrl_mem, LV_VIC_CTRL_BYTES, LV_VIC_NVMAP_ALIGN, NvKind_Pitch, true);
    }
    if (R_SUCCEEDED(rc)) {
        st = "ctrlMap";
        rc = map_to_channel(ctx->channel, nvMapGetHandle(&ctx->ctrl_map), &ctx->ctrl_iova);
    }

    if (R_FAILED(rc)) {
        if (stage_out) *stage_out = st;
        lv_vic_close(ctx);
        return rc;
    }
    ctx->initialized = true;
    return 0;
}

Result lv_vic_open(LvVicContext *ctx) {
    return lv_vic_open_ex(ctx, NULL);
}

void lv_vic_close(LvVicContext *ctx) {
    if (!ctx) return;
    if (ctx->ctrl_iova && ctx->ctrl_map.has_init && ctx->channel) {
        unmap_from_channel(ctx->channel, nvMapGetHandle(&ctx->ctrl_map), ctx->ctrl_iova);
    }
    if (ctx->ctrl_map.has_init) nvMapClose(&ctx->ctrl_map);
    free(ctx->ctrl_mem);
    if (ctx->channel) nvClose(ctx->channel);
    memset(ctx, 0, sizeof(*ctx));
}

Result lv_vic_alloc_nv12_ex(LvVicContext *ctx, uint32_t width, uint32_t height,
                            LvVicNv12Buffer *out, const char **stage_out) {
    if (!ctx || !ctx->initialized || !out || !width || !height) {
        if (stage_out) *stage_out = "dstInput";
        return MAKERESULT(Module_Libnx, LibnxError_BadInput);
    }
    memset(out, 0, sizeof(*out));
    uint32_t aligned_h = align_up(height, 2);
    uint32_t pitch = align_up(width, 256); /* Pitch surfaces for VIC require 256B stride */
    uint32_t y_bytes = pitch * aligned_h;
    uint32_t uv_offset = align_up(y_bytes, 256);
    uint32_t uv_bytes = pitch * (aligned_h / 2);
    uint32_t total = align_up(uv_offset + uv_bytes, 4096);

    void *mem = aligned_alloc(4096, total);
    if (!mem) {
        if (stage_out) *stage_out = "dstMem";
        return MAKERESULT(Module_Libnx, LibnxError_OutOfMemory);
    }
    memset(mem, 0, total);
    armDCacheClean(mem, total);

    const char *st = "dstAlloc";
    Result rc = nvMapCreate(&out->map, mem, total, LV_VIC_NVMAP_ALIGN, NvKind_Pitch, true);
    if (R_SUCCEEDED(rc)) {
        st = "dstMap";
        rc = map_to_channel(ctx->channel, nvMapGetHandle(&out->map), &out->iova);
    }
    if (R_FAILED(rc)) {
        if (stage_out) *stage_out = st;
        if (out->map.has_init) nvMapClose(&out->map);
        free(mem);
        memset(out, 0, sizeof(*out));
        return rc;
    }

    out->width = width;
    out->height = aligned_h;
    out->pitch = pitch;
    out->uv_offset = uv_offset;
    out->size = total;
    out->cpu_addr = mem;
    out->mapped = true;
    return 0;
}

Result lv_vic_alloc_nv12(LvVicContext *ctx, uint32_t width, uint32_t height, LvVicNv12Buffer *out) {
    return lv_vic_alloc_nv12_ex(ctx, width, height, out, NULL);
}

void lv_vic_free_nv12(LvVicContext *ctx, LvVicNv12Buffer *buf) {
    if (!buf) return;
    if (buf->mapped && ctx && ctx->channel && buf->map.has_init) {
        unmap_from_channel(ctx->channel, nvMapGetHandle(&buf->map), buf->iova);
    }
    if (buf->map.has_init) nvMapClose(&buf->map);
    free(buf->cpu_addr);
    memset(buf, 0, sizeof(*buf));
}

static void fill_bt709_rgb_to_yuv_matrix(VicMatrixStruct *m) {
    memset(m, 0, sizeof(*m));
    /* Scale factor 2^(8 + 9) = 131072 for BT.709 RGB [0..1020] -> full-range YCbCr [0..1020]. */
    m->matrix_enable = 1;
    m->matrix_r_shift = 9;

    m->matrix_coeff00 = pack_s20(27866);
    m->matrix_coeff01 = pack_s20(93743);
    m->matrix_coeff02 = pack_s20(9463);
    m->matrix_coeff03 = pack_s20(0);

    m->matrix_coeff10 = pack_s20(-15017);
    m->matrix_coeff11 = pack_s20(-50518);
    m->matrix_coeff12 = pack_s20(65536);
    m->matrix_coeff13 = pack_s20(128 << 10);

    m->matrix_coeff20 = pack_s20(65536);
    m->matrix_coeff21 = pack_s20(-59525);
    m->matrix_coeff22 = pack_s20(-6009);
    m->matrix_coeff23 = pack_s20(128 << 10);
}

static Result vic_submit_nv12_convert(LvVicContext *ctx,
                                      const LvCaptureSurface *src, uint32_t src_iova,
                                      uint32_t dst_w, uint32_t dst_h, uint32_t dst_pitch,
                                      uint32_t dst_iova, uint32_t dst_uv_offset,
                                      uint32_t out_blk_kind, uint32_t out_blk_height,
                                      uint32_t rgba_pixel_format,
                                      const LvVicOverlay *overlay, NvFence *completion) {
    if (!ctx || !ctx->initialized || !src || !src_iova || !dst_iova || !dst_w || !dst_h || !dst_pitch) {
        return MAKERESULT(Module_Libnx, LibnxError_BadInput);
    }

    VicConfigStruct *cfg = (VicConfigStruct *)((uint8_t *)ctx->ctrl_mem + LV_VIC_CFG_OFFSET);
    memset(cfg, 0, sizeof(*cfg));

    uint32_t tile_rows = 8u << src->block_height_log2;
    uint32_t src_luma_w = src->pitch / 4u;
    uint32_t src_luma_h = src->pitch_linear ? src->height : align_up(src->height, tile_rows);
    uint32_t out_luma_h = (out_blk_kind == LV_VIC_BLK_16BX2)
                              ? align_up(dst_h, 8u << out_blk_height)
                              : dst_h;
    uint32_t out_chroma_h = (out_blk_kind == LV_VIC_BLK_16BX2)
                                ? align_up((dst_h + 1u) / 2u, 8u << out_blk_height)
                                : (dst_h / 2u);

    cfg->pipeConfig.DownsampleHoriz = 1u << 2;
    cfg->pipeConfig.DownsampleVert  = 1u << 2;

    cfg->outputConfig.AlphaFillMode    = LV_VIC_ALPHA_OPAQUE;
    cfg->outputConfig.OutputFlipY      = src->flip_y ? 1u : 0u;
    cfg->outputConfig.TargetRectLeft   = 0;
    cfg->outputConfig.TargetRectRight  = dst_w - 1;
    cfg->outputConfig.TargetRectTop    = 0;
    cfg->outputConfig.TargetRectBottom = dst_h - 1;

    cfg->outputSurfaceConfig.OutPixelFormat    = LV_VIC_FMT_NV12;
    cfg->outputSurfaceConfig.OutSurfaceWidth   = dst_w - 1;
    cfg->outputSurfaceConfig.OutSurfaceHeight  = dst_h - 1;
    cfg->outputSurfaceConfig.OutBlkKind        = out_blk_kind;
    cfg->outputSurfaceConfig.OutBlkHeight      = out_blk_height;
    cfg->outputSurfaceConfig.OutLumaWidth      = dst_pitch - 1;
    cfg->outputSurfaceConfig.OutLumaHeight     = out_luma_h - 1;
    cfg->outputSurfaceConfig.OutChromaWidth    = (dst_pitch / 2u) - 1;
    cfg->outputSurfaceConfig.OutChromaHeight   = out_chroma_h - 1;

    fill_bt709_rgb_to_yuv_matrix(&cfg->outColorMatrixStruct);

    VicSlotStruct *slot = &cfg->slotStruct[0];
    slot->slotConfig.SlotEnable         = 1;
    slot->slotConfig.CurrentFieldEnable = 1;
    slot->slotConfig.SoftClampLow       = 0;
    slot->slotConfig.SoftClampHigh      = 1023;
    slot->slotConfig.PlanarAlpha        = 1023;
    slot->slotConfig.ConstantAlpha      = 1;
    slot->slotConfig.SourceRectLeft     = 0;
    slot->slotConfig.SourceRectRight    = (src->width  - 1u) << 16;
    slot->slotConfig.SourceRectTop      = 0;
    slot->slotConfig.SourceRectBottom   = (src->height - 1u) << 16;
    slot->slotConfig.DestRectLeft       = 0;
    slot->slotConfig.DestRectRight      = dst_w - 1u;
    slot->slotConfig.DestRectTop        = 0;
    slot->slotConfig.DestRectBottom     = dst_h - 1u;

    slot->slotSurfaceConfig.SlotPixelFormat    = vic_pixel_format(rgba_pixel_format);
    slot->slotSurfaceConfig.SlotChromaLocHoriz = 0;
    slot->slotSurfaceConfig.SlotChromaLocVert  = 0;
    slot->slotSurfaceConfig.SlotBlkKind        = src->pitch_linear ? LV_VIC_BLK_PITCH : LV_VIC_BLK_16BX2;
    slot->slotSurfaceConfig.SlotBlkHeight      = src->pitch_linear ? 0u : src->block_height_log2;
    slot->slotSurfaceConfig.SlotCacheWidth     = src->pitch_linear ? 3u : 1u; /* 128Bx2 for pitch, 32Bx8 for 16Bx2 */
    slot->slotSurfaceConfig.SlotSurfaceWidth   = src->width - 1u;
    slot->slotSurfaceConfig.SlotSurfaceHeight  = src->height - 1u;
    slot->slotSurfaceConfig.SlotLumaWidth      = src_luma_w - 1u;
    slot->slotSurfaceConfig.SlotLumaHeight     = src_luma_h - 1u;
    slot->slotSurfaceConfig.SlotChromaWidth    = 0x3FFFu;
    slot->slotSurfaceConfig.SlotChromaHeight   = 0x3FFFu;

    const bool use_overlay = overlay && overlay->iova && overlay->width && overlay->height &&
                             overlay->pitch >= overlay->width * 4u &&
                             overlay->dst_w && overlay->dst_h &&
                             overlay->dst_x < dst_w && overlay->dst_y < dst_h;
    if (use_overlay) {
        slot->blendingSlotStruct.AlphaK1             = 1023;
        slot->blendingSlotStruct.SrcFactCMatchSelect = LV_VIC_BLEND_SRCFACTC_K1;
        slot->blendingSlotStruct.DstFactCMatchSelect = LV_VIC_BLEND_DSTFACTC_ZERO;
        slot->blendingSlotStruct.SrcFactAMatchSelect = LV_VIC_BLEND_SRCFACTA_K1;
        slot->blendingSlotStruct.DstFactAMatchSelect = LV_VIC_BLEND_DSTFACTA_ZERO;

        uint32_t ovl_r = overlay->dst_x + overlay->dst_w - 1u;
        uint32_t ovl_b = overlay->dst_y + overlay->dst_h - 1u;
        if (ovl_r >= dst_w) ovl_r = dst_w - 1u;
        if (ovl_b >= dst_h) ovl_b = dst_h - 1u;

        VicSlotStruct *ovl = &cfg->slotStruct[1];
        ovl->slotConfig.SlotEnable         = 1;
        ovl->slotConfig.CurrentFieldEnable = 1;
        ovl->slotConfig.FilterLengthX      = 1;
        ovl->slotConfig.FilterLengthY      = 1;
        ovl->slotConfig.SoftClampLow       = 0;
        ovl->slotConfig.SoftClampHigh      = 1023;
        ovl->slotConfig.PlanarAlpha        = 1023;
        ovl->slotConfig.ConstantAlpha      = 0; /* Per-pixel alpha from RGBA_8888 */
        ovl->slotConfig.SourceRectLeft     = 0;
        ovl->slotConfig.SourceRectRight    = (overlay->width - 1u) << 16;
        ovl->slotConfig.SourceRectTop      = src->flip_y ? ((overlay->height - 1u) << 16) : 0u;
        ovl->slotConfig.SourceRectBottom   = src->flip_y ? 0u : ((overlay->height - 1u) << 16);
        ovl->slotConfig.DestRectLeft       = overlay->dst_x;
        ovl->slotConfig.DestRectRight      = ovl_r;
        ovl->slotConfig.DestRectTop        = overlay->dst_y;
        ovl->slotConfig.DestRectBottom     = ovl_b;

        ovl->slotSurfaceConfig.SlotPixelFormat    = LV_VIC_FMT_A8B8G8R8;
        ovl->slotSurfaceConfig.SlotChromaLocHoriz = 0;
        ovl->slotSurfaceConfig.SlotChromaLocVert  = 0;
        ovl->slotSurfaceConfig.SlotBlkKind        = LV_VIC_BLK_PITCH;
        ovl->slotSurfaceConfig.SlotBlkHeight      = 0;
        ovl->slotSurfaceConfig.SlotCacheWidth     = 3; /* 128Bx2 for pitch */
        ovl->slotSurfaceConfig.SlotSurfaceWidth   = overlay->width - 1u;
        ovl->slotSurfaceConfig.SlotSurfaceHeight  = overlay->height - 1u;
        ovl->slotSurfaceConfig.SlotLumaWidth      = (overlay->pitch / 4u) - 1u;
        ovl->slotSurfaceConfig.SlotLumaHeight     = overlay->height - 1u;
        ovl->slotSurfaceConfig.SlotChromaWidth    = 0x3FFFu;
        ovl->slotSurfaceConfig.SlotChromaHeight   = 0x3FFFu;

        ovl->blendingSlotStruct.AlphaK1             = 1023;
        ovl->blendingSlotStruct.SrcFactCMatchSelect = LV_VIC_BLEND_SRCFACTC_K1_TIMES_SRC;
        ovl->blendingSlotStruct.DstFactCMatchSelect = LV_VIC_BLEND_DSTFACTC_NEG_K1_TIMES_SRC;
        ovl->blendingSlotStruct.SrcFactAMatchSelect = LV_VIC_BLEND_SRCFACTA_K1;
        ovl->blendingSlotStruct.DstFactAMatchSelect = LV_VIC_BLEND_DSTFACTA_NEG_K1_TIMES_SRC;
    }

    uint32_t *cmds = (uint32_t *)((uint8_t *)ctx->ctrl_mem + LV_VIC_CMD_OFFSET);
    uint32_t *w = cmds;
    *w++ = (0u << 28) | ((uint32_t)LV_VIC_CLASS_ID << 6); /* HCFSETCL class 0x5D */
    w = push_thi_method(w, LV_VIC_SET_CONTROL,
                        ((uint32_t)(sizeof(VicConfigStruct) >> 4) << 16) | (1u << 8) | 1u);
    w = push_thi_method(w, LV_VIC_SET_CONFIG, (ctx->ctrl_iova + LV_VIC_CFG_OFFSET) >> 8);
    w = push_thi_method(w, LV_VIC_SET_SLOT0_LUMA, (src_iova + src->offset) >> 8);
    if (use_overlay) {
        w = push_thi_method(w, LV_VIC_SET_SLOT1_LUMA, overlay->iova >> 8);
    }
    w = push_thi_method(w, LV_VIC_SET_OUT_LUMA, dst_iova >> 8);
    w = push_thi_method(w, LV_VIC_SET_OUT_CHROMA_U, (dst_iova + dst_uv_offset) >> 8);
    w = push_thi_method(w, LV_VIC_EXECUTE, 1u << 8); /* AWAKEN ENABLE */
    *w++ = (2u << 28) | ((LV_THI_INCR_SYNCPT >> 2) << 16) | 1u; /* HCFNONINCR */
    *w++ = (1u << 8) | (ctx->syncpt & 0xFFu); /* COND_OP_DONE */

    uint32_t words = (uint32_t)(w - cmds);
    armDCacheClean(ctx->ctrl_mem, LV_VIC_CTRL_BYTES);

    nvioctl_cmdbuf cb = {
        .mem    = nvMapGetHandle(&ctx->ctrl_map),
        .offset = LV_VIC_CMD_OFFSET,
        .words  = words,
    };
    nvioctl_syncpt_incr incr = {
        .syncpt_id    = ctx->syncpt,
        .syncpt_incrs = 1,
    };
    return nvioctlChannel_Submit(ctx->channel, &cb, 1, NULL, NULL, 0, &incr, 1, completion, 1);
}

Result lv_vic_convert_rgba_to_nv12(LvVicContext *ctx,
                                   const LvCaptureSurface *src, uint32_t src_iova,
                                   const LvVicNv12Buffer *dst,
                                   uint32_t rgba_pixel_format) {
    if (!dst) return MAKERESULT(Module_Libnx, LibnxError_BadInput);
    NvFence fence = {0};
    Result rc = vic_submit_nv12_convert(ctx, src, src_iova,
                                        dst->width, dst->height, dst->pitch,
                                        dst->iova, dst->uv_offset,
                                        LV_VIC_BLK_PITCH, 0u, rgba_pixel_format, NULL, &fence);
    return R_FAILED(rc) ? rc : nvFenceWait(&fence, 500000);
}

Result lv_vic_convert_rgba_to_nv12_bl(LvVicContext *ctx,
                                      const LvCaptureSurface *src, uint32_t src_iova,
                                      uint32_t dst_w, uint32_t dst_h, uint32_t dst_pitch,
                                      uint32_t dst_iova, uint32_t dst_uv_offset,
                                      uint32_t dst_blk_height, uint32_t rgba_pixel_format) {
    return lv_vic_convert_rgba_to_nv12_bl_ovl(ctx, src, src_iova, dst_w, dst_h, dst_pitch,
                                              dst_iova, dst_uv_offset, dst_blk_height,
                                              rgba_pixel_format, NULL);
}

Result lv_vic_convert_rgba_to_nv12_bl_ovl(LvVicContext *ctx,
                                          const LvCaptureSurface *src, uint32_t src_iova,
                                          uint32_t dst_w, uint32_t dst_h, uint32_t dst_pitch,
                                          uint32_t dst_iova, uint32_t dst_uv_offset,
                                          uint32_t dst_blk_height, uint32_t rgba_pixel_format,
                                          const LvVicOverlay *overlay) {
    NvFence fence = {0};
    Result rc = lv_vic_submit_rgba_to_nv12_bl_ovl(ctx, src, src_iova, dst_w, dst_h, dst_pitch,
                                                dst_iova, dst_uv_offset, dst_blk_height,
                                                rgba_pixel_format, overlay, &fence);
    return R_FAILED(rc) ? rc : nvFenceWait(&fence, 500000);
}

Result lv_vic_submit_rgba_to_nv12_bl(LvVicContext *ctx,
                                     const LvCaptureSurface *src, uint32_t src_iova,
                                     uint32_t dst_w, uint32_t dst_h, uint32_t dst_pitch,
                                     uint32_t dst_iova, uint32_t dst_uv_offset,
                                     uint32_t dst_blk_height, uint32_t rgba_pixel_format,
                                     NvFence *completion) {
    return lv_vic_submit_rgba_to_nv12_bl_ovl(ctx, src, src_iova, dst_w, dst_h, dst_pitch,
                                             dst_iova, dst_uv_offset, dst_blk_height,
                                             rgba_pixel_format, NULL, completion);
}

Result lv_vic_submit_rgba_to_nv12_bl_ovl(LvVicContext *ctx,
                                         const LvCaptureSurface *src, uint32_t src_iova,
                                         uint32_t dst_w, uint32_t dst_h, uint32_t dst_pitch,
                                         uint32_t dst_iova, uint32_t dst_uv_offset,
                                         uint32_t dst_blk_height, uint32_t rgba_pixel_format,
                                         const LvVicOverlay *overlay,
                                         NvFence *completion) {
    if (!completion) return MAKERESULT(Module_Libnx, LibnxError_BadInput);
    return vic_submit_nv12_convert(ctx, src, src_iova,
                                   dst_w, dst_h, dst_pitch,
                                   dst_iova, dst_uv_offset,
                                   LV_VIC_BLK_16BX2, dst_blk_height, rgba_pixel_format,
                                   overlay, completion);
}

Result lv_vic_probe_nv12(uint32_t width, uint32_t height, LvVicProbe *out) {
    if (!out || !width || !height || width > 1920 || height > 1080) {
        return MAKERESULT(Module_Libnx, LibnxError_BadInput);
    }
    memset(out, 0, sizeof(*out));
    out->width = width;
    out->height = height;
    out->stage = "nvInit";

    const uint32_t block_log2 = 4;
    const uint32_t block_rows = 8u << block_log2;
    uint32_t pitch = align_up(width * 4u, 64u);
    uint32_t rows = align_up(height, block_rows);
    uint32_t rgba_size = align_up(pitch * rows, 4096u);

    Result rc = nvInitialize();
    if (R_FAILED(rc)) { out->rc = rc; return rc; }

    out->stage = "nvFence";
    rc = nvFenceInit();
    if (R_FAILED(rc)) { nvExit(); out->rc = rc; return rc; }

    out->stage = "nvMapInit";
    rc = nvMapInit();
    if (R_FAILED(rc)) { nvFenceExit(); nvExit(); out->rc = rc; return rc; }

    LvVicContext vic = {0};
    LvVicNv12Buffer dst = {0};
    NvMap owner = {0}, imported = {0};
    uint32_t src_iova = 0;
    void *pixels = aligned_alloc(4096u, rgba_size);
    if (!pixels) {
        out->stage = "pxMem";
        rc = MAKERESULT(Module_Libnx, LibnxError_OutOfMemory);
    }

    if (R_SUCCEEDED(rc)) {
        out->stage = "ownerAlloc";
        /* Fill solid (R=64, G=192, B=128, A=255): invariant to block-linear swizzle, distinguishes R/G/B swaps. */
        uint32_t *px = (uint32_t *)pixels;
        uint32_t count = rgba_size / 4u;
        for (uint32_t i = 0; i < count; i++) px[i] = 0xFF80C040u;
        armDCacheClean(pixels, rgba_size);
        rc = nvMapCreate(&owner, pixels, rgba_size, LV_VIC_NVMAP_ALIGN, NvKind_Generic_16BX2, true);
    }

    NvGraphicBuffer gfx = {
        .nvmap_id = (s32)nvMapGetId(&owner),
        .magic = 0xDAFFCAFFu, .format = PIXEL_FORMAT_RGBA_8888,
        .total_size = rgba_size, .num_planes = 1,
        .planes = {{
            .width = width, .height = height, .layout = NvLayout_BlockLinear,
            .pitch = pitch, .kind = NvKind_Generic_16BX2, .block_height_log2 = block_log2,
            .size = (uint64_t)pitch * rows,
        }}
    };
    LvCaptureSurface surf = {0};
    if (R_SUCCEEDED(rc) && !lv_describe_surface(&gfx, &surf)) {
        out->stage = "describe";
        rc = MAKERESULT(Module_Libnx, LibnxError_BadInput);
    }
    NvMap *src_map = &owner;
    if (R_SUCCEEDED(rc)) {
        out->stage = "fromId";
        rc = nvMapLoadRemote(&imported, surf.id);
        if (R_SUCCEEDED(rc)) {
            src_map = &imported;
        } else if (rc == MAKERESULT(Module_LibnxNvidia, LibnxNvidiaError_BadValue)) {
            /* Horizon rejects NVMAP_IOC_FROM_ID on self-owned IDs; map owner handle in single-process test. */
            src_map = &owner;
            rc = 0;
        }
    }
    if (R_SUCCEEDED(rc)) rc = lv_vic_open_ex(&vic, &out->stage);
    if (R_SUCCEEDED(rc)) { out->stage = "srcMap"; rc = map_to_channel(vic.channel, nvMapGetHandle(src_map), &src_iova); }
    if (R_SUCCEEDED(rc)) rc = lv_vic_alloc_nv12_ex(&vic, width, height, &dst, &out->stage);

    if (R_SUCCEEDED(rc)) {
        out->stage = "submit";
        uint64_t t0 = armGetSystemTick();
        rc = lv_vic_convert_rgba_to_nv12(&vic, &surf, src_iova, &dst, PIXEL_FORMAT_RGBA_8888);
        uint64_t t1 = armGetSystemTick();
        out->elapsed_us = (uint32_t)(armTicksToNs(t1 - t0) / 1000ULL);
        if (R_SUCCEEDED(rc)) out->stage = "ok";
    }

    if (R_SUCCEEDED(rc)) {
        armDCacheFlush(dst.cpu_addr, dst.size);
        const uint8_t *y_plane = (const uint8_t *)dst.cpu_addr;
        const uint8_t *uv_plane = (const uint8_t *)dst.cpu_addr + dst.uv_offset;
        out->nv12_pitch = dst.pitch;
        out->y0 = y_plane[0];
        out->u0 = uv_plane[0];
        out->v0 = uv_plane[1];
        uint32_t cx = (width / 2u) & ~1u;
        uint32_t cy = (height / 2u) & ~1u;
        out->y_center = y_plane[cy * dst.pitch + cx];
        out->u_center = uv_plane[(cy / 2u) * dst.pitch + cx];
        out->v_center = uv_plane[(cy / 2u) * dst.pitch + cx + 1u];
    }

    if (src_iova && vic.initialized && src_map->has_init) {
        unmap_from_channel(vic.channel, nvMapGetHandle(src_map), src_iova);
    }
    lv_vic_free_nv12(&vic, &dst);
    lv_vic_close(&vic);
    if (imported.has_init) nvMapClose(&imported);
    if (owner.has_init) nvMapClose(&owner);
    free(pixels);
    nvMapExit();
    nvFenceExit();
    nvExit();

    out->rc = rc;
    return rc;
}
