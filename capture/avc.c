#include "avc.h"
#include <string.h>

typedef struct {
    size_t prefix, data, end;
} Nal;

static size_t start_code(const uint8_t *src, size_t size, size_t from, size_t *data) {
    for (size_t i = from; i + 2 < size; i++) {
        if (src[i] || src[i + 1]) continue;
        if (src[i + 2] == 1) {
            *data = i + 3;
            return i;
        }
        if (i + 3 < size && !src[i + 2] && src[i + 3] == 1) {
            *data = i + 4;
            return i;
        }
    }
    return size;
}

static bool next_nal(const uint8_t *src, size_t size, size_t *cursor, Nal *nal) {
    nal->prefix = start_code(src, size, *cursor, &nal->data);
    if (nal->prefix == size || nal->data == size) return false;
    size_t following_data;
    *cursor = start_code(src, size, nal->data, &following_data);
    nal->end = *cursor;
    while (nal->end > nal->data && !src[nal->end - 1]) nal->end--;
    return nal->end > nal->data;
}

/* The test fixture has an explicit Access Unit Delimiter on every frame.
 * A hardware backend should call lv_avc_send once per encoded output buffer. */
bool lv_next_aud_frame(const uint8_t *stream, size_t size, size_t *cursor,
                       const uint8_t **data, size_t *length) {
    size_t pos = *cursor, first = pos;
    bool started = false;
    Nal nal;
    if (pos >= size) return false;
    while (next_nal(stream, size, &pos, &nal)) {
        if ((stream[nal.data] & 31) != 9) continue;
        if (started) {
            *data = stream + first;
            *length = nal.prefix - first;
            *cursor = nal.prefix;
            return true;
        }
        started = true;
    }
    if (!started) return false;
    *data = stream + first;
    *length = size - first;
    *cursor = size;
    return true;
}

void lv_header(uint8_t dst[LV_HEADER_SIZE], uint8_t kind, uint32_t size, uint64_t pts) {
    memset(dst, 0, LV_HEADER_SIZE);
    memcpy(dst, "LV01", 4);
    dst[4] = kind;
    for (unsigned i = 0; i < 4; i++) dst[8 + i] = (uint8_t)(size >> (8 * i));
    for (unsigned i = 0; i < 8; i++) dst[12 + i] = (uint8_t)(pts >> (8 * i));
}

static bool update_parameter(uint8_t *set, size_t *set_size, size_t capacity,
                             const uint8_t *nal, size_t size, bool *wait_for_idr) {
    if (size > capacity) return false;
    if (*set_size != size || memcmp(set, nal, size)) {
        memcpy(set, nal, size);
        *set_size = size;
        *wait_for_idr = true;
    }
    return true;
}

LvAvcResult lv_avc_send(LvAvc *avc, const uint8_t *annex_b, size_t size, uint64_t pts,
                        uint8_t *scratch, size_t capacity, LvSendPacket send, void *ctx) {
    if (!size || size > LV_AVC_MAX_AU) goto bad_data;
    size_t cursor = 0, output_size = 0;
    bool idr = false, slices = false;
    Nal n;
    while (next_nal(annex_b, size, &cursor, &n)) {
        const uint8_t *src = annex_b + n.data;
        size_t length = n.end - n.data;
        if (src[0] & 128) goto bad_data;
        switch (src[0] & 31) {
            case 7:
                if (!update_parameter(avc->sps, &avc->sps_size, sizeof(avc->sps),
                                      src, length, &avc->wait_for_idr)) goto bad_data;
                continue;
            case 8:
                if (!update_parameter(avc->pps, &avc->pps_size, sizeof(avc->pps),
                                      src, length, &avc->wait_for_idr)) goto bad_data;
                continue;
            case 5:
                idr = true;
                /* fall through */
            case 1:
                slices = true;
                break;
            case 6:  /* SEI */
            case 12: /* filler, retained for the USB bitrate test */
                break;
            default:
                continue;
        }
        if (capacity - output_size < 4 || length > capacity - output_size - 4) goto bad_data;
        for (unsigned i = 0; i < 4; i++) scratch[output_size + i] = (uint8_t)(length >> (24 - 8 * i));
        memcpy(scratch + output_size + 4, src, length);
        output_size += length + 4;
    }
    if (!slices || !avc->sps_size || !avc->pps_size || (avc->wait_for_idr && !idr))
        return LV_AVC_SKIPPED;
    if (idr) {
        uint8_t settings[sizeof(avc->sps) + sizeof(avc->pps) + 4];
        size_t pos = 0;
        settings[pos++] = (uint8_t)(avc->sps_size >> 8);
        settings[pos++] = (uint8_t)avc->sps_size;
        memcpy(settings + pos, avc->sps, avc->sps_size);
        pos += avc->sps_size;
        settings[pos++] = (uint8_t)(avc->pps_size >> 8);
        settings[pos++] = (uint8_t)avc->pps_size;
        memcpy(settings + pos, avc->pps, avc->pps_size);
        pos += avc->pps_size;
        if (!send(ctx, LV_KIND_CONFIG, pts, settings, pos)) goto io_error;
    }
    if (!send(ctx, LV_KIND_VIDEO, pts, scratch, output_size)) goto io_error;
    avc->wait_for_idr = false;
    return LV_AVC_SENT;

bad_data:
    avc->wait_for_idr = true;
    return LV_AVC_BAD_DATA;
io_error:
    avc->wait_for_idr = true;
    return LV_AVC_IO_ERROR;
}
