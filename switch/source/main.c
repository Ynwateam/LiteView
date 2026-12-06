#include <switch.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdalign.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include "bridge.h"
#include "bitrate.h"
#include "game_debug.h"
#include "input.h"
#include "vic.h"
#include "msenc.h"
#include "resolve.h"

#define INNER_HEAP_SIZE 0x80000
#define LV_USB_CHUNK    0x40000
#define LV_VID          0x057E
#define LV_PID          0x3006
#define LV_RING_SLOTS   6
#define LV_ARING_SLOTS  24
#define LV_MAX_PKT_DATA 0x100000
#define LV_RING_STRIDE  ((20u + LV_MAX_PKT_DATA + 0xFFFu) & ~0xFFFu)
#define LV_MAX_APKT     0x1000
#define LV_CONFIG_DIR   "sdmc:/config/liteview"
#define LV_CONFIG_PATH  "sdmc:/config/liteview/config.ini"
#define LV_DIAG_PATH    "sdmc:/config/liteview/diag.log"
#define LV_PROBE_PATH   "sdmc:/config/liteview/producer.log"

u32 __nx_applet_type = AppletType_None;
u32 __nx_fs_num_sessions = 1;
u32 __nx_nv_transfermem_size = 0x40000;
extern u32 __nx_nv_service_type;

void __libnx_initheap(void) {
    static u8 inner_heap[INNER_HEAP_SIZE];
    extern void *fake_heap_start;
    extern void *fake_heap_end;
    fake_heap_start = inner_heap;
    fake_heap_end   = inner_heap + sizeof(inner_heap);
}

void __appInit(void) {
    // Keep the SM session alive for service guards used by the video and IPC threads.
    Result rc = smInitialize();
    if (R_FAILED(rc)) diagAbortWithResult(MAKERESULT(Module_Libnx, LibnxError_InitFail_SM));

    rc = setsysInitialize();
    if (R_SUCCEEDED(rc)) {
        SetSysFirmwareVersion fw;
        if (R_SUCCEEDED(setsysGetFirmwareVersion(&fw))) {
            hosversionSet(MAKEHOSVERSION(fw.major, fw.minor, fw.micro));
        }
        setsysExit();
    }
}

void __appExit(void) {
    smExit();
}

static UsbDsInterface *g_iface = NULL;
static UsbDsEndpoint *g_ep_in = NULL;
static UsbDsEndpoint *g_ep_out = NULL;
static volatile bool g_need_headers = true;
static atomic_bool g_running = true;
static volatile bool g_probe_pending = false;
static char g_probe_msg[512] = {0};
static LVInputRumble g_rumble_report;
static bool g_rumble_pending;

alignas(0x1000) static u8 g_dma_buf[LV_USB_CHUNK];
alignas(0x1000) static u8 g_nvenc_workspace[LV_NVENC_WORKSPACE_BYTES];

typedef struct {
    u8 kind;
    bool ready;
    u64 pts;
    u32 len;
} LVQueueItem;

alignas(0x1000) static u8 g_ring_bufs[LV_RING_SLOTS][LV_RING_STRIDE];
static LVQueueItem g_ring[LV_RING_SLOTS];
static u32 g_ring_head = 0;
static u32 g_ring_tail = 0;
static u32 g_ring_count = 0;
static u32 g_ring_gen = 0;

static u8 g_aring_bufs[LV_ARING_SLOTS][LV_MAX_APKT];
static LVQueueItem g_aring[LV_ARING_SLOTS];
static u32 g_aring_head = 0;
static u32 g_aring_tail = 0;
static u32 g_aring_count = 0;

static Mutex g_ring_lock;
static Mutex g_aring_lock;
static Mutex g_tx_lock;
static Mutex g_state_lock;
static Mutex g_diag_lock;
static CondVar g_ring_cv;
static CondVar g_game_cv;
static bool g_tx_signal = false;

static LvCapConfig g_cfg = {
    .enabled      = 1,
    .width        = 1920,
    .height       = 1080,
    .bitrate_mbps = LV_BITRATE_DEFAULT_MBPS,
};
static LvCapFrame g_last_game_frame = {0};
static u64 g_last_game_tick = 0;
static u64 g_frames_sent = 0;
static u32 g_fps_x10 = 0;
static u32 g_enc_us = 0;
static u32 g_source = LV_CAP_SRC_MENU;
static bool g_sd_mounted = false;
static bool g_capssc_inited = false;

static Mutex g_vi_lock;
static Mutex g_ovl_lock;
static CondVar g_vi_wake;
static u64 g_shared_ui_pid;
static u64 g_shared_ui_address;
static u32 g_shared_ui_generation;
static u64 g_shared_ui_seq[LV_UI_MAX_SLOTS];
static struct {
    LvViFrame latest;
    u64 tick;
    bool has_new;
} g_vi, g_vi_ovl;

alignas(0x1000) static u8 g_ovl_rgba[2048u * 720u];
alignas(0x1000) static u8 g_ovl_strip[327680u];

typedef struct {
    LvGameDebug debug;
    u64         process_id;
    u64         last_seq;
    NvMap       map;
    u32         iova;
    bool        mapped;
    bool        visible;
    u32         width;
    u32         height;
    u32         pitch;
} LvOverlayState;

static LvOverlayState g_ovl = {0};

static void ring_init(void) {
    mutexInit(&g_ring_lock);
    mutexInit(&g_aring_lock);
    mutexInit(&g_tx_lock);
    mutexInit(&g_state_lock);
    mutexInit(&g_diag_lock);
    mutexInit(&g_vi_lock);
    mutexInit(&g_ovl_lock);
    condvarInit(&g_ring_cv);
    condvarInit(&g_game_cv);
    condvarInit(&g_vi_wake);
    g_tx_signal = false;
}

static bool valid_resolution(u32 w, u32 h) {
    return (w == 1280 && h == 720) ||
           (w == 1600 && h == 900) ||
           (w == 1920 && h == 1080);
}

static void sanitize_config(LvCapConfig *c) {
    c->enabled = c->enabled ? 1u : 0u;
    if (!valid_resolution(c->width, c->height)) {
        c->width = 1920u;
        c->height = 1080u;
    }
    c->bitrate_mbps = lv_bitrate_clamp(c->bitrate_mbps);
}

static void mount_sd_once(void) {
    if (g_sd_mounted) return;
    if (R_SUCCEEDED(smInitialize())) {
        if (R_SUCCEEDED(fsInitialize())) {
            if (R_SUCCEEDED(fsdevMountSdmc())) g_sd_mounted = true;
        }
        smExit();
    }
}

static void load_config(void) {
    mount_sd_once();
    if (!g_sd_mounted) return;
    FILE *f = fopen(LV_CONFIG_PATH, "r");
    if (!f) return;
    LvCapConfig tmp = g_cfg;
    char line[64];
    while (fgets(line, sizeof(line), f)) {
        u32 val = 0;
        if (sscanf(line, "enabled=%u", &val) == 1) tmp.enabled = val;
        else if (sscanf(line, "width=%u", &val) == 1) tmp.width = val;
        else if (sscanf(line, "height=%u", &val) == 1) tmp.height = val;
        else if (sscanf(line, "bitrate=%u", &val) == 1) tmp.bitrate_mbps = val;
    }
    fclose(f);
    sanitize_config(&tmp);
    mutexLock(&g_state_lock);
    g_cfg = tmp;
    mutexUnlock(&g_state_lock);
}

static void save_config(const LvCapConfig *c) {
    mount_sd_once();
    if (!g_sd_mounted) return;
    mkdir("sdmc:/config", 0777);
    mkdir(LV_CONFIG_DIR, 0777);
    FILE *f = fopen(LV_CONFIG_PATH, "w");
    if (!f) return;
    fprintf(f, "enabled=%u\nwidth=%u\nheight=%u\nbitrate=%u\n",
            c->enabled, c->width, c->height, c->bitrate_mbps);
    fclose(f);
}

static bool stream_enabled(void) {
    mutexLock(&g_state_lock);
    bool en = g_cfg.enabled != 0;
    mutexUnlock(&g_state_lock);
    return en;
}

static void tx_signal_wake(void) {
    mutexLock(&g_tx_lock);
    g_tx_signal = true;
    condvarWakeOne(&g_ring_cv);
    mutexUnlock(&g_tx_lock);
}

static bool ring_write_video_slot(u32 idx, u8 kind, u64 pts, const u8 *src, u32 len) {
    if (!src || !len || len > LV_MAX_PKT_DATA) return false;
    u8 *slot = g_ring_bufs[idx];
    memcpy(slot, "LV01", 4);
    slot[4] = kind;
    slot[5] = 0; slot[6] = 0; slot[7] = 0;
    memcpy(slot + 8, &len, 4);
    memcpy(slot + 12, &pts, 8);
    memcpy(slot + 20, src, len);
    g_ring[idx].kind = kind;
    g_ring[idx].ready = true;
    g_ring[idx].pts = pts;
    g_ring[idx].len = 20u + len;
    return true;
}

static void enqueue_rumble(const LVInputRumble *report) {
    mutexLock(&g_tx_lock);
    g_rumble_report = *report;
    g_rumble_pending = true;
    g_tx_signal = true;
    condvarWakeOne(&g_ring_cv);
    mutexUnlock(&g_tx_lock);
}

static bool ring_push(u8 kind, u64 pts, const u8 *src, u32 len) {
    if (!src || !len) return false;
    if (kind == 3) {
        mutexLock(&g_aring_lock);
        if (len > LV_MAX_APKT || g_aring_count >= LV_ARING_SLOTS) {
            mutexUnlock(&g_aring_lock);
            return false;
        }
        u32 idx = g_aring_tail;
        g_aring[idx].kind = 3;
        g_aring[idx].pts = pts;
        g_aring[idx].len = len;
        memcpy(g_aring_bufs[idx], src, len);
        g_aring_tail = (g_aring_tail + 1) % LV_ARING_SLOTS;
        g_aring_count++;
        mutexUnlock(&g_aring_lock);
        tx_signal_wake();
        return true;
    }
    mutexLock(&g_ring_lock);
    if (len > LV_MAX_PKT_DATA || g_ring_count >= LV_RING_SLOTS || (kind == 4 && g_ring_count > 0)) {
        if (kind == 2) g_need_headers = true;
        mutexUnlock(&g_ring_lock);
        return false;
    }
    u32 idx = g_ring_tail;
    ring_write_video_slot(idx, kind, pts, src, len);
    g_ring_tail = (g_ring_tail + 1) % LV_RING_SLOTS;
    g_ring_count++;
    mutexUnlock(&g_ring_lock);
    tx_signal_wake();
    return true;
}

static void ring_clear_locked_reset(void) {
    mutexLock(&g_ring_lock);
    g_ring_head = 0; g_ring_tail = 0; g_ring_count = 0; g_ring_gen++;
    mutexUnlock(&g_ring_lock);

    mutexLock(&g_aring_lock);
    g_aring_head = 0; g_aring_tail = 0; g_aring_count = 0;
    mutexUnlock(&g_aring_lock);

    mutexLock(&g_tx_lock);
    g_need_headers = true;
    g_rumble_pending = false;
    if (g_probe_msg[0]) {
        g_probe_pending = true;
        g_tx_signal = true;
    }
    mutexUnlock(&g_tx_lock);
}

static Result init_usb_liteview(bool with_input) {
    Result rc = usbDsInitialize();
    if (R_FAILED(rc)) return rc;

    if (hosversionAtLeast(5, 0, 0)) {
        usbDsClearDeviceData();
        const u16 langs[] = {0x0409};
        u8 iManuf = 0, iProd = 0, iSerial = 0;
        rc = usbDsAddUsbLanguageStringDescriptor(NULL, langs, 1);
        if (R_SUCCEEDED(rc)) rc = usbDsAddUsbStringDescriptor(&iManuf, "Nintendo");
        if (R_SUCCEEDED(rc)) rc = usbDsAddUsbStringDescriptor(&iProd, "LiteView/1");
        if (R_SUCCEEDED(rc)) rc = usbDsAddUsbStringDescriptor(&iSerial, "0000000000000001");
        if (R_FAILED(rc)) goto fail;

        struct usb_device_descriptor dev_desc = {
            .bLength = USB_DT_DEVICE_SIZE,
            .bDescriptorType = USB_DT_DEVICE,
            .bcdUSB = 0x0110,
            .bDeviceClass = 0x00,
            .bDeviceSubClass = 0x00,
            .bDeviceProtocol = 0x00,
            .bMaxPacketSize0 = 0x40,
            .idVendor = LV_VID,
            .idProduct = LV_PID,
            .bcdDevice = with_input ? LVInputMotionRevision : 0x0100,
            .iManufacturer = iManuf,
            .iProduct = iProd,
            .iSerialNumber = iSerial,
            .bNumConfigurations = 0x01,
        };
        rc = usbDsSetUsbDeviceDescriptor(UsbDeviceSpeed_Full, &dev_desc);
        if (R_FAILED(rc)) goto fail;
        dev_desc.bcdUSB = 0x0200;
        rc = usbDsSetUsbDeviceDescriptor(UsbDeviceSpeed_High, &dev_desc);
        if (R_FAILED(rc)) goto fail;
        dev_desc.bcdUSB = 0x0300;
        dev_desc.bMaxPacketSize0 = 0x09;
        rc = usbDsSetUsbDeviceDescriptor(UsbDeviceSpeed_Super, &dev_desc);
        if (R_FAILED(rc)) goto fail;

        static const u8 bos[0x16] = {
            0x05, 0x0f, 0x16, 0x00, 0x02,
            0x07, 0x10, 0x02, 0x02, 0x00, 0x00, 0x00,
            0x0a, 0x10, 0x03, 0x00, 0x0e, 0x00, 0x01, 0x0a, 0x07, 0xff
        };
        rc = usbDsSetBinaryObjectStore(bos, sizeof(bos));
        if (R_FAILED(rc)) goto fail;

        rc = usbDsRegisterInterface(&g_iface);
        if (R_FAILED(rc)) goto fail;

        u8 ep_addr = (u8)(USB_ENDPOINT_IN | (g_iface->interface_index + 1));
        struct usb_interface_descriptor if_desc = {
            .bLength = USB_DT_INTERFACE_SIZE,
            .bDescriptorType = USB_DT_INTERFACE,
            .bInterfaceNumber = g_iface->interface_index,
            .bAlternateSetting = 0,
            .bNumEndpoints = with_input ? 2 : 1,
            .bInterfaceClass = 0xff,
            .bInterfaceSubClass = 0x4c,
            .bInterfaceProtocol = 0x01,
            .iInterface = 0,
        };
        struct usb_endpoint_descriptor ep_desc = {
            .bLength = USB_DT_ENDPOINT_SIZE,
            .bDescriptorType = USB_DT_ENDPOINT,
            .bEndpointAddress = ep_addr,
            .bmAttributes = USB_TRANSFER_TYPE_BULK,
            .wMaxPacketSize = 0x40,
            .bInterval = 0,
        };
        struct usb_ss_endpoint_companion_descriptor ss_comp = {
            .bLength = USB_DT_SS_ENDPOINT_COMPANION_SIZE,
            .bDescriptorType = USB_DT_SS_ENDPOINT_COMPANION,
            .bMaxBurst = 0x0f,
            .bmAttributes = 0x00,
            .wBytesPerInterval = 0x0000,
        };
        struct usb_endpoint_descriptor out_desc = ep_desc;
        out_desc.bEndpointAddress = ep_addr & ~USB_ENDPOINT_IN;
        struct usb_ss_endpoint_companion_descriptor out_ss_comp = ss_comp;
        out_ss_comp.bMaxBurst = 0;

        rc = usbDsInterface_AppendConfigurationData(g_iface, UsbDeviceSpeed_Full, &if_desc, USB_DT_INTERFACE_SIZE);
        if (R_SUCCEEDED(rc)) rc = usbDsInterface_AppendConfigurationData(g_iface, UsbDeviceSpeed_Full, &ep_desc, USB_DT_ENDPOINT_SIZE);
        if (with_input && R_SUCCEEDED(rc)) rc = usbDsInterface_AppendConfigurationData(g_iface, UsbDeviceSpeed_Full, &out_desc, USB_DT_ENDPOINT_SIZE);

        ep_desc.wMaxPacketSize = 0x200;
        out_desc.wMaxPacketSize = ep_desc.wMaxPacketSize;
        if (R_SUCCEEDED(rc)) rc = usbDsInterface_AppendConfigurationData(g_iface, UsbDeviceSpeed_High, &if_desc, USB_DT_INTERFACE_SIZE);
        if (R_SUCCEEDED(rc)) rc = usbDsInterface_AppendConfigurationData(g_iface, UsbDeviceSpeed_High, &ep_desc, USB_DT_ENDPOINT_SIZE);
        if (with_input && R_SUCCEEDED(rc)) rc = usbDsInterface_AppendConfigurationData(g_iface, UsbDeviceSpeed_High, &out_desc, USB_DT_ENDPOINT_SIZE);

        ep_desc.wMaxPacketSize = 0x400;
        out_desc.wMaxPacketSize = ep_desc.wMaxPacketSize;
        if (R_SUCCEEDED(rc)) rc = usbDsInterface_AppendConfigurationData(g_iface, UsbDeviceSpeed_Super, &if_desc, USB_DT_INTERFACE_SIZE);
        if (R_SUCCEEDED(rc)) rc = usbDsInterface_AppendConfigurationData(g_iface, UsbDeviceSpeed_Super, &ep_desc, USB_DT_ENDPOINT_SIZE);
        if (R_SUCCEEDED(rc)) rc = usbDsInterface_AppendConfigurationData(g_iface, UsbDeviceSpeed_Super, &ss_comp, USB_DT_SS_ENDPOINT_COMPANION_SIZE);
        if (with_input && R_SUCCEEDED(rc)) rc = usbDsInterface_AppendConfigurationData(g_iface, UsbDeviceSpeed_Super, &out_desc, USB_DT_ENDPOINT_SIZE);
        if (with_input && R_SUCCEEDED(rc)) rc = usbDsInterface_AppendConfigurationData(g_iface, UsbDeviceSpeed_Super, &out_ss_comp, USB_DT_SS_ENDPOINT_COMPANION_SIZE);
        if (R_FAILED(rc)) goto fail;

        rc = usbDsInterface_RegisterEndpoint(g_iface, &g_ep_in, ep_addr);
        if (R_FAILED(rc)) goto fail;
        if (with_input) {
            rc = usbDsInterface_RegisterEndpoint(g_iface, &g_ep_out, out_desc.bEndpointAddress);
            if (R_FAILED(rc)) goto fail;
        }
        rc = usbDsInterface_EnableInterface(g_iface);
        if (R_FAILED(rc)) goto fail;
        rc = usbDsEnable();
        if (R_FAILED(rc)) goto fail;
    } else {
        struct usb_interface_descriptor if_desc = {
            .bLength = USB_DT_INTERFACE_SIZE,
            .bDescriptorType = USB_DT_INTERFACE,
            .bInterfaceNumber = USBDS_DEFAULT_InterfaceNumber,
            .bAlternateSetting = 0,
            .bNumEndpoints = 1,
            .bInterfaceClass = 0xff,
            .bInterfaceSubClass = 0x4c,
            .bInterfaceProtocol = 0x01,
            .iInterface = 0,
        };
        struct usb_endpoint_descriptor ep_desc = {
            .bLength = USB_DT_ENDPOINT_SIZE,
            .bDescriptorType = USB_DT_ENDPOINT,
            .bEndpointAddress = USB_ENDPOINT_IN,
            .bmAttributes = USB_TRANSFER_TYPE_BULK,
            .wMaxPacketSize = 0x200,
            .bInterval = 0,
        };
        rc = usbDsGetDsInterface(&g_iface, &if_desc, "LiteView/1");
        if (R_FAILED(rc)) goto fail;
        rc = usbDsInterface_GetDsEndpoint(g_iface, &g_ep_in, &ep_desc);
        if (R_FAILED(rc)) goto fail;
        rc = usbDsInterface_EnableInterface(g_iface);
        if (R_FAILED(rc)) goto fail;
    }
    return 0;

fail:
    g_ep_out = NULL;
    g_ep_in = NULL;
    g_iface = NULL;
    usbDsExit();
    return rc;
}

static bool usb_write_dma_buf(void *buf, size_t size) {
    armDCacheFlush(buf, size);
    eventClear(&g_ep_in->CompletionEvent);
    u32 urb_id = 0;
    Result rc = usbDsEndpoint_PostBufferAsync(g_ep_in, buf, size, &urb_id);
    if (R_FAILED(rc)) return false;

    rc = eventWait(&g_ep_in->CompletionEvent, 200000000ULL);
    if (R_FAILED(rc)) {
        usbDsEndpoint_Cancel(g_ep_in);
        // Wait briefly for DMA cancellation before allowing zero-copy ring slots to be reused.
        if (R_SUCCEEDED(eventWait(&g_ep_in->CompletionEvent, 50000000ULL))) {
            eventClear(&g_ep_in->CompletionEvent);
            UsbDsReportData canceled;
            usbDsEndpoint_GetReportData(g_ep_in, &canceled);
        }
        return false;
    }
    eventClear(&g_ep_in->CompletionEvent);

    UsbDsReportData report;
    if (R_FAILED(usbDsEndpoint_GetReportData(g_ep_in, &report))) return false;
    u32 req = 0, xfer = 0;
    if (R_FAILED(usbDsParseReportData(&report, urb_id, &req, &xfer))) return false;
    return xfer == size;
}

static bool usb_send_framed_zerocopy(u8 *buf, u32 total_len) {
    UsbState state = UsbState_Detached;
    if (R_FAILED(usbDsGetState(&state)) || state != UsbState_Configured) {
        return false;
    }
    u32 off = 0;
    while (off < total_len) {
        u32 chunk = total_len - off;
        if (chunk > LV_USB_CHUNK) chunk = LV_USB_CHUNK;
        if (!usb_write_dma_buf(buf + off, chunk)) return false;
        off += chunk;
    }
    return true;
}

static bool usb_send_packet_direct(u8 kind, u64 pts, const u8 *payload, u32 length) {
    if (length > LV_MAX_APKT) return false;
    UsbState state = UsbState_Detached;
    if (R_FAILED(usbDsGetState(&state)) || state != UsbState_Configured) {
        return false;
    }

    u8 hdr[20];
    memcpy(hdr, "LV01", 4);
    hdr[4] = kind;
    hdr[5] = 0; hdr[6] = 0; hdr[7] = 0;
    memcpy(hdr + 8, &length, 4);
    memcpy(hdr + 12, &pts, 8);

    size_t first_payload = length;
    if (20 + first_payload > LV_USB_CHUNK) first_payload = LV_USB_CHUNK - 20;

    memcpy(g_dma_buf, hdr, 20);
    memcpy(g_dma_buf + 20, payload, first_payload);
    if (!usb_write_dma_buf(g_dma_buf, 20 + first_payload)) return false;

    size_t off = first_payload;
    while (off < length) {
        size_t chunk = length - off;
        if (chunk > LV_USB_CHUNK) chunk = LV_USB_CHUNK;
        memcpy(g_dma_buf, payload + off, chunk);
        if (!usb_write_dma_buf(g_dma_buf, chunk)) return false;
        off += chunk;
    }
    return true;
}

static void usb_sender_thread_fn(void *arg) {
    (void)arg;
    u8 tx_buf[LV_MAX_APKT];

    while (g_running) {
        u8 kind = 0;
        u64 pts = 0;
        u32 len = 0;
        bool have = false;
        bool video = false;
        u8 *ring_pkt = NULL;

        mutexLock(&g_tx_lock);
        g_tx_signal = false;
        if (g_probe_pending && g_probe_msg[0]) {
            kind = 4;
            pts = 0;
            len = (u32)strlen(g_probe_msg);
            if (len > sizeof(tx_buf)) len = sizeof(tx_buf);
            memcpy(tx_buf, g_probe_msg, len);
            g_probe_pending = false;
            have = true;
        } else if (g_rumble_pending) {
            kind = 4;
            len = sizeof(g_rumble_report);
            memcpy(tx_buf, &g_rumble_report, len);
            g_rumble_pending = false;
            have = true;
        }
        mutexUnlock(&g_tx_lock);

        if (!have) {
            mutexLock(&g_aring_lock);
            if (g_aring_count > 0) {
                u32 idx = g_aring_head;
                kind = 3;
                pts = g_aring[idx].pts;
                len = g_aring[idx].len;
                memcpy(tx_buf, g_aring_bufs[idx], len);
                g_aring_head = (g_aring_head + 1) % LV_ARING_SLOTS;
                g_aring_count--;
                have = true;
            }
            mutexUnlock(&g_aring_lock);
        }

        if (!have) {
            mutexLock(&g_ring_lock);
            if (g_ring_count > 0 && g_ring[g_ring_head].ready) {
                u32 idx = g_ring_head;
                kind = g_ring[idx].kind;
                pts = g_ring[idx].pts;
                len = g_ring[idx].len;
                if (kind == 0) {
                    g_ring_head = (g_ring_head + 1) % LV_RING_SLOTS;
                    g_ring_count--;
                    mutexUnlock(&g_ring_lock);
                    continue;
                }
                // Keep the head occupied until the sole USB consumer is done.
                // Page-aligned g_ring_bufs holds the LV01 header + payload for zero-copy DMA.
                ring_pkt = g_ring_bufs[idx];
                video = true;
                have = true;
            }
            mutexUnlock(&g_ring_lock);
        }

        if (!have) {
            mutexLock(&g_tx_lock);
            while (!g_tx_signal && g_running) {
                condvarWait(&g_ring_cv, &g_tx_lock);
            }
            mutexUnlock(&g_tx_lock);
            continue;
        }

        bool ok = video ? usb_send_framed_zerocopy(ring_pkt, len)
                        : usb_send_packet_direct(kind, pts, tx_buf, len);
        if (!ok) {
            ring_clear_locked_reset();
        } else if (video) {
            mutexLock(&g_ring_lock);
            g_ring_head = (g_ring_head + 1) % LV_RING_SLOTS;
            g_ring_count--;
            mutexUnlock(&g_ring_lock);
        }
    }
}

static u8 g_sps[256];
static u16 g_sps_len = 0;
static u8 g_pps[256];
static u16 g_pps_len = 0;
static bool g_sets_dirty = false;

static u64 g_vid_fps_tick = 0;
static u32 g_vid_fps_frames = 0;

static void record_sent_stats(u32 source, u32 enc_us) {
    u64 now_t = armGetSystemTick();
    if (!g_vid_fps_tick) g_vid_fps_tick = now_t;
    g_vid_fps_frames++;
    u64 dt_ns = armTicksToNs(now_t - g_vid_fps_tick);
    mutexLock(&g_state_lock);
    g_frames_sent++;
    g_source = source;
    g_enc_us = enc_us;
    if (dt_ns >= 1000000000ULL) {
        g_fps_x10 = (u32)((u64)g_vid_fps_frames * 10000000000ULL / dt_ns);
        g_vid_fps_frames = 0;
        g_vid_fps_tick = now_t;
    }
    mutexUnlock(&g_state_lock);
}

static Result ring_encode_avcc_zerocopy(LvNvenc *enc, u64 pts, u32 *avcc_len_out, u32 *enc_us_out, bool *queued_out) {
    *avcc_len_out = 0;
    *enc_us_out = 0;
    *queued_out = false;
    bool expect_hdr = lv_nvenc_will_idr(enc) || g_sets_dirty || g_need_headers;
    if (expect_hdr && (g_sps_len == 0 || g_pps_len == 0)) {
        g_need_headers = true;
        return MAKERESULT(Module_Libnx, LibnxError_BadInput);
    }

    u8 sets[520];
    u32 sets_len = 0;
    if (expect_hdr) {
        sets[sets_len++] = (u8)(g_sps_len >> 8);
        sets[sets_len++] = (u8)(g_sps_len & 0xff);
        memcpy(sets + sets_len, g_sps, g_sps_len); sets_len += g_sps_len;
        sets[sets_len++] = (u8)(g_pps_len >> 8);
        sets[sets_len++] = (u8)(g_pps_len & 0xff);
        memcpy(sets + sets_len, g_pps, g_pps_len); sets_len += g_pps_len;
    }

    const u32 need_slots = expect_hdr ? 2u : 1u;
    u32 idx0 = 0, idx1 = 0, gen = 0;
    mutexLock(&g_ring_lock);
    if (g_ring_count + need_slots > LV_RING_SLOTS) {
        g_need_headers = true;
        mutexUnlock(&g_ring_lock);
        lv_nvenc_force_idr(enc);
        return 0;
    }
    gen = g_ring_gen;
    if (expect_hdr) {
        idx0 = g_ring_tail;
        idx1 = (g_ring_tail + 1u) % LV_RING_SLOTS;
        g_ring[idx0].kind = 1; g_ring[idx0].ready = false;
        g_ring[idx1].kind = 2; g_ring[idx1].ready = false;
    } else {
        idx1 = g_ring_tail;
        g_ring[idx1].kind = 2; g_ring[idx1].ready = false;
    }
    g_ring_tail = (g_ring_tail + need_slots) % LV_RING_SLOTS;
    g_ring_count += need_slots;
    mutexUnlock(&g_ring_lock);

    u32 avcc_len = 0, enc_us = 0;
    bool is_idr = false;
    if (expect_hdr) lv_nvenc_force_idr(enc);
    Result grc = lv_nvenc_encode_avcc(enc, g_ring_bufs[idx1] + 20u, LV_MAX_PKT_DATA, &avcc_len, &enc_us, &is_idr);
    *avcc_len_out = avcc_len;
    *enc_us_out = enc_us;

    if (R_FAILED(grc) || avcc_len == 0 || (!expect_hdr && (is_idr || g_sets_dirty || g_need_headers))) {
        mutexLock(&g_ring_lock);
        if (g_ring_gen == gen) {
            if (expect_hdr) { g_ring[idx0].kind = 0; g_ring[idx0].ready = true; }
            g_ring[idx1].kind = 0; g_ring[idx1].ready = true;
        }
        g_need_headers = true;
        mutexUnlock(&g_ring_lock);
        lv_nvenc_force_idr(enc);
        tx_signal_wake();
        return grc;
    }

    u8 *vslot = g_ring_bufs[idx1];
    memcpy(vslot, "LV01", 4);
    vslot[4] = 2;
    vslot[5] = 0; vslot[6] = 0; vslot[7] = 0;
    memcpy(vslot + 8, &avcc_len, 4);
    memcpy(vslot + 12, &pts, 8);
    if (expect_hdr) ring_write_video_slot(idx0, 1, pts, sets, sets_len);

    mutexLock(&g_ring_lock);
    if (g_ring_gen == gen) {
        if (expect_hdr) {
            g_ring[idx0].ready = true;
            g_sets_dirty = false;
            g_need_headers = false;
        }
        g_ring[idx1].kind = 2;
        g_ring[idx1].pts = pts;
        g_ring[idx1].len = 20u + avcc_len;
        g_ring[idx1].ready = true;
        *queued_out = true;
    } else {
        g_need_headers = true;
        lv_nvenc_force_idr(enc);
    }
    mutexUnlock(&g_ring_lock);
    if (*queued_out) tx_signal_wake();
    return 0;
}

static Result capssc_ensure(void) {
    if (g_capssc_inited) return 0;
    if (R_FAILED(smInitialize())) return MAKERESULT(Module_Libnx, LibnxError_InitFail_SM);
    Result irc = capsscInitialize();
    smExit();
    if (R_SUCCEEDED(irc)) g_capssc_inited = true;
    return irc;
}

static bool try_capture_menu_jpeg(u8 *vbuf, size_t vbuf_cap, Result *err_out) {
    Result irc = capssc_ensure();
    if (R_FAILED(irc)) {
        if (err_out) *err_out = irc;
        return false;
    }
    u64 jsz = 0;
    Result jrc = capsscCaptureJpegScreenShot(&jsz, vbuf, vbuf_cap, ViLayerStack_Default, 100000000ULL);
    if (R_SUCCEEDED(jrc) && jsz > 0 && jsz <= LV_MAX_PKT_DATA) {
        u64 pts = armTicksToNs(armGetSystemTick()) / 1000ULL;
        if (ring_push(5, pts, vbuf, (u32)jsz)) {
            record_sent_stats(LV_CAP_SRC_MENU, 0);
        }
        if (err_out) *err_out = 0;
        return true;
    }
    if (err_out) *err_out = R_FAILED(jrc) ? jrc : MAKERESULT(Module_Libnx, LibnxError_BadInput);
    return false;
}

#define LV_REMOTE_CACHE_SLOTS 4

typedef struct {
    bool  used;
    u32   nvmap_id;
    NvMap map;
    u32   iova;
    u64   last_used;
} LvRemoteSlot;

typedef struct {
    bool         nv_inited;
    bool         vic_open;
    LvVicContext vic;
    LvNvenc     *enc;
    u32          enc_w;
    u32          enc_h;
    u32          enc_pitch;
    u32          enc_uv_off;
    u32          enc_in_iova;
    bool         enc_in_mapped;
    u32          req_w;
    u32          req_h;
    u32          cfg_w;
    u32          cfg_h;
    u32          cfg_bitrate;
    void        *capture_memory[2];
    u32          capture_bytes;
    NvMap        capture_map[2];
    u32          capture_iova[2];
    Service      dmnt;
    LvGameDebug  debug;
    s8           vi_direct_state; // 0 = untried, 1 = zero-copy NvMap, -1 = CPU copy fallback
    u64          shrink_since_tick;
    LvRemoteSlot slots[LV_REMOTE_CACHE_SLOTS];
    u64          lru_seq;
} LvGamePipe;

static void game_pipe_clear_cache(LvGamePipe *p) {
    for (int i = 0; i < LV_REMOTE_CACHE_SLOTS; i++) {
        if (p->slots[i].used) {
            if (p->slots[i].iova && p->vic_open) {
                nvioctl_command_buffer_map m = {
                    .handle = nvMapGetHandle(&p->slots[i].map),
                    .iova = p->slots[i].iova,
                };
                nvioctlChannel_UnmapCommandBuffer(p->vic.channel, &m, 1, false);
            }
            if (p->slots[i].map.has_init) {
                nvMapClose(&p->slots[i].map);
            }
            memset(&p->slots[i], 0, sizeof(p->slots[i]));
        }
    }
}

static void game_pipe_unmap_capture_slot(LvGamePipe *p, int i) {
    if (i < 0 || i > 1) return;
    if (p->capture_iova[i] && p->vic_open) {
        nvioctl_command_buffer_map src = {.handle = nvMapGetHandle(&p->capture_map[i]), .iova = p->capture_iova[i]};
        nvioctlChannel_UnmapCommandBuffer(p->vic.channel, &src, 1, false);
    }
    if (p->capture_map[i].has_init) nvMapClose(&p->capture_map[i]);
    p->capture_map[i] = (NvMap){0};
    p->capture_iova[i] = 0;
}

static void game_pipe_unmap_capture(LvGamePipe *p) {
    game_pipe_unmap_capture_slot(p, 0);
    game_pipe_unmap_capture_slot(p, 1);
}

static void game_pipe_close_enc(LvGamePipe *p) {
    game_pipe_unmap_capture(p);
    if (p->enc) {
        if (p->enc_in_mapped && p->vic_open) {
            NvMap *in_map = lv_nvenc_input_nvmap(p->enc, NULL, NULL, NULL, NULL);
            if (in_map && in_map->has_init) {
                nvioctl_command_buffer_map m = {
                    .handle = nvMapGetHandle(in_map),
                    .iova = p->enc_in_iova,
                };
                nvioctlChannel_UnmapCommandBuffer(p->vic.channel, &m, 1, false);
            }
        }
        lv_nvenc_close(p->enc);
        p->enc = NULL;
    }
    p->enc_in_mapped = false;
    p->enc_in_iova = 0;
    p->capture_memory[0] = NULL;
    p->capture_memory[1] = NULL;
    p->capture_bytes = 0;
    p->req_w = 0;
    p->req_h = 0;
    p->cfg_w = 0;
    p->cfg_h = 0;
}

static void vi_overlay_close(LvGamePipe *p) {
    mutexLock(&g_ovl_lock);
    if (g_ovl.mapped && p && p->vic_open && g_ovl.map.has_init) {
        nvioctl_command_buffer_map m = {
            .handle = nvMapGetHandle(&g_ovl.map),
            .iova = g_ovl.iova,
        };
        nvioctlChannel_UnmapCommandBuffer(p->vic.channel, &m, 1, false);
    }
    if (g_ovl.map.has_init) nvMapClose(&g_ovl.map);
    lv_game_debug_close(&g_ovl.debug);
    memset(&g_ovl, 0, sizeof(g_ovl));
    mutexUnlock(&g_ovl_lock);
}

static void game_pipe_close(LvGamePipe *p) {
    lv_resolve_close();
    vi_overlay_close(p);
    game_pipe_clear_cache(p);
    game_pipe_close_enc(p);
    p->vi_direct_state = 0;
    p->shrink_since_tick = 0;
    if (serviceIsActive(&p->dmnt)) serviceClose(&p->dmnt);
    lv_game_debug_close(&p->debug);
    if (p->vic_open) {
        lv_vic_close(&p->vic);
        p->vic_open = false;
    }
    if (p->nv_inited) {
        nvMapExit();
        nvFenceExit();
        nvExit();
        __nx_nv_service_type = (u32)NvServiceType_Auto;
        p->nv_inited = false;
    }
}

static bool game_pipe_open_nv(LvGamePipe *p, LvNvencInitReport *report, Result *out_rc) {
    if (p->nv_inited && p->vic_open) return true;
    static const u32 types[] = {
        (u32)NvServiceType_System,
        (u32)NvServiceType_Factory,
        (u32)NvServiceType_Auto,
        (u32)NvServiceType_Application,
    };
    Result best = MAKERESULT(Module_Libnx, LibnxError_NotFound);
    const char *best_stage = "nv_init";
    unsigned best_progress = 0;
    for (size_t i = 0; i < sizeof(types) / sizeof(types[0]); i++) {
        __nx_nv_service_type = types[i];
        Result rc = nvInitialize();
        if (R_FAILED(rc)) {
            if (best_progress == 0) best = rc;
            continue;
        }
        rc = nvFenceInit();
        if (R_FAILED(rc)) {
            nvExit();
            if (best_progress <= 1) { best = rc; best_stage = "nv_fence_init"; best_progress = 1; }
            continue;
        }
        rc = nvMapInit();
        if (R_FAILED(rc)) {
            nvFenceExit();
            nvExit();
            if (best_progress <= 2) { best = rc; best_stage = "nvmap_init"; best_progress = 2; }
            continue;
        }
        const char *vic_stage = NULL;
        rc = lv_vic_open_ex(&p->vic, &vic_stage);
        if (R_SUCCEEDED(rc)) {
            u32 msenc_probe = 0;
            rc = nvOpen(&msenc_probe, "/dev/nvhost-msenc");
            if (R_SUCCEEDED(rc)) {
                nvClose(msenc_probe);
            } else {
                lv_vic_close(&p->vic);
                vic_stage = "msenc_probe";
            }
        }
        if (R_FAILED(rc)) {
            nvMapExit();
            nvFenceExit();
            nvExit();
            best = rc;
            best_stage = vic_stage;
            best_progress = 3;
            continue;
        }
        p->nv_inited = true;
        p->vic_open = true;
        if (out_rc) *out_rc = 0;
        return true;
    }
    __nx_nv_service_type = (u32)NvServiceType_Auto;
    report->stage = best_stage;
    if (out_rc) *out_rc = best;
    return false;
}

static void vi_encode_drain(void);

static void game_pipe_update_parameter_sets(LvNvenc *enc) {
    const u8 *sps = NULL, *pps = NULL;
    u32 sps_len = 0, pps_len = 0;
    lv_nvenc_get_sps_pps(enc, &sps, &sps_len, &pps, &pps_len);
    if (sps && sps_len <= sizeof(g_sps) && pps && pps_len <= sizeof(g_pps)) {
        memcpy(g_sps, sps, sps_len);
        g_sps_len = (u16)sps_len;
        memcpy(g_pps, pps, pps_len);
        g_pps_len = (u16)pps_len;
        g_sets_dirty = true;
        g_need_headers = true;
    }
}

static bool game_pipe_ensure(LvGamePipe *p, u32 w, u32 h, u32 bitrate, u32 capture_bytes,
                             LvNvencInitReport *report, Result *out_rc) {
    *report = (LvNvencInitReport){.stage = "ready", .system_free = UINT64_MAX, .process_free = UINT64_MAX};
    if (!game_pipe_open_nv(p, report, out_rc)) return false;
    if (p->enc && p->cfg_w >= w && p->cfg_h >= h && p->capture_bytes >= capture_bytes) {
        bool keep_open = (p->req_w == w && p->req_h == h);
        if (keep_open) {
            p->shrink_since_tick = 0;
        } else {
            u64 now = armGetSystemTick();
            if (!p->shrink_since_tick) p->shrink_since_tick = now;
            // Hold larger encoder open across brief 720p transitions/loading; shrink only after 3s stable.
            if (armTicksToNs(now - p->shrink_since_tick) < 3000000000ULL) {
                keep_open = true;
            } else {
                p->shrink_since_tick = 0;
            }
        }
        if (keep_open) {
            if (p->cfg_bitrate != bitrate) {
                vi_encode_drain();
                Result rc = lv_nvenc_set_bitrate(p->enc, bitrate);
                if (R_FAILED(rc)) {
                    report->stage = "bitrate";
                    if (out_rc) *out_rc = rc;
                    return false;
                }
                if (lv_h264_level(p->cfg_bitrate) != lv_h264_level(bitrate)) {
                    game_pipe_update_parameter_sets(p->enc);
                }
                p->cfg_bitrate = bitrate;
            }
            return true;
        }
    } else {
        p->shrink_since_tick = 0;
    }
    vi_encode_drain();
    game_pipe_close_enc(p);

    Result rc = 0;
    u32 active_w = w, active_h = h;
    void *capture_base = NULL;
    if (capture_bytes) {
        p->enc = lv_nvenc_open_capture(active_w, active_h, bitrate, g_nvenc_workspace, capture_bytes * 2u,
                                      &capture_base, report, &rc);
    } else {
        p->enc = lv_nvenc_open_workspace(active_w, active_h, bitrate, g_nvenc_workspace, report, &rc);
    }
    if (!p->enc && !capture_bytes && active_w > 1280u) {
        active_w = 1280u;
        active_h = 720u;
        p->enc = lv_nvenc_open_workspace(active_w, active_h, bitrate, g_nvenc_workspace, report, &rc);
    }
    if (!p->enc) {
        if (out_rc) *out_rc = rc;
        return false;
    }
    if (capture_bytes && capture_base) {
        p->capture_memory[0] = capture_base;
        p->capture_memory[1] = (u8 *)capture_base + capture_bytes;
    }

    NvMap *in_map = lv_nvenc_input_nvmap(p->enc, &p->enc_pitch, &p->enc_uv_off, &p->enc_w, &p->enc_h);
    nvioctl_command_buffer_map m = { .handle = nvMapGetHandle(in_map) };
    rc = nvioctlChannel_MapCommandBuffer(p->vic.channel, &m, 1, false);
    if (R_FAILED(rc)) {
        report->stage = "vic_map_nv12";
        game_pipe_close_enc(p);
        if (out_rc) *out_rc = rc;
        return false;
    }
    p->enc_in_iova = m.iova;
    p->enc_in_mapped = true;
    p->capture_bytes = capture_bytes;
    p->req_w = w;
    p->req_h = h;
    p->cfg_w = active_w;
    p->cfg_h = active_h;
    p->cfg_bitrate = bitrate;

    game_pipe_update_parameter_sets(p->enc);
    if (out_rc) *out_rc = 0;
    return true;
}

static bool game_pipe_lookup_src(LvGamePipe *p, u32 nvmap_id, u32 *iova_out, u32 *size_out,
                                 Result *import_rc, Result *map_rc) {
    *import_rc = 0;
    *map_rc = 0;
    if (!nvmap_id) {
        *import_rc = MAKERESULT(Module_Libnx, LibnxError_BadInput);
        return false;
    }
    int free_idx = -1;
    int oldest_idx = 0;
    for (int i = 0; i < LV_REMOTE_CACHE_SLOTS; i++) {
        if (p->slots[i].used && p->slots[i].nvmap_id == nvmap_id) {
            p->slots[i].last_used = ++p->lru_seq;
            *iova_out = p->slots[i].iova;
            *size_out = nvMapGetSize(&p->slots[i].map);
            return true;
        }
        if (!p->slots[i].used && free_idx < 0) free_idx = i;
        if (p->slots[i].used && p->slots[i].last_used < p->slots[oldest_idx].last_used) oldest_idx = i;
    }

    int slot_idx = (free_idx >= 0) ? free_idx : oldest_idx;
    LvRemoteSlot *slot = &p->slots[slot_idx];
    if (slot->used) {
        if (slot->iova) {
            nvioctl_command_buffer_map um = {
                .handle = nvMapGetHandle(&slot->map),
                .iova = slot->iova,
            };
            nvioctlChannel_UnmapCommandBuffer(p->vic.channel, &um, 1, false);
        }
        if (slot->map.has_init) nvMapClose(&slot->map);
        memset(slot, 0, sizeof(*slot));
    }

    Result rc = nvMapLoadRemote(&slot->map, nvmap_id);
    if (R_FAILED(rc)) {
        *import_rc = rc;
        return false;
    }
    nvioctl_command_buffer_map m = { .handle = nvMapGetHandle(&slot->map) };
    rc = nvioctlChannel_MapCommandBuffer(p->vic.channel, &m, 1, false);
    if (R_FAILED(rc)) {
        nvMapClose(&slot->map);
        memset(slot, 0, sizeof(*slot));
        *map_rc = rc;
        return false;
    }
    slot->used = true;
    slot->nvmap_id = nvmap_id;
    slot->iova = m.iova;
    slot->last_used = ++p->lru_seq;
    *iova_out = slot->iova;
    *size_out = nvMapGetSize(&slot->map);
    return true;
}

static void capssc_close(void) {
    if (!g_capssc_inited) return;
    capsscExit();
    g_capssc_inited = false;
}

static bool send_trace(const char *msg);

typedef enum {
    PipeDiagInit, PipeDiagImport, PipeDiagFromId, PipeDiagSize, PipeDiagBounds, PipeDiagMap, PipeDiagAddress, PipeDiagLease,
    PipeDiagFence, PipeDiagRegistry, PipeDiagDmnt, PipeDiagCopy, PipeDiagResolve, PipeDiagCompositorOpen, PipeDiagCompositorRead,
    PipeDiagStaging, PipeDiagVic, PipeDiagPixels, PipeDiagNvenc, PipeDiagQueue,
    PipeDiagCount,
} PipeDiagStage;

static u32 g_pipe_run;
static u64 g_pipe_last_tick[PipeDiagCount];
static Result g_pipe_last_result[PipeDiagCount];

static void pipe_diag(PipeDiagStage stage, Result rc, u64 elapsed_us, u32 detail_a, u32 detail_b) {
    static const char *const names[PipeDiagCount] = {
        "init", "nvmap_import", "nvmap_from_id", "nvmap_size", "nvmap_bounds", "vic_map", "vic_map_address", "read_lease",
        "gpu_fence", "frame_allocation", "frame_reader", "frame_copy", "gpu_resolve", "compositor_open_rgba", "compositor_read_rgba",
        "staging_nvmap", "vic", "luma_sample", "nvenc", "usb_queue",
    };
    u64 now = armGetSystemTick();
    u64 last = g_pipe_last_tick[stage];
    if (last && rc == g_pipe_last_result[stage]) {
        if (R_SUCCEEDED(rc)) return;
        if (armTicksToNs(now - last) < 2000000000ULL) return;
    }
    g_pipe_last_tick[stage] = now;
    g_pipe_last_result[stage] = rc;

    char msg[128];
    snprintf(msg, sizeof(msg), "LVPIPE run=%08X %s rc=%08X us=%llu a=%u b=%u",
             g_pipe_run, names[stage], rc, (unsigned long long)elapsed_us, detail_a, detail_b);
    if (R_FAILED(rc) && g_sd_mounted) {
        mutexLock(&g_diag_lock);
        FILE *f = fopen(LV_DIAG_PATH, "a");
        if (f) {
            fprintf(f, "[%llums] %s\n", (unsigned long long)(armTicksToNs(now) / 1000000ULL), msg);
            fclose(f);
        }
        mutexUnlock(&g_diag_lock);
    }
    if (R_FAILED(rc)) send_trace(msg);
}

static void pipe_init_record(const LvNvencInitReport *report, Result rc) {
    if (!report->heap_bytes && !rc) return;
    char msg[192];
    snprintf(msg, sizeof(msg), "LVINIT run=%08X stage=%s rc=%08X heap_kib=%u system_kib=%lld process_kib=%lld",
             g_pipe_run, report->stage ? report->stage : "unknown", rc, report->heap_bytes / 1024,
             report->system_free == UINT64_MAX ? -1LL : (long long)(report->system_free / 1024),
             report->process_free == UINT64_MAX ? -1LL : (long long)(report->process_free / 1024));
    if (g_sd_mounted) {
        mutexLock(&g_diag_lock);
        FILE *f = fopen(LV_DIAG_PATH, "a");
        if (f) {
            fprintf(f, "[%llums] %s\n", (unsigned long long)(armTicksToNs(armGetSystemTick()) / 1000000ULL), msg);
            fclose(f);
        }
        mutexUnlock(&g_diag_lock);
    }
    send_trace(msg);
}

static Result vi_frame_offer(const LvViFrame *frame) {
    mutexLock(&g_vi_lock);
    u64 now = armGetSystemTick();
    const u64 flags = frame->frame.reserved;
    if (flags & LV_FRAME_FLAG_UI_RESET) {
        if (g_shared_ui_pid == frame->process_id && g_shared_ui_address == frame->allocation_address &&
            g_shared_ui_generation == frame->frame.syncpt_id) {
            memset(g_shared_ui_seq, 0, sizeof(g_shared_ui_seq));
            if ((g_vi.latest.frame.reserved & LV_FRAME_FLAG_SHARED_UI) &&
                g_vi.latest.process_id == g_shared_ui_pid &&
                g_vi.latest.allocation_address == g_shared_ui_address &&
                g_vi.latest.frame.syncpt_id == g_shared_ui_generation) g_vi.has_new = false;
        }
        mutexUnlock(&g_vi_lock);
        return 0;
    }
    if (flags & LV_FRAME_FLAG_SHARED_UI) {
        const u32 slot = frame->frame.nvmap_id - 1u;
        if (g_shared_ui_pid != frame->process_id || g_shared_ui_address != frame->allocation_address ||
            g_shared_ui_generation != frame->frame.syncpt_id) {
            g_shared_ui_generation = frame->frame.syncpt_id;
            g_shared_ui_pid = frame->process_id;
            g_shared_ui_address = frame->allocation_address;
            memset(g_shared_ui_seq, 0, sizeof(g_shared_ui_seq));
        }
        if (flags & LV_FRAME_FLAG_UI_ACQUIRE) {
            g_shared_ui_seq[slot] = 0;
            mutexUnlock(&g_vi_lock);
            return 0;
        }
        g_shared_ui_seq[slot] = frame->frame.frame_seq;
    }
    if (flags & LV_FRAME_FLAG_OVERLAY) {
        g_vi_ovl.latest = *frame;
        g_vi_ovl.tick = now;
        g_vi_ovl.has_new = true;
    } else {
        /* Prioritize game frames over applet frames if both arrive within 250 ms. */
        bool cur_is_game = g_vi.tick && !(g_vi.latest.frame.reserved & LV_FRAME_FLAG_APPLET) &&
                           armTicksToNs(now - g_vi.tick) < 250000000ULL;
        bool new_is_applet = (frame->frame.reserved & LV_FRAME_FLAG_APPLET) != 0;
        if (!new_is_applet || !cur_is_game) {
            g_vi.latest = *frame;
            g_vi.tick = now;
            g_vi.has_new = true;
        }
    }
    condvarWakeOne(&g_vi_wake);
    mutexUnlock(&g_vi_lock);
    return 0;
}

static bool vi_frame_receive(LvViFrame *frame, bool *ovl_ready, bool applet) {
    mutexLock(&g_vi_lock);
    Result rc = 0;
    while (!g_vi.has_new && !(applet && g_vi_ovl.has_new) && R_SUCCEEDED(rc)) {
        rc = condvarWaitTimeout(&g_vi_wake, &g_vi_lock, 18000000ULL);
    }
    bool received = g_vi.has_new;
    if (received) {
        *frame = g_vi.latest;
        g_vi.has_new = false;
    }
    if (ovl_ready) *ovl_ready = applet && g_vi_ovl.has_new;
    mutexUnlock(&g_vi_lock);
    return received;
}

static void vi_frame_release(Result rc) {
    (void)rc;
}

static bool vi_frame_valid(const LvViFrame *request) {
    const LvCapFrame *f = &request->frame;
    if (f->magic != LV_CAP_MAGIC || !f->nvmap_id || !f->frame_seq ||
        (f->pitch & 63u) || (f->offset & 255u) || f->block_height_log2 > 5 ||
        request->fence_count > LV_VI_MAX_FENCES) {
        return false;
    }
    if (f->reserved & LV_FRAME_FLAG_UI_RESET) {
        const u64 reset_flags = LV_FRAME_FLAG_SHARED_UI | LV_FRAME_FLAG_APPLET | LV_FRAME_FLAG_UI_RESET;
        return f->reserved == reset_flags && request->program_id == LV_SYSTEM_VI_PROGRAM_ID &&
               request->process_id && request->allocation_address && request->fence_count == 0;
    }
    if (f->reserved & LV_FRAME_FLAG_SHARED_UI) {
        const u64 flags = f->reserved;
        const u64 allowed = LV_FRAME_FLAG_SHARED_UI | LV_FRAME_FLAG_UI_ACQUIRE | LV_FRAME_FLAG_APPLET;
        return !(flags & ~allowed) && (flags & LV_FRAME_FLAG_APPLET) &&
               request->program_id == LV_SYSTEM_VI_PROGRAM_ID &&
               request->process_id && request->allocation_address && !(request->allocation_address & 0xFFFu) &&
               request->allocation_size >= LV_UI_SLOT_BYTES &&
               request->allocation_size <= LV_UI_MAX_POOL_BYTES && !(request->allocation_size & 0xFFFu) &&
               f->nvmap_id <= LV_UI_MAX_SLOTS &&
               f->width == LV_UI_WIDTH && f->height == LV_UI_HEIGHT && f->pitch == LV_UI_PITCH &&
               f->block_height_log2 == LV_UI_BLOCK_HEIGHT_LOG2 && f->pixel_format == PIXEL_FORMAT_RGBA_8888 &&
               f->offset <= request->allocation_size - LV_UI_SLOT_BYTES && !(f->offset & 0xFFFu) &&
               (flags & LV_FRAME_FLAG_UI_ACQUIRE ? request->fence_count == 0 : request->fence_count > 0);
    }
    if (f->reserved & LV_FRAME_FLAG_UI_ACQUIRE) return false;
    if (f->reserved & LV_FRAME_FLAG_OVERLAY) {
        if (f->reserved & LV_FRAME_FLAG_OVERLAY_CLEAR) return true;
        u32 bpp = (f->pixel_format == PIXEL_FORMAT_RGBA_4444) ? 2u : 4u;
        return f->width >= 64u && f->width <= 1280u && f->height >= 16u && f->height <= 720u &&
               f->pitch >= f->width * bpp && f->pitch <= 16384u &&
               (f->pixel_format == PIXEL_FORMAT_RGBA_4444 || f->pixel_format == PIXEL_FORMAT_RGBA_8888 ||
                f->pixel_format == PIXEL_FORMAT_RGBX_8888 || f->pixel_format == PIXEL_FORMAT_BGRA_8888);
    }
    if (f->reserved & LV_FRAME_GPU_RESOLVE) {
        return f->nvmap_id != 0 && f->syncpt_id == NvKind_C32_2CRA &&
               request->fence_count > 0 &&
               f->width >= 128u && f->width <= 1920u && f->height >= 128u && f->height <= 1080u &&
               f->pitch >= f->width * 4u && f->pitch <= 16384u &&
               (f->pixel_format == PIXEL_FORMAT_RGBA_8888 || f->pixel_format == PIXEL_FORMAT_RGBX_8888 ||
                f->pixel_format == PIXEL_FORMAT_BGRA_8888);
    }
    return f->width >= 128u && f->width <= 1920u && f->height >= 128u && f->height <= 1080u &&
           f->pitch >= f->width * 4u && f->pitch <= 16384u &&
           (f->pixel_format == PIXEL_FORMAT_RGBA_8888 || f->pixel_format == PIXEL_FORMAT_RGBX_8888 ||
            f->pixel_format == PIXEL_FORMAT_BGRA_8888);
}

static LvCaptureSurface vi_surface(const LvCapFrame *frame) {
    if (frame->reserved & LV_FRAME_GPU_RESOLVE) {
        const u32 pitch = (frame->width * 4u + 255u) & ~255u;
        return (LvCaptureSurface){
            .width = frame->width, .height = frame->height, .pitch = pitch,
            .span = pitch * frame->height,
            .block_height_log2 = 0u, .id = frame->nvmap_id,
            .flip_y = 0u, .pitch_linear = true,
        };
    }
    const bool linear = (frame->reserved & LV_FRAME_COMPOSITOR_RGBA) != 0;
    const u32 rows = linear ? 1u : (8u << frame->block_height_log2);
    return (LvCaptureSurface){
        .width = frame->width, .height = frame->height, .pitch = frame->pitch,
        .span = frame->pitch * ((frame->height + rows - 1u) & ~(rows - 1u)),
        .block_height_log2 = linear ? 0u : frame->block_height_log2, .id = frame->nvmap_id,
        .flip_y = linear ? 0u : ((frame->reserved & 2u) ? 1u : 0u),
        .pitch_linear = linear,
    };
}

static bool vi_allocation_valid(const LvViFrame *request, const LvCaptureSurface *surface) {
    const u32 offset = request->frame.offset;
    return request->process_id && request->allocation_address &&
           !(request->allocation_address & 0xFFFu) && offset < request->allocation_size &&
           surface->span <= request->allocation_size - offset &&
           request->allocation_address <= UINT64_MAX - request->allocation_size;
}

static bool sm_has_service(const char *name) {
    SmServiceName svc = smEncodeName(name);
    u8 has = 0;
    Result rc = hosversionAtLeast(12, 0, 0)
        ? tipcDispatchInOut(smGetServiceSessionTipc(), 65100, svc, has)
        : serviceDispatchInOut(smGetServiceSession(), 65100, svc, has);
    return R_SUCCEEDED(rc) && has != 0;
}

static Result vi_debug_owner(LvGamePipe *pipe, const LvViFrame *request) {
    if (!serviceIsActive(&pipe->dmnt)) {
        if (!sm_has_service("dmnt:cht")) return MAKERESULT(Module_Libnx, LibnxError_NotFound);
        Result rc = smGetService(&pipe->dmnt, "dmnt:cht");
        if (R_FAILED(rc)) return rc;
    }
    struct { u64 pid; u64 program; u8 rest[0x60]; } metadata;
    Result rc = serviceDispatchOut(&pipe->dmnt, 65002, metadata);
    if (R_SUCCEEDED(rc) && (metadata.pid != request->process_id || metadata.program != request->program_id)) {
        rc = MAKERESULT(Module_Libnx, LibnxError_BadInput);
    }
    if (rc == KERNELRESULT(ConnectionClosed)) serviceClose(&pipe->dmnt);
    return rc;
}

static Result vi_read_dmnt(LvGamePipe *pipe, const LvViFrame *request, u64 address, size_t span, int slot) {
    Result rc = vi_debug_owner(pipe, request);
    if (R_FAILED(rc)) return rc;

    MemoryInfo region;
    rc = serviceDispatchInOut(&pipe->dmnt, 65104, address, region);
    if (R_FAILED(rc)) return rc;
    if (!(region.perm & Perm_R) || (region.perm & Perm_X) || !(region.attr & MemAttr_IsDeviceMapped) ||
        region.addr > address || address - region.addr >= region.size ||
        span > region.size - (address - region.addr)) {
        return MAKERESULT(Module_Libnx, LibnxError_BadInput);
    }

    const struct { u64 address; u64 size; } input = {address, span};
    rc = serviceDispatchIn(&pipe->dmnt, 65102, input,
        .buffer_attrs = {SfBufferAttr_HipcMapAlias | SfBufferAttr_Out},
        .buffers = {{pipe->capture_memory[slot], span}});
    if (R_SUCCEEDED(rc)) rc = vi_debug_owner(pipe, request);
    return rc;
}

static bool vi_shared_pool_current(const LvViFrame *request) {
    mutexLock(&g_vi_lock);
    const bool current = g_shared_ui_pid == request->process_id &&
                         g_shared_ui_address == request->allocation_address &&
                         g_shared_ui_generation == request->frame.syncpt_id;
    mutexUnlock(&g_vi_lock);
    return current;
}

static Result vi_wait_producer_fences(const LvViFrame *frame, u64 *elapsed_us) {
    const u64 start = armGetSystemTick();
    // Games with pipelined GPU queues frequently signal >16 ms after QueueBuffer.
    const s32 budget_us = 50000;
    for (u32 i = 0; i < frame->fence_count; ++i) {
        NvFence fence = {.id = frame->fences[i].id, .value = frame->fences[i].value};
        s32 remaining = budget_us - (s32)(armTicksToNs(armGetSystemTick() - start) / 1000);
        Result rc = nvFenceWait(&fence, remaining > 0 ? remaining : 0);
        *elapsed_us = armTicksToNs(armGetSystemTick() - start) / 1000;
        if (R_FAILED(rc)) return rc;
    }
    return 0;
}

static Result vi_take_pixels(LvGamePipe *pipe, const LvViFrame *request, const LvCaptureSurface *surface,
                             int slot, PipeDiagStage *stage, u64 *fence_us, u64 *elapsed_us) {
    *stage = PipeDiagRegistry;
    if (!vi_allocation_valid(request, surface) || surface->span > pipe->capture_bytes ||
        slot < 0 || slot > 1 || !pipe->capture_memory[slot]) {
        return MAKERESULT(Module_Libnx, LibnxError_BadInput);
    }

    *stage = PipeDiagFence;
    Result rc = vi_wait_producer_fences(request, fence_us);
    if (R_FAILED(rc)) return rc;

    *stage = PipeDiagCopy;
    const bool shared_ui = (request->frame.reserved & LV_FRAME_FLAG_SHARED_UI) != 0;
    if (shared_ui && !vi_shared_pool_current(request)) return KERNELRESULT(TimedOut);
    const u64 start = armGetSystemTick();
    const u64 address = request->allocation_address + request->frame.offset;
    if (pipe->debug.started) {
        rc = lv_game_debug_read(&pipe->debug, address, surface->span, pipe->capture_memory[slot]);
    } else {
        rc = vi_read_dmnt(pipe, request, address, surface->span, slot);
    }
    if (R_SUCCEEDED(rc) && shared_ui && !vi_shared_pool_current(request)) rc = KERNELRESULT(TimedOut);
    *elapsed_us = armTicksToNs(armGetSystemTick() - start) / 1000;
    return rc;
}

static Result vi_take_compositor_pixels(LvGamePipe *pipe, const LvCaptureSurface *surface,
                                        int slot, PipeDiagStage *stage, u64 *elapsed_us) {
    *stage = PipeDiagCompositorOpen;
    if (!surface->pitch_linear || !surface->span || surface->span > pipe->capture_bytes ||
        slot < 0 || slot > 1 || !pipe->capture_memory[slot]) {
        return MAKERESULT(Module_Libnx, LibnxError_BadInput);
    }
    // caps:sc maps the destination buffer via HipcMapAlias; ensure no NvMap pin remains on this slot.
    game_pipe_unmap_capture_slot(pipe, slot);
    Result irc = capssc_ensure();
    if (R_FAILED(irc)) return irc;

    const u64 start = armGetSystemTick();
    u64 stream_size = 0, stream_w = 0, stream_h = 0;
    Result rc = capsscOpenRawScreenShotReadStream(&stream_size, &stream_w, &stream_h,
                                                 ViLayerStack_ApplicationForDebug, 50000000ULL);
    if (R_FAILED(rc)) {
        *elapsed_us = armTicksToNs(armGetSystemTick() - start) / 1000;
        return rc;
    }
    *stage = PipeDiagCompositorRead;
    if (stream_w != surface->width || stream_h != surface->height || stream_size != surface->span) {
        Result close_rc = capsscCloseRawScreenShotReadStream();
        if (R_FAILED(close_rc)) capssc_close();
        *elapsed_us = armTicksToNs(armGetSystemTick() - start) / 1000;
        return MAKERESULT(Module_Libnx, LibnxError_BadInput);
    }
    u64 bytes_read = 0;
    rc = capsscReadRawScreenShotReadStream(&bytes_read, pipe->capture_memory[slot], surface->span, 0);
    Result close_rc = capsscCloseRawScreenShotReadStream();
    if (R_FAILED(close_rc)) capssc_close();
    if (R_SUCCEEDED(rc) && bytes_read != surface->span) {
        rc = MAKERESULT(Module_Libnx, LibnxError_BadInput);
    }
    if (R_SUCCEEDED(rc) && R_FAILED(close_rc)) rc = close_rc;
    *elapsed_us = armTicksToNs(armGetSystemTick() - start) / 1000;
    return rc;
}

static bool vi_overlay_build_vic(const LvGamePipe *pipe, LvVicOverlay *out) {
    mutexLock(&g_ovl_lock);
    if (!g_ovl.visible || !g_ovl.mapped || !g_ovl.iova || !pipe->cfg_w || !pipe->cfg_h) {
        mutexUnlock(&g_ovl_lock);
        return false;
    }
    u32 dst_w = (g_ovl.width <= 1280u) ? ((g_ovl.width * pipe->cfg_w + 640u) / 1280u) : pipe->cfg_w;
    u32 dst_h = (g_ovl.height <= 720u) ? ((g_ovl.height * pipe->cfg_h + 360u) / 720u) : pipe->cfg_h;
    if (!dst_w) dst_w = 1u;
    if (!dst_h) dst_h = 1u;
    if (dst_w > pipe->cfg_w) dst_w = pipe->cfg_w;
    if (dst_h > pipe->cfg_h) dst_h = pipe->cfg_h;
    *out = (LvVicOverlay){
        .width  = g_ovl.width,
        .height = g_ovl.height,
        .pitch  = g_ovl.pitch,
        .iova   = g_ovl.iova,
        .dst_x  = 0,
        .dst_y  = 0,
        .dst_w  = dst_w,
        .dst_h  = dst_h,
    };
    mutexUnlock(&g_ovl_lock);
    return true;
}

static bool vi_overlay_refresh(LvGamePipe *pipe, bool applet) {
    if (!pipe || !pipe->vic_open) return false;

    static u64 last_game_overlay = 0;
    const u64 now = armGetSystemTick();
    LvViFrame ovl = {0};
    bool has_new = false;
    mutexLock(&g_vi_lock);
    const bool clear = g_vi_ovl.latest.frame.reserved & LV_FRAME_FLAG_OVERLAY_CLEAR;
    const bool due = applet || clear || !last_game_overlay ||
                     armTicksToNs(now - last_game_overlay) >= 50000000ULL;
    if (g_vi_ovl.has_new && due) {
        ovl = g_vi_ovl.latest;
        g_vi_ovl.has_new = false;
        has_new = true;
    }
    mutexUnlock(&g_vi_lock);
    if (!has_new) return false;

    const LvCapFrame *f = &ovl.frame;
    last_game_overlay = applet || clear ? 0 : now;
    if (f->reserved & LV_FRAME_FLAG_OVERLAY_CLEAR) {
        mutexLock(&g_ovl_lock);
        const bool was_vis = g_ovl.visible;
        g_ovl.visible = false;
        g_ovl.last_seq = f->frame_seq;
        mutexUnlock(&g_ovl_lock);
        if (was_vis && g_sd_mounted) {
            mutexLock(&g_diag_lock);
            FILE *df = fopen(LV_DIAG_PATH, "a");
            if (df) {
                fprintf(df, "[%llums] OVL_CLEAR\n",
                        (unsigned long long)(armTicksToNs(armGetSystemTick()) / 1000000ULL));
                fclose(df);
            }
            mutexUnlock(&g_diag_lock);
        }
        return true;
    }
    LvCaptureSurface surf = vi_surface(f);
    if (!vi_allocation_valid(&ovl, &surf)) return false;

    u32 dst_pitch = (f->width * 4u + 255u) & ~255u;
    const u32 block_gobs = 1u << f->block_height_log2;
    const u32 block_rows = 8u << f->block_height_log2;
    const u32 gobs_x = f->pitch >> 6;
    const u32 strip_bytes = f->pitch * block_rows;
    if (strip_bytes > sizeof(g_ovl_strip) || (u64)dst_pitch * f->height > sizeof(g_ovl_rgba)) {
        return false;
    }

    for (u32 i = 0; i < ovl.fence_count; ++i) {
        NvFence fence = {.id = ovl.fences[i].id, .value = ovl.fences[i].value};
        if (R_FAILED(nvFenceWait(&fence, applet ? 50000 : 0))) return false;
    }

    mutexLock(&g_ovl_lock);
    if (g_ovl.process_id != ovl.process_id) {
        lv_game_debug_close(&g_ovl.debug);
        g_ovl.process_id = ovl.process_id;
        g_ovl.last_seq = 0;
        g_ovl.visible = false;
    }
    if (!g_ovl.debug.started) {
        if (R_FAILED(lv_game_debug_open(&g_ovl.debug, ovl.process_id, ovl.program_id))) {
            mutexUnlock(&g_ovl_lock);
            return false;
        }
    }

    const u64 base_addr = ovl.allocation_address + f->offset;
    bool any_visible = false;
    bool read_ok = true;
    for (u32 y0 = 0; y0 < f->height; y0 += block_rows) {
        const u32 strip_idx = y0 / block_rows;
        const u64 src_addr = base_addr + (u64)strip_idx * strip_bytes;
        if (R_FAILED(lv_game_debug_read(&g_ovl.debug, src_addr, strip_bytes, g_ovl_strip))) {
            read_ok = false;
            break;
        }
        u32 rows_this = f->height - y0;
        if (rows_this > block_rows) rows_this = block_rows;
        for (u32 yr = 0; yr < rows_this; ++yr) {
            const u32 gob_y = yr >> 3;
            const u32 yg = yr & 7u;
            u32 *dst_row = (u32 *)(g_ovl_rgba + (size_t)(y0 + yr) * dst_pitch);
            if (f->pixel_format == PIXEL_FORMAT_RGBA_4444) {
                for (u32 x = 0; x < f->width; ++x) {
                    const u32 xb = x * 2u;
                    const u32 gob_idx = (xb >> 6) * block_gobs + gob_y;
                    const u32 gob_off = ((xb & 32u) << 3) | ((yg & 6u) << 5) |
                                        ((xb & 16u) << 1) | ((yg & 1u) << 4) | (xb & 15u);
                    const u16 px = *(const u16 *)(g_ovl_strip + gob_idx * 512u + gob_off);
                    const u32 a = (px >> 12) & 0xFu;
                    if (a) any_visible = true;
                    const u32 r = (px & 0xFu) * 17u;
                    const u32 g = ((px >> 4) & 0xFu) * 17u;
                    const u32 b = ((px >> 8) & 0xFu) * 17u;
                    dst_row[x] = r | (g << 8) | (b << 16) | ((a * 17u) << 24);
                }
            } else {
                for (u32 x = 0; x < f->width; ++x) {
                    const u32 xb = x * 4u;
                    const u32 gob_idx = (xb >> 6) * block_gobs + gob_y;
                    const u32 gob_off = ((xb & 32u) << 3) | ((yg & 6u) << 5) |
                                        ((xb & 16u) << 1) | ((yg & 1u) << 4) | (xb & 15u);
                    u32 px = *(const u32 *)(g_ovl_strip + gob_idx * 512u + gob_off);
                    if (f->pixel_format == PIXEL_FORMAT_BGRA_8888) {
                        px = (px & 0xFF00FF00u) | ((px & 0xFFu) << 16) | ((px >> 16) & 0xFFu);
                    } else if (f->pixel_format == PIXEL_FORMAT_RGBX_8888) {
                        px |= 0xFF000000u;
                    }
                    if (px >> 24) any_visible = true;
                    dst_row[x] = px;
                }
            }
        }
    }
    (void)gobs_x;

    if (!read_ok) {
        mutexUnlock(&g_ovl_lock);
        return false;
    }

    if (any_visible) {
        armDCacheClean(g_ovl_rgba, (size_t)dst_pitch * f->height);
        if (!g_ovl.mapped) {
            Result mrc = nvMapCreate(&g_ovl.map, g_ovl_rgba, sizeof(g_ovl_rgba), 0x10000u, NvKind_Pitch, true);
            if (R_SUCCEEDED(mrc)) {
                nvioctl_command_buffer_map m = {.handle = nvMapGetHandle(&g_ovl.map)};
                mrc = nvioctlChannel_MapCommandBuffer(pipe->vic.channel, &m, 1, false);
                if (R_SUCCEEDED(mrc)) {
                    g_ovl.iova = m.iova;
                    g_ovl.mapped = true;
                } else {
                    nvMapClose(&g_ovl.map);
                    g_ovl.map = (NvMap){0};
                }
            }
        }
        g_ovl.visible = g_ovl.mapped;
        g_ovl.width = f->width;
        g_ovl.height = f->height;
        g_ovl.pitch = dst_pitch;
        static u64 logged_ovl_pid = 0;
        if (g_ovl.visible && logged_ovl_pid != g_ovl.process_id) {
            logged_ovl_pid = g_ovl.process_id;
            mount_sd_once();
            if (g_sd_mounted) {
                mutexLock(&g_diag_lock);
                FILE *df = fopen(LV_DIAG_PATH, "a");
                if (df) {
                    fprintf(df, "[%llums] OVL w=%u h=%u pitch=%u fmt=%u iova=%08X\n",
                            (unsigned long long)(armTicksToNs(armGetSystemTick()) / 1000000ULL),
                            g_ovl.width, g_ovl.height, g_ovl.pitch, f->pixel_format, g_ovl.iova);
                    fclose(df);
                }
                mutexUnlock(&g_diag_lock);
            }
        }
    } else {
        g_ovl.visible = false;
    }
    g_ovl.last_seq = f->frame_seq;
    mutexUnlock(&g_ovl_lock);
    return true;
}

static Result vi_convert_pixels(LvGamePipe *pipe, const LvCaptureSurface *surface, u32 format,
                                int slot, PipeDiagStage *stage) {
    *stage = PipeDiagStaging;
    armDCacheFlush(pipe->capture_memory[slot], surface->span);
    Result rc = 0;
    if (!pipe->capture_iova[slot]) {
        const NvKind kind = surface->pitch_linear ? NvKind_Pitch : NvKind_Generic_16BX2;
        rc = nvMapCreate(&pipe->capture_map[slot], pipe->capture_memory[slot], pipe->capture_bytes, 0x10000u,
                         kind, true);
        if (R_FAILED(rc)) return rc;
        nvioctl_command_buffer_map src = {.handle = nvMapGetHandle(&pipe->capture_map[slot])};
        rc = nvioctlChannel_MapCommandBuffer(pipe->vic.channel, &src, 1, false);
        if (R_SUCCEEDED(rc)) pipe->capture_iova[slot] = src.iova;
    }
    if (R_SUCCEEDED(rc)) {
        if (!pipe->capture_iova[slot] || (pipe->capture_iova[slot] & 255u) ||
            (u64)pipe->capture_iova[slot] + surface->span - 1u > UINT32_MAX) {
            rc = MAKERESULT(Module_LibnxNvidia, LibnxNvidiaError_InvalidAddress);
        } else {
            *stage = PipeDiagVic;
            LvVicOverlay ovl_cfg = {0};
            const bool has_ovl = vi_overlay_build_vic(pipe, &ovl_cfg);
            NvFence done = {0};
            rc = lv_vic_submit_rgba_to_nv12_bl_ovl(&pipe->vic, surface, pipe->capture_iova[slot], pipe->cfg_w, pipe->cfg_h,
                                                  pipe->enc_pitch, pipe->enc_in_iova, pipe->enc_uv_off,
                                                  4u, format, has_ovl ? &ovl_cfg : NULL, &done);
            if (R_SUCCEEDED(rc)) {
                const u64 vic_wait_start = armGetSystemTick();
                while (R_FAILED(nvFenceWait(&done, 50000))) {
                    u32 reached = 0;
                    if (R_SUCCEEDED(nvioctlNvhostCtrl_SyncptRead(nvFenceGetFd(), done.id, &reached)) &&
                        (s32)(reached - done.value) >= 0) {
                        rc = 0;
                        break;
                    }
                    if (armTicksToNs(armGetSystemTick() - vic_wait_start) >= 100000000ULL) {
                        rc = KERNELRESULT(TimedOut);
                        break;
                    }
                    svcSleepThread(100000ULL);
                }
            }
        }
    }
    // dmnt/caps:sc deliver pixels through normal IPC buffers, which must not stay NvMap-pinned.
    if (!pipe->debug.started || surface->pitch_linear || R_FAILED(rc)) game_pipe_unmap_capture_slot(pipe, slot);
    return rc;
}

static void vi_output_size(const LvCapConfig *config, const LvCapFrame *surface, u32 *width, u32 *height) {
    u32 w = surface->width, h = surface->height;
    if (w > config->width) {
        h = h * config->width / w;
        w = config->width;
    }
    if (h > config->height) {
        w = w * config->height / h;
        h = config->height;
    }
    *width = w & ~1u;
    *height = h & ~1u;
}

static u32 vi_luma_hash(LvGamePipe *pipe) {
    const NvMap *map = lv_nvenc_input_nvmap(pipe->enc, NULL, NULL, NULL, NULL);
    u8 *mem = map->cpu_addr;
    u32 hash = 2166136261u;
    // Sample the first luma byte of 16 different GOBs in the tiled NVENC surface.
    for (u32 i = 0; i < 4; ++i) {
        const u32 gob_y = (i + 1) * (pipe->cfg_h / 8) / 5;
        const u32 row = (gob_y / 16) * pipe->enc_pitch * 128 + (gob_y % 16) * 512;
        for (u32 j = 0; j < 4; ++j) {
            const u32 gob_x = (j + 1) * (pipe->cfg_w / 64) / 5;
            u8 *sample = mem + row + gob_x * 8192;
            armDCacheFlush(sample, 1);
            hash = (hash ^ *sample) * 16777619u;
        }
    }
    return hash;
}

static SharedMemory g_salty_shm;
static bool g_salty_mapped = false;
static const u8 *g_salty_base = NULL;
static u64 g_salty_retry_tick = 0;
static s32 g_salty_off = -1;
static u32 g_salty_last_trace = 0;
static u64 g_salty_last_trace_tick = 0;
static u64 g_salty_last_seq = 0;
static u32 g_diag_last_run = 0;
static u32 g_diag_last_stages = 0;
static u32 g_diag_last_fb_in = 0;
static u32 g_diag_last_fb_ok = 0;
static u32 g_diag_last_fb_pub = 0;
static u32 g_diag_last_present = 0;
static u32 g_diag_last_probes_entered = 0;
static u32 g_diag_last_probes_acked = 0;
static u64 g_diag_sample_tick = 0;
static u32 g_diag_last_rej = 0;
static u8  g_diag_last_nxfps = 0xFFu;
static bool g_diag_logged_init = false;

static const char *fb_rej_name(u32 reason) {
    switch (reason) {
        case LV_FB_REJ_NONE:      return "NONE";
        case LV_FB_REJ_BUF_NULL:  return "BUF_NULL";
        case LV_FB_REJ_BUF_MAGIC: return "BUF_MAGIC";
        case LV_FB_REJ_NO_HANDLE: return "NO_HANDLE";
        case LV_FB_REJ_GB_MAGIC:  return "GB_MAGIC";
        case LV_FB_REJ_GB_NVMAP:  return "GB_NVMAP";
        case LV_FB_REJ_GB_PLANES: return "GB_PLANES";
        case LV_FB_REJ_PL_DIM:    return "PL_DIM";
        case LV_FB_REJ_PL_PITCH:  return "PL_PITCH";
        case LV_FB_REJ_PL_BH:     return "PL_BH";
        default:                  return "UNKNOWN";
    }
}

static void diag_log_append(u64 now_t, u32 run_id, u32 stages, u32 tseq, u32 fver,
                            u8 nxfps, u32 present, u32 fb_in, u32 fb_ok, u32 fb_pub,
                            u32 rej, u32 rej_val, u32 probes_entered, u32 probes_acked,
                            const char *tmsg) {
    mount_sd_once();
    if (!g_sd_mounted) return;
    mkdir("sdmc:/config", 0777);
    mkdir(LV_CONFIG_DIR, 0777);
    mutexLock(&g_diag_lock);
    FILE *f = fopen(LV_DIAG_PATH, "a");
    if (f) {
        u64 ms = armTicksToNs(now_t) / 1000000ULL;
        fprintf(f, "[%llums] run=%08X stg=%04X t=%u f=%u nx=%d present=%u fb=%u/%u/%u rej=%s(%08X) probes=%08X/%08X msg=\"%s\"\n",
                (unsigned long long)ms, run_id, stages, tseq, fver,
                (nxfps == 0xFFu) ? -1 : (int)nxfps,
                present, fb_in, fb_ok, fb_pub, fb_rej_name(rej), rej_val, probes_entered, probes_acked,
                (tmsg && tmsg[0]) ? tmsg : "");
        fclose(f);
    }
    mutexUnlock(&g_diag_lock);
}

static void salty_shm_try_map(u64 now_t) {
    if (g_salty_mapped) return;
    if (g_salty_retry_tick && armTicksToNs(now_t - g_salty_retry_tick) < 2000000000ULL) return;
    g_salty_retry_tick = now_t;

    Handle h = 0;
    Result rc = svcConnectToNamedPort(&h, "SaltySD");
    if (R_FAILED(rc) || !h) {
        char msg[48];
        snprintf(msg, sizeof(msg), "SHM err=conn %08X", rc);
        send_trace(msg);
        return;
    }

    void *tls = armGetTls();
    cmifMakeRequest(tls, (CmifRequestFormat){
        .request_id = 7,
        .data_size  = 0,
        .send_pid   = true,
    });
    rc = svcSendSyncRequest(h);
    Handle shm_h = 0;
    if (R_SUCCEEDED(rc)) {
        CmifResponse resp = {0};
        rc = cmifParseResponse(&resp, tls, false, 0);
        if (R_SUCCEEDED(rc) && resp.copy_handles) {
            shm_h = resp.copy_handles[0];
        }
    }
    svcCloseHandle(h);
    if (R_FAILED(rc) || !shm_h) {
        char msg[48];
        snprintf(msg, sizeof(msg), "SHM err=cmd7 %08X", rc);
        send_trace(msg);
        return;
    }

    shmemLoadRemote(&g_salty_shm, shm_h, 0x1000, Perm_Rw);
    rc = shmemMap(&g_salty_shm);
    if (R_SUCCEEDED(rc)) {
        g_salty_base = (const u8 *)shmemGetAddr(&g_salty_shm);
        g_salty_mapped = (g_salty_base != NULL);
    } else {
        char msg[48];
        snprintf(msg, sizeof(msg), "SHM err=map %08X", rc);
        send_trace(msg);
        svcCloseHandle(shm_h);
    }
}

static void salty_shm_poll(u64 now_t, bool allow_usb_trace) {
    salty_shm_try_map(now_t);
    if (!g_salty_mapped || !g_salty_base) return;

    if (g_salty_off >= 0) {
        const LvShmBlock *chk = (const LvShmBlock *)(g_salty_base + g_salty_off);
        if (__atomic_load_n(&chk->magic0, __ATOMIC_ACQUIRE) != LV_SHM_MAGIC0 ||
            __atomic_load_n(&chk->magic1, __ATOMIC_ACQUIRE) != LV_SHM_MAGIC1) {
            g_salty_off = -1;
            g_salty_last_trace = 0;
            g_salty_last_trace_tick = 0;
            g_salty_last_seq = 0;
        }
    }

    if (g_salty_off < 0) {
        for (u32 off = 0; off <= 0x1000u - (u32)sizeof(LvShmBlock); off += 4u) {
            const LvShmBlock *cand = (const LvShmBlock *)(g_salty_base + off);
            if (__atomic_load_n(&cand->magic0, __ATOMIC_ACQUIRE) == LV_SHM_MAGIC0 &&
                __atomic_load_n(&cand->magic1, __ATOMIC_ACQUIRE) == LV_SHM_MAGIC1) {
                g_salty_off = (s32)off;
                g_salty_last_trace = 0;
                g_salty_last_trace_tick = 0;
                g_salty_last_seq = 0;
                break;
            }
        }
    }

    if (g_salty_off < 0) return;
    const LvShmBlock *blk = (const LvShmBlock *)(g_salty_base + g_salty_off);

    u8 nxfps = 0xFFu;
    for (u32 off = 0; off <= 0x1000u - 8u; off += 4u) {
        u32 magic = 0;
        memcpy(&magic, g_salty_base + off, sizeof(magic));
        if (magic == 0x00465053u) { /* little-endian 53 50 46 00 */
            nxfps = g_salty_base[off + 4u];
            break;
        }
    }

    u32 tseq = __atomic_load_n(&blk->trace_seq, __ATOMIC_ACQUIRE);
    u32 fver = __atomic_load_n(&blk->frame_ver, __ATOMIC_ACQUIRE);
    u32 run_id = __atomic_load_n(&blk->run_id, __ATOMIC_ACQUIRE);
    if (run_id != g_pipe_run) {
        g_pipe_run = run_id;
        memset(g_pipe_last_tick, 0, sizeof(g_pipe_last_tick));
        g_salty_last_seq = 0;
        mutexLock(&g_state_lock);
        g_last_game_frame = (LvCapFrame){0};
        g_last_game_tick = 0;
        mutexUnlock(&g_state_lock);
    }
    u32 stages = __atomic_load_n(&blk->stages, __ATOMIC_ACQUIRE);
    u32 fb_in = __atomic_load_n(&blk->fb_entered, __ATOMIC_ACQUIRE);
    u32 fb_ok = __atomic_load_n(&blk->fb_passed, __ATOMIC_ACQUIRE);
    u32 fb_pub = __atomic_load_n(&blk->fb_published, __ATOMIC_ACQUIRE);
    u32 present = __atomic_load_n(&blk->present_total, __ATOMIC_RELAXED);
    u32 probes_acked = __atomic_load_n(&blk->probes_acked, __ATOMIC_ACQUIRE);
    u32 probes_entered = __atomic_load_n(&blk->probes_entered, __ATOMIC_ACQUIRE);
    u32 rej = __atomic_load_n(&blk->fb_reject_reason, __ATOMIC_ACQUIRE);
    u32 rej_val = __atomic_load_n(&blk->fb_reject_val, __ATOMIC_ACQUIRE);

    char tmsg[72];
    memcpy(tmsg, blk->trace, sizeof(tmsg));
    tmsg[sizeof(tmsg) - 1u] = '\0';

    bool first_fb_in = (fb_in > 0 && g_diag_last_fb_in == 0);
    bool first_fb_ok = (fb_ok > 0 && g_diag_last_fb_ok == 0);
    bool first_fb_pub = (fb_pub > 0 && g_diag_last_fb_pub == 0);
    bool nx_edge = (nxfps != g_diag_last_nxfps) &&
                   (g_diag_last_nxfps == 0xFFu || nxfps == 0xFFu ||
                    (nxfps == 0) != (g_diag_last_nxfps == 0) ||
                    (nxfps >= 50u && g_diag_last_nxfps < 50u));
    bool diag_changed = (!g_diag_logged_init ||
                         run_id != g_diag_last_run ||
                         stages != g_diag_last_stages ||
                         first_fb_in || first_fb_ok || first_fb_pub ||
                         rej != g_diag_last_rej ||
                         probes_entered != g_diag_last_probes_entered ||
                         probes_acked != g_diag_last_probes_acked ||
                         tseq != g_salty_last_trace ||
                         nx_edge);
    bool sample_due = armTicksToNs(now_t - g_diag_sample_tick) >= 5000000000ULL &&
                      (present != g_diag_last_present || fb_in != g_diag_last_fb_in);
    if (diag_changed || sample_due) {
        diag_log_append(now_t, run_id, stages, tseq, fver, nxfps, present,
                        fb_in, fb_ok, fb_pub, rej, rej_val, probes_entered, probes_acked, tmsg);
        g_diag_logged_init = true;
        g_diag_last_run = run_id;
        g_diag_last_stages = stages;
        g_diag_last_fb_in = fb_in;
        g_diag_last_fb_ok = fb_ok;
        g_diag_last_fb_pub = fb_pub;
        g_diag_last_present = present;
        g_diag_last_probes_entered = probes_entered;
        g_diag_last_probes_acked = probes_acked;
        g_diag_sample_tick = now_t;
        g_diag_last_rej = rej;
        g_diag_last_nxfps = nxfps;
    }

    u64 gt = __atomic_load_n(&g_last_game_tick, __ATOMIC_RELAXED);
    bool re_emit = (tseq != 0 &&
                    armTicksToNs(now_t - g_salty_last_trace_tick) >= 1500000000ULL &&
                    (gt == 0 || armTicksToNs(now_t - gt) >= 500000000ULL));
    if (allow_usb_trace && (diag_changed || sample_due || re_emit) && tmsg[0]) {
        char out[240];
        snprintf(out, sizeof(out),
                 "%s [t=%u f=%u nx=%d present=%u fb=%u/%u/%u rej=%s:%08X probes=%08X/%08X]",
                 tmsg, tseq, fver, nxfps == 0xFFu ? -1 : (int)nxfps, present, fb_in, fb_ok, fb_pub,
                 fb_rej_name(rej), rej_val, probes_entered, probes_acked);
        if (send_trace(out)) {
            g_salty_last_trace = tseq;
            g_salty_last_trace_tick = now_t;
        }
    } else if (!allow_usb_trace && tseq != g_salty_last_trace) {
        g_salty_last_trace = tseq;
    }

    u32 v1 = __atomic_load_n(&blk->frame_ver, __ATOMIC_ACQUIRE);
    if ((v1 & 1u) == 0u && v1 != 0u) {
        LvCapFrame tmp;
        memcpy(&tmp, &blk->frame, sizeof(tmp));
        __atomic_thread_fence(__ATOMIC_ACQUIRE);
        u32 v2 = __atomic_load_n(&blk->frame_ver, __ATOMIC_ACQUIRE);
        if (v1 == v2 && tmp.magic == LV_CAP_MAGIC && tmp.frame_seq != g_salty_last_seq) {
            g_salty_last_seq = tmp.frame_seq;
            mutexLock(&g_state_lock);
            g_last_game_frame = tmp;
            g_last_game_tick = now_t;
            mutexUnlock(&g_state_lock);
        }
    }
}

static LvGamePipe g_vi_gpipe = {0};
static Mutex g_vi_enc_lock;
static CondVar g_vi_enc_cv;
static bool g_vi_enc_inited = false;
static bool g_vi_enc_slot_busy[2] = {false, false};
static bool g_vi_enc_active = false;
static int g_vi_enc_queue[2] = {-1, -1};
static int g_vi_enc_qhead = 0;
static int g_vi_enc_qtail = 0;
static int g_vi_enc_qcount = 0;
static LvCaptureSurface g_vi_enc_surf[2];
static LvCapFrame g_vi_enc_frame[2];

static void vi_encode_init(void) {
    if (g_vi_enc_inited) return;
    mutexInit(&g_vi_enc_lock);
    condvarInit(&g_vi_enc_cv);
    g_vi_enc_inited = true;
}

static void vi_encode_drain(void) {
    if (!g_vi_enc_inited) return;
    mutexLock(&g_vi_enc_lock);
    while (g_vi_enc_slot_busy[0] || g_vi_enc_slot_busy[1] || g_vi_enc_qcount > 0 || g_vi_enc_active) {
        condvarWait(&g_vi_enc_cv, &g_vi_enc_lock);
    }
    mutexUnlock(&g_vi_enc_lock);
}

static int vi_encode_acquire_slot(void) {
    mutexLock(&g_vi_enc_lock);
    while (g_running && g_vi_enc_slot_busy[0] && g_vi_enc_slot_busy[1]) {
        condvarWaitTimeout(&g_vi_enc_cv, &g_vi_enc_lock, 20000000ULL);
    }
    int slot = !g_vi_enc_slot_busy[0] ? 0 : (!g_vi_enc_slot_busy[1] ? 1 : -1);
    mutexUnlock(&g_vi_enc_lock);
    return slot;
}

static void vi_encode_submit(int slot, const LvCaptureSurface *surf, const LvCapFrame *frame) {
    mutexLock(&g_vi_enc_lock);
    g_vi_enc_slot_busy[slot] = true;
    g_vi_enc_surf[slot] = *surf;
    g_vi_enc_frame[slot] = *frame;
    if (g_vi_enc_qcount < 2) {
        g_vi_enc_queue[g_vi_enc_qtail] = slot;
        g_vi_enc_qtail = (g_vi_enc_qtail + 1) & 1;
        g_vi_enc_qcount++;
    }
    condvarWakeAll(&g_vi_enc_cv);
    mutexUnlock(&g_vi_enc_lock);
}

static void vi_encode_thread_fn(void *arg) {
    (void)arg;
    u64 last_err_trace = 0;
    while (g_running) {
        mutexLock(&g_vi_enc_lock);
        while (g_running && g_vi_enc_qcount == 0) {
            condvarWaitTimeout(&g_vi_enc_cv, &g_vi_enc_lock, 50000000ULL);
        }
        if (!g_running) {
            mutexUnlock(&g_vi_enc_lock);
            break;
        }
        int slot = g_vi_enc_queue[g_vi_enc_qhead];
        g_vi_enc_qhead = (g_vi_enc_qhead + 1) & 1;
        g_vi_enc_qcount--;
        g_vi_enc_active = true;
        LvCaptureSurface surface = g_vi_enc_surf[slot];
        LvCapFrame frame = g_vi_enc_frame[slot];
        mutexUnlock(&g_vi_enc_lock);

        PipeDiagStage stage = PipeDiagStaging;
        u64 started = armGetSystemTick();
        Result grc = vi_convert_pixels(&g_vi_gpipe, &surface, frame.pixel_format, slot, &stage);
        pipe_diag(stage, grc, armTicksToNs(armGetSystemTick() - started) / 1000,
                  frame.width, frame.height);

        // Free source RGBA slot right after VIC finishes so next frame copy overlaps NVENC.
        mutexLock(&g_vi_enc_lock);
        g_vi_enc_slot_busy[slot] = false;
        condvarWakeAll(&g_vi_enc_cv);
        mutexUnlock(&g_vi_enc_lock);

        if (R_SUCCEEDED(grc)) {
            if (!g_pipe_last_tick[PipeDiagPixels]) {
                pipe_diag(PipeDiagPixels, 0, 0, vi_luma_hash(&g_vi_gpipe), (u32)frame.frame_seq);
            }
            u64 pts = frame.pts_us ? frame.pts_us : (armTicksToNs(armGetSystemTick()) / 1000ULL);
            u32 avcc_len = 0, enc_us = 0;
            bool queued = false;
            grc = ring_encode_avcc_zerocopy(g_vi_gpipe.enc, pts, &avcc_len, &enc_us, &queued);
            pipe_diag(PipeDiagNvenc, grc, enc_us, avcc_len, g_vi_gpipe.cfg_bitrate);
            if (R_SUCCEEDED(grc) && avcc_len > 0) {
                pipe_diag(PipeDiagQueue, queued ? 0 : MAKERESULT(Module_Libnx, LibnxError_OutOfMemory),
                          0, avcc_len, (u32)frame.frame_seq);
                if (queued) {
                    record_sent_stats((frame.reserved & LV_FRAME_FLAG_APPLET) ? LV_CAP_SRC_MENU : LV_CAP_SRC_GAME,
                                      enc_us);
                }
            } else if (R_FAILED(grc) && armTicksToNs(armGetSystemTick() - last_err_trace) > 2000000000ULL) {
                char msg[96];
                snprintf(msg, sizeof(msg), "NVENC err=%08X", grc);
                ring_push(4, 0, (const u8 *)msg, (u32)strlen(msg));
                last_err_trace = armGetSystemTick();
            }
        }

        mutexLock(&g_vi_enc_lock);
        g_vi_enc_active = false;
        condvarWakeAll(&g_vi_enc_cv);
        mutexUnlock(&g_vi_enc_lock);
    }
}

static void ipc_record(const char *stage, Result rc);

static void video_thread_fn(void *arg) {
    (void)arg;
    ipc_record("video_start", 0);
    vi_encode_init();
    Thread enc_thread = {0};
    bool enc_started = false;
    if (R_SUCCEEDED(threadCreate(&enc_thread, vi_encode_thread_fn, NULL, NULL, 0x4000, 0x30, 3))) {
        if (R_SUCCEEDED(threadStart(&enc_thread))) enc_started = true;
        else threadClose(&enc_thread);
    }

    static union {
        alignas(0x1000) u8 jpeg[CAPSSC_JPEG_BUFFER_SIZE];
        u8 avcc[LV_MAX_PKT_DATA];
    } scratch;

    u64 last_enc_seq = 0;
    u64 last_enc_pts = 0;
    u64 last_err_trace = 0;
    u64 next_init_tick = 0;
    u64 next_salty_tick = 0;
    u64 vi_process = 0;
    bool vi_compositor = false;
    bool vi_resolve = false;
    bool vi_resolve_disabled = false;
    u32 vi_resolve_fails = 0;
    u64 vi_pipe_start = 0;
    u64 vi_last_copy = 0;
    bool has_last_slot = false;
    int last_slot = 0;
    LvCaptureSurface last_surface = {0};
    LvCapFrame last_frame = {0};
    u32 cap_fail_streak = 0;
    bool logged_usb = false;
    bool logged_dbg = false;
    bool logged_pipe = false;

    while (g_running) {
        UsbState ust = UsbState_Detached;
        bool usb_ok = R_SUCCEEDED(usbDsGetState(&ust)) && ust == UsbState_Configured;
        if (!stream_enabled() || !usb_ok) {
            vi_encode_drain();
            game_pipe_close(&g_vi_gpipe);
            capssc_close();
            mutexLock(&g_state_lock);
            g_source = LV_CAP_SRC_OFF;
            g_fps_x10 = 0;
            mutexUnlock(&g_state_lock);
            g_need_headers = true;
            g_vid_fps_frames = 0; g_vid_fps_tick = 0;
            next_init_tick = 0;
            vi_process = 0;
            vi_compositor = false;
            vi_resolve = false;
            vi_resolve_disabled = false;
            vi_resolve_fails = 0;
            vi_last_copy = 0;
            has_last_slot = false;
            svcSleepThread(20000000ULL);
            continue;
        }
        if (!logged_usb) {
            ipc_record("usb_configured", 0);
            logged_usb = true;
        }

        u64 poll_now = armGetSystemTick();
        if (vi_process == 0 || poll_now >= next_salty_tick) {
            salty_shm_poll(poll_now, true);
            next_salty_tick = poll_now + armNsToTicks(1000000000ULL);
        }

        LvCapConfig cfg;
        LvCapFrame frame;
        u64 game_tick;
        mutexLock(&g_state_lock);
        cfg = g_cfg;
        frame = g_last_game_frame;
        game_tick = g_last_game_tick;
        mutexUnlock(&g_state_lock);

        LvViFrame vi;
        mutexLock(&g_vi_lock);
        vi = g_vi.latest;
        const u64 vi_tick = g_vi.tick;
        mutexUnlock(&g_vi_lock);
        u64 now_t = armGetSystemTick();
        Result grc = 0;
        const bool shared_ui = (vi.frame.reserved & LV_FRAME_FLAG_SHARED_UI) != 0;
        const bool resolve = !vi_resolve_disabled && ((vi.frame.reserved & LV_FRAME_GPU_RESOLVE) != 0);
        const bool compositor = ((vi.frame.reserved & LV_FRAME_COMPOSITOR_RGBA) != 0) ||
                                (vi_resolve_disabled && ((vi.frame.reserved & LV_FRAME_GPU_RESOLVE) != 0));
        if (vi_resolve_disabled && (vi.frame.reserved & LV_FRAME_GPU_RESOLVE)) {
            vi.frame.width = LV_COMPOSITOR_WIDTH;
            vi.frame.height = LV_COMPOSITOR_HEIGHT;
            vi.frame.pitch = LV_COMPOSITOR_WIDTH * 4u;
            vi.frame.offset = 0;
            vi.frame.block_height_log2 = 0;
            vi.frame.pixel_format = PIXEL_FORMAT_RGBA_8888;
            vi.frame.reserved = LV_FRAME_COMPOSITOR_RGBA;
        }
        const u64 vi_timeout_ns = shared_ui ? 10000000000ULL :
            ((vi.frame.reserved & LV_FRAME_FLAG_APPLET) ? 3000000000ULL : 5000000000ULL);
        if (vi_tick && armTicksToNs(now_t - vi_tick) < vi_timeout_ns) {
            if (vi_process != vi.process_id || vi_compositor != compositor || vi_resolve != resolve) {
                vi_encode_drain();
                game_pipe_close(&g_vi_gpipe);
                next_init_tick = 0;
                vi_pipe_start = now_t;
                vi_last_copy = 0;
                has_last_slot = false;
                if (vi_process != vi.process_id) {
                    vi_resolve_disabled = false;
                    vi_resolve_fails = 0;
                }
                vi_process = vi.process_id;
                vi_compositor = compositor;
                vi_resolve = resolve;
                g_need_headers = true;
                memset(g_pipe_last_tick, 0, sizeof(g_pipe_last_tick));
                mutexLock(&g_vi_lock);
                if (g_vi.latest.process_id == vi_process) g_vi.has_new = true;
                mutexUnlock(&g_vi_lock);
            }
            if (!vi_pipe_start) vi_pipe_start = now_t;
            g_pipe_run = (u32)(vi.process_id ^ (vi.program_id >> 32) ^ vi.program_id);
            if (now_t < next_init_tick) goto capture_jpeg;

            LvCaptureSurface surface = vi_surface(&vi.frame);
            if (!compositor && !resolve && !vi_allocation_valid(&vi, &surface)) {
                pipe_diag(PipeDiagRegistry, MAKERESULT(Module_Libnx, LibnxError_NotFound), 0,
                          vi.frame.nvmap_id, vi.allocation_size);
                goto capture_jpeg;
            }
            if (shared_ui || compositor || resolve) g_vi_gpipe.vi_direct_state = -1;
            if (g_vi_gpipe.vi_direct_state == 0) {
                LvNvencInitReport nv_rep = {.stage = "open_nv", .system_free = UINT64_MAX, .process_free = UINT64_MAX};
                if (game_pipe_open_nv(&g_vi_gpipe, &nv_rep, &grc)) {
                    u32 probe_iova = 0, probe_size = 0;
                    Result imp_rc = 0, map_rc = 0;
                    if (game_pipe_lookup_src(&g_vi_gpipe, vi.frame.nvmap_id, &probe_iova, &probe_size, &imp_rc, &map_rc) &&
                        vi.frame.offset < probe_size && surface.span <= probe_size - vi.frame.offset) {
                        g_vi_gpipe.vi_direct_state = 1;
                        lv_game_debug_close(&g_vi_gpipe.debug);
                        pipe_diag(PipeDiagImport, 0, 0, vi.frame.nvmap_id, probe_iova);
                    } else {
                        g_vi_gpipe.vi_direct_state = -1;
                        pipe_diag(PipeDiagImport, imp_rc ? imp_rc : map_rc, 0, vi.frame.nvmap_id, probe_size);
                    }
                } else {
                    g_vi_gpipe.vi_direct_state = -1;
                    pipe_init_record(&nv_rep, grc);
                }
            }
            const bool direct_mode = (g_vi_gpipe.vi_direct_state == 1);
            if (!direct_mode && !compositor && !resolve &&
                !g_vi_gpipe.debug.started && !serviceIsActive(&g_vi_gpipe.dmnt)) {
                grc = lv_game_debug_open(&g_vi_gpipe.debug, vi.process_id, vi.program_id);
                if (R_FAILED(grc) && !shared_ui && sm_has_service("dmnt:cht")) {
                    Result dmnt_rc = vi_debug_owner(&g_vi_gpipe, &vi);
                    if (R_SUCCEEDED(dmnt_rc)) grc = dmnt_rc;
                }
                if (!logged_dbg) {
                    ipc_record("vi_dbg_open", grc);
                    logged_dbg = true;
                }
                if (R_FAILED(grc)) {
                    pipe_diag(PipeDiagDmnt, grc, 0, 0, 0);
                    next_init_tick = now_t + armNsToTicks(1000000000ULL);
                    goto capture_jpeg;
                }
                capssc_close();
            }

            u32 width, height;
            vi_output_size(&cfg, &vi.frame, &width, &height);
            const u32 align_mask = (compositor || resolve) ? 0xFFFFu : 0xFFFu;
            const u32 capture_bytes = direct_mode ? 0u : ((surface.span + align_mask) & ~align_mask);
            LvNvencInitReport init_report;
            bool init_ok = game_pipe_ensure(&g_vi_gpipe, width, height, cfg.bitrate_mbps, capture_bytes,
                                            &init_report, &grc);
            if (!logged_pipe) {
                ipc_record("vi_pipe_ready", init_ok ? 0 : grc);
                logged_pipe = true;
            }
            pipe_init_record(&init_report, grc);
            pipe_diag(PipeDiagInit, grc, 0, g_vi_gpipe.cfg_w, g_vi_gpipe.cfg_h);
            if (!init_ok) {
                vi_encode_drain();
                game_pipe_close(&g_vi_gpipe);
                has_last_slot = false;
                next_init_tick = now_t + armNsToTicks(2000000000ULL);
                goto capture_jpeg;
            }

            const bool applet = (vi.frame.reserved & LV_FRAME_FLAG_APPLET) != 0;
            const bool ovl_updated = vi_overlay_refresh(&g_vi_gpipe, applet);
            bool ovl_pending = false;
            if (direct_mode) {
                if (vi_frame_receive(&vi, &ovl_pending, applet)) {
                    frame = vi.frame;
                    u32 offer_w, offer_h;
                    vi_output_size(&cfg, &frame, &offer_w, &offer_h);
                    if (vi_process != vi.process_id || offer_w > g_vi_gpipe.cfg_w || offer_h > g_vi_gpipe.cfg_h) continue;
                    capssc_close();
                    u32 src_iova = 0, src_size = 0;
                    Result imp_rc = 0, map_rc = 0;
                    if (!game_pipe_lookup_src(&g_vi_gpipe, frame.nvmap_id, &src_iova, &src_size, &imp_rc, &map_rc)) {
                        g_vi_gpipe.vi_direct_state = -1;
                        game_pipe_clear_cache(&g_vi_gpipe);
                        pipe_diag(PipeDiagImport, imp_rc ? imp_rc : map_rc, 0, frame.nvmap_id, 0);
                        continue;
                    }
                    u64 fence_us = 0;
                    grc = vi_wait_producer_fences(&vi, &fence_us);
                    if (R_FAILED(grc)) {
                        pipe_diag(PipeDiagFence, grc, fence_us, vi.fence_count, vi.fences[0].id);
                        continue;
                    }
                    surface = vi_surface(&frame);
                    surface.offset = frame.offset;
                    if (frame.offset >= src_size || surface.span > src_size - frame.offset) {
                        g_vi_gpipe.vi_direct_state = -1;
                        game_pipe_clear_cache(&g_vi_gpipe);
                        continue;
                    }
                    LvVicOverlay ovl_cfg = {0};
                    const bool has_ovl = vi_overlay_build_vic(&g_vi_gpipe, &ovl_cfg);
                    u64 vic_start = armGetSystemTick();
                    grc = lv_vic_convert_rgba_to_nv12_bl_ovl(&g_vi_gpipe.vic, &surface, src_iova,
                                                             g_vi_gpipe.cfg_w, g_vi_gpipe.cfg_h, g_vi_gpipe.enc_pitch,
                                                             g_vi_gpipe.enc_in_iova, g_vi_gpipe.enc_uv_off, 4u,
                                                             frame.pixel_format, has_ovl ? &ovl_cfg : NULL);
                    pipe_diag(PipeDiagVic, grc, armTicksToNs(armGetSystemTick() - vic_start) / 1000ULL,
                              frame.width, frame.height);
                    if (R_FAILED(grc)) {
                        g_vi_gpipe.vi_direct_state = -1;
                        game_pipe_clear_cache(&g_vi_gpipe);
                        continue;
                    }
                    vi_last_copy = armGetSystemTick();
                    if (!g_pipe_last_tick[PipeDiagPixels]) {
                        pipe_diag(PipeDiagPixels, 0, 0, vi_luma_hash(&g_vi_gpipe), (u32)frame.frame_seq);
                    }
                    goto encode_h264;
                }
                if (ovl_pending) continue;
                if (vi_last_copy && armTicksToNs(armGetSystemTick() - vi_last_copy) < vi_timeout_ns) continue;
                goto capture_jpeg;
            }

            int slot = enc_started ? vi_encode_acquire_slot() : 0;
            if (slot >= 0 && vi_frame_receive(&vi, &ovl_pending, applet)) {
                frame = vi.frame;
                if (vi_resolve_disabled && (frame.reserved & LV_FRAME_GPU_RESOLVE)) {
                    frame.width = LV_COMPOSITOR_WIDTH;
                    frame.height = LV_COMPOSITOR_HEIGHT;
                    frame.pitch = LV_COMPOSITOR_WIDTH * 4u;
                    frame.offset = 0;
                    frame.block_height_log2 = 0;
                    frame.pixel_format = PIXEL_FORMAT_RGBA_8888;
                    frame.reserved = LV_FRAME_COMPOSITOR_RGBA;
                }
                u32 offer_w, offer_h;
                vi_output_size(&cfg, &frame, &offer_w, &offer_h);
                surface = vi_surface(&frame);
                const bool frame_res = !vi_resolve_disabled && ((frame.reserved & LV_FRAME_GPU_RESOLVE) != 0);
                const bool frame_comp = (frame.reserved & LV_FRAME_COMPOSITOR_RGBA) != 0;
                const bool ready = vi_process == vi.process_id && vi_compositor == frame_comp &&
                                   vi_resolve == frame_res &&
                                   offer_w <= g_vi_gpipe.cfg_w && offer_h <= g_vi_gpipe.cfg_h &&
                                   surface.span <= g_vi_gpipe.capture_bytes;
                PipeDiagStage stage = PipeDiagRegistry;
                u64 fence_us = 0, elapsed_us = 0;
                if (frame_res) {
                    const u64 started = armGetSystemTick();
                    LvResolveStage rstage = LvResolveImport;
                    if (ready) game_pipe_unmap_capture_slot(&g_vi_gpipe, slot);
                    grc = ready ? lv_resolve_c32(&vi, &surface, g_vi_gpipe.capture_memory[slot],
                                                 g_vi_gpipe.capture_bytes, &rstage)
                                : MAKERESULT(Module_Libnx, LibnxError_BadInput);
                    elapsed_us = armTicksToNs(armGetSystemTick() - started) / 1000ULL;
                    vi_frame_release(grc);
                    if (ready) pipe_diag(PipeDiagResolve, grc, elapsed_us, (u32)rstage, frame.nvmap_id);
                    if (R_SUCCEEDED(grc)) {
                        vi_resolve_fails = 0;
                    } else if (ready && ++vi_resolve_fails >= 3) {
                        vi_resolve_disabled = true;
                        vi_encode_drain();
                        game_pipe_close(&g_vi_gpipe);
                        has_last_slot = false;
                        continue;
                    }
                } else if (frame_comp) {
                    grc = ready ? vi_take_compositor_pixels(&g_vi_gpipe, &surface, slot, &stage, &elapsed_us)
                                : MAKERESULT(Module_Libnx, LibnxError_BadInput);
                    frame.pts_us = armTicksToNs(armGetSystemTick()) / 1000ULL;
                    vi_frame_release(grc);
                    if (ready) pipe_diag(stage, grc, elapsed_us, frame.width, surface.span);
                } else {
                    grc = ready ? vi_take_pixels(&g_vi_gpipe, &vi, &surface, slot, &stage, &fence_us, &elapsed_us)
                                : MAKERESULT(Module_Libnx, LibnxError_BadInput);
                    vi_frame_release(grc);
                    if (stage == PipeDiagFence || stage == PipeDiagCopy) {
                        pipe_diag(PipeDiagFence, stage == PipeDiagFence ? grc : 0, fence_us,
                                  vi.fence_count, vi.fences[0].id);
                    }
                    if (ready && stage != PipeDiagFence) pipe_diag(stage, grc, elapsed_us, frame.nvmap_id, surface.span);
                }
                if (R_FAILED(grc) && ready && stage == PipeDiagCopy && has_last_slot && last_slot == slot) {
                    has_last_slot = false;
                }
                if (R_SUCCEEDED(grc)) {
                    if (shared_ui && !vi_last_copy) ipc_record("shared_ui_copy", 0);
                    vi_last_copy = armGetSystemTick();
                    last_slot = slot;
                    last_surface = surface;
                    last_frame = frame;
                    has_last_slot = true;
                    if (enc_started) {
                        vi_encode_submit(slot, &surface, &frame);
                        continue;
                    } else {
                        const u64 started = armGetSystemTick();
                        grc = vi_convert_pixels(&g_vi_gpipe, &surface, frame.pixel_format, 0, &stage);
                        pipe_diag(stage, grc, armTicksToNs(armGetSystemTick() - started) / 1000,
                                  frame.width, frame.height);
                        if (R_SUCCEEDED(grc)) {
                            if (!g_pipe_last_tick[PipeDiagPixels]) {
                                pipe_diag(PipeDiagPixels, 0, 0, vi_luma_hash(&g_vi_gpipe), (u32)frame.frame_seq);
                            }
                            goto encode_h264;
                        }
                    }
                }
            } else if ((ovl_updated || ovl_pending) && has_last_slot) {
                /* Re-composite the cached primary frame when an overlay updates on a static HOME Menu. */
                if (ovl_pending) vi_overlay_refresh(&g_vi_gpipe, applet);
                vi_encode_drain();
                vi_last_copy = armGetSystemTick();
                last_frame.pts_us = armTicksToNs(vi_last_copy) / 1000ULL;
                if (enc_started) {
                    vi_encode_submit(last_slot, &last_surface, &last_frame);
                    continue;
                }
            }
            const u64 active_ref = vi_last_copy ? vi_last_copy : vi_pipe_start;
            const u64 stall_grace_ns = (vi_timeout_ns > 2500000000ULL) ? vi_timeout_ns : 2500000000ULL;
            if (active_ref && armTicksToNs(armGetSystemTick() - active_ref) < stall_grace_ns) continue;
            goto capture_jpeg;
        }
        vi_process = 0;
        vi_compositor = false;
        vi_resolve = false;
        vi_resolve_disabled = false;
        vi_resolve_fails = 0;
        vi_pipe_start = 0;
        has_last_slot = false;

        bool game_active = (frame.magic == LV_CAP_MAGIC && game_tick != 0 &&
                            armTicksToNs(now_t - game_tick) < 500000000ULL);

        if (game_active && now_t >= next_init_tick) {
            if (frame.frame_seq == last_enc_seq && frame.pts_us == last_enc_pts && next_init_tick == 0) {
                svcSleepThread(1000000ULL);
                continue;
            }
            last_enc_seq = frame.frame_seq;
            last_enc_pts = frame.pts_us;

            if (frame.width == 0 || frame.width > 1920u || frame.height == 0 || frame.height > 1080u ||
                frame.pitch < frame.width * 4u || frame.block_height_log2 > 5u) {
                continue;
            }

            if (!g_vi_gpipe.enc) capssc_close();
            LvNvencInitReport init_report;
            bool init_ok = game_pipe_ensure(&g_vi_gpipe, cfg.width, cfg.height, cfg.bitrate_mbps, 0, &init_report, &grc);
            pipe_init_record(&init_report, grc);
            pipe_diag(PipeDiagInit, grc, 0, g_vi_gpipe.cfg_w, g_vi_gpipe.cfg_h);
            if (!init_ok) {
                if (armTicksToNs(now_t - last_err_trace) > 2000000000ULL) {
                    char msg[96];
                    snprintf(msg, sizeof(msg), "GPIPE init err=%08X", grc);
                    ring_push(4, 0, (const u8 *)msg, (u32)strlen(msg));
                    last_err_trace = now_t;
                }
                vi_encode_drain();
                game_pipe_close(&g_vi_gpipe);
                next_init_tick = now_t + armNsToTicks(2000000000ULL);
                goto capture_jpeg;
            }
            next_init_tick = 0;

            u32 src_iova = 0, src_size = 0;
            Result import_rc, map_rc;
            bool mapped = game_pipe_lookup_src(&g_vi_gpipe, frame.nvmap_id, &src_iova, &src_size, &import_rc, &map_rc);
            pipe_diag(PipeDiagImport, import_rc, 0, frame.nvmap_id, 0);
            if (R_SUCCEEDED(import_rc)) {
                pipe_diag(PipeDiagMap, map_rc, 0, frame.nvmap_id, src_iova);
            }
            if (!mapped) goto capture_jpeg;

            /* A fence covers writes already submitted. Reuse starts when the
               graphics producer takes the slot back, so a separate lease is required. */
            if (!(frame.reserved & LV_FRAME_READ_LEASE)) {
                pipe_diag(PipeDiagLease, MAKERESULT(Module_Libnx, LibnxError_BadInput), 0,
                          frame.syncpt_id, frame.syncpt_val);
                goto capture_jpeg;
            }
            capssc_close();
            if (frame.syncpt_id != 0 || frame.syncpt_val != 0) {
                NvFence gf = { .id = frame.syncpt_id, .value = frame.syncpt_val };
                u64 stage_start = armGetSystemTick();
                grc = nvFenceWait(&gf, 50000);
                pipe_diag(PipeDiagFence, grc, armTicksToNs(armGetSystemTick() - stage_start) / 1000ULL,
                          gf.id, gf.value);
                if (R_FAILED(grc)) goto capture_jpeg;
            }

            u32 tile_rows = 8u << frame.block_height_log2;
            u32 aligned_rows = (frame.height + tile_rows - 1u) & ~(tile_rows - 1u);
            if (frame.offset >= src_size || aligned_rows > (src_size - frame.offset) / frame.pitch) goto capture_jpeg;
            LvCaptureSurface src_surf = {
                .width             = frame.width,
                .height            = frame.height,
                .pitch             = frame.pitch,
                .offset            = frame.offset,
                .span              = frame.pitch * aligned_rows,
                .block_height_log2 = frame.block_height_log2,
                .id                = frame.nvmap_id,
            };

            u64 vic_start = armGetSystemTick();
            grc = lv_vic_convert_rgba_to_nv12_bl(&g_vi_gpipe.vic, &src_surf, src_iova,
                                                 g_vi_gpipe.cfg_w, g_vi_gpipe.cfg_h, g_vi_gpipe.enc_pitch,
                                                 g_vi_gpipe.enc_in_iova, g_vi_gpipe.enc_uv_off, 4u,
                                                 frame.pixel_format);
            pipe_diag(PipeDiagVic, grc, armTicksToNs(armGetSystemTick() - vic_start) / 1000ULL,
                      frame.width, frame.height);
            if (R_FAILED(grc)) {
                game_pipe_clear_cache(&g_vi_gpipe);
                continue;
            }

encode_h264:
            ;
            u64 pts = frame.pts_us ? frame.pts_us : (armTicksToNs(now_t) / 1000ULL);
            u32 avcc_len = 0, enc_us = 0;
            bool queued = false;
            grc = ring_encode_avcc_zerocopy(g_vi_gpipe.enc, pts, &avcc_len, &enc_us, &queued);
            pipe_diag(PipeDiagNvenc, grc, enc_us, avcc_len, g_vi_gpipe.cfg_bitrate);
            if (R_FAILED(grc)) {
                if (armTicksToNs(now_t - last_err_trace) > 2000000000ULL) {
                    char msg[96];
                    snprintf(msg, sizeof(msg), "NVENC err=%08X", grc);
                    ring_push(4, 0, (const u8 *)msg, (u32)strlen(msg));
                    last_err_trace = now_t;
                }
                continue;
            }
            if (avcc_len > 0) {
                pipe_diag(PipeDiagQueue, queued ? 0 : MAKERESULT(Module_Libnx, LibnxError_OutOfMemory),
                          0, avcc_len, (u32)frame.frame_seq);
                if (queued) {
                    record_sent_stats((frame.reserved & LV_FRAME_FLAG_APPLET) ? LV_CAP_SRC_MENU : LV_CAP_SRC_GAME,
                                      enc_us);
                }
            }
            continue;
        }

        if (g_vi_gpipe.nv_inited || g_vi_gpipe.vic_open || g_vi_gpipe.enc) {
            vi_encode_drain();
            game_pipe_close(&g_vi_gpipe);
            g_need_headers = true;
            g_sps_len = 0;
            g_pps_len = 0;
        }

capture_jpeg:
        ;
        Result cap_rc = 0;
        if (try_capture_menu_jpeg(scratch.jpeg, sizeof(scratch.jpeg), &cap_rc)) {
            cap_fail_streak = 0;
        } else {
            cap_fail_streak++;
            if (g_salty_off < 0 && cap_fail_streak >= 10 &&
                armTicksToNs(now_t - last_err_trace) > 2000000000ULL) {
                char msg[96];
                int n = snprintf(msg, sizeof(msg), "CAPS err=%08X", cap_rc);
                if (n > 0) ring_push(4, 0, (const u8 *)msg, (u32)n);
                last_err_trace = now_t;
            }
            svcSleepThread(33000000ULL);
        }
    }
    if (enc_started) {
        condvarWakeAll(&g_vi_enc_cv);
        threadWaitForExit(&enc_thread);
        threadClose(&enc_thread);
    }
    vi_encode_drain();
    game_pipe_close(&g_vi_gpipe);
    capssc_close();
}

static bool send_trace(const char *msg) {
    return ring_push(4, 0, (const u8 *)msg, (u32)strlen(msg));
}

static bool audio_stream_enabled(void) {
    UsbState state;
    return stream_enabled() && R_SUCCEEDED(usbDsGetState(&state)) && state == UsbState_Configured;
}

static bool audio_menu_active(void) {
    mutexLock(&g_state_lock);
    const bool menu = g_source == LV_CAP_SRC_MENU;
    const u64 legacy_tick = g_last_game_tick;
    mutexUnlock(&g_state_lock);
    if (!menu) return false;

    const u64 now = armGetSystemTick();
    mutexLock(&g_vi_lock);
    const bool vi_game = g_vi.tick && !(g_vi.latest.frame.reserved & LV_FRAME_FLAG_APPLET) &&
                         armTicksToNs(now - g_vi.tick) < 250000000ULL;
    mutexUnlock(&g_vi_lock);
    return !vi_game && (!legacy_tick || armTicksToNs(now - legacy_tick) >= 250000000ULL);
}

static Result audio_home_aruid(u64 *aruid) {
    const u64 qlaunch_id = 0x0100000000001000ULL;
    Result rc = pmdmntInitialize();
    if (R_SUCCEEDED(rc)) {
        rc = pmdmntGetProcessId(aruid, qlaunch_id);
        pmdmntExit();
        if (R_SUCCEEDED(rc) && *aruid) return 0;
    }
    rc = pmshellInitialize();
    if (R_FAILED(rc)) return rc;
    rc = pmshellGetProcessId(aruid, qlaunch_id);
    pmshellExit();
    if (R_SUCCEEDED(rc) && !*aruid) return MAKERESULT(Module_Libnx, LibnxError_NotFound);
    return rc;
}

static void audio_thread_fn(void *arg) {
    (void)arg;
    alignas(0x1000) static u8 rec_pcm[4][0x1000];
    FinalOutputRecorderBuffer rec_bufs[4];
    AudrecRecorder rec;
    Event rec_evt;
    u64 audio_frames = 0;

    while (g_running) {
        if (!audio_stream_enabled()) {
            svcSleepThread(50000000ULL);
            continue;
        }

        const bool menu = audio_menu_active();
        bool opened = false;
        u64 aruid = 0;
        Result open_rc = smInitialize();
        if (R_SUCCEEDED(open_rc)) {
            if (menu) open_rc = audio_home_aruid(&aruid);
            if (R_SUCCEEDED(open_rc)) open_rc = audrecInitialize();
            if (R_SUCCEEDED(open_rc)) {
                FinalOutputRecorderParameter par = { .sample_rate = 48000, .channel_count = 2 };
                FinalOutputRecorderParameterInternal pout = {0};
                open_rc = audrecOpenFinalOutputRecorder(&rec, &par, aruid, &pout);
                if (R_SUCCEEDED(open_rc) && (pout.sample_rate != 48000 || pout.channel_count != 2 ||
                                             pout.sample_format != PcmFormat_Int16)) {
                    audrecRecorderClose(&rec);
                    open_rc = MAKERESULT(Module_Libnx, LibnxError_BadInput);
                }
                if (R_SUCCEEDED(open_rc)) {
                    open_rc = audrecRecorderRegisterBufferEvent(&rec, &rec_evt);
                    if (R_SUCCEEDED(open_rc)) {
                        bool ok = true;
                        for (int i = 0; i < 4; i++) {
                            memset(rec_pcm[i], 0, 0x1000);
                            armDCacheFlush(rec_pcm[i], 0x1000);
                            memset(&rec_bufs[i], 0, sizeof(rec_bufs[i]));
                            rec_bufs[i].sample_buffer_ptr = (u64)rec_pcm[i];
                            rec_bufs[i].sample_buffer_capacity = 0x1000;
                            rec_bufs[i].data_size = 0x1000;
                            rec_bufs[i].data_offset = 0;
                            open_rc = audrecRecorderAppendFinalOutputRecorderBuffer(&rec, (u64)(i + 1), &rec_bufs[i]);
                            if (R_FAILED(open_rc)) {
                                ok = false;
                                break;
                            }
                        }
                        if (ok) open_rc = audrecRecorderStart(&rec);
                        if (ok && R_SUCCEEDED(open_rc)) {
                            opened = true;
                            mutexLock(&g_tx_lock);
                            snprintf(g_probe_msg, sizeof(g_probe_msg), "AUDREC %s aruid=%llu sr=%u ch=%u fmt=%u",
                                     menu ? "HOME" : "GAME", (unsigned long long)aruid,
                                     pout.sample_rate, pout.channel_count, pout.sample_format);
                            g_probe_pending = true;
                            mutexUnlock(&g_tx_lock);
                            tx_signal_wake();
                        } else {
                            eventClose(&rec_evt);
                            audrecRecorderClose(&rec);
                        }
                    } else {
                        audrecRecorderClose(&rec);
                    }
                }
                if (!opened) audrecExit();
            }
            smExit();
        }

        if (!opened) {
            static bool logged_audrec_err = false;
            static Result last_audrec_err = 0;
            if (!logged_audrec_err || open_rc != last_audrec_err) {
                ipc_record(menu ? "audrec_home_open" : "audrec_game_open", open_rc);
                logged_audrec_err = true;
                last_audrec_err = open_rc;
            }
            char msg[64];
            int n = snprintf(msg, sizeof(msg), "AUDREC open err=%08X", open_rc);
            if (n > 0) send_trace(msg);
            svcSleepThread(500000000ULL);
            continue;
        }
        {
            ipc_record(menu ? "audrec_home_open" : "audrec_game_open", 0);
        }

        bool heard_home = false;
        while (g_running && audio_stream_enabled() && audio_menu_active() == menu) {
            Result wrc = eventWait(&rec_evt, 100000000ULL);
            if (audio_menu_active() != menu || !audio_stream_enabled()) break;
            if (R_SUCCEEDED(wrc)) eventClear(&rec_evt);
            u64 tags[4] = {0};
            u64 count = 4, released_ts = 0;
            Result rrc = audrecRecorderGetReleasedFinalOutputRecorderBuffers(&rec, tags, &count, &released_ts);
            if (R_FAILED(rrc)) break;
            if (count == 0) continue;
            for (u64 k = 0; k < count && k < 4; k++) {
                u64 idx = tags[k] - 1;
                if (idx >= 4) continue;
                armDCacheFlush(rec_pcm[idx], 0x1000);
                const u64 pts = audio_frames * 1000000ULL / 48000ULL;
                ring_push(3, pts, rec_pcm[idx], sizeof(rec_pcm[idx]));
                audio_frames += sizeof(rec_pcm[idx]) / (2u * sizeof(s16));

                if (menu && !heard_home) {
                    const s16 *pcm = (const s16 *)rec_pcm[idx];
                    for (size_t sample = 0; sample < sizeof(rec_pcm[idx]) / sizeof(*pcm); ++sample) {
                        if (pcm[sample] == 0) continue;
                        heard_home = true;
                        ipc_record("audrec_home_pcm", 0);
                        break;
                    }
                }
                memset(rec_pcm[idx], 0, 0x1000);
                armDCacheFlush(rec_pcm[idx], 0x1000);
                memset(&rec_bufs[idx], 0, sizeof(rec_bufs[idx]));
                rec_bufs[idx].sample_buffer_ptr = (u64)rec_pcm[idx];
                rec_bufs[idx].sample_buffer_capacity = 0x1000;
                rec_bufs[idx].data_size = 0x1000;
                audrecRecorderAppendFinalOutputRecorderBuffer(&rec, (u64)(idx + 1), &rec_bufs[idx]);
            }
        }
        audrecRecorderStop(&rec);
        eventClose(&rec_evt);
        audrecRecorderClose(&rec);
        audrecExit();
        mutexLock(&g_aring_lock);
        g_aring_head = g_aring_tail = g_aring_count = 0;
        mutexUnlock(&g_aring_lock);
    }
}

static void cmif_write_response(void *tls, Result rc, const void *out_data, size_t out_size) {
    u32 total_words = (u32)((16u + sizeof(CmifOutHeader) + out_size + 3u) / 4u);
    HipcRequest resp = hipcMakeRequestInline(tls,
        .type = CmifCommandType_Invalid,
        .num_data_words = total_words,
    );
    CmifOutHeader *out_hdr = (CmifOutHeader *)cmifGetAlignedDataStart(resp.data_words, tls);
    *out_hdr = (CmifOutHeader){
        .magic   = CMIF_OUT_HEADER_MAGIC,
        .version = 0,
        .result  = rc,
        .token   = 0,
    };
    if (out_data && out_size) {
        memcpy(out_hdr + 1, out_data, out_size);
    }
}

static void ipc_record(const char *stage, Result rc) {
    if (!g_sd_mounted) return;
    mutexLock(&g_diag_lock);
    FILE *f = fopen(LV_DIAG_PATH, "a");
    if (f) {
        fprintf(f, "[%llums] LVIPC %s rc=%08X\n",
                (unsigned long long)(armTicksToNs(armGetSystemTick()) / 1000000ULL), stage, rc);
        fclose(f);
    }
    mutexUnlock(&g_diag_lock);
}

static Result verify_vi_peer(const HipcParsedRequest *request) {
    static u64 verified_pid = 0;
    const Result denied = MAKERESULT(Module_Libnx, LibnxError_BadInput);
    if (!request->meta.send_pid || !request->pid) return denied;
    if (verified_pid == request->pid) return 0;

    u64 program = 0;
    Result rc = pminfoInitialize();
    if (R_SUCCEEDED(rc)) {
        rc = pminfoGetProgramId(&program, request->pid);
        pminfoExit();
    }
    if (R_SUCCEEDED(rc) && program != LV_VI_PROGRAM_ID) rc = denied;
    static bool logged = false;
    static Result last_result;
    if (!logged || rc != last_result) {
        ipc_record("vi_peer", rc);
        last_result = rc;
        logged = true;
    }
    if (R_FAILED(rc)) return rc;
    verified_pid = request->pid;
    return 0;
}

typedef enum { IpcLegacy, IpcProbe, IpcVi } LvIpcPort;

static void handle_ipc_request(void *tls, LvIpcPort port, bool *close_session) {
    *close_session = false;
    HipcParsedRequest req = hipcParseRequest(tls);
    if (req.meta.type == CmifCommandType_Close) {
        *close_session = true;
        return;
    }
    if (req.meta.type != CmifCommandType_Request &&
        req.meta.type != CmifCommandType_RequestWithContext &&
        req.meta.type != CmifCommandType_Control &&
        req.meta.type != CmifCommandType_ControlWithContext) {
        cmif_write_response(tls, MAKERESULT(Module_Libnx, LibnxError_BadInput), NULL, 0);
        return;
    }

    CmifInHeader *in_hdr = (CmifInHeader *)cmifGetAlignedDataStart(req.data.data_words, tls);
    const size_t words_offset = (size_t)((u8 *)req.data.data_words - (u8 *)tls);
    const size_t header_offset = (size_t)((u8 *)in_hdr - (u8 *)tls);
    const size_t total_bytes = (size_t)req.meta.num_data_words * 4u;
    if (words_offset >= 0x100u || header_offset > 0x100u - sizeof(*in_hdr) ||
        total_bytes > 0x100u - words_offset ||
        total_bytes < header_offset - words_offset + sizeof(*in_hdr) ||
        in_hdr->magic != CMIF_IN_HEADER_MAGIC) {
        cmif_write_response(tls, MAKERESULT(Module_Libnx, LibnxError_InvalidCmifOutHeader), NULL, 0);
        return;
    }
    const u8 *payload = (const u8 *)(in_hdr + 1);
    size_t hdr_bytes = (size_t)(payload - (const u8 *)req.data.data_words);
    size_t payload_bytes = (total_bytes > hdr_bytes) ? (total_bytes - hdr_bytes) : 0u;

    if (port == IpcProbe) {
        LvProducerProbe probe;
        if (req.meta.type != CmifCommandType_Request ||
            in_hdr->command_id != LV_CAP_CMD_PRODUCER_PROBE ||
            payload_bytes < sizeof(probe)) {
            cmif_write_response(tls, MAKERESULT(Module_Libnx, LibnxError_BadInput), NULL, 0);
            return;
        }
        memcpy(&probe, payload, sizeof(probe));
        static const char *const names[] = {
            [LV_PROBE_BOOTSTRAP] = "nvnBootstrapLoader",
            [LV_PROBE_RESOLVER] = "nvnDeviceGetProcAddress",
            [LV_PROBE_NATIVE_WINDOW] = "nvnWindowBuilderSetNativeWindow",
            [LV_PROBE_PRESENT] = "nvnQueuePresentTexture",
            [LV_PROBE_QUEUE_BUFFER] = "queueBuffer",
            [LV_PROBE_QUEUE_BUFFER_LEGACY] = "queueBuffer_DEPRECATED",
            [LV_PROBE_FRAME_HANDLER] = "forward_buffer",
            [LV_PROBE_BUFFER_LAYOUT] = "ANativeWindowBuffer",
            [LV_PROBE_GRAPHIC_LAYOUT] = "NvGraphicBuffer",
            [LV_PROBE_WINDOW_INITIALIZE] = "nvnWindowInitialize",
            [LV_PROBE_WINDOW_LAYOUT] = "ANativeWindow",
            [LV_PROBE_START] = "producer_started",
            [LV_PROBE_BOOTSTRAP_RESULT] = "nvnBootstrapLoader_result",
            [LV_PROBE_RESOLVE_NATIVE_WINDOW] = "resolve_native_window",
            [LV_PROBE_RESOLVE_PRESENT] = "resolve_present",
            [LV_PROBE_RESOLVE_WINDOW_INITIALIZE] = "resolve_window_initialize",
            [LV_PROBE_EGL_SURFACE] = "eglCreateWindowSurface",
            [LV_PROBE_VULKAN_SURFACE] = "vkCreateViSurfaceNN",
        };
        if (probe.event >= sizeof(names) / sizeof(names[0]) || !names[probe.event]) {
            cmif_write_response(tls, MAKERESULT(Module_Libnx, LibnxError_BadInput), NULL, 0);
            return;
        }
        char message[128];
        snprintf(message, sizeof(message), "LVHOOK run=%08X %s caller=%016llX target=%016llX",
                 probe.run_id, names[probe.event], (unsigned long long)probe.caller,
                 (unsigned long long)probe.target);
        if (g_sd_mounted) {
            FILE *log = fopen(LV_PROBE_PATH, "a");
            if (log) {
                fprintf(log, "[%llums] %s\n",
                        (unsigned long long)(armTicksToNs(armGetSystemTick()) / 1000000ULL), message);
                fclose(log);
            }
        }
        send_trace(message);
        cmif_write_response(tls, 0, NULL, 0);
        return;
    }

    if (req.meta.type == CmifCommandType_Control || req.meta.type == CmifCommandType_ControlWithContext) {
        if (in_hdr->command_id == 3) {
            u16 ptr_sz = 0;
            cmif_write_response(tls, 0, &ptr_sz, sizeof(ptr_sz));
        } else {
            cmif_write_response(tls, MAKERESULT(Module_Libnx, LibnxError_NotFound), NULL, 0);
        }
        return;
    }

    if (port == IpcVi) {
        LvViFrame frame;
        const Result invalid = MAKERESULT(Module_Libnx, LibnxError_BadInput);
        // Resolve the authenticated kernel PID only after copying the TLS request.
        if (in_hdr->command_id != LV_CAP_CMD_CAPTURE_VI_FRAME || payload_bytes < sizeof(frame)) {
            cmif_write_response(tls, invalid, NULL, 0);
            return;
        }
        memcpy(&frame, payload, sizeof(frame));
        Result rc = vi_frame_valid(&frame) ? verify_vi_peer(&req) : invalid;
        if (R_SUCCEEDED(rc)) rc = vi_frame_offer(&frame);
        cmif_write_response(tls, rc, NULL, 0);
        return;
    }

    switch (in_hdr->command_id) {
    case LV_CAP_CMD_SUBMIT_FRAME: {
        if (payload_bytes < sizeof(LvCapFrame)) {
            cmif_write_response(tls, MAKERESULT(Module_Libnx, LibnxError_BadInput), NULL, 0);
            return;
        }
        LvCapFrame frame;
        memcpy(&frame, payload, sizeof(frame));
        if (frame.magic != LV_CAP_MAGIC) {
            cmif_write_response(tls, MAKERESULT(Module_Libnx, LibnxError_BadInput), NULL, 0);
            return;
        }
        mutexLock(&g_state_lock);
        g_last_game_frame = frame;
        g_last_game_tick = armGetSystemTick();
        condvarWakeOne(&g_game_cv);
        mutexUnlock(&g_state_lock);
        cmif_write_response(tls, 0, NULL, 0);
        return;
    }
    case LV_CAP_CMD_GET_STATUS: {
        UsbState ust = UsbState_Detached;
        bool usb_ok = R_SUCCEEDED(usbDsGetState(&ust)) && ust == UsbState_Configured;
        LvCapStatus st;
        mutexLock(&g_state_lock);
        st.enabled       = g_cfg.enabled;
        st.usb_connected = usb_ok ? 1u : 0u;
        st.source        = g_cfg.enabled ? g_source : LV_CAP_SRC_OFF;
        st.width         = g_cfg.width;
        st.height        = g_cfg.height;
        st.bitrate_mbps  = g_cfg.bitrate_mbps;
        st.fps_x10       = g_cfg.enabled ? g_fps_x10 : 0u;
        st.enc_us        = g_enc_us;
        st.frames_sent   = g_frames_sent;
        mutexUnlock(&g_state_lock);
        cmif_write_response(tls, 0, &st, sizeof(st));
        return;
    }
    case LV_CAP_CMD_SET_CONFIG: {
        if (payload_bytes < sizeof(LvCapConfig)) {
            cmif_write_response(tls, MAKERESULT(Module_Libnx, LibnxError_BadInput), NULL, 0);
            return;
        }
        LvCapConfig cfg;
        memcpy(&cfg, payload, sizeof(cfg));
        sanitize_config(&cfg);
        bool was_enabled = false;
        mutexLock(&g_state_lock);
        was_enabled = (g_cfg.enabled != 0);
        g_cfg = cfg;
        mutexUnlock(&g_state_lock);
        if (!was_enabled && cfg.enabled) {
            mutexLock(&g_tx_lock);
            g_need_headers = true;
            mutexUnlock(&g_tx_lock);
        }
        save_config(&cfg);
        cmif_write_response(tls, 0, NULL, 0);
        return;
    }
    case LV_CAP_CMD_TRACE: {
        char msg[96];
        size_t n = payload_bytes < sizeof(msg) ? payload_bytes : (sizeof(msg) - 1u);
        memcpy(msg, payload, n);
        msg[n] = '\0';
        size_t len = strlen(msg);
        if (len > 0) send_trace(msg);
        cmif_write_response(tls, 0, NULL, 0);
        return;
    }
    default:
        cmif_write_response(tls, MAKERESULT(Module_Libnx, LibnxError_NotFound), NULL, 0);
        return;
    }
}

static void ipc_server_thread_fn(void *arg) {
    (void)arg;
    Handle handles[12] = {0};
    LvIpcPort ports[12] = {0};
    s32 num_ports = 0;

    Handle vi_port = INVALID_HANDLE;
    Result rc = svcManageNamedPort(&vi_port, LV_VI_PORT_NAME, 2);
    ipc_record("vi_port", rc);
    if (R_SUCCEEDED(rc)) {
        ports[num_ports] = IpcVi;
        handles[num_ports++] = vi_port;
    }

    Handle probe_port = INVALID_HANDLE;
    rc = svcManageNamedPort(&probe_port, LV_PROBE_PORT_NAME, 4);
    ipc_record("probe_port", rc);
    if (R_SUCCEEDED(rc)) {
        ports[num_ports] = IpcProbe;
        handles[num_ports++] = probe_port;
    }

    Handle srv_h = INVALID_HANDLE;
    rc = smInitialize();
    if (R_SUCCEEDED(rc)) {
        rc = smRegisterService(&srv_h, smEncodeName(LV_CAP_SERVICE_NAME), false, 4);
        smExit();
    }
    ipc_record("legacy_service", rc);
    if (R_SUCCEEDED(rc)) {
        ports[num_ports] = IpcLegacy;
        handles[num_ports++] = srv_h;
    }
    if (!num_ports) return;
    s32 num_sessions = 0;
    Handle reply_target = 0;

    while (g_running) {
        s32 idx = 0;
        s32 total = num_ports + num_sessions;
        Result rc = svcReplyAndReceive(&idx, handles, total, reply_target, 100000000ULL);
        reply_target = 0;

        if (rc == KERNELRESULT(TimedOut)) {
            continue;
        }
        if (R_FAILED(rc)) {
            if (idx >= num_ports && idx < num_ports + num_sessions) {
                svcCloseHandle(handles[idx]);
                for (s32 k = idx; k < num_ports + num_sessions - 1; k++) {
                    handles[k] = handles[k + 1];
                    ports[k] = ports[k + 1];
                }
                handles[num_ports + num_sessions - 1] = 0;
                num_sessions--;
            }
            continue;
        }

        if (idx >= 0 && idx < num_ports) {
            Handle sess = 0;
            if (R_SUCCEEDED(svcAcceptSession(&sess, handles[idx]))) {
                if (num_ports + num_sessions < (s32)(sizeof(handles) / sizeof(handles[0]))) {
                    ports[num_ports + num_sessions] = ports[idx];
                    handles[num_ports + num_sessions] = sess;
                    num_sessions++;
                } else {
                    svcCloseHandle(sess);
                }
            }
        } else if (idx >= num_ports && idx < num_ports + num_sessions) {
            bool close_sess = false;
            handle_ipc_request(armGetTls(), ports[idx], &close_sess);
            if (close_sess) {
                svcCloseHandle(handles[idx]);
                for (s32 k = idx; k < num_ports + num_sessions - 1; k++) {
                    handles[k] = handles[k + 1];
                    ports[k] = ports[k + 1];
                }
                handles[num_ports + num_sessions - 1] = 0;
                num_sessions--;
            } else {
                reply_target = handles[idx];
            }
        }
    }

    for (s32 i = num_ports; i < num_ports + num_sessions; i++) svcCloseHandle(handles[i]);
    Handle unused;
    if (vi_port) svcManageNamedPort(&unused, LV_VI_PORT_NAME, 0);
    if (probe_port) svcManageNamedPort(&unused, LV_PROBE_PORT_NAME, 0);
    if (srv_h && R_SUCCEEDED(smInitialize())) {
        smUnregisterService(smEncodeName(LV_CAP_SERVICE_NAME));
        smExit();
    }
}

int main(int argc, char *argv[]) {
    (void)argc; (void)argv;
    ring_init();

    svcSleepThread(2000000000ULL);

    load_config();
    Thread ipc_thread = {0};
    bool ipc_ok = false;
    alignas(0x1000) static u8 ipc_stack[0x4000];
    Result ipc_rc = threadCreate(&ipc_thread, ipc_server_thread_fn, NULL, ipc_stack, sizeof(ipc_stack), 0x2B, 3);
    ipc_record("thread_create", ipc_rc);
    if (R_SUCCEEDED(ipc_rc)) {
        ipc_rc = threadStart(&ipc_thread);
        ipc_record("thread_start", ipc_rc);
        ipc_ok = R_SUCCEEDED(ipc_rc);
        if (!ipc_ok) threadClose(&ipc_thread);
    }

    while (g_running) {
        Result rc = 0;
        if (R_SUCCEEDED(smInitialize())) {
            rc = init_usb_liteview(true);
            if (R_FAILED(rc) && hosversionAtLeast(5, 0, 0)) {
                ipc_record("input_usb", rc);
                rc = init_usb_liteview(false);
            }
            smExit();
            if (R_SUCCEEDED(rc)) break;
        }
        svcSleepThread(1000000000ULL);
    }
    if (!g_running) return 0;

    Thread input_thread = {0};
    bool input_started = false;
    LVInputReceiver input_rx = {.endpoint = g_ep_out, .running = &g_running, .log = ipc_record, .rumble = enqueue_rumble};
    if (g_ep_out) {
        alignas(0x1000) static u8 input_stack[0x4000];
        Result rc = threadCreate(&input_thread, lvInputReceive, &input_rx, input_stack, sizeof(input_stack), 0x31, 3);
        if (R_SUCCEEDED(rc)) {
            rc = threadStart(&input_thread);
            input_started = R_SUCCEEDED(rc);
            if (!input_started) threadClose(&input_thread);
        }
        ipc_record("input_thread", rc);
    }

    Thread tx_thread, audio_thread;
    if (R_SUCCEEDED(threadCreate(&tx_thread, usb_sender_thread_fn, NULL, NULL, 0x4000, 0x2E, 3))) {
        threadStart(&tx_thread);
    }
    if (R_SUCCEEDED(threadCreate(&audio_thread, audio_thread_fn, NULL, NULL, 0x4000, 0x2E, 3))) {
        threadStart(&audio_thread);
    }
    // Run heavy video capture/copy below HOS vi/nvdrv services on Core 3 so games stay at 60 fps.
    svcSetThreadPriority(CUR_THREAD_HANDLE, 0x31);
    video_thread_fn(NULL);

    g_running = false;
    condvarWakeAll(&g_ring_cv);
    condvarWakeAll(&g_game_cv);
    threadWaitForExit(&audio_thread);
    threadWaitForExit(&tx_thread);
    threadClose(&audio_thread);
    threadClose(&tx_thread);
    if (ipc_ok) {
        threadWaitForExit(&ipc_thread);
        threadClose(&ipc_thread);
    }
    if (input_started) {
        threadWaitForExit(&input_thread);
        threadClose(&input_thread);
    }
    usbDsExit();
    if (g_sd_mounted) {
        fsdevUnmountAll();
        fsExit();
    }
    return 0;
}
