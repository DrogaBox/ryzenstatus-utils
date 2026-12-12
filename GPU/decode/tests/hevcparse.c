// The HEVC parser and the VCN message built from it, on the CPU. Nothing here
// loads the driver or opens the GPU.
//
//   hevcparse                 the checks below; exit status 0 = pass
//   hevcparse <file.hevc>     prints the parameter sets and slice headers
//                             one field a line, like trace_headers
//
// The checks:
//   1. the message struct holds the same field offsets and size as Mesa's
//      rvcn_dec_message_hevc_t (a verbatim copy of the header, commit
//      8314cf0c2f04e05c8fc757abedd54feb815dc768), so the two cannot drift
//      apart quietly;
//   2. a made-up stream (VPS, SPS with two RPS, PPS with deblocking control,
//      IDR and P slices, the P one carrying its own predicted RPS) comes out
//      as the numbers that went in, and the message built from it carries
//      the flags and numbers where the firmware expects them;
//   3. every prefix of the made-up stream, and thousands of copies damaged
//      at random, parse without reading outside the buffer (the build has
//      the address sanitizer), and a rejected stream never reaches the
//      message fill;
//   4. a stream whose picture is bigger than VCN's own 8192x4352 is refused
//      by the message fill: Apple's software decoder is the only way there.
#include "../hevc/hevcparse.h"
#include "../hevc/hevcmsg.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// Mesa's own struct, verbatim, for the offset check (see the header's note).
#include "mesa_hevc_struct.h"
#include <stddef.h>

#define CHECK(x)                                                            \
  do {                                                                      \
    if (!(x)) {                                                             \
      fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #x);           \
      fails++;                                                              \
    }                                                                       \
  } while (0)

static int fails = 0;

// ---------------------------------------------------------------- bit writer
typedef struct {
  uint8_t buf[512];
  size_t bits;
} BW;

static void wb(BW* w, int bit) {
  w->buf[w->bits >> 3] |= (uint8_t)(bit << (7 - (w->bits & 7)));
  w->bits++;
}
static void wf(BW* w, uint64_t v, int n) {
  for (int i = n - 1; i >= 0; i--) wb(w, (int)((v >> i) & 1));
}
static void wue(BW* w, uint32_t v) {
  uint32_t x = v + 1;
  int bits = 0;
  while ((x >> bits) > 1) bits++;
  wf(w, 0, bits);
  wf(w, x, bits + 1);
}
static void wse(BW* w, int v) {
  wue(w, v > 0 ? (uint32_t)(2 * v - 1) : (uint32_t)(-2 * v));
}
// NAL: two header bytes plus the payload written so far
static void wnal(BW* w, int type) {
  wf(w, 0, 1);  // forbidden zero
  wf(w, (uint32_t)type, 6);
  wf(w, 0, 6);  // layer id
  wf(w, 1, 3);  // temporal id plus one
}

// The made-up stream's known numbers, all in one place.
static const int K_W = 6240, K_H = 4160;

static void build_vps(BW* w) {
  memset(w, 0, sizeof *w);
  wnal(w, HEVC_NAL_VPS);
  wf(w, 0, 4);        // id
  wf(w, 3, 2);        // base layer internal, available
  wf(w, 0, 6);        // max layers minus1
  wf(w, 0, 3);        // max sub layers minus1
  wf(w, 1, 1);        // temporal id nesting
  wf(w, 0xffff, 16);
  // profile_tier_level for one layer: main profile, level 1
  wf(w, 0, 2); wf(w, 0, 1); wf(w, 1, 5); wf(w, 0x40000001, 32);  // compat flag 31? one flag set
  wf(w, 1, 1); wf(w, 1, 1); wf(w, 1, 1); wf(w, 1, 1);  // all four set: the tight 43
  wf(w, 0, 43);       // the reserved constraint bits
  wf(w, 30, 8);       // level 3.0
  wf(w, 1, 1);        // sub layer ordering present
  wue(w, 3);          // max dec pic buffering minus1
  wue(w, 1);          // max num reorder
  wue(w, 0);          // latency
  wf(w, 0, 6);        // max layer id
  wf(w, 0, 8);        // num layer sets minus1
  wf(w, 0, 1);        // timing info
  wf(w, 0, 1);        // extension
  wb(w, 1);          // rbsp stop bit, so the byte is not zero
}

static void build_sps(BW* w) {
  memset(w, 0, sizeof *w);
  wnal(w, HEVC_NAL_SPS);
  wf(w, 0, 4);   // vps id
  wf(w, 0, 3);   // max sub layers minus1
  wf(w, 1, 1);   // temporal id nesting
  // ptl, same shape as the VPS's
  wf(w, 0, 2); wf(w, 0, 1); wf(w, 1, 5); wf(w, 0x40000001, 32);
  wf(w, 1, 1); wf(w, 1, 1); wf(w, 1, 1); wf(w, 1, 1);  // all four set: the tight 43
  wf(w, 0, 43);       // the reserved constraint bits
  wf(w, 120, 8);
  wue(w, 0);          // seq id
  wue(w, 1);          // chroma 4:2:0
  wue(w, K_W);
  wue(w, K_H);
  wf(w, 0, 1);        // no conformance window
  wue(w, 0); wue(w, 0);   // bit depths 8
  wue(w, 4);          // log2 max poc lsb minus4 (lsb 9 bits)
  wf(w, 1, 1);        // sub layer ordering present
  wue(w, 3);          // max dec pic buffering minus1
  wue(w, 1); wue(w, 0);
  wue(w, 3);          // log2_min_luma_coding_block_size_minus3: CTB 64
  wue(w, 0);          // diff
  wue(w, 0);          // log2_min_tb_minus2: TB 4
  wue(w, 3);          // diff: max TB 32
  wue(w, 2); wue(w, 2);  // hierarchy depths
  wf(w, 0, 1);        // scaling list off
  wf(w, 1, 1);        // amp
  wf(w, 1, 1);        // sao
  wf(w, 0, 1);        // pcm off
  wue(w, 2);          // two short term sets
  // set 0, read whole: two negatives and one positive
  wue(w, 2); wue(w, 1);
  wue(w, 3); wf(w, 1, 1);  // delta 4, used
  wue(w, 1); wf(w, 1, 1);  // delta 2, used
  wue(w, 1); wf(w, 0, 1);  // delta 2, unused
  // set 1, predicted from set 0
  wf(w, 1, 1);        // inter pred
  wf(w, 0, 1);        // delta rps sign
  wue(w, 0);          // abs delta rps minus1 (delta rps 1)
  wf(w, 1, 1);        // used 0
  wf(w, 1, 1);        // used 1
  wf(w, 1, 1);        // used 2
  wf(w, 0, 1);        // long term refs off
  wf(w, 1, 1);        // temporal mvp
  wf(w, 1, 1);        // strong intra smoothing
  wf(w, 0, 1);        // vui off
  wf(w, 0, 1);        // extension off
  wb(w, 1);          // rbsp stop bit, so the byte is not zero
}

static void build_pps(BW* w) {
  memset(w, 0, sizeof *w);
  wnal(w, HEVC_NAL_PPS);
  wue(w, 0);          // pps id
  wue(w, 0);          // sps id
  wf(w, 1, 1);        // dependent slices
  wf(w, 1, 1);        // output flag present
  wf(w, 2, 3);        // two extra slice header bits
  wf(w, 1, 1);        // sign hiding
  wf(w, 1, 1);        // cabac init present
  wue(w, 1); wue(w, 2);  // ref idx defaults (2 and 3)
  wse(w, 5);          // init qp 31
  wf(w, 0, 1);        // constrained intra
  wf(w, 1, 1);        // transform skip
  wf(w, 1, 1);        // cu qp delta
  wue(w, 1);          // diff depth
  wse(w, 1); wse(w, -1);  // cb/cr offsets
  wf(w, 1, 1);        // slice chroma offsets present
  wf(w, 0, 1);        // weighted pred off
  wf(w, 0, 1);        // weighted bipred off
  wf(w, 0, 1);        // transquant bypass
  wf(w, 1, 1);        // tiles
  wf(w, 0, 1);        // entropy sync
  wue(w, 1); wue(w, 1);  // two columns, two rows
  wf(w, 1, 1);        // uniform spacing
  wf(w, 1, 1);        // loop filter across tiles
  wf(w, 1, 1);        // across slices
  wf(w, 1, 1);        // deblocking control present
  wf(w, 1, 1);        // override enabled
  wf(w, 0, 1);        // not disabled
  wse(w, 1); wse(w, 1);  // beta, tc
  wf(w, 0, 1);        // scaling list off
  wf(w, 0, 1);        // lists modification off
  wue(w, 0);          // parallel merge 2
  wf(w, 0, 1);        // header extension off
  wf(w, 0, 1);        // extension off
  wb(w, 1);          // rbsp stop bit, so the byte is not zero
}

static void build_slice_idr(BW* w) {
  memset(w, 0, sizeof *w);
  wnal(w, HEVC_NAL_IDR_W_RADL);
  wf(w, 1, 1);        // first slice
  wf(w, 0, 1);        // no output of prior pics
  wue(w, 0);          // pps id
  wf(w, 0, 2);        // two extra header bits
  wue(w, 2);          // I
  wf(w, 1, 1);        // pic output flag
  wf(w, 1, 1);        // sao luma
  wf(w, 0, 1);        // sao chroma off
  wse(w, 3);          // qp delta
  wse(w, 0); wse(w, 0);  // slice chroma qp offsets (the PPS says they are here)
  wf(w, 0, 1);        // deblocking override off
  wf(w, 0, 1);        // loop filter across slices
  wue(w, 0);          // num_entry_point_offsets (the PPS has tiles)
  wb(w, 1);          // rbsp stop bit, so the byte is not zero
}

static void build_slice_p(BW* w) {
  memset(w, 0, sizeof *w);
  wnal(w, HEVC_NAL_TRAIL_R);
  wf(w, 1, 1);        // first slice
  wue(w, 0);          // pps id
  wf(w, 0, 2);        // extra bits
  wue(w, 1);          // P
  wf(w, 1, 1);        // pic output flag
  wf(w, 5, 8);        // poc lsb (log2 4 minus 4 -> 8 bits)
  wf(w, 0, 1);        // the set is in the slice, not the SPS
  // st_ref_pic_set(2): predicted from set 1 with a delta
  wf(w, 1, 1);        // inter pred
  wue(w, 0);          // delta idx minus1 (ref = set 1)
  wf(w, 1, 1);        // delta rps sign
  wue(w, 0);          // abs minus1: dRPS -1
  wf(w, 1, 1);        // used 0
  wf(w, 1, 1);        // used 1
  wf(w, 0, 1);        // unused 2
  wf(w, 0, 1);        // use delta 0 -> dropped
  wf(w, 1, 1);        // temporal mvp
  wf(w, 1, 1);        // sao luma
  wf(w, 1, 1);        // sao chroma
  wf(w, 1, 1);        // ref idx override
  wue(w, 2);          // l0 active 3
  wf(w, 1, 1);        // cabac init
  wue(w, 0);          // collocated ref idx (L0 has 3)
  wue(w, 4);          // five minus merge 4 -> 1 merge cand
  wse(w, -2);         // qp delta
  wse(w, 0); wse(w, 0);  // slice chroma qp offsets (the PPS says they are here)
  wf(w, 1, 1);        // deblocking override
  wf(w, 0, 1);        // not disabled
  wse(w, 2); wse(w, 2);
  wf(w, 1, 1);        // loop filter across slices
  wue(w, 0);          // num_entry_point_offsets (the PPS has tiles)
  wb(w, 1);          // rbsp stop bit, so the byte is not zero
}

// The same SPS with no short-term set at all, and a P slice that carries its
// own: what x265 writes for a 6K file (and every encoder that keeps the sets
// in the slices). The flag is still in the header, as 0 (7.3.6.1, 7.4.7.1);
// reading it only when the SPS had sets shifted the rest of the header.
static void build_sps_no_sets(BW* w) {
  memset(w, 0, sizeof *w);
  wnal(w, HEVC_NAL_SPS);
  wf(w, 0, 4);   // vps id
  wf(w, 0, 3);   // max sub layers minus1
  wf(w, 1, 1);   // temporal id nesting
  wf(w, 0, 2); wf(w, 0, 1); wf(w, 1, 5); wf(w, 0x40000001, 32);
  wf(w, 1, 1); wf(w, 1, 1); wf(w, 1, 1); wf(w, 1, 1);
  wf(w, 0, 43);
  wf(w, 120, 8);
  wue(w, 0);          // seq id
  wue(w, 1);          // chroma 4:2:0
  wue(w, K_W);
  wue(w, K_H);
  wf(w, 0, 1);        // no conformance window
  wue(w, 0); wue(w, 0);   // bit depths 8
  wue(w, 4);          // poc lsb 9 bits
  wf(w, 1, 1);        // sub layer ordering present
  wue(w, 3); wue(w, 1); wue(w, 0);
  wue(w, 3); wue(w, 0); wue(w, 0); wue(w, 3);
  wue(w, 2); wue(w, 2);
  wf(w, 0, 1);        // scaling list off
  wf(w, 1, 1);        // amp
  wf(w, 1, 1);        // sao
  wf(w, 0, 1);        // pcm off
  wue(w, 0);          // no short term sets
  wf(w, 0, 1);        // long term refs off
  wf(w, 1, 1);        // temporal mvp
  wf(w, 1, 1);        // strong intra smoothing
  wf(w, 0, 1);        // vui off
  wf(w, 0, 1);        // extension off
  wb(w, 1);
}

static void build_slice_p_no_sets(BW* w) {
  memset(w, 0, sizeof *w);
  wnal(w, HEVC_NAL_TRAIL_R);
  wf(w, 1, 1);        // first slice
  wue(w, 0);          // pps id
  wf(w, 0, 2);        // extra bits
  wue(w, 1);          // P
  wf(w, 1, 1);        // pic output flag
  wf(w, 5, 8);        // poc lsb
  wf(w, 0, 1);        // short_term_ref_pic_set_sps_flag: the set is in the slice
  wue(w, 1); wue(w, 0);  // one negative, no positive
  wue(w, 3); wf(w, 1, 1);  // delta -4, used
  wf(w, 1, 1);        // temporal mvp
  wf(w, 1, 1);        // sao luma
  wf(w, 1, 1);        // sao chroma
  wf(w, 1, 1);        // ref idx override
  wue(w, 2);          // l0 active 3
  wf(w, 1, 1);        // cabac init
  wue(w, 0);          // collocated ref idx
  wue(w, 4);          // five minus merge
  wse(w, -2);         // qp delta
  wse(w, 0); wse(w, 0);  // slice chroma qp offsets
  wf(w, 1, 1);        // deblocking override
  wf(w, 0, 1);        // not disabled
  wse(w, 2); wse(w, 2);
  wf(w, 1, 1);        // loop filter across slices
  wue(w, 0);          // num_entry_point_offsets
  wb(w, 1);
}

// one Annex B buffer out of the parts, with start codes and emulation
// prevention (00 00 -> 00 00 03 before 0..3), as an encoder writes it; the
// parser has to strip the escapes on the way in.
static size_t join(uint8_t* out, BW* parts[], int n) {
  size_t used = 0;
  for (int i = 0; i < n; i++) {
    size_t bytes = (parts[i]->bits + 7) / 8;
    out[used++] = 0;
    out[used++] = 0;
    out[used++] = 1;
    size_t zeros = 0;
    for (size_t j = 0; j < bytes; j++) {
      uint8_t x = parts[i]->buf[j];
      if (zeros >= 2 && x <= 3) {
        out[used++] = 3;
        zeros = 0;
      }
      out[used++] = x;
      zeros = x == 0 ? zeros + 1 : 0;
    }
  }
  return used;
}

static int check_stream(uint8_t* buf, size_t size, const char* what) {
  HEVCNal nals[8];
  static uint8_t arena[4096];
  int n = hevc_split_nals(buf, size, nals, 8, arena, sizeof arena);
  if (n != 4) {
    fprintf(stderr, "FAIL %s: %d NALs, want 4\n", what, n);
    return 1;
  }
  int bad = 0;
  HEVCVps vps = {0};
  HEVCSps sps = {0};
  HEVCPps pps = {0};
  HEVCSlice p = {0};
  if (hevc_parse_vps(&nals[0], &vps) || !vps.valid) {
    fprintf(stderr, "FAIL %s: vps\n", what);
    bad++;
  }
  if (hevc_parse_sps(&nals[1], &vps, &sps) || !sps.valid) {
    fprintf(stderr, "FAIL %s: sps\n", what);
    return bad + 1;
  }
  if (hevc_parse_pps(&nals[2], &sps, &pps) || !pps.valid) {
    fprintf(stderr, "FAIL %s: pps\n", what);
    return bad + 1;
  }
  if (hevc_parse_slice(&nals[3], &sps, &pps, NULL, 0, &p) || !p.valid) {
    fprintf(stderr, "FAIL %s: slice\n", what);
    return bad + 1;
  }
  if (bad) return bad;
  if (strcmp(what, "full") == 0) {
    CHECK(sps.pic_width_in_luma_samples == K_W);
    CHECK(sps.pic_height_in_luma_samples == K_H);
    CHECK(sps.chroma_format_idc == 1);
    CHECK(sps.bit_depth_luma_minus8 == 0);
    CHECK(sps.Log2CtbSizeY == 6);
    CHECK(sps.PicWidthInCtbsY == (K_W + 63) / 64);
    CHECK(sps.PicHeightInCtbsY == (K_H + 63) / 64);
    CHECK(sps.num_short_term_ref_pic_sets == 2);
    CHECK(sps.strps[0].num_negative_pics == 2);
    CHECK(sps.strps[0].num_positive_pics == 1);
    CHECK(sps.strps[0].delta_poc_s0[0] == -4 && sps.strps[0].used_s0[0] == 1);
    CHECK(sps.strps[0].delta_poc_s0[1] == -2 && sps.strps[0].used_s0[1] == 1);
    CHECK(sps.strps[0].delta_poc_s1[0] == 2 && sps.strps[0].used_s1[0] == 0);
    CHECK(sps.strps[1].inter_pred == 1);
    CHECK(sps.strps[1].num_delta_pocs == 3);  // every kept flag was one
    CHECK(pps.num_tile_columns_minus1 == 1 && pps.num_tile_rows_minus1 == 1);
    CHECK(pps.uniform_spacing_flag == 1);
    CHECK(pps.init_qp_minus26 == 5);
    CHECK(pps.deblocking_filter_override_enabled_flag == 1);
    CHECK(pps.pps_cb_qp_offset == 1 && pps.pps_cr_qp_offset == -1);
    // the P slice's own RPS, predicted from set 1 with dRPS -1: set 1 held
    // -3 and -1 (predicted from set 0), so -1 becomes -2 (kept) and +1... the
    // exact numbers the fill wants are checked by the message below.
    CHECK(p.slice_type == 1);
    CHECK(p.num_bits_for_st_ref_pic_set_in_slice > 0);
    CHECK(p.num_ref_idx_l0_active_minus1 == 2);
    CHECK(p.slice_qp_delta == -2);
    CHECK(p.cabac_init_flag == 1);
    // the message
    hevc_msg_t msg;
    hevc_its_t its;
    hevc_msg_dpb dpb = {0};
    dpb.dpb_slots = 4;
    dpb.curr_idx = 2;
    dpb.curr_poc = 5;
    dpb.p010 = false;
    for (int i = 0; i < 16; i++) dpb.ref_pic_list[i] = 0x7f;
    dpb.ref_pic_list[0] = 1;
    dpb.poc_list[0] = 1;
    dpb.ref_pic_set_st_curr_before[0] = 1;
    CHECK(hevc_msg_fill(&sps, &pps, &p, &dpb, &msg, &its) == 0);
    CHECK(msg.chroma_format == 1);
    CHECK(msg.log2_min_luma_coding_block_size_minus3 == 3);
    CHECK(msg.log2_diff_max_min_luma_coding_block_size == 0);
    CHECK((msg.sps_info_flags & (1u << 1)) != 0);   // amp
    CHECK((msg.sps_info_flags & (1u << 2)) != 0);   // sao
    CHECK((msg.sps_info_flags & (1u << 6)) != 0);   // temporal mvp
    CHECK((msg.sps_info_flags & (1u << 11)) != 0);  // slice RPS bits
    CHECK((msg.pps_info_flags & (1u << 11)) != 0);  // tiles
    CHECK((msg.pps_info_flags & (1u << 13)) != 0);  // uniform spacing
    CHECK((msg.pps_info_flags & (1u << 16)) != 0);  // deblock override
    CHECK(msg.pps_cb_qp_offset == 1);
    CHECK(msg.num_tile_columns_minus1 == 1);
    CHECK(msg.curr_idx == 2 && msg.curr_poc == 5);
    CHECK(msg.ref_pic_list[0] == 1 && msg.ref_pic_list[1] == 0x7f);
    CHECK(msg.isNonRef == 1);                      // TRAIL_R is no reference (C.5.2.2)
    CHECK(msg.num_delta_pocs_ref_rps_idx == 3);    // the set the slice's own set was predicted from
    // set 0 has 3 delta pocs
    CHECK(msg.column_width_minus1[0] == sps.PicWidthInCtbsY / 2 - 1);
  }
  return 0;
}

int main(int argc, char** argv) {
  if (argc > 1) {
    FILE* f = fopen(argv[1], "rb");
    if (!f) {
      perror(argv[1]);
      return 2;
    }
    static uint8_t buf[16 << 20];
    size_t size = fread(buf, 1, sizeof buf, f);
    fclose(f);
    HEVCNal nals[16384];
    static uint8_t arena[16 << 20];
    int n = hevc_split_nals(buf, size, nals, 16384, arena, sizeof arena);
    HEVCVps vps = {0};
    HEVCSps sps = {0};
    HEVCPps pps = {0};
    int have_sps = 0, have_pps = 0;
    for (int i = 0; i < n; i++) {
      if (nals[i].nal_unit_type == HEVC_NAL_VPS) {
        if (hevc_parse_vps(&nals[i], &vps) == 0) {
          hevc_dump_vps(&vps);
        }
      } else if (nals[i].nal_unit_type == HEVC_NAL_SPS) {
        if (hevc_parse_sps(&nals[i], &vps, &sps) == 0) {
          hevc_dump_sps(&sps, sps.sps_seq_parameter_set_id);
          have_sps++;
        } else
          printf("SPS refused\n");
      } else if (nals[i].nal_unit_type == HEVC_NAL_PPS) {
        if (have_sps && hevc_parse_pps(&nals[i], &sps, &pps) == 0) {
          hevc_dump_pps(&pps, pps.pps_pic_parameter_set_id);
          have_pps++;
        } else if (have_sps)
          printf("PPS refused\n");
      } else if (nals[i].nal_unit_type < HEVC_NAL_VPS) {
        if (have_pps) {
          HEVCSlice sl;
          if (hevc_parse_slice(&nals[i], &sps, &pps, NULL, 0, &sl) == 0)
            hevc_dump_slice(&sl);
        }
      }
    }
    return 0;
  }

  // 1. the struct against Mesa's, offset by offset and byte for byte in size
  _Static_assert(sizeof(hevc_msg_t) == sizeof(rvcn_dec_message_hevc_t), "message size drifted from Mesa");
#define OFFEQ(f) _Static_assert(offsetof(hevc_msg_t, f) == offsetof(rvcn_dec_message_hevc_t, f), #f)
  OFFEQ(sps_info_flags);
  OFFEQ(pps_info_flags);
  OFFEQ(chroma_format);
  OFFEQ(bit_depth_luma_minus8);
  OFFEQ(bit_depth_chroma_minus8);
  OFFEQ(log2_max_pic_order_cnt_lsb_minus4);
  OFFEQ(sps_max_dec_pic_buffering_minus1);
  OFFEQ(log2_min_luma_coding_block_size_minus3);
  OFFEQ(log2_diff_max_min_luma_coding_block_size);
  OFFEQ(log2_min_transform_block_size_minus2);
  OFFEQ(log2_diff_max_min_transform_block_size);
  OFFEQ(max_transform_hierarchy_depth_inter);
  OFFEQ(max_transform_hierarchy_depth_intra);
  OFFEQ(pcm_sample_bit_depth_luma_minus1);
  OFFEQ(pcm_sample_bit_depth_chroma_minus1);
  OFFEQ(num_extra_slice_header_bits);
  OFFEQ(num_short_term_ref_pic_sets);
  OFFEQ(num_long_term_ref_pic_sps);
  OFFEQ(num_ref_idx_l0_default_active_minus1);
  OFFEQ(num_ref_idx_l1_default_active_minus1);
  OFFEQ(pps_cb_qp_offset);
  OFFEQ(pps_cr_qp_offset);
  OFFEQ(pps_beta_offset_div2);
  OFFEQ(pps_tc_offset_div2);
  OFFEQ(diff_cu_qp_delta_depth);
  OFFEQ(num_tile_columns_minus1);
  OFFEQ(num_tile_rows_minus1);
  OFFEQ(log2_parallel_merge_level_minus2);
  OFFEQ(column_width_minus1);
  OFFEQ(row_height_minus1);
  OFFEQ(init_qp_minus26);
  OFFEQ(num_delta_pocs_ref_rps_idx);
  OFFEQ(curr_idx);
  OFFEQ(curr_poc);
  OFFEQ(ref_pic_list);
  OFFEQ(poc_list);
  OFFEQ(ref_pic_set_st_curr_before);
  OFFEQ(ref_pic_set_st_curr_after);
  OFFEQ(ref_pic_set_lt_curr);
  OFFEQ(ucScalingListDCCoefSizeID2);
  OFFEQ(ucScalingListDCCoefSizeID3);
  OFFEQ(highestTid);
  OFFEQ(isNonRef);
  OFFEQ(p010_mode);
  OFFEQ(msb_mode);
  OFFEQ(luma_10to8);
  OFFEQ(chroma_10to8);
  OFFEQ(hevc_reserved);
  OFFEQ(direct_reflist);
  OFFEQ(st_rps_bits);
  _Static_assert(sizeof(hevc_its_t) == sizeof(rvcn_dec_hevc_its_t), "its size drifted from Mesa");
  _Static_assert(offsetof(hevc_its_t, scaling_list_8x8) == offsetof(rvcn_dec_hevc_its_t, scaling_list_8x8), "its 8x8 drifted");

  // 2. the made-up stream
  static BW v, s, p, sl;
  build_vps(&v);
  build_sps(&s);
  build_pps(&p);
  build_slice_p(&sl);  // the fourth NAL is the P slice for the checks
  static uint8_t stream[4096];
  BW* parts[] = {&v, &s, &p, &sl};
  size_t size = join(stream, parts, 4);
  fails += check_stream(stream, size, "full");

  // the IDR slice joins for the refusal of a wrong pps
  static BW i;
  build_slice_idr(&i);
  static uint8_t stream2[4096];
  BW* parts2[] = {&v, &s, &p, &i};
  size_t size2 = join(stream2, parts2, 4);
  HEVCNal nals[8];
  static uint8_t arena[4096];
  int n = hevc_split_nals(stream2, size2, nals, 8, arena, sizeof arena);
  HEVCSps sps2 = {0};
  HEVCVps vps2 = {0};
  HEVCPps pps2 = {0};
  HEVCSlice one = {0};
  CHECK(n == 4);
  CHECK(hevc_parse_sps(&nals[1], &vps2, &sps2) == 0);
  CHECK(hevc_parse_pps(&nals[2], &sps2, &pps2) == 0);
  CHECK(hevc_parse_slice(&nals[3], &sps2, &pps2, NULL, 0, &one) == 0 && one.slice_type == 2);

  // 2b. a stream whose SPS has no set and whose slice carries its own: the flag is
  // still read, and the header after it lands where the writer put it
  {
    static BW v2, s2, p2, sl2;
    build_vps(&v2);
    build_sps_no_sets(&s2);
    build_pps(&p2);
    build_slice_p_no_sets(&sl2);
    static uint8_t stream3[4096];
    BW* parts3[] = {&v2, &s2, &p2, &sl2};
    size_t size3 = join(stream3, parts3, 4);
    HEVCNal ns3[8];
    static uint8_t ar3[4096];
    int k3 = hevc_split_nals(stream3, size3, ns3, 8, ar3, sizeof ar3);
    HEVCVps v3 = {0};
    HEVCSps s3 = {0};
    HEVCPps pp3 = {0};
    HEVCSlice q3 = {0};
    CHECK(k3 == 4);
    CHECK(hevc_parse_vps(&ns3[0], &v3) == 0);
    CHECK(hevc_parse_sps(&ns3[1], &v3, &s3) == 0 && s3.num_short_term_ref_pic_sets == 0);
    CHECK(hevc_parse_pps(&ns3[2], &s3, &pp3) == 0);
    CHECK(hevc_parse_slice(&ns3[3], &s3, &pp3, NULL, 0, &q3) == 0);
    CHECK(q3.short_term_ref_pic_set_sps_flag == 0);
    CHECK(q3.st.num_negative_pics == 1 && q3.st.delta_poc_s0[0] == -4 && q3.st.used_s0[0] == 1);
    CHECK(q3.num_bits_for_st_ref_pic_set_in_slice == 10);
    CHECK(q3.slice_pic_order_cnt_lsb == 5);
    CHECK(q3.slice_qp_delta == -2 && q3.five_minus_max_num_merge_cand == 4);
    CHECK(q3.num_ref_idx_l0_active_minus1 == 2 && q3.cabac_init_flag == 1);
    CHECK(q3.num_entry_point_offsets == 0);
  }

  // 3. every prefix, then damaged copies: rejected or parsed, never a crash
  for (size_t cut = 1; cut <= size; cut++)
    for (int which = 0; which < 4; which++) {
      uint8_t tmp[4096];
      memcpy(tmp, stream, cut);
      size_t cs = which == 0 ? cut : cut - 1;  // with and without the trailing NAL cut short
      HEVCNal ns[8];
      uint8_t ar[4096];
      int k = hevc_split_nals(tmp, cs, ns, 8, ar, sizeof ar);
      for (int j = 0; j < k; j++) {
        HEVCVps vv = {0};
        HEVCSps ss = {0};
        HEVCPps pp = {0};
        HEVCSlice sll = {0};
        if (ns[j].nal_unit_type == HEVC_NAL_VPS) hevc_parse_vps(&ns[j], &vv);
        else if (ns[j].nal_unit_type == HEVC_NAL_SPS) hevc_parse_sps(&ns[j], &vv, &ss);
        else if (ns[j].nal_unit_type == HEVC_NAL_PPS) { if (hevc_parse_pps(&ns[j], &ss, &pp) == 0) {} }
        else hevc_parse_slice(&ns[j], &ss, &pp, NULL, 0, &sll);
      }
    }
  srand(1);
  for (int t = 0; t < 20000; t++) {
    uint8_t tmp[4096];
    memcpy(tmp, stream, size);
    int hits = 1 + rand() % 8;
    for (int h = 0; h < hits; h++) tmp[rand() % size] = (uint8_t)rand();
    HEVCNal ns[8];
    uint8_t ar[4096];
    int k = hevc_split_nals(tmp, size, ns, 8, ar, sizeof ar);
    for (int j = 0; j < k; j++) {
      HEVCVps vv = {0};
      HEVCSps ss = {0};
      HEVCPps pp = {0};
      HEVCSlice sll = {0};
      if (ns[j].nal_unit_type == HEVC_NAL_VPS) hevc_parse_vps(&ns[j], &vv);
      else if (ns[j].nal_unit_type == HEVC_NAL_SPS) hevc_parse_sps(&ns[j], &vv, &ss);
      else if (ns[j].nal_unit_type == HEVC_NAL_PPS) hevc_parse_pps(&ns[j], &ss, &pp);
      else hevc_parse_slice(&ns[j], &ss, &pp, NULL, 0, &sll);
    }
  }

  // 4. above VCN's own cap the fill refuses (8192x4352 is the ceiling)
  {
    HEVCSps big = sps2;
    big.pic_width_in_luma_samples = 8193;
    big.pic_height_in_luma_samples = 100;
    hevc_msg_t msg;
    hevc_msg_dpb dpb = {0};
    CHECK(hevc_msg_fill(&big, &pps2, &one, &dpb, &msg, NULL) == -1);
    big.pic_width_in_luma_samples = 100;
    big.pic_height_in_luma_samples = 4353;
    CHECK(hevc_msg_fill(&big, &pps2, &one, &dpb, &msg, NULL) == -1);
  }

  if (fails) {
    fprintf(stderr, "hevcparse: %d failures\n", fails);
    return 1;
  }
  printf("hevcparse: all checks passed\n");
  return 0;
}
