// controls_test.c - checks what the public VideoToolbox encoder accepts on
// this Mac and reads the HEVC NAL headers of its output. Run by hand with the
// machine lock held; it encodes a short clip on the GPU.
#include <CoreFoundation/CoreFoundation.h>
#include <CoreMedia/CoreMedia.h>
#include <CoreVideo/CoreVideo.h>
#include <VideoToolbox/VideoToolbox.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static CFStringRef vtkey(const char* name) {
  CFStringRef* p = (CFStringRef*)dlsym(RTLD_DEFAULT, name);
  return p ? *p : NULL;
}

typedef struct {
  int shown, hidden, idr, trail, other, tids[8];
} Count;

static void on_output(void* out, void* src, OSStatus st, VTEncodeInfoFlags fl,
                      CMSampleBufferRef sb) {
  (void)src; (void)fl;
  Count* c = (Count*)out;
  if (st || !sb) return;
  if (!CMSampleBufferDataIsReady(sb)) {
    c->hidden++;
    return;
  }
  c->shown++;
  CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sb);
  size_t n = 0;
  char* p = NULL;
  if (!bb || CMBlockBufferGetDataPointer(bb, 0, NULL, &n, &p) != noErr || !p)
    return;
  for (size_t i = 0; i + 4 <= n;) {
    uint32_t len = ((uint8_t)p[i] << 24) | ((uint8_t)p[i+1] << 16) |
                   ((uint8_t)p[i+2] << 8) | (uint8_t)p[i+3];
    i += 4;
    if (len < 2 || i + len > n) break;
    uint8_t* nal = (uint8_t*)p + i;
    int type = (nal[0] >> 1) & 0x3f;
    int tid = nal[1] & 7;
    if (tid < 8) c->tids[tid]++;
    if (type == 19 || type == 20) c->idr++;
    else if (type <= 9) c->trail++;
    else c->other++;
    i += len;
  }
}

int main(void) {
  VTCompressionSessionRef s = NULL;
  Count c;
  memset(&c, 0, sizeof(c));
  OSStatus e = VTCompressionSessionCreate(NULL, 640, 360, kCMVideoCodecType_HEVC,
                                          NULL, NULL, NULL, on_output, &c, &s);
  if (e || !s) {
    printf("create failed: %d\n", (int)e);
    return 1;
  }
  VTSessionSetProperty(s, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
  VTSessionSetProperty(s, kVTCompressionPropertyKey_AllowTemporalCompression,
                       kCFBooleanTrue);
  VTSessionSetProperty(s, kVTCompressionPropertyKey_AllowFrameReordering,
                       kCFBooleanTrue);
  int usage = 2, kf = 30;
  CFNumberRef un = CFNumberCreate(NULL, kCFNumberIntType, &usage);
  CFNumberRef kn = CFNumberCreate(NULL, kCFNumberIntType, &kf);
  CFStringRef usageKey = vtkey("kVTCompressionPropertyKey_Usage");
  if (usageKey) VTSessionSetProperty(s, usageKey, un);
  VTSessionSetProperty(s, kVTCompressionPropertyKey_MaxKeyFrameInterval, kn);
  CFRelease(un);
  CFRelease(kn);

  // These private keys exist in VideoToolbox but the AMD HEVC plug-in does
  // not handle them. A zero or success means this build changed.
  int one = 1;
  CFNumberRef on = CFNumberCreate(NULL, kCFNumberIntType, &one);
  const char* privateKeys[] = {
      "kVTCompressionPropertyKey_NumberOfTemporalLayers",
      "kVTCompressionPropertyKey_ReferenceBufferCount",
      "kVTCompressionPropertyKey_BaseLayerFrameRateFraction",
      "kVTCompressionPropertyKey_EnableUserQPMap",
  };
  int accepted = 0;
  for (int i = 0; i < 4; i++) {
    CFStringRef k = vtkey(privateKeys[i]);
    if (!k) {
      printf("key %s missing\n", privateKeys[i]);
      continue;
    }
    OSStatus st = VTSessionSetProperty(s, k, on);
    printf("set %s -> %d\n", privateKeys[i], (int)st);
    if (st == noErr) accepted++;
  }
  CFRelease(on);

  for (int i = 0; i < 30; i++) {
    CVPixelBufferRef pb = NULL;
    CVPixelBufferCreate(NULL, 640, 360,
                        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, NULL, &pb);
    CVPixelBufferLockBaseAddress(pb, 0);
    uint8_t* y = CVPixelBufferGetBaseAddressOfPlane(pb, 0);
    size_t ys = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
    uint8_t* uv = CVPixelBufferGetBaseAddressOfPlane(pb, 1);
    size_t uvs = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
    for (int r = 0; r < 360; r++)
      for (int col = 0; col < 640; col++)
        y[r * ys + col] = (uint8_t)((r + col + i * 7) & 0xff);
    for (int r = 0; r < 180; r++) memset(uv + r * uvs, 128, uvs);
    CVPixelBufferUnlockBaseAddress(pb, 0);
    VTEncodeInfoFlags fl;
    e = VTCompressionSessionEncodeFrame(s, pb, CMTimeMake(i, 30),
                                       CMTimeMake(1, 30), NULL, &c, &fl);
    CFRelease(pb);
    if (e) {
      printf("encode %d failed: %d\n", i, (int)e);
      break;
    }
  }
  VTCompressionSessionCompleteFrames(s, kCMTimeInvalid);
  VTCompressionSessionInvalidate(s);
  CFRelease(s);
  printf("controls: shown %d hidden %d idr %d trail %d other %d "
         "tid1 %d tid2 %d tid3 %d private-accepted %d\n",
         c.shown, c.hidden, c.idr, c.trail, c.other, c.tids[1], c.tids[2],
         c.tids[3], accepted);
  return c.shown == 0 ? 1 : 0;
}
