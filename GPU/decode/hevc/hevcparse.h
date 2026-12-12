// HEVC NAL, parameter-set and slice-header parser. Section numbers refer to
// Rec. ITU-T H.265 (04/2013) as amended; the shape follows the repo's AV1 and
// MPEG-2 parsers. Batch A of the VCN HEVC plan: no driver, no GPU.
#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define HEVC_MAX_STRPS 64             // sps_num_short_term_ref_pic_sets (7.4.3.2.1)
#define HEVC_MAX_LTRPS 32             // num_long_term_ref_pics_sps
#define HEVC_MAX_SLICE_RPS 16         // pics a slice may name beyond the SPS sets
#define HEVC_MAX_ENTRY_POINTS 512     // a wavefront picture has one per CTB row: 271 at CTB 16
#define HEVC_MAX_TILE_COLS 20         // message carries 19 widths
#define HEVC_MAX_TILE_ROWS 22         // message carries 21 heights
#define HEVC_MAX_SUB_LAYERS 8

enum {
  HEVC_NAL_TRAIL_N = 0, HEVC_NAL_TRAIL_R = 1,
  HEVC_NAL_TSA_N = 2, HEVC_NAL_TSA_R = 3,
  HEVC_NAL_STSA_N = 4, HEVC_NAL_STSA_R = 5,
  HEVC_NAL_RADL_N = 6, HEVC_NAL_RADL_R = 7,
  HEVC_NAL_RASL_N = 8, HEVC_NAL_RASL_R = 9,
  HEVC_NAL_BLA_W_LP = 16, HEVC_NAL_BLA_W_RADL = 17, HEVC_NAL_BLA_N_LP = 18,
  HEVC_NAL_IDR_W_RADL = 19, HEVC_NAL_IDR_N_LP = 20,
  HEVC_NAL_CRA_NUT = 21,
  HEVC_NAL_VPS = 32, HEVC_NAL_SPS = 33, HEVC_NAL_PPS = 34,
  HEVC_NAL_AUD = 35, HEVC_NAL_EOS = 36, HEVC_NAL_EOB = 37,
  HEVC_NAL_FD = 38, HEVC_NAL_SEI_PREFIX = 39, HEVC_NAL_SEI_SUFFIX = 40,
  HEVC_NAL_RSV_IRAP_VCL22 = 22, HEVC_NAL_RSV_IRAP_VCL23 = 23,
  HEVC_NAL_RSV_VCL24 = 24, HEVC_NAL_RSV_VCL31 = 31,
  HEVC_NAL_RSV_NVCL41 = 41, HEVC_NAL_RSV_NVCL47 = 47,
  HEVC_NAL_UNSPEC48 = 48, HEVC_NAL_UNSPEC63 = 63,
};

typedef struct {
  int nal_unit_type, nuh_layer_id, nuh_temporal_id_plus1;
  const uint8_t* rbsp;                // unescaped bytes, header starts at 0
  size_t rbsp_size;                   // bytes
} HEVCNal;

// One short-term reference picture set (7.3.8), either parsed whole or
// predicted from an earlier one (inter_ref_pic_set_prediction_flag).
typedef struct {
  int inter_pred;                     // built from RefRpsIdx, not read whole
  int delta_idx_minus1;
  int delta_rps_sign;
  int abs_delta_rps_minus1;
  int num_negative_pics, num_positive_pics;
  // after prediction, the delta POCs are absolute in the set itself
  int32_t delta_poc_s0[16], delta_poc_s1[16];
  int used_s0[16], used_s1[16];
  // full-set copies for inter-predicted ones (num is the union size, <= 16)
  int32_t delta_poc[16];
  int used[16];
  int num_delta_pocs;
} HEVCStrps;

typedef struct {
  // 7.3.4: the six lists a size owns, plus the DC of the two big ones
  uint8_t list[4][6][64];             // [sizeId 0..3][matrixId][coef], zero based
  int8_t dc[4][6];                    // sizeId >= 2, minus 16 applied later
  int has_data;
} HEVCScaling;

typedef struct {
  int vps_video_parameter_set_id;
  int vps_max_layers_minus1, vps_max_sub_layers_minus1;
  int vps_temporal_id_nesting_flag;
  int vps_max_dec_pic_buffering_minus1[HEVC_MAX_SUB_LAYERS];
  int vps_max_num_reorder_pics[HEVC_MAX_SUB_LAYERS];
  bool valid;
} HEVCVps;

typedef struct {
  // profile_tier_level (7.3.3)
  int general_profile_space, general_tier_flag, general_profile_idc, general_level_idc;
  // 7.3.2.2
  int sps_video_parameter_set_id, sps_max_sub_layers_minus1, sps_temporal_id_nesting_flag;
  int sps_seq_parameter_set_id, chroma_format_idc, separate_colour_plane_flag;
  int pic_width_in_luma_samples, pic_height_in_luma_samples;
  int conformance_window_flag;
  int conf_win_left_offset, conf_win_right_offset, conf_win_top_offset, conf_win_bottom_offset;
  int bit_depth_luma_minus8, bit_depth_chroma_minus8;
  int log2_max_pic_order_cnt_lsb_minus4;
  int sps_sub_layer_ordering_info_present_flag;
  int sps_max_dec_pic_buffering_minus1[HEVC_MAX_SUB_LAYERS];
  int sps_max_num_reorder_pics[HEVC_MAX_SUB_LAYERS];
  int log2_min_luma_coding_block_size_minus3, log2_diff_max_min_luma_coding_block_size;
  int log2_min_transform_block_size_minus2, log2_diff_max_min_transform_block_size;
  int max_transform_hierarchy_depth_inter, max_transform_hierarchy_depth_intra;
  int scaling_list_enabled_flag;
  HEVCScaling scaling;
  int amp_enabled_flag, sample_adaptive_offset_enabled_flag;
  int pcm_enabled_flag, pcm_sample_bit_depth_luma_minus1, pcm_sample_bit_depth_chroma_minus1;
  int log2_min_pcm_luma_coding_block_size_minus3, log2_diff_max_min_pcm_luma_coding_block_size;
  int pcm_loop_filter_disabled_flag;
  int num_short_term_ref_pic_sets;
  HEVCStrps strps[HEVC_MAX_STRPS];
  int long_term_ref_pics_present_flag, num_long_term_ref_pics_sps;
  int lt_ref_pic_poc_lsb_sps[HEVC_MAX_LTRPS], used_by_curr_pic_lt_sps_flag[HEVC_MAX_LTRPS];
  int sps_temporal_mvp_enabled_flag, strong_intra_smoothing_enabled_flag;
  // derived
  int Log2MinCbSizeY, Log2CtbSizeY, CtbSizeY, PicWidthInCtbsY, PicHeightInCtbsY, PicSizeInCtbsY;
  int MaxPicOrderCntLsb;
  bool valid;
} HEVCSps;

typedef struct {
  int pps_pic_parameter_set_id, pps_seq_parameter_set_id;
  int dependent_slice_segments_enabled_flag, output_flag_present_flag, num_extra_slice_header_bits;
  int sign_data_hiding_enabled_flag, cabac_init_present_flag;
  int num_ref_idx_l0_default_active_minus1, num_ref_idx_l1_default_active_minus1;
  int init_qp_minus26, constrained_intra_pred_flag, transform_skip_enabled_flag;
  int cu_qp_delta_enabled_flag, diff_cu_qp_delta_depth;
  int pps_cb_qp_offset, pps_cr_qp_offset, pps_slice_chroma_qp_offsets_present_flag;
  int weighted_pred_flag, weighted_bipred_flag, transquant_bypass_enabled_flag;
  int tiles_enabled_flag, entropy_coding_sync_enabled_flag;
  int num_tile_columns_minus1, num_tile_rows_minus1, uniform_spacing_flag;
  int column_width_minus1[HEVC_MAX_TILE_COLS], row_height_minus1[HEVC_MAX_TILE_ROWS];
  int loop_filter_across_tiles_enabled_flag, pps_loop_filter_across_slices_enabled_flag;
  int deblocking_filter_control_present_flag, deblocking_filter_override_enabled_flag;
  int pps_deblocking_filter_disabled_flag, pps_beta_offset_div2, pps_tc_offset_div2;
  int pps_scaling_list_data_present_flag;
  HEVCScaling scaling;
  int lists_modification_present_flag, log2_parallel_merge_level_minus2;
  int slice_segment_header_extension_present_flag;
  bool valid;
} HEVCPps;

typedef struct {
  int first_slice_segment_in_pic_flag, no_output_of_prior_pics_flag, slice_pic_parameter_set_id;
  int dependent_slice_segment_flag, slice_segment_address;
  int slice_type;                     // 0 B, 1 P, 2 I
  int pic_output_flag, colour_plane_id;
  int slice_pic_order_cnt_lsb;
  int short_term_ref_pic_set_sps_flag, short_term_ref_pic_set_idx;
  HEVCStrps st;                       // when the slice names it in full
  int num_long_term_sps, num_long_term_pics;
  int lt_idx_sps[HEVC_MAX_SLICE_RPS], poc_lsb_lt[HEVC_MAX_SLICE_RPS];
  int used_by_curr_pic_lt_flag[HEVC_MAX_SLICE_RPS], delta_poc_msb_present_flag[HEVC_MAX_SLICE_RPS];
  int delta_poc_msb_cycle_lt1[HEVC_MAX_SLICE_RPS];
  int slice_temporal_mvp_enabled_flag, slice_sao_luma_flag, slice_sao_chroma_flag;
  int num_ref_idx_active_override_flag;
  int num_ref_idx_l0_active_minus1, num_ref_idx_l1_active_minus1;
  int mvd_l1_zero_flag, cabac_init_flag, collocated_from_l0_flag, collocated_ref_idx;
  int five_minus_max_num_merge_cand, use_integer_mv_flag;
  int slice_qp_delta, slice_cb_qp_offset, slice_cr_qp_offset;
  int deblocking_filter_override_flag, slice_deblocking_filter_disabled_flag;
  int slice_beta_offset_div2, slice_tc_offset_div2;
  int slice_loop_filter_across_slices_enabled_flag;
  int num_entry_point_offsets, entry_point_offset_minus1[HEVC_MAX_ENTRY_POINTS];
  int slice_segment_header_extension_length;
  int nal_unit_type;                          // the slice's own NAL type (refs, isNonRef)
  int num_bits_for_st_ref_pic_set_in_slice;   // bits the slice's own set took
  int num_delta_pocs_of_ref_rps_idx;          // NumDeltaPocs[RefRpsIdx] for the message
  int is_ref_pic_flag;                        // a slice not marked RASL/RASL_N (7.4.2.3.1 style)
  int Poc;                                    // derived when the slice is a frame's first
  const HEVCSps* sps;                         // the set the slice named, borrowed
  const HEVCPps* pps;
  bool valid;
} HEVCSlice;

// Splits Annex B start codes. Returns the count found; the unescaped bytes
// (emulation prevention removed) are appended into the caller's arena and the
// NALs point into it, so the arena must live as long as the NALs do.
int hevc_split_nals(const uint8_t* buf, size_t size, HEVCNal* nals, int max,
                   uint8_t* arena, size_t arena_size);

int hevc_parse_vps(const HEVCNal* n, HEVCVps* v);
int hevc_parse_sps(const HEVCNal* n, const HEVCVps* v, HEVCSps* s);
int hevc_parse_pps(const HEVCNal* n, const HEVCSps* s, HEVCPps* p);
// Needs the active sets; reads the slice header up to slice_segment_data.
int hevc_parse_slice(const HEVCNal* n, const HEVCSps* sps, const HEVCPps* pps,
                     const HEVCSps sets[HEVC_MAX_STRPS], int n_sets, HEVCSlice* sl);

// NumDeltaPocs of set i, what inter-predicted slice sets read (7.4.8).
int hevc_strps_delta_count(const HEVCStrps* s);

// One line a field, like the MPEG-2 parser's dump: what trace_headers shows.
void hevc_dump_vps(const HEVCVps* v);
void hevc_dump_sps(const HEVCSps* s, int set_id);
void hevc_dump_pps(const HEVCPps* p, int set_id);
void hevc_dump_slice(const HEVCSlice* sl);
