#include "avc.h"
#include "usb.h"
#include "surface.h"
#include "vic.h"
#include "msenc.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static const struct {
    const char *path;
    int width, height, mbps;
} profiles[] = {
    {"sdmc:/switch/LiteViewCapture/720p.h264", 1280, 720, 20},
    {"sdmc:/switch/LiteViewCapture/900p.h264", 1600, 900, 24},
    {"sdmc:/switch/LiteViewCapture/1080p.h264", 1920, 1080, 30},
    {"sdmc:/switch/LiteViewCapture/1080p40.h264", 1920, 1080, 40},
};

static const uint32_t profile_count = sizeof(profiles) / sizeof(*profiles);

static uint8_t *load_fixture(const char *path, size_t *size) {
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    uint8_t *data = NULL;
    if (!fseek(f, 0, SEEK_END)) {
        long end = ftell(f);
        if (end > 0 && end <= 24 * 1024 * 1024 && !fseek(f, 0, SEEK_SET)) {
            data = malloc((size_t)end);
            if (data && fread(data, 1, (size_t)end, f) != (size_t)end) {
                free(data);
                data = NULL;
            }
            if (data) *size = (size_t)end;
        }
    }
    fclose(f);
    return data;
}

static Result probe_channel(const char *name) {
    uint32_t fd;
    Result rc = nvOpen(&fd, name);
    if (R_SUCCEEDED(rc)) nvClose(fd);
    return rc;
}

static void run_msenc_probe_ui(int width, int height, LvMsencProbeMode mode, char *out, size_t out_size) {
    LvMsencProbe mp = {0};
    lv_msenc_probe_mode((uint32_t)width, (uint32_t)height, mode, &mp);
    snprintf(out, out_size,
             "MSENC rc=%X (%s) %uus %uMHz st=%X/%X B=%u nz=%u bs=%02X%02X%02X%02X %02X%02X%02X%02X",
             mp.rc, mp.stage ? mp.stage : "-", mp.elapsed_us,
             mp.clock_hz / 1000000u,
             mp.status_words[0], mp.status_words[1],
             mp.bitstream_bytes, mp.bs_nonzero,
             mp.head[0], mp.head[1], mp.head[2], mp.head[3],
             mp.head[4], mp.head[5], mp.head[6], mp.head[7]);
}

static void probe_hardware(char *message, size_t size) {
    Result nv = nvInitialize();
    Result vic = nv, enc = nv, map = nv, import = nv;
    uint32_t bytes = 0;
    if (R_SUCCEEDED(nv)) {
        vic = probe_channel("/dev/nvhost-vic");
        enc = probe_channel("/dev/nvhost-msenc");
        map = nvMapInit();
        if (R_SUCCEEDED(map)) {
            void *pixels = aligned_alloc(4096, 4096);
            if (pixels) {
                memset(pixels, 0, 4096);
                NvMap owner = {0};
                import = nvMapCreate(&owner, pixels, 4096, 4096, NvKind_Pitch, true);
                if (R_SUCCEEDED(import)) {
                    NvMap peer = {0};
                    import = nvMapLoadRemote(&peer, nvMapGetId(&owner));
                    if (R_SUCCEEDED(import)) {
                        bytes = nvMapGetSize(&peer);
                        nvMapClose(&peer);
                    }
                    nvMapClose(&owner);
                }
                free(pixels);
            } else {
                import = MAKERESULT(Module_Libnx, LibnxError_OutOfMemory);
            }
            nvMapExit();
        }
        nvExit();
    }

    Result mm = mmuInitialize();
    uint32_t frequency = 0;
    if (R_SUCCEEDED(mm)) {
        MmuRequest request = {0};
        mm = mmuRequestInitialize(&request, MmuModuleId_Nvenc, 0, true);
        if (R_SUCCEEDED(mm)) {
            mm = mmuRequestGet(&request, &frequency);
            mmuRequestFinalize(&request);
        }
        mmuExit();
    }

    snprintf(message, size, "NV=%X VIC=%X NVENC=%X NVMAP=%X self-import=%X (%u B) MM=%X (%u Hz)",
             nv, vic, enc, map, import, bytes, mm, frequency);
}

static uint64_t now_us(void) {
    return armTicksToNs(armGetSystemTick()) / 1000;
}

static void render_live_nv12(uint8_t *buf, uint32_t y_bytes, uint32_t total_bytes, uint64_t frame_seq) {
    uint32_t chunk = 8192u;
    uint32_t nchunks = y_bytes / chunk;
    if (nchunks == 0) nchunks = 1;
    uint32_t band = (uint32_t)((frame_seq * 2u) % nchunks);
    for (uint32_t c = 0; c < nchunks; c++) {
        uint32_t dist = (c >= band) ? (c - band) : (band - c);
        uint8_t yv = (dist < 4u) ? (uint8_t)(220u - dist * 35u) : (uint8_t)(32u + ((c * 7u) & 63u));
        uint32_t off = c * chunk;
        uint32_t len = (off + chunk <= y_bytes) ? chunk : (y_bytes - off);
        memset(buf + off, yv, len);
    }
    uint8_t u = (uint8_t)(64u + ((frame_seq * 3u) & 127u));
    uint8_t v = (uint8_t)(192u - ((frame_seq * 5u) & 127u));
    uint64_t uv8 = (uint64_t)u | ((uint64_t)v << 8);
    uv8 |= uv8 << 16;
    uv8 |= uv8 << 32;
    uint64_t *uvp = (uint64_t *)(buf + y_bytes);
    uint32_t uv_words = (total_bytes - y_bytes) / 8u;
    for (uint32_t i = 0; i < uv_words; i++) uvp[i] = uv8;
}

static void stop_live_nvenc(LvNvenc **nvenc_ptr, bool *live_flag) {
    if (*nvenc_ptr) {
        lv_nvenc_close(*nvenc_ptr);
        *nvenc_ptr = NULL;
    }
    *live_flag = false;
}

int main(void) {
    consoleInit(NULL);
    padConfigureInput(1, HidNpadStyleSet_NpadStandard);
    PadState pad;
    padInitializeDefault(&pad);

    char status[240] = "Waiting for LiteView USB";
    char hardware[240] = "X: probe  L: 720p  ZL: 1080p  R: LIVE NVENC -> Mac";
    uint32_t profile = 0;
    uint8_t *stream = NULL;
    uint8_t *scratch = malloc(LV_AVC_MAX_AU);
    uint8_t *live_au = malloc(LV_AVC_MAX_AU);
    LvNvenc *nvenc = NULL;
    size_t size = 0, cursor = 0;
    LvAvc avc = { .wait_for_idr = true };
    uint64_t seq = 0, next = 0, sent = 0, report_at = 0, retry_at = 0;
    bool usb_open = false, receiving = false, reload = true, live_nvenc = false;

    while (appletMainLoop()) {
        padUpdate(&pad);
        uint64_t buttons = padGetButtonsDown(&pad);
        if (buttons & HidNpadButton_Plus) break;
        if (buttons & HidNpadButton_A) {
            stop_live_nvenc(&nvenc, &live_nvenc);
            profile = (profile + 1) % profile_count;
            reload = true;
        }
        if (buttons & HidNpadButton_X) {
            stop_live_nvenc(&nvenc, &live_nvenc);
            probe_hardware(hardware, sizeof(hardware));
        }
        if (buttons & HidNpadButton_Y) {
            stop_live_nvenc(&nvenc, &live_nvenc);
            uint32_t span = 0, iova = 0;
            Result rc = lv_probe_surface(profiles[profile].width, profiles[profile].height, &span, &iova);
            snprintf(hardware, sizeof(hardware), "VIC surface map: %X (%u B, IOVA %08X)", rc, span, iova);
        }
        if (buttons & HidNpadButton_B) {
            stop_live_nvenc(&nvenc, &live_nvenc);
            LvVicProbe vp = {0};
            lv_vic_probe_nv12(profiles[profile].width, profiles[profile].height, &vp);
            snprintf(hardware, sizeof(hardware),
                     "VIC NV12 rc=%X (%s) %u us pitch=%u YUV0=(%u,%u,%u) mid=(%u,%u,%u)",
                     vp.rc, vp.stage ? vp.stage : "-", vp.elapsed_us, vp.nv12_pitch,
                     vp.y0, vp.u0, vp.v0, vp.y_center, vp.u_center, vp.v_center);
        }
        if (buttons & HidNpadButton_L) {
            stop_live_nvenc(&nvenc, &live_nvenc);
            run_msenc_probe_ui(profiles[profile].width, profiles[profile].height,
                               LV_MSENC_MODE_QPFIFO, hardware, sizeof(hardware));
        }

        if (buttons & HidNpadButton_R) {
            if (live_nvenc) {
                stop_live_nvenc(&nvenc, &live_nvenc);
                reload = true;
                snprintf(hardware, sizeof(hardware), "LIVE NVENC stopped (fixture mode)");
            } else {
                Result rc = 0;
                nvenc = lv_nvenc_open(profiles[profile].width, profiles[profile].height, 26u, &rc);
                if (nvenc && R_SUCCEEDED(rc)) {
                    live_nvenc = true;
                    avc = (LvAvc){ .wait_for_idr = true };
                    next = now_us();
                    snprintf(hardware, sizeof(hardware), "LIVE NVENC active (%dx%d @ %u MHz)",
                             profiles[profile].width, profiles[profile].height,
                             lv_nvenc_clock_hz(nvenc) / 1000000u);
                } else {
                    live_nvenc = false;
                    snprintf(hardware, sizeof(hardware), "LIVE NVENC open failed: %X", rc);
                }
            }
        }

        if (buttons & HidNpadButton_ZL) {
            stop_live_nvenc(&nvenc, &live_nvenc);
            run_msenc_probe_ui(profiles[profile].width, profiles[profile].height,
                               LV_MSENC_MODE_SLC0_MB, hardware, sizeof(hardware));
        }

        if (reload) {
            free(stream);
            stream = load_fixture(profiles[profile].path, &size);
            cursor = 0;
            avc = (LvAvc){ .wait_for_idr = true };
            next = now_us();
            report_at = 0;
            reload = false;
        }
        uint64_t now = now_us();
        if (!usb_open && now >= retry_at) {
            Result rc = lv_usb_open();
            if (R_SUCCEEDED(rc)) usb_open = true;
            else {
                snprintf(status, sizeof(status), "usb:ds open: %X (close other USB streamers)", rc);
                retry_at = now + 1000000;
            }
        }
        if (!scratch || !live_au || (!live_nvenc && !stream)) {
            snprintf(status, sizeof(status), "Cannot load fixture: %s", profiles[profile].path);
        } else if (usb_open && lv_usb_connected()) {
            if (!receiving) {
                cursor = 0;
                avc = (LvAvc){ .wait_for_idr = true };
                // The Mac scans for new interfaces every 350 ms. Let it claim
                // the endpoint before treating a stalled first write as a disconnect.
                next = now + 500000;
            }
            receiving = true;
            if (now >= next) {
                uint64_t pts = seq * 1000000 / 60;
                uint64_t period = (seq + 1) * 1000000 / 60 - pts;
                seq++;
                LvAvcResult result = LV_AVC_BAD_DATA;
                uint32_t au_len = 0, enc_us = 0;
                if (live_nvenc && nvenc) {
                    uint32_t y_bytes = 0, total_bytes = 0;
                    uint8_t *in_ptr = (uint8_t *)lv_nvenc_input_ptr(nvenc, &y_bytes, &total_bytes);
                    if (in_ptr) render_live_nv12(in_ptr, y_bytes, total_bytes, seq);
                    Result erc = lv_nvenc_encode_idr(nvenc, live_au, LV_AVC_MAX_AU, &au_len, &enc_us);
                    if (R_SUCCEEDED(erc) && au_len > 0) {
                        result = lv_avc_send(&avc, live_au, au_len, pts, scratch, LV_AVC_MAX_AU, lv_usb_send, NULL);
                    } else {
                        snprintf(hardware, sizeof(hardware), "LIVE NVENC err=%X (%uus) -> stopped", erc, enc_us);
                        stop_live_nvenc(&nvenc, &live_nvenc);
                        result = LV_AVC_SKIPPED;
                    }
                } else {
                    const uint8_t *frame;
                    size_t length;
                    if (cursor >= size) cursor = 0;
                    if (lv_next_aud_frame(stream, size, &cursor, &frame, &length))
                        result = lv_avc_send(&avc, frame, length, pts, scratch, LV_AVC_MAX_AU, lv_usb_send, NULL);
                }
                if (result == LV_AVC_IO_ERROR) {
                    // A partial packet invalidates framing. Re-enumerate before restarting with an IDR.
                    lv_usb_close();
                    usb_open = receiving = false;
                    retry_at = now_us() + 500000;
                    snprintf(status, sizeof(status), "Bulk transfer interrupted. Reconnecting...");
                } else if (result == LV_AVC_BAD_DATA) {
                    snprintf(status, sizeof(status), "Invalid stream at byte %zu", cursor);
                    if (live_nvenc) stop_live_nvenc(&nvenc, &live_nvenc);
                    else { free(stream); stream = NULL; }
                } else if (result == LV_AVC_SENT) {
                    sent++;
                    if (live_nvenc) {
                        snprintf(status, sizeof(status), "LIVE NVENC %dx%d | %u us | %u B | frames: %llu",
                                 profiles[profile].width, profiles[profile].height,
                                 enc_us, au_len, (unsigned long long)sent);
                    } else {
                        snprintf(status, sizeof(status), "USB streaming  |  video frames sent: %llu",
                                 (unsigned long long)sent);
                    }
                }
                next = next + period;
                uint64_t after_send = now_us();
                if (next < after_send) next = after_send + period;
            }
        } else if (usb_open) {
            receiving = false;
            snprintf(status, sizeof(status), "Waiting for USB with Mac as host");
        }

        if (now >= report_at || buttons) {
            consoleClear();
            const int w = profiles[profile].width, h = profiles[profile].height;
            const char *mode = appletGetAppletType() == AppletType_Application ? "APP (nvdrv)" : "APPLET (use R+game for NVENC)";
            printf("LiteView Capture Test [%s]\n\n%d x %d   60 fps   H.264 ~%d Mbit/s\n",
                   mode, w, h, profiles[profile].mbps);
            printf("%s\n\n%s\n\n%s\n\n",
                   live_nvenc ? "LIVE NVENC hardware H.264 stream" : "Pre-encoded fixture (no game capture)",
                   status, hardware);
            printf("A: res  X: probe  B: VIC  L: 720p  ZL: 1080p  R: LIVE NVENC  +: exit\n");
            consoleUpdate(NULL);
            report_at = now + 2000000;
        }
        uint64_t sleep = (receiving || live_nvenc) ? 1000000 : 16000000;
        svcSleepThread(sleep);
    }
    stop_live_nvenc(&nvenc, &live_nvenc);
    if (usb_open) lv_usb_close();
    free(stream);
    free(scratch);
    free(live_au);
    consoleExit(NULL);
    return 0;
}
