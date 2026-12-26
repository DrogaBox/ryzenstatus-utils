// HEVC parameter-set and slice-header parser. Section numbers refer to
// Rec. ITU-T H.265 (04/2013): NAL 7.3.1, VPS 7.3.2.1, PTL 7.3.3, SPS 7.3.2.2,
// PPS 7.3.2.3, scaling lists 7.3.4, slice header 7.3.6, st_ref_pic_set 7.3.8.
#include "hevcparse.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// ---------------------------------------------------------------- bit reader
typedef struct {
  const uint8_t* buf;
  size_t size;  // bytes
  size_t pos;   // bits
  bool overrun;
} BR;

static int br_bit(BR* b) {
  if ((b->pos >> 3) >= b->size) {
    b->overrun = true;
    return 0;
  }
  int v = (b->buf[b->pos >> 3] >> (7 - (b->pos & 7))) & 1;
  b->pos++;
  return v;
}
static uint32_t f(BR* b, int n) {
  uint32_t x = 0;
  if (n < 0 || n > 32) {
    b->overrun = true;
    return 0;
  }
  for (int i = 0; i < n; i++) x = (x << 1) | br_bit(b);
  return x;
}
// 9.2 ue(v)
static uint32_t ue(BR* b) {
  int zeros = 0;
  while (zeros < 32 && !br_bit(b)) zeros++;
  if (zeros >= 32 || b->overrun) {
    b->overrun = true;
    return 0;
  }
  uint32_t suffix = zeros ? f(b, zeros) : 0;
  return (1u << zeros) - 1 + suffix;
}
// 9.2 se(v)
static int se(BR* b) {
  uint32_t k = ue(b);
  return k & 1 ? (int)((k + 1) >> 1) : -(int)(k >> 1);
}

// ------------------------------------------------------------- NAL splitting
// 7.3.1 + Annex B: strip start codes and emulation prevention (00 00 03) so
// the header bits read straight. The unescaped bytes go into the caller's
// arena, one NAL after another; nothing here is malloc'd or freed.
int hevc_split_nals(const uint8_t* buf, size_t size, HEVCNal* nals, int max,
                   uint8_t* arena, size_t arena_size) {
  int n = 0;
  size_t used = 0;
  size_t i = 0;
  while (i + 2 < size) {
    if (buf[i] || buf[i + 1] || buf[i + 2] != 1) {
      i++;
      continue;
    }
    size_t start = i + 3;
    // the next start code, if any: the end of this NAL's bytes
    size_t end = size;
    for (size_t j = start; j + 2 < size; j++)
      if (buf[j] == 0 && buf[j + 1] == 0 && buf[j + 2] == 1) {
        end = j;
        break;
      }
    while (end > start && buf[end - 1] == 0) end--;  // trailing zeros of the code
    if (end > start && n < max) {
      // The NAL header below needs two bytes after used; a full arena ends
      // the split instead of reading past it.
      if (used + 2 > arena_size) break;
      // copy, dropping emulation prevention bytes
      size_t t = used;
      for (size_t r = start; r < end && t + 1 < arena_size; r++) {
        if (r + 2 < end && buf[r] == 0 && buf[r + 1] == 0 && buf[r + 2] == 3) {
          arena[t++] = 0;
          arena[t++] = 0;
          r += 2;
        } else
          arena[t++] = buf[r];
      }
      uint8_t h = arena[used];
      nals[n].nal_unit_type = (h >> 1) & 0x3f;
      nals[n].nuh_layer_id = ((h & 1) << 5) | (arena[used + 1] >> 3);
      nals[n].nuh_temporal_id_plus1 = arena[used + 1] & 7;
      nals[n].rbsp = arena + used + 2;
      nals[n].rbsp_size = t > used + 2 ? t - used - 2 : 0;
      used = t;
      n++;
    }
    i = end;
  }
  return n;
}

// -------------------------------------------------------- profile_tier_level
// 7.3.3, the fields the message and the dump need. maxNumSubLayersMinus1 from
// the calling set; sub-layer present flags and the reserved bits are read so
// the cursor stays honest even when we keep none of them.
static void ptl(BR* b, int maxSubLayers, int* space, int* tier, int* profile, int* level) {
  *space = f(b, 2);
  *tier = f(b, 1);
  *profile = f(b, 5);
  uint32_t compat = f(b, 32);  // compatibility flags, read for the cursor
  (void)compat;
  int prog = f(b, 1), ilace = f(b, 1), npack = f(b, 1), fonly = f(b, 1);
  // the reserved run is 44 bits unless all four source flags are 1 (then 43)
  int tight = prog && ilace && npack && fonly;
  f(b, 32);                     // reserved bits
  f(b, tight ? 11 : 12);        // 43 in all, or 44
  *level = f(b, 8);
  // the present flags cover every sub-layer but the last; the rest is padded
  // with reserved pairs so the sizes stay predictable whatever the stream says
  int present[8] = {0};
  for (int i = 0; i < maxSubLayers && i < 8; i++) {
    present[i] |= f(b, 1) << 0;  // profile present
    present[i] |= f(b, 1) << 1;  // level present
  }
  if (maxSubLayers > 0)
    for (int i = maxSubLayers; i < 8; i++) f(b, 2);  // reserved pairs only when sub-layers exist
  for (int i = 0; i < maxSubLayers; i++) {
    if (present[i] & 1) {  // sub profile, the same shape with its own flags
      f(b, 2); f(b, 1); f(b, 5); f(b, 32);
      f(b, 4);
      f(b, 32); f(b, 12);
    }
    if (present[i] & 2) f(b, 8);  // sub level
  }
}

// ----------------------------------------------------------------- VPS 7.3.2.1
int hevc_parse_vps(const HEVCNal* n, HEVCVps* v) {
  memset(v, 0, sizeof *v);
  if (!n || n->rbsp_size < 3 || n->nal_unit_type != HEVC_NAL_VPS) return -1;
  BR b = {n->rbsp, n->rbsp_size, 0, false};
  v->vps_video_parameter_set_id = (int)f(&b, 4);
  f(&b, 2);  // base layer internal / available
  f(&b, 6);  // vps_max_layers_minus1
  v->vps_max_sub_layers_minus1 = f(&b, 3);
  f(&b, 1);  // temporal id nesting
  f(&b, 16); // reserved
  int space, tier, profile, level;
  ptl(&b, v->vps_max_sub_layers_minus1, &space, &tier, &profile, &level);
  int sub_present = f(&b, 1);
  int k = v->vps_max_sub_layers_minus1;
  for (int i = sub_present ? 0 : k; i <= k; i++) {
    if (i >= HEVC_MAX_SUB_LAYERS) break;
    v->vps_max_dec_pic_buffering_minus1[i] = ue(&b);
    v->vps_max_num_reorder_pics[i] = ue(&b);
    ue(&b);  // max latency increase
  }
  f(&b, 6);  // vps_max_layer_id
  f(&b, 8);  // vps_num_layer_sets_minus1 (0 means one set, no flags follow)
  if (b.overrun) return -1;
  v->valid = true;
  return 0;
}

// ------------------------------------------------------------ SPS 7.3.2.2
static void st_ref_pic_set(BR* b, int idx, int num_sets, const HEVCStrps* sets, HEVCStrps* s) {
  memset(s, 0, sizeof *s);
  int inter = 0;
  if (idx != 0) inter = f(b, 1);
  s->inter_pred = inter;
  if (inter) {
    int delta_idx_minus1 = 0;
    if (idx == num_sets) {
      uint32_t di = ue(b);
      if (di >= (uint32_t)idx || di > INT32_MAX) {
        b->overrun = true;
        return;
      }
      delta_idx_minus1 = (int)di;  // a slice's own set names a delta
    }
    s->delta_idx_minus1 = delta_idx_minus1;
    int ref = idx - (delta_idx_minus1 + 1);
    if (ref < 0 || ref >= num_sets || ref >= HEVC_MAX_STRPS) {
      b->overrun = true;
      return;
    }
    s->delta_rps_sign = f(b, 1);
    uint32_t abs_minus1 = ue(b);
    if (abs_minus1 > INT32_MAX - 1) {
      b->overrun = true;
      return;
    }
    s->abs_delta_rps_minus1 = (int)abs_minus1;
    int dRPS = (s->delta_rps_sign ? -1 : 1) * (s->abs_delta_rps_minus1 + 1);
    int n = sets[ref].num_delta_pocs;
    if (n > 16) n = 16;
    for (int j = 0; j < n; j++) {
      int used = f(b, 1);
      int use_delta = used;
      if (!used) use_delta = f(b, 1);
      int32_t dp = sets[ref].delta_poc[j] + dRPS;
      if (used || use_delta) {
        // kept in the set: negative side then positive, in the order they come
        if (s->num_negative_pics >= 16 || s->num_positive_pics >= 16) {
          b->overrun = true;
          return;
        }
        if (dp < 0) {
          int k = s->num_negative_pics++;
          s->delta_poc_s0[k] = dp;
          s->used_s0[k] = used;
        } else {
          int k = s->num_positive_pics++;
          s->delta_poc_s1[k] = dp;
          s->used_s1[k] = used;
        }
      }
    }
    // the set's own delta list, for the next prediction from this one
    s->num_delta_pocs = s->num_negative_pics + s->num_positive_pics;
    int c = 0;
    for (int i = s->num_negative_pics - 1; i >= 0; i--) s->delta_poc[c++] = s->delta_poc_s0[i];
    for (int i = 0; i < s->num_positive_pics; i++) s->delta_poc[c++] = s->delta_poc_s1[i];
    for (int i = 0; i < s->num_negative_pics; i++) s->used[i] = s->used_s0[i];
    for (int i = 0; i < s->num_positive_pics; i++) s->used[s->num_negative_pics + i] = s->used_s1[i];
  } else {
    uint32_t neg = ue(b), pos = ue(b);
    if (neg > 16 || pos > 16 || neg + pos > 16) {  // the set's own list is sixteen
      b->overrun = true;
      return;
    }
    s->num_negative_pics = (int)neg;
    s->num_positive_pics = (int)pos;
    for (int i = 0; i < s->num_negative_pics; i++) {
      uint32_t d = ue(b);
      if (d >= INT32_MAX) {
        b->overrun = true;
        return;
      }
      s->delta_poc_s0[i] = -(int32_t)(d + 1);
      s->used_s0[i] = f(b, 1);
    }
    for (int i = 0; i < s->num_positive_pics; i++) {
      uint32_t d = ue(b);
      if (d >= INT32_MAX) {
        b->overrun = true;
        return;
      }
      s->delta_poc_s1[i] = (int32_t)(d + 1);
      s->used_s1[i] = f(b, 1);
    }
    s->num_delta_pocs = s->num_negative_pics + s->num_positive_pics;
    int c = 0;
    for (int i = s->num_negative_pics - 1; i >= 0; i--) {
      s->delta_poc[c] = s->delta_poc_s0[i];
      s->used[c] = s->used_s0[i];
      c++;
    }
    for (int i = 0; i < s->num_positive_pics; i++) {
      s->delta_poc[c] = s->delta_poc_s1[i];
      s->used[c] = s->used_s1[i];
      c++;
    }
  }
}

int hevc_strps_delta_count(const HEVCStrps* s) { return s->num_delta_pocs; }

// 7.3.4
static void scaling_list_data(BR* b, HEVCScaling* sc) {
  for (int sizeId = 0; sizeId < 4; sizeId++)
    for (int matrixId = 0; matrixId < 6; matrixId += sizeId == 3 ? 3 : 1) {
      int pred = f(b, 1);
      if (!pred) {
        int delta = ue(b);
        if (delta > matrixId) {
          b->overrun = true;
          return;
        }
        int src = matrixId - delta;
        memcpy(sc->list[sizeId][matrixId], sc->list[sizeId][src], 64);
        if (sizeId > 1) sc->dc[sizeId][matrixId] = sc->dc[sizeId][src];
      } else {
        int coefNum = 64;
        if (sizeId == 0) coefNum = 16;
        int next = 8;
        if (sizeId > 1) {
          int dc = se(b);
          sc->dc[sizeId][matrixId] = dc;
          next = (dc & 0xff) + 16;
        }
        for (int i = 0; i < coefNum; i++) {
          int delta = se(b);
          int rem = delta % 256;
          if (rem < 0) rem += 256;
          next = (next + rem) % 256;
          sc->list[sizeId][matrixId][i] = next;
        }
      }
      sc->has_data = 1;
    }
}

int hevc_parse_sps(const HEVCNal* n, const HEVCVps* v, HEVCSps* s) {
  memset(s, 0, sizeof *s);
  if (!n || n->rbsp_size < 4 || n->nal_unit_type != HEVC_NAL_SPS) return -1;
  BR b = {n->rbsp, n->rbsp_size, 0, false};
  s->sps_video_parameter_set_id = f(&b, 4);
  s->sps_max_sub_layers_minus1 = f(&b, 3);
  s->sps_temporal_id_nesting_flag = f(&b, 1);
  int space, tier, profile, level;
  ptl(&b, s->sps_max_sub_layers_minus1, &space, &tier, &profile, &level);
  s->general_profile_space = space;
  s->general_tier_flag = tier;
  s->general_profile_idc = profile;
  s->general_level_idc = level;
  s->sps_seq_parameter_set_id = ue(&b);
  s->chroma_format_idc = ue(&b);
  if (s->chroma_format_idc == 3) s->separate_colour_plane_flag = f(&b, 1);
  s->pic_width_in_luma_samples = ue(&b);
  s->pic_height_in_luma_samples = ue(&b);
  s->conformance_window_flag = f(&b, 1);
  if (s->conformance_window_flag) {
    s->conf_win_left_offset = ue(&b);
    s->conf_win_right_offset = ue(&b);
    s->conf_win_top_offset = ue(&b);
    s->conf_win_bottom_offset = ue(&b);
  }
  s->bit_depth_luma_minus8 = ue(&b);
  s->bit_depth_chroma_minus8 = ue(&b);
  s->log2_max_pic_order_cnt_lsb_minus4 = ue(&b);
  if (s->bit_depth_luma_minus8 > 8 || s->bit_depth_chroma_minus8 > 8 ||
      s->log2_max_pic_order_cnt_lsb_minus4 > 12 || s->pic_width_in_luma_samples > 65536 ||
      s->pic_height_in_luma_samples > 65536 || s->chroma_format_idc > 3)
    return -1;
  s->sps_sub_layer_ordering_info_present_flag = f(&b, 1);
  int k = s->sps_max_sub_layers_minus1;
  for (int i = s->sps_sub_layer_ordering_info_present_flag ? 0 : k; i <= k; i++) {
    if (i >= HEVC_MAX_SUB_LAYERS) break;
    s->sps_max_dec_pic_buffering_minus1[i] = ue(&b);
    s->sps_max_num_reorder_pics[i] = ue(&b);
    ue(&b);
  }
  s->log2_min_luma_coding_block_size_minus3 = ue(&b);
  s->log2_diff_max_min_luma_coding_block_size = ue(&b);
  s->log2_min_transform_block_size_minus2 = ue(&b);
  s->log2_diff_max_min_transform_block_size = ue(&b);
  s->max_transform_hierarchy_depth_inter = ue(&b);
  s->max_transform_hierarchy_depth_intra = ue(&b);
  s->scaling_list_enabled_flag = f(&b, 1);
  if (s->scaling_list_enabled_flag) {
    int sps_present = f(&b, 1);
    if (sps_present) scaling_list_data(&b, &s->scaling);
  }
  s->amp_enabled_flag = f(&b, 1);
  s->sample_adaptive_offset_enabled_flag = f(&b, 1);
  s->pcm_enabled_flag = f(&b, 1);
  if (s->pcm_enabled_flag) {
    s->pcm_sample_bit_depth_luma_minus1 = f(&b, 4);
    s->pcm_sample_bit_depth_chroma_minus1 = f(&b, 4);
    s->log2_min_pcm_luma_coding_block_size_minus3 = ue(&b);
    s->log2_diff_max_min_pcm_luma_coding_block_size = ue(&b);
    s->pcm_loop_filter_disabled_flag = f(&b, 1);
  }
  s->num_short_term_ref_pic_sets = ue(&b);
  if (s->num_short_term_ref_pic_sets > HEVC_MAX_STRPS) {
    return -1;
  }
  for (int i = 0; i < s->num_short_term_ref_pic_sets; i++)
    st_ref_pic_set(&b, i, s->num_short_term_ref_pic_sets, s->strps, &s->strps[i]);
  if (f(&b, 1)) {  // long_term_ref_pics_present_flag
    s->long_term_ref_pics_present_flag = 1;
    s->num_long_term_ref_pics_sps = ue(&b);
    if (s->num_long_term_ref_pics_sps > HEVC_MAX_LTRPS) return -1;
    for (int i = 0; i < s->num_long_term_ref_pics_sps; i++) {
      s->lt_ref_pic_poc_lsb_sps[i] = f(&b, s->log2_max_pic_order_cnt_lsb_minus4 + 4);
      s->used_by_curr_pic_lt_sps_flag[i] = f(&b, 1);
    }
  }
  s->sps_temporal_mvp_enabled_flag = f(&b, 1);
  s->strong_intra_smoothing_enabled_flag = f(&b, 1);
  if (f(&b, 1)) { /* vui, read past */ }
  f(&b, 1);  // sps_extension_flag
  if (b.overrun) return -1;
  // conforming sizes (7.4.4.2): CTB 16..64 (8 with range extensions), TBs below it
  if (s->log2_min_luma_coding_block_size_minus3 > 3 ||
      s->log2_diff_max_min_luma_coding_block_size > 3 ||
      s->log2_min_transform_block_size_minus2 > 3 ||
      s->log2_diff_max_min_transform_block_size > 3 ||
      s->pic_width_in_luma_samples == 0 || s->pic_height_in_luma_samples == 0)
    return -1;
  // derived (7.4.4.2)
  s->Log2MinCbSizeY = s->log2_min_luma_coding_block_size_minus3 + 3;
  s->Log2CtbSizeY = s->Log2MinCbSizeY + s->log2_diff_max_min_luma_coding_block_size;
  s->CtbSizeY = 1 << s->Log2CtbSizeY;
  s->PicWidthInCtbsY = (s->pic_width_in_luma_samples + s->CtbSizeY - 1) / s->CtbSizeY;
  s->PicHeightInCtbsY = (s->pic_height_in_luma_samples + s->CtbSizeY - 1) / s->CtbSizeY;
  s->PicSizeInCtbsY = s->PicWidthInCtbsY * s->PicHeightInCtbsY;
  s->MaxPicOrderCntLsb = 1 << (s->log2_max_pic_order_cnt_lsb_minus4 + 4);
  s->valid = true;
  (void)v;
  return 0;
}

// -------------------------------------------------------------- PPS 7.3.2.3
int hevc_parse_pps(const HEVCNal* n, const HEVCSps* s, HEVCPps* p) {
  memset(p, 0, sizeof *p);
  if (!n || n->rbsp_size < 2 || n->nal_unit_type != HEVC_NAL_PPS) return -1;
  BR b = {n->rbsp, n->rbsp_size, 0, false};
  p->pps_pic_parameter_set_id = ue(&b);
  p->pps_seq_parameter_set_id = ue(&b);
  if (p->pps_seq_parameter_set_id != s->sps_seq_parameter_set_id) return -1;
  p->dependent_slice_segments_enabled_flag = f(&b, 1);
  p->output_flag_present_flag = f(&b, 1);
  p->num_extra_slice_header_bits = f(&b, 3);
  p->sign_data_hiding_enabled_flag = f(&b, 1);
  p->cabac_init_present_flag = f(&b, 1);
  p->num_ref_idx_l0_default_active_minus1 = ue(&b);
  p->num_ref_idx_l1_default_active_minus1 = ue(&b);
  p->init_qp_minus26 = se(&b);
  p->constrained_intra_pred_flag = f(&b, 1);
  p->transform_skip_enabled_flag = f(&b, 1);
  p->cu_qp_delta_enabled_flag = f(&b, 1);
  if (p->cu_qp_delta_enabled_flag) p->diff_cu_qp_delta_depth = ue(&b);
  p->pps_cb_qp_offset = se(&b);
  p->pps_cr_qp_offset = se(&b);
  p->pps_slice_chroma_qp_offsets_present_flag = f(&b, 1);
  p->weighted_pred_flag = f(&b, 1);
  p->weighted_bipred_flag = f(&b, 1);
  p->transquant_bypass_enabled_flag = f(&b, 1);
  p->tiles_enabled_flag = f(&b, 1);
  p->entropy_coding_sync_enabled_flag = f(&b, 1);
  if (p->tiles_enabled_flag) {
    p->num_tile_columns_minus1 = ue(&b);
    p->num_tile_rows_minus1 = ue(&b);
    p->uniform_spacing_flag = f(&b, 1);
    if (!p->uniform_spacing_flag) {
      for (int i = 0; i <= p->num_tile_columns_minus1 && i < HEVC_MAX_TILE_COLS; i++)
        p->column_width_minus1[i] = ue(&b);
      for (int i = 0; i <= p->num_tile_rows_minus1 && i < HEVC_MAX_TILE_ROWS; i++)
        p->row_height_minus1[i] = ue(&b);
    } else {
      // derived widths/heights (6.5.1): column i is the remainder share
      for (int i = 0; i <= p->num_tile_columns_minus1 && i < HEVC_MAX_TILE_COLS; i++) {
        int left = (s->PicWidthInCtbsY * i) / (p->num_tile_columns_minus1 + 1);
        int right = (s->PicWidthInCtbsY * (i + 1)) / (p->num_tile_columns_minus1 + 1);
        p->column_width_minus1[i] = right - left - 1;
      }
      for (int i = 0; i <= p->num_tile_rows_minus1 && i < HEVC_MAX_TILE_ROWS; i++) {
        int top = (s->PicHeightInCtbsY * i) / (p->num_tile_rows_minus1 + 1);
        int bot = (s->PicHeightInCtbsY * (i + 1)) / (p->num_tile_rows_minus1 + 1);
        p->row_height_minus1[i] = bot - top - 1;
      }
    }
    p->loop_filter_across_tiles_enabled_flag = f(&b, 1);
  }
  p->pps_loop_filter_across_slices_enabled_flag = f(&b, 1);
  p->deblocking_filter_control_present_flag = f(&b, 1);
  if (p->deblocking_filter_control_present_flag) {
    p->deblocking_filter_override_enabled_flag = f(&b, 1);
    if (f(&b, 1)) {  // pps_deblocking_filter_disabled_flag
      p->pps_deblocking_filter_disabled_flag = 1;
    } else {
      p->pps_beta_offset_div2 = se(&b);
      p->pps_tc_offset_div2 = se(&b);
    }
  }
  if (f(&b, 1)) {  // pps_scaling_list_data_present_flag
    p->pps_scaling_list_data_present_flag = 1;
    scaling_list_data(&b, &p->scaling);
  }
  p->lists_modification_present_flag = f(&b, 1);
  p->log2_parallel_merge_level_minus2 = ue(&b);
  p->slice_segment_header_extension_present_flag = f(&b, 1);
  f(&b, 1);  // pps_extension_flag
  if (b.overrun) return -1;
  p->valid = true;
  return 0;
}

// ---------------------------------------------------- slice header 7.3.6.1
// Reads to the end of the header; everything after is slice_segment_data.
int hevc_parse_slice(const HEVCNal* n, const HEVCSps* sps, const HEVCPps* pps,
                     const HEVCSps sets[HEVC_MAX_STRPS], int n_sets, HEVCSlice* sl) {
  memset(sl, 0, sizeof *sl);
  int type = n->nal_unit_type;
  if (!sps || !pps || (type < HEVC_NAL_TRAIL_N || type > HEVC_NAL_RSV_VCL31)) return -1;
  (void)sets;
  BR b = {n->rbsp, n->rbsp_size, 0, false};
  sl->nal_unit_type = type;
  sl->first_slice_segment_in_pic_flag = f(&b, 1);
  if (type >= HEVC_NAL_BLA_W_LP && type <= HEVC_NAL_RSV_IRAP_VCL23)
    sl->no_output_of_prior_pics_flag = f(&b, 1);
  sl->slice_pic_parameter_set_id = ue(&b);
  if (sl->slice_pic_parameter_set_id != pps->pps_pic_parameter_set_id) return -1;
  if (!sl->first_slice_segment_in_pic_flag) {
    if (pps->dependent_slice_segments_enabled_flag) sl->dependent_slice_segment_flag = f(&b, 1);
    if (sps->PicSizeInCtbsY > 1) {
      int bits = 0;
      while ((1 << bits) < sps->PicSizeInCtbsY) bits++;
      sl->slice_segment_address = f(&b, bits);
    }
  }
  sl->sps = sps;
  sl->pps = pps;
  if (sl->dependent_slice_segment_flag) {
    if (b.overrun) return -1;
    sl->valid = true;
    return 0;
  }
  for (int i = 0; i < pps->num_extra_slice_header_bits; i++) f(&b, 1);
  sl->slice_type = ue(&b);
  if (sl->slice_type > 2) return -1;
  if (pps->output_flag_present_flag) sl->pic_output_flag = f(&b, 1);
  if (sps->separate_colour_plane_flag) sl->colour_plane_id = f(&b, 2);
  int idr = type == HEVC_NAL_IDR_W_RADL || type == HEVC_NAL_IDR_N_LP;
  const HEVCStrps* sets_ = sps->strps;  // the SPS's own sets
  if (!idr) {
    sl->slice_pic_order_cnt_lsb = f(&b, sps->log2_max_pic_order_cnt_lsb_minus4 + 4);
    int have_sets = sps->num_short_term_ref_pic_sets;
    // The flag is in every non-IDR slice, whether the SPS has sets or not (7.3.6.1);
    // an encoder with none writes it as 0 and puts the set in the slice (7.4.7.1).
    // Asking the SPS first shifted the whole header by one bit on such streams:
    // 6K x265 ones, for one, put every set in the slice.
    if (f(&b, 1)) {
      sl->short_term_ref_pic_set_sps_flag = 1;
      if (have_sets == 0) return -1;  // it names a set the SPS does not have
      if (have_sets > 1) {
        sl->short_term_ref_pic_set_idx = ue(&b);
        if (sl->short_term_ref_pic_set_idx >= have_sets) return -1;
      }
    } else {
      size_t before = b.pos;
      st_ref_pic_set(&b, have_sets, have_sets, sets_, &sl->st);
      sl->num_bits_for_st_ref_pic_set_in_slice = (int)(b.pos - before);
    }
    if (sps->long_term_ref_pics_present_flag) {
      int n_sps = sps->num_long_term_ref_pics_sps;
      sl->num_long_term_sps = n_sps > 0 ? ue(&b) : 0;
      sl->num_long_term_pics = ue(&b);
      if (sl->num_long_term_sps + sl->num_long_term_pics > HEVC_MAX_SLICE_RPS) return -1;
      for (int i = 0; i < sl->num_long_term_sps + sl->num_long_term_pics; i++) {
        if (i < sl->num_long_term_sps) {
          if (n_sps > 1) sl->lt_idx_sps[i] = ue(&b);
        } else
          sl->poc_lsb_lt[i] = f(&b, sps->log2_max_pic_order_cnt_lsb_minus4 + 4);
        sl->used_by_curr_pic_lt_flag[i] = f(&b, 1);
        if (i >= sl->num_long_term_sps && i != sl->num_long_term_sps + sl->num_long_term_pics - 1) {
          if (f(&b, 1)) sl->delta_poc_msb_cycle_lt1[i] = ue(&b);
        }
      }
    }
    if (sps->sps_temporal_mvp_enabled_flag) sl->slice_temporal_mvp_enabled_flag = f(&b, 1);
  }
  if (sps->sample_adaptive_offset_enabled_flag) {
    sl->slice_sao_luma_flag = f(&b, 1);
    if (sps->chroma_format_idc != 0 && !sps->separate_colour_plane_flag)
      sl->slice_sao_chroma_flag = f(&b, 1);
  }
  if (sl->slice_type == 0 || sl->slice_type == 1) {
    sl->num_ref_idx_active_override_flag = f(&b, 1);
    if (sl->num_ref_idx_active_override_flag) {
      sl->num_ref_idx_l0_active_minus1 = ue(&b);
      if (sl->num_ref_idx_l0_active_minus1 > 14) return -1;  // 7.4.7.3
      if (sl->slice_type == 0) {
        sl->num_ref_idx_l1_active_minus1 = ue(&b);
        if (sl->num_ref_idx_l1_active_minus1 > 14) return -1;
      }
    }
    int used = 0;  // NumPicTotalCurr (7.4.7.2), the gate on list modification
    if (sl->short_term_ref_pic_set_sps_flag) {
      const HEVCStrps* st = &sps->strps[sl->short_term_ref_pic_set_idx];
      for (int i = 0; i < st->num_delta_pocs; i++) used += st->used[i];
    } else
      for (int i = 0; i < sl->st.num_delta_pocs; i++) used += sl->st.used[i];
    for (int i = 0; i < sl->num_long_term_sps + sl->num_long_term_pics; i++)
      used += sl->used_by_curr_pic_lt_flag[i];
    if (pps->lists_modification_present_flag && used > 1) {
      // ref_pic_lists_modification (7.3.6.2): flags and entries
      int bits = 0;
      while ((1 << bits) < used) bits++;
      if (sl->slice_type != 2) {
        if (f(&b, 1)) {  // list_entry flags for L0 follow; not kept
          int l0 = sl->num_ref_idx_active_override_flag ? sl->num_ref_idx_l0_active_minus1 + 1
                                                         : pps->num_ref_idx_l0_default_active_minus1 + 1;
          for (int i = 0; i < l0; i++) f(&b, bits);
        }
        if (sl->slice_type == 0) {
          if (f(&b, 1)) {
            int l1 = sl->num_ref_idx_active_override_flag ? sl->num_ref_idx_l1_active_minus1 + 1
                                                           : pps->num_ref_idx_l1_default_active_minus1 + 1;
            for (int i = 0; i < l1; i++) f(&b, bits);
          }
        }
      }
    }
    if (sl->slice_type == 0) sl->mvd_l1_zero_flag = f(&b, 1);
    if (pps->cabac_init_present_flag) sl->cabac_init_flag = f(&b, 1);
    if (sl->slice_temporal_mvp_enabled_flag) {
      if (sl->slice_type == 0) sl->collocated_from_l0_flag = f(&b, 1);
      // collocated_ref_idx when the list it names has more than one candidate;
      // a P slice names L0 without the flag
      int fromL0 = sl->slice_type == 1 ? 1 : sl->collocated_from_l0_flag;
      int l0 = sl->num_ref_idx_active_override_flag ? sl->num_ref_idx_l0_active_minus1 + 1
                                                    : pps->num_ref_idx_l0_default_active_minus1 + 1;
      int l1 = sl->num_ref_idx_active_override_flag ? sl->num_ref_idx_l1_active_minus1 + 1
                                                    : pps->num_ref_idx_l1_default_active_minus1 + 1;
      if ((fromL0 && l0 > 1) || (!fromL0 && l1 > 1))
        sl->collocated_ref_idx = ue(&b);
    }
    // pred_weight_table (7.3.6.3) is read past for cursor honesty when weighted pred is on.
    // Its flags come in one run per list and the weights in a second pass over those flags;
    // reading a flag, its weights and the next flag in one loop put the cursor early and
    // shifted the rest of the header (the 6K x265 P and B slices with weights).
    if ((pps->weighted_pred_flag && sl->slice_type == 1) ||
        (pps->weighted_bipred_flag && sl->slice_type == 0)) {
      if (ue(&b) > 7) return -1;                 // luma_log2_weight_denom
      int chroma = 0;
      if (sps->chroma_format_idc) {
        se(&b);  // delta_chroma_log2_weight_denom
        chroma = 1;
      }
      int l0 = sl->num_ref_idx_active_override_flag ? sl->num_ref_idx_l0_active_minus1 + 1
                                                     : pps->num_ref_idx_l0_default_active_minus1 + 1;
      int l1 = sl->slice_type == 0
                   ? (sl->num_ref_idx_active_override_flag ? sl->num_ref_idx_l1_active_minus1 + 1
                                                            : pps->num_ref_idx_l1_default_active_minus1 + 1)
                   : 0;
      if (l0 > 16 || l1 > 16) return -1;
      int luma_l0[16] = {0}, chroma_l0[16] = {0}, luma_l1[16] = {0}, chroma_l1[16] = {0};
      for (int i = 0; i < l0; i++) luma_l0[i] = f(&b, 1);
      if (chroma)
        for (int i = 0; i < l0; i++) chroma_l0[i] = f(&b, 1);
      for (int i = 0; i < l1; i++) luma_l1[i] = f(&b, 1);
      if (chroma)
        for (int i = 0; i < l1; i++) chroma_l1[i] = f(&b, 1);
      for (int i = 0; i < l0; i++) {
        if (luma_l0[i]) { se(&b); se(&b); }
        if (chroma_l0[i]) { se(&b); se(&b); se(&b); se(&b); }
      }
      for (int i = 0; i < l1; i++) {
        if (luma_l1[i]) { se(&b); se(&b); }
        if (chroma_l1[i]) { se(&b); se(&b); se(&b); se(&b); }
      }
    }
    sl->five_minus_max_num_merge_cand = ue(&b);
  }
  sl->slice_qp_delta = se(&b);
  if (pps->pps_slice_chroma_qp_offsets_present_flag) {
    sl->slice_cb_qp_offset = se(&b);
    sl->slice_cr_qp_offset = se(&b);
  }
  int deblock_disabled = pps->pps_deblocking_filter_disabled_flag;
  if (pps->deblocking_filter_override_enabled_flag) {
    sl->deblocking_filter_override_flag = f(&b, 1);
    if (sl->deblocking_filter_override_flag) {
      sl->slice_deblocking_filter_disabled_flag = f(&b, 1);
      deblock_disabled = sl->slice_deblocking_filter_disabled_flag;
      if (!deblock_disabled) {
        sl->slice_beta_offset_div2 = se(&b);
        sl->slice_tc_offset_div2 = se(&b);
      }
    }
  }
  if (pps->pps_loop_filter_across_slices_enabled_flag &&
      (sl->slice_sao_luma_flag || sl->slice_sao_chroma_flag || !deblock_disabled))
    sl->slice_loop_filter_across_slices_enabled_flag = f(&b, 1);
  if (pps->tiles_enabled_flag || pps->entropy_coding_sync_enabled_flag) {
    sl->num_entry_point_offsets = ue(&b);
    // one per CTB row of a wavefront picture at least: a 6K one (65 rows) carries 129
    if (sl->num_entry_point_offsets > HEVC_MAX_ENTRY_POINTS) return -1;
    if (sl->num_entry_point_offsets > 0) {
      int len = ue(&b);  // offset_len_minus1
      if (len > 31) return -1;
      for (int i = 0; i < sl->num_entry_point_offsets; i++) sl->entry_point_offset_minus1[i] = f(&b, len + 1);
    }
  }
  if (pps->slice_segment_header_extension_present_flag) {
    sl->slice_segment_header_extension_length = ue(&b);
    if (sl->slice_segment_header_extension_length > 256) return -1;
    for (int i = 0; i < sl->slice_segment_header_extension_length; i++) f(&b, 8);
  }
  if (b.overrun) return -1;
  sl->valid = true;
  return 0;
}

// POC's MSB (8.3.1) for a non-IDR slice, given the previous picture at tid 0.
int hevc_poc_msb(int prev_msb, int prev_lsb, int lsb, int max_lsb) {
  int d = lsb - prev_lsb;
  if (d < 0 && -d >= max_lsb / 2) return prev_msb + max_lsb;
  if (d > 0 && d > max_lsb / 2) return prev_msb - max_lsb;
  return prev_msb;
}

// ------------------------------------------------------------------ the dump
static const char* slice_names[] = {"B", "P", "I"};

void hevc_dump_vps(const HEVCVps* v) {
  printf("VPS id=%d vps_max_sub_layers_minus1=%d vps_max_dec_pic_buffering_minus1=%d "
         "vps_max_num_reorder_pics=%d\n",
         v->vps_video_parameter_set_id, v->vps_max_sub_layers_minus1,
         v->vps_max_dec_pic_buffering_minus1[v->vps_max_sub_layers_minus1],
         v->vps_max_num_reorder_pics[v->vps_max_sub_layers_minus1]);
}

void hevc_dump_sps(const HEVCSps* s, int set_id) {
  printf("SPS id=%d profile=%d tier=%d level=%d chroma_format_idc=%d "
         "pic_width_in_luma_samples=%d pic_height_in_luma_samples=%d "
         "bit_depth_luma_minus8=%d bit_depth_chroma_minus8=%d "
         "log2_max_pic_order_cnt_lsb_minus4=%d "
         "sps_max_dec_pic_buffering_minus1=%d "
         "log2_min_luma_coding_block_size_minus3=%d "
         "log2_diff_max_min_luma_coding_block_size=%d "
         "log2_min_transform_block_size_minus2=%d "
         "log2_diff_max_min_transform_block_size=%d "
         "max_transform_hierarchy_depth_inter=%d max_transform_hierarchy_depth_intra=%d "
         "scaling_list_enabled_flag=%d amp_enabled_flag=%d "
         "sample_adaptive_offset_enabled_flag=%d pcm_enabled_flag=%d "
         "pcm_loop_filter_disabled_flag=%d "
         "num_short_term_ref_pic_sets=%d long_term_ref_pics_present_flag=%d "
         "num_long_term_ref_pics_sps=%d sps_temporal_mvp_enabled_flag=%d "
         "strong_intra_smoothing_enabled_flag=%d separate_colour_plane_flag=%d\n",
         set_id, s->general_profile_idc, s->general_tier_flag, s->general_level_idc, s->chroma_format_idc,
         s->pic_width_in_luma_samples, s->pic_height_in_luma_samples,
         s->bit_depth_luma_minus8, s->bit_depth_chroma_minus8, s->log2_max_pic_order_cnt_lsb_minus4,
         s->sps_max_dec_pic_buffering_minus1[s->sps_max_sub_layers_minus1],
         s->log2_min_luma_coding_block_size_minus3, s->log2_diff_max_min_luma_coding_block_size,
         s->log2_min_transform_block_size_minus2, s->log2_diff_max_min_transform_block_size,
         s->max_transform_hierarchy_depth_inter, s->max_transform_hierarchy_depth_intra,
         s->scaling_list_enabled_flag, s->amp_enabled_flag, s->sample_adaptive_offset_enabled_flag,
         s->pcm_enabled_flag, s->pcm_loop_filter_disabled_flag, s->num_short_term_ref_pic_sets,
         s->long_term_ref_pics_present_flag, s->num_long_term_ref_pics_sps,
         s->sps_temporal_mvp_enabled_flag, s->strong_intra_smoothing_enabled_flag,
         s->separate_colour_plane_flag);
  for (int i = 0; i < s->num_short_term_ref_pic_sets; i++) {
    const HEVCStrps* t = &s->strps[i];
    printf("STRPS idx=%d inter_pred=%d num_negative_pics=%d num_positive_pics=%d num_delta_pocs=%d\n",
           i, t->inter_pred, t->num_negative_pics, t->num_positive_pics, t->num_delta_pocs);
    for (int j = 0; j < t->num_negative_pics; j++)
      printf("  s0[%d] delta_poc=%d used_by_curr_pic=%d\n", j, t->delta_poc_s0[j], t->used_s0[j]);
    for (int j = 0; j < t->num_positive_pics; j++)
      printf("  s1[%d] delta_poc=%d used_by_curr_pic=%d\n", j, t->delta_poc_s1[j], t->used_s1[j]);
  }
}

void hevc_dump_pps(const HEVCPps* p, int set_id) {
  printf("PPS id=%d dependent_slice_segments_enabled_flag=%d output_flag_present_flag=%d "
         "num_extra_slice_header_bits=%d sign_data_hiding_enabled_flag=%d cabac_init_present_flag=%d "
         "num_ref_idx_l0_default_active_minus1=%d num_ref_idx_l1_default_active_minus1=%d "
         "init_qp_minus26=%d constrained_intra_pred_flag=%d transform_skip_enabled_flag=%d "
         "cu_qp_delta_enabled_flag=%d diff_cu_qp_delta_depth=%d pps_cb_qp_offset=%d pps_cr_qp_offset=%d "
         "pps_slice_chroma_qp_offsets_present_flag=%d weighted_pred_flag=%d weighted_bipred_flag=%d "
         "transquant_bypass_enabled_flag=%d tiles_enabled_flag=%d entropy_coding_sync_enabled_flag=%d "
         "num_tile_columns_minus1=%d num_tile_rows_minus1=%d uniform_spacing_flag=%d "
         "loop_filter_across_tiles_enabled_flag=%d pps_loop_filter_across_slices_enabled_flag=%d "
         "deblocking_filter_control_present_flag=%d deblocking_filter_override_enabled_flag=%d "
         "pps_deblocking_filter_disabled_flag=%d pps_beta_offset_div2=%d pps_tc_offset_div2=%d "
         "pps_scaling_list_data_present_flag=%d lists_modification_present_flag=%d "
         "log2_parallel_merge_level_minus2=%d slice_segment_header_extension_present_flag=%d\n",
         set_id, p->dependent_slice_segments_enabled_flag, p->output_flag_present_flag,
         p->num_extra_slice_header_bits, p->sign_data_hiding_enabled_flag, p->cabac_init_present_flag,
         p->num_ref_idx_l0_default_active_minus1, p->num_ref_idx_l1_default_active_minus1, p->init_qp_minus26,
         p->constrained_intra_pred_flag, p->transform_skip_enabled_flag, p->cu_qp_delta_enabled_flag,
         p->diff_cu_qp_delta_depth, p->pps_cb_qp_offset, p->pps_cr_qp_offset,
         p->pps_slice_chroma_qp_offsets_present_flag, p->weighted_pred_flag, p->weighted_bipred_flag,
         p->transquant_bypass_enabled_flag, p->tiles_enabled_flag, p->entropy_coding_sync_enabled_flag,
         p->num_tile_columns_minus1, p->num_tile_rows_minus1, p->uniform_spacing_flag,
         p->loop_filter_across_tiles_enabled_flag, p->pps_loop_filter_across_slices_enabled_flag,
         p->deblocking_filter_control_present_flag, p->deblocking_filter_override_enabled_flag,
         p->pps_deblocking_filter_disabled_flag, p->pps_beta_offset_div2, p->pps_tc_offset_div2,
         p->pps_scaling_list_data_present_flag, p->lists_modification_present_flag,
         p->log2_parallel_merge_level_minus2, p->slice_segment_header_extension_present_flag);
  for (int i = 0; i <= p->num_tile_columns_minus1 && i < HEVC_MAX_TILE_COLS; i++)
    printf("  column_width_minus1[%d]=%d\n", i, p->column_width_minus1[i]);
  for (int i = 0; i <= p->num_tile_rows_minus1 && i < HEVC_MAX_TILE_ROWS; i++)
    printf("  row_height_minus1[%d]=%d\n", i, p->row_height_minus1[i]);
}

void hevc_dump_slice(const HEVCSlice* sl) {
  printf("slice first=%d type=%s pps=%d pic_order_cnt_lsb=%d "
         "short_term_ref_pic_set_sps_flag=%d short_term_ref_pic_set_idx=%d "
         "num_bits_for_st_ref_pic_set_in_slice=%d "
         "num_long_term_sps=%d num_long_term_pics=%d slice_sao_luma_flag=%d slice_sao_chroma_flag=%d "
         "slice_qp_delta=%d num_entry_point_offsets=%d\n",
         sl->first_slice_segment_in_pic_flag, slice_names[sl->slice_type], sl->slice_pic_parameter_set_id,
         sl->slice_pic_order_cnt_lsb, sl->short_term_ref_pic_set_sps_flag,
         sl->short_term_ref_pic_set_idx, sl->num_bits_for_st_ref_pic_set_in_slice, sl->num_long_term_sps,
         sl->num_long_term_pics, sl->slice_sao_luma_flag, sl->slice_sao_chroma_flag, sl->slice_qp_delta,
         sl->num_entry_point_offsets);
}
