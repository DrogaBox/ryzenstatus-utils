// Colour attachments for the pictures a decoder plug-in hands to
// VideoToolbox: primaries, transfer function, YCbCr matrix, and the HDR
// metadata (mastering display colour volume, content light level). Without
// them a BT.2020 PQ picture is shown as an untagged one: washed out, and the
// display never switches to HDR.
//
// Each value comes from the first source that gives one CoreVideo knows: the
// plug-in says in which order it asks the stream (common/vcncolor.h, filled
// by the decoder session) and the container (the format description
// VideoToolbox started the session with). Code points are turned into
// CoreVideo's names by CoreVideo itself (CV*GetStringForIntegerCodePoint), so
// they map the way Apple's own decoders map them.
#pragma once
#include <CoreMedia/CoreMedia.h>
#include <CoreVideo/CoreVideo.h>
#include <dlfcn.h>

#include "vcncolor.h"

// CoreVideo's key for a picture's HDR10+ (SMPTE ST 2094-40) payload,
// "HDR10PlusData", and for a Dolby Vision RPU, "DolbyVisionRPUData". CoreVideo
// exports both; no header declares them, so they are looked up at run time. On
// a macOS without one, nothing of that kind is attached.
static CFStringRef vt_corevideo_data_key(const char* name) {
  CFStringRef* sym = (CFStringRef*)dlsym(RTLD_DEFAULT, name);
  return sym ? *sym : NULL;
}
static CFStringRef vt_hdr10plus_key(void) {
  return vt_corevideo_data_key("kCVImageBufferHDR10PlusDataKey");
}
static CFStringRef vt_dvrpu_key(void) {
  return vt_corevideo_data_key("kCVImageBufferDolbyVisionRPUDataKey");
}

// CoreVideo's name for a code point, or NULL. For a code point it has no
// constant for (a reserved one, BT.470M primaries, gamma 2.2 transfer, ...)
// CoreVideo makes up a name such as "ColorPrimaries#4" (seen on macOS 26.7):
// no consumer knows it, so it counts as no name, and the container's value
// can fill in.
static CFStringRef vt_known(CFStringRef name) {
  if (!name) return NULL;
  return CFStringFind(name, CFSTR("#"), 0).location == kCFNotFound ? name
                                                                   : NULL;
}
static CFStringRef vt_primaries_name(int v) {
  return v >= 0 ? vt_known(CVColorPrimariesGetStringForIntegerCodePoint(v))
                : NULL;
}
static CFStringRef vt_transfer_name(int v) {
  return v >= 0 ? vt_known(CVTransferFunctionGetStringForIntegerCodePoint(v))
                : NULL;
}
static CFStringRef vt_matrix_name(int v) {
  // H.273 matrix 5 (BT.470BG, BT.601 625 lines) has the same coefficients as
  // 6 (BT.601 525 lines), which CoreVideo names ITU_R_601_4; it has no name
  // for 5.
  if (v == 5) v = 6;
  return v >= 0 ? vt_known(CVYCbCrMatrixGetStringForIntegerCodePoint(v)) : NULL;
}

// The code point of a format description extension that holds one of
// CoreVideo's names; -1 when it is missing or not a name CoreVideo knows.
static int vt_ext_code(CMFormatDescriptionRef fmt, CFStringRef key,
                       int (*code)(CFStringRef)) {
  CFTypeRef v = CMFormatDescriptionGetExtension(fmt, key);
  if (!v || CFGetTypeID(v) != CFStringGetTypeID()) return -1;
  int c = code((CFStringRef)v);
  return c > 0 ? c : -1;  // CoreVideo gives 2 for a name it does not know
}
static bool vt_ext_bytes(CMFormatDescriptionRef fmt, CFStringRef key,
                         uint8_t* out, CFIndex n) {
  CFTypeRef v = CMFormatDescriptionGetExtension(fmt, key);
  if (!v || CFGetTypeID(v) != CFDataGetTypeID() ||
      CFDataGetLength((CFDataRef)v) != n)
    return false;
  CFDataGetBytes((CFDataRef)v, CFRangeMake(0, n), out);
  return true;
}

// What the container says: the colour extensions of the format description
// (an MP4 colr/mdcv/clli box, or what the host made of a WebM Colour
// element).
static void vt_color_from_format(CMFormatDescriptionRef fmt, VcnColor* c) {
  vcn_color_clear(c);
  if (!fmt) return;
  c->primaries = vt_ext_code(fmt, kCMFormatDescriptionExtension_ColorPrimaries,
                             CVColorPrimariesGetIntegerCodePointForString);
  c->transfer = vt_ext_code(fmt, kCMFormatDescriptionExtension_TransferFunction,
                            CVTransferFunctionGetIntegerCodePointForString);
  c->matrix = vt_ext_code(fmt, kCMFormatDescriptionExtension_YCbCrMatrix,
                          CVYCbCrMatrixGetIntegerCodePointForString);
  c->has_mdcv = vt_ext_bytes(
      fmt, kCMFormatDescriptionExtension_MasteringDisplayColorVolume, c->mdcv,
      sizeof(c->mdcv));
  c->has_cll =
      vt_ext_bytes(fmt, kCMFormatDescriptionExtension_ContentLightLevelInfo,
                   c->cll, sizeof(c->cll));
}

// Per value, a's when CoreVideo has a name for it, else b's.
static void vt_color_merge(VcnColor* out, const VcnColor* a,
                           const VcnColor* b) {
  VcnColor r;
  vcn_color_clear(&r);
  r.primaries = vt_primaries_name(a->primaries) ? a->primaries : b->primaries;
  r.transfer = vt_transfer_name(a->transfer) ? a->transfer : b->transfer;
  r.matrix = vt_matrix_name(a->matrix) ? a->matrix : b->matrix;
  const VcnColor* m = a->has_mdcv ? a : b;
  if ((r.has_mdcv = m->has_mdcv)) memcpy(r.mdcv, m->mdcv, sizeof(r.mdcv));
  const VcnColor* l = a->has_cll ? a : b;
  if ((r.has_cll = l->has_cll)) memcpy(r.cll, l->cll, sizeof(r.cll));
  const VcnColor* hp = a->has_hdr10plus ? a : b;
  if ((r.has_hdr10plus = hp->has_hdr10plus) &&
      hp->hdr10plus_len <= sizeof(r.hdr10plus)) {
    memcpy(r.hdr10plus, hp->hdr10plus, hp->hdr10plus_len);
    r.hdr10plus_len = hp->hdr10plus_len;
  } else {
    r.has_hdr10plus = false;
    r.hdr10plus_len = 0;
  }
  const VcnColor* dv = a->has_dvrpu ? a : b;
  if ((r.has_dvrpu = dv->has_dvrpu) && dv->dvrpu_len <= sizeof(r.dvrpu)) {
    memcpy(r.dvrpu, dv->dvrpu, dv->dvrpu_len);
    r.dvrpu_len = dv->dvrpu_len;
  } else {
    r.has_dvrpu = false;
    r.dvrpu_len = 0;
  }
  *out = r;
}

static void vt_set_or_remove(CVBufferRef b, CFStringRef key, CFTypeRef v) {
  if (v)
    CVBufferSetAttachment(b, key, v, kCVAttachmentMode_ShouldPropagate);
  else
    CVBufferRemoveAttachment(b, key);
}
static void vt_set_bytes(CVBufferRef b, CFStringRef key, bool has,
                         const uint8_t* bytes, CFIndex n) {
  CFDataRef d = has ? CFDataCreate(NULL, bytes, n) : NULL;
  // Out of memory: no value rather than the one an earlier picture of the
  // pool left on the buffer.
  vt_set_or_remove(b, key, d);
  if (d) CFRelease(d);
}

// Sets every colour attachment the picture has a value for and removes the
// others: the buffers come back from a pool and may still carry what an
// earlier stream left on them.
static void vt_color_attach(CVBufferRef b, const VcnColor* c) {
  if (!b || !c) return;
  vt_set_or_remove(b, kCVImageBufferColorPrimariesKey,
                   vt_primaries_name(c->primaries));
  vt_set_or_remove(b, kCVImageBufferTransferFunctionKey,
                   vt_transfer_name(c->transfer));
  vt_set_or_remove(b, kCVImageBufferYCbCrMatrixKey, vt_matrix_name(c->matrix));
  vt_set_bytes(b, kCVImageBufferMasteringDisplayColorVolumeKey, c->has_mdcv,
               c->mdcv, sizeof(c->mdcv));
  vt_set_bytes(b, kCVImageBufferContentLightLevelInfoKey, c->has_cll, c->cll,
               sizeof(c->cll));
  // Set or taken off for every picture: a pool buffer must not keep the
  // HDR10+ or Dolby Vision of the frame it held before.
  CFStringRef hp = vt_hdr10plus_key();
  if (hp)
    vt_set_bytes(b, hp,
                 c->has_hdr10plus && c->hdr10plus_len > 0 &&
                     c->hdr10plus_len <= sizeof(c->hdr10plus),
                 c->hdr10plus, (CFIndex)c->hdr10plus_len);
  CFStringRef dv = vt_dvrpu_key();
  if (dv)
    vt_set_bytes(b, dv,
                 c->has_dvrpu && c->dvrpu_len > 0 &&
                     c->dvrpu_len <= sizeof(c->dvrpu),
                 c->dvrpu, (CFIndex)c->dvrpu_len);
}

// Active display geometry of a decoded picture: the active picture dimensions
// against the render dimensions the stream gives for non-square pixels.
// Sets CleanAperture when the backing surface is larger than the active
// picture (top-left anchored, so the offsets are minus half the padding) and
// PixelAspectRatio when the render dimensions imply non-square pixels; stale
// keys are cleared on pooled buffers.
typedef struct {
  uint32_t frameW, frameH;
  uint32_t renderW, renderH;
} VcnGeometry;

static uint64_t vt_gcd64(uint64_t a, uint64_t b) {
  while (b) {
    uint64_t t = a % b;
    a = b;
    b = t;
  }
  return a ? a : 1;
}

static void vt_geometry_attach(CVBufferRef b, const VcnGeometry* g) {
  if (!b) return;
  if (!g || g->frameW == 0 || g->frameH == 0) {
    CVBufferRemoveAttachment(b, kCVImageBufferCleanApertureKey);
    CVBufferRemoveAttachment(b, kCVImageBufferPixelAspectRatioKey);
    return;
  }
  CVPixelBufferRef pb = (CVPixelBufferRef)b;
  size_t pbW = CVPixelBufferGetWidth(pb), pbH = CVPixelBufferGetHeight(pb);
  if (pbW > g->frameW || pbH > g->frameH) {
    if (pbW < g->frameW || pbH < g->frameH) {
      CVBufferRemoveAttachment(b, kCVImageBufferCleanApertureKey);
    } else {
      int32_t cw = (int32_t)g->frameW, ch = (int32_t)g->frameH;
      double hoff = -((double)pbW - (double)g->frameW) / 2.0;
      double voff = -((double)pbH - (double)g->frameH) / 2.0;
      CFNumberRef cfW = CFNumberCreate(NULL, kCFNumberSInt32Type, &cw);
      CFNumberRef cfH = CFNumberCreate(NULL, kCFNumberSInt32Type, &ch);
      CFNumberRef cfHoff = CFNumberCreate(NULL, kCFNumberDoubleType, &hoff);
      CFNumberRef cfVoff = CFNumberCreate(NULL, kCFNumberDoubleType, &voff);
      if (cfW && cfH && cfHoff && cfVoff) {
        const void* k[] = {
            kCVImageBufferCleanApertureWidthKey,
            kCVImageBufferCleanApertureHeightKey,
            kCVImageBufferCleanApertureHorizontalOffsetKey,
            kCVImageBufferCleanApertureVerticalOffsetKey,
        };
        const void* v[] = {cfW, cfH, cfHoff, cfVoff};
        CFDictionaryRef ca = CFDictionaryCreate(
            NULL, k, v, 4, &kCFTypeDictionaryKeyCallBacks,
            &kCFTypeDictionaryValueCallBacks);
        vt_set_or_remove(b, kCVImageBufferCleanApertureKey, ca);
        if (ca) CFRelease(ca);
      }
      if (cfW) CFRelease(cfW);
      if (cfH) CFRelease(cfH);
      if (cfHoff) CFRelease(cfHoff);
      if (cfVoff) CFRelease(cfVoff);
    }
  } else {
    CVBufferRemoveAttachment(b, kCVImageBufferCleanApertureKey);
  }
  uint32_t rw = g->renderW ? g->renderW : g->frameW;
  uint32_t rh = g->renderH ? g->renderH : g->frameH;
  if (rw != g->frameW || rh != g->frameH) {
    uint64_t num = (uint64_t)rw * (uint64_t)g->frameH;
    uint64_t den = (uint64_t)rh * (uint64_t)g->frameW;
    uint64_t d = vt_gcd64(num, den);
    int32_t hs = (int32_t)(num / d), vs = (int32_t)(den / d);
    if (hs > 0 && vs > 0 && hs != vs) {
      CFNumberRef cfHs = CFNumberCreate(NULL, kCFNumberSInt32Type, &hs);
      CFNumberRef cfVs = CFNumberCreate(NULL, kCFNumberSInt32Type, &vs);
      if (cfHs && cfVs) {
        const void* k[] = {
            kCVImageBufferPixelAspectRatioHorizontalSpacingKey,
            kCVImageBufferPixelAspectRatioVerticalSpacingKey,
        };
        const void* v[] = {cfHs, cfVs};
        CFDictionaryRef par = CFDictionaryCreate(
            NULL, k, v, 2, &kCFTypeDictionaryKeyCallBacks,
            &kCFTypeDictionaryValueCallBacks);
        vt_set_or_remove(b, kCVImageBufferPixelAspectRatioKey, par);
        if (par) CFRelease(par);
      }
      if (cfHs) CFRelease(cfHs);
      if (cfVs) CFRelease(cfVs);
    } else {
      CVBufferRemoveAttachment(b, kCVImageBufferPixelAspectRatioKey);
    }
  } else {
    CVBufferRemoveAttachment(b, kCVImageBufferPixelAspectRatioKey);
  }
}
