// llrc_test.c - host-only checks of the "llrc" tables and code (low-latency
// H.264 for chosen apps). Touches no GPU and no other process:
//   1. table: sizes, the shape of each client site (a rip-relative lea, a jz
//      and the jmp that replaces it, where it lands), the fill function and
//      setupHwRateControlParam patterns, both caves fit the header slack of
//      26.7.3; llrc_build wants all four UUIDs;
//   2. bytes: cave A carries the owner offset and vtable bits, cave B and the
//      entry jump their rel32; a client site reads back as original, patched,
//      or (any other single byte) other;
//   3. code, on this CPU: cave A against Apple's own fill function (from the
//      table): with no CBR request (another encoder class, a target or frame
//      rate out of range) the output is the same, field for field; with one,
//      the CBR fields are set and nothing else; cave B with a recorder in
//      place of setupHwRateControlParam: no CBR request, the call goes through
//      untouched and nothing is written; with one, QP and filler are set and,
//      for a new target only, the "done" argument and the "packets sent" flag
//      are cleared;
//   4. this Mac: when its dyld shared cache holds the validated build,
//      llrc_locate (the service's own lookup) finds every piece once and where
//      IDA has it, the VideoToolbox site loads
//      kVTVideoEncoderSpecification_EnableLowLatencyRateControl, exactly one
//      lea in AppleGVA takes the fill function's address, and the lookup
//      refuses a changed byte in each pattern, jump target, vtable slot,
//      header slack, class name or UUID, and a second copy of a pattern;
//   5. the app list: names, identifiers, what is refused, and matching.
#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <mach-o/loader.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <math.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <uuid/uuid.h>

#include "../tool/patches.h"

extern void run_llrc(void* entry, uint64_t regs[6]);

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

// Where the pieces are in each build (unslid; checked against the extracted
// images of all the stable builds), and the header slack there. Keyed by the
// name of the table's entry: 26.7.4 and 26.7.5 hold the same images at other
// addresses.
typedef struct {
  const char* macos;
  uint64_t client[kLlrcClientSites];
  uint32_t textA, textB;  // __text's offset in AppleGVA's / the driver's __TEXT
} Where;
static const Where kWheres[] = {
    {"14.8.9 (23J631), 14.8.10 (23J643)",
     {0x7FF80F8CFEF0, 0x7FF90A3035AD},
     0x1910,
     0x1390},
    {"15.8.4 / 15.8.5 (24H326 / 24H350)",
     {0x7FF812CE0B95, 0x7FF90E435538},
     0xF40,
     0x9E0},
    {"15.8.2 / 15.8.3 (24H232 / 24H241)",
     {0x7FF812CD5B95, 0x7FF90E423538},
     0xF40,
     0x9E0},
    {"26.7.3 (25G342)", {0x7FF8158438D4, 0x7FF912F7F985}, 0xF40, 0x9E0},
    {"26.7.4 (25G422)", {0x7FF8158448D4, 0x7FF912F87985}, 0xF40, 0x9E0},
    {"26.7.4 (25G429)", {0x7FF8158468D4, 0x7FF912F89985}, 0xF40, 0x9E0},
    {"26.7.5 (25G450)", {0x7FF8158478D4, 0x7FF912F89985}, 0xF40, 0x9E0},
};
static const Where* where_for(const LlrcBuild* b) {
  for (size_t i = 0; i < sizeof(kWheres) / sizeof(kWheres[0]); i++)
    if (!strcmp(kWheres[i].macos, b->macos)) return &kWheres[i];
  return NULL;
}

// ---- 1, 2: table and bytes ----

static void test_table(const LlrcBuild* b) {
  const Where* w = where_for(b);
  CHECK(w != NULL, "%s: no site addresses for this build", b->macos);
  if (!w) return;
  for (int k = 0; k < kLlrcClientSites; k++) {
    const LlrcClientSite* s = &b->client[k];
    CHECK(s->off + 2 <= kLlrcFindLen && s->repl[0] == 0xeb &&
              s->off + 2 + s->repl[1] == s->tgtDist &&
              s->tgtDist >= kLlrcFindLen,
          "client site %d: the jmp does not land past the pattern", k);
  }
  const uint8_t* f = b->client[0].find + b->client[0].off;
  CHECK(f[0] == 0x48 && f[1] == 0x8d && f[2] == 0x05,
        "VideoToolbox site is not lea rax, [rip+X]");
  f = b->client[1].find + b->client[1].off;
  CHECK(f[0] == 0x74 && f[1] == b->client[1].repl[1],
        "VideoProcessing site is not the jz the jmp replaces");
  CHECK(b->fill[0] == 0x55 && b->fill[kLlrcFillLen - 1] == 0xc3 &&
            b->fill[kLlrcFillLen - 2] == 0x5d,
        "the fill pattern is not a whole function (push rbp .. pop rbp; ret)");
  CHECK(b->setup[0] == 0x55,
        "setupHwRateControlParam does not start with push rbp");
  CHECK(b->ownerOff < 0 && b->ownerName && b->ownerName[0],
        "bad owner class entry");
  CHECK(b->caveA + kLlrcCaveALen <= w->textA &&
            b->caveB + kLlrcCaveBLen <= w->textB,
        "a cave runs into __text (A ends at 0x%x of 0x%x, B at 0x%x of 0x%x)",
        b->caveA + kLlrcCaveALen, w->textA, b->caveB + kLlrcCaveBLen, w->textB);
  // llrc_build: all four UUIDs or nothing
  const char* u[kLlrcImages];
  for (int k = 0; k < kLlrcImages; k++) u[k] = b->uuid[k];
  const LlrcBuild* found = llrc_build(u, NULL);
  while (found && found != b) found = llrc_build(u, found);
  CHECK(found == b, "llrc_build does not find %s", b->macos);
  char other[40];
  for (int k = 0; k < kLlrcImages; k++) {
    snprintf(other, sizeof(other), "%s", b->uuid[k]);
    other[0] = other[0] == '0' ? '1' : '0';
    u[k] = other;
    CHECK(!llrc_build(u, NULL), "llrc_build takes a changed UUID %d", k);
    u[k] = NULL;
    CHECK(!llrc_build(u, NULL), "llrc_build takes a missing UUID %d", k);
    u[k] = b->uuid[k];
  }
  printf(
      "table: %s, caves %d and %d bytes, client jumps land at +0x%x, +0x%x\n",
      b->macos, kLlrcCaveALen, kLlrcCaveBLen, b->client[0].tgtDist,
      b->client[1].tgtDist);
}

static void test_bytes(const LlrcBuild* b) {
  const uint64_t slide = 0x12547000;
  uint8_t a[kLlrcCaveALen], bb[kLlrcCaveBLen], j[kLlrcJumpLen];
  llrc_cave_a(b, slide, a);
  int32_t off;
  uint32_t vt;
  memcpy(&off, a + 0x1d, 4);
  memcpy(&vt, a + 0x21, 4);
  CHECK(a[0x1b] == 0x81 && a[0x1c] == 0xbb && off == b->ownerOff &&
            vt == (uint32_t)(b->ownerVt + slide),
        "cave A: the owner compare is not cmp dword [rbx%+d], 0x%08x",
        b->ownerOff, (uint32_t)(b->ownerVt + slide));
  CHECK(!memcmp(a, b->fill + 4, kLlrcFillLen - 4 - 2),
        "cave A does not start with the fill function's body");
  CHECK(a[kLlrcCaveALen - 1] == 0xc3, "cave A does not end with ret");
  uint64_t cb = 0x7ffb23047968, setup = 0x7ffb2308e956;
  CHECK(llrc_cave_b(cb, setup, bb), "cave B: tail jump out of range");
  int32_t rel;
  memcpy(&rel, bb + kLlrcCaveBLen - 4, 4);
  CHECK(bb[kLlrcCaveBLen - 5] == 0xe9 && cb + kLlrcCaveBLen + rel == setup,
        "cave B's tail jump does not reach setupHwRateControlParam");
  CHECK(!llrc_cave_b(cb, cb + 0x100000000ull, bb),
        "cave B: 4 GB away accepted");
  CHECK(llrc_jump(0x7ffa1eb70b44, 0x7ffa1eac3eb0, j) && j[0] == 0xe9,
        "entry jump not built");
  memcpy(&rel, j + 1, 4);
  CHECK(0x7ffa1eb70b44 + 5 + rel == 0x7ffa1eac3eb0, "entry jump misses cave A");
  CHECK(!llrc_jump(0x7ffa1eb70b44, 0x7ffa1eb70b44 + 0x90000000ull, j),
        "entry jump: 2.25 GB away accepted");

  int other = 0, tried = 0;
  for (int k = 0; k < kLlrcClientSites; k++) {
    const LlrcClientSite* s = &b->client[k];
    uint8_t cur[kLlrcFindLen], tgt[kLlrcTgtLen];
    memcpy(cur, s->find, kLlrcFindLen);
    memcpy(tgt, s->tgt, kLlrcTgtLen);
    CHECK(llrc_client_state(s, cur, tgt) == 0, "client %d: original not seen",
          k);
    memcpy(cur + s->off, s->repl, 2);
    CHECK(llrc_client_state(s, cur, tgt) == 1, "client %d: patched not seen",
          k);
    for (int base = 0; base < 2; base++)
      for (int i = 0; i < kLlrcFindLen; i++) {
        memcpy(cur, s->find, kLlrcFindLen);
        if (base) memcpy(cur + s->off, s->repl, 2);
        cur[i] ^= 0x10;
        tried++;
        other += llrc_client_state(s, cur, tgt) == -1;
      }
    memcpy(cur, s->find, kLlrcFindLen);
    for (int i = 0; i < kLlrcTgtLen; i++) {
      memcpy(tgt, s->tgt, kLlrcTgtLen);
      tgt[i] ^= 1;
      tried++;
      other += llrc_client_state(s, cur, tgt) == -1;
    }
  }
  CHECK(other == tried, "%d of %d altered client sites seen as other", other,
        tried);
  printf(
      "bytes: caves and jumps built; %d of %d altered client sites left "
      "alone\n",
      other, tried);
}

// ---- 3: code ----

enum { kBuilderAt = 0x1f0000, kBuilderBuf = 0x200000 };
typedef struct {
  uint32_t bits;
  float fps;
  bool owner;  // the object is the class cave A works for
} FillIn;

// Runs `code` as the fill callback: rdi = cfg, rsi = frame info (QP at +8),
// edx, ecx, rbx = the builder.
static void run_fill(void* code, uint8_t* builder, const FillIn* in,
                     uint32_t cfg[32], uint64_t vt) {
  uint64_t v = in->owner ? vt : vt ^ 0x10;
  memcpy(builder + (int64_t)llrc_build_at(0)->ownerOff, &v, 8);
  memcpy(builder - 0x16c, &in->bits, 4);
  memcpy(builder - 0x168, &in->fps, 4);
  uint32_t fi[4] = {0, 0, 27, 0};  // frame QP 27
  for (int i = 0; i < 32; i++) cfg[i] = 0xa5a5a5a5;
  uint64_t regs[6] = {(uint64_t)cfg, (uint64_t)fi, 7, 3, (uint64_t)builder, 0};
  run_llrc(code, regs);
}

static void test_cave_a(const LlrcBuild* b) {
  uint8_t* page = mmap(NULL, 0x1000, PROT_READ | PROT_WRITE | PROT_EXEC,
                       MAP_ANON | MAP_PRIVATE, -1, 0);
  uint8_t* buf = calloc(1, kBuilderBuf);
  CHECK(page != MAP_FAILED && buf, "no memory for the code test");
  if (page == MAP_FAILED || !buf) return;
  const uint64_t slide = 0x12547000, vt = b->ownerVt + slide;
  uint8_t* orig = page;          // Apple's fill function, from the table
  uint8_t* cave = page + 0x100;  // cave A
  memcpy(orig, b->fill, kLlrcFillLen);
  llrc_cave_a(b, slide, cave);
  uint8_t* builder = buf + kBuilderAt;
  static const struct {
    uint32_t bits;
    float fps;
    bool owner;
    int wantFps;  // 0: no CBR request
  } cases[] = {
      {4000000, 30.0f, true, 30},    {2000000, 29.97f, true, 30},
      {6000000, 59.94f, true, 60},   {10000, 30.0f, true, 30},
      {1000000000, 30.0f, true, 30}, {500000, 240.4f, true, 240},
      {300000, 15.0f, true, 15},     {800000, 1.0f, true, 1},
      {9999, 30.0f, true, 0},        {1000000001, 30.0f, true, 0},
      {4000000, 0.5f, true, 0},      {4000000, 241.0f, true, 0},
      {4000000, 0.0f, true, 0},      {4000000, NAN, true, 0},
      {4000000, 30.0f, false, 0},    {0, 0.0f, false, 0},
  };
  int ok = 0;
  for (size_t c = 0; c < sizeof(cases) / sizeof(cases[0]); c++) {
    FillIn in = {cases[c].bits, cases[c].fps, cases[c].owner};
    uint32_t want[32], got[32];
    run_fill(orig, builder, &in, want, vt);
    run_fill(cave, builder, &in, got, vt);
    int f = cases[c].wantFps;
    if (f) {
      uint32_t bits = cases[c].bits;
      want[0] = 1;
      want[7] = want[8] = bits;
      want[9] = (uint32_t)f;
      want[10] = 1;
      want[11] = bits / (uint32_t)f;
      want[12] = 64;
      want[18] = 10;
      want[19] = 51;
      want[23] = 1;
    }
    bool same = !memcmp(want, got, sizeof(want));
    CHECK(same,
          "cave A case %zu (%u bit/s, %.2f fps, owner %d): output differs", c,
          cases[c].bits, cases[c].fps, cases[c].owner);
    if (!same)
      for (int i = 0; i < 32; i++)
        if (want[i] != got[i])
          printf("  cfg[%d]: want 0x%x, got 0x%x\n", i, want[i], got[i]);
    ok += same;
  }
  printf(
      "cave A: %d of %zu cases as expected (no CBR request: the same output "
      "as Apple's function)\n",
      ok, sizeof(cases) / sizeof(cases[0]));
  free(buf);
  munmap(page, 0x1000);
}

// A recorder of rdi, rsi, rdx, rcx and the call count, in place of
// setupHwRateControlParam.
static uint64_t gRec[5];
static void thunk(uint8_t* p) {
  static const uint8_t body[] = {0x48, 0x89, 0x38,        // mov [rax], rdi
                                 0x48, 0x89, 0x70, 0x08,  // mov [rax+8], rsi
                                 0x48, 0x89, 0x50, 0x10,  // mov [rax+16], rdx
                                 0x48, 0x89, 0x48, 0x18,  // mov [rax+24], rcx
                                 0x48, 0xff, 0x40, 0x20,  // inc qword [rax+32]
                                 0xc3};                   // ret
  uint64_t rec = (uint64_t)gRec;
  p[0] = 0x48;
  p[1] = 0xb8;  // movabs rax, gRec
  memcpy(p + 2, &rec, 8);
  memcpy(p + 10, body, sizeof(body));
}

static void test_cave_b(void) {
  uint8_t* page = mmap(NULL, 0x1000, PROT_READ | PROT_WRITE | PROT_EXEC,
                       MAP_ANON | MAP_PRIVATE, -1, 0);
  CHECK(page != MAP_FAILED, "no memory for cave B");
  if (page == MAP_FAILED) return;
  uint8_t* cave = page;
  uint8_t* rec = page + 0x800;
  thunk(rec);
  CHECK(llrc_cave_b((uint64_t)cave, (uint64_t)rec, cave), "cave B not built");
  // the objects cave B reads: dp+0x30 -> encoder; encoder+0x458 -> AVC packet
  // store; cmd+0x20 -> GVA's per-frame block; block+0x328 -> RC config
  static uint8_t dp[0x40], enc[0x600], store[0x100], cmd[0x30], blk[0x330];
  static uint32_t cfg[32];
  uint64_t p;
  p = (uint64_t)enc, memcpy(dp + 0x30, &p, 8);
  p = (uint64_t)store, memcpy(enc + 0x458, &p, 8);
  p = (uint64_t)blk, memcpy(cmd + 0x20, &p, 8);
  p = (uint64_t)cfg, memcpy(blk + 0x328, &p, 8);
  static const struct {
    uint32_t mode, target, stored;
    bool reinit;  // a new target: full path and packets again
  } cases[] = {{0, 4000000, 0, false},
               {0, 4000000, 4000000, false},
               {1, 4000000, 4000000, false},
               {1, 2000000, 4000000, true},
               {1, 4000000, 0, true}};
  int ok = 0;
  for (size_t c = 0; c < sizeof(cases) / sizeof(cases[0]); c++) {
    memset(store, 0x5a, sizeof(store));
    memcpy(store + 0x88, &cases[c].stored, 4);
    enc[0x514] = 1;
    cfg[0] = cases[c].mode;
    cfg[7] = cases[c].target;
    uint8_t storeBefore[sizeof(store)], encBefore[sizeof(enc)];
    memcpy(storeBefore, store, sizeof(store));
    memcpy(encBefore, enc, sizeof(enc));
    memset(gRec, 0, sizeof(gRec));
    uint64_t regs[6] = {(uint64_t)dp, (uint64_t)cmd, 0x1234, 1, 0, 0};
    run_llrc(cave, regs);
    bool good = gRec[4] == 1 && gRec[0] == (uint64_t)dp &&
                gRec[1] == (uint64_t)cmd && gRec[2] == 0x1234;
    if (!cases[c].mode) {
      good = good && gRec[3] == 1 &&
             !memcmp(store, storeBefore, sizeof(store)) &&
             !memcmp(enc, encBefore, sizeof(enc));
    } else {
      uint32_t qp, filler;
      memcpy(&qp, store + 0xa8, 4);
      memcpy(&filler, store + 0xb8, 4);
      memcpy(storeBefore + 0xa8, &qp, 4);
      memcpy(storeBefore + 0xb8, &filler, 4);
      good = good && qp == 30 && filler == 0 &&
             !memcmp(store, storeBefore, sizeof(store)) &&
             (uint32_t)gRec[3] == (cases[c].reinit ? 0u : 1u) &&
             enc[0x514] == (cases[c].reinit ? 0 : 1);
      enc[0x514] = encBefore[0x514];
      good = good && !memcmp(enc, encBefore, sizeof(enc));
    }
    CHECK(good,
          "cave B case %zu (mode %u, target %u, stored %u): calls %llu, "
          "ecx %llu",
          c, cases[c].mode, cases[c].target, cases[c].stored,
          (unsigned long long)gRec[4], (unsigned long long)gRec[3]);
    ok += good;
  }
  printf(
      "cave B: %d of %zu cases as expected (no CBR request: the call goes "
      "through and nothing is written)\n",
      ok, sizeof(cases) / sizeof(cases[0]));
  munmap(page, 0x1000);
}

// ---- 4: this Mac ----

static uint64_t cache_image(const char* path, char uuid[40],
                            uint64_t* slideOut) {
  size_t len = 0;
  const uint8_t* base = _dyld_get_shared_cache_range(&len);
  uuid_t cache;
  if (!base || !_dyld_get_shared_cache_uuid(cache)) return 0;
  uint32_t mo;
  memcpy(&mo, base + 16, 4);
  uint64_t unslid;
  memcpy(&unslid, base + mo, 8);
  *slideOut = (uint64_t)base - unslid;
  __block uint64_t at = 0;
  dyld_shared_cache_iterate_text(
      cache, ^(const struct dyld_shared_cache_dylib_text_info* i) {
        if (i->path && !strcmp(i->path, path)) {
          at = i->loadAddressUnslid;
          uuid_unparse_upper(i->dylibUuid, uuid);
        }
      });
  return at ? at + *slideOut : 0;
}

static bool readable(uint64_t addr, size_t len) {
  uint64_t a = addr, end = addr + len;
  while (a < end) {
    mach_vm_address_t r = a;
    mach_vm_size_t sz = 0;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t n = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t obj = MACH_PORT_NULL;
    if (mach_vm_region(mach_task_self(), &r, &sz, VM_REGION_BASIC_INFO_64,
                       (vm_region_info_t)&info, &n, &obj) != KERN_SUCCESS ||
        r > a || !(info.protection & VM_PROT_READ))
      return false;
    a = r + sz;
  }
  return true;
}

// The reader llrc_locate gets: this process's memory, with one byte changed
// (flip) or one pattern copied somewhere else (dup) in any range that holds
// that address. The copies are freed after each lookup.
typedef struct {
  uint64_t flip, dupTo, dupFrom;
  size_t dupLen;
  void* held[16];
  int nHeld;
} Alter;
static const uint8_t* alter_map(void* ctx, uint64_t addr, size_t len) {
  Alter* a = ctx;
  if (!readable(addr, len)) return NULL;
  bool flip = a->flip >= addr && a->flip < addr + len;
  bool dup =
      a->dupLen && a->dupTo >= addr && a->dupTo + a->dupLen <= addr + len;
  if (!flip && !dup) return (const uint8_t*)addr;
  if (a->nHeld == 16) return NULL;
  uint8_t* c = malloc(len);
  if (!c) return NULL;
  memcpy(c, (const void*)addr, len);
  if (flip) c[a->flip - addr] ^= 0x01;
  if (dup) memcpy(c + (a->dupTo - addr), (const void*)a->dupFrom, a->dupLen);
  a->held[a->nHeld++] = c;
  return c;
}
static const LlrcBuild* locate_altered(const LlrcBuild* b, const uint64_t img[],
                                       uint64_t slide, Alter* a, char* why,
                                       size_t whyLen) {
  LlrcSites s;
  a->nHeld = 0;
  const LlrcBuild* r =
      llrc_locate(b, img, slide, alter_map, a, &s, why, whyLen);
  for (int i = 0; i < a->nHeld; i++) free(a->held[i]);
  return r;
}

static void test_this_mac(void) {
  char uuid[kLlrcImages][40];
  const char* u[kLlrcImages];
  uint64_t img[kLlrcImages], slide = 0;
  for (int k = 0; k < kLlrcImages; k++) {
    uuid[k][0] = 0;
    img[k] = cache_image(kLlrcImage[k], uuid[k], &slide);
    u[k] = uuid[k];
  }
  const LlrcBuild* b = llrc_build(u, NULL);
  if (!b) {
    printf("this Mac: not the validated build (%s %s), skipped\n",
           strrchr(kLlrcImage[0], '/') + 1, uuid[0]);
    return;
  }
  Alter none = {0};
  LlrcSites s;
  char why[200] = "";
  none.nHeld = 0;
  const char* first = b->macos;
  while (b &&
         !llrc_locate(b, img, slide, alter_map, &none, &s, why, sizeof(why)))
    b = llrc_build(u, b);
  CHECK(b, "this Mac (%s): llrc_locate refused: %s", first, why);
  if (!b) return;
  const Where* w = where_for(b);
  CHECK(w != NULL, "this Mac (%s): no site addresses for this build", b->macos);
  if (!w) return;
  for (int k = 0; k < kLlrcClientSites; k++)
    CHECK(s.client[k] == w->client[k] + slide,
          "client site %d at 0x%llx, the table of sites has 0x%llx", k,
          (unsigned long long)(s.client[k] - slide),
          (unsigned long long)w->client[k]);
  CHECK(s.fill == b->fillVm + slide && s.setup == b->setupVm + slide &&
            s.slot == b->vtVm + kLlrcSlotOff + slide &&
            s.caveA == img[2] + b->caveA && s.caveB == img[3] + b->caveB,
        "the service pieces are not where IDA has them");
  // the VideoToolbox site loads the address of EnableLowLatencyRateControl
  dlopen(kLlrcImage[0], RTLD_NOW);
  void* key = dlsym(RTLD_DEFAULT,
                    "kVTVideoEncoderSpecification_EnableLowLatencyRateControl");
  const uint8_t* lea = (const uint8_t*)(s.client[0] + b->client[0].off);
  int32_t d;
  memcpy(&d, lea + 3, 4);
  CHECK(key && (uint64_t)lea + 7 + d == (uint64_t)key,
        "the VideoToolbox site does not load "
        "kVTVideoEncoderSpecification_EnableLowLatencyRateControl");
  // exactly one rip-relative lea in AppleGVA takes the fill function's
  // address (the builder setup that stores it at builder+0x118)
  const struct mach_header_64* mh = (const void*)img[2];
  const uint8_t* lc = (const uint8_t*)(mh + 1);
  uint64_t text = 0, size = 0;
  for (uint32_t i = 0; i < mh->ncmds; i++) {
    const struct load_command* c = (const void*)lc;
    if (c->cmd == LC_SEGMENT_64) {
      const struct segment_command_64* sg = (const void*)c;
      const struct section_64* sec = (const void*)(sg + 1);
      for (uint32_t j = 0; j < sg->nsects; j++)
        if (!strcmp(sec[j].sectname, "__text"))
          text = sec[j].addr + slide, size = sec[j].size;
    }
    lc += c->cmdsize;
  }
  int leas = 0;
  for (uint64_t o = 0; text && o + 7 <= size; o++) {
    const uint8_t* p = (const uint8_t*)(text + o);
    if ((p[0] == 0x48 || p[0] == 0x4c) && p[1] == 0x8d &&
        (p[2] & 0xc7) == 0x05) {
      memcpy(&d, p + 3, 4);
      leas += text + o + 7 + d == s.fill;
    }
  }
  CHECK(leas == 1, "%d leas take the fill function's address, IDA has 1", leas);
  printf(
      "this Mac (%s): every piece found once where IDA has it; client sites "
      "0x%llx, 0x%llx; fill 0x%llx (1 lea); setup 0x%llx; slot 0x%llx; "
      "caves 0x%llx, 0x%llx\n",
      b->macos, (unsigned long long)s.client[0],
      (unsigned long long)s.client[1], (unsigned long long)s.fill,
      (unsigned long long)s.setup, (unsigned long long)s.slot,
      (unsigned long long)s.caveA, (unsigned long long)s.caveB);

  // refusals: one changed byte (first, middle and last of each piece), a
  // second copy of a pattern
  struct {
    const char* what;
    uint64_t at;
    size_t len;
  } pieces[] = {
      {"VideoToolbox site", s.client[0], kLlrcFindLen},
      {"VideoToolbox jump target", s.client[0] + b->client[0].tgtDist,
       kLlrcTgtLen},
      {"VideoProcessing site", s.client[1], kLlrcFindLen},
      {"VideoProcessing jump target", s.client[1] + b->client[1].tgtDist,
       kLlrcTgtLen},
      {"fill function", s.fill, kLlrcFillLen},
      {"its caller", b->callVm + slide, 6},
      {"setupHwRateControlParam", s.setup, kLlrcSetupLen},
      {"vtable slot", s.slot, 8},
      {"SetConfigParam slot", s.scpSlot, 8},
      {"AppleGVA header slack", s.caveA, w->textA - b->caveA},
      {"driver header slack", s.caveB, w->textB - b->caveB},
  };
  int tried = 0, refused = 0;
  for (size_t p = 0; p < sizeof(pieces) / sizeof(pieces[0]); p++) {
    size_t at[3] = {0, pieces[p].len / 2, pieces[p].len - 1};
    for (int i = 0; i < 3; i++) {
      Alter a = {.flip = pieces[p].at + at[i]};
      tried++;
      bool no = !locate_altered(b, img, slide, &a, why, sizeof(why));
      refused += no;
      if (!no)
        printf("  not refused: %s byte %zu changed\n", pieces[p].what, at[i]);
    }
  }
  // the class name (through its type info) and a UUID byte
  uint64_t ti = *(const uint64_t*)(b->ownerVt + slide - 8);
  uint64_t nm = *(const uint64_t*)(ti + 8) & 0x7fffffffffffffffull;
  Alter a1 = {.flip = nm + 3};
  tried++;
  refused += !locate_altered(b, img, slide, &a1, why, sizeof(why));
  const uint8_t* lc2 =
      (const uint8_t*)((const struct mach_header_64*)img[3] + 1);
  for (uint32_t i = 0; i < ((const struct mach_header_64*)img[3])->ncmds; i++) {
    const struct load_command* c = (const void*)lc2;
    if (c->cmd == LC_UUID) {
      Alter a2 = {.flip = (uint64_t)((const struct uuid_command*)c)->uuid + 5};
      tried++;
      refused += !locate_altered(b, img, slide, &a2, why, sizeof(why)) &&
                 strstr(why, "validated");
    }
    lc2 += c->cmdsize;
  }
  // second copies, 64 bytes before the end of each __text
  struct {
    uint64_t from, textEnd;
    size_t len;
  } dups[] = {{s.client[0], 0, kLlrcFindLen},
              {s.fill, 0, kLlrcFillLen},
              {b->callVm + slide, 0, 6},
              {s.setup, 0, kLlrcSetupLen}};
  int imgOf[] = {0, 2, 2, 3};
  for (size_t i = 0; i < sizeof(dups) / sizeof(dups[0]); i++) {
    const struct mach_header_64* h = (const void*)img[imgOf[i]];
    const uint8_t* q = (const uint8_t*)(h + 1);
    uint64_t end = 0;
    for (uint32_t c2 = 0; c2 < h->ncmds; c2++) {
      const struct load_command* c = (const void*)q;
      if (c->cmd == LC_SEGMENT_64) {
        const struct segment_command_64* sg = (const void*)c;
        const struct section_64* sec = (const void*)(sg + 1);
        for (uint32_t j = 0; j < sg->nsects; j++)
          if (!strcmp(sec[j].sectname, "__text"))
            end = sec[j].addr + sec[j].size + slide;
      }
      q += c->cmdsize;
    }
    Alter a = {
        .dupTo = end - 64, .dupFrom = dups[i].from, .dupLen = dups[i].len};
    tried++;
    refused += !locate_altered(b, img, slide, &a, why, sizeof(why)) &&
               strstr(why, "2 times");
  }
  CHECK(refused == tried, "this Mac: %d of %d altered lookups refused", refused,
        tried);
  printf(
      "this Mac: %d of %d altered lookups refused (a changed byte in every "
      "piece, the class name, a UUID; a second copy of 4 patterns)\n",
      refused, tried);
}

// ---- 5: the app list ----

static void test_apps(void) {
  LlrcAppList l;
  char why[200];
  CHECK(
      llrc_parse_apps(kLlrcDefaultApps, &l, why, sizeof(why)) == 0 && l.n == 3,
      "default list: %s", why);
  for (int i = 0; i < l.n; i++)
    CHECK(l.app[i].team && strlen(l.app[i].team) == 10, "%s: no Team ID",
          l.app[i].name);
  CHECK(llrc_parse_apps("chrome,com.brave.Browser,chrome,com.google.Chrome", &l,
                        why, sizeof(why)) == 0 &&
            l.n == 2 && !strcmp(l.app[1].id, "com.brave.Browser") &&
            l.app[1].team == NULL,
        "names and identifiers mixed: %d apps (%s)", l.n, why);
  static const char* const bad[] = {
      "",
      ",",
      "chrome,",
      ",chrome",
      "chrome,,discord",
      "firefox",
      "com..x",
      "com.apple",
      "com.apple.Safari",
      "chrome,com.apple.WindowServer",
      ".com.x",
      "com.x.",
      "com/x.y",
      "com.x y",
      "com.x;rm",
      ("a."
       "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
       "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
       "a")};
  int refused = 0;
  for (size_t i = 0; i < sizeof(bad) / sizeof(bad[0]); i++)
    refused += llrc_parse_apps(bad[i], &l, why, sizeof(why)) != 0;
  char many[1024] = "";
  for (int i = 0; i <= kLlrcMaxApps; i++) {
    char one[32];
    snprintf(one, sizeof(one), "%sa.b%d", i ? "," : "", i);
    strlcat(many, one, sizeof(many));
  }
  refused += llrc_parse_apps(many, &l, why, sizeof(why)) != 0;
  size_t nBad = sizeof(bad) / sizeof(bad[0]) + 1;
  CHECK(refused == (int)nBad, "%d of %zu bad lists refused", refused, nBad);

  llrc_parse_apps("chrome,discord,com.brave.Browser", &l, why, sizeof(why));
  static const struct {
    const char *id, *team, *want;
  } m[] = {
      {"com.google.Chrome", "EQHXZ8M8AV", "chrome"},
      {"com.google.Chrome.helper", "EQHXZ8M8AV", "chrome"},
      {"com.google.Chrome.helper.renderer", "EQHXZ8M8AV", "chrome"},
      {"com.google.Chromeium", "EQHXZ8M8AV", NULL},
      {"com.google.Chrome.helper", "AAAAAAAAAA", NULL},
      {"com.google.Chrome.helper", "", NULL},
      {"com.google.Chrome.helper", NULL, NULL},
      {"com.hnc.Discord.helper.Renderer", "53Q6R32WPB", "discord"},
      {"com.brave.Browser.helper", "", "com.brave.Browser"},
      {"com.brave.Browser", "KL8N8XSYF4", "com.brave.Browser"},
      {"com.brave.BrowserX", "", NULL},
      {"com.apple.coremedia.videoencoder", "", NULL},
      {NULL, NULL, NULL},
  };
  int ok = 0;
  for (size_t i = 0; i < sizeof(m) / sizeof(m[0]); i++) {
    const LlrcApp* a = llrc_match(&l, m[i].id, m[i].team);
    bool good = m[i].want ? a && !strcmp(a->name, m[i].want) : a == NULL;
    CHECK(good, "match %s / %s: %s", m[i].id ? m[i].id : "(none)",
          m[i].team ? m[i].team : "(none)", a ? a->name : "no app");
    ok += good;
  }
  printf(
      "apps: default %s; %d of %zu bad lists refused; %d of %zu matches "
      "right\n",
      kLlrcDefaultApps, refused, nBad, ok, sizeof(m) / sizeof(m[0]));
}

int main(void) {
  const LlrcBuild* b;
  for (size_t i = 0; (b = llrc_build_at(i)); i++) {
    test_table(b);
    test_bytes(b);
    test_cave_a(b);
  }
  test_cave_b();
  test_this_mac();
  test_apps();
  printf("llrc_test: %d failures\n", gFails);
  return gFails ? 1 : 0;
}
