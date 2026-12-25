// power_gpu_test.c - opens and closes players and encoders on the card in the
// orders that matter to encode/kext/power_logic.hpp. USES THE GPU: build.sh
// only builds it, and without --gpu it does nothing. By hand, from GPU/encode:
//
//   build/obj/power_gpu_test --gpu STEP [ROUNDS]
//
//   play           a player alone
//   encode         an encoder alone, 30 pictures
//   open           an encoder that opens and closes without a picture
//   encoder-first  a player and an encoder at once, the encoder closes first
//   player-first   the same, the player closes first, and then three encoders
//                  one after another with a picture only in the last: what the
//                  Mac was doing before the hang of 23 December 2026
//   beside         encoders one after another beside a player that stays open
//
// RISK: if the video engine hangs the desktop waits with it. Save your work
// first, and go in the order above, one round before many.
//
// Pictures are 640x360. The player's clip is H.264 from macOS's software
// encoder, so nothing else reaches the card. It stops when a picture is lost,
// a call takes a second, or the kext counts a hang (VCNRecovery) or an engine
// that had to be forced, loaded twice or refused (VCNPower): from there on
// nothing else is opened or sent, in the middle of a round too, because the
// next one to open the engine is the one that hangs. power_stop_test.c checks
// it. Uneven is only shown: it is what the kext looks for.
// Exit status: 0 every round was right, 1 usage or setup, 2 it stopped.
#include <IOKit/IOKitLib.h>
#include <VideoToolbox/VideoToolbox.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

enum { kWide = 640, kHigh = 360, kClip = 60 };
static CMSampleBufferRef gClip[kClip];
static atomic_int gClipped, gEncoded, gDecoded;
static double gSlowest;  // seconds of the slowest call of the round
static bool gStop;       // something went wrong: nothing else is opened or sent

static double now(void) {
  return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
}
static void took(double from) {
  double t = now() - from;
  if (t > gSlowest) gSlowest = t;
  if (t >= 1) gStop = true;
}

// ---- what the kext counted ----
static long counter(const char* property, const char* key) {
  io_registry_entry_t e = IOServiceGetMatchingService(
      kIOMainPortDefault, IOServiceMatching("IOResources"));
  CFStringRef p =
      CFStringCreateWithCString(NULL, property, kCFStringEncodingUTF8);
  CFStringRef k = CFStringCreateWithCString(NULL, key, kCFStringEncodingUTF8);
  CFTypeRef d = IORegistryEntryCreateCFProperty(e, p, NULL, 0);
  long v = -1;
  if (d && CFGetTypeID(d) == CFDictionaryGetTypeID()) {
    CFTypeRef n = CFDictionaryGetValue(d, k);
    if (n && CFGetTypeID(n) == CFNumberGetTypeID())
      CFNumberGetValue(n, kCFNumberLongType, &v);
  }
  if (d) CFRelease(d);
  CFRelease(p);
  CFRelease(k);
  IOObjectRelease(e);
  return v;
}
static const char* const kStops[][2] = {{"VCNRecovery", "Hangs"},
                                        {"VCNRecovery", "SwitchedOff"},
                                        {"VCNPower", "Forced"},
                                        {"VCNPower", "Retried"},
                                        {"VCNPower", "Refused"}};
enum { kStopCount = sizeof(kStops) / sizeof(kStops[0]) };
static long gBefore[kStopCount];
static bool stopped(void) {
  for (int i = 0; i < kStopCount && !gStop; i++)
    gStop = counter(kStops[i][0], kStops[i][1]) != gBefore[i];
  return gStop;
}

// ---- pictures ----
static CVPixelBufferRef picture(int i) {
  const void* key = kCVPixelBufferIOSurfacePropertiesKey;
  CFDictionaryRef none =
      CFDictionaryCreate(NULL, NULL, NULL, 0, &kCFTypeDictionaryKeyCallBacks,
                         &kCFTypeDictionaryValueCallBacks);
  const void* value = none;
  CFDictionaryRef attrs =
      CFDictionaryCreate(NULL, &key, &value, 1, &kCFTypeDictionaryKeyCallBacks,
                         &kCFTypeDictionaryValueCallBacks);
  CVPixelBufferRef b = NULL;
  CVPixelBufferCreate(NULL, kWide, kHigh,
                      kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs,
                      &b);
  CFRelease(attrs);
  CFRelease(none);
  if (!b) return NULL;
  CVPixelBufferLockBaseAddress(b, 0);
  for (size_t plane = 0; plane < 2; plane++) {
    uint8_t* p = CVPixelBufferGetBaseAddressOfPlane(b, plane);
    size_t row = CVPixelBufferGetBytesPerRowOfPlane(b, plane);
    for (size_t y = 0; y < CVPixelBufferGetHeightOfPlane(b, plane); y++)
      for (size_t x = 0; x < kWide; x++)
        p[y * row + x] =
            plane ? 128 : (uint8_t)(16 + (x + y * 3 + (size_t)i * 5) % 200);
  }
  CVPixelBufferUnlockBaseAddress(b, 0);
  return b;
}

// ---- encoders ----
static void encoded(void* ref, void* frame, OSStatus st, VTEncodeInfoFlags f,
                    CMSampleBufferRef s) {
  (void)frame, (void)f;
  if (st != noErr || !s) return;
  if (!ref) {
    atomic_fetch_add(&gEncoded, 1);
    return;
  }
  int i = atomic_fetch_add(&gClipped, 1);
  if (i < kClip) gClip[i] = (CMSampleBufferRef)CFRetain(s);
}
static VTCompressionSessionRef openEncoder(bool card) {
  if (card && stopped()) return NULL;
  const void* key =
      card ? kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder
           : kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder;
  const void* value = card ? kCFBooleanTrue : kCFBooleanFalse;
  CFDictionaryRef spec =
      CFDictionaryCreate(NULL, &key, &value, 1, &kCFTypeDictionaryKeyCallBacks,
                         &kCFTypeDictionaryValueCallBacks);
  VTCompressionSessionRef s = NULL;
  double from = now();
  OSStatus st = VTCompressionSessionCreate(
      NULL, kWide, kHigh,
      card ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264, spec, NULL, NULL,
      encoded, card ? NULL : gClip, &s);
  if (st == noErr) {
    VTSessionSetProperty(s, kVTCompressionPropertyKey_AllowFrameReordering,
                         kCFBooleanFalse);
    VTCompressionSessionPrepareToEncodeFrames(s);
  } else {
    printf("  the encoder did not open: %d\n", (int)st);
  }
  took(from);
  CFRelease(spec);
  return s;
}
static bool encode(VTCompressionSessionRef s, int from, int n) {
  if (stopped()) return false;
  int before = atomic_load(&gEncoded);
  double t = now();
  for (int i = from; i < from + n; i++) {
    CVPixelBufferRef b = picture(i);
    if (!b) return false;
    VTCompressionSessionEncodeFrame(s, b, CMTimeMake(i, 60), kCMTimeInvalid,
                                    NULL, NULL, NULL);
    CVPixelBufferRelease(b);
  }
  VTCompressionSessionCompleteFrames(s, kCMTimeInvalid);
  took(t);
  return atomic_load(&gEncoded) - before == n;
}
static void closeEncoder(VTCompressionSessionRef s) {
  double from = now();
  VTCompressionSessionInvalidate(s);
  CFRelease(s);
  took(from);
}
static bool encoder(int pictures) {
  VTCompressionSessionRef s = openEncoder(true);
  if (!s) return false;
  bool ok = pictures == 0 || encode(s, 0, pictures);
  closeEncoder(s);
  return ok;
}

// ---- players ----
static void decoded(void* ref, void* frame, OSStatus st, VTDecodeInfoFlags f,
                    CVImageBufferRef b, CMTime pts, CMTime length) {
  (void)ref, (void)frame, (void)f, (void)pts, (void)length;
  if (st == noErr && b) atomic_fetch_add(&gDecoded, 1);
}
static VTDecompressionSessionRef openPlayer(void) {
  if (stopped()) return NULL;
  const void* key =
      kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder;
  const void* value = kCFBooleanTrue;
  CFDictionaryRef spec =
      CFDictionaryCreate(NULL, &key, &value, 1, &kCFTypeDictionaryKeyCallBacks,
                         &kCFTypeDictionaryValueCallBacks);
  VTDecompressionOutputCallbackRecord out = {decoded, NULL};
  VTDecompressionSessionRef s = NULL;
  double from = now();
  OSStatus st = VTDecompressionSessionCreate(
      NULL, CMSampleBufferGetFormatDescription(gClip[0]), spec, NULL, &out, &s);
  took(from);
  CFRelease(spec);
  if (st != noErr) printf("  the player did not open: %d\n", (int)st);
  return s;
}
static bool play(VTDecompressionSessionRef s) {
  if (stopped()) return false;
  int before = atomic_load(&gDecoded);
  double from = now();
  for (int i = 0; i < kClip; i++)
    VTDecompressionSessionDecodeFrame(s, gClip[i], 0, NULL, NULL);
  VTDecompressionSessionWaitForAsynchronousFrames(s);
  took(from);
  return atomic_load(&gDecoded) - before == kClip;
}
static void closePlayer(VTDecompressionSessionRef s) {
  double from = now();
  VTDecompressionSessionInvalidate(s);
  CFRelease(s);
  took(from);
}

// ---- the steps ----
static bool stepPlay(void) {
  VTDecompressionSessionRef p = openPlayer();
  if (!p) return false;
  bool ok = play(p);
  closePlayer(p);
  return ok;
}
static bool stepEncode(void) { return encoder(30); }
static bool stepOpen(void) { return encoder(0); }
static bool both(bool playerFirst) {
  VTDecompressionSessionRef p = openPlayer();
  if (!p) return false;
  bool ok = play(p);
  VTCompressionSessionRef e = openEncoder(true);
  ok = e && ok && encode(e, 0, 10) && play(p) && encode(e, 10, 3);
  if (playerFirst) {
    closePlayer(p);
    ok = ok && encode(e, 13, 1);
  }
  if (e) closeEncoder(e);
  if (!playerFirst) {
    ok = ok && play(p);
    closePlayer(p);
  }
  return ok;
}
static bool stepEncoderFirst(void) { return both(false); }
static bool stepPlayerFirst(void) {
  return both(true) && encoder(0) && encoder(0) && encoder(1);
}
static VTDecompressionSessionRef gBeside;  // stays open between rounds
static bool stepBeside(void) {
  if (!gBeside) gBeside = openPlayer();
  return gBeside && play(gBeside) && encoder(5) && encoder(1) && play(gBeside);
}
static const struct {
  const char* name;
  bool (*run)(void);
} kSteps[] = {{"play", stepPlay},
              {"encode", stepEncode},
              {"open", stepOpen},
              {"encoder-first", stepEncoderFirst},
              {"player-first", stepPlayerFirst},
              {"beside", stepBeside}};

int main(int argc, char** argv) {
  bool (*run)(void) = NULL;
  if ((argc == 3 || argc == 4) && !strcmp(argv[1], "--gpu"))
    for (size_t i = 0; i < sizeof(kSteps) / sizeof(kSteps[0]); i++)
      if (!strcmp(argv[2], kSteps[i].name)) run = kSteps[i].run;
  int rounds = argc == 4 ? atoi(argv[3]) : 1;
  if (!run || rounds < 1) {
    printf(
        "usage: power_gpu_test --gpu STEP [ROUNDS]   (USES THE GPU)\n  steps:");
    for (size_t i = 0; i < sizeof(kSteps) / sizeof(kSteps[0]); i++)
      printf(" %s", kSteps[i].name);
    printf("\n");
    return 1;
  }
  setvbuf(stdout, NULL, _IOLBF, 0);
  if (counter("VCNPower", "Forced") < 0 ||
      counter("VCNRecovery", "Hangs") < 0) {
    printf("the kext with VCNPower and VCNRecovery is not running\n");
    return 1;
  }
  VTCompressionSessionRef clip = openEncoder(false);
  if (!clip) return 1;
  for (int i = 0; i < kClip; i++) {
    CVPixelBufferRef b = picture(i);
    if (b)
      VTCompressionSessionEncodeFrame(clip, b, CMTimeMake(i, 60),
                                      kCMTimeInvalid, NULL, NULL, NULL);
    CVPixelBufferRelease(b);
  }
  VTCompressionSessionCompleteFrames(clip, kCMTimeInvalid);
  closeEncoder(clip);
  if (atomic_load(&gClipped) != kClip) {
    printf("macOS did not make the clip\n");
    return 1;
  }
  gStop = false;
  for (int i = 0; i < kStopCount; i++)
    gBefore[i] = counter(kStops[i][0], kStops[i][1]);
  for (int r = 1; r <= rounds; r++) {
    long uneven = counter("VCNPower", "Uneven");
    gSlowest = 0;
    bool ok = run();
    printf("%s %d of %d: %s, slowest call %.0f ms, pauses %ld, uneven +%ld\n",
           argv[2], r, rounds, ok ? "every picture" : "PICTURES MISSING",
           gSlowest * 1000, counter("VCNPower", "Pauses"),
           counter("VCNPower", "Uneven") - uneven);
    for (int i = 0; i < kStopCount; i++) {
      long v = counter(kStops[i][0], kStops[i][1]);
      if (v == gBefore[i]) continue;
      printf("  %s %s went from %ld to %ld\n", kStops[i][0], kStops[i][1],
             gBefore[i], v);
      ok = false;
    }
    if (gSlowest >= 1) printf("  a call took a second or more\n");
    if (!ok || gStop) {
      printf(
          "STOPPED: do not go on. Keep the output of\n"
          "  ioreg -rd1 -c IOResources -k VCNPower\n"
          "  ioreg -rd1 -c IOResources -k VCNRecovery\n");
      return 2;
    }
  }
  if (gBeside) closePlayer(gBeside);
  return 0;
}
