// HEVC VLD codec block of a VCN decode message: Mesa's
// rvcn_dec_message_hevc_t (src/amd/common/ac_vcn_dec.h at commit
// 8314cf0c2f04e05c8fc757abedd54feb815dc768), filled the way Mesa's
// build_hevc_msg (ac_vcn_dec.c) fills it, plus the ITS scaling lists
// (rvcn_dec_hevc_its_t) that travel beside the message and not in it.
// Batch B of the VCN HEVC plan: from parsed headers, no driver, no GPU.
#pragma once
#include "hevcparse.h"
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// The message, field for field as the firmware reads it. The offset test
// (tests/hevcparse.c) holds a verbatim copy of Mesa's struct beside this and
// checks every offset and the size, so the two cannot drift apart quietly.
typedef struct {
  uint32_t sps_info_flags;
  uint32_t pps_info_flags;
  uint8_t chroma_format;
  uint8_t bit_depth_luma_minus8;
  uint8_t bit_depth_chroma_minus8;
  uint8_t log2_max_pic_order_cnt_lsb_minus4;

  uint8_t sps_max_dec_pic_buffering_minus1;
  uint8_t log2_min_luma_coding_block_size_minus3;
  uint8_t log2_diff_max_min_luma_coding_block_size;
  uint8_t log2_min_transform_block_size_minus2;

  uint8_t log2_diff_max_min_transform_block_size;
  uint8_t max_transform_hierarchy_depth_inter;
  uint8_t max_transform_hierarchy_depth_intra;
  uint8_t pcm_sample_bit_depth_luma_minus1;

  uint8_t pcm_sample_bit_depth_chroma_minus1;
  uint8_t log2_min_pcm_luma_coding_block_size_minus3;
  uint8_t log2_diff_max_min_pcm_luma_coding_block_size;
  uint8_t num_extra_slice_header_bits;

  uint8_t num_short_term_ref_pic_sets;
  uint8_t num_long_term_ref_pic_sps;
  uint8_t num_ref_idx_l0_default_active_minus1;
  uint8_t num_ref_idx_l1_default_active_minus1;

  int8_t pps_cb_qp_offset;
  int8_t pps_cr_qp_offset;
  int8_t pps_beta_offset_div2;
  int8_t pps_tc_offset_div2;

  uint8_t diff_cu_qp_delta_depth;
  uint8_t num_tile_columns_minus1;
  uint8_t num_tile_rows_minus1;
  uint8_t log2_parallel_merge_level_minus2;

  uint16_t column_width_minus1[19];
  uint16_t row_height_minus1[21];

  int8_t init_qp_minus26;
  uint8_t num_delta_pocs_ref_rps_idx;
  uint8_t curr_idx;
  uint8_t reserved[1];
  int32_t curr_poc;
  uint8_t ref_pic_list[16];
  int32_t poc_list[16];
  uint8_t ref_pic_set_st_curr_before[8];
  uint8_t ref_pic_set_st_curr_after[8];
  uint8_t ref_pic_set_lt_curr[8];

  uint8_t ucScalingListDCCoefSizeID2[6];
  uint8_t ucScalingListDCCoefSizeID3[2];

  uint8_t highestTid;
  uint8_t isNonRef;

  uint8_t p010_mode;
  uint8_t msb_mode;
  uint8_t luma_10to8;
  uint8_t chroma_10to8;

  uint8_t hevc_reserved[2];

  uint8_t direct_reflist[2][15];
  uint32_t st_rps_bits;
  uint8_t reserved_1[15];
} hevc_msg_t;

// The scaling lists in their own buffer, as Mesa sends them (dec->it):
// 4x4, 8x8, 16x16 and the two 32x32, six each except the last.
typedef struct {
  uint8_t scaling_list_4x4[6][16];
  uint8_t scaling_list_8x8[6][64];
  uint8_t scaling_list_16x16[6][64];
  uint8_t scaling_list_32x32[2][64];
} hevc_its_t;

// What the decoder layer (a later batch) knows and the message wants: where
// the current picture sits in the DPB, and what each slot holds. Ref slots
// and POCs are 16 entries, 0x7F the empty slot, like Mesa's.
typedef struct {
  int dpb_slots;                          // how many slots the DPB owns
  int curr_idx;                           // the picture's slot
  int32_t curr_poc;
  uint8_t ref_pic_list[16];               // slots, 0x7F empty
  int32_t poc_list[16];
  uint8_t ref_pic_set_st_curr_before[8];  // DPB slots, 0x7F empty
  uint8_t ref_pic_set_st_curr_after[8];
  uint8_t ref_pic_set_lt_curr[8];
  bool p010;                              // the target surface is P010/P016
} hevc_msg_dpb;

// Fills msg and its (its only when the stream carries scaling lists) from the
// parsed sets and the slice. Returns 0, or -1 when the message cannot be
// built (a picture larger than VCN's own cap, for one).
int hevc_msg_fill(const HEVCSps* sps, const HEVCPps* pps, const HEVCSlice* sl,
                  const hevc_msg_dpb* dpb, hevc_msg_t* msg, hevc_its_t* its);
