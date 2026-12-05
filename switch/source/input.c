#include "input.h"
#include <stdalign.h>

#define LV_INPUT_TIMEOUT_NS 2000000000ULL
#define LV_INPUT_RETRY_NS   1000000000ULL
#define LV_INPUT_CHECK_NS   5000000000ULL
#define LV_USB_WAIT_NS        25000000ULL

// Each DMA transfer owns an entire page. HDLS also needs page-aligned transfer memory.
alignas(0x1000) static u8 g_input_dma[0x1000];
alignas(0x1000) static u8 g_hdls_work[0x1000];
_Static_assert(sizeof(HiddbgHdlsStateList) <= sizeof(g_hdls_work), "HDLS work buffer");

typedef struct {
    HiddbgHdlsHandle handle;
    LVPadState last;
    u64 retry;
    u64 next_check;
    bool attached;
    bool applied;
} Pad;

typedef struct {
    HiddbgHdlsSessionId session;
    Pad pads[LVInputSlots];
    bool open;
    u64 retry;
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

static void closeSession(Pads *pads, void (*log)(const char *, Result)) {
    if (!pads->open) return;
    detachPads(pads, log);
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

static void applyReport(Pads *pads, const LVInputReport *report, u64 now, void (*log)(const char *, Result)) {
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
            static const HiddbgHdlsDeviceInfo info = {
                .deviceType = HidDeviceType_FullKey3,
                .npadInterfaceType = HidNpadInterfaceType_USB,
                .singleColorBody = 0x303030ff,
                .singleColorButtons = 0x202020ff,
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
        if (pad->applied && !memcmp(&pad->last, input, sizeof(*input))) {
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
        Result rc = hiddbgSetHdlsState(pad->handle, &state);
        if (R_FAILED(rc)) {
            log("input_state", rc);
            closeSession(pads, log);
            pads->retry = now + LV_INPUT_RETRY_NS;
            return;
        }
        if (!pad->applied) log("input_state", 0);
        pad->last = *input;
        pad->applied = true;
        pad->next_check = now + LV_INPUT_CHECK_NS;
    }
}

void lvInputReceive(void *context) {
    const LVInputReceiver *rx = context;
    UsbDsEndpoint *endpoint = rx->endpoint;
    Pads pads = {0};
    u64 last_valid = armGetSystemTick();
    u32 urb_id = 0;
    bool pending = false;
    bool cancelling = false;

    while (atomic_load_explicit(rx->running, memory_order_relaxed)) {
        const u64 tick = armGetSystemTick();
        if (pads.open && armTicksToNs(tick - last_valid) >= LV_INPUT_TIMEOUT_NS)
            detachPads(&pads, rx->log);
        if (!pending) {
            UsbState state;
            if (R_FAILED(usbDsGetState(&state)) || state != UsbState_Configured) {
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
        if (!lvInputValid(&report)) continue;
        last_valid = armGetSystemTick();
        applyReport(&pads, &report, armTicksToNs(last_valid), rx->log);
    }
    if (pending) usbDsEndpoint_Cancel(endpoint);
    closeSession(&pads, rx->log);
}
