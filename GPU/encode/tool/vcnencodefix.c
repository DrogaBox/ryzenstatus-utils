// vcnencodefix - user-space half of VCNEncodeFix.
//
// Applies four patches inside every VTEncoderXPCService (the process where
// macOS runs hardware video encoders):
//   preset  AMDRadeonVADriver2: the VCN encoder gets a speed (or
//           balance/quality) preset on every frame
//   wide    AppleGVAHEVCEncoder: HEVC encodes wider than 4096 no longer hang
//           the GPU's compute channel
//   hevc10  AMDRadeonVADriver2: VCN 3 10-bit HEVC gets 10-bit P010 input
//           format packets and the slice's Cr QP offset
//   async   AppleGVAHEVCEncoder: EncodeFrame returns once the frame is handed
//           to the GPU, so the GPU encodes one frame while the client copies
//           and sends the next one (VCN0 was idle during that time)
// and one inside every ContinuityCaptureAgent (an iPhone used as a camera),
// avconferenced (FaceTime calls) and AirPlayXPCHelper (AirPlay sender), the
// processes that handle video calls and AirPlay:
//   cc      VideoProcessing: the incoming HEVC stream is decoded by the GPU
//           instead of the CPU, and FaceTime's encoder is a local one instead
//           of the T2's (which a Mac Pro or iMac Pro board-id without a T2
//           does not have)
// and, only with --widedec, one inside every VTDecoderXPCService (the process
// where macOS runs hardware video decoders):
//   widedec AMDRadeonVADriver2: HEVC wider than 4096 is decoded by the GPU,
//           up to 8192x4320
// and, only with --llrc, a pair for the apps on its list (Chrome, Discord,
// WhatsApp by default):
//   llrc    in every process of such an app, VideoToolbox and VideoProcessing
//           ignore EnableLowLatencyRateControl, so the app gets the hardware
//           encoder instead of software; in the VTEncoderXPCService started
//           for such an app (its responsible process, which launchd sets to
//           the app that asked for it), AppleGVA and the driver hand the
//           session's bitrate to the VCN firmware's own rate control. Every
//           other encoder service and process keeps Apple's code.
// See patches.c for what each patch changes. The bytes are written into the
// target the way a debugger writes a breakpoint: the page is made copy-on-write
// in that process only and the process is suspended for the write. Nothing on
// disk changes; a patched process keeps the patch until it exits.
//
// The driver and VideoProcessing live in the dyld shared cache, mapped at the
// same address in every process, so their sites are found once in this
// process (and their bytes are checked again in each target). The HEVC plug-in
// is a file that each service loads with dlopen when its first HEVC session is
// created, at its own address. launchd starts every such service, so the kernel
// is asked to report launchd's forks and the loop sleeps in between; a new
// service is found within about 10 ms of its launch, its dyld image list is
// then watched every 10 ms while the plug-in is not loaded yet, and the plug-in is patched as soon as it appears (in OBS the
// first frame follows the launch by about 260 ms; a 250 ms scan alone lost that
// race). The patched code runs on every frame, so a service whose plug-in was
// already in use is fixed from its next frame.
//
// Checks before anything is written: the image's LC_UUID must be one of the
// validated builds (patches.c), the site's bytes must occur exactly once in its
// __text, the target must hold the original (or already the patched) bytes, and
// no thread of the target may be executing inside them. Anything else is left
// alone. async also needs no thread anywhere inside the encoder's EncodeFrame,
// CompleteFrames or destructor (return addresses on each thread's stack are
// checked too), and its code goes into a page allocated next to the plug-in.
// async is not undone by unpatch: a session with a frame in flight would race
// with the original code, so it stays until the service exits. The same holds
// for llrc's service half: the firmware keeps the rate control it was given
// until the session ends, so it stays until the service exits too; its client
// half can be undone.
//
// It also edits OpenCore's config.plist for the kernel half
// (VCNEncodeFloor.kext); see efi.c.
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <mach-o/dyld_images.h>
#include <mach-o/loader.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <signal.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/event.h>
#include <sys/mman.h>
#include <sys/param.h>
#include <sys/proc_info.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>
#include <uuid/uuid.h>

#include "clock_floor.h"
#include "efi.h"
#include "patches.h"

#ifndef VERSION
#define VERSION "dev"
#endif

// libdyld exports (mach-o/dyld_priv.h is not in the public SDK).
struct dyld_shared_cache_dylib_text_info {
  uint64_t version;
  uint64_t loadAddressUnslid;
  uint64_t textSegmentSize;
  uuid_t dylibUuid;
  const char* path;
  uint64_t textSegmentOffset;
};
extern int dyld_shared_cache_iterate_text(
    const uuid_t cacheUuid,
    void (^callback)(const struct dyld_shared_cache_dylib_text_info* info));
extern bool _dyld_get_shared_cache_uuid(uuid_t uuid);
extern const void* _dyld_get_shared_cache_range(size_t* length);

static const char* kServicePath =
    "/System/Library/Frameworks/VideoToolbox.framework/Versions/A/XPCServices/"
    "VTEncoderXPCService.xpc/Contents/MacOS/VTEncoderXPCService";
static const char* kDecoderPath =
    "/System/Library/Frameworks/VideoToolbox.framework/Versions/A/XPCServices/"
    "VTDecoderXPCService.xpc/Contents/MacOS/VTDecoderXPCService";

// ---- configuration and located sites ----

static struct {
  bool enabled, available;
  char reason[200];
  uint32_t op;
  const PresetBuild*
      build;      // the validated build of the driver in the shared cache
  uint64_t site;  // same address in every process
  uint8_t repl[kPresetLen];
} gPreset;

static struct {
  bool enabled, available;
  char reason[200];
  const CcBuild* build;     // the validated build of VideoProcessing
  uint64_t site[kCcSites];  // same address in every process
  uint8_t repl[kCcSites][kCcMaxWrite];
} gCc;

static struct {
  bool enabled, available;
  char reason[200];
  uuid_t uuid;
  const WideBuild* build;   // the validated build of the plug-in on disk
  uint64_t callVm, caveVm;  // image addresses before the slide
  uint8_t call[kWideCallLen], cave[kWideCaveLen];
} gWide;

static struct {
  bool enabled, available;
  char reason[200];
  uuid_t uuid;
  const AsyncBuild* build;  // the validated build of the plug-in on disk
} gAsync;

static struct {
  bool enabled, available;
  char reason[200];
  uuid_t uuid;
  const ControlsBuild* build;  // the validated build of the plug-in on disk
} gControls;

static struct {
  bool enabled, available;
  char reason[200];
  const Hevc10Build*
      build;  // the validated build of the driver in the shared cache
  uint64_t fmtSite, dbkSite;  // same addresses in every process
} gHevc10;

static struct {
  bool enabled, available;
  char reason[200];
  const WidedecBuild*
      build;  // the validated build of the driver in the shared cache
  uint64_t capSite, dpbSite;  // first byte of each find, same addresses in
                              // every process
} gWidedec;

static struct {
  bool enabled, available;
  char reason[200];
  const LlrcBuild* build;  // the validated build of all four images
  LlrcSites sites;         // same addresses in every process
  LlrcAppList apps;        // the apps it acts on
  char list[256];          // their names, for the log and status
  uint8_t caveA[kLlrcCaveALen], caveB[kLlrcCaveBLen], jump[kLlrcJumpLen];
} gLlrc;

// The service's log, when standard output is a regular file (launchd's
// StandardOutPath). newsyslog rotates it by renaming it; launchd keeps writing
// to the renamed file, so before each line the path is compared with what
// standard output is, and reopened.
static char gLogPath[MAXPATHLEN];

static void logReopen(void) {
  if (!gLogPath[0]) return;
  struct stat at, out;
  if (fstat(STDOUT_FILENO, &out) == 0 && stat(gLogPath, &at) == 0 &&
      at.st_dev == out.st_dev && at.st_ino == out.st_ino)
    return;
  int fd = open(gLogPath, O_WRONLY | O_APPEND | O_CREAT, 0644);
  if (fd < 0) return;
  fflush(stdout);
  dup2(fd, STDOUT_FILENO);
  dup2(fd, STDERR_FILENO);
  // open() returns 1 or 2 when that descriptor was closed: keep it then
  if (fd != STDOUT_FILENO && fd != STDERR_FILENO) close(fd);
}

static void logFollow(void) {
  struct stat out;
  if (fstat(STDOUT_FILENO, &out) == 0 && S_ISREG(out.st_mode) &&
      fcntl(STDOUT_FILENO, F_GETPATH, gLogPath) == -1)
    gLogPath[0] = 0;
}

static void logf_(const char* fmt, ...) __attribute__((format(printf, 1, 2)));
static void logf_(const char* fmt, ...) {
  logReopen();
  char ts[32];
  struct timeval tv;
  gettimeofday(&tv, NULL);
  time_t t = tv.tv_sec;
  strftime(ts, sizeof(ts), "%Y-%m-%d %H:%M:%S", localtime(&t));
  printf("%s.%03d ", ts, (int)(tv.tv_usec / 1000));
  va_list ap;
  va_start(ap, fmt);
  vprintf(fmt, ap);
  va_end(ap);
  printf("\n");
  fflush(stdout);
}

// The encoder service is an Apple platform process. task_for_pid lets root past
// its own checks, but then asks AMFI, and AMFI (checked in IDA on 15.8.3) only
// lets root get such a task port while SIP's "Debugging Restrictions" are off,
// i.e. while csr_check(CSR_ALLOW_TASK_FOR_PID) allows it; otherwise
// task_for_pid returns KERN_FAILURE, "(os/kern) failure". csr_check here asks
// the kernel the same question.
extern int csr_check(uint32_t mask);
#define CSR_ALLOW_TASK_FOR_PID (1u << 2)
static bool sip_blocks_access(void) {
  return csr_check(CSR_ALLOW_TASK_FOR_PID) != 0;
}
static const char* kSipHint =
    "SIP Debugging Restrictions are on, so macOS refuses access to the "
    "encoder and the video-call processes; "
    "add 0x4 to csr-active-config (see README, Requirements)";

static int parse_preset(const char* s, uint32_t* op) {
  if (!strcmp(s, "speed"))
    *op = kPresetSpeed;
  else if (!strcmp(s, "balance"))
    *op = kPresetBalance;
  else if (!strcmp(s, "quality"))
    *op = kPresetQuality;
  else
    return -1;
  return 0;
}

static const char* preset_name(uint32_t op) {
  return op == kPresetSpeed     ? "speed"
         : op == kPresetBalance ? "balance"
         : op == kPresetQuality ? "quality"
                                : "?";
}

// Finds __TEXT,__text and LC_UUID of a Mach-O image in memory (header at mh,
// `avail` readable bytes).
static const struct section_64* macho_text(const struct mach_header_64* mh,
                                           size_t avail, const uint8_t** uuid) {
  if (avail < sizeof(*mh) || mh->magic != MH_MAGIC_64 ||
      mh->sizeofcmds > avail - sizeof(*mh))
    return NULL;
  const uint8_t *p = (const uint8_t*)(mh + 1), *end = p + mh->sizeofcmds;
  const struct section_64* text = NULL;
  if (uuid) *uuid = NULL;
  for (uint32_t i = 0; i < mh->ncmds && p + sizeof(struct load_command) <= end;
       i++) {
    const struct load_command* c = (const void*)p;
    if (c->cmdsize < sizeof(*c) || p + c->cmdsize > end) return NULL;
    if (c->cmd == LC_SEGMENT_64) {
      const struct segment_command_64* seg = (const void*)c;
      const struct section_64* sec = (const void*)(seg + 1);
      for (uint32_t j = 0;
           j < seg->nsects && (const uint8_t*)(sec + j + 1) <= p + c->cmdsize;
           j++)
        if (!strcmp(sec[j].segname, "__TEXT") &&
            !strcmp(sec[j].sectname, "__text"))
          text = &sec[j];
    } else if (c->cmd == LC_UUID && uuid)
      *uuid = ((const struct uuid_command*)c)->uuid;
    p += c->cmdsize;
  }
  return text;
}

static size_t count_matches(const uint8_t* hay, size_t n, const uint8_t* needle,
                            size_t len, size_t* at) {
  size_t m = 0;
  for (size_t i = 0; i + len <= n; i++)
    if (hay[i] == needle[0] && !memcmp(hay + i, needle, len)) {
      m++;
      *at = i;
    }
  return m;
}

// Address in this process of an image of the dyld shared cache (0 if it is not
// in the cache, -1 if there is no cache), its UUID and the cache's slide (the
// image's load commands hold unslid addresses).
static uint64_t cache_image(const char* path, char uuidStr[40],
                            uint64_t* slideOut) {
  size_t len = 0;
  const uint8_t* base = _dyld_get_shared_cache_range(&len);
  uuid_t cache;
  if (!base || memcmp(base, "dyld_v1", 7) != 0 ||
      !_dyld_get_shared_cache_uuid(cache))
    return (uint64_t)-1;
  uint32_t mappingOffset;
  memcpy(&mappingOffset, base + 16, 4);
  uint64_t unslidBase;
  memcpy(&unslidBase, base + mappingOffset, 8);
  uint64_t slide = (uint64_t)base - unslidBase;
  __block uint64_t unslid = 0;
  dyld_shared_cache_iterate_text(
      cache, ^(const struct dyld_shared_cache_dylib_text_info* info) {
        if (info->path && !strcmp(info->path, path)) {
          unslid = info->loadAddressUnslid;
          uuid_unparse_upper(info->dylibUuid, uuidStr);
        }
      });
  *slideOut = slide;
  return unslid ? unslid + slide : 0;
}

static void locate_preset(void) {
  gPreset.available = false;
  char uuidStr[40] = "";
  uint64_t slide = 0, addr = cache_image(kPresetImage, uuidStr, &slide);
  if (addr == (uint64_t)-1) {
    snprintf(gPreset.reason, sizeof(gPreset.reason), "no dyld shared cache");
    return;
  }
  if (!addr) {
    snprintf(
        gPreset.reason, sizeof(gPreset.reason),
        "AMDRadeonVADriver2 is not in the shared cache (no AMD GPU driver?)");
    return;
  }
  gPreset.build = preset_build(uuidStr);
  if (!gPreset.build) {
    snprintf(gPreset.reason, sizeof(gPreset.reason),
             "AMDRadeonVADriver2 build %s is not a validated build", uuidStr);
    return;
  }
  const struct mach_header_64* mh = (const void*)addr;
  const struct section_64* text = macho_text(mh, 65536, NULL);
  if (!text) {
    snprintf(gPreset.reason, sizeof(gPreset.reason),
             "AMDRadeonVADriver2: no __text");
    return;
  }
  size_t at = 0,
         m = count_matches((const void*)(text->addr + slide), text->size,
                           gPreset.build->find, kPresetFindLen, &at);
  if (m != 1) {
    snprintf(gPreset.reason, sizeof(gPreset.reason),
             "AMDRadeonVADriver2: site found %zu times, expected once", m);
    return;
  }
  gPreset.site = text->addr + slide + at;
  build_preset(gPreset.repl, gPreset.op);
  gPreset.available = true;
}

static void locate_cc(void) {
  gCc.available = false;
  char uuidStr[40] = "";
  uint64_t slide = 0, addr = cache_image(kCcImage, uuidStr, &slide);
  if (addr == (uint64_t)-1 || !addr) {
    snprintf(gCc.reason, sizeof(gCc.reason), "%s",
             addr ? "no dyld shared cache"
                  : "VideoProcessing is not in the shared cache");
    return;
  }
  const CcBuild* b = cc_build(uuidStr);
  if (!b) {
    snprintf(gCc.reason, sizeof(gCc.reason),
             "VideoProcessing build %s is not a validated build", uuidStr);
    return;
  }
  const struct section_64* text = macho_text((const void*)addr, 65536, NULL);
  if (!text) {
    snprintf(gCc.reason, sizeof(gCc.reason), "VideoProcessing: no __text");
    return;
  }
  char why[160];
  if (!cc_locate(b, (const uint8_t*)(text->addr + slide), text->size,
                 text->addr + slide, gCc.site, why, sizeof(why))) {
    snprintf(gCc.reason, sizeof(gCc.reason), "VideoProcessing: %s", why);
    return;
  }
  gCc.build = b;
  for (int k = 0; k < kCcSites; k++) build_cc(&b->site[k], gCc.repl[k]);
  gCc.available = true;
}

static void locate_hevc10(void) {
  gHevc10.available = false;
  char uuidStr[40] = "";
  uint64_t slide = 0, addr = cache_image(kPresetImage, uuidStr, &slide);
  if (addr == (uint64_t)-1) {
    snprintf(gHevc10.reason, sizeof(gHevc10.reason), "no dyld shared cache");
    return;
  }
  if (!addr) {
    snprintf(
        gHevc10.reason, sizeof(gHevc10.reason),
        "AMDRadeonVADriver2 is not in the shared cache (no AMD GPU driver?)");
    return;
  }
  const struct section_64* text = macho_text((const void*)addr, 65536, NULL);
  if (!text) {
    snprintf(gHevc10.reason, sizeof(gHevc10.reason),
             "AMDRadeonVADriver2: no __text");
    return;
  }
  uint64_t textAddr = text->addr + slide;
  size_t textSize = text->size;
  gHevc10.build = hevc10_build(uuidStr);
  if (!gHevc10.build) {
    snprintf(gHevc10.reason, sizeof(gHevc10.reason),
             "AMDRadeonVADriver2 build %s is not a validated build", uuidStr);
    return;
  }
  size_t atFmt = 0, mFmt = count_matches((const void*)textAddr, textSize,
                                         gHevc10.build->fmtFind,
                                         kHevc10FmtFindLen, &atFmt);
  if (mFmt != 1) {
    snprintf(gHevc10.reason, sizeof(gHevc10.reason),
             "AMDRadeonVADriver2: format site found %zu times, expected once",
             mFmt);
    return;
  }
  size_t atDbk = 0, mDbk = count_matches((const void*)textAddr, textSize,
                                         gHevc10.build->dbkFind,
                                         kHevc10DbkFindLen, &atDbk);
  if (mDbk != 1) {
    snprintf(
        gHevc10.reason, sizeof(gHevc10.reason),
        "AMDRadeonVADriver2: deblocking site found %zu times, expected once",
        mDbk);
    return;
  }
  gHevc10.fmtSite = textAddr + atFmt;
  gHevc10.dbkSite = textAddr + atDbk;
  gHevc10.available = true;
}

static void locate_widedec(void) {
  gWidedec.available = false;
  char uuidStr[40] = "";
  uint64_t slide = 0, addr = cache_image(kPresetImage, uuidStr, &slide);
  if (addr == (uint64_t)-1) {
    snprintf(gWidedec.reason, sizeof(gWidedec.reason), "no dyld shared cache");
    return;
  }
  if (!addr) {
    snprintf(
        gWidedec.reason, sizeof(gWidedec.reason),
        "AMDRadeonVADriver2 is not in the shared cache (no AMD GPU driver?)");
    return;
  }
  gWidedec.build = widedec_build(uuidStr);
  if (!gWidedec.build) {
    snprintf(gWidedec.reason, sizeof(gWidedec.reason),
             "AMDRadeonVADriver2 build %s is not a validated build", uuidStr);
    return;
  }
  const struct section_64* text = macho_text((const void*)addr, 65536, NULL);
  if (!text) {
    snprintf(gWidedec.reason, sizeof(gWidedec.reason),
             "AMDRadeonVADriver2: no __text");
    return;
  }
  const uint64_t textAddr = text->addr + slide;
  size_t atCap = 0, atDpb = 0;
  size_t mCap = count_matches((const void*)textAddr, text->size,
                              gWidedec.build->capFind, kWidedecCapFindLen,
                              &atCap);
  size_t mDpb = count_matches((const void*)textAddr, text->size,
                              gWidedec.build->dpbFind, kWidedecDpbFindLen,
                              &atDpb);
  if (mCap != 1 || mDpb != 1) {
    snprintf(gWidedec.reason, sizeof(gWidedec.reason),
             "AMDRadeonVADriver2: width check found %zu times, buffer size %zu "
             "times, expected once each",
             mCap, mDpb);
    return;
  }
  gWidedec.capSite = textAddr + atCap;
  gWidedec.dpbSite = textAddr + atDpb;
  gWidedec.available = true;
}

static void locate_wide(void) {
  gWide.available = false;
  int fd = open(kWideImage, O_RDONLY);
  if (fd < 0) {
    snprintf(gWide.reason, sizeof(gWide.reason), "%s: %s", kWideImage,
             strerror(errno));
    return;
  }
  struct stat st;
  void* map = MAP_FAILED;
  if (fstat(fd, &st) == 0 && st.st_size > 0)
    map = mmap(NULL, (size_t)st.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
  close(fd);
  if (map == MAP_FAILED) {
    snprintf(gWide.reason, sizeof(gWide.reason),
             "cannot read the HEVC plug-in");
    return;
  }
  const struct mach_header_64* mh = map;
  const uint8_t* uuid = NULL;
  const struct section_64* text = macho_text(mh, (size_t)st.st_size, &uuid);
  char uuidStr[40] = "?";
  if (uuid) uuid_unparse_upper(uuid, uuidStr);
  if (!text || !uuid)
    snprintf(gWide.reason, sizeof(gWide.reason),
             "HEVC plug-in: not a single-architecture x86_64 image");
  else if (!(gWide.build = wide_build(uuidStr)))
    snprintf(gWide.reason, sizeof(gWide.reason),
             "AppleGVAHEVCEncoder build %s is not a validated build", uuidStr);
  else if ((uint64_t)text->offset + text->size > (uint64_t)st.st_size)
    snprintf(gWide.reason, sizeof(gWide.reason),
             "HEVC plug-in: __text outside the file");
  else {
    memcpy(gWide.uuid, uuid, 16);
    size_t at = 0,
           m = count_matches((const uint8_t*)map + text->offset, text->size,
                             gWide.build->find, kWideFindLen, &at);
    uint64_t caveVm =
        sizeof(*mh) + mh->sizeofcmds;  // __TEXT starts at file offset 0 /
                                       // vmaddr 0 in this image
    bool caveZero = caveVm + kWideCaveLen <= text->addr &&
                    caveVm + kWideCaveLen <= (uint64_t)st.st_size;
    for (uint64_t i = 0; caveZero && i < kWideCaveLen; i++)
      caveZero = ((const uint8_t*)map)[caveVm + i] == 0;
    if (m != 1)
      snprintf(gWide.reason, sizeof(gWide.reason),
               "HEVC plug-in: site found %zu times, expected once", m);
    else if (!caveZero)
      snprintf(gWide.reason, sizeof(gWide.reason),
               "HEVC plug-in: no free space after the load commands");
    else {
      gWide.callVm = text->addr + at;
      gWide.caveVm = caveVm;
      build_wide(gWide.build, gWide.call, gWide.cave, gWide.callVm,
                 gWide.caveVm);
      gWide.available = true;
    }
  }
  munmap(map, (size_t)st.st_size);
}

static void locate_async(void) {
  gAsync.available = false;
  int fd = open(kWideImage, O_RDONLY);
  if (fd < 0) {
    snprintf(gAsync.reason, sizeof(gAsync.reason), "%s: %s", kWideImage,
             strerror(errno));
    return;
  }
  struct stat st;
  void* map = MAP_FAILED;
  if (fstat(fd, &st) == 0 && st.st_size > 0)
    map = mmap(NULL, (size_t)st.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
  close(fd);
  if (map == MAP_FAILED) {
    snprintf(gAsync.reason, sizeof(gAsync.reason),
             "cannot read the HEVC plug-in");
    return;
  }
  const struct mach_header_64* mh = map;
  const uint8_t* uuid = NULL;
  const struct section_64* text = macho_text(mh, (size_t)st.st_size, &uuid);
  char uuidStr[40] = "?";
  if (uuid) uuid_unparse_upper(uuid, uuidStr);
  const AsyncBuild* b = NULL;
  if (!text || !uuid)
    snprintf(gAsync.reason, sizeof(gAsync.reason),
             "HEVC plug-in: not a single-architecture x86_64 image");
  else if (!(b = async_build(uuidStr)))
    snprintf(gAsync.reason, sizeof(gAsync.reason),
             "AppleGVAHEVCEncoder build %s is not a validated build", uuidStr);
  else {
    // __TEXT starts at file offset 0 / vmaddr 0 in this image
    const uint8_t* m = map;
    uint64_t end = text->addr + text->size;
    bool same = end <= (uint64_t)st.st_size && b->pushOff + kAsyncPushLen <= end &&
                b->dispOff + kAsyncDispLen <= end &&
                !memcmp(m + b->pushOff, b->push, kAsyncPushLen) &&
                !memcmp(m + b->dispOff, b->disp, kAsyncDispLen);
    for (int k = 0; same && k < kAsyncSites; k++)
      same = b->site[k].off + b->site[k].len <= end &&
             !memcmp(m + b->site[k].off, b->site[k].orig, b->site[k].len);
    if (!same)
      snprintf(gAsync.reason, sizeof(gAsync.reason),
               "HEVC plug-in: the async sites hold other bytes");
    else {
      memcpy(gAsync.uuid, uuid, 16);
      gAsync.build = b;
      gAsync.available = true;
    }
  }
  munmap(map, (size_t)st.st_size);
}

static void locate_controls(void) {
  gControls.available = false;
  int fd = open(kWideImage, O_RDONLY);
  if (fd < 0) {
    snprintf(gControls.reason, sizeof(gControls.reason), "%s: %s",
             kWideImage, strerror(errno));
    return;
  }
  struct stat st;
  void* map = MAP_FAILED;
  if (fstat(fd, &st) == 0 && st.st_size > 0)
    map = mmap(NULL, (size_t)st.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
  close(fd);
  if (map == MAP_FAILED) {
    snprintf(gControls.reason, sizeof(gControls.reason),
             "cannot read the HEVC plug-in");
    return;
  }
  const struct mach_header_64* mh = map;
  const uint8_t* uuid = NULL;
  const struct section_64* text = macho_text(mh, (size_t)st.st_size, &uuid);
  char uuidStr[40] = "?";
  if (uuid) uuid_unparse_upper(uuid, uuidStr);
  const ControlsBuild* b = NULL;
  if (!text || !uuid)
    snprintf(gControls.reason, sizeof(gControls.reason),
             "HEVC plug-in: not a single-architecture x86_64 image");
  else if (!(b = controls_build(uuidStr)))
    snprintf(gControls.reason, sizeof(gControls.reason),
             "AppleGVAHEVCEncoder build %s is not a validated build", uuidStr);
  else if (!controls_check(b, (const uint8_t*)map, (size_t)st.st_size,
                           gControls.reason, sizeof(gControls.reason))) {
    // reason already set by controls_check
  } else {
    memcpy(gControls.uuid, uuid, 16);
    gControls.build = b;
    gControls.available = true;
  }
  munmap(map, (size_t)st.st_size);
}

// llrc_locate's reader for this process: the bytes in place, once the range
// is known to lie in readable mappings. The shared cache region reads as one
// mapped entry here, so this catches a pointer outside the cache or into a
// protected mapping, but not one into a gap between two images of the cache.
static const uint8_t* own_map(void* ctx, uint64_t addr, size_t len) {
  (void)ctx;
  uint64_t a = addr, end = addr + len;
  if (end < addr) return NULL;
  while (a < end) {
    mach_vm_address_t r = a;
    mach_vm_size_t sz = 0;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t n = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t obj = MACH_PORT_NULL;
    if (mach_vm_region(mach_task_self(), &r, &sz, VM_REGION_BASIC_INFO_64,
                       (vm_region_info_t)&info, &n, &obj) != KERN_SUCCESS ||
        r > a || !(info.protection & VM_PROT_READ))
      return NULL;
    a = r + sz;
  }
  return (const uint8_t*)addr;
}

static void locate_llrc(void) {
  gLlrc.available = false;
  char uuid[kLlrcImages][40];
  const char* uuids[kLlrcImages];
  uint64_t img[kLlrcImages], slide = 0;
  for (int k = 0; k < kLlrcImages; k++) {
    uuid[k][0] = 0;
    img[k] = cache_image(kLlrcImage[k], uuid[k], &slide);
    uuids[k] = uuid[k];
    if (img[k] == (uint64_t)-1 || !img[k]) {
      snprintf(gLlrc.reason, sizeof(gLlrc.reason),
               "%s is not in the shared cache%s",
               strrchr(kLlrcImage[k], '/') + 1,
               k == 3 ? " (no AMD GPU driver?)" : "");
      return;
    }
  }
  const LlrcBuild* b = llrc_build(uuids, NULL);
  if (!b) {
    const LlrcBuild* v = llrc_build_at(0);
    for (int k = 0; k < kLlrcImages; k++)
      if (strcmp(v->uuid[k], uuid[k]) != 0) {
        snprintf(gLlrc.reason, sizeof(gLlrc.reason),
                 "%s build %s is not a validated build (only %s is)",
                 strrchr(kLlrcImage[k], '/') + 1, uuid[k], v->macos);
        return;
      }
    snprintf(gLlrc.reason, sizeof(gLlrc.reason), "not a validated build");
    return;
  }
  char why[200];
  while (b && !llrc_locate(b, img, slide, own_map, NULL, &gLlrc.sites, why,
                           sizeof(why)))
    b = llrc_build(uuids, b);
  if (!b) {
    snprintf(gLlrc.reason, sizeof(gLlrc.reason), "%s", why);
    return;
  }
  gLlrc.build = b;
  llrc_cave_a(b, slide, gLlrc.caveA);
  if (!llrc_cave_b(gLlrc.sites.caveB, gLlrc.sites.setup, gLlrc.caveB) ||
      !llrc_jump(gLlrc.sites.fill, gLlrc.sites.caveA, gLlrc.jump)) {
    snprintf(gLlrc.reason, sizeof(gLlrc.reason), "a cave is out of reach");
    return;
  }
  gLlrc.available = true;
}

// ---- llrc: which app a process belongs to ----

// libsystem_kernel and libquarantine exports (no public header).
extern int csops(pid_t pid, unsigned int ops, void* useraddr, size_t usersize);
extern pid_t responsibility_get_pid_responsible_for_pid(pid_t pid);
#define CS_OPS_STATUS 0
#define CS_OPS_IDENTITY 11
#define CS_OPS_TEAMID 14
#define CS_VALID 0x1u

// The code-signing identifier and Team ID (empty when there is none) of a
// running process; false unless its signature is valid. The kernel answers
// from the signature it checked when the process started.
static bool proc_signing(pid_t pid, char id[kLlrcMaxId], char team[32]) {
  uint32_t flags = 0;
  if (csops(pid, CS_OPS_STATUS, &flags, sizeof(flags)) != 0 ||
      !(flags & CS_VALID))
    return false;
  struct {
    uint32_t magic, len;
    char s[kLlrcMaxId];
  } blob;
  memset(&blob, 0, sizeof(blob));
  if (csops(pid, CS_OPS_IDENTITY, &blob, sizeof(blob)) != 0 ||
      !memchr(blob.s, 0, sizeof(blob.s)))
    return false;
  memcpy(id, blob.s, kLlrcMaxId);
  team[0] = 0;
  struct {
    uint32_t magic, len;
    char s[32];
  } tb;
  memset(&tb, 0, sizeof(tb));
  if (csops(pid, CS_OPS_TEAMID, &tb, sizeof(tb)) == 0 &&
      memchr(tb.s, 0, sizeof(tb.s)))
    memcpy(team, tb.s, sizeof(tb.s));
  return true;
}

// The app on the llrc list a process belongs to, or NULL.
static const LlrcApp* llrc_app_of(pid_t pid) {
  char id[kLlrcMaxId], team[32];
  if (pid <= 1 || !proc_signing(pid, id, team)) return NULL;
  return llrc_match(&gLlrc.apps, id, team);
}

// The app an encoder service was started for: launchd starts one
// VTEncoderXPCService per client process and makes the client's responsible
// process (the app itself, also for its helper processes) responsible for it.
// *known false: no responsible process yet (or it already exited).
static const LlrcApp* llrc_service_app(pid_t svc, pid_t* owner, bool* known) {
  pid_t r = responsibility_get_pid_responsible_for_pid(svc);
  if (owner) *owner = r;
  *known = r > 1 && r != svc && (kill(r, 0) == 0 || errno == EPERM);
  return *known ? llrc_app_of(r) : NULL;
}

static bool is_llrc_client(pid_t pid) { return llrc_app_of(pid) != NULL; }

// ---- target processes ----

typedef enum {
  kOriginal,
  kPatched,
  kOther,
  kUnreadable,
  kNotLoaded,
  kPartial
} State;
static const char* state_str(State s) {
  static const char* n[] = {"original",   "patched",        "unexpected bytes",
                            "unreadable", "not loaded yet", "partly patched"};
  return n[s];
}

static bool rd(task_t task, uint64_t addr, void* buf, size_t len) {
  mach_vm_size_t got = 0;
  return mach_vm_read_overwrite(task, addr, len, (mach_vm_address_t)buf,
                                &got) == KERN_SUCCESS &&
         got == len;
}

static State preset_state(task_t task, uint32_t* op) {
  const uint8_t* find = gPreset.build->find;
  uint8_t cur[kPresetFindLen];
  if (!rd(task, gPreset.site, cur, sizeof(cur))) return kUnreadable;
  if (!memcmp(cur, find, sizeof(cur))) return kOriginal;
  if (memcmp(cur + kPresetLen, find + kPresetLen, sizeof(cur) - kPresetLen) !=
          0 ||
      !is_preset_patched(cur))
    return kOther;
  if (op) memcpy(op, cur + 1, 4);
  return kPatched;
}

static State hevc10_state(task_t task) {
  const Hevc10Build* b = gHevc10.build;
  uint8_t fmt[kHevc10FmtFindLen], dbk[kHevc10DbkFindLen];
  if (!rd(task, gHevc10.fmtSite, fmt, sizeof(fmt)) ||
      !rd(task, gHevc10.dbkSite, dbk, sizeof(dbk)))
    return kUnreadable;
  bool dbkTail = !memcmp(dbk + kHevc10DbkLen, b->dbkFind + kHevc10DbkLen,
                         sizeof(dbk) - kHevc10DbkLen);
  if (dbkTail && !memcmp(fmt, b->fmtFind, sizeof(fmt)) &&
      !memcmp(dbk, b->dbkFind, kHevc10DbkLen))
    return kOriginal;
  if (dbkTail && !memcmp(fmt, b->fmtRepl, kHevc10FmtLen) &&
      !memcmp(dbk, b->dbkRepl, kHevc10DbkLen))
    return kPatched;
  return kOther;
}

// kPartial: one site patched and the other original, as another tool that only
// lifts the width check leaves it.
static State widedec_state(task_t task) {
  uint8_t cap[kWidedecCapFindLen], dpb[kWidedecDpbFindLen];
  if (!rd(task, gWidedec.capSite, cap, sizeof(cap)) ||
      !rd(task, gWidedec.dpbSite, dpb, sizeof(dpb)))
    return kUnreadable;
  const int c = widedec_cap_state(gWidedec.build, cap),
            d = widedec_dpb_state(gWidedec.build, dpb);
  if (c < 0 || d < 0) return kOther;
  return c != d ? kPartial : c ? kPatched : kOriginal;
}

// Address of the HEVC plug-in in the target, 0 if not loaded. *count = the
// target's dyld image count.
static uint64_t wide_base(task_t task, uint32_t* count) {
  task_dyld_info_data_t di;
  mach_msg_type_number_t n = TASK_DYLD_INFO_COUNT;
  if (task_info(task, TASK_DYLD_INFO, (task_info_t)&di, &n) != KERN_SUCCESS ||
      !di.all_image_info_addr)
    return 0;
  struct {
    uint32_t version, infoArrayCount;
    uint64_t infoArray;
  } hdr;
  if (!rd(task, di.all_image_info_addr, &hdr, sizeof(hdr)) || !hdr.infoArray)
    return 0;
  if (count) *count = hdr.infoArrayCount;
  uint32_t c = hdr.infoArrayCount > 8192 ? 8192 : hdr.infoArrayCount;
  struct dyld_image_info* infos = calloc(c ? c : 1, sizeof(*infos));
  uint64_t base = 0;
  if (!infos) return 0;
  if (c && rd(task, hdr.infoArray, infos, c * sizeof(*infos))) {
    size_t plen = strlen(kWideImage) + 1;
    char path[512];
    for (uint32_t i = c; i-- > 0 && !base;)
      if (infos[i].imageFilePath &&
          rd(task, (uint64_t)infos[i].imageFilePath, path, plen) &&
          !memcmp(path, kWideImage, plen))
        base = (uint64_t)infos[i].imageLoadAddress;
  }
  free(infos);
  return base;
}

static State wide_state(task_t task, uint64_t base) {
  if (!base) return kNotLoaded;
  uint8_t hdr[4096];
  const uint8_t* uuid = NULL;
  if (!rd(task, base, hdr, sizeof(hdr))) return kUnreadable;
  if (!macho_text((const void*)hdr, sizeof(hdr), &uuid) || !uuid ||
      memcmp(uuid, gWide.uuid, 16) != 0)
    return kOther;
  const uint8_t* find = gWide.build->find;
  uint8_t call[kWideFindLen], cave[kWideCaveLen];
  if (!rd(task, base + gWide.callVm, call, sizeof(call)) ||
      !rd(task, base + gWide.caveVm, cave, sizeof(cave)))
    return kUnreadable;
  static const uint8_t zero[kWideCaveLen];
  bool tail = !memcmp(call + kWideCallLen, find + kWideCallLen,
                      sizeof(call) - kWideCallLen);
  if (tail && !memcmp(call, find, kWideCallLen) &&
      !memcmp(cave, zero, sizeof(cave)))
    return kOriginal;
  if (tail && !memcmp(call, gWide.call, kWideCallLen) &&
      !memcmp(cave, gWide.cave, sizeof(cave)))
    return kPatched;
  return kOther;
}

typedef struct {
  uint64_t addr;
  size_t len;
  const uint8_t* bytes;
  bool data;  // a pointer in a data page (llrc's vtable slot), not code
} Region;

static bool no_thread_inside(task_t task, const Region* r, int n) {
  thread_act_array_t threads;
  mach_msg_type_number_t count = 0;
  if (task_threads(task, &threads, &count) != KERN_SUCCESS) return false;
  bool clear = true;
  for (mach_msg_type_number_t i = 0; i < count; i++) {
    x86_thread_state64_t st;
    mach_msg_type_number_t sn = x86_THREAD_STATE64_COUNT;
    if (thread_get_state(threads[i], x86_THREAD_STATE64, (thread_state_t)&st,
                         &sn) != KERN_SUCCESS)
      clear = false;
    else
      for (int k = 0; k < n; k++)
        if (st.__rip >= r[k].addr && st.__rip < r[k].addr + r[k].len)
          clear = false;
    mach_port_deallocate(mach_task_self(), threads[i]);
  }
  vm_deallocate(mach_task_self(), (vm_address_t)threads,
                count * sizeof(thread_act_t));
  return clear;
}

// Writes `len` bytes at `addr` through a copy-on-write page of the target.
// A code page goes back to read+execute; a data page goes back to the
// protection it had (read-only for a vtable in __DATA_CONST).
static kern_return_t poke(task_t task, mach_vm_address_t addr,
                          const uint8_t* bytes, size_t len, bool data) {
  mach_vm_address_t page = addr & ~((mach_vm_address_t)vm_page_size - 1);
  mach_vm_size_t span = ((addr + len + vm_page_size - 1) &
                         ~((mach_vm_address_t)vm_page_size - 1)) -
                        page;
  vm_prot_t back = VM_PROT_READ | VM_PROT_EXECUTE;
  if (data) {
    mach_vm_address_t r = page;
    mach_vm_size_t sz = 0;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t n = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t obj = MACH_PORT_NULL;
    if (mach_vm_region(task, &r, &sz, VM_REGION_BASIC_INFO_64,
                       (vm_region_info_t)&info, &n, &obj) != KERN_SUCCESS ||
        r > page || r + sz < page + span)
      return KERN_INVALID_ADDRESS;
    back = info.protection & (VM_PROT_READ | VM_PROT_WRITE | VM_PROT_EXECUTE);
  }
  kern_return_t kr = mach_vm_protect(
      task, page, span, FALSE, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
  if (kr == KERN_SUCCESS)
    kr = mach_vm_write(task, addr, (vm_offset_t)bytes,
                       (mach_msg_type_number_t)len);
  kern_return_t kr2 = mach_vm_protect(task, page, span, FALSE, back);
  return kr == KERN_SUCCESS ? kr2 : kr;
}

// Writes the regions in order with the task suspended. Returns 0 on success.
// If a later region fails, the regions already written are put back, so a
// patch made of several sites is never left half applied.
static int write_regions(task_t task, const Region* r, int n, char* err,
                         size_t errLen) {
  for (int attempt = 0; attempt < 50; attempt++) {
    if (task_suspend(task) != KERN_SUCCESS) {
      snprintf(err, errLen, "cannot suspend");
      return -1;
    }
    if (!no_thread_inside(task, r, n)) {
      task_resume(task);
      usleep(2000);
      continue;
    }
    kern_return_t kr = KERN_SUCCESS;
    uint8_t before[8][256];
    bool haveBefore = n <= 8;
    for (int k = 0; k < n && haveBefore; k++)
      if (r[k].len > sizeof(before[0]) ||
          !rd(task, r[k].addr, before[k], r[k].len))
        haveBefore = false;
    int done = 0;
    for (int k = 0; k < n && kr == KERN_SUCCESS; k++) {
      kr = poke(task, r[k].addr, r[k].bytes, r[k].len, r[k].data);
      if (kr == KERN_SUCCESS) done++;
    }
    if (kr != KERN_SUCCESS && haveBefore)
      for (int k = done - 1; k >= 0; k--)
        poke(task, r[k].addr, before[k], r[k].len, r[k].data);
    task_resume(task);
    if (kr != KERN_SUCCESS) {
      snprintf(err, errLen, "write failed (%s)", mach_error_string(kr));
      return -1;
    }
    for (int k = 0; k < n; k++) {
      uint8_t back[256];
      if (!rd(task, r[k].addr, back, r[k].len) ||
          memcmp(back, r[k].bytes, r[k].len) != 0) {
        snprintf(err, errLen, "write did not stick");
        return -1;
      }
    }
    return 0;
  }
  snprintf(err, errLen, "a thread kept running inside the patch site");
  return -1;
}

// One line of the form "preset speed: patched" into msg. Returns 0 on success
// or nothing to do, 1 if the target's memory cannot be read yet (a service
// found right after launch), -1 on any other problem.
static int do_preset(task_t task, bool remove, char* msg, size_t len) {
  uint32_t op = 0;
  State st = preset_state(task, &op);
  const uint8_t* to = remove ? gPreset.build->find : gPreset.repl;
  if (st == kUnreadable) {
    snprintf(msg, len, "preset: not readable yet");
    return 1;
  }
  if (st == kOther) {
    snprintf(msg, len, "preset: %s, left alone", state_str(st));
    return -1;
  }
  if ((remove && st == kOriginal) ||
      (!remove && st == kPatched && op == gPreset.op)) {
    snprintf(msg, len, "preset: already %s",
             remove ? "original" : preset_name(op));
    return 0;
  }
  Region r = {gPreset.site, kPresetLen, to, false};
  char err[160];
  if (write_regions(task, &r, 1, err, sizeof(err)) != 0) {
    snprintf(msg, len, "preset: %s", err);
    return -1;
  }
  snprintf(msg, len, remove ? "preset: restored" : "preset %s: patched",
           preset_name(gPreset.op));
  return 0;
}

static int do_hevc10(task_t task, bool remove, char* msg, size_t len) {
  State st = hevc10_state(task);
  if (st == kUnreadable) {
    snprintf(msg, len, "hevc10: not readable yet");
    return 1;
  }
  if (st == kOther) {
    snprintf(msg, len, "hevc10: %s, left alone", state_str(st));
    return -1;
  }
  if ((remove && st == kOriginal) || (!remove && st == kPatched)) {
    snprintf(msg, len, "hevc10: already %s", remove ? "original" : "patched");
    return 0;
  }
  const Hevc10Build* b = gHevc10.build;
  Region r[2] = {
      {gHevc10.fmtSite, kHevc10FmtLen, remove ? b->fmtFind : b->fmtRepl, false},
      {gHevc10.dbkSite, kHevc10DbkLen, remove ? b->dbkFind : b->dbkRepl, false},
  };
  char err[160];
  if (write_regions(task, r, 2, err, sizeof(err)) != 0) {
    snprintf(msg, len, "hevc10: %s", err);
    return -1;
  }
  snprintf(msg, len, "hevc10: %s", remove ? "restored" : "patched");
  return 0;
}

// Same results as do_preset, for a decoder service.
static int do_widedec(task_t task, bool remove, char* msg, size_t len) {
  State st = widedec_state(task);
  if (st == kUnreadable) {
    snprintf(msg, len, "widedec: not readable yet");
    return 1;
  }
  if (st == kOther) {
    snprintf(msg, len, "widedec: %s, left alone", state_str(st));
    return -1;
  }
  if ((remove && st == kOriginal) || (!remove && st == kPatched)) {
    snprintf(msg, len, "widedec: already %s", remove ? "original" : "patched");
    return 0;
  }
  const WidedecBuild* b = gWidedec.build;
  // The width check opens last and closes first: no session wider than 4096
  // starts without the right buffer size.
  Region cap = {gWidedec.capSite + kWidedecCapOff, kWidedecCapLen,
                remove ? b->capFind + kWidedecCapOff : kWidedecCapRepl, false},
         dpb = {gWidedec.dpbSite + kWidedecDpbOff, kWidedecDpbLen,
                remove ? b->dpbFind + kWidedecDpbOff : kWidedecDpbRepl, false};
  Region r[2] = {remove ? cap : dpb, remove ? dpb : cap};
  char err[160];
  if (write_regions(task, r, 2, err, sizeof(err)) != 0) {
    snprintf(msg, len, "widedec: %s", err);
    return -1;
  }
  snprintf(msg, len, "widedec: %s", remove ? "restored" : "patched");
  return 0;
}

// Returns 0 done (or nothing to do), 1 plug-in not loaded or not readable yet,
// -1 error.
static int do_wide(task_t task, bool remove, char* msg, size_t len) {
  uint64_t base = wide_base(task, NULL);
  State st = wide_state(task, base);
  if (st == kNotLoaded) {
    snprintf(msg, len, "wide: waiting for the HEVC plug-in");
    return 1;
  }
  if (st == kUnreadable) {
    snprintf(msg, len, "wide: HEVC plug-in not readable yet");
    return 1;
  }
  if (st == kOther) {
    snprintf(msg, len, "wide: %s, left alone", state_str(st));
    return -1;
  }
  if ((remove && st == kOriginal) || (!remove && st == kPatched)) {
    snprintf(msg, len, "wide: already %s", remove ? "original" : "patched");
    return 0;
  }
  static const uint8_t zero[kWideCaveLen];
  Region r[2];
  if (!remove) {  // cave first, then the jump into it
    r[0] = (Region){base + gWide.caveVm, kWideCaveLen, gWide.cave, false};
    r[1] = (Region){base + gWide.callVm, kWideCallLen, gWide.call, false};
  } else {  // the jump first, then the cave
    r[0] =
        (Region){base + gWide.callVm, kWideCallLen, gWide.build->find, false};
    r[1] = (Region){base + gWide.caveVm, kWideCaveLen, zero, false};
  }
  char err[160];
  if (write_regions(task, r, 2, err, sizeof(err)) != 0) {
    snprintf(msg, len, "wide: %s", err);
    return -1;
  }
  snprintf(msg, len, "wide: %s (plug-in at 0x%llx)",
           remove ? "restored" : "patched", base);
  return 0;
}

// async: kOriginal when every site holds its original bytes, kPatched when
// every site jumps into one cave page (found from the EncodeFrame entry jump)
// holding exactly the code async_make makes for that page.
static State async_state(task_t task, uint64_t base, uint64_t* caveOut) {
  *caveOut = 0;
  if (!base) return kNotLoaded;
  uint8_t hdr[4096];
  const uint8_t* uuid = NULL;
  if (!rd(task, base, hdr, sizeof(hdr))) return kUnreadable;
  if (!macho_text((const void*)hdr, sizeof(hdr), &uuid) || !uuid ||
      memcmp(uuid, gAsync.uuid, 16) != 0)
    return kOther;
  const AsyncBuild* b = gAsync.build;
  uint8_t cur[kAsyncSites][kAsyncMaxSite];
  bool orig = true;
  for (int k = 0; k < kAsyncSites; k++) {
    if (!rd(task, base + b->site[k].off, cur[k], b->site[k].len))
      return kUnreadable;
    orig = orig && !memcmp(cur[k], b->site[k].orig, b->site[k].len);
  }
  if (orig) return kOriginal;
  if (cur[kAsyncEncEntry][0] != 0xe9) return kOther;
  int32_t d;
  memcpy(&d, cur[kAsyncEncEntry] + 1, 4);
  uint64_t cave = (base + b->site[kAsyncEncEntry].off + 5 + (int64_t)d) &
                  ~(uint64_t)(vm_page_size - 1);
  uint8_t want[kAsyncCaveLen], wantSite[kAsyncSites][kAsyncMaxSite],
      have[kAsyncCaveLen];
  if (!async_make(b, base, cave, want, wantSite)) return kOther;
  for (int k = 0; k < kAsyncSites; k++)
    if (memcmp(cur[k], wantSite[k], b->site[k].len)) return kOther;
  if (!rd(task, cave, have, sizeof(have))) return kUnreadable;
  if (memcmp(have, want, sizeof(have))) return kOther;
  *caveOut = cave;
  return kPatched;
}

// A page within 1 GB of the plug-in (the cave is reached with rel32 jumps).
static uint64_t async_alloc(task_t task, uint64_t base) {
  for (uint64_t d = 0x100000; d < 0x40000000; d += 0x100000)
    for (int up = 0; up < 2; up++) {
      mach_vm_address_t a = up ? base + d : base - d;
      if (mach_vm_allocate(task, &a, vm_page_size, VM_FLAGS_FIXED) ==
          KERN_SUCCESS)
        return a;
    }
  return 0;
}

// No thread executes in [lo, hi) or returns into it: rip, the word at rsp (a
// callee that has not pushed its frame yet) and the return address of every
// frame on the rbp chain.
static bool no_frame_inside(task_t task, uint64_t lo, uint64_t hi) {
  thread_act_array_t threads;
  mach_msg_type_number_t count = 0;
  if (task_threads(task, &threads, &count) != KERN_SUCCESS) return false;
  bool clear = true;
  for (mach_msg_type_number_t i = 0; i < count; i++) {
    x86_thread_state64_t st;
    mach_msg_type_number_t sn = x86_THREAD_STATE64_COUNT;
    if (clear && thread_get_state(threads[i], x86_THREAD_STATE64,
                                  (thread_state_t)&st, &sn) != KERN_SUCCESS)
      clear = false;
    if (clear) {
      uint64_t w;
      if (st.__rip >= lo && st.__rip < hi) clear = false;
      if (clear && rd(task, st.__rsp, &w, 8) && w >= lo && w < hi)
        clear = false;
      uint64_t fp = st.__rbp;
      for (int f = 0; clear && fp && f < 256; f++) {
        uint64_t fr[2];  // saved rbp, return address
        if (!rd(task, fp, fr, sizeof(fr))) break;
        if (fr[1] >= lo && fr[1] < hi) clear = false;
        if (fr[0] <= fp) break;
        fp = fr[0];
      }
    }
    mach_port_deallocate(mach_task_self(), threads[i]);
  }
  vm_deallocate(mach_task_self(), (vm_address_t)threads,
                count * sizeof(thread_act_t));
  return clear;
}

// Returns 0 when patched (or already), 1 to retry later (plug-in not loaded,
// not readable, or a thread inside the encoder), -1 on anything else.
static int do_async(task_t task, bool remove, char* msg, size_t len) {
  uint64_t base = wide_base(task, NULL), cave = 0;
  State st = async_state(task, base, &cave);
  if (st == kNotLoaded) {
    snprintf(msg, len, "async: waiting for the HEVC plug-in");
    return 1;
  }
  if (st == kUnreadable) {
    snprintf(msg, len, "async: HEVC plug-in not readable yet");
    return 1;
  }
  if (st == kOther) {
    snprintf(msg, len, "async: %s, left alone", state_str(st));
    return -1;
  }
  if (remove) {
    snprintf(msg, len,
             st == kPatched ? "async: stays until the service exits"
                            : "async: already original");
    return 0;
  }
  if (st == kPatched) {
    snprintf(msg, len, "async: already patched");
    return 0;
  }
  const AsyncBuild* b = gAsync.build;
  cave = async_alloc(task, base);
  uint8_t code[kAsyncCaveLen], site[kAsyncSites][kAsyncMaxSite];
  if (!cave || !async_make(b, base, cave, code, site)) {
    if (cave) mach_vm_deallocate(task, cave, vm_page_size);
    snprintf(msg, len, "async: no memory near the plug-in");
    return -1;
  }
  uint8_t back[kAsyncCaveLen];
  if (mach_vm_write(task, cave, (vm_offset_t)code, kAsyncCaveLen) !=
          KERN_SUCCESS ||
      mach_vm_protect(task, cave, vm_page_size, FALSE,
                      VM_PROT_READ | VM_PROT_EXECUTE) != KERN_SUCCESS ||
      !rd(task, cave, back, sizeof(back)) || memcmp(back, code, sizeof(back))) {
    mach_vm_deallocate(task, cave, vm_page_size);
    snprintf(msg, len, "async: cannot write the cave");
    return -1;
  }
  // The sites, with the task suspended and no thread inside the encoder. The
  // cave first and the jumps last: until then nothing reaches the cave.
  Region r[kAsyncSites];
  for (int k = 0; k < kAsyncSites; k++)
    r[k] = (Region){base + b->site[k].off, b->site[k].len, site[k], false};
  const uint64_t lo = base + b->site[kAsyncEncEntry].off,
                 hi = base + b->site[kAsyncDtorEntry].off + 0xfc;
  for (int attempt = 0; attempt < 20; attempt++) {
    if (task_suspend(task) != KERN_SUCCESS) break;
    if (!no_frame_inside(task, lo, hi) || !no_thread_inside(task, r, kAsyncSites)) {
      task_resume(task);
      usleep(1000);
      continue;
    }
    kern_return_t kr = KERN_SUCCESS;
    int done = 0;
    for (int k = 0; k < kAsyncSites && kr == KERN_SUCCESS; k++) {
      kr = poke(task, r[k].addr, r[k].bytes, r[k].len, false);
      if (kr == KERN_SUCCESS) done++;
    }
    if (kr != KERN_SUCCESS)  // put back what was written
      for (int k = done - 1; k >= 0; k--)
        poke(task, r[k].addr, b->site[k].orig, b->site[k].len, false);
    task_resume(task);
    if (kr != KERN_SUCCESS) {
      snprintf(msg, len, "async: write failed (%s)", mach_error_string(kr));
      return -1;
    }
    if (async_state(task, base, &cave) != kPatched) {
      snprintf(msg, len, "async: write did not stick");
      return -1;
    }
    snprintf(msg, len, "async: patched (cave 0x%llx)", cave);
    return 0;
  }
  mach_vm_deallocate(task, cave, vm_page_size);  // no site jumps into it
  snprintf(msg, len, "async: encoder busy, will retry");
  return 1;
}

// State of the cc sites in a target: kOriginal / kPatched when all are,
// kPartial when some are patched and the others original (a process patched
// by an older version, which had fewer sites), kOther when any site holds
// other bytes, kUnreadable.
static State cc_state(task_t task, int st[kCcSites]) {
  bool unreadable = false;
  int orig = 0, patched = 0, written = 0;
  for (int k = 0; k < kCcSites; k++) {
    const CcSite* s = &gCc.build->site[k];
    uint8_t cur[kCcMaxFind], tgt[kCcTgtLen];
    if (!rd(task, gCc.site[k], cur, s->len) ||
        (s->tgtLen && !rd(task, gCc.site[k] + s->tgtDist, tgt, s->tgtLen))) {
      unreadable = true;
      st[k] = -2;
      continue;
    }
    st[k] = cc_site_state(s, cur, tgt);
    if (st[k] < 0) return kOther;
    if (s->n) {
      written++;
      orig += st[k] == 0;
      patched += st[k] == 1;
    }
  }
  if (unreadable) return kUnreadable;
  if (orig == written) return kOriginal;
  if (patched == written) return kPatched;
  return kPartial;
}

// Like do_preset, for a video-call process.
static int do_cc(task_t task, bool remove, char* msg, size_t len) {
  int st[kCcSites];
  State s = cc_state(task, st);
  if (s == kUnreadable) {
    snprintf(msg, len, "cc: not readable yet");
    return 1;
  }
  if (s == kOther) {
    char sites[64] = "";
    for (int k = 0; k < kCcSites; k++) {
      char one[16];
      snprintf(one, sizeof(one), "%s%c %d", k ? ", " : "", kCcSiteName[k],
               st[k]);
      strlcat(sites, one, sizeof(sites));
    }
    snprintf(msg, len, "cc: %s (sites %s), left alone", state_str(s), sites);
    return -1;
  }
  if ((remove && s == kOriginal) || (!remove && s == kPatched)) {
    snprintf(msg, len, "cc: already %s", remove ? "original" : "patched");
    return 0;
  }
  Region r[kCcSites];
  int nr = 0;
  for (int k = 0; k < kCcSites; k++) {  // only the sites not already there
    const CcSite* c = &gCc.build->site[k];
    if (c->n && st[k] != (remove ? 0 : 1))
      r[nr++] = (Region){gCc.site[k] + c->off, c->n,
                         remove ? c->find + c->off : gCc.repl[k], false};
  }
  char err[160];
  if (write_regions(task, r, nr, err, sizeof(err)) != 0) {
    snprintf(msg, len, "cc: %s", err);
    return -1;
  }
  snprintf(msg, len,
           remove ? "cc: restored"
           : s == kPartial
               ? "cc: completed (the sites an older version left out)"
               : "cc: patched (video-call decoders without "
                 "DecoderUsage, FaceTime encoder local)");
  return 0;
}

// ---- controls ----
static const uint8_t kControlsSetterBytes[6] = {0x55, 0x48, 0x89, 0xe5,
                                                0x41, 0x57};
static const uint8_t kControlsSetupBytes[8] = {0x55, 0x48, 0x89, 0xe5,
                                               0x48, 0x83, 0xec, 0x40};

// kOriginal when both sites hold their original bytes, kPatched when both jump
// into one 2-page cave (code at +0, data at +0x1000) whose code page matches
// controls_make for that build.
static State controls_state(task_t task, uint64_t base, uint64_t* caveOut) {
  if (caveOut) *caveOut = 0;
  if (!base) return kNotLoaded;
  uint8_t hdr[4096];
  const uint8_t* uuid = NULL;
  if (!rd(task, base, hdr, sizeof(hdr))) return kUnreadable;
  if (!macho_text((const void*)hdr, sizeof(hdr), &uuid) || !uuid ||
      memcmp(uuid, gControls.uuid, 16) != 0)
    return kOther;
  const ControlsBuild* b = gControls.build;
  uint8_t set[6], setup[8];
  if (!rd(task, base + b->setterOff, set, sizeof(set)) ||
      !rd(task, base + b->setupOff, setup, sizeof(setup)))
    return kUnreadable;
  if (!memcmp(set, kControlsSetterBytes, sizeof(set)) &&
      !memcmp(setup, kControlsSetupBytes, sizeof(setup)))
    return kOriginal;
  if (set[0] != 0xE9 || setup[0] != 0xE9 || set[5] != 0x90 ||
      setup[5] != 0x90 || setup[6] != 0x90 || setup[7] != 0x90)
    return kOther;
  int32_t d1, d2;
  memcpy(&d1, set + 1, 4);
  memcpy(&d2, setup + 1, 4);
  uint64_t cave = base + b->setterOff + 5 + (int64_t)d1;
  uint64_t wt = base + b->setupOff + 5 + (int64_t)d2;
  if (cave & (uint64_t)(vm_page_size - 1)) return kOther;
  if (wt != cave + kControlsWrapperOff) return kOther;
  uint8_t code[kControlsCodeLen], data[kControlsDataLen],
      have[kControlsCodeLen];
  if (!controls_make(b, base, cave, code, data)) return kOther;
  if (!rd(task, cave, have, sizeof(have))) return kUnreadable;
  if (memcmp(have, code, sizeof(code)) != 0) return kOther;
  if (caveOut) *caveOut = cave;
  return kPatched;
}

// Two pages within 1 GB of the plug-in (the jumps and the cave's RIP-relative
// references use rel32). The allocation is page aligned and 2 pages long.
static uint64_t controls_alloc(task_t task, uint64_t base) {
  for (uint64_t d = 0x100000; d < 0x40000000; d += 0x200000)
    for (int up = 0; up < 2; up++) {
      mach_vm_address_t a = up ? base + d : base - d;
      if (mach_vm_allocate(task, &a, 2 * vm_page_size, VM_FLAGS_FIXED) ==
          KERN_SUCCESS)
        return a;
    }
  return 0;
}

// Returns 0 when patched/restored (or already), 1 to retry later (plug-in not
// loaded or not readable yet), -1 on anything else.
static int do_controls(task_t task, bool remove, char* msg, size_t len) {
  uint64_t base = wide_base(task, NULL), cave = 0;
  State st = controls_state(task, base, &cave);
  if (st == kNotLoaded) {
    snprintf(msg, len, "controls: waiting for the HEVC plug-in");
    return 1;
  }
  if (st == kUnreadable) {
    snprintf(msg, len, "controls: HEVC plug-in not readable yet");
    return 1;
  }
  if (st == kOther) {
    snprintf(msg, len, "controls: %s, left alone", state_str(st));
    return -1;
  }
  const ControlsBuild* b = gControls.build;
  if (remove) {
    if (st == kOriginal) {
      snprintf(msg, len, "controls: already original");
      return 0;
    }
    Region r[2] = {
        {base + b->setterOff, sizeof(kControlsSetterBytes),
         kControlsSetterBytes, false},
        {base + b->setupOff, sizeof(kControlsSetupBytes),
         kControlsSetupBytes, false},
    };
    char err[160];
    if (write_regions(task, r, 2, err, sizeof(err)) != 0) {
      snprintf(msg, len, "controls: %s", err);
      return -1;
    }
    if (controls_state(task, base, NULL) != kOriginal) {
      snprintf(msg, len, "controls: restore did not stick");
      return -1;
    }
    snprintf(msg, len, "controls: restored (cave 0x%llx stays mapped)", cave);
    return 0;
  }
  if (st == kPatched) {
    snprintf(msg, len, "controls: already patched (cave 0x%llx)", cave);
    return 0;
  }
  cave = controls_alloc(task, base);
  if (!cave) {
    snprintf(msg, len, "controls: no memory near the plug-in");
    return -1;
  }
  uint8_t code[kControlsCodeLen], data[kControlsDataLen],
      back[kControlsCodeLen];
  if (!controls_make(b, base, cave, code, data)) {
    mach_vm_deallocate(task, cave, 2 * vm_page_size);
    snprintf(msg, len, "controls: the cave is out of reach");
    return -1;
  }
  if (mach_vm_write(task, cave, (vm_offset_t)code, kControlsCodeLen) !=
          KERN_SUCCESS ||
      mach_vm_write(task, cave + kControlsDataOff, (vm_offset_t)data,
                    kControlsDataLen) != KERN_SUCCESS ||
      mach_vm_protect(task, cave, vm_page_size, FALSE,
                      VM_PROT_READ | VM_PROT_EXECUTE) != KERN_SUCCESS ||
      mach_vm_protect(task, cave + kControlsDataOff, vm_page_size, FALSE,
                      VM_PROT_READ | VM_PROT_WRITE) != KERN_SUCCESS ||
      !rd(task, cave, back, sizeof(back)) || memcmp(back, code, sizeof(back))) {
    mach_vm_deallocate(task, cave, 2 * vm_page_size);
    snprintf(msg, len, "controls: cannot write the cave");
    return -1;
  }
  uint8_t set[6] = {0xE9, 0, 0, 0, 0, 0x90};
  uint8_t setup[8] = {0xE9, 0, 0, 0, 0, 0x90, 0x90, 0x90};
  int32_t rel = (int32_t)(cave - (base + b->setterOff + 5));
  int32_t rel2 = (int32_t)((cave + kControlsWrapperOff) -
                           (base + b->setupOff + 5));
  memcpy(set + 1, &rel, 4);
  memcpy(setup + 1, &rel2, 4);
  Region r[2] = {
      {base + b->setterOff, sizeof(set), set, false},
      {base + b->setupOff, sizeof(setup), setup, false},
  };
  char err[160];
  if (write_regions(task, r, 2, err, sizeof(err)) != 0) {
    if (controls_state(task, base, NULL) == kOriginal)
      mach_vm_deallocate(task, cave, 2 * vm_page_size);
    snprintf(msg, len, "controls: %s", err);
    return -1;
  }
  if (controls_state(task, base, NULL) != kPatched) {
    snprintf(msg, len, "controls: write did not stick");
    return -1;
  }
  snprintf(msg, len,
           "controls: patched (HEVC intra refresh; cave 0x%llx)", cave);
  return 0;
}

// ---- llrc ----

// The client half in a process of an app on the list: kOriginal / kPatched
// when both sites are, kPartial when one is, kOther, kUnreadable.
static State llrc_client_state_in(task_t task, int st[kLlrcClientSites]) {
  int orig = 0, patched = 0;
  for (int k = 0; k < kLlrcClientSites; k++) {
    const LlrcClientSite* s = &gLlrc.build->client[k];
    uint8_t cur[kLlrcFindLen], tgt[kLlrcTgtLen];
    if (!rd(task, gLlrc.sites.client[k], cur, sizeof(cur)) ||
        !rd(task, gLlrc.sites.client[k] + s->tgtDist, tgt, sizeof(tgt)))
      return kUnreadable;
    st[k] = llrc_client_state(s, cur, tgt);
    if (st[k] < 0) return kOther;
    orig += st[k] == 0;
    patched += st[k] == 1;
  }
  return orig == kLlrcClientSites      ? kOriginal
         : patched == kLlrcClientSites ? kPatched
                                       : kPartial;
}

// Like do_cc, for a process of an app on the list.
static int do_llrc_client(task_t task, bool remove, char* msg, size_t len) {
  int st[kLlrcClientSites];
  State s = llrc_client_state_in(task, st);
  if (s == kUnreadable) {
    snprintf(msg, len, "llrc client: not readable yet");
    return 1;
  }
  if (s == kOther) {
    snprintf(msg, len, "llrc client: %s, left alone", state_str(s));
    return -1;
  }
  if ((remove && s == kOriginal) || (!remove && s == kPatched)) {
    snprintf(msg, len, "llrc client: already %s",
             remove ? "original" : "patched");
    return 0;
  }
  Region r[kLlrcClientSites];
  int nr = 0;
  for (int k = 0; k < kLlrcClientSites; k++) {
    const LlrcClientSite* c = &gLlrc.build->client[k];
    if (st[k] != (remove ? 0 : 1))
      r[nr++] = (Region){gLlrc.sites.client[k] + c->off, 2,
                         remove ? c->find + c->off : c->repl, false};
  }
  char err[160];
  if (write_regions(task, r, nr, err, sizeof(err)) != 0) {
    snprintf(msg, len, "llrc client: %s", err);
    return -1;
  }
  snprintf(msg, len,
           remove ? "llrc client: restored"
                  : "llrc client: patched (low-latency H.264 gets the "
                    "hardware encoder)");
  return 0;
}

// The service half: each of its four pieces is either Apple's bytes or ours.
// kOriginal / kPatched when all are; kPartial when some are ours and no
// jump leads into a cave that is not written (an earlier run that was cut
// short; the rest is then completed); kOther otherwise.
enum { kLlrcCaveA, kLlrcCaveB, kLlrcSlot, kLlrcJump, kLlrcPieces };
static State llrc_service_state(task_t task, bool ours[kLlrcPieces]) {
  const LlrcBuild* b = gLlrc.build;
  const LlrcSites* s = &gLlrc.sites;
  uint8_t a[kLlrcCaveALen], bb[kLlrcCaveBLen], fill[kLlrcFillLen];
  uint64_t slot = 0;
  if (!rd(task, s->caveA, a, sizeof(a)) ||
      !rd(task, s->caveB, bb, sizeof(bb)) ||
      !rd(task, s->fill, fill, sizeof(fill)) || !rd(task, s->slot, &slot, 8))
    return kUnreadable;
  static const uint8_t zero[kLlrcCaveALen];
  bool mine[kLlrcPieces], theirs[kLlrcPieces];
  theirs[kLlrcCaveA] = !memcmp(a, zero, sizeof(a));
  mine[kLlrcCaveA] = !memcmp(a, gLlrc.caveA, sizeof(a));
  theirs[kLlrcCaveB] = !memcmp(bb, zero, sizeof(bb));
  mine[kLlrcCaveB] = !memcmp(bb, gLlrc.caveB, sizeof(bb));
  theirs[kLlrcSlot] = slot == s->setup;
  mine[kLlrcSlot] = slot == s->caveB;
  bool tail = !memcmp(fill + kLlrcJumpLen, b->fill + kLlrcJumpLen,
                      kLlrcFillLen - kLlrcJumpLen);
  theirs[kLlrcJump] = tail && !memcmp(fill, b->fill, kLlrcJumpLen);
  mine[kLlrcJump] = tail && !memcmp(fill, gLlrc.jump, kLlrcJumpLen);
  int nMine = 0;
  for (int k = 0; k < kLlrcPieces; k++) {
    if (!mine[k] && !theirs[k]) return kOther;
    ours[k] = mine[k];
    nMine += mine[k];
  }
  if (!nMine) return kOriginal;
  if (nMine == kLlrcPieces) return kPatched;
  // a jump or slot into a cave that is not ours is never left behind
  if ((mine[kLlrcJump] && !mine[kLlrcCaveA]) ||
      (mine[kLlrcSlot] && !mine[kLlrcCaveB]))
    return kOther;
  return kPartial;
}

// Writes the service half into an encoder service. Returns 0 done (or already
// there), 1 not readable yet, -1 anything else. Not undone by unpatch: the
// firmware keeps the rate control it was given until the session ends.
static int do_llrc_service(task_t task, bool remove, char* msg, size_t len) {
  bool ours[kLlrcPieces];
  State s = llrc_service_state(task, ours);
  if (s == kUnreadable) {
    snprintf(msg, len, "llrc: not readable yet");
    return 1;
  }
  if (s == kOther) {
    snprintf(msg, len, "llrc: %s, left alone", state_str(s));
    return -1;
  }
  if (remove) {
    snprintf(msg, len,
             s == kOriginal ? "llrc: already original"
                            : "llrc: stays until the service exits");
    return 0;
  }
  if (s == kPatched) {
    snprintf(msg, len, "llrc: already patched");
    return 0;
  }
  // caves first, then the slot, then the jump: until the jump is written
  // nothing asks for CBR, so cave B (reached through the slot) passes every
  // call straight to the original
  const LlrcSites* p = &gLlrc.sites;
  const Region all[kLlrcPieces] = {
      {p->caveA, kLlrcCaveALen, gLlrc.caveA, false},
      {p->caveB, kLlrcCaveBLen, gLlrc.caveB, false},
      {p->slot, 8, (const uint8_t*)&p->caveB, true},
      {p->fill, kLlrcJumpLen, gLlrc.jump, false}};
  Region r[kLlrcPieces];
  int nr = 0;
  for (int k = 0; k < kLlrcPieces; k++)
    if (!ours[k]) r[nr++] = all[k];
  char err[160];
  if (write_regions(task, r, nr, err, sizeof(err)) != 0) {
    snprintf(msg, len, "llrc: %s", err);
    return -1;
  }
  if (llrc_service_state(task, ours) != kPatched) {
    snprintf(msg, len, "llrc: write did not stick");
    return -1;
  }
  snprintf(msg, len, "llrc: %s (firmware rate control; caves 0x%llx, 0x%llx)",
           s == kPartial ? "completed" : "patched",
           (unsigned long long)p->caveA, (unsigned long long)p->caveB);
  return 0;
}

// A process's short name (its executable's file name), for the log.
static const char* proc_short(pid_t pid, char* buf, size_t len) {
  char path[PROC_PIDPATHINFO_MAXSIZE];
  if (proc_pidpath(pid, path, sizeof(path)) <= 0) {
    snprintf(buf, len, "?");
    return buf;
  }
  const char* b = strrchr(path, '/');
  snprintf(buf, len, "%s", b ? b + 1 : path);
  return buf;
}

// ContinuityCaptureAgent, avconferenced or AirPlayXPCHelper; *name = its file
// name.
static bool agent_path(pid_t pid, const char** name) {
  char path[PROC_PIDPATHINFO_MAXSIZE];
  if (proc_pidpath(pid, path, sizeof(path)) <= 0) return false;
  for (int i = 0; kCcTargets[i]; i++)
    if (!strcmp(path, kCcTargets[i])) {
      if (name) *name = strrchr(kCcTargets[i], '/') + 1;
      return true;
    }
  return false;
}
static bool is_agent(pid_t pid) { return agent_path(pid, NULL); }
static const char* agent_name(pid_t pid) {
  const char* n = "video-call process";
  agent_path(pid, &n);
  return n;
}

static bool is_service(pid_t pid) {
  char path[PROC_PIDPATHINFO_MAXSIZE];
  return proc_pidpath(pid, path, sizeof(path)) > 0 &&
         !strcmp(path, kServicePath);
}

static bool is_decoder(pid_t pid) {
  char path[PROC_PIDPATHINFO_MAXSIZE];
  return proc_pidpath(pid, path, sizeof(path)) > 0 &&
         !strcmp(path, kDecoderPath);
}

// Still running. EPERM is a process that runs but that this user may not
// signal: watch is root under launchd, but not when it is run by hand.
static bool alive(pid_t pid) { return kill(pid, 0) == 0 || errno == EPERM; }

static uint64_t start_time(pid_t pid) {
  struct proc_bsdinfo bi;
  if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bi, sizeof(bi)) != sizeof(bi))
    return 0;
  return bi.pbi_start_tvsec * 1000000ull + bi.pbi_start_tvusec;
}

static void os_line(char* buf, size_t len) {
  char ver[64] = "?", build[64] = "?";
  size_t n = sizeof(ver);
  sysctlbyname("kern.osproductversion", ver, &n, NULL, 0);
  n = sizeof(build);
  sysctlbyname("kern.osversion", build, &n, NULL, 0);
  snprintf(buf, len, "macOS %s (%s)", ver, build);
}

// A whole decimal number, nothing else in the string.
static bool parse_long(const char* s, long* out) {
  char* end;
  errno = 0;
  long v = strtol(s, &end, 10);
  if (errno != 0 || end == s || *end != 0) return false;
  *out = v;
  return true;
}

// The processes `is` accepts; NULL with *count 0 when listing fails.
static pid_t* list_pids(int* count, bool (*is)(pid_t)) {
  *count = 0;
  int n = proc_listallpids(NULL, 0);
  if (n < 0) return NULL;
  pid_t* pids = calloc((size_t)n + 256, sizeof(pid_t));
  if (!pids) return NULL;
  n = proc_listallpids(pids, (n + 256) * (int)sizeof(pid_t));
  int k = 0;
  for (int i = 0; i < n; i++)
    if (is(pids[i])) pids[k++] = pids[i];
  *count = k;
  return pids;
}
static pid_t* list_services(int* count) { return list_pids(count, is_service); }
static pid_t* list_agents(int* count) { return list_pids(count, is_agent); }
static pid_t* list_decoders(int* count) { return list_pids(count, is_decoder); }
static pid_t* list_llrc_clients(int* count) {
  return list_pids(count, is_llrc_client);
}

// llrc: off unless asked for; apps is a list already checked by
// llrc_parse_apps.
static void setup_llrc(bool on, const char* apps) {
  gLlrc.enabled = on;
  gLlrc.list[0] = 0;
  char why[160];
  if (on && llrc_parse_apps(apps, &gLlrc.apps, why, sizeof(why)) != 0) {
    gLlrc.enabled = false;  // main checked it; never reached
    return;
  }
  for (int i = 0; on && i < gLlrc.apps.n; i++) {
    strlcat(gLlrc.list, i ? ", " : "", sizeof(gLlrc.list));
    strlcat(gLlrc.list, gLlrc.apps.app[i].name, sizeof(gLlrc.list));
  }
  if (on) locate_llrc();
}

static void setup(bool preset, uint32_t op, bool wide, bool async, bool cc,
                  bool hevc10, bool controls) {
  gPreset.enabled = preset;
  gPreset.op = op;
  gWide.enabled = wide;
  gAsync.enabled = async;
  gCc.enabled = cc;
  gHevc10.enabled = hevc10;
  gControls.enabled = controls;
  locate_preset();
  locate_wide();
  locate_async();
  locate_cc();
  locate_hevc10();
  locate_controls();
}

// widedec: off unless asked for, but located anyway: unpatch works without it.
static void setup_widedec(bool on) {
  gWidedec.enabled = on;
  locate_widedec();
}

static const char* kHevc10GateSysctl = "hw.vcnhevc10";
static bool gGateOidLoggedMissing;
static bool gGateOidLoggedPerm;

static void set_hevc10_gate(int val) {
  if (sysctlbyname(kHevc10GateSysctl, NULL, NULL, &val, sizeof(val)) == 0) {
    logf_("hevc10 gate (%s): set to %d", kHevc10GateSysctl, val);
    return;
  }
  if (errno == ENOENT) {
    if (!gGateOidLoggedMissing) {
      gGateOidLoggedMissing = true;
      logf_(
          "hevc10 gate (%s): not present (VCNEncodeFloor.kext not loaded, "
          "older than 1.2.6, or -vcnhevc10 not set); continuing without "
          "kernel gate",
          kHevc10GateSysctl);
    }
  } else if (errno == EPERM || errno == EACCES) {
    if (!gGateOidLoggedPerm) {
      gGateOidLoggedPerm = true;
      logf_("hevc10 gate (%s): write(%d) refused (%s)", kHevc10GateSysctl, val,
            strerror(errno));
    }
  } else {
    logf_("hevc10 gate (%s): write(%d) failed (%s)", kHevc10GateSysctl, val,
          strerror(errno));
  }
}

// ---- commands ----

static int cmd_status(void) {
  char os[128];
  os_line(os, sizeof(os));
  printf("vcnencodefix %s on %s\n", VERSION, os);
  if (gPreset.available)
    printf("  preset  %s    VCN speed preset (driver site 0x%llx)\n",
           gPreset.enabled ? "available" : "off      ", gPreset.site);
  else
    printf("  preset  unavailable  %s\n", gPreset.reason);
  if (gWide.available)
    printf(
        "  wide    %s    HEVC wider than 4096 (plug-in offsets 0x%llx, "
        "0x%llx)\n",
        gWide.enabled ? "available" : "off      ", gWide.callVm, gWide.caveVm);
  else
    printf("  wide    unavailable  %s\n", gWide.reason);
  if (gAsync.available)
    printf(
        "  async   %s    HEVC: the next frame is taken while the GPU encodes "
        "the previous one (plug-in %s)\n",
        gAsync.enabled ? "available" : "off      ", gAsync.build->macos);
  else
    printf("  async   unavailable  %s\n", gAsync.reason);
  if (!gControls.enabled)
    printf(
        "  controls off        HEVC intra refresh: not asked for in this "
        "run (--encode-controls)\n");
  else if (gControls.available)
    printf(
        "  controls available  HEVC intra refresh (plug-in %s, setter "
        "0x%x, setup 0x%x)\n",
        gControls.build->macos, gControls.build->setterOff,
        gControls.build->setupOff);
  else
    printf("  controls unavailable  %s\n", gControls.reason);
  if (gCc.available)
    printf(
        "  cc      %-12s Continuity Camera and FaceTime HEVC on the GPU, "
        "FaceTime encoder without the T2 (VideoProcessing sites 0x%llx, "
        "0x%llx, 0x%llx)\n",
        gCc.enabled ? "available" : "off", gCc.site[1], gCc.site[2],
        gCc.site[3]);
  else
    printf("  cc      unavailable  %s\n", gCc.reason);
  if (gHevc10.available)
    printf(
        "  hevc10  %s    HEVC 10-bit input and Cr QP (driver sites "
        "0x%llx, 0x%llx)\n",
        gHevc10.enabled ? "available" : "off      ", gHevc10.fmtSite,
        gHevc10.dbkSite);
  else
    printf("  hevc10  unavailable  %s\n", gHevc10.reason);
  if (!gWidedec.enabled)
    printf(
        "  widedec off          HEVC decode wider than 4096: not asked for in "
        "this run (--widedec)\n");
  else if (gWidedec.available)
    printf(
        "  widedec available    HEVC decode wider than 4096, up to 8192x4320 "
        "(driver sites 0x%llx, 0x%llx)\n",
        gWidedec.capSite, gWidedec.dpbSite);
  else
    printf("  widedec unavailable  %s\n", gWidedec.reason);
  if (!gLlrc.enabled)
    printf(
        "  llrc    off          low-latency H.264 for chosen apps: not asked "
        "for in this run. ./doctor.sh shows the installed service's options; "
        "install with --llrc to turn it on\n");
  else if (gLlrc.available)
    printf(
        "  llrc    available    low-latency H.264 on the GPU with the VCN's "
        "rate control, for %s (%s)\n",
        gLlrc.list, gLlrc.build->macos);
  else
    printf("  llrc    unavailable  %s\n", gLlrc.reason);
  bool llrc = gLlrc.enabled && gLlrc.available;
  int gate = 0;
  size_t gateLen = sizeof(gate);
  if (sysctlbyname(kHevc10GateSysctl, &gate, &gateLen, NULL, 0) == 0 &&
      gateLen == sizeof(gate))
    printf("  gate    %-11s  %s=%d (%s)\n", gate ? "open" : "closed",
           kHevc10GateSysctl, gate,
           gate ? "Main10 advertised by kext"
                : "Main10 withheld by kext until service is active");
  else if (errno == ENOENT)
    printf(
        "  gate    unavailable  %s not present (VCNEncodeFloor.kext not "
        "loaded, older than 1.2.6, or -vcnhevc10 not set)\n",
        kHevc10GateSysctl);
  else
    printf("  gate    unavailable  %s: %s\n", kHevc10GateSysctl,
           strerror(errno));
  printf(
      "  clock-floor  off      optional user-space VCN floor: opt in with "
      "`vcnencodefix clock-floor`\n");
  if (sip_blocks_access())
    printf("  access  REFUSED      %s\n", kSipHint);
  else
    printf("  access  allowed      SIP Debugging Restrictions are off\n");
  int n;
  pid_t* pids = list_services(&n);
  for (int i = 0; i < n; i++) {
    // llrc: the app the service was started for
    char owner[96] = "", oname[64];
    const LlrcApp* app = NULL;
    if (llrc) {
      pid_t op = 0;
      bool known;
      app = llrc_service_app(pids[i], &op, &known);
      if (known)
        snprintf(owner, sizeof(owner), " (for %s pid %d)",
                 proc_short(op, oname, sizeof(oname)), op);
    }
    task_t task;
    if (task_for_pid(mach_task_self(), pids[i], &task) != KERN_SUCCESS) {
      if (sip_blocks_access())
        printf("  encoder service pid %d%s: access refused by SIP\n", pids[i],
               owner);
      else
        printf("  encoder service pid %d%s: run with sudo to see its state\n",
               pids[i], owner);
      continue;
    }
    printf("  encoder service pid %d%s:", pids[i], owner);
    const char* sep = "";
    if (gPreset.available) {
      uint32_t op = 0;
      State st = preset_state(task, &op);
      if (st == kPatched)
        printf("%s preset %s", sep, preset_name(op));
      else
        printf("%s preset %s", sep, state_str(st));
      sep = ";";
    }
    if (gWide.available) {
      printf("%s wide %s", sep,
             state_str(wide_state(task, wide_base(task, NULL))));
      sep = ";";
    }
    if (gAsync.available) {
      uint64_t cave;
      printf("%s async %s", sep,
             state_str(async_state(task, wide_base(task, NULL), &cave)));
      sep = ";";
    }
    if (gControls.enabled && gControls.available) {
      uint64_t cave;
      printf("%s controls %s", sep,
             state_str(controls_state(task, wide_base(task, NULL), &cave)));
      sep = ";";
    }
    if (gHevc10.available) {
      printf("%s hevc10 %s", sep, state_str(hevc10_state(task)));
      sep = ";";
    }
    if (llrc) {
      bool ours[kLlrcPieces];
      State st = llrc_service_state(task, ours);
      if (app)
        printf("%s llrc %s (%s)", sep, state_str(st), app->name);
      else if (st == kOriginal)
        printf("%s llrc not used (not an app on the list)", sep);
      else
        printf("%s llrc %s (not an app on the list)", sep, state_str(st));
    }
    printf("\n");
    mach_port_deallocate(mach_task_self(), task);
  }
  if (!n) printf("  no encoder service running\n");
  free(pids);
  if (gWidedec.enabled && gWidedec.available) {
    pids = list_decoders(&n);
    for (int i = 0; i < n; i++) {
      task_t task;
      if (task_for_pid(mach_task_self(), pids[i], &task) != KERN_SUCCESS) {
        printf("  decoder service pid %d: %s\n", pids[i],
               sip_blocks_access() ? "access refused by SIP"
                                   : "run with sudo to see its state");
        continue;
      }
      printf("  decoder service pid %d: widedec %s\n", pids[i],
             state_str(widedec_state(task)));
      mach_port_deallocate(mach_task_self(), task);
    }
    if (!n) printf("  no decoder service running\n");
    free(pids);
  }
  if (gCc.available) {
    pids = list_agents(&n);
    for (int i = 0; i < n; i++) {
      task_t task;
      if (task_for_pid(mach_task_self(), pids[i], &task) != KERN_SUCCESS) {
        printf("  %s pid %d: %s\n", agent_name(pids[i]), pids[i],
               sip_blocks_access() ? "access refused by SIP"
                                   : "run with sudo to see its state");
        continue;
      }
      int st[kCcSites];
      printf("  %s pid %d: cc %s\n", agent_name(pids[i]), pids[i],
             state_str(cc_state(task, st)));
      mach_port_deallocate(mach_task_self(), task);
    }
    if (!n)
      printf(
          "  no ContinuityCaptureAgent, avconferenced or AirPlayXPCHelper "
          "running (they start with the camera, a call or AirPlay)\n");
    free(pids);
  }
  if (llrc) {
    pids = list_llrc_clients(&n);
    for (int i = 0; i < n; i++) {
      const LlrcApp* app = llrc_app_of(pids[i]);
      char name[64];
      proc_short(pids[i], name, sizeof(name));
      task_t task;
      if (!app) continue;  // exited or exec'd since the list was made
      if (task_for_pid(mach_task_self(), pids[i], &task) != KERN_SUCCESS) {
        printf("  %s pid %d (%s): %s\n", app->name, pids[i], name,
               sip_blocks_access() ? "access refused by SIP"
                                   : "run with sudo to see its state");
        continue;
      }
      int st[kLlrcClientSites];
      printf("  %s pid %d (%s): llrc client %s\n", app->name, pids[i], name,
             state_str(llrc_client_state_in(task, st)));
      mach_port_deallocate(mach_task_self(), task);
    }
    if (!n) printf("  no process of %s running\n", gLlrc.list);
    free(pids);
  }
  return ((gPreset.enabled && gPreset.available) ||
          (gWide.enabled && gWide.available) ||
          (gAsync.enabled && gAsync.available) ||
          (gCc.enabled && gCc.available) ||
          (gHevc10.enabled && gHevc10.available) ||
          (gControls.enabled && gControls.available) ||
          (gWidedec.enabled && gWidedec.available) || llrc)
             ? 0
             : 3;
}

static int cmd_one(pid_t pid, bool remove) {
  bool agent = is_agent(pid);
  bool decoder = !agent && is_decoder(pid);
  bool llrc = gLlrc.enabled && gLlrc.available;
  const LlrcApp* client = !agent && !decoder && llrc ? llrc_app_of(pid) : NULL;
  if (!agent && !decoder && !client && !is_service(pid)) {
    fprintf(stderr, "pid %d is not %s, %s, %s, %s or %s%s\n", pid,
            kServicePath, kDecoderPath, kCcTargets[0], kCcTargets[1],
            kCcTargets[2],
            llrc ? ", nor a process of an app on the llrc list" : "");
    return 1;
  }
  task_t task;
  kern_return_t kr = task_for_pid(mach_task_self(), pid, &task);
  if (kr != KERN_SUCCESS) {
    fprintf(stderr, "task_for_pid(%d) failed (%s); %s\n", pid,
            mach_error_string(kr),
            sip_blocks_access() ? kSipHint : "run with sudo");
    return 1;
  }
  int fails = 0;
  char msg[300];
  if (decoder) {  // undoing it needs no --widedec
    if (!gWidedec.available || (!gWidedec.enabled && !remove)) {
      logf_("pid %d: widedec: %s", pid,
            gWidedec.available ? "off (--widedec turns it on)"
                               : gWidedec.reason);
      fails++;
    } else {
      fails += do_widedec(task, remove, msg, sizeof(msg)) != 0;
      logf_("pid %d: %s", pid, msg);
    }
    mach_port_deallocate(mach_task_self(), task);
    return fails ? 1 : 0;
  }
  if (agent) {
    if (!gCc.enabled || !gCc.available) {
      logf_("pid %d: cc: %s", pid, gCc.enabled ? gCc.reason : "off");
      fails++;
    } else {
      fails += do_cc(task, remove, msg, sizeof(msg)) != 0;
      logf_("pid %d: %s", pid, msg);
    }
    mach_port_deallocate(mach_task_self(), task);
    return fails ? 1 : 0;
  }
  if (client) {
    fails += do_llrc_client(task, remove, msg, sizeof(msg)) != 0;
    logf_("pid %d (%s): %s", pid, client->name, msg);
    mach_port_deallocate(mach_task_self(), task);
    return fails ? 1 : 0;
  }
  if (gPreset.enabled && gPreset.available) {
    fails += do_preset(task, remove, msg, sizeof(msg)) != 0;
    logf_("pid %d: %s", pid, msg);
  }
  if (gWide.enabled && gWide.available) {
    int r = do_wide(task, remove, msg, sizeof(msg));
    fails +=
        r < 0 || (r == 1 && wide_base(task, NULL) !=
                                0);  // "not loaded yet" is not a failure here
    logf_("pid %d: %s", pid, msg);
  }
  if (gAsync.enabled && gAsync.available) {
    int r = 1;
    for (int i = 0; i < 200 && r == 1; i++) {  // up to ~2 s while busy
      r = do_async(task, remove, msg, sizeof(msg));
      if (r == 1 && wide_base(task, NULL) == 0) break;
      if (r == 1) usleep(10000);
    }
    fails += r < 0 || (r == 1 && wide_base(task, NULL) != 0);
    logf_("pid %d: %s", pid, msg);
  }
  if (gControls.enabled && gControls.available) {
    int r = 1;
    for (int i = 0; i < 200 && r == 1; i++) {
      r = do_controls(task, remove, msg, sizeof(msg));
      if (r == 1 && wide_base(task, NULL) == 0) break;
      if (r == 1) usleep(10000);
    }
    fails += r < 0 || (r == 1 && wide_base(task, NULL) != 0);
    logf_("pid %d: %s", pid, msg);
  }
  if (gHevc10.enabled && gHevc10.available) {
    fails += do_hevc10(task, remove, msg, sizeof(msg)) != 0;
    logf_("pid %d: %s", pid, msg);
  }
  if (llrc) {  // only for a service started for an app on the list
    bool known;
    const LlrcApp* app = llrc_service_app(pid, NULL, &known);
    if (app) {
      fails += do_llrc_service(task, remove, msg, sizeof(msg)) != 0;
      logf_("pid %d (for %s): %s", pid, app->name, msg);
    } else
      logf_("pid %d: llrc: %s", pid,
            known ? "not started for an app on the list, left alone"
                  : "the app it was started for is not known, left alone");
  }
  mach_port_deallocate(mach_task_self(), task);
  return fails ? 1 : 0;
}

static volatile sig_atomic_t gStop;
static void on_signal(int s) {
  (void)s;
  gStop = 1;
}

typedef struct {
  pid_t pid;
  uint64_t start;
  bool widePending, presetPending, hevc10Pending;
  uint32_t lastCount;
  unsigned
      presetUntil;  // tick after which an unreadable driver site is given up
  bool asyncPending;
  unsigned asyncBusy;  // ticks spent waiting for the encoder to be idle
  bool llrcPending;    // llrc: owner not known yet, or not readable yet
  bool controlsPending;
} Svc;
static unsigned gTick;

static int cmp_pid(const void* a, const void* b) {
  pid_t x = *(const pid_t*)a, y = *(const pid_t*)b;
  return (x > y) - (x < y);
}
enum { kMaxSvc = 512 };
static Svc gSvc[kMaxSvc];
// Patches a service the first time it is seen (pid and start time). The HEVC
// plug-in is usually not loaded yet; such a service is then watched every tick
// until it is.
// llrc goes only into a service started for an app on its list; for any other
// service with nothing else to do the service's task is not even asked for.
static void consider(pid_t pid, bool preset, bool wide, bool async, bool hevc10,
                     bool llrc, bool controls) {
  uint64_t st = start_time(pid);
  int k, freeSlot = -1;
  for (k = 0; k < kMaxSvc; k++) {
    if (gSvc[k].pid == pid && gSvc[k].start == st) return;
    if (freeSlot < 0 && gSvc[k].pid == 0) freeSlot = k;
  }
  if (freeSlot < 0) return;
  const LlrcApp* app = NULL;
  bool known = true;
  pid_t owner = 0;
  if (llrc) app = llrc_service_app(pid, &owner, &known);
  if (!preset && !wide && !async && !hevc10 && !controls && !app) {
    gSvc[freeSlot] = (Svc){.pid = pid,
                           .start = st,
                           .presetUntil = gTick + 500,
                           .llrcPending = llrc && !known};
    return;
  }
  task_t task;
  kern_return_t kr = task_for_pid(mach_task_self(), pid, &task);
  if (kr != KERN_SUCCESS) {
    logf_("pid %d: task_for_pid failed (%s)%s", pid, mach_error_string(kr),
          sip_blocks_access() ? ": SIP Debugging Restrictions are on" : "");
    // Remembered like a patched service, so it is not asked again (and logged
    // again) on every scan while it runs: the refusal holds until a reboot.
    gSvc[freeSlot] = (Svc){.pid = pid, .start = st};
    return;
  }
  char line[1024] = "", msg[300];
  int wr = 0, ar = 0, pr = 0, hr = 0, lr = 0, cr = 0;
  if (wide) {  // first: the plug-in may already be loaded and about to send a
               // frame
    wr = do_wide(task, false, msg, sizeof(msg));
    strlcat(line, msg, sizeof(line));
  }
  if (async) {
    ar = do_async(task, false, msg, sizeof(msg));
    strlcat(line, line[0] ? "; " : "", sizeof(line));
    strlcat(line, msg, sizeof(line));
  }
  if (controls) {
    cr = do_controls(task, false, msg, sizeof(msg));
    strlcat(line, line[0] ? "; " : "", sizeof(line));
    strlcat(line, msg, sizeof(line));
  }
  if (preset) {
    pr = do_preset(task, false, msg, sizeof(msg));
    strlcat(line, line[0] ? "; " : "", sizeof(line));
    strlcat(line, msg, sizeof(line));
  }
  if (hevc10) {
    hr = do_hevc10(task, false, msg, sizeof(msg));
    strlcat(line, line[0] ? "; " : "", sizeof(line));
    strlcat(line, msg, sizeof(line));
  }
  if (app) {
    char one[400];
    lr = do_llrc_service(task, false, msg, sizeof(msg));
    snprintf(one, sizeof(one), "%s, for %s pid %d", msg, app->name, owner);
    strlcat(line, line[0] ? "; " : "", sizeof(line));
    strlcat(line, one, sizeof(line));
  }
  mach_port_deallocate(mach_task_self(), task);
  logf_("pid %d: %s", pid, line);
  gSvc[freeSlot] = (Svc){.pid = pid,
                         .start = st,
                         .widePending = wr == 1,
                         .presetPending = pr == 1,
                         .hevc10Pending = hr == 1,
                         .presetUntil = gTick + 500,
                         .asyncPending = ar == 1,
                         .llrcPending = llrc && (!known || lr == 1),
                         .controlsPending = cr == 1};
}
// Processes of the apps on the llrc list: the client half, once each, the
// first time they are seen (pid and start time). VideoToolbox and
// VideoProcessing are in the shared cache, so this works before the process
// loads them; it acts on the next encoder session the app creates. One whose
// memory cannot be read yet is retried every tick for up to 5 s.
enum { kMaxClient = 512 };
static struct {
  pid_t pid;
  uint64_t start;
  uint64_t image;  // exe_id: an exec keeps pid and start time but drops the patch
  bool pending;
  unsigned until;
} gClient[kMaxClient];
// A number for the executable a process runs now (FNV-1a of its path), 0 when
// it cannot be read.
static uint64_t exe_id(pid_t pid) {
  char path[PROC_PIDPATHINFO_MAXSIZE];
  int n = proc_pidpath(pid, path, sizeof(path));
  if (n <= 0) return 0;
  uint64_t h = 1469598103934665603ull;
  for (int i = 0; i < n; i++) h = (h ^ (uint8_t)path[i]) * 1099511628211ull;
  return h ? h : 1;
}
static void consider_client(pid_t pid) {
  uint64_t st = start_time(pid), image = exe_id(pid);
  int freeSlot = -1;
  for (int k = 0; k < kMaxClient; k++) {
    if (gClient[k].pid == pid && gClient[k].start == st) {
      if (gClient[k].image == image) return;
      freeSlot = k;  // the same process after an exec: look at it again
      break;
    }
    if (freeSlot < 0 && gClient[k].pid == 0) freeSlot = k;
  }
  const LlrcApp* app = llrc_app_of(pid);
  if (freeSlot < 0) return;
  if (!app) {
    if (gClient[freeSlot].pid == pid) gClient[freeSlot].pid = 0;
    return;
  }
  char name[64];
  proc_short(pid, name, sizeof(name));
  gClient[freeSlot].pid = pid;  // not asked again while it runs this image
  gClient[freeSlot].start = st;
  gClient[freeSlot].image = image;
  gClient[freeSlot].pending = false;
  gClient[freeSlot].until = gTick + 500;
  task_t task;
  kern_return_t kr = task_for_pid(mach_task_self(), pid, &task);
  if (kr != KERN_SUCCESS) {
    logf_("pid %d (%s, %s): task_for_pid failed (%s)%s", pid, app->name, name,
          mach_error_string(kr),
          sip_blocks_access() ? ": SIP Debugging Restrictions are on" : "");
    return;
  }
  char msg[300];
  int r = do_llrc_client(task, false, msg, sizeof(msg));
  mach_port_deallocate(mach_task_self(), task);
  if (r != 1) logf_("pid %d (%s, %s): %s", pid, app->name, name, msg);
  gClient[freeSlot].pending = r == 1;
}
static void retry_clients(unsigned tick) {
  for (int k = 0; k < kMaxClient; k++) {
    if (!gClient[k].pid || !gClient[k].pending) continue;
    // Still the process that was looked at: same start time, same executable,
    // still signed as an app on the list (it may have run exec since).
    if (start_time(gClient[k].pid) != gClient[k].start ||
        exe_id(gClient[k].pid) != gClient[k].image ||
        !llrc_app_of(gClient[k].pid)) {
      gClient[k].pid = 0;
      continue;
    }
    task_t task;
    if (task_for_pid(mach_task_self(), gClient[k].pid, &task) != KERN_SUCCESS) {
      gClient[k].pending = false;
      continue;
    }
    char msg[300], name[64];
    int r = do_llrc_client(task, false, msg, sizeof(msg));
    mach_port_deallocate(mach_task_self(), task);
    if (r != 1 || tick > gClient[k].until) {
      logf_("pid %d (%s): %s%s", gClient[k].pid,
            proc_short(gClient[k].pid, name, sizeof(name)), msg,
            r == 1 ? ", gave up after 5 s" : "");
      gClient[k].pending = false;
    }
  }
}
// Video-call processes (ContinuityCaptureAgent, started with the camera, and
// avconferenced, which keeps running between calls): patched once each, the
// first time they are seen (pid and start time), so a relaunched one is
// patched again. VideoProcessing is in the shared cache, so its sites can be
// written before the process loads it; one whose memory cannot be read yet
// (right after exec) is retried every tick for up to 5 s. The patch acts on
// the next decoder the process creates.
enum { kMaxAgent = 64 };
static struct {
  pid_t pid;
  uint64_t start;
  bool pending;
  unsigned until;
} gAgent[kMaxAgent];
static void consider_agent(pid_t pid) {
  uint64_t st = start_time(pid);
  int freeSlot = -1;
  for (int k = 0; k < kMaxAgent; k++) {
    if (gAgent[k].pid == pid && gAgent[k].start == st) return;
    if (freeSlot < 0 && gAgent[k].pid == 0) freeSlot = k;
  }
  if (freeSlot < 0) return;
  task_t task;
  kern_return_t kr = task_for_pid(mach_task_self(), pid, &task);
  if (kr != KERN_SUCCESS) {
    logf_("pid %d (%s): task_for_pid failed (%s)%s", pid, agent_name(pid),
          mach_error_string(kr),
          sip_blocks_access() ? ": SIP Debugging Restrictions are on" : "");
    gAgent[freeSlot].pid = pid;  // not asked again while it runs
    gAgent[freeSlot].start = st;
    gAgent[freeSlot].pending = false;
    return;
  }
  char msg[300];
  int r = do_cc(task, false, msg, sizeof(msg));
  mach_port_deallocate(mach_task_self(), task);
  if (r != 1) logf_("pid %d (%s): %s", pid, agent_name(pid), msg);
  gAgent[freeSlot].pid = pid;
  gAgent[freeSlot].start = st;
  gAgent[freeSlot].pending = r == 1;
  gAgent[freeSlot].until = gTick + 500;
}
static void retry_agents(unsigned tick) {
  for (int k = 0; k < kMaxAgent; k++) {
    if (!gAgent[k].pid || !gAgent[k].pending) continue;
    task_t task;
    if (task_for_pid(mach_task_self(), gAgent[k].pid, &task) != KERN_SUCCESS) {
      gAgent[k].pending = false;
      continue;
    }
    char msg[300];
    int r = do_cc(task, false, msg, sizeof(msg));
    mach_port_deallocate(mach_task_self(), task);
    if (r != 1 || tick > gAgent[k].until) {
      logf_("pid %d (%s): %s%s", gAgent[k].pid, agent_name(gAgent[k].pid), msg,
            r == 1 ? ", gave up after 5 s" : "");
      gAgent[k].pending = false;
    }
  }
}

// Decoder services: launchd starts one for each process that decodes. The
// driver is in the shared cache, so widedec can be written before the service
// loads it; it acts on the next session the service creates.
enum { kMaxDecoder = 256 };
static struct {
  pid_t pid;
  uint64_t start;
  bool pending;
  unsigned until;
} gDecoder[kMaxDecoder];
static void consider_decoder(pid_t pid) {
  uint64_t st = start_time(pid);
  int freeSlot = -1;
  for (int k = 0; k < kMaxDecoder; k++) {
    if (gDecoder[k].pid == pid && gDecoder[k].start == st) return;
    if (freeSlot < 0 && gDecoder[k].pid == 0) freeSlot = k;
  }
  if (freeSlot < 0) return;
  gDecoder[freeSlot].pid = pid;  // not asked again while it runs
  gDecoder[freeSlot].start = st;
  gDecoder[freeSlot].pending = false;
  gDecoder[freeSlot].until = gTick + 500;
  task_t task;
  kern_return_t kr = task_for_pid(mach_task_self(), pid, &task);
  if (kr != KERN_SUCCESS) {
    logf_("pid %d (decoder): task_for_pid failed (%s)%s", pid,
          mach_error_string(kr),
          sip_blocks_access() ? ": SIP Debugging Restrictions are on" : "");
    return;
  }
  char msg[300];
  int r = do_widedec(task, false, msg, sizeof(msg));
  mach_port_deallocate(mach_task_self(), task);
  if (r != 1) logf_("pid %d (decoder): %s", pid, msg);
  gDecoder[freeSlot].pending = r == 1;
}
static void retry_decoders(unsigned tick) {
  for (int k = 0; k < kMaxDecoder; k++) {
    if (!gDecoder[k].pid || !gDecoder[k].pending) continue;
    task_t task;
    if (task_for_pid(mach_task_self(), gDecoder[k].pid, &task) !=
        KERN_SUCCESS) {
      gDecoder[k].pending = false;
      continue;
    }
    char msg[300];
    int r = do_widedec(task, false, msg, sizeof(msg));
    mach_port_deallocate(mach_task_self(), task);
    if (r != 1 || tick > gDecoder[k].until) {
      logf_("pid %d (decoder): %s%s", gDecoder[k].pid, msg,
            r == 1 ? ", gave up after 5 s" : "");
      gDecoder[k].pending = false;
    }
  }
}

// launchd starts an XPC service in a fork of itself (path /sbin/launchd for
// about 1 ms), which execs xpcproxy, which execs the service binary about 11 ms
// later (seen with every core loaded). A new pid caught in one of those two
// stages is checked again on every tick until it execs the service or 2 s pass;
// before 1.2.2 it was only found by the next full scan, up to intervalMs later.
enum { kMaxNew = 64 };
static struct {
  pid_t pid;
  unsigned until;
} gNew[kMaxNew];
static bool is_spawning(pid_t pid) {
  char path[PROC_PIDPATHINFO_MAXSIZE];
  if (proc_pidpath(pid, path, sizeof(path)) <= 0) return false;
  return !strcmp(path, "/usr/libexec/xpcproxy") ||
         !strcmp(path, "/sbin/launchd");
}
static void remember_new(pid_t pid, unsigned tick) {
  for (int k = 0; k < kMaxNew; k++)
    if (!gNew[k].pid) {
      gNew[k].pid = pid;
      gNew[k].until = tick + 200;
      return;
    }
}
static void check_new(unsigned tick, bool preset, bool wide, bool async,
                      bool cc, bool hevc10, bool llrc, bool controls,
                      bool widedec) {
  for (int k = 0; k < kMaxNew; k++) {
    if (!gNew[k].pid) continue;
    bool svc = (preset || wide || async || hevc10 || llrc || controls) &&
               is_service(gNew[k].pid);
    bool agent = !svc && cc && is_agent(gNew[k].pid);
    bool decoder = !svc && !agent && widedec && is_decoder(gNew[k].pid);
    if (svc || agent || decoder || (llrc && is_llrc_client(gNew[k].pid))) {
      if (svc)
        consider(gNew[k].pid, preset, wide, async, hevc10, llrc, controls);
      else if (agent)
        consider_agent(gNew[k].pid);
      else if (decoder)
        consider_decoder(gNew[k].pid);
      else
        consider_client(gNew[k].pid);
      gNew[k].pid = 0;
    } else if (tick > gNew[k].until || !is_spawning(gNew[k].pid))
      gNew[k].pid = 0;
  }
}

// The kernel reports each fork of launchd, which starts every XPC service.
// SIGTERM and SIGINT are on the same queue, so one that comes right before a
// wait still ends it. -1 when it refuses; the loop then keeps its 10 ms tick.
static int open_fork_events(void) {
  int kq = kqueue();
  if (kq < 0) return -1;
  struct kevent ev;
  EV_SET(&ev, 1, EVFILT_PROC, EV_ADD | EV_CLEAR, NOTE_FORK, 0, NULL);
  if (kevent(kq, &ev, 1, NULL, 0, NULL) != 0) {
    close(kq);
    return -1;
  }
  static const int sig[] = {SIGTERM, SIGINT};
  for (int i = 0; i < 2; i++) {
    EV_SET(&ev, (uintptr_t)sig[i], EVFILT_SIGNAL, EV_ADD, 0, 0, NULL);
    (void)kevent(kq, &ev, 1, NULL, 0, NULL);
  }
  return kq;
}
// 1 when launchd forked, 0 after `ms` or on a signal, -1 when the queue failed.
static int wait_for_fork(int kq, unsigned ms) {
  struct kevent ev[4];
  struct timespec t = {ms / 1000, (long)(ms % 1000) * 1000000};
  int n = kevent(kq, NULL, 0, ev, 4, &t);
  if (n < 0) return errno == EINTR ? 0 : -1;
  for (int i = 0; i < n; i++)
    if (ev[i].filter == EVFILT_PROC) return 1;
  return 0;
}
// Something found is still waiting for its exec, its memory or its plug-in.
static bool work_pending(void) {
  for (int k = 0; k < kMaxNew; k++)
    if (gNew[k].pid) return true;
  for (int k = 0; k < kMaxAgent; k++)
    if (gAgent[k].pid && gAgent[k].pending) return true;
  for (int k = 0; k < kMaxDecoder; k++)
    if (gDecoder[k].pid && gDecoder[k].pending) return true;
  for (int k = 0; k < kMaxClient; k++)
    if (gClient[k].pid && gClient[k].pending) return true;
  for (int k = 0; k < kMaxSvc; k++)
    if (gSvc[k].pid && (gSvc[k].widePending || gSvc[k].presetPending ||
                        gSvc[k].hevc10Pending || gSvc[k].asyncPending ||
                        gSvc[k].llrcPending || gSvc[k].controlsPending))
      return true;
  return false;
}

static int cmd_watch(unsigned intervalMs) {
  signal(SIGTERM, on_signal);
  signal(SIGINT, on_signal);
  char os[128];
  os_line(os, sizeof(os));
  logf_("vcnencodefix %s started on %s", VERSION, os);
  bool preset = gPreset.enabled && gPreset.available,
       wide = gWide.enabled && gWide.available,
       async = gAsync.enabled && gAsync.available,
       cc = gCc.enabled && gCc.available,
       hevc10 = gHevc10.enabled && gHevc10.available,
       llrc = gLlrc.enabled && gLlrc.available,
       controls = gControls.enabled && gControls.available,
       widedec = gWidedec.enabled && gWidedec.available;
  if (!gPreset.enabled)
    logf_("preset: off");
  else
    logf_(preset ? "preset %s: active" : "preset: unavailable, %s",
          preset ? preset_name(gPreset.op) : gPreset.reason);
  if (!gWide.enabled)
    logf_("wide: off");
  else
    logf_(wide ? "wide: active%s" : "wide: unavailable, %s",
          wide ? "" : gWide.reason);
  if (!gAsync.enabled)
    logf_("async: off");
  else
    logf_(async ? "async: active%s" : "async: unavailable, %s",
          async ? "" : gAsync.reason);
  if (!gCc.enabled)
    logf_("cc: off");
  else
    logf_(cc ? "cc: active%s" : "cc: unavailable, %s", cc ? "" : gCc.reason);
  if (!gHevc10.enabled)
    logf_("hevc10: off");
  else
    logf_(hevc10 ? "hevc10: active%s" : "hevc10: unavailable, %s",
          hevc10 ? "" : gHevc10.reason);
  if (!gLlrc.enabled)
    logf_("llrc: off");
  else if (llrc)
    logf_("llrc: active for %s", gLlrc.list);
  else
    logf_("llrc: unavailable, %s", gLlrc.reason);
  if (!gControls.enabled)
    logf_("controls: off");
  else if (controls)
    logf_("controls: active (%s)", gControls.build->macos);
  else
    logf_("controls: unavailable, %s", gControls.reason);
  if (!gWidedec.enabled)
    logf_("widedec: off");
  else
    logf_(widedec ? "widedec: active%s" : "widedec: unavailable, %s",
          widedec ? "" : gWidedec.reason);
  bool accessOk = !sip_blocks_access();
  set_hevc10_gate(hevc10 && accessOk ? 1 : 0);
  if (!preset && !wide && !async && !cc && !hevc10 && !llrc && !controls &&
      !widedec) {
    logf_("nothing to do on this system; exiting");
    return 0;
  }  // 0: launchd does not restart it
  if (!accessOk)
    logf_("warning: %s",
          kSipHint);  // keeps running: SIP can change at the next boot only
  // A tick is 10 ms. On each one that runs, the pid list is compared with the
  // previous one and only new pids are looked at. The loop runs every tick for
  // a moment after launchd forks and while something found is still pending, so
  // a new service is found within about 10 ms of its launch (an HEVC session
  // sends its first frame a few hundred ms later); otherwise it sleeps until
  // the next fork or full check. Up to 1.5.4 it listed every process 100 times
  // a second for as long as the Mac was on, about 4 % of a core.
  // Every intervalMs the full check also runs (exited services, a read that
  // raced with dyld). Once it has run after the last launch and nothing is
  // pending, the next one is kIdleScanMs away. This only holds if the loop gets the CPU when it wakes:
  // the launchd job is ProcessType Interactive. Under Background (priority 4,
  // up to 1.2.1) a new service was noticed 1.6 s late once while OBS started a
  // 5K encode.
  unsigned ticksPerScan = intervalMs / 10 ? intervalMs / 10 : 1;
  enum { kIdleScanMs = 2000, kHotTicks = 5 };
  const unsigned idleMs =
      intervalMs > kIdleScanMs ? intervalMs : (unsigned)kIdleScanMs;
  // An llrc client may be the helper of an app or be started from a shell,
  // which launchd's forks do not show, so with llrc the list is read every tick.
  int forks = llrc ? -1 : open_fork_events();
  if (llrc)
    logf_("llrc is on: checking every 10 ms");
  else if (forks < 0)
    logf_("no launch events from the kernel; checking every 10 ms");
  bool settled = false;  // a full check has run since the last launch
  const uint64_t began = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
  unsigned nextScan = 0, scans = 0, hotUntil = 0;
  pid_t *prev = NULL, *cur = NULL;
  int prevN = 0, cap = 0;
  for (unsigned tick = 0; !gStop;) {
    gTick = tick;
    const bool scan = tick >= nextScan;
    // An encoder service that never loads the plug-in stays pending while it
    // lives; only it is read then, not every process.
    const bool look = forks < 0 || scan || tick < hotUntil;
    int want = look ? proc_listallpids(NULL, 0) + 256 : 0;
    if (want > cap) {
      pid_t* c = realloc(cur, (size_t)want * sizeof(pid_t));
      if (c) cur = c;
      pid_t* p = c ? realloc(prev, (size_t)want * sizeof(pid_t)) : NULL;
      if (p) prev = p;
      // On a failed allocation the old lists stay, and the pids that do not
      // fit wait for the next tick.
      if (c && p) cap = want;
    }
    int n = look && cur ? proc_listallpids(cur, cap * (int)sizeof(pid_t)) : 0;
    if (n > 0) {
      qsort(cur, (size_t)n, sizeof(pid_t), cmp_pid);
      for (int i = 0, j = 0; i < n;
           i++) {  // merge walk: pids in cur but not in prev
        while (j < prevN && prev[j] < cur[i]) j++;
        if (tick > 0 && (j >= prevN || prev[j] != cur[i])) {
          if ((preset || wide || async || hevc10 || llrc || controls) &&
              is_service(cur[i]))
            consider(cur[i], preset, wide, async, hevc10, llrc, controls);
          else if (cc && is_agent(cur[i]))
            consider_agent(cur[i]);
          else if (widedec && is_decoder(cur[i]))
            consider_decoder(cur[i]);
          else if (llrc && is_llrc_client(cur[i]))
            consider_client(cur[i]);
          else if (is_spawning(cur[i]))
            remember_new(cur[i], tick);
        }
      }
      pid_t* t = prev;
      prev = cur;
      cur = t;
      prevN = n;
    }
    check_new(tick, preset, wide, async, cc, hevc10, llrc, controls, widedec);
    if (scan) {
      nextScan = tick + ticksPerScan;
      settled = tick >= hotUntil && !work_pending();
      for (int k = 0; k < kMaxSvc; k++)  // forget services that exited
        if (gSvc[k].pid && (!alive(gSvc[k].pid) ||
                            start_time(gSvc[k].pid) != gSvc[k].start))
          gSvc[k].pid = 0;
      for (int k = 0; k < kMaxAgent; k++)  // and agents
        if (gAgent[k].pid && (!alive(gAgent[k].pid) ||
                              start_time(gAgent[k].pid) != gAgent[k].start))
          gAgent[k].pid = 0;
      for (int k = 0; k < kMaxDecoder; k++)  // and decoder services
        if (gDecoder[k].pid &&
            (!alive(gDecoder[k].pid) ||
             start_time(gDecoder[k].pid) != gDecoder[k].start))
          gDecoder[k].pid = 0;
      for (int k = 0; k < kMaxClient; k++)  // and llrc clients
        if (gClient[k].pid && (!alive(gClient[k].pid) ||
                               start_time(gClient[k].pid) != gClient[k].start))
          gClient[k].pid = 0;
      int sn;
      pid_t* pids;
      if (preset || wide || async || hevc10 || llrc || controls) {
        pids = list_services(&sn);
        for (int i = 0; i < sn; i++)
          consider(pids[i], preset, wide, async, hevc10, llrc, controls);
        free(pids);
      }
      if (cc) {
        pids = list_agents(&sn);
        for (int i = 0; i < sn; i++) consider_agent(pids[i]);
        free(pids);
      }
      if (widedec) {
        pids = list_decoders(&sn);
        for (int i = 0; i < sn; i++) consider_decoder(pids[i]);
        free(pids);
      }
      // llrc clients: new ones are caught on the tick they appear; this full
      // pass (every 4th scan) is for the ones running when the service starts
      if (llrc && scans++ % 4 == 0) {
        pids = list_llrc_clients(&sn);
        for (int i = 0; i < sn; i++) consider_client(pids[i]);
        free(pids);
      }
    }
    if (cc) retry_agents(tick);
    if (widedec) retry_decoders(tick);
    if (llrc) retry_clients(tick);
    for (int k = 0; k < kMaxSvc;
         k++) {  // services found before their memory was ready, or waiting for
                 // the plug-in
      if (!gSvc[k].pid || (!gSvc[k].widePending && !gSvc[k].presetPending &&
                           !gSvc[k].hevc10Pending && !gSvc[k].asyncPending &&
                           !gSvc[k].llrcPending && !gSvc[k].controlsPending))
        continue;
      task_t task;
      if (task_for_pid(mach_task_self(), gSvc[k].pid, &task) != KERN_SUCCESS) {
        gSvc[k].widePending = gSvc[k].presetPending = gSvc[k].hevc10Pending =
            gSvc[k].asyncPending = gSvc[k].llrcPending =
                gSvc[k].controlsPending = false;
        continue;
      }
      if (gSvc[k].llrcPending) {  // the owner, then the writes, for up to 5 s
        bool known;
        pid_t owner = 0;
        const LlrcApp* app = llrc_service_app(gSvc[k].pid, &owner, &known);
        char msg[300] = "";
        int lr = !known ? 1
                 : app  ? do_llrc_service(task, false, msg, sizeof(msg))
                        : 0;
        bool late = tick > gSvc[k].presetUntil;
        if (lr != 1 || late) {
          if (app)
            logf_("pid %d: %s, for %s pid %d%s", gSvc[k].pid, msg, app->name,
                  owner, lr == 1 ? ", gave up after 5 s" : "");
          else if (!known)
            logf_(
                "pid %d: llrc: the app it was started for is still not "
                "known after 5 s, left alone",
                gSvc[k].pid);
          gSvc[k].llrcPending = false;
        }
      }
      if (gSvc[k].presetPending) {
        char msg[300];
        int pr = do_preset(task, false, msg, sizeof(msg));
        if (pr != 1 || tick > gSvc[k].presetUntil) {
          logf_("pid %d: %s%s", gSvc[k].pid, msg,
                pr == 1 ? ", gave up after 5 s" : "");
          gSvc[k].presetPending = false;
        }
      }
      if (gSvc[k].hevc10Pending) {
        char msg[300];
        int hr = do_hevc10(task, false, msg, sizeof(msg));
        if (hr != 1 || tick > gSvc[k].presetUntil) {
          logf_("pid %d: %s%s", gSvc[k].pid, msg,
                hr == 1 ? ", gave up after 5 s" : "");
          gSvc[k].hevc10Pending = false;
        }
      }
      if (!gSvc[k].widePending && !gSvc[k].asyncPending &&
          !gSvc[k].controlsPending) {
        mach_port_deallocate(mach_task_self(), task);
        continue;
      }
      task_dyld_info_data_t di;
      mach_msg_type_number_t dn = TASK_DYLD_INFO_COUNT;
      uint32_t count[2] = {0, 0};
      if (task_info(task, TASK_DYLD_INFO, (task_info_t)&di, &dn) ==
              KERN_SUCCESS &&
          di.all_image_info_addr)
        rd(task, di.all_image_info_addr, count, sizeof(count));
      // re-read when the image count changes, and on every scan in case a read
      // raced with dyld
      bool changed = count[1] != gSvc[k].lastCount || scan;
      if (changed) gSvc[k].lastCount = count[1];
      if (gSvc[k].widePending && changed) {
        char msg[300];
        int wr = do_wide(task, false, msg, sizeof(msg));
        if (wr != 1) {
          logf_("pid %d: %s", gSvc[k].pid, msg);
          gSvc[k].widePending = false;
        }
      }
      // async: once the plug-in is loaded (wide_base), every tick while the
      // encoder is busy, for up to 30 s
      if (gSvc[k].asyncPending && (changed || gSvc[k].asyncBusy)) {
        char msg[300];
        int ar = do_async(task, false, msg, sizeof(msg));
        bool loaded = ar != 1 || wide_base(task, NULL) != 0;
        if (ar == 1 && loaded) gSvc[k].asyncBusy++;
        if (ar != 1 || gSvc[k].asyncBusy > 3000) {
          logf_("pid %d: %s%s", gSvc[k].pid, msg,
                ar == 1 ? ", gave up after 30 s" : "");
          gSvc[k].asyncPending = false;
        }
      }
      if (gSvc[k].controlsPending && changed) {
        char msg[300];
        int cr = do_controls(task, false, msg, sizeof(msg));
        if (cr != 1) {
          logf_("pid %d: %s", gSvc[k].pid, msg);
          gSvc[k].controlsPending = false;
        }
      }
      mach_port_deallocate(mach_task_self(), task);
    }
    int forked = 0;
    if (forks < 0 || tick < hotUntil) {
      usleep(10000);
    } else if (work_pending()) {
      forked = wait_for_fork(forks, 10);
    } else {
      forked = wait_for_fork(forks, settled ? idleMs : intervalMs);
    }
    if (forked < 0) {
      logf_("launch events failed (%s); checking every 10 ms", strerror(errno));
      close(forks);
      forks = -1;
    }
    // Time slept counts in ticks: the give-up limits above are in ticks.
    uint64_t now =
        (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - began) / 10000000;
    tick = now > tick ? (unsigned)now : tick + 1;
    if (forked > 0) {
      hotUntil = tick + kHotTicks;
      settled = false;
    }
  }
  if (forks >= 0) close(forks);
  free(prev);
  free(cur);
  if (hevc10 && accessOk) set_hevc10_gate(0);
  logf_(
      "stopped (processes already patched keep the patch "
      "until they exit)");
  return 0;
}

// ---- optional clock floor (off by default) ---------------------------------
// Only the explicit `vcnencodefix clock-floor` command reaches this code. The
// kext path (VCNEncodeFloor) stays independent.
static volatile sig_atomic_t gCfStop;
static void cfStopHandler(int sig) {
  (void)sig;
  gCfStop = 1;
}
static cf_status cfOpenForWatcher(void* ctx, cf_session** out) {
  (void)ctx;
  char why[128];
  return cf_open_iokit(out, why, sizeof(why));
}

static int cmd_clock_floor(int argi, int argc, char** argv) {
  long seconds = 30;
  double maxTC = (double)CF_DEFAULT_MAX_TEMP_MC / 1000.0;
  unsigned intervalMs = 1000;
  uint32_t client = cfClientVcn0;
  for (int i = argi; i < argc; i++) {
    if (!strcmp(argv[i], "--seconds") && i + 1 < argc) {
      if (!parse_long(argv[++i], &seconds) || seconds < 1 || seconds > 86400)
        return 2;
    } else if (!strcmp(argv[i], "--max-temp") && i + 1 < argc) {
      char* end = NULL;
      maxTC = strtod(argv[++i], &end);
      if (!end || *end || maxTC < 30.0 || maxTC > 110.0) return 2;
    } else if (!strcmp(argv[i], "--interval") && i + 1 < argc) {
      long v;
      if (!parse_long(argv[++i], &v) || v < 100 || v > 60000) return 2;
      intervalMs = (unsigned)v;
    } else if (!strcmp(argv[i], "--client") && i + 1 < argc) {
      const char* c = argv[++i];
      if (!strcmp(c, "vcn0"))
        client = cfClientVcn0;
      else if (!strcmp(c, "vcn1"))
        client = cfClientVcn1;
      else
        return 2;
    } else {
      return 2;
    }
  }
  int32_t maxMC = (int32_t)(maxTC * 1000.0 + 0.5);
  char why[200] = "";
  cf_session* s = NULL;
  cf_status st = cf_open_iokit(&s, why, sizeof(why));
  if (st != cfOk || !s) {
    printf("clock-floor: unavailable (%s)\n", why[0] ? why : "cannot open the accelerator");
    return 1;
  }
  uint32_t dev = s->tr.deviceId;
  const cf_chip* chip = cf_chip_for(dev);
  uint32_t floor = cf_floor_for(dev);
  if (!chip || !floor) {
    printf("clock-floor: device 0x%04x has no validated clock table\n", dev);
    cf_close(s);
    return 1;
  }
  int notify = -1;
  int watcher = cf_start_watcher(client, cfOpenForWatcher, NULL, &notify);
  if (watcher < 0) {
    printf("clock-floor: cannot start the release watcher, not requesting a floor\n");
    cf_close(s);
    return 1;
  }
  cf_pm_result pr;
  st = cf_acquire(s, floor, client, maxMC, &pr);
  if (st != cfOk) {
    printf("clock-floor: request refused (%d)\n", (int)st);
    cf_watcher_done(watcher, notify);
    cf_close(s);
    return 1;
  }
  printf("clock-floor: %s (0x%04x), VCLK %u MHz, DCLK %u MHz, max %.1f C, %ld s\n",
         chip->name, dev, cf_vclk_mhz(floor), cf_dclk_mhz(floor), maxTC, seconds);
  gCfStop = 0;
  signal(SIGINT, cfStopHandler);
  signal(SIGTERM, cfStopHandler);
  time_t start = time(NULL), last = start;
  int rc = 0;
  while (!gCfStop) {
    usleep(intervalMs * 1000u);
    time_t now = time(NULL);
    int32_t t = 0;
    cf_status ts = cf_read_temp(s, &t);
    if (ts != cfOk || !cf_thermal_ok(t, maxMC)) {
      printf("clock-floor: thermal guard (%s), releasing\n",
             ts != cfOk ? "temperature unreadable" : "temperature above limit");
      rc = 1;
      break;
    }
    if (now - last >= 5) {
      printf("clock-floor: holding, %d C\n", (int)(t / 1000));
      last = now;
    }
    if (seconds > 0 && now - start >= seconds) break;
  }
  cf_status rs = cf_release(s);
  printf("clock-floor: %s\n", rs == cfOk ? "released" : "release failed");
  cf_close(s);
  cf_watcher_done(watcher, notify);
  return rc;
}

static void usage(void) {
  fprintf(stderr,
          "vcnencodefix %s\n"
          "usage:\n"
          "  vcnencodefix status                           what can be patched "
          "here, and the state of each process it patches\n"
          "  vcnencodefix patch <pid> [options]            patch one "
          "VTEncoderXPCService, VTDecoderXPCService, ContinuityCaptureAgent, "
          "avconferenced, AirPlayXPCHelper or (with --llrc) process of an app on the llrc "
          "list (root)\n"
          "  vcnencodefix unpatch <pid> [options]          restore the "
          "original bytes in one of them (root)\n"
          "  vcnencodefix watch [options] [--interval MS]  patch every encoder "
          "service and video-call process that starts (root; the daemon)\n"
          "  vcnencodefix efi-add <config.plist>           add "
          "VCNEncodeFloor.kext to OpenCore's Kernel > Add (backup first)\n"
          "  vcnencodefix efi-remove <config.plist>        remove it again "
          "(backup first)\n"
          "  vcnencodefix efi-check <config.plist>         show whether the "
          "entry is there (read-only)\n"
          "  vcnencodefix clock-floor [--seconds N] [--max-temp C]\n"
          "                                       [--client vcn0|vcn1] [--interval MS]\n"
          "                                       optional VCN clock floor without a kext \n"
          "                                       (off by default; thermal guard and death watcher)\n"
          "  vcnencodefix version\n"
          "options: --preset speed|balance|quality (default speed), "
          "--no-preset, --no-wide, --no-async, --no-cc, --no-hevc10,\n"
          "         --llrc[=apps] (off by default; apps: chrome, discord, "
          "whatsapp or code-signing identifiers, comma-separated; default "
          "%s), --no-llrc,\n"
          "         --encode-controls (off by default; HEVC intra refresh via "
          "AverageBitRate sentinel values), --no-encode-controls,\n"
          "         --widedec (off by default; HEVC decode wider than 4096 on "
          "the GPU), --no-widedec\n",
          VERSION, kLlrcDefaultApps);
}

int main(int argc, char** argv) {
  setvbuf(stdout, NULL, _IOLBF, 0);
  if (argc < 2) {
    usage();
    return 2;
  }
  const char* cmd = argv[1];
  if (!strcmp(cmd, "version") || !strcmp(cmd, "--version")) {
    printf("vcnencodefix %s\n", VERSION);
    return 0;
  }
  if (!strcmp(cmd, "clock-floor")) return cmd_clock_floor(2, argc, argv);
  if (!strcmp(cmd, "efi-add") || !strcmp(cmd, "efi-remove") ||
      !strcmp(cmd, "efi-check")) {
    if (argc != 3) {
      usage();
      return 2;
    }
    return efi_command(cmd + 4, argv[2]);
  }
  bool preset = true, wide = true, async = true, cc = true, hevc10 = true;
  bool llrc = false, controls = false, widedec = false;
  const char* llrcApps = kLlrcDefaultApps;
  uint32_t op = kPresetSpeed;
  unsigned interval = 250;
  pid_t pid = 0;
  int argi = 2;
  if (!strcmp(cmd, "patch") || !strcmp(cmd, "unpatch")) {
    if (argc < 3) {
      usage();
      return 2;
    }
    long v;
    if (!parse_long(argv[2], &v) || v <= 0 || v > INT32_MAX) {
      usage();
      return 2;
    }
    pid = (pid_t)v;
    argi = 3;
  } else if (strcmp(cmd, "status") && strcmp(cmd, "watch")) {
    usage();
    return 2;
  }
  for (int i = argi; i < argc; i++) {
    if (!strcmp(argv[i], "--preset") && i + 1 < argc) {
      if (parse_preset(argv[++i], &op) != 0) {
        usage();
        return 2;
      }
    } else if (!strcmp(argv[i], "--no-preset"))
      preset = false;
    else if (!strcmp(argv[i], "--no-wide"))
      wide = false;
    else if (!strcmp(argv[i], "--no-async"))
      async = false;
    else if (!strcmp(argv[i], "--no-cc"))
      cc = false;
    else if (!strcmp(argv[i], "--no-hevc10"))
      hevc10 = false;
    else if (!strcmp(argv[i], "--llrc") || !strncmp(argv[i], "--llrc=", 7)) {
      llrc = true;  // the last of --llrc and --no-llrc counts
      llrcApps = argv[i][6] ? argv[i] + 7 : kLlrcDefaultApps;
      LlrcAppList check;
      char why[200];
      if (llrc_parse_apps(llrcApps, &check, why, sizeof(why)) != 0) {
        fprintf(stderr, "vcnencodefix: --llrc: %s\n", why);
        return 2;
      }
    } else if (!strcmp(argv[i], "--no-llrc"))
      llrc = false;
    else if (!strcmp(argv[i], "--encode-controls"))
      controls = true;
    else if (!strcmp(argv[i], "--no-encode-controls"))
      controls = false;
    else if (!strcmp(argv[i], "--widedec"))
      widedec = true;
    else if (!strcmp(argv[i], "--no-widedec"))
      widedec = false;
    else if (!strcmp(argv[i], "--interval") && i + 1 < argc) {
      long v;
      if (!parse_long(argv[++i], &v)) {
        usage();
        return 2;
      }
      interval = v < 20 ? 20 : v > 60000 ? 60000 : (unsigned)v;
    } else {
      usage();
      return 2;
    }
  }
  setup(preset, op, wide, async, cc, hevc10, controls);
  setup_llrc(llrc, llrcApps);
  setup_widedec(widedec);
  if (!strcmp(cmd, "status")) return cmd_status();
  if (!strcmp(cmd, "watch")) {
    logFollow();
    return cmd_watch(interval);
  }
  return cmd_one(pid, !strcmp(cmd, "unpatch"));
}
