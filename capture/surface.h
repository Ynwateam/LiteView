#pragma once
#include <switch.h>

typedef struct {
    uint32_t width, height, pitch, offset, span, block_height_log2;
    uint32_t id;
    uint32_t flip_y;
    bool pitch_linear;
} LvCaptureSurface;

typedef enum {
    LvImportFromId, LvImportSize, LvImportBounds, LvImportMap, LvImportAddress,
} LvImportStage;

typedef struct {
    NvMap map;
    uint32_t iova;
    bool mapped;
} LvSurfaceImport;

bool lv_describe_surface(const NvGraphicBuffer *buffer, LvCaptureSurface *surface);
Result lv_probe_surface(uint32_t width, uint32_t height, uint32_t *span, uint32_t *iova);
Result lv_surface_import(uint32_t channel, const LvCaptureSurface *surface,
                         LvSurfaceImport *out, LvImportStage *stage, uint32_t *reported_iova);
void lv_surface_release(uint32_t channel, LvSurfaceImport *source);
