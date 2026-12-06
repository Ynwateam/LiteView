#include "input.h"
#include "../../shared/RumbleBridge.h"
#include <stdalign.h>
#include <math.h>

#define LV_INPUT_TIMEOUT_NS 2000000000ULL
#define LV_INPUT_RETRY_NS   1000000000ULL
#define LV_INPUT_CHECK_NS   5000000000ULL
#define LV_USB_WAIT_NS        25000000ULL
#define LV_MOTION_TIMEOUT_NS 750000000ULL
#define LV_RUMBLE_PERIOD_NS   25000000ULL
#define LV_RUMBLE_REFRESH_NS  75000000ULL

// Each DMA transfer owns an entire page. HDLS also needs page-aligned transfer memory.
alignas(0x1000) static u8 g_input_dma[0x1000];
alignas(0x1000) static u8 g_hdls_work[0x1000];
_Static_assert(sizeof(HiddbgHdlsStateList) <= sizeof(g_hdls_work), "HDLS work buffer");

typedef struct {
    HiddbgHdlsHandle handle;
    LVPadState last;
    LVPadMotion lastMotion;
    bool motionActive;
    u64 retry;
    u64 next_check;
    bool attached;
    bool applied;
} Pad;

typedef struct {
    HiddbgHdlsSessionId session;
    Pad pads[LVInputSlots];
    bool open;
    bool rumbleOpen;
    Service rumbleBridge;
    bool rumblePermitted;
    u64 rumblePermitCheck;
    u64 bridgeRetry;
    u64 lastRoutes;
    bool rumbleReadLogged;
    bool rumbleSignalLogged;
    u64 retry;
    u64 rumbleRetry;
} Pads;

static HiddbgHdlsState hidState(LVPadState pad) {
    return (HiddbgHdlsState){
        .battery_level = 4,
        .flags = 1,
        .buttons = pad.buttons,
        .analog_stick_l = {pad.lx, pad.ly},
        .analog_stick_r = {pad.rx, pad.ry},
    };
}

_Static_assert((unsigned)LVButtonA == (unsigned)HidNpadButton_A &&
               (unsigned)LVButtonDown == (unsigned)HidNpadButton_Down &&
               (unsigned)LVButtonHome == (unsigned)HiddbgNpadButton_Home, "Npad wire bits");

static void detachPads(Pads *pads, void (*log)(const char *, Result)) {
    if (!pads->open) return;
    HiddbgHdlsState neutral = hidState((LVPadState){0});
    for (unsigned i = 0; i < LVInputSlots; ++i) {
        Pad *pad = &pads->pads[i];
        if (!pad->attached) continue;
        hiddbgSetHdlsState(pad->handle, &neutral);
        Result rc = hiddbgDetachHdlsVirtualDevice(pad->handle);
        if (R_FAILED(rc)) log("input_detach", rc);
        *pad = (Pad){0};
    }
}

static u32 bodyColor(unsigned slot) {
    return 0x4c5600ffu | (slot << 8);
}

static u32 buttonColor(unsigned slot) {
    return 0x4c5700ffu | (slot << 8);
}

static void closeRumble(Pads *pads) {
    serviceClose(&pads->rumbleBridge);
    pads->lastRoutes = 0;
    pads->rumblePermitCheck = 0;
    if (!pads->rumbleOpen) return;
    hidExit();
    pads->rumbleOpen = false;
}

static u8 vibrationAmplitude(float value) {
    if (!isfinite(value) || value <= 0.0f) return 0;
    if (value >= 1.0f) return 255;
    return (u8)(value * 255.0f + 0.5f);
}

static LVInputRumble readRumble(Pads *pads, u8 mask, u64 now, void (*log)(const char *, Result)) {
    LVInputRumble report = lvInputRumbleNeutral();
    if (!mask || !pads->open) {
        closeRumble(pads);
        return report;
    }
    if (!pads->rumbleOpen) {
        if (now < pads->rumbleRetry) return report;
        pads->rumbleRetry = now + LV_INPUT_RETRY_NS;
        const Result rc = hidInitialize();
        log("input_rumble_hid", rc);
        if (R_FAILED(rc)) return report;
        pads->rumbleOpen = true;
        static const HidNpadIdType players[LVNpadPlayers] = {
            HidNpadIdType_No1, HidNpadIdType_No2, HidNpadIdType_No3, HidNpadIdType_No4,
            HidNpadIdType_No5, HidNpadIdType_No6, HidNpadIdType_No7, HidNpadIdType_No8,
        };
        Result setup = hidSetSupportedNpadStyleSet(HidNpadStyleTag_NpadFullKey);
        if (R_SUCCEEDED(setup)) setup = hidSetSupportedNpadIdType(players, LVNpadPlayers);
        if (R_SUCCEEDED(setup)) {
            const struct { u32 revision, padding; u64 aruid; } activate = {
                hosversionAtLeast(18, 0, 0) ? 5 : hosversionAtLeast(8, 0, 0) ? 3 : 2,
                0, appletGetAppletResourceUserId(),
            };
            setup = serviceDispatchIn(hidGetServiceSession(), 109, activate, .in_send_pid = true);
        }
        if (R_FAILED(setup)) log("input_rumble_npad", setup);
    }

    if (now >= pads->rumblePermitCheck) {
        pads->rumblePermitCheck = now + LV_INPUT_RETRY_NS;
        bool permitted = false;
        pads->rumblePermitted = R_SUCCEEDED(hidIsVibrationPermitted(&permitted)) && permitted;
    }

    uint64_t routes = 0;
    unsigned seen = 0;
    // Match HDLS identity independently of how HOS numbers native controllers.
    for (unsigned player = 0; pads->rumblePermitted && player < LVNpadPlayers; ++player) {
        const HidNpadIdType id = (HidNpadIdType)player;
        HidNpadControllerColor color;
        if (!(hidGetNpadStyleSet(id) & HidNpadStyleTag_NpadFullKey) ||
            R_FAILED(hidGetNpadControllerColorSingle(id, &color))) continue;
        for (unsigned slot = 0; slot < LVInputSlots; ++slot) {
            if (!(mask & (1u << slot)) || (seen & (1u << slot)) || !pads->pads[slot].attached ||
                (color.main & 0xFFFFFF00u) != (bodyColor(slot) & 0xFFFFFF00u) ||
                (color.sub & 0xFFFFFF00u) != (buttonColor(slot) & 0xFFFFFF00u)) continue;
            routes |= (uint64_t)(slot + 1u) << (8u * player);
            seen |= 1u << slot;
            break;
        }
    }
    if (routes != pads->lastRoutes) {
        log("input_rumble_routes", seen);
        pads->lastRoutes = routes;
    }

    if (routes && !serviceIsActive(&pads->rumbleBridge) && now >= pads->bridgeRetry) {
        pads->bridgeRetry = now + LV_INPUT_RETRY_NS;
        Handle handle = INVALID_HANDLE;
        const Result rc = svcConnectToNamedPort(&handle, LV_RUMBLE_PORT_NAME);
        if (R_SUCCEEDED(rc)) serviceCreate(&pads->rumbleBridge, handle);
        if (R_SUCCEEDED(rc) || !pads->rumbleReadLogged) log("input_rumble_bridge", rc);
    }
    if (serviceIsActive(&pads->rumbleBridge)) {
        const struct { u64 routes, pid; } input = {routes, 0};
        LVRumbleSnapshot snapshot;
        const Result rc = serviceDispatchInOut(&pads->rumbleBridge, 0, input, snapshot, .in_send_pid = true);
        if (R_SUCCEEDED(rc) && lvInputRumbleValid(&snapshot.report)) {
            report = snapshot.report;
            for (unsigned slot = 0; slot < LVInputSlots; ++slot) {
                if (!(seen & snapshot.observed & (1u << slot))) report.pads[slot] = (LVPadRumble){0};
                if (report.pads[slot].low || report.pads[slot].high) {
                    if (!pads->rumbleSignalLogged) log("input_rumble_command", 0);
                    pads->rumbleSignalLogged = true;
                }
            }
            return report;
        }
        serviceClose(&pads->rumbleBridge);
        pads->bridgeRetry = now + LV_INPUT_RETRY_NS;
        log("input_rumble_poll", rc);
    }
    // Preserve native readback when the optional VI rumble service is unavailable.
    for (unsigned player = 0; player < LVNpadPlayers; ++player) {
        const unsigned route = lvRumbleRoute(routes, player);
        if (!route) continue;
        LVPadRumble *pad = &report.pads[route - 1];
        for (unsigned side = 0; side < LVNpadActuators; ++side) {
            const HidVibrationDeviceHandle handle = {
                .npad_style_index = LVNpadFullKeyStyle, .player_number = player, .device_idx = side,
            };
            HidVibrationValue value;
            const Result rc = hidGetActualVibrationValue(handle, &value);
            if (!pads->rumbleReadLogged) {
                pads->rumbleReadLogged = true;
                log("input_rumble_read", rc);
            }
            if (R_FAILED(rc)) continue;
            const u8 low = vibrationAmplitude(value.amp_low);
            const u8 high = vibrationAmplitude(value.amp_high);
            if (low > pad->low) pad->low = low;
            if (high > pad->high) pad->high = high;
        }
    }
    return report;
}

static void closeSession(Pads *pads, void (*log)(const char *, Result)) {
    if (!pads->open) return;
    detachPads(pads, log);
    closeRumble(pads);
    Result rc = hiddbgReleaseHdlsWorkBuffer(pads->session);
    if (R_FAILED(rc)) log("input_release", rc);
    hiddbgExit();
    *pads = (Pads){0};
}

static bool ensureSession(Pads *pads, u64 now, void (*log)(const char *, Result)) {
    if (pads->open) return true;
    if (now < pads->retry) return false;
    pads->retry = now + LV_INPUT_RETRY_NS;
    Result rc = hiddbgInitialize();
    if (R_FAILED(rc)) {
        log("input_hiddbg", rc);
        return false;
    }
    rc = hiddbgAttachHdlsWorkBuffer(&pads->session, g_hdls_work, sizeof(g_hdls_work));
    log("input_hdls", rc);
    if (R_FAILED(rc)) {
        hiddbgExit();
        return false;
    }
    pads->open = true;
    return true;
}

static void applyReport(Pads *pads, const LVInputReport *report, const LVInputMotion *motion,
                        u64 now, void (*log)(const char *, Result)) {
    if (!report->active) {
        detachPads(pads, log);
        return;
    }
    if (!ensureSession(pads, now, log)) return;
    for (unsigned i = 0; i < LVInputSlots; ++i) {
        Pad *pad = &pads->pads[i];
        const LVPadState *input = &report->pads[i];
        if (now < pad->retry) continue;
        if (!(report->active & (1u << i))) {
            if (pad->attached) {
                HiddbgHdlsState neutral = hidState((LVPadState){0});
                hiddbgSetHdlsState(pad->handle, &neutral);
                Result rc = hiddbgDetachHdlsVirtualDevice(pad->handle);
                if (R_FAILED(rc)) {
                    log("input_detach", rc);
                    closeSession(pads, log);
                    return;
                }
            }
            *pad = (Pad){0};
            continue;
        }
        if (!pad->attached) {
            const HiddbgHdlsDeviceInfo info = {
                .deviceType = HidDeviceType_FullKey3,
                .npadInterfaceType = HidNpadInterfaceType_USB,
                .singleColorBody = bodyColor(i),
                .singleColorButtons = buttonColor(i),
                .colorLeftGrip = 0x303030ff,
                .colorRightGrip = 0x303030ff,
            };
            Result rc = hiddbgAttachHdlsVirtualDevice(&pad->handle, &info);
            log("input_pad", rc);
            if (R_FAILED(rc)) {
                pad->retry = now + LV_INPUT_RETRY_NS;
                continue;
            }
            pad->attached = true;
        }
        const bool motionActive = hosversionAtLeast(12, 0, 0) && (motion->motion_mask & (1u << i));
        const LVPadMotion *sensor = &motion->pads[i];
        if (pad->applied && !memcmp(&pad->last, input, sizeof(*input)) &&
            pad->motionActive == motionActive &&
            (!motionActive || !memcmp(&pad->lastMotion, sensor, sizeof(*sensor)))) {
            if (now < pad->next_check) continue;
            pad->next_check = now + LV_INPUT_CHECK_NS;
            bool attached = false;
            Result rc = hiddbgIsHdlsVirtualDeviceAttached(pads->session, pad->handle, &attached);
            if (R_SUCCEEDED(rc) && attached) continue;
            if (R_SUCCEEDED(rc)) *pad = (Pad){0};
            else {
                log("input_check", rc);
                closeSession(pads, log);
            }
            return;
        }
        HiddbgHdlsState state = hidState(*input);
        if (motionActive || pad->motionActive) {
            state.attribute = HiddbgHdlsAttribute_HasVirtualSixAxisSensorAcceleration |
                              HiddbgHdlsAttribute_HasVirtualSixAxisSensorAngle;
            state.six_axis_sensor_acceleration = (HidVector){
                motionActive ? sensor->acceleration[0] / (float)LVMotionAccelerationScale : 0.0f,
                motionActive ? sensor->acceleration[1] / (float)LVMotionAccelerationScale : 0.0f,
                motionActive ? sensor->acceleration[2] / (float)LVMotionAccelerationScale : 1.0f,
            };
            if (motionActive) state.six_axis_sensor_angle = (HidVector){
                sensor->angle[0] / (float)LVMotionAngleScale,
                sensor->angle[1] / (float)LVMotionAngleScale,
                sensor->angle[2] / (float)LVMotionAngleScale,
            };
        }
        Result rc = hiddbgSetHdlsState(pad->handle, &state);
        if (R_FAILED(rc)) {
            log("input_state", rc);
            closeSession(pads, log);
            pads->retry = now + LV_INPUT_RETRY_NS;
            return;
        }
        if (!pad->applied) log("input_state", 0);
        pad->last = *input;
        pad->lastMotion = *sensor;
        pad->motionActive = motionActive;
        pad->applied = true;
        pad->next_check = now + LV_INPUT_CHECK_NS;
    }
}

void lvInputReceive(void *context) {
    const LVInputReceiver *rx = context;
    UsbDsEndpoint *endpoint = rx->endpoint;
    Pads pads = {0};
    LVInputReport input = lvInputNeutral();
    LVInputMotion motion = lvInputMotionNeutral();
    LVInputRumble lastRumble = lvInputRumbleNeutral();
    u64 last_valid = armGetSystemTick(), lastMotion = 0;
    u64 rumblePoll = 0, rumbleSent = 0;
    u32 urb_id = 0;
    bool pending = false;
    bool cancelling = false;

    while (atomic_load_explicit(rx->running, memory_order_relaxed)) {
        const u64 tick = armGetSystemTick();
        const u64 now = armTicksToNs(tick);
        if (input.active && armTicksToNs(tick - last_valid) >= LV_INPUT_TIMEOUT_NS) {
            input = lvInputNeutral();
            motion = lvInputMotionNeutral();
            lastMotion = 0;
            detachPads(&pads, rx->log);
        }
        if (lastMotion && now - lastMotion >= LV_MOTION_TIMEOUT_NS) {
            motion = lvInputMotionNeutral();
            lastMotion = 0;
            applyReport(&pads, &input, &motion, now, rx->log);
        }
        if (now >= rumblePoll) {
            rumblePoll = now + LV_RUMBLE_PERIOD_NS;
            const u8 requested = motion.rumble_mask & input.active;
            const LVInputRumble sample = readRumble(&pads, requested, now, rx->log);
            const LVInputRumble silence = lvInputRumbleNeutral();
            if (memcmp(&sample, &lastRumble, sizeof(sample)) ||
                (memcmp(&sample, &silence, sizeof(sample)) && now - rumbleSent >= LV_RUMBLE_REFRESH_NS)) {
                if (rx->rumble) rx->rumble(&sample);
                lastRumble = sample;
                rumbleSent = now;
            }
        }
        if (!pending) {
            UsbState state;
            if (R_FAILED(usbDsGetState(&state)) || state != UsbState_Configured) {
                input = lvInputNeutral();
                motion = lvInputMotionNeutral();
                lastMotion = 0;
                closeRumble(&pads);
                detachPads(&pads, rx->log);
                svcSleepThread(LV_USB_WAIT_NS);
                continue;
            }
            eventClear(&endpoint->CompletionEvent);
            armDCacheFlush(g_input_dma, 64);
            if (R_FAILED(usbDsEndpoint_PostBufferAsync(endpoint, g_input_dma, 64, &urb_id))) {
                svcSleepThread(LV_USB_WAIT_NS);
                continue;
            }
            pending = true;
        }
        if (R_FAILED(eventWait(&endpoint->CompletionEvent, LV_USB_WAIT_NS))) {
            UsbState state;
            if (!cancelling && R_SUCCEEDED(usbDsGetState(&state)) && state != UsbState_Configured) {
                input = lvInputNeutral();
                motion = lvInputMotionNeutral();
                lastMotion = 0;
                closeRumble(&pads);
                detachPads(&pads, rx->log);
                cancelling = R_SUCCEEDED(usbDsEndpoint_Cancel(endpoint));
            }
            continue;
        }
        eventClear(&endpoint->CompletionEvent);
        UsbDsReportData data;
        if (R_FAILED(usbDsEndpoint_GetReportData(endpoint, &data))) continue;
        pending = false;
        cancelling = false;
        u32 requested = 0, received = 0;
        if (R_FAILED(usbDsParseReportData(&data, urb_id, &requested, &received)) ||
            received != sizeof(LVInputReport)) continue;
        armDCacheFlush(g_input_dma, 64);
        LVInputReport report;
        memcpy(&report, g_input_dma, sizeof(report));
        const u64 receivedAt = armGetSystemTick();
        if (lvInputValid(&report)) {
            const u32 lost = input.active & ~report.active;
            motion.motion_mask &= ~lost;
            motion.rumble_mask &= ~lost;
            input = report;
            last_valid = receivedAt;
        } else {
            LVInputMotion update;
            memcpy(&update, g_input_dma, sizeof(update));
            if (!lvInputMotionValid(&update)) continue;
            motion = update;
            lastMotion = armTicksToNs(receivedAt);
        }
        applyReport(&pads, &input, &motion, armTicksToNs(receivedAt), rx->log);
    }
    if (pending) usbDsEndpoint_Cancel(endpoint);
    closeSession(&pads, rx->log);
}
