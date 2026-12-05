#include <switch.h>
#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>
#include "bridge.h"

/* Imports provided dynamically by SaltyNX Core */
extern void *SaltySDCore_FindSymbolBuiltin(const char *name);
extern void SaltySDCore_ReplaceImport(const char *name, void *newfunc);
extern int SaltySDCore_printf(const char *fmt, ...);
extern Result SaltySD_CheckIfSharedMemoryAvailable(ptrdiff_t *offset, u64 size);
extern Result SaltySD_GetSharedMemoryHandle(Handle *out);
extern Result SaltySD_Memcpy(uintptr_t to, uintptr_t from, size_t size);

__attribute__((visibility("hidden")))
void *memcpy(void *dst, const void *src, size_t n) {
    u8 *d = (u8 *)dst;
    const u8 *s = (const u8 *)src;
    for (size_t i = 0; i < n; i++) d[i] = s[i];
    return dst;
}

__attribute__((visibility("hidden")))
void *memset(void *dst, int c, size_t n) {
    u8 *d = (u8 *)dst;
    for (size_t i = 0; i < n; i++) d[i] = (u8)c;
    return dst;
}

/* Hidden AArch64 SVC wrappers implemented in crt0.s (AAPCS64 compliant) */
extern Result lv_svc_query_memory(MemoryInfo *meminfo_out, u32 *pageinfo_out, u64 addr) __attribute__((visibility("hidden")));
extern Result lv_svc_map_shared_memory(Handle handle, void *addr, size_t size, u32 perm) __attribute__((visibility("hidden")));
extern Result lv_svc_get_info(u64 *out, u32 id0, Handle handle, u64 id1) __attribute__((visibility("hidden")));
extern Result lv_svc_connect_probe(Handle *out, const char *name) __attribute__((visibility("hidden")));
extern Result lv_svc_send_probe(Handle handle) __attribute__((visibility("hidden")));
extern void lv_svc_close_probe(Handle handle) __attribute__((visibility("hidden")));
extern u32 lv_tramp_gnw[10] __attribute__((visibility("hidden")));
extern u32 lv_tramp_nvn[10] __attribute__((visibility("hidden")));
extern u32 lv_tramp_cl[10] __attribute__((visibility("hidden")));
extern u32 lv_tramp_cl4[10] __attribute__((visibility("hidden")));
extern u32 lv_tramp_slp[10] __attribute__((visibility("hidden")));
extern u32 lv_tramp_main[10] __attribute__((visibility("hidden")));
extern u32 lv_tramp_vii[10] __attribute__((visibility("hidden")));
extern u32 lv_tramp_dsp[10] __attribute__((visibility("hidden")));
extern void lv_flush_icache(void *addr, size_t len) __attribute__((visibility("hidden")));

static inline u64 lv_read_cntpct(void) {
    u64 v;
    __asm__ __volatile__("mrs %0, cntpct_el0" : "=r"(v));
    return v;
}

static inline void lv_mutex_lock(u32 *lock) {
    while (__atomic_exchange_n(lock, 1u, __ATOMIC_ACQUIRE) != 0u) {
        __asm__ __volatile__("yield");
    }
}

static inline void lv_mutex_unlock(u32 *lock) {
    __atomic_store_n(lock, 0u, __ATOMIC_RELEASE);
}

static LvShmBlock *g_shm = NULL;
static u64 g_frame_seq = 0;
static u32 g_frame_write_lock = 0;
static bool g_logged_nw = false;
static u32 g_nonce = 0;
static u32 g_probes_sent;

static void lv_probe(u32 event, const void *caller, const void *target) {
    u32 bit = 1u << event;
    if (__atomic_load_n(&g_probes_sent, __ATOMIC_RELAXED) & bit) return;
    if (__atomic_fetch_or(&g_probes_sent, bit, __ATOMIC_RELAXED) & bit) return;

    LvShmBlock *blk = __atomic_load_n(&g_shm, __ATOMIC_ACQUIRE);
    if (blk) __atomic_fetch_or(&blk->probes_entered, bit, __ATOMIC_RELEASE);

    Handle port = 0;
    if (R_FAILED(lv_svc_connect_probe(&port, LV_PROBE_PORT_NAME))) return;
    LvProducerProbe payload = {
        .run_id = g_nonce,
        .event = event,
        .caller = (uintptr_t)caller,
        .target = (uintptr_t)target,
    };
    void *tls = armGetTls();
    u8 saved_ipc[0x100];
    memcpy(saved_ipc, tls, sizeof(saved_ipc));
    CmifRequest request = cmifMakeRequest(tls, (CmifRequestFormat){
        .request_id = LV_CAP_CMD_PRODUCER_PROBE,
        .data_size = sizeof(payload),
    });
    memcpy(request.data, &payload, sizeof(payload));
    Result rc = lv_svc_send_probe(port);
    if (R_SUCCEEDED(rc)) {
        CmifResponse response;
        rc = cmifParseResponse(&response, tls, false, 0);
    }
    memcpy(tls, saved_ipc, sizeof(saved_ipc));
    lv_svc_close_probe(port);
    if (blk && R_SUCCEEDED(rc)) __atomic_fetch_or(&blk->probes_acked, bit, __ATOMIC_RELEASE);
}

static char *append_str(char *dst, const char *end, const char *s) {
    while (*s && dst + 1 < end) *dst++ = *s++;
    *dst = '\0';
    return dst;
}

static char *append_hex32(char *dst, const char *end, u32 v) {
    static const char hex[] = "0123456789ABCDEF";
    for (int i = 7; i >= 0 && dst + 1 < end; i--) {
        *dst++ = hex[(v >> (i * 4)) & 0xF];
    }
    *dst = '\0';
    return dst;
}

static void lv_shm_init(void) {
    if (g_shm) return;

    ptrdiff_t offset = -1;
    Result rc = SaltySD_CheckIfSharedMemoryAvailable(&offset, sizeof(LvShmBlock));
    if (R_FAILED(rc) || offset < 0 || (u64)offset + sizeof(LvShmBlock) > 0x1000u) {
        SaltySDCore_printf("LiteViewProducer: shm avail failed rc=%08X off=%ld\n", rc, (long)offset);
        return;
    }

    Handle shm_h = 0;
    rc = SaltySD_GetSharedMemoryHandle(&shm_h);
    if (R_FAILED(rc) || shm_h == 0) {
        SaltySDCore_printf("LiteViewProducer: shm handle failed rc=%08X h=%08X\n", rc, shm_h);
        return;
    }

    u64 aslr_base = 0;
    u64 aslr_size = 0;
    if (R_FAILED(lv_svc_get_info(&aslr_base, 12, 0xFFFF8001u, 0)) ||
        R_FAILED(lv_svc_get_info(&aslr_size, 13, 0xFFFF8001u, 0)) ||
        aslr_size < 0x1000u) {
        SaltySDCore_printf("LiteViewProducer: get_info aslr failed\n");
        return;
    }

    u64 va = 0;
    u64 addr = (aslr_size > 0x100000000ULL) ? ((aslr_base + (aslr_size >> 1)) & ~0xFFFULL) : aslr_base;
    u64 limit = aslr_base + aslr_size;
    for (u32 step = 0; step < 512u && addr < limit; step++) {
        MemoryInfo mi = {0};
        u32 pi = 0;
        rc = lv_svc_query_memory(&mi, &pi, addr);
        if (R_FAILED(rc)) break;
        u64 cand = (mi.addr < addr) ? addr : mi.addr;
        u64 end = mi.addr + mi.size;
        if (end > limit) end = limit;
        if (mi.type == MemType_Unmapped && cand != 0 && end >= cand + 0x1000u) {
            va = cand;
            break;
        }
        u64 next = mi.addr + mi.size;
        if (next <= addr) break;
        addr = next;
    }

    if (!va) {
        SaltySDCore_printf("LiteViewProducer: no unmapped VA in ASLR\n");
        return;
    }

    rc = lv_svc_map_shared_memory(shm_h, (void *)va, 0x1000u, 3u /* Perm_Rw */);
    if (R_FAILED(rc)) {
        SaltySDCore_printf("LiteViewProducer: map shm failed rc=%08X va=%p\n", rc, (void *)va);
        return;
    }

    LvShmBlock *blk = (LvShmBlock *)((u8 *)va + offset);
    memset(blk, 0, sizeof(*blk));
    __atomic_store_n(&blk->run_id, g_nonce, __ATOMIC_RELAXED);
    __atomic_store_n(&blk->magic0, LV_SHM_MAGIC0, __ATOMIC_RELEASE);
    __atomic_store_n(&blk->magic1, LV_SHM_MAGIC1, __ATOMIC_RELEASE);
    __atomic_store_n(&g_shm, blk, __ATOMIC_RELEASE);

    SaltySDCore_printf("LiteViewProducer: shm mapped off=%ld h=%08X va=%p\n", (long)offset, shm_h, (void *)va);
}

static void lvcap_send_trace(const char *msg) {
    LvShmBlock *blk = __atomic_load_n(&g_shm, __ATOMIC_ACQUIRE);
    if (!blk || !msg) return;
    size_t i = 0;
    while (i < sizeof(blk->trace) - 1u && msg[i]) {
        blk->trace[i] = msg[i];
        i++;
    }
    blk->trace[i] = '\0';
    __atomic_add_fetch(&blk->trace_seq, 1u, __ATOMIC_RELEASE);
}

static u32 g_stages = 0;
static const char g_stage_chars[] = "LMIDCGNPWHFSQ";
static void lv_stage(u32 bit) {
    u32 m = 1u << bit;
    u32 old = __atomic_fetch_or(&g_stages, m, __ATOMIC_RELAXED);
    if (old & m) return;
    u32 cur = old | m;
    LvShmBlock *blk = __atomic_load_n(&g_shm, __ATOMIC_ACQUIRE);
    if (blk) {
        __atomic_fetch_or(&blk->stages, m, __ATOMIC_RELEASE);
    }
    char msg[48];
    char *p = append_str(msg, msg + sizeof(msg), "LVPROD ");
    p = append_hex32(p, msg + sizeof(msg), g_nonce);
    p = append_str(p, msg + sizeof(msg), " ");
    for (u32 i = 0; i < 13u && p + 1 < msg + sizeof(msg); i++) {
        *p++ = (cur & (1u << i)) ? g_stage_chars[i] : '-';
    }
    *p = '\0';
    lvcap_send_trace(msg);
}

static void lvcap_submit_frame(const LvCapFrame *frame) {
    LvShmBlock *blk = __atomic_load_n(&g_shm, __ATOMIC_ACQUIRE);
    if (!blk || !frame) return;
    lv_mutex_lock(&g_frame_write_lock);
    u32 v = __atomic_load_n(&blk->frame_ver, __ATOMIC_RELAXED);
    __atomic_store_n(&blk->frame_ver, v + 1u, __ATOMIC_RELAXED);
    __atomic_thread_fence(__ATOMIC_RELEASE);
    memcpy(&blk->frame, frame, sizeof(LvCapFrame));
    __atomic_store_n(&blk->frame_ver, v + 2u, __ATOMIC_RELEASE);
    __atomic_add_fetch(&blk->fb_published, 1u, __ATOMIC_RELEASE);
    lv_mutex_unlock(&g_frame_write_lock);
}

/* Android / Horizon ANativeWindow ABI (aarch64) */
enum {
    LV_NATIVE_WINDOW_MAGIC = 0x5f77696e, /* '_win' */
    LV_NATIVE_BUFFER_MAGIC = 0x5f626672, /* '_bfr' */
};

typedef struct LvAndroidNativeBase {
    int magic;
    int version;
    int reserved[4];
    void (*incRef)(struct LvAndroidNativeBase *base);
    void (*decRef)(struct LvAndroidNativeBase *base);
} LvAndroidNativeBase;

typedef struct LvANativeWindowBuffer {
    LvAndroidNativeBase common;
    int width;
    int height;
    int stride;
    int format;
    int usage;
    u32 _pad;
    void *reserved[2];
    const void *handle;
} LvANativeWindowBuffer;

typedef struct LvANativeWindow {
    LvAndroidNativeBase common;
    u32 flags;
    int minSwapInterval;
    int maxSwapInterval;
    float xdpi;
    float ydpi;
    u32 _pad0;
    intptr_t oem[4];
    int (*setSwapInterval)(struct LvANativeWindow *win, int interval);
    int (*dequeueBuffer_DEPRECATED)(struct LvANativeWindow *win, LvANativeWindowBuffer **buf);
    int (*lockBuffer_DEPRECATED)(struct LvANativeWindow *win, LvANativeWindowBuffer *buf);
    int (*queueBuffer_DEPRECATED)(struct LvANativeWindow *win, LvANativeWindowBuffer *buf);
    int (*query)(const struct LvANativeWindow *win, int what, int *value);
    int (*perform)(struct LvANativeWindow *win, int operation, ...);
    int (*cancelBuffer_DEPRECATED)(struct LvANativeWindow *win, LvANativeWindowBuffer *buf);
    int (*dequeueBuffer)(struct LvANativeWindow *win, LvANativeWindowBuffer **buf, int *fenceFd);
    int (*queueBuffer)(struct LvANativeWindow *win, LvANativeWindowBuffer *buf, int fenceFd);
    int (*cancelBuffer)(struct LvANativeWindow *win, LvANativeWindowBuffer *buf, int fenceFd);
} LvANativeWindow;

_Static_assert(offsetof(LvANativeWindow, queueBuffer_DEPRECATED) == 0x78, "queueBuffer_DEPRECATED offset mismatch");
_Static_assert(offsetof(LvANativeWindow, queueBuffer) == 0xA0, "queueBuffer offset mismatch");
_Static_assert(offsetof(LvANativeWindowBuffer, handle) == 0x50, "ANativeWindowBuffer handle offset mismatch");

#define LV_MAX_WIN_SLOTS 8

typedef struct {
    LvANativeWindow *win;
    int (*orig_qb)(LvANativeWindow *win, LvANativeWindowBuffer *buf, int fenceFd);
    int (*orig_qb_dep)(LvANativeWindow *win, LvANativeWindowBuffer *buf);
} LvWinHook;

static LvWinHook g_win_hooks[LV_MAX_WIN_SLOTS] = {0};
static u32 g_win_lock = 0;

static bool g_traced_fb = false;
static bool is_addr_perm(const void *ptr, size_t size, u32 perm_mask);

static void record_fb_reject(u32 reason, u32 val) {
    LvShmBlock *blk = __atomic_load_n(&g_shm, __ATOMIC_ACQUIRE);
    if (!blk) return;
    u32 expected = LV_FB_REJ_NONE;
    if (__atomic_compare_exchange_n(&blk->fb_reject_reason, &expected, reason, false, __ATOMIC_RELEASE, __ATOMIC_RELAXED)) {
        __atomic_store_n(&blk->fb_reject_val, val, __ATOMIC_RELEASE);
    }
}

static void forward_buffer(const LvANativeWindowBuffer *buf) {
    lv_probe(LV_PROBE_FRAME_HANDLER, __builtin_return_address(0), buf);
    LvShmBlock *blk = __atomic_load_n(&g_shm, __ATOMIC_ACQUIRE);
    if (blk) {
        __atomic_add_fetch(&blk->fb_entered, 1u, __ATOMIC_RELEASE);
    }

    bool readable = buf && is_addr_perm(buf, sizeof(*buf), Perm_R);
    if (readable) {
        u64 header = ((u64)(u32)buf->common.magic << 32) | (u32)buf->common.version;
        lv_probe(LV_PROBE_BUFFER_LAYOUT, (void *)(uintptr_t)header, buf->handle);
    }
    if (!readable || buf->common.magic != LV_NATIVE_BUFFER_MAGIC || !buf->handle) {
        if (!readable) {
            record_fb_reject(LV_FB_REJ_BUF_NULL, 0u);
        } else if (buf->common.magic != LV_NATIVE_BUFFER_MAGIC) {
            record_fb_reject(LV_FB_REJ_BUF_MAGIC, (u32)buf->common.magic);
        } else {
            record_fb_reject(LV_FB_REJ_NO_HANDLE, 0u);
        }
        if (!g_traced_fb) {
            g_traced_fb = true;
            char msg[64];
            char *p = append_str(msg, msg + sizeof(msg), "LVPROD BUF BAD ");
            p = append_hex32(p, msg + sizeof(msg), readable ? (u32)buf->common.magic : 0u);
            lvcap_send_trace(msg);
        }
        return;
    }
    const NvGraphicBuffer *gb = (const NvGraphicBuffer *)buf->handle;
    if (!is_addr_perm(gb, sizeof(*gb), Perm_R)) {
        record_fb_reject(LV_FB_REJ_NO_HANDLE, 0);
        return;
    }
    u64 graphics = ((u64)gb->magic << 32) | (u32)gb->num_planes;
    lv_probe(LV_PROBE_GRAPHIC_LAYOUT, (void *)(uintptr_t)graphics, (void *)(uintptr_t)(u32)gb->nvmap_id);
    if (gb->magic != 0xDAFFCAFFu || gb->nvmap_id <= 0 || gb->num_planes < 1) {
        if (gb->magic != 0xDAFFCAFFu) {
            record_fb_reject(LV_FB_REJ_GB_MAGIC, gb->magic);
        } else if (gb->nvmap_id <= 0) {
            record_fb_reject(LV_FB_REJ_GB_NVMAP, (u32)gb->nvmap_id);
        } else {
            record_fb_reject(LV_FB_REJ_GB_PLANES, (u32)gb->num_planes);
        }
        if (!g_traced_fb) {
            g_traced_fb = true;
            char msg[64];
            char *p = append_str(msg, msg + sizeof(msg), "LVPROD GB BAD ");
            p = append_hex32(p, msg + sizeof(msg), gb->magic);
            lvcap_send_trace(msg);
        }
        return;
    }

    const NvSurface *pl = &gb->planes[0];
    if (pl->width == 0 || pl->width > 1920u || pl->height == 0 || pl->height > 1080u ||
        pl->pitch < pl->width * 4u || pl->block_height_log2 > 5u) {
        if (pl->width == 0 || pl->width > 1920u || pl->height == 0 || pl->height > 1080u) {
            record_fb_reject(LV_FB_REJ_PL_DIM, ((u32)pl->width << 16) | (pl->height & 0xFFFFu));
        } else if (pl->pitch < pl->width * 4u) {
            record_fb_reject(LV_FB_REJ_PL_PITCH, pl->pitch);
        } else {
            record_fb_reject(LV_FB_REJ_PL_BH, pl->block_height_log2);
        }
        if (!g_traced_fb) {
            g_traced_fb = true;
            char msg[72];
            char *p = append_str(msg, msg + sizeof(msg), "LVPROD PL BAD ");
            p = append_hex32(p, msg + sizeof(msg), pl->width);
            p = append_str(p, msg + sizeof(msg), " ");
            p = append_hex32(p, msg + sizeof(msg), pl->height);
            p = append_str(p, msg + sizeof(msg), " ");
            p = append_hex32(p, msg + sizeof(msg), pl->pitch);
            p = append_str(p, msg + sizeof(msg), " ");
            p = append_hex32(p, msg + sizeof(msg), pl->block_height_log2);
            lvcap_send_trace(msg);
        }
        return;
    }

    if (blk) {
        __atomic_add_fetch(&blk->fb_passed, 1u, __ATOMIC_RELEASE);
    }
    if (!g_traced_fb) {
        g_traced_fb = true;
        lv_stage(10);
    }

    u64 seq = __atomic_add_fetch(&g_frame_seq, 1ULL, __ATOMIC_RELAXED);
    LvCapFrame f = {
        .magic             = LV_CAP_MAGIC,
        .nvmap_id          = (u32)gb->nvmap_id,
        .syncpt_id         = 0,
        .syncpt_val        = 0,
        .width             = pl->width,
        .height            = pl->height,
        .pitch             = pl->pitch,
        .offset            = pl->offset,
        .block_height_log2 = pl->block_height_log2,
        .pixel_format      = gb->format,
        .frame_seq         = seq,
        .pts_us            = (lv_read_cntpct() * 625ULL) / 12000ULL,
        .reserved          = 0,
    };
    lvcap_submit_frame(&f);
}

static LvWinHook *find_win_hook(LvANativeWindow *win) {
    for (int i = 0; i < LV_MAX_WIN_SLOTS; i++) {
        if (g_win_hooks[i].win == win) return &g_win_hooks[i];
    }
    return NULL;
}

static int hook_queueBuffer(LvANativeWindow *win, LvANativeWindowBuffer *buf, int fenceFd) {
    LvWinHook *hk = find_win_hook(win);
    int (*orig)(LvANativeWindow *, LvANativeWindowBuffer *, int) = hk ? hk->orig_qb : NULL;
    lv_probe(LV_PROBE_QUEUE_BUFFER, __builtin_return_address(0), (const void *)orig);
    int ret = orig ? orig(win, buf, fenceFd) : 0;
    if (ret == 0) {
        forward_buffer(buf);
    }
    return ret;
}

static int hook_queueBuffer_dep(LvANativeWindow *win, LvANativeWindowBuffer *buf) {
    LvWinHook *hk = find_win_hook(win);
    int (*orig)(LvANativeWindow *, LvANativeWindowBuffer *) = hk ? hk->orig_qb_dep : NULL;
    lv_probe(LV_PROBE_QUEUE_BUFFER_LEGACY, __builtin_return_address(0), (const void *)orig);
    int ret = orig ? orig(win, buf) : 0;
    if (ret == 0) {
        forward_buffer(buf);
    }
    return ret;
}

static bool is_addr_perm(const void *ptr, size_t size, u32 perm_mask) {
    MemoryInfo mi = {0};
    u32 pi = 0;
    Result rc = lv_svc_query_memory(&mi, &pi, (u64)ptr);
    if (R_FAILED(rc)) return false;
    u64 end = mi.addr + mi.size;
    return ((mi.perm & perm_mask) == perm_mask) && ((u64)ptr >= mi.addr) && ((u64)ptr + size <= end);
}

static LvANativeWindow *find_anative_window(void *ptr) {
    if (!ptr || !is_addr_perm(ptr, 0x40u, 1u)) return NULL;
    for (u32 off = 0; off <= 0x38u; off += 4u) {
        LvANativeWindow *cand = (LvANativeWindow *)((u8 *)ptr + off);
        if (is_addr_perm(cand, sizeof(LvANativeWindow), 3u) &&
            (u32)cand->common.magic == LV_NATIVE_WINDOW_MAGIC) {
            return cand;
        }
    }
    void **ptrs = (void **)ptr;
    for (int i = 0; i < 4; i++) {
        void *sub = ptrs[i];
        if (sub && is_addr_perm(sub, 0x40u, 1u)) {
            for (u32 off = 0; off <= 0x38u; off += 4u) {
                LvANativeWindow *cand = (LvANativeWindow *)((u8 *)sub + off);
                if (is_addr_perm(cand, sizeof(LvANativeWindow), 3u) &&
                    (u32)cand->common.magic == LV_NATIVE_WINDOW_MAGIC) {
                    return cand;
                }
            }
        }
    }
    return NULL;
}

static void trace_hex_tag(bool *once, const char *prefix, u32 val) {
    if (__atomic_exchange_n(once, true, __ATOMIC_RELAXED)) return;
    char msg[64];
    char *p = append_str(msg, msg + sizeof(msg), prefix);
    p = append_hex32(p, msg + sizeof(msg), val);
    lvcap_send_trace(msg);
}

static void attach_native_window(void *ptr) {
    if (!ptr) return;
    LvANativeWindow *win = find_anative_window(ptr);
    if (is_addr_perm(ptr, sizeof(u64), Perm_R)) {
        u64 header = 0;
        memcpy(&header, ptr, sizeof(header));
        lv_probe(LV_PROBE_WINDOW_LAYOUT, (void *)(uintptr_t)header, win);
    }
    if (!win) {
        if (!g_logged_nw) {
            g_logged_nw = true;
            char msg[96];
            char *p = append_str(msg, msg + sizeof(msg), "LVPROD NW ");
            if (is_addr_perm(ptr, 16u, 1u)) {
                const u32 *w = (const u32 *)ptr;
                for (int i = 0; i < 4; i++) {
                    if (i) p = append_str(p, msg + sizeof(msg), " ");
                    p = append_hex32(p, msg + sizeof(msg), w[i]);
                }
            } else {
                p = append_str(p, msg + sizeof(msg), "UNREAD");
            }
            lvcap_send_trace(msg);
        }
        return;
    }

    lv_mutex_lock(&g_win_lock);
    LvWinHook *slot = find_win_hook(win);
    if (!slot) {
        for (int i = 0; i < LV_MAX_WIN_SLOTS; i++) {
            if (!g_win_hooks[i].win) {
                slot = &g_win_hooks[i];
                break;
            }
        }
        if (!slot) slot = &g_win_hooks[0];
        slot->win = win;
        slot->orig_qb = NULL;
        slot->orig_qb_dep = NULL;
    }

    if (win->queueBuffer && win->queueBuffer != hook_queueBuffer &&
        is_addr_perm((const void *)win->queueBuffer, sizeof(u32), Perm_Rx)) {
        slot->orig_qb = win->queueBuffer;
        win->queueBuffer = hook_queueBuffer;
    }
    if (win->queueBuffer_DEPRECATED && win->queueBuffer_DEPRECATED != hook_queueBuffer_dep &&
        is_addr_perm((const void *)win->queueBuffer_DEPRECATED, sizeof(u32), Perm_Rx)) {
        slot->orig_qb_dep = win->queueBuffer_DEPRECATED;
        win->queueBuffer_DEPRECATED = hook_queueBuffer_dep;
    }
    bool hooked_any = (win->queueBuffer == hook_queueBuffer ||
                       win->queueBuffer_DEPRECATED == hook_queueBuffer_dep);
    lv_mutex_unlock(&g_win_lock);

    if (!g_logged_nw) {
        g_logged_nw = true;
        if (hooked_any) lv_stage(9); else lvcap_send_trace("LVPROD NO QB");
    }
}

static Result (*orig_GetNativeWindow)(void **outWin, void *layer) = NULL;
static Result (*orig_GetNativeWindow_c)(void **outWin, const void *layer) = NULL;
static void *(*orig_eglCreateWindowSurface)(void *dpy, void *cfg, void *win, const int *attrib) = NULL;
static Result (*orig_CreateLayer2)(void **outLayer, void *display) = NULL;
static Result (*orig_CreateLayer4)(void **outLayer, void *display, int w, int h) = NULL;
static Result (*orig_CreateLayer6)(void **outLayer, void *display, int w, int h, int x, int y) = NULL;
static int (*orig_vkCreateViSurfaceNN)(void *inst, const void *pCreateInfo, const void *pAlloc, void *pSurf) = NULL;

static bool g_traced_gnw = false;
static bool g_traced_gnw_err = false;
static bool g_traced_cl = false;

static Result handle_get_native_window(Result (*orig_fn)(void **, void *), void **outWin, void *layer) {
    if (!__atomic_exchange_n(&g_traced_gnw, true, __ATOMIC_RELAXED)) {
        lv_stage(5);
    }
    Result rc = orig_fn ? orig_fn(outWin, layer) : MAKERESULT(Module_Libnx, LibnxError_NotFound);
    if (R_SUCCEEDED(rc) && outWin && *outWin) {
        attach_native_window(*outWin);
    } else {
        trace_hex_tag(&g_traced_gnw_err, "LVPROD GNW rc=", (u32)rc);
    }
    return rc;
}

static Result hook_GetNativeWindow(void **outWin, void *layer) {
    return handle_get_native_window(orig_GetNativeWindow, outWin, layer);
}

static Result hook_GetNativeWindow_c(void **outWin, const void *layer) {
    return handle_get_native_window((Result (*)(void **, void *))orig_GetNativeWindow_c, outWin, (void *)layer);
}

static void *hook_eglCreateWindowSurface(void *dpy, void *cfg, void *win, const int *attrib) {
    lv_probe(LV_PROBE_EGL_SURFACE, __builtin_return_address(0), win);
    attach_native_window(win);
    return orig_eglCreateWindowSurface ? orig_eglCreateWindowSurface(dpy, cfg, win, attrib) : NULL;
}

static void on_create_layer(Result rc, void **outLayer) {
    if (!__atomic_exchange_n(&g_traced_cl, true, __ATOMIC_RELAXED)) {
        lv_stage(4);
    }
    if (R_SUCCEEDED(rc) && outLayer && *outLayer) {
        void *nw = NULL;
        if (orig_GetNativeWindow && R_SUCCEEDED(orig_GetNativeWindow(&nw, *outLayer)) && nw) {
            attach_native_window(nw);
        } else if (orig_GetNativeWindow_c && R_SUCCEEDED(orig_GetNativeWindow_c(&nw, *outLayer)) && nw) {
            attach_native_window(nw);
        }
    }
}

static Result hook_CreateLayer2(void **outLayer, void *display) {
    Result rc = orig_CreateLayer2 ? orig_CreateLayer2(outLayer, display) : MAKERESULT(Module_Libnx, LibnxError_NotFound);
    on_create_layer(rc, outLayer);
    return rc;
}

static Result hook_CreateLayer4(void **outLayer, void *display, int w, int h) {
    Result rc = orig_CreateLayer4 ? orig_CreateLayer4(outLayer, display, w, h) : MAKERESULT(Module_Libnx, LibnxError_NotFound);
    on_create_layer(rc, outLayer);
    return rc;
}

static Result hook_CreateLayer6(void **outLayer, void *display, int w, int h, int x, int y) {
    Result rc = orig_CreateLayer6 ? orig_CreateLayer6(outLayer, display, w, h, x, y) : MAKERESULT(Module_Libnx, LibnxError_NotFound);
    on_create_layer(rc, outLayer);
    return rc;
}

static int hook_vkCreateViSurfaceNN(void *inst, const void *pCreateInfo, const void *pAlloc, void *pSurf) {
    lv_probe(LV_PROBE_VULKAN_SURFACE, __builtin_return_address(0), pCreateInfo);
    if (pCreateInfo && is_addr_perm(pCreateInfo, 32u, 1u)) {
        void *win = *((void *const *)((const u8 *)pCreateInfo + 24));
        if (win) attach_native_window(win);
    }
    return orig_vkCreateViSurfaceNN ? orig_vkCreateViSurfaceNN(inst, pCreateInfo, pAlloc, pSurf) : -1;
}

static bool is_aarch64_pc_rel(u32 w) {
    if ((w & 0x1F000000u) == 0x10000000u) return true; /* adr / adrp */
    if ((w & 0x7C000000u) == 0x14000000u) return true; /* b / bl */
    if ((w & 0x7E000000u) == 0x54000000u) return true; /* b.cond */
    if ((w & 0x7E000000u) == 0x34000000u) return true; /* cbz / cbnz */
    if ((w & 0x7E000000u) == 0x36000000u) return true; /* tbz / tbnz */
    if ((w & 0x3B000000u) == 0x18000000u) return true; /* ldr literal */
    return false;
}

static bool lv_streq(const char *a, const char *b) {
    if (!a || !b) return false;
    while (*a && *b) {
        if (*a != *b) return false;
        a++;
        b++;
    }
    return *a == *b;
}

static void *(*orig_nvnBootstrapLoader)(const char *name) = NULL;
static void *(*orig_nvnDeviceGetProcAddress)(void *dev, const char *name) = NULL;
static void (*orig_nvnWindowBuilderSetNativeWindow)(void *builder, void *nativeWindow) = NULL;
static void (*orig_nvnQueuePresentTexture)(void *queue, void *window, int texIdx) = NULL;
static bool (*orig_nvnWindowInitialize)(void *window, const void *builder) = NULL;

static void hook_nvnWindowBuilderSetNativeWindow(void *builder, void *nativeWindow) {
    lv_probe(LV_PROBE_NATIVE_WINDOW, __builtin_return_address(0), nativeWindow);
    lv_stage(8);
    attach_native_window(nativeWindow);
    if (orig_nvnWindowBuilderSetNativeWindow) {
        orig_nvnWindowBuilderSetNativeWindow(builder, nativeWindow);
    }
}

static void hook_nvnQueuePresentTexture(void *queue, void *window, int texIdx) {
    lv_probe(LV_PROBE_PRESENT, __builtin_return_address(0), (const void *)orig_nvnQueuePresentTexture);
    lv_stage(12);
    if (orig_nvnQueuePresentTexture) {
        orig_nvnQueuePresentTexture(queue, window, texIdx);
        LvShmBlock *blk = __atomic_load_n(&g_shm, __ATOMIC_ACQUIRE);
        if (blk) __atomic_add_fetch(&blk->present_total, 1u, __ATOMIC_RELAXED);
    }
}

static bool hook_nvnWindowInitialize(void *window, const void *builder) {
    lv_probe(LV_PROBE_WINDOW_INITIALIZE, __builtin_return_address(0), builder);
    return orig_nvnWindowInitialize(window, builder);
}

static void *hook_nvnDeviceGetProcAddress(void *dev, const char *name) {
    lv_probe(LV_PROBE_RESOLVER, __builtin_return_address(0), (const void *)orig_nvnDeviceGetProcAddress);
    lv_stage(7);
    void *fn = orig_nvnDeviceGetProcAddress ? orig_nvnDeviceGetProcAddress(dev, name) : NULL;
    if (lv_streq(name, "nvnWindowBuilderSetNativeWindow")) {
        lv_probe(LV_PROBE_RESOLVE_NATIVE_WINDOW, __builtin_return_address(0), fn);
        if (fn && fn != (void *)hook_nvnWindowBuilderSetNativeWindow) {
            orig_nvnWindowBuilderSetNativeWindow = (void (*)(void *, void *))fn;
            return (void *)hook_nvnWindowBuilderSetNativeWindow;
        }
    } else if (lv_streq(name, "nvnQueuePresentTexture")) {
        lv_probe(LV_PROBE_RESOLVE_PRESENT, __builtin_return_address(0), fn);
        if (fn && fn != (void *)hook_nvnQueuePresentTexture) {
            orig_nvnQueuePresentTexture = (void (*)(void *, void *, int))fn;
            return (void *)hook_nvnQueuePresentTexture;
        }
    } else if (lv_streq(name, "nvnWindowInitialize")) {
        lv_probe(LV_PROBE_RESOLVE_WINDOW_INITIALIZE, __builtin_return_address(0), fn);
        if (fn && fn != (void *)hook_nvnWindowInitialize) {
            orig_nvnWindowInitialize = (bool (*)(void *, const void *))fn;
            return (void *)hook_nvnWindowInitialize;
        }
    }
    return fn;
}

static void *hook_nvnBootstrapLoader(const char *name) {
    lv_stage(6);
    bool device_resolver = lv_streq(name, "nvnDeviceGetProcAddress");
    if (device_resolver) {
        lv_probe(LV_PROBE_BOOTSTRAP, __builtin_return_address(0), (const void *)orig_nvnBootstrapLoader);
    }
    void *fn = orig_nvnBootstrapLoader ? orig_nvnBootstrapLoader(name) : NULL;
    if (device_resolver) {
        lv_probe(LV_PROBE_BOOTSTRAP_RESULT, __builtin_return_address(0), fn);
        if (fn && fn != (void *)hook_nvnDeviceGetProcAddress) {
            orig_nvnDeviceGetProcAddress = (void *(*)(void *, const char *))fn;
            return (void *)hook_nvnDeviceGetProcAddress;
        }
    }
    return fn;
}

static void (*orig_SleepThread)(s64 ns) = NULL;

static void hook_SleepThread(s64 ns) {
    lv_stage(11);
    if (orig_SleepThread) {
        orig_SleepThread(ns);
    }
}

static void (*orig_nnMain)(void) = NULL;
static void hook_nnMain(void) { lv_stage(1); if (orig_nnMain) orig_nnMain(); }
static void (*orig_viInitialize)(void) = NULL;
static void hook_viInitialize(void) { lv_stage(2); if (orig_viInitialize) orig_viInitialize(); }
static Result (*orig_OpenDefaultDisplay)(void **outDisplay) = NULL;
static Result hook_OpenDefaultDisplay(void **outDisplay) {
    lv_stage(3);
    return orig_OpenDefaultDisplay ? orig_OpenDefaultDisplay(outDisplay) : MAKERESULT(Module_Libnx, LibnxError_NotFound);
}

static bool code_matches(const void *address, const u32 *expected, size_t count) {
    const volatile u32 *actual = address;
    for (size_t i = 0; i < count; ++i) {
        if (actual[i] != expected[i]) return false;
    }
    return true;
}

static void *install_inline_hook(void *raw_fn, void *hook_fn, u32 tramp_dst[10], const char *tag) {
    if (!raw_fn || !is_addr_perm(raw_fn, 16u, Perm_Rx)) return NULL;
    for (int hop = 0; hop < 2; hop++) {
        u32 w0 = 0;
        memcpy(&w0, raw_fn, sizeof(w0));
        if ((w0 & 0xFC000000u) != 0x14000000u) break;
        u32 imm26 = w0 & 0x03FFFFFFu;
        s32 simm = (imm26 & (1u << 25)) ? (s32)(imm26 | ~0x03FFFFFFu) : (s32)imm26;
        void *next_fn = (u8 *)raw_fn + ((s64)simm * 4);
        if (!is_addr_perm(next_fn, 16u, Perm_Rx)) break;
        SaltySDCore_printf("LiteViewProducer: %s follow B %p -> %p\n", tag, raw_fn, next_fn);
        raw_fn = next_fn;
    }
    u32 insn[4];
    memcpy(insn, raw_fn, sizeof(insn));
    SaltySDCore_printf("LiteViewProducer: %s %p insns=%08X %08X %08X %08X\n",
                       tag, raw_fn, insn[0], insn[1], insn[2], insn[3]);

    u32 tramp[10];
    memset(tramp, 0, sizeof(tramp));
    memcpy(tramp, insn, sizeof(insn));

    bool has_adrp = false;
    for (int i = 0; i < 4; i++) {
        u32 w = insn[i];
        if ((w & 0x9F000000u) == 0x90000000u) {
            if (has_adrp) {
                SaltySDCore_printf("LiteViewProducer: %s multiple adrp, skipping inline\n", tag);
                return NULL;
            }
            has_adrp = true;
            u32 rd = w & 0x1Fu;
            u32 immhi = (w >> 5) & 0x7FFFFu;
            u32 immlo = (w >> 29) & 0x3u;
            u32 imm21 = (immhi << 2) | immlo;
            s32 simm = (imm21 & (1u << 20)) ? (s32)(imm21 | ~0x1FFFFFu) : (s32)imm21;
            u64 target_page = (((u64)(uintptr_t)raw_fn + (u64)i * 4u) & ~0xFFFULL) + (u64)((s64)simm * 4096);
            tramp[i] = 0x58000000u | ((u32)(8 - i) << 5) | rd;
            memcpy(&tramp[8], &target_page, sizeof(target_page));
        } else if (is_aarch64_pc_rel(w)) {
            SaltySDCore_printf("LiteViewProducer: %s prologue pc-rel, skipping inline\n", tag);
            return NULL;
        }
    }

    tramp[4] = 0x58000050u; /* ldr x16, #8 */
    tramp[5] = 0xD61F0200u; /* br x16 */
    u64 ret_addr = (u64)((u8 *)raw_fn + 16);
    memcpy(&tramp[6], &ret_addr, sizeof(ret_addr));

    Result rc = SaltySD_Memcpy((uintptr_t)tramp_dst, (uintptr_t)tramp, sizeof(tramp));
    if (R_FAILED(rc) || !code_matches(tramp_dst, tramp, sizeof(tramp) / sizeof(tramp[0]))) {
        SaltySDCore_printf("LiteViewProducer: %s trampoline write or readback failed rc=%08X\n", tag, rc);
        return NULL;
    }
    lv_flush_icache(tramp_dst, sizeof(tramp));

    u32 patch[4];
    patch[0] = 0x58000050u; /* ldr x16, #8 */
    patch[1] = 0xD61F0200u; /* br x16 */
    u64 hook_addr = (u64)(uintptr_t)hook_fn;
    memcpy(&patch[2], &hook_addr, sizeof(hook_addr));

    rc = SaltySD_Memcpy((uintptr_t)raw_fn, (uintptr_t)patch, sizeof(patch));
    if (R_FAILED(rc) || !code_matches(raw_fn, patch, sizeof(patch) / sizeof(patch[0]))) {
        if (!code_matches(raw_fn, insn, sizeof(insn) / sizeof(insn[0]))) {
            Result restore = SaltySD_Memcpy((uintptr_t)raw_fn, (uintptr_t)insn, sizeof(insn));
            lv_flush_icache(raw_fn, sizeof(insn));
            SaltySDCore_printf("LiteViewProducer: %s restore rc=%08X verified=%d\n", tag, restore,
                              code_matches(raw_fn, insn, sizeof(insn) / sizeof(insn[0])));
        }
        SaltySDCore_printf("LiteViewProducer: %s patch write or readback failed rc=%08X\n", tag, rc);
        return NULL;
    }
    lv_flush_icache(raw_fn, sizeof(patch));
    u32 chk[4];
    memcpy(chk, raw_fn, sizeof(chk));
    SaltySDCore_printf("LiteViewProducer: %s verify=%08X %08X %08X %08X\n",
                       tag, chk[0], chk[1], chk[2], chk[3]);
    SaltySDCore_printf("LiteViewProducer: %s inline hooked rc=%08X\n", tag, rc);
    return (void *)tramp_dst;
}

static void *install_hook(const char *sym, void *hook_fn) {
    void *orig = SaltySDCore_FindSymbolBuiltin(sym);
    if (orig) {
        SaltySDCore_ReplaceImport(sym, hook_fn);
    }
    return orig;
}

static void *find_nx_fps_bootstrap(void) {
    /* Released 64-bit SaltyNX 1.9.3 core. Check the mapped wrapper bytes
       before using its private entry point. Other builds keep the SDK hook. */
    static const u32 wrapper[] = {
        0xA9BD7BFD, 0x900000C1, 0x912F6021, 0x910003FD,
        0xB0000102, 0xF9448442, 0xF9000BF3, 0xAA0003F3,
        0xF90017E1, 0xD63F0040, 0xF94017E1, 0x340000E0,
    };
    uintptr_t core_base = (uintptr_t)SaltySDCore_printf - 0x99D0u;
    const u32 *entry = (const u32 *)(core_base + 0x12B0u);
    if ((core_base & 0xFFFu) || !is_addr_perm(entry, sizeof(wrapper), Perm_Rx)) return NULL;
    return code_matches(entry, wrapper, sizeof(wrapper) / sizeof(wrapper[0])) ? (void *)entry : NULL;
}

int main(int argc, char **argv) {
    (void)argc;
    (void)argv;

    g_nonce = (u32)lv_read_cntpct();
    lv_shm_init();

    const char *sym_nw = "_ZN2nn2vi15GetNativeWindowEPPvPNS0_5LayerE";
    void *raw_gnw = SaltySDCore_FindSymbolBuiltin(sym_nw);
    orig_GetNativeWindow = raw_gnw ? (Result (*)(void **, void *))install_inline_hook(raw_gnw, (void *)hook_GetNativeWindow, lv_tramp_gnw, "gnw") : NULL;
    if (orig_GetNativeWindow) {
        SaltySDCore_ReplaceImport(sym_nw, (void *)hook_GetNativeWindow);
    } else {
        orig_GetNativeWindow = (Result (*)(void **, void *))install_hook(sym_nw, (void *)hook_GetNativeWindow);
    }

    const char *sym_nvn = "nvnBootstrapLoader";
    void *raw_nvn = SaltySDCore_FindSymbolBuiltin(sym_nvn);
    void *nx_fps_bootstrap = raw_nvn ? find_nx_fps_bootstrap() : NULL;
    SaltySDCore_printf("LiteViewProducer: nvn binding run=%08X SDK=%p NX-FPS=%p\n",
                       g_nonce, raw_nvn, nx_fps_bootstrap);
    if (nx_fps_bootstrap) {
        /* NX-FPS still owns the game's bootstrap import. Registering it here
           too makes SaltyNX 1.9.3 apply the same relocation delta twice. */
        orig_nvnBootstrapLoader = (void *(*)(const char *))install_inline_hook(
            nx_fps_bootstrap, (void *)hook_nvnBootstrapLoader, lv_tramp_nvn, "nx-fps-bootstrap");
    }
    if (!orig_nvnBootstrapLoader && raw_nvn) {
        orig_nvnBootstrapLoader = (void *(*)(const char *))install_inline_hook(raw_nvn, (void *)hook_nvnBootstrapLoader, lv_tramp_nvn, "nvn");
    }

    orig_GetNativeWindow_c      = (Result (*)(void **, const void *))install_hook("_ZN2nn2vi15GetNativeWindowEPPvPKNS0_5LayerE", (void *)hook_GetNativeWindow_c);
    orig_eglCreateWindowSurface = (void *(*)(void *, void *, void *, const int *))install_hook("eglCreateWindowSurface", (void *)hook_eglCreateWindowSurface);

    const char *sym_cl2 = "_ZN2nn2vi11CreateLayerEPPNS0_5LayerEPNS0_7DisplayE";
    void *raw_cl2 = SaltySDCore_FindSymbolBuiltin(sym_cl2);
    orig_CreateLayer2 = raw_cl2 ? (Result (*)(void **, void *))install_inline_hook(raw_cl2, (void *)hook_CreateLayer2, lv_tramp_cl, "cl2") : NULL;
    if (orig_CreateLayer2) {
        SaltySDCore_ReplaceImport(sym_cl2, (void *)hook_CreateLayer2);
    } else {
        orig_CreateLayer2 = (Result (*)(void **, void *))install_hook(sym_cl2, (void *)hook_CreateLayer2);
    }

    const char *sym_cl4 = "_ZN2nn2vi11CreateLayerEPPNS0_5LayerEPNS0_7DisplayEii";
    void *raw_cl4 = SaltySDCore_FindSymbolBuiltin(sym_cl4);
    orig_CreateLayer4 = raw_cl4 ? (Result (*)(void **, void *, int, int))install_inline_hook(raw_cl4, (void *)hook_CreateLayer4, lv_tramp_cl4, "cl4") : NULL;
    if (orig_CreateLayer4) {
        SaltySDCore_ReplaceImport(sym_cl4, (void *)hook_CreateLayer4);
    } else {
        orig_CreateLayer4 = (Result (*)(void **, void *, int, int))install_hook(sym_cl4, (void *)hook_CreateLayer4);
    }

    orig_CreateLayer6           = (Result (*)(void **, void *, int, int, int, int))install_hook("_ZN2nn2vi11CreateLayerEPPNS0_5LayerEPNS0_7DisplayEiiii", (void *)hook_CreateLayer6);
    orig_vkCreateViSurfaceNN    = (int (*)(void *, const void *, const void *, void *))install_hook("vkCreateViSurfaceNN", (void *)hook_vkCreateViSurfaceNN);

    void *raw_slp = SaltySDCore_FindSymbolBuiltin("_ZN2nn2os11SleepThreadENS_8TimeSpanE");
    orig_SleepThread = raw_slp ? (void (*)(s64))install_inline_hook(raw_slp, (void *)hook_SleepThread, lv_tramp_slp, "slp") : NULL;

    void *raw_main = SaltySDCore_FindSymbolBuiltin("nnMain");
    orig_nnMain = raw_main ? (void (*)(void))install_inline_hook(raw_main, (void *)hook_nnMain, lv_tramp_main, "nnMain") : NULL;
    void *raw_vii = SaltySDCore_FindSymbolBuiltin("_ZN2nn2vi10InitializeEv");
    orig_viInitialize = raw_vii ? (void (*)(void))install_inline_hook(raw_vii, (void *)hook_viInitialize, lv_tramp_vii, "vii") : NULL;
    void *raw_dsp = SaltySDCore_FindSymbolBuiltin("_ZN2nn2vi18OpenDefaultDisplayEPPNS0_7DisplayE");
    orig_OpenDefaultDisplay = raw_dsp ? (Result (*)(void **))install_inline_hook(raw_dsp, (void *)hook_OpenDefaultDisplay, lv_tramp_dsp, "dsp") : NULL;

    SaltySDCore_printf("LiteViewProducer: loaded run=%08X (nw=%p nvn=%p nwc=%p egl=%p cl=%p/%p/%p vk=%p slp=%p main=%p vii=%p dsp=%p)\n",
                       g_nonce,
                       orig_GetNativeWindow, orig_nvnBootstrapLoader,
                       orig_GetNativeWindow_c, orig_eglCreateWindowSurface,
                       orig_CreateLayer2, orig_CreateLayer4, orig_CreateLayer6,
                       orig_vkCreateViSurfaceNN, orig_SleepThread,
                       orig_nnMain, orig_viInitialize, orig_OpenDefaultDisplay);
    lv_stage(0);
    lv_probe(LV_PROBE_START, raw_nvn, (const void *)orig_nvnBootstrapLoader);
    return 0;
}
