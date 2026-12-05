#include "avc.h"
#include <stdio.h>
#include <stdlib.h>

static bool write_packet(void *ctx, uint8_t kind, uint64_t pts, const uint8_t *data, size_t size) {
    FILE *file = ctx;
    uint8_t header[LV_HEADER_SIZE];
    lv_header(header, kind, (uint32_t)size, pts);
    return fwrite(header, 1, sizeof(header), file) == sizeof(header) &&
           fwrite(data, 1, size, file) == size;
}

int main(int argc, char **argv) {
    if (argc != 2) return 1;
    FILE *file = fopen(argv[1], "rb");
    if (!file) return 2;
    if (fseek(file, 0, SEEK_END)) return 3;
    long size = ftell(file);
    if (size <= 0 || size > 16 * 1024 * 1024 || fseek(file, 0, SEEK_SET)) return 4;
    uint8_t *stream = malloc((size_t)size);
    uint8_t *scratch = malloc(LV_AVC_MAX_AU);
    if (!stream || !scratch || fread(stream, 1, (size_t)size, file) != (size_t)size) return 5;
    fclose(file);
    LvAvc avc = { .wait_for_idr = true };
    size_t cursor = 0, length;
    uint64_t index = 0;
    const uint8_t *data;
    while (lv_next_aud_frame(stream, (size_t)size, &cursor, &data, &length)) {
        if (lv_avc_send(&avc, data, length, index * 1000000 / 60, scratch,
                        LV_AVC_MAX_AU, write_packet, stdout) != LV_AVC_SENT) return 6;
        index++;
    }
    free(scratch);
    free(stream);
    return cursor == (size_t)size && index > 0 && !fflush(stdout) ? 0 : 7;
}
