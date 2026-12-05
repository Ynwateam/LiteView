#ifndef LV_INPUT_REPORT_H
#define LV_INPUT_REPORT_H

#include <stdbool.h>
#include <stdint.h>
#include <string.h>

enum {
    LVInputSlots = 4,
    LVInputAxisMax = 32767,
    LVInputHomeRevision = 0x0101,
    LVInputLegacyButtonMask = 0xffff,
    LVInputButtonMask = LVInputLegacyButtonMask | (1u << 18),
};

enum {
    LVButtonA = 1u << 0, LVButtonB = 1u << 1,
    LVButtonX = 1u << 2, LVButtonY = 1u << 3,
    LVButtonLStick = 1u << 4, LVButtonRStick = 1u << 5,
    LVButtonL = 1u << 6, LVButtonR = 1u << 7,
    LVButtonZL = 1u << 8, LVButtonZR = 1u << 9,
    LVButtonPlus = 1u << 10, LVButtonMinus = 1u << 11,
    LVButtonLeft = 1u << 12, LVButtonUp = 1u << 13,
    LVButtonRight = 1u << 14, LVButtonDown = 1u << 15,
    LVButtonHome = 1u << 18,
};

// LVI1 is one little-endian bulk OUT packet, including at USB full speed.
typedef struct {
    uint32_t buttons;
    int16_t lx, ly, rx, ry;
} LVPadState;

typedef struct {
    char magic[4];
    uint32_t active;
    LVPadState pads[LVInputSlots];
} LVInputReport;

_Static_assert(sizeof(LVPadState) == 12 && sizeof(LVInputReport) == 56, "LVI1 wire layout");

static inline LVInputReport lvInputNeutral(void) {
    return (LVInputReport){.magic = {'L', 'V', 'I', '1'}};
}

static inline bool lvInputValid(const LVInputReport *report) {
    if (memcmp(report->magic, "LVI1", 4) || report->active >= (1u << LVInputSlots)) return false;
    for (unsigned i = 0; i < LVInputSlots; ++i) {
        const LVPadState *pad = &report->pads[i];
        if (pad->buttons & ~(uint32_t)LVInputButtonMask ||
            pad->lx == INT16_MIN || pad->ly == INT16_MIN ||
            pad->rx == INT16_MIN || pad->ry == INT16_MIN) return false;
    }
    return true;
}

#endif
