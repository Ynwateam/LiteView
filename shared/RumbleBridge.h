#ifndef LV_RUMBLE_BRIDGE_H
#define LV_RUMBLE_BRIDGE_H

#include "InputReport.h"

#define LV_RUMBLE_PORT_NAME "lv:rum"
#define LV_NX_PROGRAM_ID UINT64_C(0x4200000000004c56)

enum { LVNpadPlayers = 8, LVNpadActuators = 2, LVNpadFullKeyStyle = 3 };

// One byte per Npad ID: zero or the LiteView slot plus one.
static inline unsigned lvRumbleRoute(uint64_t routes, unsigned player) {
    return player < LVNpadPlayers ? (routes >> (8u * player)) & 0xffu : 0;
}

static inline bool lvRumbleRoutesValid(uint64_t routes) {
    unsigned seen = 0;
    for (unsigned player = 0; player < LVNpadPlayers; ++player) {
        const unsigned route = lvRumbleRoute(routes, player);
        if (route > LVInputSlots || (route && (seen & (1u << route)))) return false;
        if (route) seen |= 1u << route;
    }
    return true;
}

// FullKey's vibration handle stores style, Npad ID and actuator in separate bytes.
static inline bool lvRumbleDevice(uint32_t handle, unsigned *player, unsigned *side) {
    *player = (handle >> 8) & 0xffu;
    *side = (handle >> 16) & 0xffu;
    return (handle & 0xffu) == LVNpadFullKeyStyle && *player < LVNpadPlayers && *side < LVNpadActuators;
}

typedef struct {
    LVInputRumble report;
    uint8_t observed;
    uint8_t reserved[3];
} LVRumbleSnapshot;

_Static_assert(sizeof(LVRumbleSnapshot) == 16, "Rumble poll response length");

#endif
