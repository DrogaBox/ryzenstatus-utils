// widedec_gpu_test.m - decodes one HEVC clip through VideoToolbox and compares
// each picture with a CPU decode of the same clip. tests/widedec_gpu.sh drives
// it; build.sh only builds it.
//
//   widedec_gpu_test --software CLIP REF
//   widedec_gpu_test --hardware CLIP REF [--warm SMALL --patcher VCNENCODEFIX]
//                    [--speed ROUNDS]
//
// REF holds one MD5 per picture in presentation order: the Y, U and V planes,
// 8-bit as bytes and 10-bit as 16-bit little-endian samples (FFmpeg's framemd5
// of yuv420p or yuv420p10le). Pictures go one at a time and the first one that
// is late, missing or different ends the run.
// --software forbids the hardware decoder, so nothing reaches the GPU.
// --hardware requires it. With --patcher the clip SMALL is opened first, which
// makes launchd start this process's own VTDecoderXPCService; only that process
// is patched (`vcnencodefix patch PID --widedec`) and it is restored at the end.
// --speed decodes the clip ROUNDS times without looking at the pictures, as a
// player does: the pictures/s of the comparison are mostly the MD5's.
// Exit status: 0 every picture equal, 1 usage or setup, 2 no hardware session,
// 3 a picture took more than 15 s, 4 a picture is wrong or missing.
// The picture hash follows wh0ami7's tools/vtbitexact.c (MIT, see NOTICE.md).
#import <AVFoundation/AVFoundation.h>
#import <CommonCrypto/CommonDigest.h>
#import <VideoToolbox/VideoToolbox.h>
#include <libproc.h>
#include <mach/mach_time.h>
#include <signal.h>
#include <spawn.h>
#include <sys/wait.h>
#include <unistd.h>

extern char** environ;
static const char* kDecoder =
    "/System/Library/Frameworks/VideoToolbox.framework/Versions/A/XPCServices/"
    "VTDecoderXPCService.xpc/Contents/MacOS/VTDecoderXPCService";

static NSSet<NSNumber*>* decoders(void) {
  NSMutableSet* set = [NSMutableSet set];
  int n = proc_listallpids(NULL, 0) + 256;
  pid_t* pids = calloc((size_t)n, sizeof(pid_t));
  n = proc_listallpids(pids, n * (int)sizeof(pid_t));
  char path[PROC_PIDPATHINFO_MAXSIZE];
  for (int i = 0; i < n; i++)
    if (proc_pidpath(pids[i], path, sizeof(path)) > 0 && !strcmp(path, kDecoder))
      [set addObject:@(pids[i])];
  free(pids);
  return set;
}

// CPU time of a process in seconds.
static double cpu(pid_t pid) {
  struct rusage_info_v2 r;
  if (pid <= 0 || proc_pid_rusage(pid, RUSAGE_INFO_V2, (rusage_info_t*)&r))
    return 0;
  mach_timebase_info_data_t tb;
  mach_timebase_info(&tb);
  return (double)(r.ri_user_time + r.ri_system_time) * tb.numer / tb.denom / 1e9;
}

static int run(const char* tool, const char* verb, pid_t pid) {
  char num[16];
  snprintf(num, sizeof(num), "%d", pid);
  char* args[] = {(char*)tool, (char*)verb, num, "--widedec", NULL};
  pid_t child;
  int st = -1;
  if (posix_spawn(&child, tool, NULL, NULL, args, environ)) return -1;
  waitpid(child, &st, 0);
  return WIFEXITED(st) ? WEXITSTATUS(st) : -1;
}

typedef struct {
  char md5[33];
  int pictures;
  bool ten, bad, count;
} Out;

static void picture(void* ref, void* frame, OSStatus st, VTDecodeInfoFlags fl,
                    CVImageBufferRef img, CMTime pts, CMTime dur) {
  (void)frame, (void)fl, (void)pts, (void)dur;
  Out* o = ref;
  o->pictures++;
  o->bad = st || !img;
  if (o->bad) {
    printf("  picture error %d\n", (int)st);
    return;
  }
  if (o->count) return;
  CVPixelBufferLockBaseAddress(img, kCVPixelBufferLock_ReadOnly);
  const size_t w = CVPixelBufferGetWidth(img), h = CVPixelBufferGetHeight(img),
               cw = (w + 1) / 2, ch = (h + 1) / 2;
  const uint8_t* base[2];
  size_t bpr[2];
  for (size_t p = 0; p < 2; p++) {
    base[p] = CVPixelBufferGetBaseAddressOfPlane(img, p);
    bpr[p] = CVPixelBufferGetBytesPerRowOfPlane(img, p);
  }
  uint16_t* row = malloc(w * 2 + 16);
  CC_MD5_CTX m;
  CC_MD5_Init(&m);
  for (int plane = 0; plane < 3; plane++) {  // Y, then U and V out of UV
    const size_t cols = plane ? cw : w, rows = plane ? ch : h;
    const size_t step = plane ? 2 : 1, first = plane == 2;
    for (size_t r = 0; r < rows; r++) {
      const uint8_t* line = base[plane != 0] + r * bpr[plane != 0];
      if (o->ten) {
        for (size_t x = 0; x < cols; x++)
          row[x] = ((const uint16_t*)line)[x * step + first] >> 6;
      } else {
        for (size_t x = 0; x < cols; x++)
          ((uint8_t*)row)[x] = line[x * step + first];
      }
      CC_MD5_Update(&m, row, (CC_LONG)(cols << o->ten));
    }
  }
  free(row);
  CVPixelBufferUnlockBaseAddress(img, kCVPixelBufferLock_ReadOnly);
  uint8_t dg[16];
  CC_MD5_Final(dg, &m);
  for (int i = 0; i < 16; i++) snprintf(o->md5 + 2 * i, 3, "%02x", dg[i]);
}

// Every sample of the clip's video track, in decode order.
static NSArray* samples(NSString* path) {
  AVURLAsset* a = [AVURLAsset assetWithURL:[NSURL fileURLWithPath:path]];
  AVAssetTrack* t = [a tracksWithMediaType:AVMediaTypeVideo].firstObject;
  AVAssetReader* r = t ? [AVAssetReader assetReaderWithAsset:a error:nil] : nil;
  if (!r) return nil;
  AVAssetReaderTrackOutput* o =
      [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:t
                                                 outputSettings:nil];
  [r addOutput:o];
  [r startReading];
  NSMutableArray* all = [NSMutableArray array];
  CMSampleBufferRef s;
  while ((s = [o copyNextSampleBuffer])) {
    if (CMSampleBufferGetNumSamples(s) == 1 && CMSampleBufferGetDataBuffer(s))
      [all addObject:(__bridge id)s];
    CFRelease(s);
  }
  return all;
}

static VTDecompressionSessionRef open_session(NSArray* clip, bool hardware,
                                              Out* out, OSStatus* st) {
  CMFormatDescriptionRef fd =
      CMSampleBufferGetFormatDescription((__bridge CMSampleBufferRef)clip[0]);
  NSDictionary* spec = hardware ? @{
    (id)kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder : @YES
  }
                                : @{
    (id)kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder : @NO
  };
  NSNumber* bits = (__bridge NSNumber*)CMFormatDescriptionGetExtension(
      fd, kCMFormatDescriptionExtension_BitsPerComponent);
  out->ten = bits.intValue == 10;
  NSDictionary* attrs = @{
    (id)kCVPixelBufferPixelFormatTypeKey :
        out->ten ? @(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
                 : @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
    (id)kCVPixelBufferIOSurfacePropertiesKey : @{}
  };
  VTDecompressionOutputCallbackRecord cb = {picture, out};
  VTDecompressionSessionRef s = NULL;
  *st = VTDecompressionSessionCreate(NULL, fd, (__bridge CFDictionaryRef)spec,
                                     (__bridge CFDictionaryRef)attrs, &cb, &s);
  return *st ? NULL : s;
}

static const char* gTool;  // set while this process's service is patched
static pid_t gService;
static void late(int s) {
  (void)s;
  static const char m[] = "  a picture took more than 15 s; stopping\n";
  write(STDOUT_FILENO, m, sizeof(m) - 1);
  _exit(3);  // the decoder service ends with its client
}
static int finish(int rc) {
  alarm(0);
  if (gTool) {
    int u = run(gTool, "unpatch", gService);
    printf("  unpatch: %s\n", u ? "FAILED" : "done");
    if (u && !rc) rc = 1;
  }
  return rc;
}

int main(int argc, char** argv) {
  @autoreleasepool {
    setvbuf(stdout, NULL, _IOLBF, 0);
    const char *mode = argc > 3 ? argv[1] : "", *warm = NULL, *tool = NULL;
    int rounds = 0;
    for (int i = 4; i + 1 < argc; i += 2) {
      if (!strcmp(argv[i], "--warm")) warm = argv[i + 1];
      if (!strcmp(argv[i], "--patcher")) tool = argv[i + 1];
      if (!strcmp(argv[i], "--speed")) rounds = atoi(argv[i + 1]);
    }
    const bool hardware = !strcmp(mode, "--hardware");
    if ((!hardware && strcmp(mode, "--software")) || (!warm != !tool) ||
        (tool && !hardware)) {
      fprintf(stderr, "usage: see the top of tests/widedec_gpu_test.m\n");
      return 1;
    }
    NSArray* clip = samples(@(argv[2]));
    NSMutableArray<NSString*>* ref = [NSMutableArray array];
    for (NSString* l in [[NSString stringWithContentsOfFile:@(argv[3])
                                                   encoding:NSUTF8StringEncoding
                                                      error:nil]
             componentsSeparatedByString:@"\n"])
      if (l.length == 32) [ref addObject:l];
    if (!clip.count || clip.count != ref.count) {
      printf("  %lu pictures in the clip, %lu hashes\n",
             (unsigned long)clip.count, (unsigned long)ref.count);
      return 1;
    }
    NSMutableArray<NSNumber*>* times = [NSMutableArray array];
    for (id s in clip)
      [times addObject:@(CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(
                           (__bridge CMSampleBufferRef)s)))];
    NSArray<NSNumber*>* order =
        [times sortedArrayUsingSelector:@selector(compare:)];

    signal(SIGALRM, late);
    NSSet* before = decoders();
    Out warmOut = {.pictures = 0}, out = {.pictures = 0};
    VTDecompressionSessionRef small = NULL, s = NULL;
    OSStatus st = 0;
    alarm(15);
    if (warm) {
      NSArray* w = samples(@(warm));
      small = w.count ? open_session(w, true, &warmOut, &st) : NULL;
      if (small)
        VTDecompressionSessionDecodeFrame(
            small, (__bridge CMSampleBufferRef)w[0], 0, NULL, NULL);
      if (!warmOut.pictures || warmOut.bad) {
        printf("  the small clip did not decode on the hardware (%d)\n", (int)st);
        return 1;
      }
    } else {
      s = open_session(clip, hardware, &out, &st);
    }
    NSMutableSet* mine = [decoders() mutableCopy];
    [mine minusSet:before];
    gService = mine.count == 1 ? [mine.anyObject intValue] : 0;
    if (tool) {
      if (!gService) {
        printf("  %lu new decoder services instead of one; nothing was patched, "
               "run it again\n",
               (unsigned long)mine.count);
        return 1;
      }
      gTool = tool;
      if (run(tool, "patch", gService)) return finish(1);
      alarm(15);
      s = open_session(clip, true, &out, &st);
    }
    if (!s) {
      printf("  no %s session (%d)\n", hardware ? "hardware" : "software",
             (int)st);
      return finish(2);
    }
    CFBooleanRef hw = NULL;
    VTSessionCopyProperty(
        s, kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
        NULL, &hw);
    if ((hw == kCFBooleanTrue) != hardware) {
      printf("  the session is not the %s one\n", mode + 2);
      return finish(2);
    }
    const double cpu0 = cpu(gService);
    const CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
    int equal = 0, rc = 0;
    if (rounds > 0) {
      out.count = true;
      for (int k = 0; k < rounds && !rc; k++) {
        alarm(15);
        for (id p in clip)
          if (!rc && VTDecompressionSessionDecodeFrame(
                         s, (__bridge CMSampleBufferRef)p,
                         kVTDecodeFrame_EnableAsynchronousDecompression, NULL,
                         NULL))
            rc = 4;
        if (VTDecompressionSessionWaitForAsynchronousFrames(s) || out.bad)
          rc = 4;
      }
      const double took = CFAbsoluteTimeGetCurrent() - t0;
      if (out.pictures != rounds * (int)clip.count) rc = 4;
      printf("  %s, %s: %d of %d pictures, %.1f pictures/s, decoder service "
             "%.0f %% of a core\n",
             mode + 2, out.ten ? "10-bit" : "8-bit", out.pictures,
             rounds * (int)clip.count, out.pictures / took,
             gService ? 100 * (cpu(gService) - cpu0) / took : 0);
      VTDecompressionSessionInvalidate(s);
      if (small) VTDecompressionSessionInvalidate(small);
      return finish(rc);
    }
    for (NSUInteger i = 0; i < clip.count && !rc; i++) {
      alarm(15);
      const int had = out.pictures;
      st = VTDecompressionSessionDecodeFrame(
          s, (__bridge CMSampleBufferRef)clip[i], 0, NULL, NULL);
      const NSUInteger shown = [order indexOfObject:times[i]];
      if (st || out.pictures != had + 1 || out.bad) {
        printf("  picture %lu: not decoded (%d)\n", (unsigned long)shown,
               (int)st);
        rc = 4;
      } else if (strcmp(out.md5, ref[shown].UTF8String)) {
        printf("  picture %lu: DIFFERENT (%s, expected %s)\n",
               (unsigned long)shown, out.md5, ref[shown].UTF8String);
        rc = 4;
      } else {
        equal++;
      }
    }
    const double wall = CFAbsoluteTimeGetCurrent() - t0;
    char used[48] = "not measured";
    if (gService)
      snprintf(used, sizeof(used), "%.0f %% of a core",
               100 * (cpu(gService) - cpu0) / wall);
    printf("  %s, %s: %d of %lu pictures equal, %.1f pictures/s, decoder "
           "service %s\n",
           mode + 2, out.ten ? "10-bit" : "8-bit", equal,
           (unsigned long)clip.count, equal / wall, used);
    alarm(15);
    VTDecompressionSessionInvalidate(s);
    if (small) VTDecompressionSessionInvalidate(small);
    return finish(rc);
  }
}
