#pragma once

#include <stdint.h>
#include <string.h>

enum { LV_RESOLVE_COMMAND_WORDS = 64, LV_RESOLVE_SYNCPOINT_INCREMENTS = 2 };

typedef struct {
    uint64_t source, destination;
    uint32_t width, height, pitch, block_height_log2, syncpoint;
} LvResolveBlit;

// Maxwell GPFIFO incrementing methods, with offsets in words.
static inline uint32_t lv_gpu_method(uint32_t channel, uint32_t method, uint32_t count) {
    return (1u << 29) | (count << 16) | (channel << 13) | method;
}

static inline unsigned lv_gpu_resolve_commands(uint32_t *cmd, const LvResolveBlit *blit) {
    enum {
        Channel3D = 0, Channel2D = 3,
        SetObject = 0, SetDstFormat = 0x080, SetDstPitch = 0x085, SetSrcFormat = 0x08c, SetSrcWidth = 0x092,
        WaitForIdle = 0x044, SetOperation = 0x0ab, SetCompressionEnable = 0x0b5,
        SetCorralSize = 0x221, SetSampleMode = 0x223, SetDstX = 0x22c,
        SyncpointAction = 0x0b2, Flush3D = 0x451,
        Class2D = 0x902d, Class3D = 0xb197, FormatRGBA = 0xd5,
        LayoutPitch = 1, LayoutBlockLinear = 0, SourceCopy = 3,
    };
    const uint32_t words[] = {
        lv_gpu_method(Channel2D, SetObject, 1), Class2D,
        lv_gpu_method(Channel3D, SetObject, 1), Class3D,
        lv_gpu_method(Channel2D, SetDstFormat, 2), FormatRGBA, LayoutPitch,
        lv_gpu_method(Channel2D, SetDstPitch, 5), blit->pitch, blit->width, blit->height,
        (uint32_t)(blit->destination >> 32), (uint32_t)blit->destination,
        lv_gpu_method(Channel2D, SetSrcFormat, 4), FormatRGBA, LayoutBlockLinear, blit->block_height_log2 << 4, 1,
        lv_gpu_method(Channel2D, SetSrcWidth, 4), blit->pitch / 4, blit->height,
        (uint32_t)(blit->source >> 32), (uint32_t)blit->source,
        lv_gpu_method(Channel2D, SetOperation, 1), SourceCopy,
        lv_gpu_method(Channel2D, SetCompressionEnable, 1), 1,
        lv_gpu_method(Channel2D, SetCorralSize, 1), 0x3f,
        lv_gpu_method(Channel2D, SetSampleMode, 1), 0, // Point sample at pixel centres.
        lv_gpu_method(Channel2D, SetDstX, 12),
        0, 0, blit->width, blit->height, 0, 1, 0, 1, 0, 0, 0, 0, // 1:1, the last write triggers the copy.
        lv_gpu_method(Channel2D, WaitForIdle, 1), 0,
        lv_gpu_method(Channel3D, Flush3D, 1), 0,
        lv_gpu_method(Channel3D, SyncpointAction, 1), blit->syncpoint | (1u << 16) | (1u << 20),
        lv_gpu_method(Channel3D, SyncpointAction, 1), blit->syncpoint | (1u << 16) | (1u << 20),
    };
    _Static_assert(sizeof(words) <= LV_RESOLVE_COMMAND_WORDS * sizeof(uint32_t), "resolve command capacity");
    memcpy(cmd, words, sizeof(words));
    return sizeof(words) / sizeof(words[0]);
}
