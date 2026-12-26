//
//  recover_test - host checks of the recovery of a hung video engine
//  (kext/recover_logic.hpp) and of what keeps it from hanging
//  (kext/power_logic.hpp). No kext is loaded and no card is touched.
//
//    recover_test                      on a made-up driver, with the order of
//                                      calls of Apple's
//    recover_test <AMDRadeonX6000HWLibs or AMDRadeonX6800HWLibs>
//                 <AMDRadeonX6000>     on Apple's own functions, out of the KDK
//
//  What is made up in both is the card: its registers, the rings, power gating,
//  the pause of the encode rings, and an engine that runs the frames it finds
//  in the rings and hangs on a bad one until its power goes. So a queue that is
//  not started, a ring position that is off, or work that nobody sends again,
//  shows as a frame that does not run, or one that runs twice. The accelerator
//  over it numbers the jobs of each channel and waits for the number of the last
//  one, as Apple's does: a job that nobody finishes is one it waits for.
//
#include <fcntl.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <mach-o/reloc.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <string>
#include <vector>

#include "../kext/power_logic.hpp"
#include "../kext/recover_logic.hpp"

using namespace vcnrecover;

static int fails = 0;
static std::string about;
#define CHECK(cond, text)                                              \
  do {                                                                 \
    bool ok_ = (cond);                                                 \
    if (!ok_) fails++;                                                 \
    printf("%s %s: %s\n", ok_ ? "ok  " : "FAIL", about.c_str(), text); \
  } while (0)

// ---- the card ----
constexpr uint32_t kPowerConfig = 0, kPowerStatus = 1, kStatus = 4, kPause = 20;
constexpr uint32_t kDecodeRptr = 736, kDecodeWptr = 737;
constexpr uint32_t kGated = 0x2A2AAAAA;
constexpr uint32_t kHeld = 0x80000000;  // in kStatus: it takes nothing
struct Rings {
  uint32_t rptr, wptr, size;
};
// by queue type: 1 decode, 3 to 5 encode
constexpr Rings kRings[kQueues + 1]{{},
                                    {kDecodeRptr, kDecodeWptr, 0},
                                    {},
                                    {173, 174, 172},
                                    {178, 179, 177},
                                    {183, 184, 182}};
constexpr uint32_t kFrameBytes = 64, kFrames = 8;
constexpr uint32_t kBad = 1000000;  // a frame that hangs the engine

struct Card {
  uint32_t reg[2048]{};
  uint32_t indirect = 1;
  bool booted = false, hung = false;
  bool keepsRings = true;  // whether the ring registers outlive the power
  bool dead = false;       // the firmware does not load any more
  int powerCuts = 0, waitedMs = 0;
  // What the reports of 23 December show, or need to have happened: `runsOld`,
  // the engine takes what is between the pointers of the decode ring as soon as
  // it may, and hangs on a job that it ran already, whose memory was given
  // back; and when it is let go it leaves its own pointer in the shared copy.
  // `restless`, it does not rest the next time it is let go. `deaf`, how many
  // times it does not give the pause.
  // `takesCopy`, when it is let go it takes the write pointer from the copy.
  bool runsOld = false, takesCopy = false, restless = false;
  int deaf = 0, faults = 0;
  alignas(8) uint8_t shared[256]{};
  uint8_t ring[kQueues + 1][kFrameBytes * kFrames]{};
  std::vector<uint32_t> ran;

  uint32_t read(uint32_t r) const {
    if (r == kStatus)
      return (reg[r] & ~3u) | (hung || (reg[kPause] & 8) != 0 ? 2 : 1);
    return reg[r];
  }
  void write(uint32_t r, uint32_t v) {
    bool given = (reg[kPause] & 8) != 0;
    reg[r] = v;
    if (r == kPause) {
      bool gives = (v & 4) != 0 && booted && !hung;
      if (gives && !given && deaf > 0) {
        deaf--;
        gives = false;
      }
      reg[r] = gives ? v | 8 : v & ~8u;
      if (given && !gives) {
        if (runsOld) memcpy(shared + 48, &reg[kDecodeRptr], 4);
        if (takesCopy) {
          memcpy(&reg[kDecodeWptr], shared + 52, 4);
          reg[kDecodeWptr] &= ~kHeld;
          takeOld();
        }
        if (restless) hung = true;
        restless = false;
      }
    }
    if (r == kDecodeRptr || r == kDecodeWptr || r == kStatus) takeOld();
    if (r == kPowerConfig && v == kGated) {
      reg[kPowerStatus] = v;
      booted = hung = false;
      reg[kPause] = 0;
      powerCuts++;
      if (!keepsRings)
        for (uint32_t i = 170; i < 185; i++) reg[i] = 0;
    }
  }
  void takeOld() {
    if (!runsOld || !booted || (reg[kStatus] & kHeld) != 0) return;
    while (!hung && reg[kDecodeRptr] != reg[kDecodeWptr]) {
      uint32_t id = 0, at = reg[kDecodeRptr];
      memcpy(&id, ring[1] + at * 4, 4);
      if (id != 0 && std::find(ran.begin(), ran.end(), id) == ran.end()) return;
      if (id != 0) {
        hung = true;
        faults++;
        return;
      }
      reg[kDecodeRptr] = (at + kFrameBytes / 4) % (kFrameBytes / 4 * kFrames);
    }
  }
  // Runs what is in the rings, as the firmware would.
  void run() {
    for (uint32_t type = 1; type <= kQueues; type++) {
      const Rings& r = kRings[type];
      if (r.wptr == 0 || (type != 1 && (reg[kPause] & 8) == 0)) continue;
      while (booted && !hung && reg[r.rptr] != reg[r.wptr]) {
        uint32_t id;
        memcpy(&id, ring[type] + reg[r.rptr] * 4, 4);
        if (id >= kBad) {
          hung = true;
          return;
        }
        ran.push_back(id);
        reg[r.rptr] =
            (reg[r.rptr] + kFrameBytes / 4) % (kFrameBytes / 4 * kFrames);
        if (type == 1) memcpy(shared + 48, &reg[r.rptr], 4);
      }
    }
  }
};

// ---- what the driver calls ----
static uint32_t readRegister(Card* c, uint32_t r, uint32_t) {
  return c->read(r);
}
static void writeRegister(Card* c, uint32_t r, uint32_t v, uint32_t) {
  c->write(r, v);
}
static uint32_t readIndirect(Card* c, uint32_t, uint32_t) {
  return c->indirect;
}
static void writeIndirect(Card* c, uint32_t, uint32_t v, uint32_t) {
  c->indirect = v;
}
static void flush(Card*) {}
static uint32_t firmwareStatus(Card*, uint32_t, uint8_t* out) {
  out[0] = 1;
  return 0;
}
static uint32_t submitSram(Card* c, void*) {
  if (c->dead) return 1;
  c->booted = true;
  return 0;
}
struct Zero {
  void* p;
  uint32_t n;
};
static uint32_t zeroMemory(Card*, Zero* z) {
  memset(z->p, 0, z->n);
  return 0;
}
struct Wait {
  bool (*done)(void*);
  void* arg;
  uint32_t ms;
};
static uint32_t waitFor(Card* c, Wait* w) {
  if (w->done(w->arg)) return 0;
  c->waitedMs += static_cast<int>(w->ms);
  return 1;
}

// ---- the made-up driver: Apple's calls, in Apple's order ----
namespace model {
static Card* cardOf(void* ctx) { return rd<Card*>(rd<void*>(ctx, 0), 8); }
static void* engineOf(void* ctx) { return rd<void*>(ctx, kCtxEngine); }
static uint32_t flagsOf(void* p) { return rd<uint32_t>(p, 0); }
static bool gone(void* ctx, uint32_t r, uint32_t want, uint32_t mask) {
  Card* c = cardOf(ctx);
  if ((c->read(r) & mask) == want) return false;
  c->waitedMs += 5000;
  return true;
}
static uint32_t initialize(void* ctx) {
  Card* c = cardOf(ctx);
  c->write(kPowerConfig, kGated);
  gone(ctx, kPowerStatus, kGated, 0x3F3FFFFF);
  return c->dead ? 1 : (c->booted = true, 0);
}
static uint32_t uninitialize(void* ctx) {
  if ((flagsOf(engineOf(ctx)) & kEngineForced) == 0 &&
      (gone(ctx, kStatus, 1, 3) || gone(ctx, kStatus, 1, 3)))
    return 1;
  return 0;
}
static size_t pausedAt = 0;  // where the engine keeps what the driver believes
static uint32_t pauseDpg(void* ctx) {
  void* m = rd<void*>(ctx, kCtxManager);
  uint32_t want = 0;
  for (size_t i = 0; i < kQueues; i++) {
    void* q = rd<void*>(m, kManagerQueues + 8 * i);
    if (q != nullptr && (flagsOf(q) & 1) && rd<uint32_t>(q, kQueueType) >= 3)
      want = 1;
  }
  if (rd<uint32_t>(engineOf(ctx), pausedAt) == want) return 0;
  Card* c = cardOf(ctx);
  if (want == 0) {
    c->write(kPause, 0);
  } else if (!gone(ctx, kStatus, 1, 3)) {
    c->write(kPause, 4);
    gone(ctx, kPause, 8, 8);
    c->write(kDecodeRptr, rd<uint32_t>(c->shared, 48) & 0x7FFFFFFF);
    c->write(kDecodeWptr, rd<uint32_t>(c->shared, 52) & 0x7FFFFFFF);
  }
  wr<uint32_t>(engineOf(ctx), pausedAt, want);
  return 0;
}
// The engine's own functions: the ones above, or the hooks over them.
static Fn off = uninitialize, pauseNow = pauseDpg;
static uint32_t readBlock(void* ctx, uint32_t, uint32_t r) {
  return cardOf(ctx)->read(r);
}
static uint32_t writeBlock(void* ctx, uint32_t, uint32_t r, uint32_t v) {
  cardOf(ctx)->write(r, v);
  return 0;
}
static const Rings& ringOf(void* q) { return kRings[rd<uint32_t>(q, 16)]; }
static uint32_t decodeInitRing(void* q) {
  Card* c = cardOf(rd<void*>(q, kQueueCtx));
  wr<uint32_t>(q, kQueueFrame, 0);
  c->write(kStatus, c->read(kStatus) | kHeld);
  c->write(kDecodeRptr, 0);
  c->write(kDecodeWptr, 0);
  wr<uint64_t>(c->shared, 48, 0);
  c->write(kStatus, c->read(kStatus) & ~kHeld);
  return 0;
}
static uint32_t encodeInitRing(void* q) {
  Card* c = cardOf(rd<void*>(q, kQueueCtx));
  if (c->read(ringOf(q).size) == 0) wr<uint32_t>(q, kQueueFrame, 0);
  c->write(ringOf(q).size, kFrameBytes * kFrames / 4);
  c->write(ringOf(q).rptr, 0);
  c->write(ringOf(q).wptr, 0);
  return 0;
}
static uint32_t decodeResetRing(void* q) {
  wr<uint64_t>(cardOf(rd<void*>(q, kQueueCtx))->shared, 48, 0);
  return 0;
}
static uint32_t encodeResetRing(void* q) {
  Card* c = cardOf(rd<void*>(q, kQueueCtx));
  c->write(ringOf(q).rptr, 0);
  c->write(ringOf(q).wptr, 0);
  return 0;
}
static uint32_t resetFaulted(void* q) {
  uint32_t (*init)(void*) = rd<uint32_t (*)(void*)>(q, kQueueInitRing);
  init(q);
  wr<uint32_t>(q, 0, flagsOf(q) & ~kQueuePageFault);
  return 0;
}
static uint32_t faulted(void* q) { return (flagsOf(q) & 2) != 0; }
static uint32_t waitForIdle(void* q) {
  Card* c = cardOf(rd<void*>(q, kQueueCtx));
  if (c->read(ringOf(q).rptr) == c->read(ringOf(q).wptr)) return 0;
  c->waitedMs += 50;
  return 1;
}
static uint32_t submitFrame(void* q, void* frame) {
  Card* c = cardOf(rd<void*>(q, kQueueCtx));
  uint32_t at = rd<uint32_t>(q, kQueueFrame);
  memcpy(rd<uint8_t*>(q, 56) + at * kFrameBytes, frame, kFrameBytes);
  at = at + 1 < kFrames ? at + 1 : 0;
  wr<uint32_t>(q, kQueueFrame, at);
  if (rd<uint32_t>(q, 16) == 1)
    wr<uint32_t>(c->shared, 52, at * kFrameBytes / 4 | 0x80000000);
  c->write(ringOf(q).wptr, at * kFrameBytes / 4);
  return 0;
}
static uint32_t stopQueue(void* ctx, void* q) {
  void* e = engineOf(ctx);
  void* m = rd<void*>(ctx, kCtxManager);
  if ((flagsOf(e) & kEngineForced) == 0 &&
      rd<uint32_t (*)(void*)>(q, 216)(q) != 0)
    return 1;
  if (flagsOf(q) & kQueueStarted) {
    rd<uint32_t (*)(void*)>(q, 128)(q);
    wr<uint32_t>(q, 0, flagsOf(q) & ~kQueueStarted);
    wr<uint32_t>(m, 0, flagsOf(m) - 1);
    pauseNow(ctx);
  }
  if ((flagsOf(e) & kEngineUp) == 0 || flagsOf(m) != 0) return 0;
  uint32_t r = off(ctx);
  if (r == 0) wr<uint32_t>(e, 0, flagsOf(e) & ~kEngineUp);
  return r;
}
static uint32_t startQueue(void* ctx, void* q) {
  void* e = engineOf(ctx);
  void* m = rd<void*>(ctx, kCtxManager);
  uint32_t r = 0;
  if ((flagsOf(e) & kEngineUp) == 0 && (r = initialize(ctx)) == 0)
    wr<uint32_t>(e, 0, flagsOf(e) | kEngineUp);
  if (flagsOf(q) & kQueueStarted) return r;
  wr<uint32_t>(q, 0, flagsOf(q) | kQueueStarted);
  wr<uint32_t>(m, 0, flagsOf(m) + 1);
  r = pauseNow(ctx);
  rd<uint32_t (*)(void*)>(q, kQueueInitRing)(q);
  return r;
}
static uint32_t queueReset(void* ctx, void* q) {
  if (rd<uint32_t (*)(void*)>(q, 200)(q) != 0) {
    rd<uint32_t (*)(void*)>(q, 184)(q);
    return 0;
  }
  void* e = engineOf(ctx);
  wr<uint32_t>(e, 0, flagsOf(e) | kEngineForced);
  uint32_t r = stopQueue(ctx, q);
  wr<uint32_t>(e, 0, flagsOf(e) & ~kEngineForced);
  return r;
}
static uint32_t submit(void*, void* q, void* frame) {
  return rd<uint32_t (*)(void*, void*)>(q, 160)(q, frame);
}
// from the card to the VCN module, and to the queue of one of its engines
static void* ipiOf(void* ttl) { return rd<void*>(rd<void*>(ttl, 0), 112); }
static void* vcnOf(void* ipi) { return rd<void*>(ipi, 80); }
template <size_t PerEngine>
static uint32_t resetEngine(void* ttl, void* handle) {
  if (rd<uint32_t>(handle, 0) != 9) return 0;
  auto list = rd<const uint8_t*>(vcnOf(ipiOf(ttl)), 48) +
              PerEngine * rd<uint32_t>(handle, 4);
  auto reset = rd<Library::Call>(list, 96);
  return reset(rd<void*>(list, 8), rd<void*>(handle, 8)) == 0 ? 0 : 2;
}
}  // namespace model

// ---- Apple's driver, out of the KDK ----
struct Image {
  uint8_t* base = nullptr;
  std::map<std::string, uint64_t> symbols;

  static void missing() {
    fprintf(stderr, "the driver called something this test does not have\n");
    abort();
  }
  explicit Image(const char* path) {
    int fd = open(path, O_RDONLY);
    struct stat st;
    if (fd < 0 || fstat(fd, &st) != 0) die(path);
    size_t bytes = static_cast<size_t>(st.st_size);
    auto file = static_cast<uint8_t*>(
        mmap(nullptr, bytes, PROT_READ, MAP_PRIVATE, fd, 0));
    close(fd);
    auto mh = reinterpret_cast<const mach_header_64*>(file);
    if (file == MAP_FAILED || mh->magic != MH_MAGIC_64) die(path);
    uint64_t span = 0;
    const symtab_command* st64 = nullptr;
    const dysymtab_command* dy = nullptr;
    std::vector<const segment_command_64*> segments;
    const uint8_t* p = file + sizeof(*mh);
    for (uint32_t i = 0; i < mh->ncmds; i++) {
      auto lc = reinterpret_cast<const load_command*>(p);
      if (lc->cmd == LC_SEGMENT_64) {
        auto s = reinterpret_cast<const segment_command_64*>(p);
        segments.push_back(s);
        span = std::max(span, s->vmaddr + s->vmsize);
      }
      if (lc->cmd == LC_SYMTAB)
        st64 = reinterpret_cast<const symtab_command*>(p);
      if (lc->cmd == LC_DYSYMTAB)
        dy = reinterpret_cast<const dysymtab_command*>(p);
      p += lc->cmdsize;
    }
    if (st64 == nullptr || dy == nullptr) die(path);
    span = (span + 0xfff) & ~0xfffull;
    base = static_cast<uint8_t*>(mmap(nullptr, span + 0x1000,
                                      PROT_READ | PROT_WRITE,
                                      MAP_PRIVATE | MAP_ANON, -1, 0));
    if (base == MAP_FAILED) die(path);
    for (auto s : segments)
      if (s->filesize != 0)
        memcpy(base + s->vmaddr, file + s->fileoff, s->filesize);
    auto names = reinterpret_cast<const char*>(file + st64->stroff);
    auto syms = reinterpret_cast<const nlist_64*>(file + st64->symoff);
    for (uint32_t i = 0; i < st64->nsyms; i++)
      if ((syms[i].n_type & N_STAB) == 0 && (syms[i].n_type & N_TYPE) == N_SECT)
        symbols[names + syms[i].n_un.n_strx] = syms[i].n_value;
    // calls out of the driver: memcpy, and nothing else that is used here
    uint8_t* copy = trampoline(base + span, reinterpret_cast<void*>(memcpy));
    uint8_t* none =
        trampoline(base + span + 16, reinterpret_cast<void*>(missing));
    auto rel = reinterpret_cast<const relocation_info*>(file + dy->extreloff);
    for (uint32_t i = 0; i < dy->nextrel; i++) {
      if (!rel[i].r_pcrel || rel[i].r_length != 2) continue;
      const char* name = names + syms[rel[i].r_symbolnum].n_un.n_strx;
      bool isCopy = !strcmp(name, "_memcpy") || !strcmp(name, "_memmove");
      uint8_t* at = base + rel[i].r_address;
      int32_t to = static_cast<int32_t>((isCopy ? copy : none) - (at + 4));
      memcpy(at, &to, 4);
    }
    munmap(file, bytes);
    if (mprotect(base, span + 0x1000, PROT_READ | PROT_EXEC) != 0) die(path);
  }
  [[noreturn]] static void die(const char* path) {
    perror(path);
    exit(2);
  }
  static uint8_t* trampoline(uint8_t* at, void* to) {
    const uint8_t code[]{0x48, 0xb8};  // movabs rax, to; jmp rax
    memcpy(at, code, 2);
    memcpy(at + 2, &to, 8);
    at[10] = 0xff;
    at[11] = 0xe0;
    return at;
  }
  template <typename F>
  F fn(const char* name) const {
    auto s = symbols.find(name);
    if (s == symbols.end()) {
      fprintf(stderr, "no %s in the driver\n", name);
      exit(2);
    }
    return reinterpret_cast<F>(reinterpret_cast<uintptr_t>(base + s->second));
  }
};

// ---- driver, engine, queues and the accelerator over them ----
struct Driver {
  Library lib;
  Library::Call stop;
  uint32_t (*submit)(void* ctx, void* queue, void* frame);
  const void *resetRing[2], *resetQueue[2], *fault[2], *requirePause[2],
      *idle[2], *frame[2], *initRing[2];  // decode, encode
  size_t before;  // how much earlier the engine of this library has its fields
  Power power;    // Apple's part of power_logic.hpp
  bool madeUp;
  EngineReset accelerator;  // Apple's AMDHWEngine::reset
  Commit commit[2];         // the last step of a job: decode, encode
  Poll poll;                // checkForTimestampUpdate
};

struct Sent {
  uint32_t id;
  int program;
  uint32_t number;
};
struct World {
  Driver& d;
  Card card;
  alignas(8) uint8_t ctx[64]{}, engine[2048]{}, manager[128]{};
  alignas(8) uint8_t queue[kQueues + 1][512]{};
  alignas(8) uint8_t cgs[512]{}, cos[512]{};
  alignas(8) uint8_t sram[4096]{};
  Passes passes;
  Engines engines;
  Report report;
  uint64_t now = 1000;
  bool hooked = true;  // false: Apple's driver alone
  bool ends = true;    // false: nobody finishes the empty jobs
  bool asked = true;   // false: the reset comes from somewhere else
  SwitchedOff off;
  int resets = 0;      // calls of Apple's vcn_queue_reset
  std::vector<Sent> waiting[kQueues + 1];
  std::vector<uint32_t> dropped;

  // the accelerator's engine: three rings and their channels
  alignas(8) uint8_t accel[1024]{}, interface[64]{}, services[64]{};
  alignas(8) uint8_t ring[3][64]{}, channel[3][512]{};
  void* table[128];
  void* frames[1]{table2};  // what a channel builds and sends its frames with
  void* table2[32]{};
  uint32_t stamp[3]{}, frame[3][kFrameBytes * 2 / 4]{};
  uint32_t sendsTo = 0;  // the queue type of the job on its way
  int sentToCard = 0, ringsEnabled = 0;
  // the hardware library's way from the card to the VCN module's two engines
  alignas(8) uint8_t ttl[8]{}, parts[24 * 24]{}, ipi[256]{}, vcn[64]{};
  alignas(8) uint8_t modules[2 * 328]{}, handle[kQueues + 1][16]{};
  static World* current;
  static bool refuses;  // Apple's driver cannot stop the queue
  bool hooks = true;    // false: the hardware library is not known

  static bool nothing(void*) { return true; }
  static bool enableRing(void*) {
    current->ringsEnabled++;
    return true;
  }
  static uint32_t frameSize(void*, uint32_t, uint32_t, uint32_t, void* out) {
    memset(out, 0, 16);
    return 0;
  }
  static uint32_t frameBuild(void*, uint32_t, uint32_t, void*, void*) {
    return 0;
  }
  static uint32_t frameSend(void*, uint32_t, uint32_t, void* f) {
    World& w = *current;
    w.sentToCard++;
    return w.d.submit(w.ctx, w.queue[w.sendsTo], f);
  }
  static uint32_t at(uint32_t type) { return type == 1 ? 0 : type - 2; }
  static void* servicesOf(void*) { return current->services; }
  static uint32_t channelIndex(void* c) { return rd<uint32_t>(c, 8); }
  static uint32_t resetByType(void*, uint32_t type) {
    if (refuses && !current->hooks) return 5;
    return current->hook(current->handle[type]);
  }
  static uint32_t countedReset(void* c, void* q) {
    current->resets++;
    return refuses ? 5 : current->d.lib.reset(c, q);
  }

  explicit World(Driver& driver, uint32_t which = 0) : d(driver) {
    current = this;
    model::pausedAt = kPowerIn6000.paused - d.before;
    auto put = [](uint8_t* at, size_t offset, auto value) {
      wr(at, offset, value);
    };
    put(ctx, 0, static_cast<void*>(cgs));
    put(ctx, 8, static_cast<void*>(cos));
    put(ctx, kCtxEngine, static_cast<void*>(engine));
    put(ctx, kCtxManager, static_cast<void*>(manager));
    for (uint8_t* t : {cgs, cos}) put(t, 8, &card);
    put(cgs, 0x38, writeRegister);
    put(cgs, 0x40, readRegister);
    put(cgs, 0x60, flush);
    put(cgs, 0xb8, writeIndirect);
    put(cgs, 0xc0, readIndirect);
    put(cgs, 0xd0, firmwareStatus);
    put(cgs, 0x108, submitSram);
    put(cos, 0x48, zeroMemory);
    put(cos, 0x98, waitFor);
    size_t b = d.before;
    put(engine, 0, 0x20eu);  // paused by the driver, power gating, secure
    put(engine, 616 - b, 0x30000u);
    put(engine, 736 - b, 2u);  // the firmware loads by itself
    put(engine, 800 - b, static_cast<uint64_t>(sizeof(sram)));
    put(engine, 832 - b, static_cast<void*>(sram));
    put(engine, 904 - b, static_cast<void*>(card.shared));
    put(engine, d.lib.at.initialize, d.lib.initialize);
    put(engine, d.lib.at.uninitialize, d.lib.uninitialize);
    put(engine, d.lib.at.pauseDpg, d.lib.pauseDpg);
    put(engine, 1072 - b, nothing);
    for (uint32_t type : {1u, 3u, 4u, 5u}) {
      uint8_t* q = queue[type];
      int enc = type != 1;
      put(q, kQueueCtx, static_cast<void*>(ctx));
      put(q, kQueueType, type);
      put(q, 24, static_cast<uint64_t>(kFrameBytes * kFrames));
      put(q, 40, static_cast<uint64_t>(0x8000100000ull + type * 0x1000));
      put(q, 56, static_cast<void*>(card.ring[type]));
      put(q, 84, kFrames);
      put(q, 88, kFrameBytes);
      put(q, 120, d.initRing[enc]);
      put(q, 128, d.resetRing[enc]);
      put(q, 160, d.frame[enc]);
      put(q, 184, d.resetQueue[enc]);
      put(q, 200, d.fault[enc]);
      put(q, 208, d.requirePause[enc]);
      put(q, 216, d.idle[enc]);
      put(manager, 4 + 4 * (type - 1), 1u);
      put(manager, kManagerQueues + 8 * (type - 1), static_cast<void*>(q));
    }
    put(ttl, 0, static_cast<void*>(parts));
    put(parts, 16 + 4 * 24, static_cast<void*>(ipi));
    put(ipi, 8 + 9 * 8, static_cast<void*>(vcn));
    put(vcn, 48, static_cast<void*>(modules));
    uint8_t* mine = modules + d.lib.at.perEngine * which;
    put(mine, 8, static_cast<void*>(ctx));
    put(mine, 96, countedReset);
    for (uint32_t type = 1; type <= kQueues; type++) {
      put(handle[type], 0, 9u);
      put(handle[type], 4, which);
      put(handle[type], 8, static_cast<void*>(queue[type]));
    }
    for (void*& f : table) f = reinterpret_cast<void*>(Image::missing);
    for (void*& f : table2) f = reinterpret_cast<void*>(Image::missing);
    table2[144 / 8] = reinterpret_cast<void*>(frameSize);
    table2[152 / 8] = reinterpret_cast<void*>(frameBuild);
    table2[160 / 8] = reinterpret_cast<void*>(frameSend);
    table[288 / 8] = reinterpret_cast<void*>(channelIndex);
    table[304 / 8] = reinterpret_cast<void*>(enableRing);
    table[560 / 8] = table[720 / 8] = reinterpret_cast<void*>(nothing);
    put(accel, 12, 8 + which);
    put(accel, 24, static_cast<void*>(interface));
    put(accel, kEngineRings, 3u);
    for (uint32_t i = 0; i < 3; i++) {
      put(accel, 80 + 8 * i, static_cast<void*>(ring[i]));
      put(accel, 192 + 8 * i, static_cast<void*>(channel[i]));
      put(accel, 416 + 8 * i, i == 0 ? 1u : i + 2);  // the queue type
      for (uint8_t* o : {ring[i], channel[i]})
        put(o, 0, static_cast<void*>(table));
      put(channel[i], 8, 7 + i);  // its number for the accelerator
      put(channel[i], 56, static_cast<void*>(ring[i]));
      put(channel[i], kChannelStamp, static_cast<void*>(&stamp[i]));
      put(channel[i], 224, ~0ull);  // no scheduler
      put(channel[i], 320, static_cast<void*>(frames));
      for (size_t f : {328, 344}) put(channel[i], f, static_cast<void*>(frame[i]));
    }
    put(interface, 0, static_cast<void*>(interfaceTable));
    put(services, 0, static_cast<void*>(servicesTable));
    interfaceTable[704 / 8] = reinterpret_cast<void*>(servicesOf);
    servicesTable[312 / 8] = reinterpret_cast<void*>(resetByType);
    // a ring's 312 is its disable; the services have their own table
    table[312 / 8] = reinterpret_cast<void*>(nothing);
  }
  void* interfaceTable[128]{};
  void* servicesTable[128]{};

  uint32_t hook(void* h) {
    if (!hooked || !hooks) return d.lib.resetEngine(ttl, h);
    Library lib = d.lib;
    lib.reset = countedReset;
    int self = 0;
    return resetEngineQueue(lib, passes, engines, asked ? this : (void*)&self,
                            ttl, h, now);
  }
  uint32_t start(uint32_t type) { return d.lib.start(ctx, queue[type]); }
  uint32_t stop(uint32_t type) { return d.stop(ctx, queue[type]); }
  // The accelerator starts and stops both encode queues with each encoder.
  bool openEncoder() { return start(3) == 0 && start(4) == 0; }
  void closeEncoder() {
    stop(3);
    stop(4);
  }
  bool running(uint32_t type) const { return queue[type][0] & 1; }
  bool up() const { return engine[0] & 1; }
  uint32_t started() const { return rd<uint32_t>(manager, 0); }
  uint32_t frameOf(uint32_t type) const {
    return rd<uint32_t>(queue[type], kQueueFrame);
  }
  uint32_t& sent(uint32_t type) {
    return *reinterpret_cast<uint32_t*>(channel[at(type)] + 128);
  }
  uint32_t& seen(uint32_t type) {
    return *reinterpret_cast<uint32_t*>(channel[at(type)] + 132);
  }
  // A job, as AMDHWChannel::submitCommandBuffer sends it.
  void send(uint32_t type, uint32_t id, int program, bool empty = false) {
    CHECK(sendQuietly(type, id, program, empty), "a job is taken");
  }
  bool sendQuietly(uint32_t type, uint32_t id, int program,
                   bool empty = false) {
    alignas(8) uint8_t job[128]{};
    uint32_t number = ++sent(type);
    waiting[type].push_back({id, program, number});
    wr<uint8_t>(job, kJobFlags, empty ? kJobEmpty : 0);
    wr(job, kJobNumber, number);
    wr(job, 76, 16u);
    frame[at(type)][0] = id;
    sendsTo = type;
    Commit apple = d.commit[type != 1];
    void* c = channel[at(type)];
    uint32_t r = hooked && ends
                     ? commit(apple, d.poll, off, c, job, [this] { work(); })
                     : apple(c, job);
    look();
    return r == number;
  }
  // What the accelerator sees that is done.
  void look() {
    for (uint32_t type : {1u, 3u, 4u}) {
      auto& w = waiting[type];
      uint32_t done = seen(type);
      w.erase(std::remove_if(w.begin(), w.end(),
                             [&](Sent s) { return s.number <= done; }),
              w.end());
    }
  }
  // The card works, writes what it did and interrupts.
  void work() {
    size_t from = card.ran.size();
    card.run();
    for (size_t i = from; i < card.ran.size(); i++)
      for (uint32_t type : {1u, 3u, 4u})
        for (Sent s : waiting[type])
          if (s.id == card.ran[i]) stamp[at(type)] = s.number;
    for (uint32_t type : {1u, 3u, 4u}) seen(type) = stamp[at(type)];
    look();
  }
  bool allDone() const {
    for (auto& w : waiting)
      if (!w.empty()) return false;
    return true;
  }
  // No frame ran twice, and none of the program that hung after it did.
  bool cleanRun() const {
    std::vector<uint32_t> r = card.ran;
    std::sort(r.begin(), r.end());
    if (std::adjacent_find(r.begin(), r.end()) != r.end()) return false;
    for (uint32_t id : dropped)
      if (std::binary_search(r.begin(), r.end(), id)) return false;
    return true;
  }
  // What the accelerator does with a channel that IOAcceleratorFamily2 found
  // hung: AMDHWEngine::reset, then the work of every channel in its answer
  // again, the culprit's empty.
  uint32_t hang(uint32_t type) {
    uint32_t mask = 0, ringIndex = at(type);
    int culprit = waiting[type].empty() ? -1 : waiting[type][0].program;
    report = {};
    bool done = hooked ? resetEngine(d.accelerator, passes, off, this, accel,
                                     ringIndex, &mask, report)
                       : d.accelerator(accel, ringIndex, &mask);
    CHECK(done, "Apple's reset of the ring answers that it worked");
    for (uint32_t i = 0; i < 3; i++) {
      if ((mask & (1u << (7 + i))) == 0) continue;
      uint32_t t = i == 0 ? 1 : i + 2;
      std::vector<Sent> again;
      again.swap(waiting[t]);
      stamp[i] = seen(t) = sent(t);  // AMDHWChannel::reset
      for (Sent s : again) {
        if (s.program == culprit) dropped.push_back(s.id);
        send(t, s.id, s.program, s.program == culprit);
      }
    }
    return mask;
  }
};
World* World::current = nullptr;
bool World::refuses = false;

// The two video channels' commitIndirectCommandBuffer, checkForTimestampUpdate
// and AMDHWEngine::reset, made up
static uint32_t channelCommit(void* c, void* job) {
  if ((rd<uint8_t>(job, 0) & 2) == 0)
    World::frameSend(nullptr, 0, 0, World::current->frame[rd<uint32_t>(c, 8) - 7]);
  return rd<uint32_t>(job, 24);
}
static bool channelPoll(void* c) {
  uint32_t now = *rd<uint32_t*>(c, 192), was = rd<uint32_t>(c, 132);
  wr(c, 132, now);
  return now != was;
}
static bool acceleratorReset(void* e, uint32_t ring, uint32_t* mask) {
  *mask = 0;
  uint32_t type = rd<uint32_t>(e, 416 + 8 * ring);
  if (World::resetByType(nullptr, type) != 0) return false;
  *mask |= 1u << World::channelIndex(rd<void*>(e, 192 + 8 * ring));
  return true;
}

// Jobs of one queue, all sent before the card runs them.
static void quietJobs(World& w, uint32_t type, uint32_t n, uint32_t& id) {
  for (uint32_t i = 0; i < n; i++)
    w.sendQuietly(type, ++id, static_cast<int>(type));
  w.work();
}

static void checks(Driver& d, const std::string& name) {
  // ---- without the fix: what happens today ----
  {
    about = name + ", Apple's driver alone";
    World w(d);
    w.hooked = false;
    w.start(1);
    w.send(1, 1, 1);
    w.work();
    CHECK(w.allDone(), "a frame runs");
    w.send(1, kBad, 1);
    w.send(1, 2, 2);
    w.work();
    w.hang(1);
    w.work();
    CHECK(!w.running(1) && !w.up() && !w.allDone(),
          "after a hang the queue stays stopped and other programs' work is "
          "lost");
  }
  // ---- the hang of 23 December 2026 ----
  // One program, one job with a bad address in the low latency queue. In the
  // reports each reset sent it again under a new number, and the ring's
  // pointers stayed at 0.
  for (int with = 0; with < 3; with++) {
    about = name + (with == 0   ? ", 23 December, Apple's driver alone"
                    : with == 1 ? ", 23 December, only starting the queue"
                                : ", 23 December, with the recovery");
    World w(d);
    w.hooked = with != 0;
    w.ends = with == 2;
    w.start(4);
    w.send(4, 1, 1);
    w.work();
    w.send(4, kBad, 1);
    w.work();
    int before = w.sentToCard, rounds = 0;
    while (!w.allDone() && rounds < 20) {
      w.hang(4);
      w.work();
      rounds++;
    }
    CHECK(w.sentToCard == before && w.card.reg[kRings[4].wptr] == 0,
          "nothing is sent to the card again");
    CHECK(w.sent(4) == 2u + static_cast<uint32_t>(rounds),
          "the job gets a new number each time");
    if (with == 2) {
      CHECK(rounds == 1, "and it is over after the first reset");
      w.send(4, 2, 2);
      w.work();
      CHECK(w.allDone() && w.cleanRun(), "the next program's job runs");
    } else {
      CHECK(rounds == 20 && !w.allDone(), "and it never ends");
    }
  }
  // ---- one queue ----
  for (bool keeps : {true, false}) {
    about = name + ", a decode that hangs";
    World w(d, keeps ? 0 : 1);
    w.card.keepsRings = keeps;
    w.start(1);
    for (uint32_t i = 1; i <= 5; i++) w.send(1, i, 1);
    w.work();
    w.send(1, kBad, 1);
    w.send(1, 10, 2);
    w.send(1, 11, 2);
    w.work();
    CHECK(w.card.hung && !w.allDone(), "the engine is hung");
    int cuts = w.card.powerCuts;
    w.card.waitedMs = 0;
    uint32_t mask = w.hang(1);
    CHECK(w.report.outcome == Outcome::Restarted && w.report.queues == 1,
          "the engine is started again");
    CHECK(w.card.powerCuts == cuts + 1 && w.card.booted && !w.card.hung,
          "its power was cut once");
    CHECK(w.card.waitedMs == 0, "nothing waited for the hung engine");
    CHECK(mask == 7u << 7, "the accelerator hears of all its channels");
    w.work();
    CHECK(w.allDone() && w.cleanRun(),
          "the other program's frames run, once, and the culprit's do not");
    for (uint32_t i = 20; i < 40; i++) {
      w.send(1, i, 3);
      w.work();
    }
    CHECK(w.allDone() && w.cleanRun(), "and new ones after them");
    w.d.stop(w.ctx, w.queue[1]);
    CHECK(!w.running(1) && !w.up() && w.started() == 0,
          "closing the last session powers the engine down");
    w.start(1);
    w.send(1, 50, 1);
    w.work();
    CHECK(w.allDone() && w.cleanRun(), "and the next one opens it again");
  }
  // ---- all the queues ----
  for (bool keeps : {true, false})
    for (uint32_t type : {1u, 3u, 4u}) {
      about = name + (type == 1   ? ", decode hangs beside two encoders"
                      : type == 3 ? ", an encoder hangs beside the others"
                                  : ", the low latency encoder hangs");
      World w(d, keeps ? 0 : 1);
      w.card.keepsRings = keeps;
      for (uint32_t t : {1u, 3u, 4u}) w.start(t);
      uint32_t id = 1;
      for (int i = 0; i < 13; i++) {
        for (uint32_t t : {1u, 3u, 4u}) w.send(t, id++, static_cast<int>(t));
        w.work();
      }
      CHECK(w.allDone() && w.cleanRun(), "all three work");
      w.send(type, kBad, static_cast<int>(type));
      w.card.run();
      for (uint32_t t : {1u, 3u, 4u})
        for (int i = 0; i < 3; i++) w.send(t, id++, static_cast<int>(t));
      w.work();
      w.card.waitedMs = 0;
      uint32_t mask = w.hang(type);
      CHECK(w.report.outcome == Outcome::Restarted && w.report.queues == 3 &&
                mask == 7u << 7,
            "the engine is started again with the three queues");
      CHECK(w.running(1) && w.running(3) && w.running(4) && !w.running(5) &&
                w.started() == 3 && w.up(),
            "the ones that were running, and no other");
      CHECK(w.card.waitedMs == 0, "nothing waited");
      w.work();
      CHECK(w.allDone() && w.cleanRun(),
            "what the healthy ones had in flight runs, once");
      for (int i = 0; i < 20; i++) {
        for (uint32_t t : {1u, 3u, 4u}) w.send(t, id++, 9);
        w.work();
      }
      CHECK(w.allDone() && w.cleanRun(), "and new work after it");
      for (uint32_t t : {4u, 3u, 1u}) w.d.stop(w.ctx, w.queue[t]);
      CHECK(!w.up() && w.started() == 0, "closing them all powers it down");
    }
  // ---- it does not come back ----
  {
    about = name + ", an engine that does not start again";
    World w(d);
    w.start(1);
    w.start(3);
    w.send(1, kBad, 1);
    w.work();
    w.card.dead = true;
    uint32_t mask = w.hang(1);
    CHECK(w.report.outcome == Outcome::Off && w.report.queues == 0 &&
              w.report.reach == Reach::Engine && w.off.any,
          "is switched off");
    CHECK(mask == 7u << 7, "with all its channels");
    CHECK(!w.up() && w.started() == 0 && !w.running(1) && !w.running(3),
          "and everything in it stopped");
    CHECK(w.allDone(), "what was waiting is over");
    w.card.dead = false;
    w.start(1);
    int before = w.sentToCard;
    for (uint32_t i = 0; i < 100; i++)
      for (uint32_t t : {1u, 3u, 4u}) {
        w.send(t, 10 + i, static_cast<int>(i % 5));
        if (!w.allDone()) i = 1000;
      }
    CHECK(w.allDone() && w.sentToCard == before && w.card.ran.empty(),
          "every later job is over at once, and none gets to the card");
  }
  // ---- how often ----
  {
    about = name + ", a film that hangs it every time";
    World w(d);
    auto again = [&] {
      if (!w.running(1)) w.start(1);
      w.send(1, kBad, 1);
      w.work();
      w.hang(1);
      w.now += 30 * 1000;
      return w.report.outcome;
    };
    int restarted = 0;
    while (restarted < 20 && again() == Outcome::Restarted) restarted++;
    CHECK(restarted == 3 && w.report.outcome == Outcome::Off &&
              !w.running(1) && !w.up() && w.allDone(),
          "three restarts, and at the fourth hang it is switched off");
  }
  {
    about = name + ", a film that hangs it now and then";
    World w(d);
    int restarted = 0;
    do {
      w.now += kForgetMs;
      if (!w.running(1)) w.start(1);
      w.send(1, kBad, 1);
      w.work();
      w.hang(1);
      restarted++;
    } while (restarted < 40 && w.report.outcome == Outcome::Restarted);
    CHECK(restarted == 11 && w.report.outcome == Outcome::Off,
          "ten restarts at most since the Mac started");
  }
  // ---- an empty job waits for its turn ----
  {
    about = name + ", an empty job behind another program's";
    World w(d);
    w.start(1);
    w.send(1, 1, 1);
    w.send(1, 2, 2, true);
    CHECK(w.allDone() && w.card.ran.size() == 1, "is over after it");
    w.card.booted = false;  // nothing moves
    w.send(1, 3, 1);
    uint32_t was = w.stamp[0];
    w.send(1, 4, 2, true);
    CHECK(w.stamp[0] == was && !w.allDone(), "and never before");
  }
  // ---- a bad address ----
  for (bool keeps : {true, false}) {
    about = name + ", an encoder with a bad address";
    World w(d);
    w.card.keepsRings = keeps;
    w.start(1);
    w.start(3);
    for (uint32_t i = 1; i < 4; i++) w.send(3, i, 1);
    w.work();
    w.queue[3][0] |= kQueuePageFault;
    w.card.shared[7] = w.card.shared[5] = w.card.shared[9] = 1;
    int cuts = w.card.powerCuts;
    w.hang(3);
    CHECK(w.report.outcome == Outcome::Repaired && w.card.powerCuts == cuts &&
              w.running(1) && w.running(3),
          "is Apple's to repair, and the engine keeps going");
    w.send(3, 9, 1);
    w.work();
    CHECK(w.allDone() && w.cleanRun(), "its next frame runs, and no old one");
    int repaired = 1;
    while (repaired < 20) {
      w.send(3, kBad, 1);
      w.queue[3][0] |= kQueuePageFault;
      w.card.shared[7] = w.card.shared[5] = w.card.shared[9] = 1;
      w.hang(3);
      if (w.report.outcome != Outcome::Repaired) break;
      repaired++;
    }
    CHECK(repaired == 3 && w.report.outcome == Outcome::Off && !w.up() &&
              w.started() == 0 && w.allDone(),
          "but not for ever: at the fourth it is switched off");
  }
  // ---- what is not known is not started again, only switched off ----
  auto alone = [&](const char* what, auto change) {
    about = name + ", switched off";
    World w(d);
    w.start(1);
    w.start(3);
    w.send(1, kBad, 1);
    w.work();
    change(w);
    uint32_t mask = w.hang(1);
    CHECK(w.resets == 1 && !w.running(1) && mask == 1u << 7 &&
              w.report.outcome == Outcome::Off &&
              w.report.reach == Reach::Queue && w.off.has(w.channel[0]) &&
              !w.off.has(w.channel[1]) && w.allDone(),
          what);
  };
  alone("a reset that the accelerator did not ask for",
        [](World& w) { w.asked = false; });
  alone("an engine with other functions", [&](World& w) {
    wr<void*>(w.engine, d.lib.at.uninitialize, w.engine);
    wr<void*>(w.engine, d.lib.at.uninitialize,
              reinterpret_cast<void*>(World::nothing));
  });
  alone("a queue with another ring", [&](World& w) {
    wr<void*>(w.queue[3], kQueueInitRing,
              reinterpret_cast<void*>(World::nothing));
  });
  alone("a count that does not match",
        [](World& w) { wr<uint32_t>(w.manager, 0, 3); });
  alone("a module whose engine resets another way", [](World& w) {
    static Library::Call other;
    other = w.d.lib.reset;
    Library::Call wrapped = [](void* c, void* q) {
      World::current->resets++;
      return other(c, q);
    };
    wr(w.modules, 96, wrapped);
  });
  alone("another queue with a bad address",
        [](World& w) { w.queue[3][0] |= kQueuePageFault; });
}

// ---- the three hooks of power_logic.hpp ----
struct Tally {
  int pauses = 0, uneven = 0, forced = 0, retried = 0, refused = 0;
  void add(const Seen& s) {
    pauses += s.pause;
    uneven += s.uneven;
    forced += s.forced;
    retried += s.retried;
    refused += s.refused;
  }
  bool quiet() const { return forced + retried + refused == 0; }
};
static Power gPower;
static Tally gTally;
static uint32_t hookStart(void* ctx, void* queue) {
  Seen s;
  uint32_t r = startQueue(gPower, ctx, queue, s);
  gTally.add(s);
  return r;
}
static uint32_t hookPause(void* ctx) {
  Seen s;
  uint32_t r = pause(gPower, ctx, s);
  gTally.add(s);
  return r;
}
static uint32_t hookOff(void* ctx) {
  Seen s;
  uint32_t r = turnOff(gPower, ctx, s);
  gTally.add(s);
  return r;
}
static uint64_t cardMs() {
  return static_cast<uint64_t>(World::current->card.waitedMs);
}
static void sleepCard() { World::current->card.waitedMs++; }
static Driver withHooks(const Driver& d) {
  Driver h = d;
  gPower = d.power;
  gPower.now = cardMs;
  gPower.sleep = sleepCard;
  gTally = {};
  h.lib.start = hookStart;
  h.lib.uninitialize = reinterpret_cast<const void*>(hookOff);
  h.lib.pauseDpg = reinterpret_cast<const void*>(hookPause);
  gPower.pauseDpg = h.lib.pauseDpg;
  if (d.madeUp) {
    model::off = hookOff;
    model::pauseNow = hookPause;
  }
  return h;
}
static void withoutHooks() {
  model::off = model::uninitialize;
  model::pauseNow = model::pauseDpg;
}

static void powerChecks(Driver& apple, const std::string& name) {
  uint32_t id = 0;
  auto jobs = [&](World& w, uint32_t type, int n) {
    for (int i = 0; i < n; i++) {
      w.send(type, ++id, static_cast<int>(type));
      w.work();
    }
  };
  // ---- how the engine got to the hang of 23 December 2026 ----
  // A player and an encoder at once, the player closes first; then the three
  // encoders the recorder opens one after another, a job only in the last.
  for (bool with : {false, true}) {
    about = name + (with ? ", before the hang, with the hooks"
                         : ", before the hang, Apple's driver alone");
    Driver d = with ? withHooks(apple) : apple;
    World w(d);
    w.hooked = false;
    w.card.runsOld = true;
    w.card.keepsRings = false;
    id = 0;
    w.start(1);
    jobs(w, 1, 13);
    w.openEncoder();
    jobs(w, 4, 5);
    w.stop(1);
    jobs(w, 4, 1);
    w.closeEncoder();
    CHECK(!w.up() && w.allDone() && w.card.waitedMs == 0,
          "both close and the engine turns off");
    int cuts = w.card.powerCuts;
    w.openEncoder();
    bool hung = w.card.hung;
    w.closeEncoder();
    bool left = w.up();
    w.openEncoder();
    jobs(w, 4, 1);
    if (with) {
      CHECK(w.card.faults == 0 && !hung && !left, "no old job runs");
      CHECK(w.card.powerCuts == cuts + 2 && w.card.waitedMs == 0,
            "each encoder gets a clean engine, without waiting");
      CHECK(w.allDone() && w.cleanRun(), "and the job runs");
      CHECK(gTally.quiet() && gTally.pauses == 2, "nothing had to be forced");
    } else {
      CHECK(hung && w.card.faults == 1,
            "the engine runs an old job of the closed player");
      CHECK(left && w.card.powerCuts == cuts + 1,
            "it stays as started, and the next one does not load it again");
      CHECK(w.card.waitedMs == 10000, "after two waits of 5 s");
      CHECK(!w.allDone() && w.card.reg[kRings[4].rptr] == 0 &&
                w.card.reg[kRings[4].wptr] == kFrameBytes / 4 &&
                (w.card.read(kStatus) & 3) == 2 && w.card.reg[kPause] == 0 &&
                w.card.reg[kDecodeRptr] != 0 && w.card.reg[kDecodeWptr] == 0,
            "and the job stays in its ring, with the registers of the reports");
    }
    withoutHooks();
  }
  // ---- an encoder that opens again while a player keeps the engine on ----
  for (bool with : {false, true}) {
    about = name + (with ? ", an encoder that opens again beside a player"
                         : ", an encoder that opens again beside a player, "
                           "Apple's driver alone");
    Driver d = with ? withHooks(apple) : apple;
    World w(d);
    w.hooked = false;
    w.card.keepsRings = false;
    id = 0;
    w.start(1);
    jobs(w, 1, 2);
    w.openEncoder();
    jobs(w, 4, 5);
    w.closeEncoder();
    size_t ran = w.card.ran.size();
    w.openEncoder();
    jobs(w, 4, 1);
    if (with)
      CHECK(w.card.ran.size() == ran + 1 && w.allDone() && w.cleanRun(),
            "its first job is the only one that runs");
    else
      CHECK(w.card.ran.size() == ran + 6 && !w.cleanRun(),
            "the jobs of the one before it run again first");
    withoutHooks();
  }
  // ---- the engine may also run old jobs as soon as it is let go ----
  for (bool with : {false, true}) {
    about =
        name + (with ? ", a player that closes first"
                     : ", a player that closes first, Apple's driver alone");
    Driver d = with ? withHooks(apple) : apple;
    World w(d);
    w.hooked = false;
    w.card.runsOld = w.card.takesCopy = true;
    id = 0;
    w.start(1);
    jobs(w, 1, 13);
    w.openEncoder();
    jobs(w, 4, 2);
    w.stop(1);
    jobs(w, 4, 1);
    w.closeEncoder();
    if (with)
      CHECK(w.card.faults == 0 && !w.up() && w.card.waitedMs == 0 &&
                w.cleanRun() && gTally.quiet(),
            "leaves nothing for it to run");
    else
      CHECK(w.card.faults == 1 && w.up(), "leaves it old jobs");
    withoutHooks();
  }
  // ---- the shared copy is uneven for any other reason ----
  {
    about = name + ", an uneven copy of the decode ring";
    Driver d = withHooks(apple);
    World w(d);
    w.card.runsOld = true;
    id = 0;
    w.start(1);
    jobs(w, 1, 13);
    w.stop(1);
    wr<uint32_t>(w.card.shared, kSharedRead, 5 * kFrameBytes / 4);
    w.start(3);
    CHECK(w.card.reg[kDecodeRptr] == 0 && w.card.reg[kDecodeWptr] == 0 &&
              rd<uint64_t>(w.card.shared, kSharedRead) == 0,
          "is emptied, with the ring, before anything runs");
    w.start(4);
    jobs(w, 4, 3);
    CHECK(
        gTally.uneven == 1 && w.card.faults == 0 && w.allDone() && w.cleanRun(),
        "is seen, and no old job runs");
    w.start(1);
    jobs(w, 1, 20);
    CHECK(w.allDone() && w.cleanRun(), "a player that opens then works");
    withoutHooks();
  }
  {
    about = name + ", a player that closes first, only looking";
    Driver d = withHooks(apple);
    gPower.look = true;
    World w(d);
    w.hooked = false;
    w.card.runsOld = true;
    id = 0;
    w.start(1);
    jobs(w, 1, 13);
    w.openEncoder();
    jobs(w, 4, 2);
    w.stop(1);
    w.closeEncoder();
    CHECK(gTally.uneven == 0, "nothing is seen yet");
    w.openEncoder();
    jobs(w, 4, 2);
    CHECK(
        gTally.uneven == 1 && w.card.faults == 0 && w.allDone() && w.cleanRun(),
        "the next encoder sees it, and no old job runs");
    withoutHooks();
  }
  // ---- it does not turn off ----
  for (bool with : {false, true}) {
    about = name + (with ? ", an engine that does not turn off"
                         : ", an engine that does not turn off, Apple's alone");
    Driver d = with ? withHooks(apple) : apple;
    World w(d);
    w.hooked = false;
    id = 0;
    w.openEncoder();
    jobs(w, 4, 2);
    w.card.restless = true;
    w.closeEncoder();
    int waited = w.card.waitedMs, cuts = w.card.powerCuts;
    bool left = w.up();
    CHECK((w.engine[0] & kEngineForced) == 0, "is not left as forced");
    w.openEncoder();
    jobs(w, 4, 2);
    if (with)
      CHECK(!left && waited == static_cast<int>(kRestMs) &&
                gTally.forced == 1 && w.card.powerCuts == cuts + 1 &&
                w.allDone() && w.cleanRun(),
            "is turned off after a second and works again for the next one");
    else
      CHECK(left && waited == 5000 && !w.allDone(),
            "stays on, and the next job is lost");
    withoutHooks();
  }
  // ---- it rests with something left in the decode ring ----
  {
    about = name + ", an engine that rests with its decode ring uneven";
    Driver d = withHooks(apple);
    World w(d);
    w.start(1);
    w.card.reg[kDecodeWptr] = kFrameBytes / 4;
    Seen s;
    turnOff(gPower, w.ctx, s);
    CHECK(s.forced && w.card.waitedMs == static_cast<int>(kRestMs),
          "is turned off after a second");
    withoutHooks();
  }
  // ---- it does not load ----
  {
    about = name + ", an engine that does not load";
    Driver d = withHooks(apple);
    World w(d);
    w.card.dead = true;
    CHECK(w.start(3) != 0 && gTally.refused == 1 && !w.up() &&
              w.started() == 0 && !w.running(3),
          "is refused with nothing left started");
    CHECK(w.card.waitedMs == 0, "and is not asked for the pause");
    w.card.dead = false;
    CHECK(w.openEncoder(), "and later it can be opened");
    withoutHooks();
  }
  // ---- it does not give the pause ----
  {
    about = name + ", an engine that does not listen";
    Driver d = withHooks(apple);
    World w(d);
    id = 0;
    w.card.deaf = 1;
    CHECK(w.openEncoder() && gTally.retried == 1 && gTally.refused == 0 &&
              w.card.powerCuts == 2,
          "is loaded again");
    jobs(w, 4, 2);
    CHECK(w.allDone() && w.cleanRun(), "and works");
    w.closeEncoder();
    CHECK(!w.up() && w.started() == 0, "and turns off");
    w.card.deaf = 1000;
    w.card.waitedMs = 0;
    CHECK(w.start(3) != 0 && gTally.refused == 1, "twice, and it is refused");
    CHECK(!w.up() && w.started() == 0 && !w.running(3) &&
              rd<uint32_t>(w.engine, gPower.at.paused) == 0,
          "with nothing left started");
    CHECK(w.card.waitedMs <= 2 * static_cast<int>(kGiveMs), "in two seconds");
    w.card.deaf = 0;
    CHECK(w.openEncoder(), "and later it can be opened");
    jobs(w, 4, 2);
    CHECK(w.allDone() && w.cleanRun(), "and works");
    withoutHooks();
  }
  // ---- the same on a queue marked with a bad address by an earlier job ----
  for (bool player : {false, true}) {
    about = name + (player ? ", an encoder with an old fault beside a player"
                           : ", an encoder with an old fault") +
            ", and an engine that does not listen";
    Driver d = withHooks(apple);
    World w(d);
    id = 0;
    if (player) {
      w.start(1);
      jobs(w, 1, 2);
    }
    w.openEncoder();
    jobs(w, 3, 1);
    wr<uint32_t>(w.queue[3], 0, rd<uint32_t>(w.queue[3], 0) | kQueuePageFault);
    w.closeEncoder();
    w.card.deaf = 1000;
    CHECK(w.start(3) != 0 && gTally.refused == 1 && !w.running(3) &&
              w.up() == player && w.started() == player,
          "is refused with nothing left started");
    w.card.deaf = 0;
    CHECK(w.openEncoder(), "and later it can be opened");
    jobs(w, 3, 2);
    CHECK(w.allDone() && w.cleanRun(), "and works");
    withoutHooks();
  }
  // ---- the same with a player at work ----
  {
    about = name + ", an encoder that opens beside a player";
    Driver d = withHooks(apple);
    World w(d);
    w.card.runsOld = true;
    id = 0;
    w.start(1);
    jobs(w, 1, 13);
    w.card.deaf = 1;
    int cuts = w.card.powerCuts;
    CHECK(w.start(3) != 0 && !w.running(3) && w.running(1) && w.up() &&
              w.started() == 1 && w.card.powerCuts == cuts,
          "is refused when the engine does not listen, and the player goes on");
    CHECK((w.card.reg[kPause] & (kPauseAsked | kPauseGiven)) == 0,
          "without a pause that nobody would take back");
    jobs(w, 1, 5);
    CHECK(w.openEncoder(), "and opens when it does");
    for (int i = 0; i < 20; i++) {
      jobs(w, 1, 1);
      jobs(w, 4, 1);
    }
    CHECK(w.allDone() && w.cleanRun() && w.card.faults == 0,
          "both work at once");
    withoutHooks();
  }
  // ---- players and encoders that come and go ----
  for (bool with : {false, true}) {
    about = name + (with ? ", ten thousand steps"
                         : ", ten thousand steps, Apple's driver alone");
    Driver d = with ? withHooks(apple) : apple;
    int faults = 0, lost = 0, waited = 0;
    uint32_t seed = 20261223;
    auto dice = [&](uint32_t n) {
      seed = seed * 1103515245 + 12345;
      return (seed >> 16) % n;
    };
    int before = fails;
    for (int round = 0; round < 50; round++) {
      World w(d, round & 1);
      w.hooked = false;
      w.card.runsOld = true;
      w.card.keepsRings = (round & 2) != 0;
      id = 0;
      bool player = false, encoder = false;
      for (int step = 0; step < 200 && w.card.faults == 0; step++) {
        switch (dice(4)) {
          case 0:
            player ? w.stop(1) : w.start(1);
            player = !player;
            break;
          case 1:
            encoder ? w.closeEncoder() : (void)w.openEncoder();
            encoder = !encoder;
            break;
          default:
            if (player) quietJobs(w, 1, 1 + dice(6), id);
            if (encoder) quietJobs(w, 3 + dice(2), 1 + dice(6), id);
        }
      }
      faults += w.card.faults;
      lost += !w.allDone() || !w.cleanRun();
      waited += w.card.waitedMs;
    }
    if (with)
      CHECK(before == fails && faults == 0 && lost == 0 && waited == 0 &&
                gTally.quiet(),
            "no old job runs, none is lost, nothing waits");
    else
      CHECK(faults > 0, "an old job runs sooner or later");
    withoutHooks();
  }
  // ---- the recovery over an engine that starts and does not listen ----
  {
    about = name + ", a hang that leaves the engine deaf";
    Driver d = withHooks(apple);
    World w(d);
    w.start(3);
    w.send(3, 1, 1);
    w.work();
    w.send(3, kBad, 1);
    w.work();
    w.card.deaf = 1000;
    w.hang(3);
    CHECK(w.report.outcome == Outcome::Off && w.off.any && !w.up() &&
              w.started() == 0 && w.allDone(),
          "is switched off");
    withoutHooks();
  }
  // ---- an engine of another version: vcn_start_queue is for all of them ----
  {
    about = name + ", an engine that is not VCN 3.0 and does not start";
    static int starts, others;
    starts = others = 0;
    Power p = apple.power;
    p.start = [](void*, void*) -> uint32_t { return ++starts, 7; };
    p.reset = [](void*, void*) -> uint32_t {
      others++;
      return 0;
    };
    p.read = [](void*, uint32_t, uint32_t) -> uint32_t {
      others++;
      return 0;
    };
    World w(apple);
    w.engine[0] &= static_cast<uint8_t>(~kEngineUp);
    wr<const void*>(w.engine, apple.lib.at.pauseDpg, &starts);
    Seen s;
    CHECK(startQueue(p, w.ctx, w.queue[3], s) == 7 && starts == 1 &&
              others == 0 && !s.any(),
          "is left to Apple's driver");
  }
  // ---- queues that the card's firmware runs (virtual machines) ----
  {
    about = name + ", an engine run by the card's firmware";
    static int calls;
    calls = 0;
    Power p = apple.power;
    p.off = p.pause = [](void*) -> uint32_t {
      return static_cast<uint32_t>(++calls);
    };
    p.start = [](void*, void*) -> uint32_t {
      return static_cast<uint32_t>(++calls);
    };
    World w(apple);
    w.ctx[kCtxScheduled] = 1;
    Seen s;
    uint32_t sum = turnOff(p, w.ctx, s) + pause(p, w.ctx, s) +
                   startQueue(p, w.ctx, w.queue[3], s);
    CHECK(sum == 6 && !s.any(), "is left to Apple's driver");
  }
}

static Driver madeUp(const Layout& at) {
  auto p = [](auto f) { return reinterpret_cast<const void*>(f); };
  Driver d{};
  d.lib = {at,
           at.perEngine == kIn6000.perEngine
               ? model::resetEngine<kIn6000.perEngine>
               : model::resetEngine<kIn6800.perEngine>,
           model::ipiOf,
           model::vcnOf,
           model::queueReset,
           model::startQueue,
           p(model::initialize),
           p(model::uninitialize),
           p(model::pauseDpg),
           p(model::decodeInitRing),
           p(model::encodeInitRing)};
  d.madeUp = true;
  d.power.at = at.perEngine == kIn6000.perEngine ? kPowerIn6000 : kPowerIn6800;
  d.power.off = model::uninitialize;
  d.power.pause = model::pauseDpg;
  d.power.pauseDpg = d.lib.pauseDpg;
  d.power.start = model::startQueue;
  d.power.reset = model::queueReset;
  d.power.decodeInitRing = model::decodeInitRing;
  d.power.encodeInitRing = d.lib.encodeInitRing;
  d.power.read = model::readBlock;
  d.power.write = model::writeBlock;
  d.stop = model::stopQueue;
  d.submit = model::submit;
  d.before = kIn6000.initialize - at.initialize;
  d.accelerator = acceleratorReset;
  d.commit[0] = d.commit[1] = channelCommit;
  d.poll = channelPoll;
  const void* both[][2]{{p(model::decodeResetRing), p(model::encodeResetRing)},
                        {p(model::decodeInitRing), p(model::encodeInitRing)}};
  for (int i = 0; i < 2; i++) {
    d.resetRing[i] = both[0][i];
    d.initRing[i] = both[1][i];
    d.resetQueue[i] = p(model::resetFaulted);
    d.fault[i] = p(model::faulted);
    d.idle[i] = p(model::waitForIdle);
    d.frame[i] = p(model::submitFrame);
  }
  return d;
}
static Driver apples(const Image& hw, const Image& accel, const Layout& at) {
  Driver d{};
  d.lib = {at,
           hw.fn<Library::Reset>("_TtlRtsResetEngine"),
           hw.fn<Library::Of>("_ttlGetIpi"),
           hw.fn<Library::Of>("_IpiGetVcnContext"),
           hw.fn<Library::Call>("_vcn_queue_reset"),
           hw.fn<Library::Call>("_vcn_start_queue"),
           hw.fn<void*>("_engine_3_0_dpg_secure_initialize"),
           hw.fn<void*>("_engine_3_0_dpg_uninitialize"),
           hw.fn<void*>("_engine_3_0_pause_dpg"),
           hw.fn<void*>("_queue_decode_3_0_hw_init_ring"),
           hw.fn<void*>("_queue_encode_3_0_hw_init_ring")};
  d.power.at = at.perEngine == kIn6000.perEngine ? kPowerIn6000 : kPowerIn6800;
  d.power.off = hw.fn<Fn>("_engine_3_0_dpg_uninitialize");
  d.power.pause = hw.fn<Fn>("_engine_3_0_pause_dpg");
  d.power.pauseDpg = d.lib.pauseDpg;
  d.power.start = d.lib.start;
  d.power.reset = d.lib.reset;
  d.power.decodeInitRing = hw.fn<Fn>("_queue_decode_3_0_hw_init_ring");
  d.power.encodeInitRing = d.lib.encodeInitRing;
  d.power.read = hw.fn<Power::Read>("_internal_cgs_read_register");
  d.power.write = hw.fn<Power::Write>("_internal_cgs_write_register");
  d.stop = hw.fn<Library::Call>("_vcn_stop_queue");
  d.submit = hw.fn<uint32_t (*)(void*, void*, void*)>("_vcn_submit_frame");
  d.before = kIn6000.initialize - at.initialize;
  d.accelerator = accel.fn<EngineReset>(
      "__ZN26AMDRadeonX6000_AMDHWEngine5resetE18_eAMD_HW_RING_TYPEPj");
  const char* last = "Channel27commitIndirectCommandBufferEP30"
                     "AMD_SUBMIT_COMMAND_BUFFER_INFO";
  for (int i = 0; i < 2; i++)
    d.commit[i] = accel.fn<Commit>(
        (std::string("__ZN32AMDRadeonX6000_AMDVCN2") + (i ? "Enc" : "Dec") +
         last)
            .c_str());
  d.poll = accel.fn<Poll>(
      "__ZN27AMDRadeonX6000_AMDHWChannel23checkForTimestampUpdateEv");
  for (int i = 0; i < 2; i++) {
    std::string ring = i == 0 ? "_queue_decode_3_0_" : "_queue_encode_3_0_";
    auto of = [&](const char* n) { return hw.fn<void*>((ring + n).c_str()); };
    d.resetRing[i] = of("hw_reset_ring");
    d.initRing[i] = of("hw_init_ring");
    d.resetQueue[i] = of("reset_queue");
    d.fault[i] = of("pf_status");
    d.requirePause[i] = of("require_dpg_pause");
    d.idle[i] = of("wait_for_idle");
    d.frame[i] = of("submit_frame");
  }
  return d;
}

int main(int argc, char** argv) {
  if (argc == 1) {
    Driver a = madeUp(kIn6000), b = madeUp(kIn6800);
    checks(a, "made up, X6000HWLibs");
    checks(b, "made up, X6800HWLibs");
    for (Driver* d : {&a, &b}) {
      std::string name =
          d == &a ? "made up, X6000HWLibs" : "made up, X6800HWLibs";
      powerChecks(*d, name);
      Driver h = withHooks(*d);
      checks(h, name + ", with the power hooks");
      withoutHooks();
    }
    about = "a reset of an engine that is not video";
    World w(a);
    w.start(1);
    wr<uint32_t>(w.accel, kEngineType, 10);
    w.hang(1);
    CHECK(w.report.outcome == Outcome::None && !w.running(1) && !w.off.any,
          "goes through untouched, and is not in the record");
    about = "a reset that Apple's driver cannot do";
    for (bool hooks : {true, false}) {
      World v(a);
      v.hooks = hooks;
      v.start(1);
      v.send(1, kBad, 1);
      v.work();
      World::refuses = true;
      v.hang(1);
      World::refuses = false;
      CHECK(v.report.outcome == Outcome::Off && v.off.has(v.channel[0]) &&
                v.ringsEnabled == 1 && v.allDone(),
            "does not close the card to every program");
    }
    about = "a hardware library that is not known";
    World u(a);
    u.hooks = false;
    u.start(1);
    u.send(1, kBad, 1);
    u.work();
    u.hang(1);
    CHECK(u.report.outcome == Outcome::Off && u.off.has(u.channel[0]) &&
              u.allDone(),
          "the engine is switched off at the first hang");
  } else if (argc == 3) {
    bool is6800 = strstr(argv[1], "X6800HWLibs") != nullptr;
    Image hw(argv[1]), accel(argv[2]);
    Driver d = apples(hw, accel, is6800 ? kIn6800 : kIn6000);
    std::string name = is6800 ? "Apple's X6800HWLibs" : "Apple's X6000HWLibs";
    checks(d, name);
    powerChecks(d, name);
    Driver h = withHooks(d);
    checks(h, name + ", with the power hooks");
  } else {
    fprintf(stderr, "usage: see the head of recover_test.cpp\n");
    return 2;
  }
  // ---- the hooks' own memory ----
  about = "two cards at once";
  Passes passes;
  Engines engines;
  int a = 0, b = 0;
  Passes::Pass* pa = passes.enter(&a);
  Passes::Pass* pb = passes.enter(&b);
  CHECK(pa != nullptr && pb != nullptr && pa != pb && passes.of(&a) == pa &&
            passes.of(&b) == pb,
        "each reset has its own answer");
  Passes::leave(pa);
  CHECK(passes.of(&a) == nullptr && passes.of(&b) == pb,
        "and gives it back when it is done");
  CHECK(engines.of(&a) != engines.of(&b) && engines.of(&a) == engines.of(&a),
        "each engine has its own count");
  int more[4];
  CHECK(engines.of(&more[0]) && engines.of(&more[1]) && !engines.of(&more[2]),
        "and a fifth engine is not touched");
  printf("%s\n", fails == 0 ? "ALL PASSED" : "SOME FAILED");
  return fails != 0;
}
