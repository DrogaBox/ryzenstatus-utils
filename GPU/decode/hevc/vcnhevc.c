// The VCN HEVC message from parsed headers: Mesa's build_hevc_msg
// (src/amd/common/ac_vcn_dec.c at 8314cf0c2f04e05c8fc757abedd54feb815dc768)
// is the reference, field for field. Batch B of the VCN HEVC plan: no driver,
// no GPU; the message is bytes in memory until a later batch submits it.
#include "hevcmsg.h"

#include <string.h>

#define HEVC_VCN_MAX_W 8192   // VCN 3's own frame cap (plan-hevc.md)
#define HEVC_VCN_MAX_H 4352

static int strps_ref_count(const HEVCSps* sps, const HEVCSlice* sl) {
  // NumDeltaPocs[RefRpsIdx] (7.4.8): what the active set was predicted from
  const HEVCStrps* active =
      sl->short_term_ref_pic_set_sps_flag ? &sps->strps[sl->short_term_ref_pic_set_idx] : &sl->st;
  if (!active->inter_pred) return 0;
  int idx = sl->short_term_ref_pic_set_sps_flag ? sl->short_term_ref_pic_set_idx : sps->num_short_term_ref_pic_sets;
  int ref = idx - (active->delta_idx_minus1 + 1);
  if (ref < 0 || ref >= sps->num_short_term_ref_pic_sets || ref >= HEVC_MAX_STRPS) return 0;
  return sps->strps[ref].num_delta_pocs;
}

static void its_fill(const HEVCScaling* sc, hevc_its_t* its, hevc_msg_t* msg) {
  for (int m = 0; m < 6; m++) {
    memcpy(its->scaling_list_4x4[m], sc->list[0][m], 16);
    memcpy(its->scaling_list_8x8[m], sc->list[1][m], 64);
    memcpy(its->scaling_list_16x16[m], sc->list[2][m], 64);
    msg->ucScalingListDCCoefSizeID2[m] = (uint8_t)(sc->dc[2][m] + 16);
  }
  for (int m = 0; m < 2; m++) {
    memcpy(its->scaling_list_32x32[m], sc->list[3][m * 3], 64);
    msg->ucScalingListDCCoefSizeID3[m] = (uint8_t)(sc->dc[3][m * 3] + 16);
  }
}

int hevc_msg_fill(const HEVCSps* sps, const HEVCPps* pps, const HEVCSlice* sl,
                  const hevc_msg_dpb* dpb, hevc_msg_t* msg, hevc_its_t* its) {
  if (!sps || !pps || !sl || !sl->valid || !dpb || !msg) return -1;
  if (sps->pic_width_in_luma_samples > HEVC_VCN_MAX_W ||
      sps->pic_height_in_luma_samples > HEVC_VCN_MAX_H)
    return -1;  // above VCN 3's own cap: not ours to take (Apple's software is the only way)
  memset(msg, 0, sizeof *msg);
  if (its) memset(its, 0, sizeof *its);

  msg->sps_info_flags |= (uint32_t)(sps->scaling_list_enabled_flag & 1) << 0;
  msg->sps_info_flags |= (uint32_t)(sps->amp_enabled_flag & 1) << 1;
  msg->sps_info_flags |= (uint32_t)(sps->sample_adaptive_offset_enabled_flag & 1) << 2;
  msg->sps_info_flags |= (uint32_t)(sps->pcm_enabled_flag & 1) << 3;
  msg->sps_info_flags |= (uint32_t)(sps->pcm_loop_filter_disabled_flag & 1) << 4;
  msg->sps_info_flags |= (uint32_t)(sps->long_term_ref_pics_present_flag & 1) << 5;
  msg->sps_info_flags |= (uint32_t)(sps->sps_temporal_mvp_enabled_flag & 1) << 6;
  msg->sps_info_flags |= (uint32_t)(sps->strong_intra_smoothing_enabled_flag & 1) << 7;
  msg->sps_info_flags |= (uint32_t)(sps->separate_colour_plane_flag & 1) << 8;
  // bit 10/12 stay off: the direct ref list is not filled yet (a later batch)
  msg->sps_info_flags |= (uint32_t)(sl->num_bits_for_st_ref_pic_set_in_slice > 0) << 11;

  msg->pps_info_flags |= (uint32_t)(pps->dependent_slice_segments_enabled_flag & 1) << 0;
  msg->pps_info_flags |= (uint32_t)(pps->output_flag_present_flag & 1) << 1;
  msg->pps_info_flags |= (uint32_t)(pps->sign_data_hiding_enabled_flag & 1) << 2;
  msg->pps_info_flags |= (uint32_t)(pps->cabac_init_present_flag & 1) << 3;
  msg->pps_info_flags |= (uint32_t)(pps->constrained_intra_pred_flag & 1) << 4;
  msg->pps_info_flags |= (uint32_t)(pps->transform_skip_enabled_flag & 1) << 5;
  msg->pps_info_flags |= (uint32_t)(pps->cu_qp_delta_enabled_flag & 1) << 6;
  msg->pps_info_flags |= (uint32_t)(pps->pps_slice_chroma_qp_offsets_present_flag & 1) << 7;
  msg->pps_info_flags |= (uint32_t)(pps->weighted_pred_flag & 1) << 8;
  msg->pps_info_flags |= (uint32_t)(pps->weighted_bipred_flag & 1) << 9;
  msg->pps_info_flags |= (uint32_t)(pps->transquant_bypass_enabled_flag & 1) << 10;
  msg->pps_info_flags |= (uint32_t)(pps->tiles_enabled_flag & 1) << 11;
  msg->pps_info_flags |= (uint32_t)(pps->entropy_coding_sync_enabled_flag & 1) << 12;
  msg->pps_info_flags |= (uint32_t)(pps->uniform_spacing_flag & 1) << 13;
  msg->pps_info_flags |= (uint32_t)(pps->loop_filter_across_tiles_enabled_flag & 1) << 14;
  msg->pps_info_flags |= (uint32_t)(pps->pps_loop_filter_across_slices_enabled_flag & 1) << 15;
  msg->pps_info_flags |= (uint32_t)(pps->deblocking_filter_override_enabled_flag & 1) << 16;
  msg->pps_info_flags |= (uint32_t)(pps->pps_deblocking_filter_disabled_flag & 1) << 17;
  msg->pps_info_flags |= (uint32_t)(pps->lists_modification_present_flag & 1) << 18;
  msg->pps_info_flags |= (uint32_t)(pps->slice_segment_header_extension_present_flag & 1) << 19;

  msg->chroma_format = (uint8_t)sps->chroma_format_idc;
  msg->bit_depth_luma_minus8 = (uint8_t)sps->bit_depth_luma_minus8;
  msg->bit_depth_chroma_minus8 = (uint8_t)sps->bit_depth_chroma_minus8;
  msg->log2_max_pic_order_cnt_lsb_minus4 = (uint8_t)sps->log2_max_pic_order_cnt_lsb_minus4;
  msg->sps_max_dec_pic_buffering_minus1 =
      (uint8_t)sps->sps_max_dec_pic_buffering_minus1[sps->sps_max_sub_layers_minus1];
  msg->log2_min_luma_coding_block_size_minus3 = (uint8_t)sps->log2_min_luma_coding_block_size_minus3;
  msg->log2_diff_max_min_luma_coding_block_size = (uint8_t)sps->log2_diff_max_min_luma_coding_block_size;
  msg->log2_min_transform_block_size_minus2 = (uint8_t)sps->log2_min_transform_block_size_minus2;
  msg->log2_diff_max_min_transform_block_size = (uint8_t)sps->log2_diff_max_min_transform_block_size;
  msg->max_transform_hierarchy_depth_inter = (uint8_t)sps->max_transform_hierarchy_depth_inter;
  msg->max_transform_hierarchy_depth_intra = (uint8_t)sps->max_transform_hierarchy_depth_intra;
  msg->pcm_sample_bit_depth_luma_minus1 = (uint8_t)sps->pcm_sample_bit_depth_luma_minus1;
  msg->pcm_sample_bit_depth_chroma_minus1 = (uint8_t)sps->pcm_sample_bit_depth_chroma_minus1;
  msg->log2_min_pcm_luma_coding_block_size_minus3 = (uint8_t)sps->log2_min_pcm_luma_coding_block_size_minus3;
  msg->log2_diff_max_min_pcm_luma_coding_block_size = (uint8_t)sps->log2_diff_max_min_pcm_luma_coding_block_size;
  msg->num_extra_slice_header_bits = (uint8_t)pps->num_extra_slice_header_bits;
  msg->num_short_term_ref_pic_sets = (uint8_t)sps->num_short_term_ref_pic_sets;
  msg->num_long_term_ref_pic_sps = (uint8_t)sps->num_long_term_ref_pics_sps;
  msg->num_ref_idx_l0_default_active_minus1 = (uint8_t)pps->num_ref_idx_l0_default_active_minus1;
  msg->num_ref_idx_l1_default_active_minus1 = (uint8_t)pps->num_ref_idx_l1_default_active_minus1;
  msg->pps_cb_qp_offset = (int8_t)pps->pps_cb_qp_offset;
  msg->pps_cr_qp_offset = (int8_t)pps->pps_cr_qp_offset;
  msg->pps_beta_offset_div2 = (int8_t)pps->pps_beta_offset_div2;
  msg->pps_tc_offset_div2 = (int8_t)pps->pps_tc_offset_div2;
  msg->diff_cu_qp_delta_depth = (uint8_t)pps->diff_cu_qp_delta_depth;
  msg->num_tile_columns_minus1 = (uint8_t)pps->num_tile_columns_minus1;
  msg->num_tile_rows_minus1 = (uint8_t)pps->num_tile_rows_minus1;
  msg->log2_parallel_merge_level_minus2 = (uint8_t)pps->log2_parallel_merge_level_minus2;
  msg->init_qp_minus26 = (int8_t)pps->init_qp_minus26;
  msg->num_delta_pocs_ref_rps_idx = (uint8_t)strps_ref_count(sps, sl);
  msg->st_rps_bits = (uint32_t)sl->num_bits_for_st_ref_pic_set_in_slice;

  for (int i = 0; i < 19; i++)
    msg->column_width_minus1[i] = i <= pps->num_tile_columns_minus1 ? (uint16_t)pps->column_width_minus1[i] : 0;
  for (int i = 0; i < 21; i++)
    msg->row_height_minus1[i] = i <= pps->num_tile_rows_minus1 ? (uint16_t)pps->row_height_minus1[i] : 0;

  // C.5.2.2: a sub-layer reference picture is one of the _N types; the IRAP
  // types reference at their layer and below.
  int is_ref = sl->nal_unit_type == 0 || sl->nal_unit_type == 2 || sl->nal_unit_type == 4 ||
               sl->nal_unit_type == 6 || sl->nal_unit_type == 8 ||
               (sl->nal_unit_type >= 16 && sl->nal_unit_type <= 23);
  msg->curr_idx = (uint8_t)dpb->curr_idx;
  msg->curr_poc = dpb->curr_poc;
  msg->highestTid = 0xff;
  msg->isNonRef = is_ref ? 0 : 1;
  for (int i = 0; i < 16; i++) {
    msg->ref_pic_list[i] = dpb->ref_pic_list[i];
    msg->poc_list[i] = dpb->poc_list[i];
  }
  for (int i = 0; i < 8; i++) {
    msg->ref_pic_set_st_curr_before[i] = dpb->ref_pic_set_st_curr_before[i];
    msg->ref_pic_set_st_curr_after[i] = dpb->ref_pic_set_st_curr_after[i];
    msg->ref_pic_set_lt_curr[i] = dpb->ref_pic_set_lt_curr[i];
  }

  if (sps->bit_depth_luma_minus8 || sps->bit_depth_chroma_minus8) {
    if (dpb->p010) {
      msg->p010_mode = 1;
      msg->msb_mode = 1;
    } else {
      msg->luma_10to8 = 5;   // RDECODE_DITHERING_RANDOM
      msg->chroma_10to8 = 5;
    }
  }

  if (its && (pps->pps_scaling_list_data_present_flag ||
              (sps->scaling_list_enabled_flag && !pps->pps_scaling_list_data_present_flag))) {
    const HEVCScaling* sc = pps->pps_scaling_list_data_present_flag ? &pps->scaling : &sps->scaling;
    if (sc->has_data) its_fill(sc, its, msg);
  }
  return 0;
}
