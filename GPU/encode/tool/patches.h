// patches.h - the user-space patches applied by vcnencodefix: three inside
// VTEncoderXPCService (preset, wide, hevc10), one inside ContinuityCaptureAgent
// and avconferenced (cc), one inside VTDecoderXPCService (widedec).
#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// ---- preset: AMDRadeonVADriver2 (dyld shared cache) ----
extern const char* const kPresetImage;
enum {
  kPresetFindLen = 20
};  // the site's bytes, which must occur once in the driver's __text
enum { kPresetLen = 6 };  // bytes written (prefix of the site's bytes)
// One validated build of the driver (LC_UUID), read in IDA.
typedef struct {
  const char* macos;
  const char* uuid;
  uint8_t find[kPresetFindLen];
} PresetBuild;
const PresetBuild* preset_build(
    const char* uuid);  // NULL if the build was not validated
enum {
  kPresetSpeed = 0x01000006,
  kPresetBalance = 0x01000007,
  kPresetQuality = 0x01000008
};
void build_preset(uint8_t out[kPresetLen], uint32_t op);
int is_preset_patched(const uint8_t cur[kPresetLen]);

// ---- wide: AppleGVAHEVCEncoder (a file on disk, loaded with dlopen at session
// creation) ----
extern const char* const kWideImage;
enum {
  kWideFindLen = 48
};  // the call site's bytes, which must occur once in the plug-in's __text
enum {
  kWideCallLen = 42
};  // bytes written at the call site (prefix of the site's bytes)
enum {
  kWideCaveLen = 56
};  // bytes written in the unused space after the load commands
// One validated build of the plug-in (LC_UUID), read in IDA.
typedef struct {
  const char* macos;
  const char* uuid;
  uint8_t find[kWideFindLen];
} WideBuild;
const WideBuild* wide_build(
    const char* uuid);  // NULL if the build was not validated
// callVm / caveVm: addresses of the call site and of the cave in the image
// (vmaddr space, before the slide).
void build_wide(const WideBuild* b, uint8_t outCall[kWideCallLen],
                uint8_t outCave[kWideCaveLen], uint64_t callVm,
                uint64_t caveVm);

// ---- cc: VideoProcessing (dyld shared cache), inside the processes that
// decode video calls: ContinuityCaptureAgent and avconferenced ----
extern const char* const kCcImage;
extern const char* const kCcTargets[];  // NULL-terminated process paths
// K: where VCPDec keeps the DecoderUsage key (checked, never written);
// A: the Usage removal before the hardware decoder; B: the Usage property;
// E: the board-id check that sends FaceTime's encoder (usage 42) to the T2.
enum { kCcSites = 4 };
enum { kCcMaxFind = 160, kCcTgtLen = 32, kCcMaxWrite = 10 };
extern const char kCcSiteName[kCcSites + 1];  // "KABE"
// E's layout (the same in every validated build): the two board-id compares
// (lea rsi, <board-id>; ...; call CFStringCompare) at kCcEFirst and
// kCcESecond, the release of the board-id string and the BridgeEncode
// preference right after them at kCcERelease.
enum { kCcEFirst = 0x13, kCcESecond = 0x29, kCcERelease = 0x3f };
typedef struct {
  uint8_t len;               // bytes of find in use
  uint8_t find[kCcMaxFind];  // must occur once in VideoProcessing's __text
  uint8_t off, n;    // the bytes written: find[off .. off + n); n 0: none
  uint16_t tgtDist;  // where the written jump lands, from find[0]
  uint8_t tgtLen;    // bytes checked there (B: outside find); 0 = inside find
  uint8_t tgt[kCcTgtLen];
} CcSite;
// One validated build of VideoProcessing (LC_UUID), read in IDA.
typedef struct {
  const char* macos;
  const char* uuid;
  CcSite site[kCcSites];
} CcBuild;
const CcBuild* cc_build(const char* uuid);  // NULL if not validated
const CcBuild* cc_build_at(size_t i);       // the table, for the tests
// Finds the sites in __text (text = its bytes, textVm = its address);
// NULL and *why set if anything does not match exactly. sites[k] = address of
// site k's first byte.
const CcBuild* cc_locate(const CcBuild* b, const uint8_t* text, size_t size,
                         uint64_t textVm, uint64_t sites[kCcSites], char* why,
                         size_t whyLen);
// The bytes written at site + off (n of them).
void build_cc(const CcSite* s, uint8_t out[kCcMaxWrite]);
// State of a site from the bytes read at it (len bytes) and at its target
// (tgtLen bytes): 0 original, 1 patched, -1 anything else. A site that writes
// nothing is 0 when its bytes are intact.
int cc_site_state(const CcSite* s, const uint8_t* cur, const uint8_t* curTgt);

// ---- hevc10: AMDRadeonVADriver2 (dyld shared cache, same image as preset)
// ----
enum {
  kHevc10FmtFindLen = 96
};  // Vcn3Encoder::setInputAndOutputFormatParams site, unique in __text
enum { kHevc10FmtLen = 96 };  // bytes written at the format site
enum {
  kHevc10DbkFindLen = 52
};  // AVDVcn3HevcEncDataProcessor::setupDeblocking site (+7 tail bytes to make
    // it unique from Vcn2)
enum { kHevc10DbkLen = 45 };  // bytes written at the deblocking site
// One validated build of the driver (LC_UUID), read in IDA.
typedef struct {
  const char* macos;
  const char* uuid;
  uint8_t fmtFind[kHevc10FmtFindLen];
  uint8_t fmtRepl[kHevc10FmtLen];
  uint8_t dbkFind[kHevc10DbkFindLen];
  uint8_t dbkRepl[kHevc10DbkLen];
} Hevc10Build;
const Hevc10Build* hevc10_build(
    const char* uuid);  // NULL if the build was not validated

// ---- widedec: AMDRadeonVADriver2 (same image as preset), inside
// VTDecoderXPCService ----
enum {
  kWidedecCapFindLen = 20,  // AvdCapability::checkCapabilityList, unique
  kWidedecCapOff = 7,       // the jne inside it
  kWidedecCapLen = 6,       // bytes written
  kWidedecDpbFindLen = 28,  // AvdVcnHevcDecDataProcessor::CalculateDPBSize,
                            // unique
  kWidedecDpbOff = 14,      // the four instructions inside it
  kWidedecDpbLen = 12       // bytes written
};
// One validated build of the driver (LC_UUID), read in IDA.
typedef struct {
  const char* macos;
  const char* uuid;
  uint8_t capFind[kWidedecCapFindLen];
  uint8_t dpbFind[kWidedecDpbFindLen];
} WidedecBuild;
const WidedecBuild* widedec_build(const char* uuid);  // NULL if not validated
const WidedecBuild* widedec_build_at(size_t i);  // the table, for the tests
extern const uint8_t kWidedecCapRepl[kWidedecCapLen];
extern const uint8_t kWidedecDpbRepl[kWidedecDpbLen];
// State of a site from the bytes read at its find: 0 original, 1 patched, -1
// anything else.
int widedec_cap_state(const WidedecBuild* b,
                      const uint8_t cur[kWidedecCapFindLen]);
int widedec_dpb_state(const WidedecBuild* b,
                      const uint8_t cur[kWidedecDpbFindLen]);

// ---- async: AppleGVAHEVCEncoder (the same image as wide) ----
// "async": AppleGVAHEVCEncoder's EncodeFrame returns once the
// frame is handed to the GPU instead of waiting for the GPU to finish it. The
// wait moves to the start of the next EncodeFrame (and of CompleteFrames and
// the destructor), so the GPU encodes frame N while the client copies and
// sends frame N+1. At most one frame is in the GPU, as before.
//
// The plug-in's C++ encoder (26.7.3/26.7.4 offsets, IDA):
//   EncodeFrame    0xB280  builds the frame record (a __block stack variable),
//                          pushes the frame's pts into the deque at +0xABA90
//                          (popped by the worker when it emits a frame, so the
//                          worker must be idle here), then:
//     plain path   pushes the record into the deque at +0xABAE8, dispatches
//                  the worker (block sub_C79B: pops one record once the deque
//                  holds the reorder depth and encodes it) and waits.
//     stats path   (flag byte +0xABB28 or dword +0xABAD0 set at session start,
//                  taken by vtenc and OBS): dispatches the frame statistics
//                  block (sub_C647, Metal, writes into the record) and the
//                  worker together on the concurrent queue, waits for both,
//                  then pushes the record.
//   CompleteFrames 0xB5BE  drains the deque on the calling thread.
//   destructor     0xBDD6  frees what the worker uses.
//   group +0xABB18, queue +0xABB20 ("Main Concurrent Task Queue").
// Patched:
//   entry waits    CompleteFrames and the destructor first wait for the group
//                  (the frame the last EncodeFrame handed over); EncodeFrame
//                  too on the plain path.
//   0xB2AA         the pts push: stays here on the plain path; on the stats
//                  path it moves after the wait, so the statistics of frame N
//                  are computed while the worker still encodes the frame
//                  before, as in the original.
//   0xB437         stats path: no worker dispatch before the wait.
//   0xB4F7         the wait. Plain path: nothing (return). Stats path: wait
//                  for the statistics block and the worker, push the pts and
//                  the record (the original code at 0xB51C), dispatch the
//                  worker (the original code at 0xB4B1), return.
// What the stats path still does before its wait while the worker runs: the
// stack record, the frame counter (+0xABA18, read by the worker only in
// sub_800C, a statistics report when +0xABA04 == 1) and the frame rate float
// (+0xABA0C); the original also ran the statistics block beside the worker.
// With the record pushed before the worker runs, the worker pops a frame one
// call earlier than before but with the same statistics available (those of
// every record in the deque); the plain path already worked that way.
// The deque push is a plain memcpy of a 240-byte record whose CVPixelBuffer
// and output block were retained before it (the byref dispose helper is
// empty), so returning early frees nothing the worker still needs.
enum { kAsyncSites = 6, kAsyncMaxSite = 19, kAsyncCaveLen = 384 };
enum { kAsyncPushLen = 77, kAsyncDispLen = 70 };

typedef struct {
  uint32_t off;  // in the image (vmaddr space, the image starts at 0)
  uint8_t len;
  uint8_t orig[kAsyncMaxSite];
} AsyncSite;

// site order
enum {
  kAsyncEncEntry,
  kAsyncStatsSkip,
  kAsyncWait,
  kAsyncCompleteEntry,
  kAsyncDtorEntry,
  kAsyncPts
};

typedef struct {
  const char* macos;
  const char* uuid;
  AsyncSite site[kAsyncSites];
  uint32_t pushOff;  // 0xB51C: the stats path's record push (copied)
  uint8_t push[kAsyncPushLen];
  uint32_t dispOff;  // 0xB4B1: the worker dispatch (copied)
  uint8_t disp[kAsyncDispLen];
  uint32_t fastExit;  // 0xB569: EncodeFrame's dispose-and-return
} AsyncBuild;

const AsyncBuild* async_build(const char* uuid);  // NULL if not validated

// image: where the plug-in is loaded (its slide + 0); cave: kAsyncCaveLen
// bytes of executable memory within +-2 GB of it. Fills the cave's bytes and
// the bytes for each site (site[k].len of them). false if a displacement does
// not fit in 32 bits. The caller checks that the image holds site[k].orig,
// push and disp before writing anything.
bool async_make(const AsyncBuild* b, uint64_t image, uint64_t cave,
                uint8_t outCave[kAsyncCaveLen],
                uint8_t outSite[kAsyncSites][kAsyncMaxSite]);

// ---- controls: HEVC intra refresh (off unless --encode-controls) ----
// AppleGVAHEVCEncoder's VT property setter accepts three private keys and
// stores the values in an allocated cave. A wrapper around the plug-in's
// sub_A532 (the FFmpeg/VA config serializer) adds the intra refresh struct to
// the encoder configuration id 3 request; the driver then sends VCN packet 0x10
// (intra refresh) with the mode, offset and region size.
enum {
  kControlsBuildCount = 6,
  kControlsCodeLen = 0x2E4,  // code page: setter stub, wrapper, original copy
  kControlsDataOff = 0x1000, // data page: keys + values + CFStrings
  kControlsDataLen = 0x1000,
  kControlsWrapperOff = 0x180
};
typedef struct {
  const char* macos;
  const char* uuid;
  uint32_t setterOff;     // the property setter entry
  uint32_t setupOff;      // sub_A532 (config serializer)
  uint32_t gotEqual;      // GOT slots of the plug-in
  uint32_t gotNumGet;
  uint32_t gotStrCreate;
} ControlsBuild;
const ControlsBuild* controls_build(const char* uuid);
const ControlsBuild* controls_build_at(size_t i);
// Checks that the image has the original setter and sub_A532 bytes at the
// table offsets. false and *why on a mismatch.
bool controls_check(const ControlsBuild* b, const uint8_t* image, size_t size,
                    char* why, size_t whyLen);
// Fills the two cave pages. false if a 32-bit branch does not fit.
bool controls_make(const ControlsBuild* b, uint64_t image, uint64_t cave,
                   uint8_t outCode[kControlsCodeLen],
                   uint8_t outData[kControlsDataLen]);

// ---- llrc: low-latency H.264 for chosen apps (off unless --llrc) ----
// Two halves that work together, for the apps on the list only:
//   client  in each process of such an app: VideoToolbox and VideoProcessing
//           (dyld shared cache) ignore EnableLowLatencyRateControl in the
//           encoder specification, so the app gets the plain hardware encoder
//           (h264.gva) instead of -12902 and its software fallback. The flag
//           then follows RequiredLowLatency only, as on other Macs.
//   service in the VTEncoderXPCService that serves such an app: AppleGVA and
//           AMDRadeonVADriver2 (dyld shared cache) hand the session's target
//           bitrate and frame rate to the VCN firmware's own rate control
//           (CBR, a VBV of one frame, QP 10..51, HRD on, filler off) instead
//           of rate control "none", and send the rate control setup again when
//           the target changes. Two caves in header slack, one 5-byte jump and
//           one vtable slot.
// Validated builds: macOS 14.8.9/14.8.10, 15.8.2 to 15.8.5, 26.7.3, 26.7.4 and
// 26.7.5 (all four images must match).
enum { kLlrcImages = 4 };  // VideoToolbox, VideoProcessing, AppleGVA, driver
extern const char* const kLlrcImage[kLlrcImages];
enum { kLlrcClientSites = 2, kLlrcFindLen = 24, kLlrcTgtLen = 5 };
typedef struct {
  uint8_t find[kLlrcFindLen];  // must occur once in the image's __text
  uint8_t off;                 // the two bytes written: find[off], find[off+1]
  uint8_t repl[2];             // a short jmp (EB xx)
  uint8_t tgtDist;             // where that jump lands, from find[0]
  uint8_t tgt[kLlrcTgtLen];    // the bytes there (checked)
} LlrcClientSite;
enum {
  kLlrcFillLen = 33,   // AppleGVA's "fill RC config" function, whole
  kLlrcJumpLen = 5,    // jmp rel32 written at its entry
  kLlrcSetupLen = 27,  // start of the driver's setupHwRateControlParam
  kLlrcCaveALen = 138,
  kLlrcCaveBLen = 74,
  kLlrcSlotOff = 0xA0,  // vtable slot replaced (setupHwRateControlParam)
  kLlrcScpOff = 0x18    // vtable slot checked (SetConfigParam)
};
typedef struct {
  const char* macos;
  const char* uuid[kLlrcImages];
  LlrcClientSite client[kLlrcClientSites];  // VideoToolbox, VideoProcessing
  // AppleGVA
  uint64_t fillVm;  // the fill function (unslid), where fill[] must be found
  uint8_t fill[kLlrcFillLen];
  uint64_t callVm;        // its only caller, call qword ptr [rbx+118h]
  uint64_t ownerVt;       // vtable of the encoder class cave A works for
  const char* ownerName;  // that class's type name (checked)
  int32_t ownerOff;       // the builder (rbx) minus that encoder object
  uint32_t caveA;         // cave A: header slack, offset in AppleGVA's __TEXT
  // AMDRadeonVADriver2
  uint64_t setupVm;  // AVDUveAvcDataProcessor::setupHwRateControlParam
  uint8_t setup[kLlrcSetupLen];
  uint64_t vtVm;   // AVDVcn3AvcEncDataProcessor's vtable
  uint64_t scpVm;  // its SetConfigParam (slot +0x18, checked)
  uint32_t caveB;  // cave B: header slack, offset in the driver's __TEXT
} LlrcBuild;
// The first entry with these four UUIDs, or the next one past `after`; NULL
// when there is none. A macOS update can leave the four images as they were and
// still place one somewhere else in the cache, which changes the distances to
// its data and so its bytes: then the same UUIDs have one entry per place, and
// llrc_locate says which one it is.
const LlrcBuild* llrc_build(const char* const uuid[kLlrcImages],
                            const LlrcBuild* after);
const LlrcBuild* llrc_build_at(size_t i);  // the table, for the tests
// Reads `len` bytes at address `addr` of this process (the shared cache maps
// every image at the same address in every process); NULL if not readable.
typedef const uint8_t* (*LlrcMap)(void* ctx, uint64_t addr, size_t len);
// What llrc_locate found: the slid addresses of every piece.
typedef struct {
  uint64_t client[kLlrcClientSites];  // first byte of each client find
  uint64_t fill, caveA, setup, caveB, slot, scpSlot;
  uint64_t slide;
} LlrcSites;
// img[k]: address of image k's mach header; slide: the cache's slide. Checks
// every UUID, finds each pattern exactly once in its __text (and where the
// table says), checks the jump targets, the only caller of the fill function,
// the encoder class name, both vtable slots and that both caves fall in
// zero-filled header slack. NULL and *why on any mismatch.
const LlrcBuild* llrc_locate(const LlrcBuild* b,
                             const uint64_t img[kLlrcImages], uint64_t slide,
                             LlrcMap map, void* ctx, LlrcSites* out, char* why,
                             size_t whyLen);
// A client site from the bytes read at it and at its jump target: 0 original,
// 1 patched, -1 anything else.
int llrc_client_state(const LlrcClientSite* s, const uint8_t cur[kLlrcFindLen],
                      const uint8_t tgt[kLlrcTgtLen]);
// The bytes written for the service half. false if a jump does not fit.
void llrc_cave_a(const LlrcBuild* b, uint64_t slide,
                 uint8_t out[kLlrcCaveALen]);
bool llrc_cave_b(uint64_t caveB, uint64_t setup, uint8_t out[kLlrcCaveBLen]);
bool llrc_jump(uint64_t from, uint64_t to, uint8_t out[kLlrcJumpLen]);

// The apps llrc acts on. An app is a code-signing identifier: its processes are
// the ones signed with that identifier or one that starts with it plus a dot
// (com.google.Chrome: also com.google.Chrome.helper and
// com.google.Chrome.helper.renderer), with a valid signature and, for the
// built-in names, the vendor's Team ID.
typedef struct {
  const char* name;  // what --llrc=... and status call it
  const char* team;  // required Team ID; NULL: any valid signature
  const char* id;    // signing identifier of the app
} LlrcApp;
#define kLlrcDefaultApps "chrome,discord,whatsapp"
enum { kLlrcMaxApps = 16, kLlrcMaxId = 128 };
typedef struct {
  int n;
  LlrcApp app[kLlrcMaxApps];
  char store[kLlrcMaxApps][kLlrcMaxId];
} LlrcAppList;
const LlrcApp* llrc_known_app(const char* name);  // chrome, discord, whatsapp
// list: names (chrome, discord, whatsapp) or signing identifiers (letters,
// digits, '.', '-', '_', at least one dot; not com.apple or com.apple.*),
// separated by commas. 0 on success; -1 and *why otherwise.
int llrc_parse_apps(const char* list, LlrcAppList* out, char* why,
                    size_t whyLen);
// The app a process signed with (id, team) belongs to, or NULL.
const LlrcApp* llrc_match(const LlrcAppList* l, const char* id,
                          const char* team);
