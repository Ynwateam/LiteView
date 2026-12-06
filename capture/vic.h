#pragma once
#include "surface.h"
#include <stdbool.h>
#include <stdint.h>

typedef struct {
    uint32_t width;
    uint32_t height;
    uint32_t pitch;
    uint32_t uv_offset;
    uint32_t size;
    void    *cpu_addr;
    NvMap    map;
    uint32_t iova;
    bool     mapped;
} LvVicNv12Buffer;

typedef struct {
    uint32_t channel;
    uint32_t syncpt;
    void    *ctrl_mem;
    NvMap    ctrl_map;
    uint32_t ctrl_iova;
    bool     initialized;
} LvVicContext;

typedef struct {
    Result      rc;
    const char *stage;
    uint32_t    width;
    uint32_t    height;
    uint32_t    elapsed_us;
    uint32_t    nv12_pitch;
    uint8_t     y0, u0, v0;
    uint8_t     y_center, u_center, v_center;
} LvVicProbe;

Result lv_vic_open_ex(LvVicContext *ctx, const char **stage_out);
Result lv_vic_open(LvVicContext *ctx);
void   lv_vic_close(LvVicContext *ctx);

Result lv_vic_alloc_nv12_ex(LvVicContext *ctx, uint32_t width, uint32_t height,
                            LvVicNv12Buffer *out, const char **stage_out);
Result lv_vic_alloc_nv12(LvVicContext *ctx, uint32_t width, uint32_t height, LvVicNv12Buffer *out);
void   lv_vic_free_nv12(LvVicContext *ctx, LvVicNv12Buffer *buf);

Result lv_vic_convert_rgba_to_nv12(LvVicContext *ctx,
                                   const LvCaptureSurface *src, uint32_t src_iova,
                                   const LvVicNv12Buffer *dst,
                                   uint32_t rgba_pixel_format);

typedef struct {
    uint32_t width;
    uint32_t height;
    uint32_t pitch;      /* Must be 256-byte aligned pitch-linear RGBA_8888 */
    uint32_t iova;       /* Mapped to VIC channel */
    uint32_t dst_x;
    uint32_t dst_y;
    uint32_t dst_w;
    uint32_t dst_h;
} LvVicOverlay;

Result lv_vic_convert_rgba_to_nv12_bl(LvVicContext *ctx,
                                      const LvCaptureSurface *src, uint32_t src_iova,
                                      uint32_t dst_w, uint32_t dst_h, uint32_t dst_pitch,
                                      uint32_t dst_iova, uint32_t dst_uv_offset,
                                      uint32_t dst_blk_height, uint32_t rgba_pixel_format);

Result lv_vic_convert_rgba_to_nv12_bl_ovl(LvVicContext *ctx,
                                          const LvCaptureSurface *src, uint32_t src_iova,
                                          uint32_t dst_w, uint32_t dst_h, uint32_t dst_pitch,
                                          uint32_t dst_iova, uint32_t dst_uv_offset,
                                          uint32_t dst_blk_height, uint32_t rgba_pixel_format,
                                          const LvVicOverlay *overlay);

Result lv_vic_submit_rgba_to_nv12_bl(LvVicContext *ctx,
                                     const LvCaptureSurface *src, uint32_t src_iova,
                                     uint32_t dst_w, uint32_t dst_h, uint32_t dst_pitch,
                                     uint32_t dst_iova, uint32_t dst_uv_offset,
                                     uint32_t dst_blk_height, uint32_t rgba_pixel_format,
                                     NvFence *completion);

Result lv_vic_submit_rgba_to_nv12_bl_ovl(LvVicContext *ctx,
                                         const LvCaptureSurface *src, uint32_t src_iova,
                                         uint32_t dst_w, uint32_t dst_h, uint32_t dst_pitch,
                                         uint32_t dst_iova, uint32_t dst_uv_offset,
                                         uint32_t dst_blk_height, uint32_t rgba_pixel_format,
                                         const LvVicOverlay *overlay,
                                         NvFence *completion);

Result lv_vic_probe_nv12(uint32_t width, uint32_t height, LvVicProbe *out);
