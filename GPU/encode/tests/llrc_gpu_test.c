// llrc_gpu_test.c - runs llrc on the GPU with vcnencodefix's own code. It
// encodes, so build.sh builds it and does not run it. By hand, from GPU/encode:
//
//   build/obj/llrc_gpu_test inproc
//     In this process only, encoders run here (VTApplyRestrictions(0x10), what
//     VTEncoderXPCService does). First Apple's code: a low-latency H.264
//     session with hardware required (what Chrome asks for) fails, and a plain
//     session is encoded with a bitrate step from 4 to 2 Mbit/s. Then the
//     service's own do_llrc_client and do_llrc_service write both halves into
//     this process, exactly as into an app and its encoder service, and the
//     low-latency session is encoded with the same step. Checks: the session
//     is h264.gva on the GPU, every frame comes out and decodes, PSNR Y is at
//     least 25 dB, the second right after the step is within 15 % of 2 Mbit/s
//     and the seconds before and after it within 10 % of their targets.
//     --no-fps leaves kVTCompressionPropertyKey_ExpectedFrameRate unset.
//
//   zsh tests/llrc_e2e.sh
//     Two client processes at once through macOS's own encoder services: one
//     whose signing identifier is on the llrc list, one that is not. See there.
//
// 720p30 noisy content, 300 frames per run (10 s). Uses the GPU's video
// encoder only; nothing outside this process (inproc) or the test's own
// child processes and their encoder services (pair) is written.
#include <CoreFoundation/CoreFoundation.h>
#include <CoreMedia/CoreMedia.h>
#include <CoreVideo/CoreVideo.h>
#include <VideoToolbox/VideoToolbox.h>
#include <dlfcn.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <math.h>
#include <spawn.h>
#include <sys/wait.h>

static kern_return_t self_suspend(task_t t);
static kern_return_t self_resume(task_t t);
#define task_suspend(t) self_suspend(t)
#define task_resume(t) self_resume(t)
#define main vcnencodefix_main
#include "../tool/vcnencodefix.c"
#undef main
#undef task_suspend
#undef task_resume

// The task is not suspended for writes into this process (that would suspend
// this thread too); no other thread runs the patched code during the writes.
static kern_return_t self_suspend(task_t t) {
  return t == mach_task_self() ? KERN_SUCCESS : task_suspend(t);
}
static kern_return_t self_resume(task_t t) {
  return t == mach_task_self() ? KERN_SUCCESS : task_resume(t);
}

extern int responsibility_spawnattrs_setdisclaim(posix_spawnattr_t* attrs,
                                                 bool disclaim);
extern char** environ;

static int gFails;
#define CHECK(c, ...)      \
  do {                     \
    if (!(c)) {            \
      printf("FAIL ");     \
      printf(__VA_ARGS__); \
      printf("\n");        \
      gFails++;            \
    }                      \
  } while (0)

// ---- content and encoding ----

enum { W = 1280, H = 720, FPS = 30, N = 300, kMaxSec = N / FPS };
static uint8_t gNoise[256][512];
static void make_noise(void) {
  uint32_t s = 12345;
  for (int y = 0; y < 256; y++)
    for (int x = 0; x < 512; x++) {
      s = s * 1664525u + 1013904223u;
      gNoise[y][x] = (s >> 24) & 0x3f;
    }
}
static void box_pos(int i, int* bx, int* by) {
  double t = i / (double)FPS;
  *bx = (int)((W - 160) * (0.5 + 0.5 * sin(t * 1.3)));
  *by = (int)((H - 160) * (0.5 + 0.5 * sin(t * 1.9 + 1.0)));
}
static inline uint8_t src_y(int x, int y, int i, int bx, int by) {
  if (x >= bx && x < bx + 160 && y >= by && y < by + 160)
    return ((x - bx) ^ (y - by)) & 0x10 ? 235 : 40;
  int v = 16 + ((x * 120 / W + y * 40 / H + i * 2) % 140) +
          gNoise[(y >> 3) & 255][((x + 4 * i) >> 3) & 511];
  return v > 235 ? 235 : (uint8_t)v;
}
static inline uint8_t src_u(int x, int i) {
  return (uint8_t)(64 + ((x + i) & 127));
}
static inline uint8_t src_v(int y, int i) {
  return (uint8_t)(64 + ((y * 2 + 2 * i) & 127));
}
static void fill(CVPixelBufferRef pb, int i) {
  CVPixelBufferLockBaseAddress(pb, 0);
  uint8_t* yp = CVPixelBufferGetBaseAddressOfPlane(pb, 0);
  size_t ys = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
  uint8_t* cp = CVPixelBufferGetBaseAddressOfPlane(pb, 1);
  size_t cs = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
  int bx, by;
  box_pos(i, &bx, &by);
  for (int y = 0; y < H; y++)
    for (int x = 0; x < W; x++) yp[y * ys + x] = src_y(x, y, i, bx, by);
  for (int y = 0; y < H / 2; y++)
    for (int x = 0; x < W / 2; x++) {
      cp[y * cs + 2 * x] = src_u(x, i);
      cp[y * cs + 2 * x + 1] = src_v(y, i);
    }
  CVPixelBufferUnlockBaseAddress(pb, 0);
}

typedef struct {
  OSStatus create;
  char encoder[160];
  int hw, sent, out, cbErr, decoded, decErr;
  double kbps[kMaxSec], psnr;
} Run;

static CMSampleBufferRef gSample[N];
static size_t gBytes[N];
static volatile int gOut, gCbErr;
static void on_frame(void* ref, void* src, OSStatus st, VTEncodeInfoFlags f,
                     CMSampleBufferRef sb) {
  (void)ref, (void)f;
  int i = (int)(intptr_t)src;
  if (st) gCbErr = st;
  if (st || !sb || i < 0 || i >= N) return;
  gBytes[i] = CMSampleBufferGetTotalSampleSize(sb);
  CFRetain(sb);
  gSample[i] = sb;
  gOut++;
}
static CFNumberRef num(long v) {
  return CFNumberCreate(NULL, kCFNumberLongType, &v);
}
static CFStringRef key(const char* sym, const char* fallback) {
  CFStringRef* p = dlsym(RTLD_DEFAULT, sym);
  return p ? *p
           : CFStringCreateWithCString(NULL, fallback, kCFStringEncodingUTF8);
}

static double psnr_of(double mse) {
  return mse <= 0 ? 99.0 : 10.0 * log10(255.0 * 255.0 / mse);
}
static void decode_all(Run* r) {
  int first = -1;
  for (int i = 0; i < N && first < 0; i++)
    if (gSample[i]) first = i;
  if (first < 0) return;
  VTDecompressionSessionRef ds = NULL;
  if (VTDecompressionSessionCreate(
          NULL, CMSampleBufferGetFormatDescription(gSample[first]), NULL, NULL,
          NULL, &ds)) {
    r->decErr = -1;
    return;
  }
  __block double sum = 0;
  __block int dec = 0, err = 0;
  for (int i = 0; i < N; i++) {
    if (!gSample[i]) continue;
    OSStatus st = VTDecompressionSessionDecodeFrameWithOutputHandler(
        ds, gSample[i], 0, NULL,
        ^(OSStatus s2, VTDecodeInfoFlags fl, CVImageBufferRef img, CMTime pts,
          CMTime dur) {
          (void)fl, (void)dur;
          if (s2 || !img) {
            err++;
            return;
          }
          int idx = (int)pts.value, bx, by;
          box_pos(idx, &bx, &by);
          CVPixelBufferLockBaseAddress(img, kCVPixelBufferLock_ReadOnly);
          OSType pf = CVPixelBufferGetPixelFormatType(img);
          if (pf != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange &&
              pf != kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) {
            CVPixelBufferUnlockBaseAddress(img, kCVPixelBufferLock_ReadOnly);
            dec++;  // decoded, not compared
            return;
          }
          const uint8_t* yp = CVPixelBufferGetBaseAddressOfPlane(img, 0);
          size_t ys = CVPixelBufferGetBytesPerRowOfPlane(img, 0);
          double se = 0;
          for (int y = 0; y < H; y++)
            for (int x = 0; x < W; x++) {
              int d = (int)yp[y * ys + x] - src_y(x, y, idx, bx, by);
              se += d * d;
            }
          CVPixelBufferUnlockBaseAddress(img, kCVPixelBufferLock_ReadOnly);
          sum += se / (W * H);
          dec++;
        });
    if (st) err++;
  }
  VTDecompressionSessionWaitForAsynchronousFrames(ds);
  VTDecompressionSessionInvalidate(ds);
  CFRelease(ds);
  r->decoded = dec;
  r->decErr = err;
  r->psnr = dec ? psnr_of(sum / dec) : 0;
}

// One session: N frames paced at FPS, AverageBitRate b0, then b1 from N/2.
static void encode_run(const char* tag, bool lowLatency, bool setFps, long b0,
                       long b1, Run* r) {
  memset(r, 0, sizeof(*r));
  for (int i = 0; i < N; i++) {
    if (gSample[i]) CFRelease(gSample[i]);
    gSample[i] = NULL;
    gBytes[i] = 0;
  }
  gOut = gCbErr = 0;
  CFMutableDictionaryRef spec =
      CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks,
                                &kCFTypeDictionaryValueCallBacks);
  if (lowLatency) {
    CFDictionarySetValue(
        spec,
        key("kVTVideoEncoderSpecification_EnableLowLatencyRateControl",
            "EnableLowLatencyRateControl"),
        kCFBooleanTrue);
    CFDictionarySetValue(
        spec,
        kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder,
        kCFBooleanTrue);
  }
  VTCompressionSessionRef s = NULL;
  r->create = VTCompressionSessionCreate(NULL, W, H, kCMVideoCodecType_H264,
                                         spec, NULL, NULL, on_frame, NULL, &s);
  CFRelease(spec);
  if (r->create) {
    printf("%s: VTCompressionSessionCreate = %d\n", tag, (int)r->create);
    return;
  }
  CFStringRef id = NULL;
  CFBooleanRef hw = NULL;
  VTSessionCopyProperty(s, kVTCompressionPropertyKey_EncoderID, NULL, &id);
  VTSessionCopyProperty(
      s, kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder, NULL,
      &hw);
  if (id)
    CFStringGetCString(id, r->encoder, sizeof(r->encoder),
                       kCFStringEncodingUTF8);
  r->hw = hw && CFBooleanGetValue(hw);
  VTSessionSetProperty(s, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
  if (setFps)
    VTSessionSetProperty(s, kVTCompressionPropertyKey_ExpectedFrameRate,
                         num(FPS));
  VTSessionSetProperty(s, kVTCompressionPropertyKey_AverageBitRate, num(b0));
  VTSessionSetProperty(s, kVTCompressionPropertyKey_AllowFrameReordering,
                       kCFBooleanFalse);
  VTSessionSetProperty(s, kVTCompressionPropertyKey_MaxKeyFrameInterval,
                       num(FPS * 4));
  VTSessionSetProperty(s, kVTCompressionPropertyKey_ProfileLevel,
                       kVTProfileLevel_H264_High_AutoLevel);
  VTCompressionSessionPrepareToEncodeFrames(s);
  CVPixelBufferPoolRef pool = VTCompressionSessionGetPixelBufferPool(s);
  mach_timebase_info_data_t tb;
  mach_timebase_info(&tb);
  double msPerTick = (double)tb.numer / tb.denom / 1e6;
  double start = mach_absolute_time() * msPerTick;
  for (int i = 0; i < N; i++) {
    CVPixelBufferRef pb = NULL;
    if (!pool || CVPixelBufferPoolCreatePixelBuffer(NULL, pool, &pb))
      CVPixelBufferCreate(NULL, W, H,
                          kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, NULL,
                          &pb);
    fill(pb, i);
    double due = start + i * 1000.0 / FPS,
           now = mach_absolute_time() * msPerTick;
    if (due > now) usleep((useconds_t)((due - now) * 1000));
    if (i == N / 2)
      VTSessionSetProperty(s, kVTCompressionPropertyKey_AverageBitRate,
                           num(b1));
    OSStatus st = VTCompressionSessionEncodeFrame(s, pb, CMTimeMake(i, FPS),
                                                  CMTimeMake(1, FPS), NULL,
                                                  (void*)(intptr_t)i, NULL);
    CVPixelBufferRelease(pb);
    if (st) {
      printf("%s: EncodeFrame %d = %d\n", tag, i, (int)st);
      break;
    }
    r->sent++;
  }
  VTCompressionSessionCompleteFrames(s, kCMTimeInvalid);
  r->out = gOut;
  r->cbErr = gCbErr;
  for (int sec = 0; sec < kMaxSec; sec++) {
    size_t b = 0;
    for (int j = sec * FPS; j < (sec + 1) * FPS; j++) b += gBytes[j];
    r->kbps[sec] = b * 8 / 1000.0;
  }
  VTCompressionSessionInvalidate(s);
  CFRelease(s);
  decode_all(r);
  printf("%s: %s, hardware %d, %d of %d frames out, callback error %d\n", tag,
         r->encoder, r->hw, r->out, r->sent, r->cbErr);
  printf("%s: kbit/s per second:", tag);
  for (int sec = 0; sec < kMaxSec; sec++) printf(" %.0f", r->kbps[sec]);
  printf("\n%s: %d frames decoded, %d errors, PSNR Y %.2f dB\n", tag,
         r->decoded, r->decErr, r->psnr);
}

static double avg_kbps(const Run* r, int from, int to) {
  double s = 0;
  for (int i = from; i < to; i++) s += r->kbps[i];
  return s / (to - from);
}

// The checks of a low-latency run with llrc: 4 -> 2 Mbit/s at second 5.
static void check_llrc_run(const char* tag, const Run* r) {
  CHECK(r->create == 0, "%s: session not created (%d)", tag, (int)r->create);
  if (r->create) return;
  CHECK(strstr(r->encoder, "h264.gva") && r->hw,
        "%s: encoder %s, hardware %d (want h264.gva on the GPU)", tag,
        r->encoder, r->hw);
  CHECK(r->out == N && r->sent == N && !r->cbErr,
        "%s: %d of %d frames out, callback error %d", tag, r->out, r->sent,
        r->cbErr);
  CHECK(r->decoded == r->out && r->decErr == 0, "%s: %d decoded, %d errors",
        tag, r->decoded, r->decErr);
  CHECK(r->psnr >= 25.0, "%s: PSNR Y %.2f dB < 25", tag, r->psnr);
  double before = avg_kbps(r, 1, 5), first = r->kbps[5],
         after = avg_kbps(r, 6, 10);
  CHECK(fabs(before / 4000 - 1) <= 0.10,
        "%s: seconds 1-4 at %.0f kbit/s, not within 10%% of 4000", tag, before);
  CHECK(fabs(first / 2000 - 1) <= 0.15,
        "%s: the second after the step at %.0f kbit/s, not within 15%% of "
        "2000",
        tag, first);
  CHECK(fabs(after / 2000 - 1) <= 0.10,
        "%s: seconds 6-9 at %.0f kbit/s, not within 10%% of 2000", tag, after);
  printf(
      "%s: 4 Mbit/s part %.0f kbit/s, second after the step %.0f, then "
      "%.0f\n",
      tag, before, first, after);
}

static int cmd_inproc(bool setFps) {
  make_noise();
  int (*apply)(int) = (int (*)(int))dlsym(RTLD_DEFAULT, "VTApplyRestrictions");
  CHECK(apply != NULL, "VTApplyRestrictions not found");
  if (!apply) return 1;
  printf("VTApplyRestrictions(0x10) = %d (encoders run in this process)\n",
         apply(0x10));
  setup_llrc(true, kLlrcDefaultApps);
  if (!gLlrc.available) {
    printf("llrc unavailable here: %s\n", gLlrc.reason);
    return 1;
  }
  Run r;
  encode_run("before, low latency", true, setFps, 4000000, 2000000, &r);
  printf("before, low latency: %s\n",
         r.create == -12902
             ? "-12902 as expected (Apple's code: no hardware low latency)"
             : "not -12902 (another Mac model?)");
  encode_run("before, plain", false, setFps, 4000000, 2000000, &r);
  printf(
      "before, plain: second after the step %.0f kbit/s, then %.0f "
      "(Apple's rate control)\n",
      r.kbps[5], avg_kbps(&r, 6, 10));

  task_t self = mach_task_self();
  char msg[300];
  int c = do_llrc_client(self, false, msg, sizeof(msg));
  printf("%s\n", msg);
  CHECK(c == 0, "client half not written");
  int sv = do_llrc_service(self, false, msg, sizeof(msg));
  printf("%s\n", msg);
  CHECK(sv == 0, "service half not written");
  int st[kLlrcClientSites];
  bool ours[kLlrcPieces];
  CHECK(llrc_client_state_in(self, st) == kPatched, "client state not patched");
  CHECK(llrc_service_state(self, ours) == kPatched,
        "service state not patched");
  c = do_llrc_client(self, false, msg, sizeof(msg));
  CHECK(c == 0 && strstr(msg, "already"), "second client write: %s", msg);
  sv = do_llrc_service(self, false, msg, sizeof(msg));
  CHECK(sv == 0 && strstr(msg, "already"), "second service write: %s", msg);

  encode_run("llrc, low latency", true, setFps, 4000000, 2000000, &r);
  if (setFps)
    check_llrc_run("llrc, low latency", &r);
  else
    printf("(no ExpectedFrameRate: printed only, not checked)\n");
  printf("llrc_gpu_test inproc: %d failures\n", gFails);
  return gFails ? 1 : 0;
}

// ---- two clients at once (tests/llrc_e2e.sh) ----

// A child: "ll" waits until a watching vcnencodefix has written the client
// half into this process, then encodes a low-latency session with hardware
// required; "plain" encodes a normal session. Prints one RESULT line.
static int cmd_client(const char* mode) {
  make_noise();
  bool ll = !strcmp(mode, "ll");
  locate_llrc();
  if (!gLlrc.available) {
    printf("RESULT %s unavailable %s\n", mode, gLlrc.reason);
    return 1;
  }
  int st[kLlrcClientSites];
  int waited = 0;
  while (ll && llrc_client_state_in(mach_task_self(), st) != kPatched &&
         waited < 5000) {
    usleep(10000);
    waited += 10;
  }
  printf("client %d (%s): responsible %d, client half %s after %d ms\n",
         getpid(), mode, responsibility_get_pid_responsible_for_pid(getpid()),
         state_str(llrc_client_state_in(mach_task_self(), st)), waited);
  Run r;
  encode_run(mode, ll, true, 4000000, 2000000, &r);
  printf(
      "RESULT %s create %d encoder %s hw %d out %d err %d dec %d decerr %d "
      "psnr %.2f kbps",
      mode, (int)r.create, r.encoder[0] ? r.encoder : "-", r.hw, r.out, r.cbErr,
      r.decoded, r.decErr, r.psnr);
  for (int i = 0; i < kMaxSec; i++) printf(" %.0f", r.kbps[i]);
  printf("\n");
  return 0;
}

static pid_t spawn_child(const char* bin, const char* mode, int* outFd) {
  int p[2];
  if (pipe(p)) return -1;
  posix_spawn_file_actions_t fa;
  posix_spawn_file_actions_init(&fa);
  posix_spawn_file_actions_adddup2(&fa, p[1], 1);
  posix_spawn_file_actions_adddup2(&fa, p[1], 2);
  posix_spawn_file_actions_addclose(&fa, p[0]);
  posix_spawnattr_t a;
  posix_spawnattr_init(&a);
  // its own responsible process, as an app started from the Dock is
  responsibility_spawnattrs_setdisclaim(&a, true);
  char* argv[] = {(char*)bin, "client", (char*)mode, NULL};
  pid_t pid = 0;
  int rc = posix_spawn(&pid, bin, &fa, &a, argv, environ);
  posix_spawn_file_actions_destroy(&fa);
  posix_spawnattr_destroy(&a);
  close(p[1]);
  if (rc) {
    close(p[0]);
    return -1;
  }
  *outFd = p[0];
  return pid;
}

static void read_all(int fd, char* buf, size_t len) {
  size_t n = 0;
  ssize_t k;
  while (n + 1 < len && (k = read(fd, buf + n, len - 1 - n)) > 0)
    n += (size_t)k;
  buf[n] = 0;
  close(fd);
}

static bool parse_result(const char* out, Run* r) {
  const char* p = strstr(out, "RESULT ");
  memset(r, 0, sizeof(*r));
  if (!p) return false;
  char mode[16];
  int create;
  int n = sscanf(p,
                 "RESULT %15s create %d encoder %159s hw %d out %d err %d "
                 "dec %d decerr %d psnr %lf kbps",
                 mode, &create, r->encoder, &r->hw, &r->out, &r->cbErr,
                 &r->decoded, &r->decErr, &r->psnr);
  if (n != 9) return false;
  r->create = create;
  r->sent = N;
  const char* k = strstr(p, "kbps");
  k += 4;
  for (int i = 0; i < kMaxSec; i++) r->kbps[i] = strtod(k, (char**)&k);
  return true;
}

// pair <client on the list> <client not on it> <its identifier> <vcnencodefix>
static int cmd_pair(const char* binA, const char* binB, const char* idA,
                    const char* tool) {
  char why[200];
  if (llrc_parse_apps(idA, &gLlrc.apps, why, sizeof(why))) {
    printf("bad identifier: %s\n", why);
    return 2;
  }
  locate_llrc();
  if (!gLlrc.available) {
    printf("llrc unavailable here: %s\n", gLlrc.reason);
    return 1;
  }
  int fa = -1, fb = -1;
  pid_t a = spawn_child(binA, "ll", &fa), b = spawn_child(binB, "plain", &fb);
  CHECK(a > 0 && b > 0, "cannot start the clients");
  if (a <= 0 || b <= 0) return 1;
  printf("client A pid %d (%s, low latency), client B pid %d (plain)\n", a,
         binA, b);
  CHECK(llrc_app_of(a) != NULL, "client A is not seen as an app on the list");
  CHECK(llrc_app_of(b) == NULL, "client B is seen as an app on the list");
  sleep(3);  // both encode by now (the step comes at 5 s)
  int n;
  pid_t* svc = list_services(&n);
  int forA = 0, forB = 0;
  for (int i = 0; i < n; i++) {
    pid_t owner = 0;
    bool known;
    const LlrcApp* app = llrc_service_app(svc[i], &owner, &known);
    if (owner != a && owner != b) continue;
    task_t t;
    State s = kUnreadable;
    bool ours[kLlrcPieces];
    if (task_for_pid(mach_task_self(), svc[i], &t) == KERN_SUCCESS) {
      s = llrc_service_state(t, ours);
      mach_port_deallocate(mach_task_self(), t);
    }
    printf(
        "encoder service pid %d: responsible pid %d (client %c), on the "
        "list: %s, llrc %s\n",
        svc[i], owner, owner == a ? 'A' : 'B', app ? "yes" : "no",
        state_str(s));
    if (owner == a) {
      forA++;
      CHECK(app && s == kPatched, "A's service: on the list %d, llrc %s",
            app != NULL, state_str(s));
    } else {
      forB++;
      CHECK(!app && s == kOriginal, "B's service: on the list %d, llrc %s",
            app != NULL, state_str(s));
    }
  }
  free(svc);
  CHECK(forA == 1 && forB == 1,
        "%d encoder services for A and %d for B (want one each)", forA, forB);
  int st[kLlrcClientSites];
  task_t t;
  if (task_for_pid(mach_task_self(), a, &t) == KERN_SUCCESS) {
    CHECK(llrc_client_state_in(t, st) == kPatched,
          "A's client half not patched");
    mach_port_deallocate(mach_task_self(), t);
  }
  if (task_for_pid(mach_task_self(), b, &t) == KERN_SUCCESS) {
    CHECK(llrc_client_state_in(t, st) == kOriginal, "B was changed");
    mach_port_deallocate(mach_task_self(), t);
  }
  char cmd[1024];
  snprintf(cmd, sizeof(cmd),
           "'%s' status --no-preset --no-wide --no-async --no-cc --no-hevc10 "
           "--llrc=%s | grep -E 'llrc|pid (%d|%d)'",
           tool, idA, a, b);
  printf("-- %s status:\n", tool);
  fflush(stdout);
  if (system(cmd) != 0) printf("(status printed nothing for the clients)\n");
  static char outA[16384], outB[16384];
  read_all(fa, outA, sizeof(outA));
  read_all(fb, outB, sizeof(outB));
  int sa = 0, sb = 0;
  waitpid(a, &sa, 0);
  waitpid(b, &sb, 0);
  printf("-- client A:\n%s-- client B:\n%s", outA, outB);
  Run ra, rb;
  CHECK(parse_result(outA, &ra), "no result from A");
  CHECK(parse_result(outB, &rb), "no result from B");
  check_llrc_run("A (on the list)", &ra);
  CHECK(rb.create == 0 && strstr(rb.encoder, "h264.gva") && rb.hw &&
            rb.out == N && rb.decErr == 0,
        "B: create %d, %s, hardware %d, %d frames, %d decode errors",
        (int)rb.create, rb.encoder, rb.hw, rb.out, rb.decErr);
  printf(
      "B (not on the list, Apple's rate control): second after the step "
      "%.0f kbit/s, seconds 6-9 %.0f\n",
      rb.kbps[5], avg_kbps(&rb, 6, 10));
  printf("llrc_gpu_test pair: %d failures\n", gFails);
  return gFails ? 1 : 0;
}

int main(int argc, char** argv) {
  setvbuf(stdout, NULL, _IOLBF, 0);
  if (argc >= 2 && !strcmp(argv[1], "inproc"))
    return cmd_inproc(!(argc >= 3 && !strcmp(argv[2], "--no-fps")));
  if (argc == 3 && !strcmp(argv[1], "client")) return cmd_client(argv[2]);
  if (argc == 6 && !strcmp(argv[1], "pair"))
    return cmd_pair(argv[2], argv[3], argv[4], argv[5]);
  fprintf(stderr,
          "usage: llrc_gpu_test inproc [--no-fps]\n"
          "       llrc_gpu_test pair <client on the list> <client not on it> "
          "<its signing identifier> <vcnencodefix>   (tests/llrc_e2e.sh)\n");
  return 2;
}
