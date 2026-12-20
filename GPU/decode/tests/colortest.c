// colortest: the colour of the decoded pictures, without the GPU. It checks:
//
//   1. CoreVideo names the H.273 code points the plug-ins use (BT.709,
//      BT.2020, PQ, HLG) and has no name for "unspecified";
//   2. AV1: the parser reads the colour config of a 10-bit sequence header,
//      and keeps the HDR_MDCV and HDR_CLL metadata OBUs; av1_hdr_mdcv and
//      av1_hdr_cll give the HEVC SEI layout CoreVideo takes (primaries
//      green, blue, red; 0.00002 and 0.0001 cd/m2 units);
//   3. AV1: a metadata OBU cut short, one of another type and one with a
//      broken type field change nothing and are not errors; a later one
//      replaces the earlier one;
//   4. VP9: a profile 2 key frame header gives color_space BT.2020 and
//      video range; a refused header leaves them as they were; color_space
//      names primaries and matrix, never the transfer; vpcC version 1 gives
//      its three code points, version 0 none;
//   5. the format description's colour extensions are read back into code
//      points, and the attachments set on a real pixel buffer are the names
//      and bytes asked for, and are taken off again.
//
// usage: colortest   (exit status 0 = pass)
#include <CoreMedia/CoreMedia.h>
#include <CoreVideo/CoreVideo.h>
#include <dlfcn.h>
#include <stdio.h>
#include <string.h>

#include "av1parse.h"
#include "dv10clip.h"
#include "obuwrite.h"
#include "vp9parse.h"
#include "vtcolor.h"

static int failures;
static void expect(const char* what, bool ok) {
  printf("%s %s\n", ok ? "PASS" : "FAIL", what);
  if (!ok) failures++;
}
static bool same(CFTypeRef a, CFTypeRef b) {
  return a == b || (a && b && CFEqual(a, b));
}

// Typical HDR10 mastering display (P3 primaries, D65, 1000 / 0.005 cd/m2),
// in AV1's fixed point, red, green, blue.
static const uint16_t kPX[3] = {44564, 17367, 9830};
static const uint16_t kPY[3] = {20972, 45220, 3932};
// The same in the HEVC SEI layout: G, B, R, white point, max, min.
static const uint8_t kMdcv[24] = {
    0x33, 0xc2, 0x86, 0xc4, 0x1d, 0x4c, 0x0b, 0xb8, 0x84, 0xd0, 0x3e, 0x80,
    0x3d, 0x13, 0x40, 0x42, 0x00, 0x98, 0x96, 0x80, 0x00, 0x00, 0x00, 0x32};

static int no_frames(void* ctx, AV1Parser* p, AV1ParseResult kind) {
  (void)ctx, (void)p, (void)kind;
  return -1;
}

static void test_names(void) {
  expect(
      "CoreVideo names H.273 primaries 1 and 9",
      same(vt_primaries_name(1), kCVImageBufferColorPrimaries_ITU_R_709_2) &&
          same(vt_primaries_name(9), kCVImageBufferColorPrimaries_ITU_R_2020));
  expect(
      "CoreVideo names transfer 1, 16 (PQ) and 18 (HLG)",
      same(vt_transfer_name(1), kCVImageBufferTransferFunction_ITU_R_709_2) &&
          same(vt_transfer_name(16),
               kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ) &&
          same(vt_transfer_name(18),
               kCVImageBufferTransferFunction_ITU_R_2100_HLG));
  expect("CoreVideo names matrix 1, 6 and 9",
         same(vt_matrix_name(1), kCVImageBufferYCbCrMatrix_ITU_R_709_2) &&
             same(vt_matrix_name(6), kCVImageBufferYCbCrMatrix_ITU_R_601_4) &&
             same(vt_matrix_name(9), kCVImageBufferYCbCrMatrix_ITU_R_2020));
  expect("matrix 5 (BT.470BG) is BT.601 too",
         same(vt_matrix_name(5), kCVImageBufferYCbCrMatrix_ITU_R_601_4));
  expect("a code point CoreVideo has only a made-up name for has none",
         !vt_primaries_name(4) && !vt_transfer_name(4) && !vt_matrix_name(8) &&
             vt_transfer_name(14));  // 14: BT.2020 10-bit, named as BT.709
  expect("unspecified (2) and not given (-1) have no name",
         !vt_primaries_name(2) && !vt_transfer_name(2) && !vt_matrix_name(2) &&
             !vt_primaries_name(-1) && !vt_transfer_name(-1) &&
             !vt_matrix_name(-1));
}

static void test_av1(void) {
  AV1Parser p;
  av1_parser_init(&p);
  uint8_t tu[512];
  size_t n = obu_sequence_header(tu, 0, 0, 10, 9, 16, 9, 0);
  n = obu_mdcv(tu, n, kPX, kPY, 20493, 21561, 1000 << 8, 82, 0);
  n = obu_cll(tu, n, 1000, 400);
  expect("AV1: a sequence header and HDR metadata parse",
         !av1_parse_temporal_unit(&p, tu, n, no_frames, NULL));
  expect("AV1: 10 bits, BT.2020 PQ, video range",
         p.seq.valid && p.seq.BitDepth == 10 &&
             p.seq.color_description_present_flag &&
             p.seq.color_primaries == 9 &&
             p.seq.transfer_characteristics == 16 &&
             p.seq.matrix_coefficients == 9 && p.seq.color_range == 0);
  uint8_t m[24], c[4];
  expect("AV1: the mastering display in the HEVC SEI layout",
         av1_hdr_mdcv(&p.hdr, m) && !memcmp(m, kMdcv, 24));
  static const uint8_t kCll[4] = {0x03, 0xe8, 0x01, 0x90};
  expect("AV1: the content light level in the HEVC SEI layout",
         av1_hdr_cll(&p.hdr, c) && !memcmp(c, kCll, 4));

  // Damaged or other metadata: nothing changes, no error.
  AV1HdrMetadata before = p.hdr;
  n = obu_mdcv(tu, 0, kPX, kPY, 1, 1, 1, 1, 1);  // one byte short
  uint8_t other[3] = {4, 0xb5, 0};               // ITU-T T.35
  n = obu_append(tu, n, 5, other, sizeof(other));
  uint8_t badType[2] = {0x80, 0x80};  // leb128 that never ends
  n = obu_append(tu, n, 5, badType, sizeof(badType));
  uint8_t cutCll[4] = {1, 0, 1, 0};  // type + 3 bytes
  n = obu_append(tu, n, 5, cutCll, sizeof(cutCll));
  n = obu_append(tu, n, 5, other, 0);  // no payload at all
  expect("AV1: cut, unknown and broken metadata OBUs are not errors",
         !av1_parse_temporal_unit(&p, tu, n, no_frames, NULL));
  expect("AV1: ... and change nothing",
         !memcmp(&before, &p.hdr, sizeof(before)));
  n = obu_cll(tu, 0, 4000, 1000);
  av1_parse_temporal_unit(&p, tu, n, no_frames, NULL);
  expect(
      "AV1: a later light level replaces the earlier, the mastering "
      "display stays",
      p.hdr.max_cll == 4000 && p.hdr.max_fall == 1000 && p.hdr.has_mdcv);
  AV1HdrMetadata none = {0};
  expect("AV1: no metadata, no bytes",
         !av1_hdr_mdcv(&none, m) && !av1_hdr_cll(&none, c));
  // Rounding and limits: 1.0 in 0.16 is over HEVC's 50000; 0.5 is 25000.
  AV1HdrMetadata edge = {.has_mdcv = true,
                         .primary_x = {65535, 32768, 0},
                         .luminance_max = UINT32_MAX,
                         .luminance_min = UINT32_MAX};
  av1_hdr_mdcv(&edge, m);
  expect("AV1: chromaticity stays within 0..50000, luminance within 32 bits",
         m[8] == 0xc3 && m[9] == 0x4f &&        // red x 65535 -> 49999
             m[0] == 0x61 && m[1] == 0xa8 &&    // green x 0.5 -> 25000
             m[16] == 0xff && m[19] == 0xff &&  // max saturates
             m[20] == 0x9c && m[23] == 0xff);   // min fits: 0x9c3fffff
  av1_parser_free(&p);

  // A 12-bit profile 2 header reads as 12 bits (vcnav1.c refuses it).
  av1_parser_init(&p);
  n = obu_sequence_header(tu, 0, 2, 12, 9, 16, 9, 0);
  expect("AV1: a 12-bit profile 2 header reads as 12 bits",
         !av1_parse_temporal_unit(&p, tu, n, no_frames, NULL) &&
             p.seq.BitDepth == 12 && p.seq.seq_profile == 2);
  av1_parser_free(&p);
}

// A VP9 profile 2 key frame, 10 bits, color_space and range as given; w x h
// active picture, and render_w x render_h when different from it.
typedef struct {
  uint8_t d[64];
  size_t pos;
} BW;
static void put(BW* w, uint32_t v, int n) {
  for (int i = n - 1; i >= 0; i--, w->pos++)
    if (v >> i & 1) w->d[w->pos >> 3] |= (uint8_t)(0x80 >> (w->pos & 7));
}
static size_t vp9_key_frame_sized(uint8_t* out, int color_space, int range,
                                  int fw, int fh, int rw, int rh) {
  BW w = {{0}, 0};
  put(&w, 2, 2);          // frame_marker
  put(&w, 0, 1);          // profile_low_bit
  put(&w, 1, 1);          // profile_high_bit: profile 2
  put(&w, 0, 1);          // show_existing_frame
  put(&w, 0, 1);          // key frame
  put(&w, 1, 1);          // show_frame
  put(&w, 0, 1);          // error_resilient_mode
  put(&w, 0x498342, 24);  // sync code
  put(&w, 0, 1);          // ten_or_twelve_bit: 10
  put(&w, (uint32_t)color_space, 3);
  put(&w, (uint32_t)range, 1);
  put(&w, (uint32_t)(fw - 1), 16);  // frame_width_minus_1
  put(&w, (uint32_t)(fh - 1), 16);  // frame_height_minus_1
  int differ = rw != fw || rh != fh;
  put(&w, differ, 1);  // render_and_frame_size_different
  if (differ) {
    put(&w, (uint32_t)(rw - 1), 16);
    put(&w, (uint32_t)(rh - 1), 16);
  }
  put(&w, 1, 1);    // refresh_frame_context
  put(&w, 1, 1);    // frame_parallel_decoding_mode
  put(&w, 0, 2);    // frame_context_idx
  put(&w, 10, 6);   // filter_level
  put(&w, 0, 3);    // sharpness
  put(&w, 0, 1);    // loop_filter_delta_enabled
  put(&w, 60, 8);   // base_q_idx
  put(&w, 0, 3);    // no delta_q
  put(&w, 0, 1);    // segmentation_enabled
  put(&w, 0, 1);    // log2_tile_rows: one tile
  put(&w, 1, 16);   // header_size_in_bytes
  size_t n = (w.pos + 7) >> 3;
  memcpy(out, w.d, n);
  out[n] = 0;      // compressed header
  out[n + 1] = 0;  // tile data
  return n + 2;
}
static size_t vp9_key_frame(uint8_t* out, int color_space, int range) {
  return vp9_key_frame_sized(out, color_space, range, 64, 64, 64, 64);
}

static void test_vp9(void) {
  VP9Parser p;
  vp9_parser_init(&p);
  expect("VP9: no colour config read yet",
         p.color_space == -1 && p.color_range == -1);
  uint8_t f[64];
  size_t n = vp9_key_frame(f, 5, 0);
  int r = vp9_parse_frame_header(&p, f, n);
  if (r) printf("  (%s)\n", p.err);
  expect("VP9: a profile 2 BT.2020 key frame header parses, 10 bits",
         !r && p.fh.bit_depth == 10 && p.fh.profile == 2);
  expect("VP9: color_space BT.2020, video range",
         p.color_space == 5 && p.color_range == 0);
  n = vp9_key_frame(f, 2, 1);
  expect("VP9: a header cut after its colour config is refused",
         vp9_parse_frame_header(&p, f, 12) != 0);
  expect("VP9: ... and keeps the earlier colour",
         p.color_space == 5 && p.color_range == 0);
  VcnColor c;
  vcn_color_from_vp9(5, &c);
  expect("VP9: BT.2020 names primaries and matrix 9, no transfer",
         c.primaries == 9 && c.matrix == 9 && c.transfer == -1 && !c.has_mdcv &&
             !c.has_cll);
  vcn_color_from_vp9(1, &c);
  expect("VP9: BT.601 names the matrix only",
         c.matrix == 6 && c.primaries == -1 && c.transfer == -1);
  vcn_color_from_vp9(7, &c);
  expect("VP9: RGB and unknown name nothing",
         c.matrix == -1 && c.primaries == -1);
  const uint8_t v1[12] = {1, 0, 0, 0, 2, 51, 0xa0, 9, 16, 9, 0, 0};
  vcn_color_from_vpcC(v1, sizeof(v1), &c);
  expect("vpcC version 1 gives its code points",
         c.primaries == 9 && c.transfer == 16 && c.matrix == 9);
  const uint8_t v0[12] = {0, 0, 0, 0, 2, 51, 0xa0, 9, 16, 9, 0, 0};
  vcn_color_from_vpcC(v0, sizeof(v0), &c);
  VcnColor e;
  vcn_color_from_vpcC(v1, 9, &e);  // too short for the matrix
  expect("vpcC version 0 or cut short gives nothing",
         c.primaries == -1 && c.transfer == -1 && c.matrix == -1 &&
             e.primaries == -1);

  // Render size from the stream: the frame's pixels get their aspect ratio,
  // and the reference slot carries it for show_existing.
  vp9_parser_init(&p);
  n = vp9_key_frame_sized(f, 5, 0, 64, 48, 80, 48);
  r = vp9_parse_frame_header(&p, f, n);
  if (r) printf("  (%s)\n", p.err);
  expect("VP9: a 64x48 frame with an 80x48 render size parses",
         !r && p.fh.width == 64 && p.fh.height == 48 &&
             p.fh.render_width == 80 && p.fh.render_height == 48);
  int slot = 0;
  vp9_frame_done(&p, slot);
  expect("VP9: the reference slot keeps the render size",
         p.ref[0].valid && p.ref[0].render_width == 80 &&
             p.ref[0].render_height == 48);
  n = vp9_key_frame_sized(f, 5, 0, 64, 48, 64, 48);
  r = vp9_parse_frame_header(&p, f, n);
  expect("VP9: no render size coded gives the frame size",
         !r && p.fh.render_width == 64 && p.fh.render_height == 48);
}

// One AV1 metadata OBU carrying one provider payload, with or without the OBU
// trailing 0x80 byte.
static size_t hdr10plus_obu(uint8_t* out, const uint8_t* hp, size_t n,
                            bool trailing) {
  return obu_t35(out, 0, hp, n, trailing);
}

// A Dolby Vision Profile 10 RPU in an AV1 ITU-T T.35 EMDF metadata OBU, as
// an encoder writes it: country 0xB5, provider 0x003B, oriented 0x00000800,
// emdf_version 0, key_id 6, payload_id payload (31, 6 + more, 1 + end), four
// zero flags, discard_unknown_payload 1, variable payload size (one or two
// 8-bit chunks), the RPU, end payload_id 0, protection_length_primary 1,
// secondary 0 and 8 zero protection bits, then the OBU trailing one bit.
typedef struct {
  uint8_t* d;
  size_t cap, pos;
} LBW;
static void lput(LBW* w, uint32_t v, int n) {
  for (int i = n - 1; i >= 0; i--, w->pos++)
    if (v >> i & 1) w->d[w->pos >> 3] |= (uint8_t)(0x80 >> (w->pos & 7));
}
static size_t dv_rpu_obu(uint8_t* dst, size_t cap, const uint8_t* rpu,
                         size_t rpuLen) {
  uint8_t payload[2048];
  memset(payload, 0, sizeof(payload));
  payload[0] = 4;     // METADATA_TYPE_ITUT_T35
  payload[1] = 0xB5;  // country_code USA
  LBW w = {payload + 2, sizeof(payload) - 2, 0};
  lput(&w, 0x003Bu, 16);        // terminal_provider_code Dolby
  lput(&w, 0x00000800u, 32);    // provider_oriented_code
  lput(&w, 0u, 2);              // emdf_version
  lput(&w, 6u, 3);              // key_id
  lput(&w, 31u, 5);             // payload_id
  lput(&w, 6u, 5);              // payload_id extension 1
  lput(&w, 1u, 1);
  lput(&w, 1u, 5);              // payload_id extension 2
  lput(&w, 0u, 1);
  lput(&w, 0u, 4);              // sample/duration/group/codecdata flags
  lput(&w, 1u, 1);              // discard_unknown_payload
  if (rpuLen < 256) {
    lput(&w, (uint32_t)rpuLen, 8);
    lput(&w, 0u, 1);
  } else {
    lput(&w, (uint32_t)((rpuLen - 256) >> 8), 8);
    lput(&w, 1u, 1);
    lput(&w, (uint32_t)((rpuLen - 256) & 0xFFu), 8);
    lput(&w, 0u, 1);
  }
  for (size_t i = 0; i < rpuLen; i++) lput(&w, rpu[i], 8);
  lput(&w, 0u, 5);  // end payload_id
  lput(&w, 1u, 2);  // protection_length_primary
  lput(&w, 0u, 2);  // protection_length_secondary
  lput(&w, 0u, 8);  // protection_bits_primary
  lput(&w, 1u, 1);  // trailing_one_bit
  while (w.pos & 7) lput(&w, 0u, 1);
  size_t plen = 2 + (w.pos >> 3);
  if (plen + 8 > cap) return 0;
  uint8_t obu[2048];
  memcpy(obu, payload, plen);
  return obu_append(dst, 0, 5, obu, plen);
}

static int count_shown(void* ctx, AV1Parser* p, AV1ParseResult kind) {
  (void)p;
  (void)kind;
  if (ctx) ++*(int*)ctx;
  return 0;
}

static void test_hdr_metadata_and_geometry(void) {
  // 1. HDR10+ OBU, larger than 256 bytes so its size field has two LEB128 bytes,
  //    matches CoreMedia byte for byte; malformed headers are refused.
  uint8_t hp[300];
  static const uint8_t hpHeader[8] = {0xB5, 0x00, 0x3C, 0x00,
                                      0x01, 0x04, 0x01, 0x40};
  memcpy(hp, hpHeader, 8);
  for (size_t i = 8; i < sizeof(hp); i++) hp[i] = (uint8_t)(i * 7u + 3u);
  uint8_t tu[1024];
  size_t tn = hdr10plus_obu(tu, hp, sizeof(hp), true);
  AV1Parser p;
  av1_parser_init(&p);
  uint8_t out[600] = {0};
  size_t outLen = 0;
  bool ok = !av1_parse_temporal_unit(&p, tu, tn, count_shown, NULL) &&
            av1_hdr_hdr10plus(&p.hdr, out, sizeof(out), &outLen) &&
            outLen == sizeof(hp) && !memcmp(out, hp, sizeof(hp));
  typedef OSStatus (*CopyHpFn)(const uint8_t*, size_t, CFDataRef*);
  typedef OSStatus (*CopyDvFn)(const uint8_t*, size_t, size_t*, CFDataRef*);
  CopyHpFn cmHp = (CopyHpFn)dlsym(
      RTLD_DEFAULT, "FigAV1Bridge_CopyITU_T_T35MetadataHDR10PlusMetadata");
  CopyDvFn cmDv = (CopyDvFn)dlsym(
      RTLD_DEFAULT,
      "FigAV1Bridge_CopyITU_T_T35MetadataDolbyVisionRPURawByteSequence");
  uint8_t raw[1024];
  size_t rn = hdr10plus_obu(raw, hp, sizeof(hp), false);
  if (cmHp) {
    CFDataRef d = NULL;
    OSStatus sr = cmHp(raw, rn, &d);
    ok = ok && sr == noErr && d &&
         CFDataGetLength(d) == (CFIndex)sizeof(hp) &&
         !memcmp(CFDataGetBytePtr(d), hp, sizeof(hp));
    if (d) CFRelease(d);
  }
  expect("AV1: 300-byte HDR10+ matches CoreMedia byte-for-byte", ok);
  av1_parser_free(&p);

  static const uint8_t bad[3][8] = {
      {0xB5, 0x00, 0x3C, 0x00, 0x01, 0x04, 0x02, 0x40},  // app_ver 2
      {0xB5, 0x00, 0x3C, 0x00, 0x01, 0x04, 0x01, 0x80},  // num_windows 2
      {0xB5, 0x00, 0x3C, 0x00, 0x01, 0x04, 0x01, 0x40},  // 8 bytes, too short
  };
  bool rejected = true;
  for (int i = 0; i < 3; i++) {
    uint8_t b[9] = {0};
    memcpy(b, bad[i], 8);
    tn = hdr10plus_obu(tu, b, i == 2 ? 8 : 9, true);
    av1_parser_init(&p);
    av1_parse_temporal_unit(&p, tu, tn, count_shown, NULL);
    if (av1_hdr_hdr10plus(&p.hdr, out, sizeof(out), &outLen)) rejected = false;
    av1_parser_free(&p);
  }
  expect("AV1: HDR10+ with a bad app_ver, num_windows or short is refused",
         rejected);

  // 2. Dolby Vision RPU, short and 300 bytes (two payload-size chunks), with
  //    emulation prevention, matches CoreMedia byte for byte.
  static const uint8_t shortRpu[] = {0x01, 0x00, 0x00, 0x00, 0x00, 0x00,
                                     0x01, 0x00, 0x00, 0x02, 0x00, 0x00,
                                     0x03, 0x00, 0x00, 0x04, 0xAA, 0x55};
  uint8_t longRpu[300];
  for (size_t i = 0; i < sizeof(longRpu); i++)
    longRpu[i] = (i % 19 == 0 || i % 19 == 1) ? 0x00 : (uint8_t)i;
  const uint8_t* rpus[2] = {shortRpu, longRpu};
  size_t rlens[2] = {sizeof(shortRpu), sizeof(longRpu)};
  for (int i = 0; i < 2; i++) {
    uint8_t dv[1024];
    size_t dn = dv_rpu_obu(dv, sizeof(dv), rpus[i], rlens[i]);
    av1_parser_init(&p);
    uint8_t dvOut[AV1_MAX_DVRPU_BYTES] = {0};
    size_t dvLen = 0;
    bool good = dn > 0 &&
                !av1_parse_temporal_unit(&p, dv, dn, count_shown, NULL) &&
                av1_hdr_dvrpu(&p.hdr, dvOut, sizeof(dvOut), &dvLen) &&
                dvLen > rlens[i] && dvOut[0] == 0x19;
    if (cmDv) {
      size_t cmLen = 0;
      CFDataRef d = NULL;
      OSStatus sr = cmDv(dv, dn, &cmLen, &d);
      good = good && sr == noErr && d && cmLen == dvLen &&
             CFDataGetLength(d) == (CFIndex)dvLen &&
             !memcmp(CFDataGetBytePtr(d), dvOut, dvLen);
      if (d) CFRelease(d);
    }
    expect(i == 0 ? "AV1: short Dolby Vision RPU matches CoreMedia"
                  : "AV1: 300-byte Dolby Vision RPU matches CoreMedia",
           good);
    av1_parser_free(&p);
  }

  // 3. HDR10+ and Dolby Vision belong to the frame shown with them: the next
  //    temporal unit without its own has none.
  static const uint8_t frameTu[] = {
      0x0a, 0x08, 0x18, 0x3f, 0xc0, 0x0f, 0xc0, 0x0f, 0xc0,
      0x00, 0x32, 0x06, 0x16, 0x40, 0x00, 0x00, 0x00, 0x55};
  uint8_t tu2[1024];
  size_t t1 = hdr10plus_obu(tu2, hp, sizeof(hp), true);
  size_t dvn = dv_rpu_obu(tu2 + t1, sizeof(tu2) - t1, shortRpu,
                          sizeof(shortRpu));
  t1 += dvn;
  memcpy(tu2 + t1, frameTu, sizeof(frameTu));
  t1 += sizeof(frameTu);
  int shown = 0;
  av1_parser_init(&p);
  bool perFrame =
      !av1_parse_temporal_unit(&p, tu2, t1, count_shown, &shown) &&
      shown == 1 && av1_hdr_hdr10plus(&p.hdr, out, sizeof(out), &outLen) &&
      outLen == sizeof(hp) && p.hdr.has_dvrpu && p.hdr.dvrpu_len > 0;
  bool cleared =
      !av1_parse_temporal_unit(&p, frameTu, sizeof(frameTu), count_shown,
                               &shown) &&
      shown == 2 && !av1_hdr_hdr10plus(&p.hdr, out, sizeof(out), &outLen) &&
      !av1_hdr_dvrpu(&p.hdr, out, sizeof(out), &outLen);
  expect("AV1: HDR10+ and Dolby Vision hold for the shown frame only",
         perFrame && cleared);
  av1_parser_free(&p);

  // 4. Pixel buffer attachments: exact bytes under CoreVideo's keys, removed
  //    when the next picture has none, and geometry with padded buffers.
  CVPixelBufferRef pb = NULL;
  CVPixelBufferCreate(NULL, 80, 64,
                      kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, NULL,
                      &pb);
  VcnColor c;
  vcn_color_clear(&c);
  static const uint8_t dvSample[] = {0x19, 0x01, 0x00, 0x00, 0x03, 0x00};
  static const uint8_t hpSample[] = {0xB5, 0x00, 0x3C, 0x00,
                                     0x01, 0x04, 0x01, 0x40, 0x00};
  c.has_dvrpu = true;
  memcpy(c.dvrpu, dvSample, sizeof(dvSample));
  c.dvrpu_len = sizeof(dvSample);
  c.has_hdr10plus = true;
  memcpy(c.hdr10plus, hpSample, sizeof(hpSample));
  c.hdr10plus_len = sizeof(hpSample);
  vt_color_attach(pb, &c);
  CFTypeRef dv = CVBufferCopyAttachment(pb, CFSTR("DolbyVisionRPUData"), NULL);
  CFTypeRef hpa = CVBufferCopyAttachment(pb, CFSTR("HDR10PlusData"), NULL);
  expect("attach: DolbyVisionRPUData and HDR10PlusData with exact bytes",
         vt_dvrpu_key() &&
             CFEqual(vt_dvrpu_key(), CFSTR("DolbyVisionRPUData")) &&
             vt_hdr10plus_key() &&
             CFEqual(vt_hdr10plus_key(), CFSTR("HDR10PlusData")) && dv &&
             CFDataGetLength(dv) == (CFIndex)sizeof(dvSample) &&
             !memcmp(CFDataGetBytePtr(dv), dvSample, sizeof(dvSample)) &&
             hpa && CFDataGetLength(hpa) == (CFIndex)sizeof(hpSample) &&
             !memcmp(CFDataGetBytePtr(hpa), hpSample, sizeof(hpSample)));
  CFDictionaryRef prop =
      CVBufferCopyAttachments(pb, kCVAttachmentMode_ShouldPropagate);
  expect("attach: the per-frame HDR metadata propagates",
         prop && same(CFDictionaryGetValue(prop, CFSTR("DolbyVisionRPUData")),
                      dv) &&
             same(CFDictionaryGetValue(prop, CFSTR("HDR10PlusData")), hpa));
  if (prop) CFRelease(prop);
  if (dv) CFRelease(dv);
  if (hpa) CFRelease(hpa);
  vcn_color_clear(&c);
  vt_color_attach(pb, &c);
  dv = CVBufferCopyAttachment(pb, CFSTR("DolbyVisionRPUData"), NULL);
  hpa = CVBufferCopyAttachment(pb, CFSTR("HDR10PlusData"), NULL);
  expect("attach: a picture without them clears both on pool reuse",
         !dv && !hpa);
  if (dv) CFRelease(dv);
  if (hpa) CFRelease(hpa);

  VcnGeometry g = {.frameW = 64, .frameH = 48, .renderW = 80, .renderH = 48};
  vt_geometry_attach(pb, &g);
  CFDictionaryRef ca = (CFDictionaryRef)CVBufferCopyAttachment(
      pb, kCVImageBufferCleanApertureKey, NULL);
  CFDictionaryRef par = (CFDictionaryRef)CVBufferCopyAttachment(
      pb, kCVImageBufferPixelAspectRatioKey, NULL);
  double hoff = 0, voff = 0;
  int32_t caW = 0, caH = 0, hs = 0, vs = 0;
  if (ca) {
    CFNumberGetValue(
        CFDictionaryGetValue(ca, kCVImageBufferCleanApertureWidthKey),
        kCFNumberSInt32Type, &caW);
    CFNumberGetValue(
        CFDictionaryGetValue(ca, kCVImageBufferCleanApertureHeightKey),
        kCFNumberSInt32Type, &caH);
    CFNumberGetValue(
        CFDictionaryGetValue(ca, kCVImageBufferCleanApertureHorizontalOffsetKey),
        kCFNumberDoubleType, &hoff);
    CFNumberGetValue(
        CFDictionaryGetValue(ca, kCVImageBufferCleanApertureVerticalOffsetKey),
        kCFNumberDoubleType, &voff);
  }
  if (par) {
    CFNumberGetValue(
        CFDictionaryGetValue(
            par, kCVImageBufferPixelAspectRatioHorizontalSpacingKey),
        kCFNumberSInt32Type, &hs);
    CFNumberGetValue(
        CFDictionaryGetValue(
            par, kCVImageBufferPixelAspectRatioVerticalSpacingKey),
        kCFNumberSInt32Type, &vs);
  }
  expect("geometry: 64x48 in an 80x64 surface crops with -8,-8 offsets",
         ca && caW == 64 && caH == 48 && hoff == -8.0 && voff == -8.0);
  expect("geometry: render 80x48 gives PAR 5:4", par && hs == 5 && vs == 4);

  // CoreMedia reads the same CleanAperture and puts the crop at the top-left
  // corner of the padded surface, where the picture is.
  CFDictionaryRef atts =
      CVBufferCopyAttachments(pb, kCVAttachmentMode_ShouldPropagate);
  CMVideoFormatDescriptionRef fmt = NULL;
  CMVideoFormatDescriptionCreate(NULL, kCMVideoCodecType_AV1, 80, 64, atts,
                                 &fmt);
  CGRect r = fmt ? CMVideoFormatDescriptionGetCleanAperture(fmt, true)
                 : CGRectZero;
  expect(
      "geometry: CoreMedia puts the padded buffer's crop at the top-left",
      fmt && r.origin.x == 0 && r.origin.y == 0 && r.size.width == 64 &&
          r.size.height == 48);
  if (fmt) CFRelease(fmt);
  if (atts) CFRelease(atts);
  if (ca) CFRelease(ca);
  if (par) CFRelease(par);

  // Odd padding: the half offsets are fractional and the crop still starts at
  // the top-left.
  CVPixelBufferRef odd = NULL;
  CVPixelBufferCreate(NULL, 67, 53,
                      kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, NULL,
                      &odd);
  VcnGeometry go = {.frameW = 64, .frameH = 48};
  vt_geometry_attach(odd, &go);
  ca = (CFDictionaryRef)CVBufferCopyAttachment(
      odd, kCVImageBufferCleanApertureKey, NULL);
  hoff = voff = 0;
  if (ca) {
    CFNumberGetValue(
        CFDictionaryGetValue(ca, kCVImageBufferCleanApertureHorizontalOffsetKey),
        kCFNumberDoubleType, &hoff);
    CFNumberGetValue(
        CFDictionaryGetValue(ca, kCVImageBufferCleanApertureVerticalOffsetKey),
        kCFNumberDoubleType, &voff);
  }
  atts = CVBufferCopyAttachments(odd, kCVAttachmentMode_ShouldPropagate);
  fmt = NULL;
  CMVideoFormatDescriptionCreate(NULL, kCMVideoCodecType_AV1, 67, 53, atts,
                                 &fmt);
  r = fmt ? CMVideoFormatDescriptionGetCleanAperture(fmt, true) : CGRectZero;
  expect(
      "geometry: odd padding gives -1.5,-2.5 offsets and a top-left crop",
      ca && hoff == -1.5 && voff == -2.5 && fmt && r.origin.x == 0 &&
          r.origin.y == 0 && r.size.width == 64 && r.size.height == 48);
  if (fmt) CFRelease(fmt);
  if (atts) CFRelease(atts);
  if (ca) CFRelease(ca);
  vt_geometry_attach(odd, NULL);
  ca = (CFDictionaryRef)CVBufferCopyAttachment(
      odd, kCVImageBufferCleanApertureKey, NULL);
  expect("geometry: no geometry removes CleanAperture", !ca);
  if (ca) CFRelease(ca);
  CVPixelBufferRelease(odd);

  VcnGeometry full = {.frameW = 80, .frameH = 64,
                      .renderW = 80, .renderH = 64};
  vt_geometry_attach(pb, &full);
  ca = (CFDictionaryRef)CVBufferCopyAttachment(
      pb, kCVImageBufferCleanApertureKey, NULL);
  par = (CFDictionaryRef)CVBufferCopyAttachment(
      pb, kCVImageBufferPixelAspectRatioKey, NULL);
  expect("geometry: a full square-pixel frame clears CleanAperture and PAR",
         !ca && !par);
  if (ca) CFRelease(ca);
  if (par) CFRelease(par);
  CVPixelBufferRelease(pb);
}


// The first frame of Izzy's DVprofile10.mkv clip, cut to IVF. Its metadata OBUs
// are the ones the stream carries; the expected attachment bytes were recorded
// from a decode of that frame (and match the other decoder).
static void test_dv10_clip(void) {
  uint8_t tu[512];
  size_t tn = 0;
  memcpy(tu + tn, kDv10DvObu, sizeof(kDv10DvObu));
  tn += sizeof(kDv10DvObu);
  memcpy(tu + tn, kDv10HpObu, sizeof(kDv10HpObu));
  tn += sizeof(kDv10HpObu);
  AV1Parser p;
  av1_parser_init(&p);
  uint8_t dv[AV1_MAX_DVRPU_BYTES] = {0}, hp[256] = {0};
  size_t dvLen = 0, hpLen = 0;
  bool ok = !av1_parse_temporal_unit(&p, tu, tn, count_shown, NULL) &&
            av1_hdr_dvrpu(&p.hdr, dv, sizeof(dv), &dvLen) &&
            dvLen == sizeof(kDv10DvBytes) &&
            !memcmp(dv, kDv10DvBytes, dvLen) &&
            av1_hdr_hdr10plus(&p.hdr, hp, sizeof(hp), &hpLen) &&
            hpLen == sizeof(kDv10HpBytes) &&
            !memcmp(hp, kDv10HpBytes, hpLen);
  expect("AV1: DVprofile10.mkv frame 0 gives recorded Dolby Vision and HDR10+ bytes",
         ok);
  av1_parser_free(&p);
}

static void test_attach(void) {
  CFMutableDictionaryRef ext =
      CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks,
                                &kCFTypeDictionaryValueCallBacks);
  CFDictionarySetValue(ext, kCMFormatDescriptionExtension_ColorPrimaries,
                       kCMFormatDescriptionColorPrimaries_ITU_R_2020);
  CFDictionarySetValue(ext, kCMFormatDescriptionExtension_TransferFunction,
                       kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG);
  CFDictionarySetValue(ext, kCMFormatDescriptionExtension_YCbCrMatrix,
                       CFSTR("not a matrix CoreVideo knows"));
  CFDataRef md = CFDataCreate(NULL, kMdcv, 24);
  CFDataRef shortCll = CFDataCreate(NULL, kMdcv, 3);
  CFDictionarySetValue(
      ext, kCMFormatDescriptionExtension_MasteringDisplayColorVolume, md);
  CFDictionarySetValue(ext, kCMFormatDescriptionExtension_ContentLightLevelInfo,
                       shortCll);
  CMVideoFormatDescriptionRef fmt = NULL;
  CMVideoFormatDescriptionCreate(NULL, kCMVideoCodecType_AV1, 64, 64, ext,
                                 &fmt);
  VcnColor c;
  vt_color_from_format(fmt, &c);
  expect("format: primaries 9, transfer 18 (HLG), an unknown matrix is none",
         c.primaries == 9 && c.transfer == 18 && !vt_matrix_name(c.matrix));
  expect(
      "format: a 24-byte mastering display is taken, a 3-byte light "
      "level is not",
      c.has_mdcv && !memcmp(c.mdcv, kMdcv, 24) && !c.has_cll);

  CVPixelBufferRef pb = NULL;
  CVPixelBufferCreate(NULL, 16, 16,
                      kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, NULL,
                      &pb);
  c.matrix = 9;
  c.has_cll = true;
  memcpy(c.cll, "\x03\xe8\x01\x90", 4);
  vt_color_attach(pb, &c);
  CFTypeRef p = CVBufferCopyAttachment(pb, kCVImageBufferColorPrimariesKey,
                                       NULL),
            t = CVBufferCopyAttachment(pb, kCVImageBufferTransferFunctionKey,
                                       NULL),
            mx = CVBufferCopyAttachment(pb, kCVImageBufferYCbCrMatrixKey, NULL),
            mm = CVBufferCopyAttachment(
                pb, kCVImageBufferMasteringDisplayColorVolumeKey, NULL),
            cl = CVBufferCopyAttachment(
                pb, kCVImageBufferContentLightLevelInfoKey, NULL);
  expect("attach: BT.2020, HLG, BT.2020 on the pixel buffer",
         same(p, kCVImageBufferColorPrimaries_ITU_R_2020) &&
             same(t, kCVImageBufferTransferFunction_ITU_R_2100_HLG) &&
             same(mx, kCVImageBufferYCbCrMatrix_ITU_R_2020));
  expect("attach: the 24 and 4 bytes as given",
         same(mm, md) && cl && CFDataGetLength(cl) == 4);
  CFDictionaryRef prop =
      CVBufferCopyAttachments(pb, kCVAttachmentMode_ShouldPropagate);
  expect("attach: they propagate",
         prop && CFDictionaryGetValue(prop, kCVImageBufferColorPrimariesKey) &&
             CFDictionaryGetValue(
                 prop, kCVImageBufferMasteringDisplayColorVolumeKey));
  if (prop) CFRelease(prop);
  for (CFTypeRef *v = (CFTypeRef[]){p, t, mx, mm, cl}, *end = v + 5; v < end;
       v++)
    if (*v) CFRelease(*v);
  VcnColor none;
  vcn_color_clear(&none);
  vt_color_attach(pb, &none);
  prop = CVBufferCopyAttachments(pb, kCVAttachmentMode_ShouldPropagate);
  expect("attach: nothing given takes every colour attachment off",
         !prop ||
             (!CFDictionaryGetValue(prop, kCVImageBufferColorPrimariesKey) &&
              !CFDictionaryGetValue(prop, kCVImageBufferTransferFunctionKey) &&
              !CFDictionaryGetValue(prop, kCVImageBufferYCbCrMatrixKey) &&
              !CFDictionaryGetValue(
                  prop, kCVImageBufferMasteringDisplayColorVolumeKey) &&
              !CFDictionaryGetValue(prop,
                                    kCVImageBufferContentLightLevelInfoKey)));
  if (prop) CFRelease(prop);
  CVPixelBufferRelease(pb);
  CFRelease(fmt);
  CFRelease(md);
  CFRelease(shortCll);
  CFRelease(ext);
}

int main(void) {
  setvbuf(stdout, NULL, _IOLBF, 0);
  test_names();
  test_av1();
  test_vp9();
  test_attach();
  test_dv10_clip();
  test_hdr_metadata_and_geometry();
  printf("%s\n", failures ? "FAIL" : "PASS colortest");
  return failures ? 1 : 0;
}
