#pragma once

#include <stdint.h>

enum {
    LV_BITRATE_MIN_MBPS = 10,
    LV_BITRATE_DEFAULT_MBPS = 60,
    LV_BITRATE_MAX_MBPS = 100,
};

static inline uint32_t lv_bitrate_clamp(uint32_t mbps) {
    if (mbps < LV_BITRATE_MIN_MBPS) return LV_BITRATE_MIN_MBPS;
    if (mbps > LV_BITRATE_MAX_MBPS) return LV_BITRATE_MAX_MBPS;
    return mbps;
}

static inline uint32_t lv_h264_level(uint32_t mbps) {
    // High profile at Level 4.2 allows 62.5 Mbit/s. Level 5 covers 70..100 Mbit/s.
    return mbps <= 62u ? 42u : 50u;
}
