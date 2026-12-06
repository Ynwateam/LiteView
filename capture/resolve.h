#pragma once

#include <switch.h>
#include "bridge.h"
#include "surface.h"

typedef enum {
    LvResolveImport, LvResolveRange, LvResolveChannel, LvResolveMap, LvResolveFence, LvResolveSubmit, LvResolveWait,
} LvResolveStage;

Result lv_resolve_c32(const LvViFrame *frame, const LvCaptureSurface *surface,
                     void *destination, size_t capacity, LvResolveStage *stage);
void lv_resolve_close(void);
