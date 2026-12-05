#ifndef LV_H264_H
#define LV_H264_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct {
    unsigned frameBits;
    uint32_t lastRef;
    bool trackReferences;
    bool haveRef;
    bool waiting;
} LVH264State;

typedef enum { LVH264Skip, LVH264Submit, LVH264Keyframe, LVH264Broken } LVH264Decision;

void LVH264Configure(LVH264State *state, const uint8_t *sps, size_t length);
LVH264Decision LVH264Inspect(LVH264State *state, const uint8_t *avcc, size_t length);
#endif
