// power_stop_test.c - whether power_gpu_test.c stops as soon as something is
// wrong. It is the same program over stand-ins: no player, no encoder and no
// card is opened, the clock is made up, and so is what the kext counts.
//
// In every step, at every close, two things can go wrong: the close takes five
// seconds, as before the hang of 23 December 2026, or the kext had to force
// the engine off. After that nothing else may be opened or sent.
#include <IOKit/IOKitLib.h>
#include <VideoToolbox/VideoToolbox.h>
#include <stdatomic.h>
#include <stdio.h>
#include <time.h>

enum Wrong { kNothing, kSlow, kForced };
static enum Wrong gWrong;
static int gWrongAt, gCloses, gUses, gUsesAfter;
static bool gHappened;
static uint64_t gClock;
static long gForcedCount;
static VTCompressionOutputCallback gEncodedBy;
static VTDecompressionOutputCallback gDecodedBy;
static void* gRef;
static bool gCard;

static void use(void) {
  gUses++;
  gUsesAfter += gHappened;
}
static void closes(void) {
  if (++gCloses != gWrongAt || gWrong == kNothing) return;
  gHappened = true;
  if (gWrong == kSlow) gClock += 5000000000ull;
  if (gWrong == kForced) gForcedCount++;
}
static void* object(void) { return (void*)CFStringCreateMutable(NULL, 0); }
static OSStatus openEnc(CFDictionaryRef spec, VTCompressionOutputCallback by,
                        void* ref, VTCompressionSessionRef* out) {
  gCard = CFDictionaryContainsKey(
      spec,
      kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder);
  if (gCard) use();
  gEncodedBy = by;
  gRef = ref;
  *out = object();
  return noErr;
}
static OSStatus encodeOne(void) {
  if (gCard) use();
  void* s = object();
  gEncodedBy(gRef, NULL, noErr, 0, s);
  CFRelease(s);
  return noErr;
}
static OSStatus openDec(const VTDecompressionOutputCallbackRecord* out,
                        VTDecompressionSessionRef* s) {
  use();
  gDecodedBy = out->decompressionOutputCallback;
  *s = object();
  return noErr;
}
static OSStatus decodeOne(void) {
  use();
  void* b = object();
  gDecodedBy(NULL, NULL, noErr, 0, b, kCMTimeZero, kCMTimeZero);
  CFRelease(b);
  return noErr;
}
static CFTypeRef counted(CFStringRef name) {
  const void* keys[] = {CFSTR("Hangs"),   CFSTR("SwitchedOff"), CFSTR("Forced"),
                        CFSTR("Retried"), CFSTR("Refused"),     CFSTR("Pauses"),
                        CFSTR("Uneven")};
  enum { kKeys = sizeof(keys) / sizeof(keys[0]) };
  long none = 0;
  CFNumberRef zero = CFNumberCreate(NULL, kCFNumberLongType, &none);
  CFNumberRef forced = CFNumberCreate(NULL, kCFNumberLongType, &gForcedCount);
  const void* values[kKeys];
  for (int i = 0; i < kKeys; i++) values[i] = i == 2 ? forced : zero;
  (void)name;
  CFDictionaryRef d = CFDictionaryCreate(NULL, keys, values, kKeys,
                                         &kCFTypeDictionaryKeyCallBacks,
                                         &kCFTypeDictionaryValueCallBacks);
  CFRelease(zero);
  CFRelease(forced);
  return d;
}

static int quiet(const char* format, ...) { return format == NULL; }
#define printf quiet
#define setvbuf(...) ((void)0)
#define clock_gettime_nsec_np(c) (gClock += 1000)
#define VTCompressionSessionCreate(a, w, h, c, spec, p, n, by, ref, out) \
  openEnc(spec, by, ref, out)
#define VTSessionSetProperty(s, k, v) ((void)0)
#define VTCompressionSessionPrepareToEncodeFrames(s) ((void)0)
#define VTCompressionSessionEncodeFrame(s, b, t, d, p, r, f) \
  ((void)(s), encodeOne())
#define VTCompressionSessionCompleteFrames(s, t) ((void)(s))
#define VTCompressionSessionInvalidate(s) (gCard ? closes() : (void)0)
#define VTDecompressionSessionCreate(a, f, spec, p, out, s) openDec(out, s)
#define VTDecompressionSessionDecodeFrame(s, b, f, r, i) decodeOne()
#define VTDecompressionSessionWaitForAsynchronousFrames(s) ((void)(s))
#define VTDecompressionSessionInvalidate(s) closes()
#define CMSampleBufferGetFormatDescription(s) NULL
#define CVPixelBufferCreate(a, w, h, f, attrs, out) \
  CVPixelBufferCreate(a, w, h, f, ((void)(attrs), NULL), out)
#define IOServiceGetMatchingService(p, m) \
  (CFRelease(IOServiceMatching("IOResources")), (void)(m), 1)
#define IORegistryEntryCreateCFProperty(e, p, a, o) counted(p)
#define IOObjectRelease(e) ((void)(e))
#define main powerMain
#include "power_gpu_test.c"
#undef main
#undef printf

static int fails = 0;
static void check(bool ok, const char* step, const char* what, int at) {
  fails += !ok;
  printf("%s %s, %s %d\n", ok ? "ok  " : "FAIL", step, what, at);
}
static int run(const char* step, enum Wrong wrong, int at) {
  gWrong = wrong;
  gWrongAt = at;
  gCloses = gUses = gUsesAfter = 0;
  gForcedCount = 0;
  gHappened = false;
  gBeside = NULL;
  for (int i = 0; i < kClip; i++) {
    if (gClip[i]) CFRelease(gClip[i]);
    gClip[i] = NULL;
  }
  atomic_store(&gClipped, 0);
  char* argv[] = {(char*)"power_gpu_test", (char*)"--gpu", (char*)step,
                  (char*)"2", NULL};
  return powerMain(4, argv);
}
int main(void) {
  for (size_t i = 0; i < sizeof(kSteps) / sizeof(kSteps[0]); i++) {
    const char* step = kSteps[i].name;
    check(run(step, kNothing, 0) == 0 && gUses > 0 && gCloses > 0, step,
          "two good rounds, closes", gCloses);
    int closed = gCloses;
    // the last close of `beside` is that of the player, after the last round
    for (int at = 1; at <= closed - !strcmp(step, "beside"); at++) {
      check(run(step, kSlow, at) == 2 && gHappened && gUsesAfter == 0, step,
            "nothing is used after a slow close, number", at);
      check(run(step, kForced, at) == 2 && gHappened && gUsesAfter == 0, step,
            "nothing is used after a forced one, number", at);
    }
  }
  printf("%s\n", fails == 0 ? "ALL PASSED" : "SOME FAILED");
  return fails != 0;
}
