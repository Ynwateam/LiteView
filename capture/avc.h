#ifndef LITEVIEW_CAPTURE_AVC_H
#define LITEVIEW_CAPTURE_AVC_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

enum { LV_AVC_MAX_AU = 2 * 1024 * 1024, LV_HEADER_SIZE = 20 };
enum { LV_KIND_CONFIG = 1, LV_KIND_VIDEO = 2, LV_KIND_DIAGNOSTIC = 4 };

typedef bool (*LvSendPacket)(void *ctx, uint8_t kind, uint64_t pts, const uint8_t *data, size_t size);

typedef struct {
    uint8_t sps[1024], pps[1024];
    size_t sps_size, pps_size;
    bool wait_for_idr;
} LvAvc;

typedef enum {
    LV_AVC_SENT,
    LV_AVC_SKIPPED,
    LV_AVC_BAD_DATA,
    LV_AVC_IO_ERROR
} LvAvcResult;

void lv_header(uint8_t dst[LV_HEADER_SIZE], uint8_t kind, uint32_t size, uint64_t pts);
bool lv_next_aud_frame(const uint8_t *stream, size_t size, size_t *cursor,
                       const uint8_t **data, size_t *length);
LvAvcResult lv_avc_send(LvAvc *avc, const uint8_t *annex_b, size_t size, uint64_t pts,
                        uint8_t *scratch, size_t capacity, LvSendPacket send, void *ctx);

#endif
