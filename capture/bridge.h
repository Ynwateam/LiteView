#pragma once
#include <stdint.h>

#define LV_CAP_SERVICE_NAME "lv:cap"
#define LV_VI_PORT_NAME     "lv:vi"
#define LV_PROBE_PORT_NAME  "lv:trace"
#define LV_CAP_MAGIC        0x4C564331u /* 'LVC1' */
#define LV_VI_PROGRAM_ID    UINT64_C(0x4200000000004c57)
#define LV_VI_MAX_FENCES    4
#define LV_SHM_MAGIC0       0x53564C55u /* 'ULVS' */
#define LV_SHM_MAGIC1       0x31304D48u /* 'HM01' */
#define LV_FRAME_READ_LEASE (UINT64_C(1) << 0)
#define LV_FRAME_FLAG_FLIP_Y (UINT64_C(1) << 1)
#define LV_FRAME_FLAG_OVERLAY (UINT64_C(1) << 2)
#define LV_FRAME_FLAG_APPLET  (UINT64_C(1) << 3)
#define LV_FRAME_FLAG_OVERLAY_CLEAR (UINT64_C(1) << 4)
#define LV_FRAME_FLAG_SHARED_UI    (UINT64_C(1) << 5)
#define LV_FRAME_FLAG_UI_ACQUIRE   (UINT64_C(1) << 6)
#define LV_FRAME_FLAG_UI_RESET     (UINT64_C(1) << 7)
#define LV_FRAME_COMPOSITOR_RGBA   (UINT64_C(1) << 8)
#define LV_FRAME_GPU_RESOLVE       (UINT64_C(1) << 9)

#define LV_SYSTEM_VI_PROGRAM_ID         UINT64_C(0x010000000000002D)
#define LV_SYSTEM_NVSERVICES_PROGRAM_ID UINT64_C(0x0100000000000019)
#define LV_UI_WIDTH 1280u
#define LV_UI_HEIGHT 720u
#define LV_COMPOSITOR_WIDTH 1280u
#define LV_COMPOSITOR_HEIGHT 720u
#define LV_UI_PITCH (LV_UI_WIDTH * 4u)
#define LV_UI_PADDED_HEIGHT 768u
#define LV_UI_SLOT_BYTES (LV_UI_PITCH * LV_UI_PADDED_HEIGHT)
#define LV_UI_MAX_SLOTS 16
#define LV_UI_MAX_POOL_BYTES (64u * 1024u * 1024u)
#define LV_UI_BLOCK_HEIGHT_LOG2 4u


enum {
    LV_CAP_CMD_SUBMIT_FRAME = 1,
    LV_CAP_CMD_GET_STATUS   = 2,
    LV_CAP_CMD_SET_CONFIG   = 3,
    LV_CAP_CMD_TRACE        = 4,
    LV_CAP_CMD_PRODUCER_PROBE = 5,
    LV_CAP_CMD_CAPTURE_VI_FRAME = 7,
};

enum {
    LV_PROBE_BOOTSTRAP = 1,
    LV_PROBE_RESOLVER,
    LV_PROBE_NATIVE_WINDOW,
    LV_PROBE_PRESENT,
    LV_PROBE_QUEUE_BUFFER,
    LV_PROBE_QUEUE_BUFFER_LEGACY,
    LV_PROBE_FRAME_HANDLER,
    LV_PROBE_BUFFER_LAYOUT,
    LV_PROBE_GRAPHIC_LAYOUT,
    LV_PROBE_WINDOW_INITIALIZE,
    LV_PROBE_WINDOW_LAYOUT,
    LV_PROBE_START,
    LV_PROBE_BOOTSTRAP_RESULT,
    LV_PROBE_RESOLVE_NATIVE_WINDOW,
    LV_PROBE_RESOLVE_PRESENT,
    LV_PROBE_RESOLVE_WINDOW_INITIALIZE,
    LV_PROBE_EGL_SURFACE,
    LV_PROBE_VULKAN_SURFACE,
};

typedef struct {
    uint32_t run_id;
    uint32_t event;
    uint64_t caller;
    uint64_t target;
} LvProducerProbe;

enum {
    LV_CAP_SRC_OFF  = 0,
    LV_CAP_SRC_MENU = 1,
    LV_CAP_SRC_GAME = 2,
};

typedef struct {
    uint32_t magic;
    uint32_t nvmap_id;
    uint32_t syncpt_id;
    uint32_t syncpt_val;
    uint32_t width;
    uint32_t height;
    uint32_t pitch;
    uint32_t offset;
    uint32_t block_height_log2;
    uint32_t pixel_format;
    uint64_t frame_seq;
    uint64_t pts_us;
    uint64_t reserved;
} LvCapFrame;

typedef struct {
    uint32_t id, value;
} LvViFence;

typedef struct {
    LvCapFrame frame;
    uint64_t program_id;
    uint64_t process_id;
    uint64_t allocation_address;
    uint32_t allocation_size;
    uint32_t fence_count;
    LvViFence fences[LV_VI_MAX_FENCES];
} LvViFrame;

typedef struct {
    uint32_t enabled;
    uint32_t width;
    uint32_t height;
    uint32_t bitrate_mbps;
} LvCapConfig;

typedef struct {
    uint32_t enabled;
    uint32_t usb_connected;
    uint32_t source;
    uint32_t width;
    uint32_t height;
    uint32_t bitrate_mbps;
    uint32_t fps_x10;
    uint32_t enc_us;
    uint64_t frames_sent;
} LvCapStatus;

enum {
    LV_FB_REJ_NONE      = 0,
    LV_FB_REJ_BUF_NULL  = 1,
    LV_FB_REJ_BUF_MAGIC = 2,
    LV_FB_REJ_NO_HANDLE = 3,
    LV_FB_REJ_GB_MAGIC  = 4,
    LV_FB_REJ_GB_NVMAP  = 5,
    LV_FB_REJ_GB_PLANES = 6,
    LV_FB_REJ_PL_DIM    = 7,
    LV_FB_REJ_PL_PITCH  = 8,
    LV_FB_REJ_PL_BH     = 9,
};

typedef struct {
    uint32_t magic0;
    uint32_t magic1;
    uint32_t frame_ver;
    uint32_t trace_seq;
    LvCapFrame frame;
    char trace[72];
    uint32_t run_id;
    uint32_t stages;
    uint32_t fb_entered;
    uint32_t fb_passed;
    uint32_t fb_published;
    uint32_t fb_reject_reason;
    uint32_t fb_reject_val;
    uint32_t present_total;
    uint32_t probes_entered;
    uint32_t probes_acked;
} LvShmBlock;

#ifdef __cplusplus
static_assert(sizeof(LvCapFrame) == 64, "LvCapFrame must be 64 bytes");
static_assert(sizeof(LvViFrame) == 128, "LvViFrame must be 128 bytes");
static_assert(sizeof(LvCapConfig) == 16, "LvCapConfig must be 16 bytes");
static_assert(sizeof(LvCapStatus) == 40, "LvCapStatus must be 40 bytes");
static_assert(sizeof(LvShmBlock) == 192, "LvShmBlock must be 192 bytes");
#else
_Static_assert(sizeof(LvCapFrame) == 64, "LvCapFrame must be 64 bytes");
_Static_assert(sizeof(LvViFrame) == 128, "LvViFrame must be 128 bytes");
_Static_assert(sizeof(LvCapConfig) == 16, "LvCapConfig must be 16 bytes");
_Static_assert(sizeof(LvCapStatus) == 40, "LvCapStatus must be 40 bytes");
_Static_assert(sizeof(LvShmBlock) == 192, "LvShmBlock must be 192 bytes");
#endif
