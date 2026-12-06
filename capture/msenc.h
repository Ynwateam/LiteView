#pragma once
#include <switch.h>
#include <stdbool.h>
#include <stdint.h>

typedef struct {
    Result      rc;
    const char *stage;
    const char *nv_service;
    uint32_t    magic_used;
    uint32_t    clock_hz;
    uint32_t    elapsed_us;
    uint32_t    error_status;
    uint32_t    ucode_error;
    uint32_t    bitstream_bytes;
    uint32_t    total_bits;
    uint32_t    bs_nonzero;
    uint16_t    intra_mb_count;
    uint32_t    status_words[8];
    uint8_t     head[16];
} LvMsencProbe;

typedef enum {
    LV_MSENC_MODE_QPFIFO    = 0,
    LV_MSENC_MODE_SLC_FLUSH = 1,
    LV_MSENC_MODE_SLC0_MB   = 2,
} LvMsencProbeMode;

Result lv_msenc_probe_mode(uint32_t width, uint32_t height, LvMsencProbeMode mode, LvMsencProbe *out);
Result lv_msenc_probe_encode(uint32_t width, uint32_t height, LvMsencProbe *out);

typedef struct LvNvenc LvNvenc;

typedef struct {
    const char *stage;
    uint64_t system_free;
    uint64_t process_free;
    uint32_t heap_bytes;
} LvNvencInitReport;

#define LV_NVENC_WORKSPACE_BYTES 0x100000u

LvNvenc *lv_nvenc_open(uint32_t width, uint32_t height, uint32_t qp, Result *out_rc);
LvNvenc *lv_nvenc_open_ex(uint32_t width, uint32_t height, uint32_t bitrate_mbps,
                          bool fast_intra, bool shared_nv, Result *out_rc);
/* A page-aligned workspace persists until lv_nvenc_close. The shared NVIDIA
   service, fence service and nvmap must already be initialized. */
LvNvenc *lv_nvenc_open_workspace(uint32_t width, uint32_t height, uint32_t bitrate_mbps,
                                 void *workspace, LvNvencInitReport *report, Result *out_rc);
LvNvenc *lv_nvenc_open_capture(uint32_t width, uint32_t height, uint32_t bitrate_mbps,
                               void *workspace, uint32_t capture_bytes, void **capture,
                               LvNvencInitReport *report, Result *out_rc);
void lv_nvenc_close(LvNvenc *enc);
void *lv_nvenc_input_ptr(LvNvenc *enc, uint32_t *out_y_bytes, uint32_t *out_total_bytes);
NvMap *lv_nvenc_input_nvmap(LvNvenc *enc, uint32_t *out_pitch, uint32_t *out_uv_off,
                            uint32_t *out_enc_w, uint32_t *out_enc_h);
Result lv_nvenc_set_bitrate(LvNvenc *enc, uint32_t bitrate_mbps);
void lv_nvenc_force_idr(LvNvenc *enc);
bool lv_nvenc_will_idr(const LvNvenc *enc);
void lv_nvenc_get_sps_pps(const LvNvenc *enc, const uint8_t **sps, uint32_t *sps_len,
                          const uint8_t **pps, uint32_t *pps_len);
uint32_t lv_nvenc_clock_hz(const LvNvenc *enc);
Result lv_nvenc_encode_idr(LvNvenc *enc, uint8_t *out_au, uint32_t out_cap,
                           uint32_t *out_len, uint32_t *out_us);
Result lv_nvenc_encode_idr_avcc(LvNvenc *enc, uint8_t *out_avcc, uint32_t out_cap,
                                uint32_t *out_len, uint32_t *out_us);
Result lv_nvenc_encode_avcc(LvNvenc *enc, uint8_t *out_avcc, uint32_t out_cap,
                            uint32_t *out_len, uint32_t *out_us, bool *out_is_idr);
