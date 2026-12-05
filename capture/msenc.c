#include "msenc.h"
#include "msenc_drv.h"
#include "bitrate.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum {
    LV_NVENC_CLASS_ID               = 0x21,
    LV_NVENC_SET_APP_ID             = 0x200,
    LV_NVENC_EXECUTE                = 0x300,
    LV_NVENC_SET_IN_REF_PIC0_LUMA   = 0x400,
    LV_NVENC_SET_IN_REF_PIC0_CHROMA = 0x440,
    LV_NVENC_SET_CTRL_PARAMS        = 0x700,
    LV_NVENC_SET_PIC_INDEX          = 0x704,
    LV_NVENC_SET_IN_RCDATA          = 0x70C,
    LV_NVENC_SET_PIC_SETUP          = 0x710,
    LV_NVENC_SET_CEAHINTS           = 0x714,
    LV_NVENC_SET_ENC_STATUS         = 0x718,
    LV_NVENC_SET_BITSTREAM          = 0x71C,
    LV_NVENC_SET_IOHISTORY          = 0x720,
    LV_NVENC_SET_IO_RCPROC          = 0x724,
    LV_NVENC_SET_IN_COLOC           = 0x728,
    LV_NVENC_SET_OUT_COLOC          = 0x72C,
    LV_NVENC_SET_OUT_REF_Y          = 0x730,
    LV_NVENC_SET_IN_CUR_Y           = 0x734,
    LV_NVENC_SET_IN_MEPRED          = 0x738,
    LV_NVENC_SET_OUT_MEPRED         = 0x73C,
    LV_NVENC_SET_IN_CUR_UV          = 0x740,
    LV_NVENC_SET_OUT_REF_UV         = 0x74C,
    LV_NVENC_SET_IN_PART            = 0x750,

    LV_THI_INCR_SYNCPT        = 0x00,
    LV_THI_METHOD0            = 0x40,

    LV_MSENC_OFF_SETUP        = 0x000,
    LV_MSENC_OFF_SLICE        = 0x200,
    LV_MSENC_OFF_ME           = 0x280,
    LV_MSENC_OFF_MD           = 0x340,
    LV_MSENC_OFF_QUANT        = 0x3C0,
    LV_MSENC_OFF_STATUS       = 0x500,
    LV_MSENC_OFF_CMDBUF       = 0x600,
    LV_MSENC_CTRL_BYTES       = 0x1000,
    LV_MSENC_NVMAP_ALIGN      = 0x10000,
};

extern u32 __nx_nv_service_type;

static inline uint32_t align_up(uint32_t v, uint32_t a) {
    return (v + a - 1u) & ~(a - 1u);
}

static uint32_t *push_thi_method(uint32_t *w, uint32_t method, uint32_t value) {
    *w++ = (1u << 28) | ((LV_THI_METHOD0 >> 2) << 16) | 2u;
    *w++ = method >> 2;
    *w++ = value;
    return w;
}

typedef struct {
    void    *mem;
    NvMap    map;
    uint32_t iova;
    uint32_t size;
    bool     borrowed;
} LvMsencBuf;

static Result map_msenc_mem(uint32_t channel, void *mem, uint32_t size, bool borrowed,
                            NvKind kind, LvMsencBuf *buf) {
    memset(buf, 0, sizeof(*buf));
    memset(mem, 0, size);
    armDCacheClean(mem, size);

    Result rc = nvMapCreate(&buf->map, mem, size, LV_MSENC_NVMAP_ALIGN, kind, true);
    if (R_SUCCEEDED(rc)) {
        nvioctl_command_buffer_map m = { .handle = nvMapGetHandle(&buf->map) };
        rc = nvioctlChannel_MapCommandBuffer(channel, &m, 1, false);
        if (R_SUCCEEDED(rc)) buf->iova = m.iova;
    }
    if (R_FAILED(rc)) {
        if (buf->map.has_init) nvMapClose(&buf->map);
        memset(buf, 0, sizeof(*buf));
        return rc;
    }
    buf->mem = mem;
    buf->size = size;
    buf->borrowed = borrowed;
    return 0;
}

static Result alloc_msenc_buf(uint32_t channel, uint32_t bytes, NvKind kind, LvMsencBuf *buf) {
    memset(buf, 0, sizeof(*buf));
    uint32_t size = align_up(bytes, 4096u);
    void *mem = aligned_alloc(4096u, size);
    if (!mem) return MAKERESULT(Module_Libnx, LibnxError_OutOfMemory);
    Result rc = map_msenc_mem(channel, mem, size, false, kind, buf);
    if (R_FAILED(rc)) free(mem);
    return rc;
}

static Result alloc_msenc_buf_from(uint32_t channel, uint8_t **cursor, uint8_t *end,
                                   uint32_t bytes, NvKind kind, LvMsencBuf *buf) {
    memset(buf, 0, sizeof(*buf));
    uint32_t size = align_up(bytes, LV_MSENC_NVMAP_ALIGN);
    if (!cursor || !*cursor || (size_t)(end - *cursor) < size) {
        return MAKERESULT(Module_Libnx, LibnxError_OutOfMemory);
    }
    void *mem = *cursor;
    *cursor += size;
    return map_msenc_mem(channel, mem, size, true, kind, buf);
}

static void free_msenc_buf(uint32_t channel, LvMsencBuf *buf) {
    if (!buf) return;
    if (buf->iova && channel && buf->map.has_init) {
        nvioctl_command_buffer_map m = { .handle = nvMapGetHandle(&buf->map), .iova = buf->iova };
        nvioctlChannel_UnmapCommandBuffer(channel, &m, 1, false);
    }
    if (buf->map.has_init) nvMapClose(&buf->map);
    if (!buf->borrowed) free(buf->mem);
    memset(buf, 0, sizeof(*buf));
}

static Result open_msenc_with_fallback(uint32_t *channel_out, const char **svc_out, const char **stage_out) {
    static const struct {
        u32         type;
        const char *name;
    } candidates[] = {
        { (u32)NvServiceType_Auto,        "auto"    },
        { (u32)NvServiceType_Application, "nvdrv"   },
        { (u32)NvServiceType_System,      "nvdrv:s" },
        { (u32)NvServiceType_Factory,     "nvdrv:t" },
    };

    Result best_rc = 0;
    const char *best_svc = candidates[0].name;
    const char *best_stage = "nvInit";
    bool have_open_err = false;

    for (size_t i = 0; i < sizeof(candidates) / sizeof(candidates[0]); i++) {
        __nx_nv_service_type = candidates[i].type;
        const char *st = "nvInit";
        Result rc = nvInitialize();
        if (R_SUCCEEDED(rc)) {
            st = "nvFence";
            rc = nvFenceInit();
            if (R_FAILED(rc)) nvExit();
        }
        if (R_SUCCEEDED(rc)) {
            st = "nvMapInit";
            rc = nvMapInit();
            if (R_FAILED(rc)) {
                nvFenceExit();
                nvExit();
            }
        }
        if (R_SUCCEEDED(rc)) {
            st = "msencOpen";
            uint32_t ch = 0;
            rc = nvOpen(&ch, "/dev/nvhost-msenc");
            if (R_SUCCEEDED(rc)) {
                *channel_out = ch;
                *svc_out = candidates[i].name;
                *stage_out = st;
                return 0;
            }
            if (!have_open_err) {
                best_rc = rc;
                best_svc = candidates[i].name;
                best_stage = st;
                have_open_err = true;
            }
            nvMapExit();
            nvFenceExit();
            nvExit();
        } else if (!have_open_err && i == 0) {
            best_rc = rc;
            best_svc = candidates[i].name;
            best_stage = st;
        }
    }

    __nx_nv_service_type = (u32)NvServiceType_Auto;
    *svc_out = best_svc;
    *stage_out = best_stage;
    return best_rc;
}

typedef struct {
    uint8_t  buf[128];
    uint32_t bit_pos;
} LvBitWriter;

static void bw_put_bit(LvBitWriter *bw, uint32_t b) {
    uint32_t byte_idx = bw->bit_pos >> 3;
    uint32_t bit_idx = 7u - (bw->bit_pos & 7u);
    if (byte_idx < sizeof(bw->buf)) {
        if (b & 1u) bw->buf[byte_idx] |= (uint8_t)(1u << bit_idx);
        else        bw->buf[byte_idx] &= (uint8_t)~(1u << bit_idx);
    }
    bw->bit_pos++;
}

static void bw_put_bits(LvBitWriter *bw, uint32_t n, uint32_t val) {
    for (uint32_t i = 0; i < n; i++) {
        bw_put_bit(bw, (val >> (n - 1u - i)) & 1u);
    }
}

static void bw_put_ue(LvBitWriter *bw, uint32_t v) {
    uint32_t code = v + 1u;
    uint32_t bits = 0;
    for (uint32_t t = code; t > 0; t >>= 1) bits++;
    for (uint32_t i = 1; i < bits; i++) bw_put_bit(bw, 0);
    bw_put_bits(bw, bits, code);
}

static void bw_put_se(LvBitWriter *bw, int32_t v) {
    uint32_t mapped = (v > 0) ? (uint32_t)(2 * v - 1) : (uint32_t)(-2 * v);
    bw_put_ue(bw, mapped);
}

static uint32_t bw_emit_nal(LvBitWriter *bw, uint8_t nal_header, uint8_t *out, uint32_t cap) {
    bw_put_bit(bw, 1u);
    while (bw->bit_pos & 7u) bw_put_bit(bw, 0u);
    uint32_t rbsp_len = bw->bit_pos >> 3;
    uint32_t pos = 0;
    if (pos + 5u > cap) return 0;
    out[pos++] = 0; out[pos++] = 0; out[pos++] = 0; out[pos++] = 1;
    out[pos++] = nal_header;
    uint32_t zeros = 0;
    for (uint32_t i = 0; i < rbsp_len; i++) {
        uint8_t b = bw->buf[i];
        if (zeros == 2u && b <= 3u) {
            if (pos >= cap) return 0;
            out[pos++] = 3u;
            zeros = 0;
        }
        if (pos >= cap) return 0;
        out[pos++] = b;
        zeros = (b == 0) ? (zeros + 1u) : 0u;
    }
    return pos;
}

static uint32_t build_sps_pps_ex(uint32_t width, uint32_t height, uint32_t enc_w, uint32_t enc_h,
                                 uint32_t level_idc,
                                 uint8_t *out, uint32_t cap,
                                 uint8_t *raw_sps, uint32_t raw_sps_cap, uint32_t *raw_sps_len,
                                 uint8_t *raw_pps, uint32_t raw_pps_cap, uint32_t *raw_pps_len) {
    uint32_t crop_right = (enc_w > width) ? ((enc_w - width) / 2u) : 0u;
    uint32_t crop_bottom = (enc_h > height) ? ((enc_h - height) / 2u) : 0u;
    uint32_t cropping = (crop_right || crop_bottom) ? 1u : 0u;

    LvBitWriter s = {0};
    bw_put_bits(&s, 8, 100u); /* High */
    bw_put_bits(&s, 8, 0u);
    bw_put_bits(&s, 8, level_idc);
    bw_put_ue(&s, 0u);        /* seq_parameter_set_id */
    bw_put_ue(&s, 1u);        /* chroma_format_idc = 4:2:0 */
    bw_put_ue(&s, 0u);        /* bit_depth_luma_minus8 */
    bw_put_ue(&s, 0u);        /* bit_depth_chroma_minus8 */
    bw_put_bit(&s, 0u);       /* qpprime_y_zero_transform_bypass_flag */
    bw_put_bit(&s, 0u);       /* seq_scaling_matrix_present_flag */
    bw_put_ue(&s, 0u);        /* log2_max_frame_num_minus4 = 0 */
    bw_put_ue(&s, 2u);        /* pic_order_cnt_type = 2 */
    bw_put_ue(&s, 1u);        /* max_num_ref_frames = 1 */
    bw_put_bit(&s, 0u);       /* gaps_in_frame_num_value_allowed_flag */
    bw_put_ue(&s, (enc_w / 16u) - 1u);
    bw_put_ue(&s, (enc_h / 16u) - 1u);
    bw_put_bit(&s, 1u);       /* frame_mbs_only_flag */
    bw_put_bit(&s, 1u);       /* direct_8x8_inference_flag */
    bw_put_bit(&s, cropping);
    if (cropping) {
        bw_put_ue(&s, 0u);
        bw_put_ue(&s, crop_right);
        bw_put_ue(&s, 0u);
        bw_put_ue(&s, crop_bottom);
    }
    bw_put_bit(&s, 1u);       /* vui_parameters_present_flag */
    bw_put_bit(&s, 0u);       /* aspect_ratio_info_present_flag */
    bw_put_bit(&s, 0u);       /* overscan_info_present_flag */
    bw_put_bit(&s, 1u);       /* video_signal_type_present_flag */
    bw_put_bits(&s, 3, 5u);   /* video_format = Unspecified */
    bw_put_bit(&s, 1u);       /* video_full_range_flag = full BT.709 */
    bw_put_bit(&s, 1u);       /* colour_description_present_flag */
    bw_put_bits(&s, 8, 1u);   /* colour_primaries = BT.709 */
    bw_put_bits(&s, 8, 1u);   /* transfer_characteristics = BT.709 */
    bw_put_bits(&s, 8, 1u);   /* matrix_coefficients = BT.709 */
    bw_put_bit(&s, 0u);       /* chroma_loc_info_present_flag */
    bw_put_bit(&s, 1u);       /* timing_info_present_flag */
    bw_put_bits(&s, 32, 1u);  /* num_units_in_tick */
    bw_put_bits(&s, 32, 120u);/* time_scale (2 * 60 fps) */
    bw_put_bit(&s, 1u);       /* fixed_frame_rate_flag */
    bw_put_bit(&s, 0u);       /* nal_hrd_parameters_present_flag */
    bw_put_bit(&s, 0u);       /* vcl_hrd_parameters_present_flag */
    bw_put_bit(&s, 0u);       /* pic_struct_present_flag */
    bw_put_bit(&s, 0u);       /* bitstream_restriction_flag */

    uint32_t sps_len = bw_emit_nal(&s, 0x67u, out, cap);
    if (!sps_len) return 0;

    LvBitWriter p = {0};
    bw_put_ue(&p, 0u);        /* pic_parameter_set_id = 0 */
    bw_put_ue(&p, 0u);        /* seq_parameter_set_id = 0 */
    bw_put_bit(&p, 1u);       /* entropy_coding_mode_flag = CABAC */
    bw_put_bit(&p, 0u);       /* bottom_field_pic_order_in_frame_present_flag */
    bw_put_ue(&p, 0u);        /* num_slice_groups_minus1 */
    bw_put_ue(&p, 0u);        /* num_ref_idx_l0_default_active_minus1 */
    bw_put_ue(&p, 0u);        /* num_ref_idx_l1_default_active_minus1 */
    bw_put_bit(&p, 0u);       /* weighted_pred_flag */
    bw_put_bits(&p, 2, 0u);   /* weighted_bipred_idc */
    bw_put_se(&p, 0);         /* pic_init_qp_minus26 */
    bw_put_se(&p, 0);         /* pic_init_qs_minus26 */
    bw_put_se(&p, 0);         /* chroma_qp_index_offset */
    bw_put_bit(&p, 1u);       /* deblocking_filter_control_present_flag */
    bw_put_bit(&p, 0u);       /* constrained_intra_pred_flag */
    bw_put_bit(&p, 0u);       /* redundant_pic_cnt_present_flag */
    bw_put_bit(&p, 1u);       /* transform_8x8_mode_flag */
    bw_put_bit(&p, 0u);       /* pic_scaling_matrix_present_flag */
    bw_put_se(&p, 0);         /* second_chroma_qp_index_offset */
    uint32_t pps_len = bw_emit_nal(&p, 0x68u, out + sps_len, cap - sps_len);
    if (!pps_len) return 0;

    if (raw_sps && raw_sps_len) {
        uint32_t rlen = (sps_len > 4u) ? (sps_len - 4u) : 0u;
        if (rlen > raw_sps_cap) return 0;
        memcpy(raw_sps, out + 4u, rlen);
        *raw_sps_len = rlen;
    }
    if (raw_pps && raw_pps_len) {
        uint32_t rlen = (pps_len > 4u) ? (pps_len - 4u) : 0u;
        if (rlen > raw_pps_cap) return 0;
        memcpy(raw_pps, out + sps_len + 4u, rlen);
        *raw_pps_len = rlen;
    }
    return sps_len + pps_len;
}

static uint32_t prepare_enc_ctrl(uint32_t enc_w, uint32_t enc_h, uint32_t aligned_w, uint32_t nv12_uv_off,
                                 uint32_t num_mb, uint32_t qp, uint32_t bitrate_mbps,
                                 bool split_uv, bool is_ref, bool is_idr, bool fast_intra,
                                 bool bl_in, bool tiled_in, uint32_t pic_index, uint32_t idr_pic_id,
                                 uint32_t frame_num, uint32_t poc_lsb, uint32_t syncpt,
                                 const LvMsencBuf *ctrl, const LvMsencBuf *in_pic,
                                 const LvMsencBuf *in_recon, const LvMsencBuf *in_coloc,
                                 const LvMsencBuf *out_recon, const LvMsencBuf *hist,
                                 const LvMsencBuf *out_coloc, const LvMsencBuf *aux,
                                 const LvMsencBuf *bs) {
    memset(ctrl->mem, 0, ctrl->size);

    nvenc_h264_drv_pic_setup_s *setup = (nvenc_h264_drv_pic_setup_s *)((uint8_t *)ctrl->mem + LV_MSENC_OFF_SETUP);
    nvenc_h264_slice_control_s *slice = (nvenc_h264_slice_control_s *)((uint8_t *)ctrl->mem + LV_MSENC_OFF_SLICE);
    nvenc_h264_me_control_s    *me    = (nvenc_h264_me_control_s *)((uint8_t *)ctrl->mem + LV_MSENC_OFF_ME);
    nvenc_h264_md_control_s    *md    = (nvenc_h264_md_control_s *)((uint8_t *)ctrl->mem + LV_MSENC_OFF_MD);
    nvenc_h264_quant_control_s *quant = (nvenc_h264_quant_control_s *)((uint8_t *)ctrl->mem + LV_MSENC_OFF_QUANT);

    setup->magic = 0xD0B70006u; /* NV_NVENC_5_0 (T210) */
    setup->input_cfg.frame_width_minus1    = (uint16_t)(enc_w - 1u);
    setup->input_cfg.frame_height_minus1   = (uint16_t)(enc_h - 1u);
    setup->input_cfg.sfc_pitch             = (uint16_t)aligned_w;
    setup->input_cfg.sfc_pitch_chroma      = (uint16_t)aligned_w;
    setup->input_cfg.chroma_top_frm_offset = split_uv ? 0u : (nv12_uv_off >> 8);
    setup->input_cfg.block_height          = bl_in ? 16u : 0u;
    setup->input_cfg.tiled_16x16           = tiled_in ? 1u : 0u;
    setup->input_cfg.memory_mode           = 0;

    setup->outputpic_cfg.frame_width_minus1    = (uint16_t)(enc_w - 1u);
    setup->outputpic_cfg.frame_height_minus1   = (uint16_t)(enc_h - 1u);
    setup->outputpic_cfg.sfc_pitch             = (uint16_t)aligned_w;
    setup->outputpic_cfg.sfc_pitch_chroma      = (uint16_t)aligned_w;
    setup->outputpic_cfg.chroma_top_frm_offset = nv12_uv_off >> 8;
    setup->outputpic_cfg.block_height          = 0;
    setup->outputpic_cfg.tiled_16x16           = 1;
    setup->refpic_cfg = setup->outputpic_cfg;

    setup->sps_data.profile_idc                       = 100; /* High */
    setup->sps_data.level_idc                         = lv_h264_level(bitrate_mbps);
    setup->sps_data.chroma_format_idc                 = 1;   /* 4:2:0 */
    setup->sps_data.pic_order_cnt_type                = 2;
    setup->sps_data.frame_mbs_only                    = 1;

    setup->pps_data.entropy_coding_mode_flag               = 1; /* CABAC */
    setup->pps_data.deblocking_filter_control_present_flag = 1;
    setup->pps_data.transform_8x8_mode_flag                = 1;

    setup->rate_control.QP[0] = (uint8_t)qp;
    setup->rate_control.QP[1] = (uint8_t)qp;
    setup->rate_control.QP[2] = (uint8_t)qp;
    setup->rate_control.minQP[0] = setup->rate_control.minQP[1] = setup->rate_control.minQP[2] = 10;
    setup->rate_control.maxQP[0] = setup->rate_control.maxQP[1] = setup->rate_control.maxQP[2] = 51;
    setup->rate_control.maxQPD = 51;
    setup->rate_control.baseQPD = (uint8_t)qp;
    setup->rate_control.framerate = 60;
    setup->rate_control.gop_length = 120;
    setup->rate_control.buffersize = bs->size;
    setup->rate_control.nal_cpb_size = (int)(bs->size * 8u);
    setup->rate_control.vcl_cpb_size = (int)(bs->size * 8u);
    uint32_t bps = lv_bitrate_clamp(bitrate_mbps ? bitrate_mbps : LV_BITRATE_DEFAULT_MBPS) * 1000000u;
    setup->rate_control.nal_bitrate = bps;
    setup->rate_control.vcl_bitrate = bps;

    bool p_frame = (!is_idr && in_recon != NULL && in_coloc != NULL);
    memset(setup->pic_control.l0, -1, sizeof(setup->pic_control.l0));
    memset(setup->pic_control.l1, -1, sizeof(setup->pic_control.l1));
    if (p_frame) {
        setup->pic_control.l0[0] = 0;
        setup->pic_control.temp_dist_l0[0] = 2;
    }
    setup->pic_control.frame_num = (uint16_t)(p_frame ? (frame_num & 0xFu) : 0u);
    setup->pic_control.pic_order_cnt_lsb = (uint16_t)(p_frame ? (poc_lsb & 0xFFFFu) : 0u);
    setup->pic_control.idr_pic_id = (uint16_t)idr_pic_id;
    setup->pic_control.pic_type = p_frame ? 0u : 3u; /* 0 = P, 3 = IDR */
    setup->pic_control.ref_pic_flag = is_ref ? 1u : 0u;
    setup->pic_control.slice_mode = 1;
    setup->pic_control.e4byteStartCode = 1;
    setup->pic_control.max_slice_size = bs->size;
    setup->pic_control.max_byte_count_before_resid_zero = bs->size;
    setup->pic_control.hist_buf_size = hist->size;
    setup->pic_control.bitstream_buf_size = bs->size;
    setup->pic_control.slice_control_offset = LV_MSENC_OFF_SLICE;
    setup->pic_control.me_control_offset    = LV_MSENC_OFF_ME;
    setup->pic_control.md_control_offset    = LV_MSENC_OFF_MD;
    setup->pic_control.q_control_offset     = LV_MSENC_OFF_QUANT;
    setup->gpTimer_timeout_val = 0xFFFFFFFFu;

    slice->num_mb = num_mb;
    slice->qp_avr = qp;
    slice->qp_slice_min = 10;
    slice->qp_slice_max = 51;
    slice->force_intra = p_frame ? 0u : 1u;

    me->me_only_mode = 0;
    me->me_predictor_mode = 0;
    me->refinement_mode = 1;
    me->lambda_mode = 1;
    me->const_lambda = 32; /* 4.0 in U8.3 */
    me->refine_on_search_enable = p_frame ? 1u : 0u;
    me->mbc_mb_size = 64;
    me->hint_type0 = 0;
    me->hint_type1 = 1;
    me->hint_type2 = 2;
    me->hint_type3 = 3;
    me->hint_type4 = 4;
    if (p_frame) {
        me->predsrc.self_spatial_stamp_l0 = 0;
        me->predsrc.self_spatial_explicit = 1;
        me->predsrc.self_spatial_search   = 1;
        me->predsrc.self_spatial_refine   = 1;
        me->predsrc.self_spatial_enable   = 1;

        me->predsrc.const_mv_stamp_l0     = 0;
        me->predsrc.const_mv_explicit     = 1;
        me->predsrc.const_mv_search       = 1;
        me->predsrc.const_mv_refine       = 1;
        me->predsrc.const_mv_enable       = 1;

        me->shape0.bitmask[0] = 0x7C381800u;
        me->shape0.bitmask[1] = 0x0018387Cu;
    }

    md->force_ipcm                    = 0;
    md->intra_luma4x4_mode_enable     = 0x1FFu;
    md->intra_luma8x8_mode_enable     = 0x1FFu;
    md->intra_luma16x16_mode_enable   = 0xFu;
    md->intra_chroma_mode_enable      = 0xFu;
    if (p_frame) {
        md->l0_part_16x16_enable      = 1;
        md->l0_part_16x8_enable       = 1;
        md->l0_part_8x16_enable       = 1;
        md->l0_part_8x8_enable        = 1;
        md->pskip_enable              = 1;
        md->mv_cost_enable            = 1;
        md->mv_cost_predictor_control = 1;
    }
    md->early_intra_mode_control      = 3;
    md->early_intra_mode_type_16x16dc = 0;
    md->early_ip_is_final             = 0;
    md->ip_search_mode                = fast_intra ? 6u : 7u;
    md->priority_ipred_type_ip1       = 4;

    quant->qpp_luma8x8_cost  = 15;
    quant->qpp_luma16x16_cost = 15;
    quant->qpp_chroma_cost   = 15;

    uint32_t *cmds = (uint32_t *)((uint8_t *)ctrl->mem + LV_MSENC_OFF_CMDBUF);
    uint32_t *w = cmds;
    *w++ = (0u << 28) | ((uint32_t)LV_NVENC_CLASS_ID << 6);
    w = push_thi_method(w, LV_NVENC_SET_APP_ID, 1u); /* NVENC_H264 */
    w = push_thi_method(w, LV_NVENC_SET_CTRL_PARAMS, 3u | (1u << 8) | (1u << 9) | (1u << 17)); /* H264 | FORCE_OUTPIC | FORCE_OUTCOL | SLICE_FLUSH */
    w = push_thi_method(w, LV_NVENC_SET_PIC_INDEX, pic_index);
    w = push_thi_method(w, LV_NVENC_SET_IN_RCDATA, (aux->iova + 0x00000u) >> 8);
    w = push_thi_method(w, LV_NVENC_SET_PIC_SETUP, (ctrl->iova + LV_MSENC_OFF_SETUP) >> 8);
    w = push_thi_method(w, LV_NVENC_SET_CEAHINTS, (aux->iova + 0x04000u) >> 8);
    w = push_thi_method(w, LV_NVENC_SET_ENC_STATUS, (ctrl->iova + LV_MSENC_OFF_STATUS) >> 8);
    w = push_thi_method(w, LV_NVENC_SET_BITSTREAM, bs->iova >> 8);
    w = push_thi_method(w, LV_NVENC_SET_IOHISTORY, hist->iova >> 8);
    w = push_thi_method(w, LV_NVENC_SET_IO_RCPROC, (aux->iova + 0x08000u) >> 8);
    w = push_thi_method(w, LV_NVENC_SET_IN_MEPRED, (aux->iova + 0x10000u) >> 8);
    w = push_thi_method(w, LV_NVENC_SET_OUT_MEPRED, (aux->iova + 0x20000u) >> 8);
    w = push_thi_method(w, LV_NVENC_SET_IN_PART, (aux->iova + 0x30000u) >> 8);
    if (p_frame) {
        w = push_thi_method(w, LV_NVENC_SET_IN_REF_PIC0_LUMA, in_recon->iova >> 8);
    }
    if (is_ref && out_recon && out_coloc) {
        w = push_thi_method(w, LV_NVENC_SET_OUT_COLOC, out_coloc->iova >> 8);
        w = push_thi_method(w, LV_NVENC_SET_OUT_REF_Y, out_recon->iova >> 8);
    }
    w = push_thi_method(w, LV_NVENC_SET_IN_CUR_Y, in_pic->iova >> 8);
    if (split_uv) {
        w = push_thi_method(w, LV_NVENC_SET_IN_CUR_UV, (in_pic->iova + nv12_uv_off) >> 8);
    }
    w = push_thi_method(w, LV_NVENC_EXECUTE, 1u << 8);
    *w++ = (2u << 28) | ((LV_THI_INCR_SYNCPT >> 2) << 16) | 1u;
    *w++ = (1u << 8) | (syncpt & 0xFFu);

    armDCacheClean(ctrl->mem, ctrl->size);
    return (uint32_t)(w - cmds);
}

static Result run_single_encode(uint32_t width, uint32_t height, uint32_t aligned_w, uint32_t nv12_uv_off,
                                uint32_t nv12_bytes, uint32_t num_mb,
                                uint32_t hist_bytes, uint32_t coloc_bytes,
                                bool split_uv, bool is_ref, bool bl_in, bool tiled_in,
                                LvMsencProbeMode mode,
                                const char *tag, LvMsencProbe *out) {
    uint32_t channel = 0, syncpt = 0;
    out->stage = "msencOpen";
    Result rc = nvOpen(&channel, "/dev/nvhost-msenc");
    if (R_FAILED(rc)) return rc;

    nvioctlChannel_SetSubmitTimeout(channel, 500);
    rc = nvioctlChannel_SetNvmapFd(channel, nvMapGetFd());
    if (R_SUCCEEDED(rc)) rc = nvioctlChannel_GetSyncpt(channel, 0, &syncpt);

    LvMsencBuf ctrl = {0}, in_pic = {0}, recon = {0}, hist = {0}, coloc = {0}, aux = {0}, bs = {0};
    if (R_SUCCEEDED(rc)) rc = alloc_msenc_buf(channel, LV_MSENC_CTRL_BYTES, NvKind_Pitch, &ctrl);
    if (R_SUCCEEDED(rc)) rc = alloc_msenc_buf(channel, nv12_bytes, bl_in ? NvKind_Generic_16BX2 : NvKind_Pitch, &in_pic);
    if (R_SUCCEEDED(rc)) rc = alloc_msenc_buf(channel, nv12_bytes, NvKind_Pitch, &recon);
    if (R_SUCCEEDED(rc)) rc = alloc_msenc_buf(channel, hist_bytes < 0x40000u ? 0x40000u : hist_bytes, NvKind_Pitch, &hist);
    if (R_SUCCEEDED(rc)) rc = alloc_msenc_buf(channel, coloc_bytes, NvKind_Pitch, &coloc);
    if (R_SUCCEEDED(rc)) rc = alloc_msenc_buf(channel, 0x40000u, NvKind_Pitch, &aux);
    if (R_SUCCEEDED(rc)) rc = alloc_msenc_buf(channel, 0x200000u, NvKind_Pitch, &bs);

    if (R_SUCCEEDED(rc)) {
        (void)mode;
        uint32_t enc_w = align_up(width, 16u);
        uint32_t enc_h = align_up(height, 16u);
        uint8_t *in_bytes = (uint8_t *)in_pic.mem;
        for (uint32_t i = 0; i < nv12_uv_off; i++) {
            in_bytes[i] = (uint8_t)(((i * 131u) ^ (i >> 7)) & 0xFFu);
        }
        memset(in_bytes + nv12_uv_off, 0x80, nv12_bytes - nv12_uv_off);
        armDCacheClean(in_pic.mem, in_pic.size);
        memset(bs.mem, 0, 256);
        armDCacheClean(bs.mem, 256);

        out->magic_used = 0xD0B70006u; /* NV_NVENC_5_0 (T210) */
        uint32_t words = prepare_enc_ctrl(enc_w, enc_h, aligned_w, nv12_uv_off, num_mb, 22u, 20u,
                                          split_uv, is_ref, true, false, bl_in, tiled_in,
                                          0x42u, 0u, 0u, 0u, syncpt,
                                          &ctrl, &in_pic, NULL, NULL,
                                          &recon, &hist, &coloc, &aux, &bs);
        nvioctl_cmdbuf cb = {
            .mem    = nvMapGetHandle(&ctrl.map),
            .offset = LV_MSENC_OFF_CMDBUF,
            .words  = words,
        };
        nvioctl_syncpt_incr incr = {
            .syncpt_id = syncpt, .syncpt_incrs = 1,
        };
        NvFence fence = {0};
        uint64_t t0 = armGetSystemTick();
        out->stage = tag;
        rc = nvioctlChannel_Submit(channel, &cb, 1, NULL, NULL, 0, &incr, 1, &fence, 1);
        if (R_SUCCEEDED(rc)) rc = nvFenceWait(&fence, 500000);
        else out->stage = "submit";
        uint64_t t1 = armGetSystemTick();
        out->elapsed_us = (uint32_t)(armTicksToNs(t1 - t0) / 1000ULL);
        if (R_SUCCEEDED(rc)) out->stage = "ok";

        armDCacheFlush(ctrl.mem, ctrl.size);
        armDCacheFlush(bs.mem, bs.size);
        const nvenc_enc_status_s *st = (const nvenc_enc_status_s *)((const uint8_t *)ctrl.mem + LV_MSENC_OFF_STATUS);
        memcpy(out->status_words, st, sizeof(out->status_words));
        out->error_status = st->error_status;
        out->ucode_error = st->ucode_error_status;
        out->bitstream_bytes = st->last_valid_byte_offset;
        out->total_bits = st->total_bit_count;
        out->intra_mb_count = st->intra_mb_count;
        const uint8_t *bs_bytes = (const uint8_t *)bs.mem;
        uint32_t nz = bs.size;
        while (nz > 0 && bs_bytes[nz - 1u] == 0) nz--;
        out->bs_nonzero = nz;
        memcpy(out->head, bs.mem, sizeof(out->head));
        if (nz > 0) {
            FILE *df = fopen("sdmc:/switch/LiteViewCapture/nvenc_dump.h264", "wb");
            if (df) {
                fwrite(bs.mem, 1, nz, df);
                fclose(df);
            }
        }
    }

    free_msenc_buf(channel, &bs);
    free_msenc_buf(channel, &aux);
    free_msenc_buf(channel, &coloc);
    free_msenc_buf(channel, &hist);
    free_msenc_buf(channel, &recon);
    free_msenc_buf(channel, &in_pic);
    free_msenc_buf(channel, &ctrl);
    nvClose(channel);
    return rc;
}

static Result run_probe_session(uint32_t width, uint32_t height,
                                  LvMsencProbeMode mode, bool is_ref,
                                  const char *tag, LvMsencProbe *out) {
    if (!out || !width || !height || width > 1920 || height > 1080) {
        return MAKERESULT(Module_Libnx, LibnxError_BadInput);
    }
    memset(out, 0, sizeof(*out));
    out->stage = "nvInit";
    out->nv_service = "auto";

    uint32_t probe_ch = 0;
    Result rc = open_msenc_with_fallback(&probe_ch, &out->nv_service, &out->stage);
    if (R_FAILED(rc)) {
        out->rc = rc;
        return rc;
    }
    nvClose(probe_ch);

    MmuRequest mmu_req = {0}, mmu_req2 = {0};
    bool mmu_ok = false, mmu_ok2 = false;
    if (R_SUCCEEDED(mmuInitialize())) {
        if (R_SUCCEEDED(mmuRequestInitialize(&mmu_req, MmuModuleId_Nvenc, 0, true))) {
            mmu_ok = true;
            mmuRequestSetAndWait(&mmu_req, 537600000u, -1);
            mmuRequestGet(&mmu_req, &out->clock_hz);
        }
        if (R_SUCCEEDED(mmuRequestInitialize(&mmu_req2, (MmuModuleId)6, 0, true))) {
            mmu_ok2 = true;
            mmuRequestSetAndWait(&mmu_req2, 537600000u, -1);
            if (!out->clock_hz) mmuRequestGet(&mmu_req2, &out->clock_hz);
        }
    }

    uint32_t aligned_w = align_up(width, 256u);
    uint32_t aligned_h = align_up(height, 128u);
    uint32_t chroma_h = align_up((height + 1u) / 2u, 128u);
    uint32_t nv12_uv_off = align_up(aligned_w * aligned_h, 256u);
    uint32_t nv12_bytes = nv12_uv_off + aligned_w * chroma_h;
    uint32_t num_mb = ((width + 15u) / 16u) * ((height + 15u) / 16u);
    uint32_t hist_bytes = align_up((((width + 15u) / 16u) + 16u) * 224u, 4096u);
    uint32_t coloc_bytes = align_up(num_mb * 64u, 4096u);

    LvMsencProbe res = *out;
    rc = run_single_encode(width, height, aligned_w, nv12_uv_off, nv12_bytes,
                           num_mb, hist_bytes, coloc_bytes,
                           true, is_ref, true, false,
                           mode, tag, &res);
    *out = res;

    if (mmu_ok2) mmuRequestFinalize(&mmu_req2);
    if (mmu_ok) mmuRequestFinalize(&mmu_req);
    mmuExit();
    nvMapExit();
    nvFenceExit();
    nvExit();
    __nx_nv_service_type = (u32)NvServiceType_Auto;

    out->rc = rc;
    return rc;
}

Result lv_msenc_probe_mode(uint32_t width, uint32_t height, LvMsencProbeMode mode, LvMsencProbe *out) {
    switch (mode) {
    case LV_MSENC_MODE_QPFIFO:
        return run_probe_session(width, height, mode, true, "cabacRef", out);
    case LV_MSENC_MODE_SLC_FLUSH:
        return run_probe_session(width, height, mode, false, "cabacNoRef", out);
    case LV_MSENC_MODE_SLC0_MB:
        return run_probe_session(1920u, 1080u, mode, true, "cabac1080", out);
    default:
        return MAKERESULT(Module_Libnx, LibnxError_BadInput);
    }
}

Result lv_msenc_probe_encode(uint32_t width, uint32_t height, LvMsencProbe *out) {
    return lv_msenc_probe_mode(width, height, LV_MSENC_MODE_QPFIFO, out);
}

struct LvNvenc {
    uint32_t   channel;
    uint32_t   syncpt;
    uint32_t   width;
    uint32_t   height;
    uint32_t   enc_w;
    uint32_t   enc_h;
    uint32_t   aligned_w;
    uint32_t   nv12_uv_off;
    uint32_t   nv12_bytes;
    uint32_t   num_mb;
    uint32_t   clock_hz;
    uint32_t   frame_idx;
    uint32_t   gop_len;
    uint32_t   gop_pos;
    uint32_t   idr_id;
    uint32_t   frame_num;
    uint32_t   ref_slot;
    bool       have_ref;
    bool       force_idr;
    uint32_t   p_fail_streak;
    bool       all_idr_fallback;
    uint32_t   qp;
    uint32_t   bitrate_mbps;
    uint32_t   est_fps;
    uint64_t   rc_win_tick;
    uint64_t   rc_win_bytes;
    uint32_t   rc_win_frames;
    bool       fast_intra;
    bool       pure_intra;
    MmuRequest mmu_req;
    MmuRequest mmu_req2;
    bool       mmu_ok;
    bool       mmu_ok2;
    bool       mmu_inited;
    bool       nv_up;
    void      *dyn_heap;
    size_t     dyn_heap_size;
    LvMsencBuf ctrl;
    LvMsencBuf in_pic;
    LvMsencBuf recon[2];
    LvMsencBuf hist;
    LvMsencBuf coloc[2];
    LvMsencBuf aux;
    LvMsencBuf bs;
    uint8_t    sps_pps[128];
    uint32_t   sps_pps_len;
    uint8_t    raw_sps[64];
    uint32_t   raw_sps_len;
    uint8_t    raw_pps[64];
    uint32_t   raw_pps_len;
};

static bool refresh_parameter_sets(LvNvenc *enc, uint32_t level_idc) {
    enc->sps_pps_len = build_sps_pps_ex(enc->width, enc->height, enc->enc_w, enc->enc_h, level_idc,
                                        enc->sps_pps, sizeof(enc->sps_pps),
                                        enc->raw_sps, sizeof(enc->raw_sps), &enc->raw_sps_len,
                                        enc->raw_pps, sizeof(enc->raw_pps), &enc->raw_pps_len);
    return enc->sps_pps_len && enc->raw_sps_len && enc->raw_pps_len;
}

static Result check_system_memory(size_t bytes, LvNvencInitReport *report) {
    // Leave room for Horizon applets (pool_partition = 1).
    const uint64_t system_reserve = 0x1000000u;
    report->stage = "system_query";
    uint64_t total = 0, used = 0;
    Result rc = svcGetSystemInfo(&total, SystemInfoType_TotalPhysicalMemorySize,
                                 INVALID_HANDLE, PhysicalMemorySystemInfo_Applet);
    if (R_FAILED(rc)) return rc;
    rc = svcGetSystemInfo(&used, SystemInfoType_UsedPhysicalMemorySize,
                          INVALID_HANDLE, PhysicalMemorySystemInfo_Applet);
    if (R_FAILED(rc)) return rc;
    report->system_free = used <= total ? total - used : 0;
    if (report->system_free < bytes + system_reserve) {
        report->stage = "system_reserve";
        return MAKERESULT(Module_Libnx, LibnxError_OutOfMemory);
    }

    report->stage = "process_query";
    uint64_t limit_handle = 0;
    rc = svcGetInfo(&limit_handle, InfoType_ResourceLimit, INVALID_HANDLE, 0);
    if (R_FAILED(rc)) return rc;
    if (!limit_handle) return MAKERESULT(Module_Libnx, LibnxError_NotInitialized);
    Handle limiter = (Handle)limit_handle;
    int64_t limit = 0, current = 0;
    rc = svcGetResourceLimitLimitValue(&limit, limiter, LimitableResource_Memory);
    if (R_SUCCEEDED(rc)) rc = svcGetResourceLimitCurrentValue(&current, limiter, LimitableResource_Memory);
    svcCloseHandle(limiter);
    if (R_FAILED(rc)) return rc;
    report->process_free = current >= 0 && current <= limit ? (uint64_t)(limit - current) : 0;
    // The System reserve is for other services. Only the heap is charged here.
    if (report->process_free < bytes) {
        report->stage = "process_limit";
        return MAKERESULT(Module_Libnx, LibnxError_OutOfMemory);
    }
    return 0;
}

static LvNvenc *nvenc_open_internal(uint32_t width, uint32_t height, uint32_t qp,
                                    uint32_t bitrate_mbps, bool pure_intra,
                                    bool fast_intra, bool shared_nv, void *workspace,
                                    uint32_t capture_bytes, void **capture,
                                    LvNvencInitReport *report, Result *out_rc) {
    LvNvencInitReport local;
    if (!report) report = &local;
    *report = (LvNvencInitReport){.stage = "dimensions", .system_free = UINT64_MAX, .process_free = UINT64_MAX};
    Result rc = MAKERESULT(Module_Libnx, LibnxError_BadInput);
    if (!width || !height || width > 1920u || height > 1080u) {
        if (out_rc) *out_rc = rc;
        return NULL;
    }
    if (workspace && ((uintptr_t)workspace & 0xFFFu)) {
        report->stage = "workspace_alignment";
        if (out_rc) *out_rc = rc;
        return NULL;
    }

    report->stage = "encoder_alloc";
    LvNvenc *enc = calloc(1, sizeof(*enc));
    if (!enc) {
        if (out_rc) *out_rc = MAKERESULT(Module_Libnx, LibnxError_OutOfMemory);
        return NULL;
    }

    enc->width = width;
    enc->height = height;
    enc->enc_w = align_up(width, 16u);
    enc->enc_h = align_up(height, 16u);
    enc->qp = (qp >= 4u && qp <= 51u) ? qp : 24u;
    enc->bitrate_mbps = bitrate_mbps ? lv_bitrate_clamp(bitrate_mbps) : LV_BITRATE_DEFAULT_MBPS;
    enc->est_fps = 60u;
    enc->gop_len = 120u;
    enc->force_idr = true;
    enc->pure_intra = pure_intra;
    enc->fast_intra = fast_intra;

    report->stage = "msenc_open";
    if (shared_nv) {
        rc = nvOpen(&enc->channel, "/dev/nvhost-msenc");
        if (R_FAILED(rc)) {
            free(enc);
            if (out_rc) *out_rc = rc;
            return NULL;
        }
        enc->nv_up = false;
    } else {
        const char *svc = "auto", *stage = "nvInit";
        rc = open_msenc_with_fallback(&enc->channel, &svc, &stage);
        if (R_FAILED(rc)) {
            free(enc);
            if (out_rc) *out_rc = rc;
            return NULL;
        }
        enc->nv_up = true;
    }

    if (R_SUCCEEDED(mmuInitialize())) {
        const uint32_t target_hz = (enc->enc_w > 1280u || enc->enc_h > 720u) ? 716800000u : 537600000u;
        enc->mmu_inited = true;
        if (R_SUCCEEDED(mmuRequestInitialize(&enc->mmu_req, MmuModuleId_Nvenc, 0, true))) {
            enc->mmu_ok = true;
            mmuRequestSetAndWait(&enc->mmu_req, target_hz, -1);
            mmuRequestGet(&enc->mmu_req, &enc->clock_hz);
        }
        if (R_SUCCEEDED(mmuRequestInitialize(&enc->mmu_req2, (MmuModuleId)6, 0, true))) {
            enc->mmu_ok2 = true;
            mmuRequestSetAndWait(&enc->mmu_req2, target_hz, -1);
            if (!enc->clock_hz) mmuRequestGet(&enc->mmu_req2, &enc->clock_hz);
        }
    }

    enc->aligned_w   = align_up(enc->enc_w, 256u);
    uint32_t al_h    = align_up(enc->enc_h, 128u);
    uint32_t ch_h    = align_up((enc->enc_h + 1u) / 2u, 128u);
    enc->nv12_uv_off = align_up(enc->aligned_w * al_h, 256u);
    enc->nv12_bytes  = enc->nv12_uv_off + enc->aligned_w * ch_h;
    enc->num_mb      = (enc->enc_w / 16u) * (enc->enc_h / 16u);
    uint32_t hist_b  = align_up(((enc->enc_w / 16u) + 16u) * 224u, 4096u);
    if (hist_b < 0x40000u) hist_b = 0x40000u;
    uint32_t coloc_b = align_up(enc->num_mb * 64u, 4096u);
    uint32_t bs_size = pure_intra ? 0x100000u : 0x200000u;

    nvioctlChannel_SetSubmitTimeout(enc->channel, 200);
    report->stage = "msenc_nvmap_fd";
    rc = nvioctlChannel_SetNvmapFd(enc->channel, nvMapGetFd());
    if (R_SUCCEEDED(rc)) {
        report->stage = "msenc_syncpoint";
        rc = nvioctlChannel_GetSyncpt(enc->channel, 0, &enc->syncpt);
    }

    if (R_SUCCEEDED(rc) && pure_intra) {
        const uint32_t need = align_up(enc->nv12_bytes, LV_MSENC_NVMAP_ALIGN) * 3u +
                              align_up(hist_b, LV_MSENC_NVMAP_ALIGN) +
                              align_up(coloc_b, LV_MSENC_NVMAP_ALIGN) * 2u + 0x40000u;
        const uint32_t encoder_bytes = need + (workspace ? 0u : LV_MSENC_CTRL_BYTES + bs_size);
        const uint32_t capture_offset = align_up(encoder_bytes, LV_MSENC_NVMAP_ALIGN);
        const uint32_t heap_sz = align_up(capture_bytes ? capture_offset + capture_bytes : encoder_bytes,
                                          0x200000u);
        report->heap_bytes = heap_sz;
        rc = check_system_memory(heap_sz, report);
        if (R_SUCCEEDED(rc)) {
            report->stage = "heap_alloc";
            rc = svcSetHeapSize(&enc->dyn_heap, heap_sz);
        }
        if (R_SUCCEEDED(rc)) {
            enc->dyn_heap_size = heap_sz;
            uint8_t *cur = (uint8_t *)enc->dyn_heap;
            uint8_t *end = cur + heap_sz;
            report->stage = "nvmap_control";
            if (workspace) {
                rc = map_msenc_mem(enc->channel, workspace, LV_MSENC_CTRL_BYTES, true, NvKind_Pitch, &enc->ctrl);
            } else {
                rc = alloc_msenc_buf_from(enc->channel, &cur, end, LV_MSENC_CTRL_BYTES, NvKind_Pitch, &enc->ctrl);
            }
            if (R_SUCCEEDED(rc)) {
                report->stage = "nvmap_nv12";
                rc = alloc_msenc_buf_from(enc->channel, &cur, end, enc->nv12_bytes, NvKind_Generic_16BX2, &enc->in_pic);
            }
            if (R_SUCCEEDED(rc)) {
                report->stage = "nvmap_recon0";
                rc = alloc_msenc_buf_from(enc->channel, &cur, end, enc->nv12_bytes, NvKind_Pitch, &enc->recon[0]);
            }
            if (R_SUCCEEDED(rc)) {
                report->stage = "nvmap_recon1";
                rc = alloc_msenc_buf_from(enc->channel, &cur, end, enc->nv12_bytes, NvKind_Pitch, &enc->recon[1]);
            }
            if (R_SUCCEEDED(rc)) {
                report->stage = "nvmap_history";
                rc = alloc_msenc_buf_from(enc->channel, &cur, end, hist_b, NvKind_Pitch, &enc->hist);
            }
            if (R_SUCCEEDED(rc)) {
                report->stage = "nvmap_coloc0";
                rc = alloc_msenc_buf_from(enc->channel, &cur, end, coloc_b, NvKind_Pitch, &enc->coloc[0]);
            }
            if (R_SUCCEEDED(rc)) {
                report->stage = "nvmap_coloc1";
                rc = alloc_msenc_buf_from(enc->channel, &cur, end, coloc_b, NvKind_Pitch, &enc->coloc[1]);
            }
            if (R_SUCCEEDED(rc)) {
                report->stage = "nvmap_aux";
                rc = alloc_msenc_buf_from(enc->channel, &cur, end, 0x40000u, NvKind_Pitch, &enc->aux);
            }
            if (R_SUCCEEDED(rc)) {
                report->stage = "nvmap_bitstream";
                if (workspace) {
                    const uint32_t offset = LV_MSENC_CTRL_BYTES;
                    rc = map_msenc_mem(enc->channel, (uint8_t *)workspace + offset,
                                       LV_NVENC_WORKSPACE_BYTES - offset, true, NvKind_Pitch, &enc->bs);
                } else {
                    rc = alloc_msenc_buf_from(enc->channel, &cur, end, bs_size, NvKind_Pitch, &enc->bs);
                }
            }
            if (R_SUCCEEDED(rc) && capture_bytes) {
                *capture = (uint8_t *)enc->dyn_heap + capture_offset;
            }
        }
    } else if (R_SUCCEEDED(rc)) {
        rc = alloc_msenc_buf(enc->channel, LV_MSENC_CTRL_BYTES, NvKind_Pitch, &enc->ctrl);
        if (R_SUCCEEDED(rc)) rc = alloc_msenc_buf(enc->channel, enc->nv12_bytes, NvKind_Generic_16BX2, &enc->in_pic);
        if (R_SUCCEEDED(rc)) rc = alloc_msenc_buf(enc->channel, enc->nv12_bytes, NvKind_Pitch, &enc->recon[0]);
        if (R_SUCCEEDED(rc)) rc = alloc_msenc_buf(enc->channel, enc->nv12_bytes, NvKind_Pitch, &enc->recon[1]);
        if (R_SUCCEEDED(rc)) rc = alloc_msenc_buf(enc->channel, hist_b, NvKind_Pitch, &enc->hist);
        if (R_SUCCEEDED(rc)) rc = alloc_msenc_buf(enc->channel, coloc_b, NvKind_Pitch, &enc->coloc[0]);
        if (R_SUCCEEDED(rc)) rc = alloc_msenc_buf(enc->channel, coloc_b, NvKind_Pitch, &enc->coloc[1]);
        if (R_SUCCEEDED(rc)) rc = alloc_msenc_buf(enc->channel, 0x40000u, NvKind_Pitch, &enc->aux);
        if (R_SUCCEEDED(rc)) rc = alloc_msenc_buf(enc->channel, bs_size, NvKind_Pitch, &enc->bs);
    }

    if (R_SUCCEEDED(rc)) {
        report->stage = "sps_pps";
        if (!refresh_parameter_sets(enc, lv_h264_level(enc->bitrate_mbps))) {
            rc = MAKERESULT(Module_Libnx, LibnxError_BadInput);
        }
    }

    if (R_FAILED(rc)) {
        lv_nvenc_close(enc);
        if (out_rc) *out_rc = rc;
        return NULL;
    }

    memset(enc->in_pic.mem, 0x80, enc->nv12_bytes);
    armDCacheClean(enc->in_pic.mem, enc->in_pic.size);
    if (out_rc) *out_rc = 0;
    report->stage = "ready";
    return enc;
}

LvNvenc *lv_nvenc_open(uint32_t width, uint32_t height, uint32_t qp, Result *out_rc) {
    return nvenc_open_internal(width, height, qp, 20u, false, false, false, NULL, 0, NULL, NULL, out_rc);
}

LvNvenc *lv_nvenc_open_ex(uint32_t width, uint32_t height, uint32_t bitrate_mbps,
                          bool fast_intra, bool shared_nv, Result *out_rc) {
    return nvenc_open_internal(width, height, 28u, bitrate_mbps, true, fast_intra, shared_nv, NULL, 0, NULL, NULL, out_rc);
}

LvNvenc *lv_nvenc_open_workspace(uint32_t width, uint32_t height, uint32_t bitrate_mbps,
                                 void *workspace, LvNvencInitReport *report, Result *out_rc) {
    return nvenc_open_internal(width, height, 18u, bitrate_mbps, true, true, true, workspace, 0, NULL, report, out_rc);
}

LvNvenc *lv_nvenc_open_capture(uint32_t width, uint32_t height, uint32_t bitrate_mbps,
                               void *workspace, uint32_t capture_bytes, void **capture,
                               LvNvencInitReport *report, Result *out_rc) {
    if (!capture || !capture_bytes || (capture_bytes & 0xFFFu) || capture_bytes > 0x3000000u) {
        if (out_rc) *out_rc = MAKERESULT(Module_Libnx, LibnxError_BadInput);
        return NULL;
    }
    *capture = NULL;
    return nvenc_open_internal(width, height, 18u, bitrate_mbps, true, true, true, workspace,
                               capture_bytes, capture, report, out_rc);
}

void lv_nvenc_close(LvNvenc *enc) {
    if (!enc) return;
    free_msenc_buf(enc->channel, &enc->bs);
    free_msenc_buf(enc->channel, &enc->aux);
    free_msenc_buf(enc->channel, &enc->coloc[1]);
    free_msenc_buf(enc->channel, &enc->coloc[0]);
    free_msenc_buf(enc->channel, &enc->hist);
    free_msenc_buf(enc->channel, &enc->recon[1]);
    free_msenc_buf(enc->channel, &enc->recon[0]);
    free_msenc_buf(enc->channel, &enc->in_pic);
    free_msenc_buf(enc->channel, &enc->ctrl);
    if (enc->dyn_heap_size > 0) {
        void *dummy = NULL;
        svcSetHeapSize(&dummy, 0);
        enc->dyn_heap = NULL;
        enc->dyn_heap_size = 0;
    }
    if (enc->channel) nvClose(enc->channel);
    if (enc->mmu_ok2) mmuRequestFinalize(&enc->mmu_req2);
    if (enc->mmu_ok) mmuRequestFinalize(&enc->mmu_req);
    if (enc->mmu_inited) mmuExit();
    if (enc->nv_up) {
        nvMapExit();
        nvFenceExit();
        nvExit();
        __nx_nv_service_type = (u32)NvServiceType_Auto;
    }
    free(enc);
}

void *lv_nvenc_input_ptr(LvNvenc *enc, uint32_t *out_y_bytes, uint32_t *out_total_bytes) {
    if (!enc) return NULL;
    if (out_y_bytes) *out_y_bytes = enc->nv12_uv_off;
    if (out_total_bytes) *out_total_bytes = enc->nv12_bytes;
    return enc->in_pic.mem;
}

NvMap *lv_nvenc_input_nvmap(LvNvenc *enc, uint32_t *out_pitch, uint32_t *out_uv_off,
                            uint32_t *out_enc_w, uint32_t *out_enc_h) {
    if (!enc) return NULL;
    if (out_pitch)  *out_pitch  = enc->aligned_w;
    if (out_uv_off) *out_uv_off = enc->nv12_uv_off;
    if (out_enc_w)  *out_enc_w  = enc->enc_w;
    if (out_enc_h)  *out_enc_h  = enc->enc_h;
    return &enc->in_pic.map;
}

Result lv_nvenc_set_bitrate(LvNvenc *enc, uint32_t bitrate_mbps) {
    if (!enc) return MAKERESULT(Module_Libnx, LibnxError_BadInput);
    bitrate_mbps = lv_bitrate_clamp(bitrate_mbps);
    if (enc->bitrate_mbps != bitrate_mbps) {
        uint32_t level = lv_h264_level(bitrate_mbps);
        if (lv_h264_level(enc->bitrate_mbps) != level) {
            if (!refresh_parameter_sets(enc, level)) return MAKERESULT(Module_Libnx, LibnxError_BadInput);
            enc->force_idr = true;
        }
        enc->bitrate_mbps = bitrate_mbps;
        enc->rc_win_tick = 0;
        enc->rc_win_bytes = 0;
        enc->rc_win_frames = 0;
    }
    return 0;
}

void lv_nvenc_force_idr(LvNvenc *enc) {
    if (!enc) return;
    enc->force_idr = true;
}

void lv_nvenc_get_sps_pps(const LvNvenc *enc, const uint8_t **sps, uint32_t *sps_len,
                          const uint8_t **pps, uint32_t *pps_len) {
    if (!enc) return;
    if (sps) *sps = enc->raw_sps;
    if (sps_len) *sps_len = enc->raw_sps_len;
    if (pps) *pps = enc->raw_pps;
    if (pps_len) *pps_len = enc->raw_pps_len;
}

uint32_t lv_nvenc_clock_hz(const LvNvenc *enc) {
    return enc ? enc->clock_hz : 0u;
}

static Result nvenc_submit_frame(LvNvenc *enc, bool is_idr, bool flush_input_cache,
                                 uint32_t *out_bs_len, uint32_t *out_us) {
    if (flush_input_cache) {
        armDCacheClean(enc->in_pic.mem, enc->in_pic.size);
    }
    uint32_t out_slot = enc->ref_slot & 1u;
    uint32_t in_slot  = out_slot ^ 1u;
    bool is_ref = (enc->recon[out_slot].mem != NULL && enc->coloc[out_slot].mem != NULL);
    const LvMsencBuf *in_recon = (!is_idr && enc->have_ref && enc->recon[in_slot].mem != NULL)
                                     ? &enc->recon[in_slot]
                                     : NULL;
    const LvMsencBuf *in_coloc = (!is_idr && enc->have_ref && enc->coloc[in_slot].mem != NULL)
                                     ? &enc->coloc[in_slot]
                                     : NULL;
    uint32_t frame_num = is_idr ? 0u : (enc->frame_num & 0xFu);
    uint32_t poc_lsb   = is_idr ? 0u : ((enc->gop_pos * 2u) & 0xFFFFu);
    uint32_t idr_floor = (enc->enc_w > 1280u) ? 16u : 14u;
    uint32_t frame_qp  = (is_idr && enc->qp < idr_floor) ? idr_floor : enc->qp;

    uint32_t words = prepare_enc_ctrl(enc->enc_w, enc->enc_h, enc->aligned_w, enc->nv12_uv_off,
                                      enc->num_mb, frame_qp, enc->bitrate_mbps,
                                      true, is_ref, is_idr, enc->fast_intra, true, false,
                                      0x42u + enc->frame_idx, enc->idr_id & 0xFFFFu,
                                      frame_num, poc_lsb, enc->syncpt,
                                      &enc->ctrl, &enc->in_pic, in_recon, in_coloc,
                                      is_ref ? &enc->recon[out_slot] : NULL, &enc->hist,
                                      is_ref ? &enc->coloc[out_slot] : NULL, &enc->aux, &enc->bs);

    nvioctl_cmdbuf cb = {
        .mem    = nvMapGetHandle(&enc->ctrl.map),
        .offset = LV_MSENC_OFF_CMDBUF,
        .words  = words,
    };
    nvioctl_syncpt_incr incr = {
        .syncpt_id = enc->syncpt, .syncpt_incrs = 1,
    };
    NvFence fence = {0};

    uint64_t t0 = armGetSystemTick();
    Result rc = nvioctlChannel_Submit(enc->channel, &cb, 1, NULL, NULL, 0, &incr, 1, &fence, 1);
    if (R_SUCCEEDED(rc)) rc = nvFenceWait(&fence, 200000);
    uint64_t t1 = armGetSystemTick();
    if (out_us) *out_us = (uint32_t)(armTicksToNs(t1 - t0) / 1000ULL);
    if (R_FAILED(rc)) return rc;

    armDCacheFlush(enc->ctrl.mem, enc->ctrl.size);
    const nvenc_enc_status_s *st = (const nvenc_enc_status_s *)((const uint8_t *)enc->ctrl.mem + LV_MSENC_OFF_STATUS);
    uint32_t bs_len = st->last_valid_byte_offset;
    if (st->error_status != 2u || bs_len == 0 || bs_len > enc->bs.size) {
        return MAKERESULT(Module_Libnx, LibnxError_IoError);
    }

    uint32_t flush_len = align_up(bs_len, 64u);
    if (flush_len > enc->bs.size) flush_len = enc->bs.size;
    armDCacheFlush(enc->bs.mem, flush_len);

    *out_bs_len = bs_len;
    return 0;
}

Result lv_nvenc_encode_idr(LvNvenc *enc, uint8_t *out_au, uint32_t out_cap,
                           uint32_t *out_len, uint32_t *out_us) {
    if (!enc || !out_au || !out_len || out_cap <= enc->sps_pps_len) {
        return MAKERESULT(Module_Libnx, LibnxError_BadInput);
    }
    uint32_t bs_len = 0;
    Result rc = nvenc_submit_frame(enc, true, true, &bs_len, out_us);
    if (R_FAILED(rc)) return rc;
    if (enc->sps_pps_len + bs_len > out_cap) {
        return MAKERESULT(Module_Libnx, LibnxError_OutOfMemory);
    }

    memcpy(out_au, enc->sps_pps, enc->sps_pps_len);
    memcpy(out_au + enc->sps_pps_len, enc->bs.mem, bs_len);
    *out_len = enc->sps_pps_len + bs_len;
    enc->have_ref = true;
    enc->ref_slot ^= 1u;
    enc->frame_num = 1u;
    enc->gop_pos = 1u;
    enc->idr_id++;
    enc->force_idr = false;
    enc->frame_idx++;
    return 0;
}

static size_t find_annexb_sc(const uint8_t *buf, size_t len, size_t from, size_t *sc_len) {
    size_t i = from;
    while (i + 3u <= len) {
        const uint8_t *z = (const uint8_t *)memchr(buf + i, 0, len - 2u - i);
        if (!z) break;
        size_t p = (size_t)(z - buf);
        if (buf[p + 1u] == 0u) {
            if (buf[p + 2u] == 1u) {
                if (sc_len) *sc_len = 3u;
                return p;
            }
            if (p + 3u < len && buf[p + 2u] == 0u && buf[p + 3u] == 1u) {
                if (sc_len) *sc_len = 4u;
                return p;
            }
        }
        i = p + 1u;
    }
    if (sc_len) *sc_len = 0u;
    return len;
}

Result lv_nvenc_encode_avcc(LvNvenc *enc, uint8_t *out_avcc, uint32_t out_cap,
                            uint32_t *out_len, uint32_t *out_us, bool *out_is_idr) {
    if (!enc || !out_avcc || !out_len) {
        return MAKERESULT(Module_Libnx, LibnxError_BadInput);
    }
    bool want_idr = enc->force_idr || enc->all_idr_fallback || !enc->have_ref || (enc->gop_pos >= enc->gop_len);
    uint32_t bs_len = 0;
    Result rc = nvenc_submit_frame(enc, want_idr, false, &bs_len, out_us);
    if (!want_idr && R_FAILED(rc)) {
        enc->p_fail_streak++;
        if (enc->p_fail_streak >= 3u) enc->all_idr_fallback = true;
        want_idr = true;
        rc = nvenc_submit_frame(enc, true, false, &bs_len, out_us);
    }
    if (R_FAILED(rc)) {
        enc->force_idr = true;
        enc->have_ref = false;
        if (enc->qp < 42u) {
            enc->qp = (enc->qp + 3u > 42u) ? 42u : (enc->qp + 3u);
        }
        return rc;
    }

    const uint8_t *bs = (const uint8_t *)enc->bs.mem;
    uint32_t dst_pos = 0;
    size_t sc_len = 0;
    size_t pos = find_annexb_sc(bs, bs_len, 0, &sc_len);

    if (pos >= bs_len) {
        if (bs_len + 4u > out_cap) {
            enc->force_idr = true;
            if (enc->qp < 42u) {
                enc->qp = (enc->qp + 3u > 42u) ? 42u : (enc->qp + 3u);
            }
            return MAKERESULT(Module_Libnx, LibnxError_OutOfMemory);
        }
        uint32_t be = __builtin_bswap32(bs_len);
        memcpy(out_avcc, &be, 4u);
        memcpy(out_avcc + 4u, bs, bs_len);
        dst_pos = 4u + bs_len;
    } else {
        while (pos < bs_len) {
            size_t nal_start = pos + sc_len;
            size_t next_sc = 0;
            size_t next_pos = find_annexb_sc(bs, bs_len, nal_start, &next_sc);
            size_t nal_len = next_pos - nal_start;
            if (nal_len > 0) {
                u8 ntype = bs[nal_start] & 31u;
                if (ntype == 1u || ntype == 5u || ntype == 6u) {
                    if (dst_pos + 4u + nal_len > out_cap) {
                        enc->force_idr = true;
                        if (enc->qp < 42u) {
                            enc->qp = (enc->qp + 3u > 42u) ? 42u : (enc->qp + 3u);
                        }
                        return MAKERESULT(Module_Libnx, LibnxError_OutOfMemory);
                    }
                    uint32_t be = __builtin_bswap32((uint32_t)nal_len);
                    memcpy(out_avcc + dst_pos, &be, 4u);
                    memcpy(out_avcc + dst_pos + 4u, bs + nal_start, nal_len);
                    dst_pos += (uint32_t)(4u + nal_len);
                }
            }
            pos = next_pos;
            sc_len = next_sc;
        }
    }

    if (dst_pos == 0) {
        enc->force_idr = true;
        enc->have_ref = false;
        return MAKERESULT(Module_Libnx, LibnxError_IoError);
    }

    if (want_idr) {
        if (enc->frame_idx == 0) {
            uint32_t out_slot = enc->ref_slot & 1u;
            if (enc->recon[out_slot].mem) {
                armDCacheFlush(enc->recon[out_slot].mem, enc->recon[out_slot].size);
                const uint8_t *rp = (const uint8_t *)enc->recon[out_slot].mem;
                bool has_uv = false;
                for (uint32_t i = enc->nv12_uv_off; i < enc->nv12_bytes; i += 256u) {
                    if (rp[i] != 0) { has_uv = true; break; }
                }
                if (!has_uv) {
                    enc->all_idr_fallback = true;
                }
            }
        }
        enc->have_ref = true;
        enc->ref_slot ^= 1u;
        enc->frame_num = 1u;
        enc->gop_pos = 1u;
        enc->idr_id++;
        enc->force_idr = false;
        enc->p_fail_streak = 0;
    } else {
        enc->p_fail_streak = 0;
        enc->ref_slot ^= 1u;
        enc->frame_num = (enc->frame_num + 1u) & 0xFu;
        enc->gop_pos++;
    }
    if (out_is_idr) *out_is_idr = want_idr;

    uint64_t now_tick = armGetSystemTick();
    if (!enc->rc_win_tick) {
        enc->rc_win_tick = now_tick;
        enc->rc_win_bytes = 0;
        enc->rc_win_frames = 0;
    }
    enc->rc_win_bytes += dst_pos;
    enc->rc_win_frames++;

    uint32_t fps = (enc->est_fps >= 24u && enc->est_fps <= 60u) ? enc->est_fps : 60u;
    uint32_t target_frame_bytes = (enc->bitrate_mbps * 1000000u) / (8u * fps);
    uint32_t spike_limit = want_idr ? (target_frame_bytes * 3u) : (target_frame_bytes * 2u);
    if (bs_len > spike_limit && enc->qp < 42u) {
        uint32_t step = (bs_len > spike_limit * 2u) ? 3u : 2u;
        enc->qp = (enc->qp + step > 42u) ? 42u : (enc->qp + step);
        enc->rc_win_tick = now_tick;
        enc->rc_win_bytes = 0;
        enc->rc_win_frames = 0;
    } else {
        uint64_t dt_ns = armTicksToNs(now_tick - enc->rc_win_tick);
        if (dt_ns >= 120000000ULL && enc->rc_win_frames >= 4u) {
            uint32_t obs_fps = (uint32_t)(((uint64_t)enc->rc_win_frames * 1000000000ULL) / dt_ns);
            if (obs_fps < 24u) obs_fps = 24u;
            if (obs_fps > 60u) obs_fps = 60u;
            enc->est_fps = obs_fps;

            uint64_t actual_bps = (enc->rc_win_bytes * 8ULL * 1000000000ULL) / dt_ns;
            uint64_t target_bps = (uint64_t)enc->bitrate_mbps * 1000000ULL;
            if (actual_bps > (target_bps * 135ULL) / 100ULL && enc->qp < 42u) {
                enc->qp = (enc->qp + 2u > 42u) ? 42u : (enc->qp + 2u);
            } else if (actual_bps > (target_bps * 110ULL) / 100ULL && enc->qp < 42u) {
                enc->qp++;
            } else if (actual_bps < (target_bps * 65ULL) / 100ULL && enc->qp > 10u) {
                enc->qp = (enc->qp <= 12u) ? 10u : (enc->qp - 2u);
            } else if (actual_bps < (target_bps * 90ULL) / 100ULL && enc->qp > 10u) {
                enc->qp--;
            }
            enc->rc_win_tick = now_tick;
            enc->rc_win_bytes = 0;
            enc->rc_win_frames = 0;
        }
    }

    *out_len = dst_pos;
    enc->frame_idx++;
    return 0;
}

Result lv_nvenc_encode_idr_avcc(LvNvenc *enc, uint8_t *out_avcc, uint32_t out_cap,
                                uint32_t *out_len, uint32_t *out_us) {
    if (!enc) return MAKERESULT(Module_Libnx, LibnxError_BadInput);
    enc->force_idr = true;
    return lv_nvenc_encode_avcc(enc, out_avcc, out_cap, out_len, out_us, NULL);
}
