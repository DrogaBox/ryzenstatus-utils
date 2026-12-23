//
//  recover_logic.hpp - brings a hung video engine (VCN 3.0) back to work. No
//  kernel parts: kern_start.cpp hooks Apple's driver with it, and
//  tests/recover_test.cpp runs it on a made-up engine, with the order of calls
//  of Apple's driver or with Apple's own functions.
//
//  What Apple's driver does. When a video job makes no progress for seconds,
//  IOAcceleratorFamily2 declares its channel hung. The accelerator
//  (AMDRadeonX6000) pauses its scheduler and calls AMDHWEngine::reset for the
//  ring, which goes through TtlRtsResetEngine of the hardware library to its
//  vcn_queue_reset. That one stops the queue without waiting for it, and powers
//  the engine down if no other queue of it was running. Then the accelerator
//  sends the unfinished work again, except the program's that hung. But nobody
//  starts the queue again: the work goes to a stopped one, hangs, and the video
//  engine is dead for every program that had it open, until all of them have
//  closed it.
//
//  What is added here, only inside that call, once Apple's code has done its
//  part: the other queues of the same engine are stopped the same way, so the
//  engine powers down whole, which is what frees a hung VCN (Linux does the
//  same with every ring), and then all that were running are started, with the
//  function Apple starts them with. Both functions are what the driver runs at
//  each sleep and at the first and the last use of the engine. The accelerator
//  is then told that the other channels lost their work too, so that it sends
//  it again as it does with the first.
//
//  The place in the ring. The hardware's read and write pointers go back to 0
//  at a start, and the only copy the driver keeps is the queue's frame number.
//  The decode ring's start clears it; the encode rings' clears it only when the
//  ring was off altogether, so it is cleared here. The accelerator keeps no
//  place of its own, only the stamps of the work it sent.
//
//  Locks and threads. The accelerator calls the reset with its own lock held,
//  the one it also starts, stops and feeds the queues under, on the thread
//  that then sends the work again. So nothing else is in the engine meanwhile,
//  and there is nothing to lock here. Two cards can be in it at once: what is
//  known about an engine is kept apart, by its context.
//
//  Anything that is not exactly the engine that was read is left as Apple's
//  driver leaves it.
//
#pragma once
#include <stddef.h>
#include <stdint.h>
#include <string.h>

namespace vcnrecover {

// ---- the objects of the hardware library ----
constexpr size_t kHandleClient = 0;  // a queue as the accelerator knows it
constexpr size_t kHandleEngine = 4;
constexpr size_t kHandleQueue = 8;
constexpr uint32_t kClientVcn = 9;
constexpr size_t kIpiEngines = 48;  // the VCN module: a list of engines, each
constexpr size_t kIpiCtx = 8;       // with its context
constexpr size_t kIpiReset = 96;    // and its functions
constexpr size_t kCtxEngine = 16;
constexpr size_t kCtxManager = 24;
constexpr size_t kCtxScheduled = 44;  // byte: the card's firmware runs the
                                      // queues (virtual machines), not these
constexpr uint32_t kEngineUp = 0x1;
constexpr uint32_t kEngineForced = 0x10;  // stop without waiting
constexpr size_t kManagerStarted = 0;     // how many queues are started
constexpr size_t kManagerQueues = 32;     // by queue type, from 1
constexpr size_t kQueues = 7;
constexpr uint32_t kQueueStarted = 0x1;
constexpr uint32_t kQueuePageFault = 0x2;
constexpr size_t kQueueCtx = 8;
constexpr size_t kQueueType = 16;
constexpr size_t kQueueFrame = 80;  // the next frame's place in the ring
constexpr size_t kQueueInitRing = 120;

template <typename T>
inline T rd(const void* p, size_t at) {
  T v;
  memcpy(&v, static_cast<const uint8_t*>(p) + at, sizeof(v));
  return v;
}
template <typename T>
inline void wr(void* p, size_t at, T v) {
  memcpy(static_cast<uint8_t*>(p) + at, &v, sizeof(v));
}

// One hardware library: where its objects differ from the other's, and its
// functions (kext/recover_code.txt), found in memory.
struct Layout {
  size_t perEngine;  // bytes of an engine in the module's list
  size_t initialize, uninitialize, pauseDpg;  // in the engine
};
constexpr Layout kIn6000{328, 1016, 1024, 1064};
constexpr Layout kIn6800{320, 936, 944, 984};
struct Library {
  using Reset = uint32_t (*)(void* ttl, void* handle);
  using Call = uint32_t (*)(void* ctx, void* queue);
  using Of = void* (*)(void*);
  Layout at;
  Reset resetEngine;  // Apple's TtlRtsResetEngine, not the hook
  Of ipiOf, vcnOf;    // ttlGetIpi, IpiGetVcnContext
  Call reset;         // vcn_queue_reset
  Call start;         // vcn_start_queue
  const void* initialize;
  const void* uninitialize;
  const void* pauseDpg;
  const void* decodeInitRing;
  const void* encodeInitRing;
};

// ---- how often ----
// A film that hangs the engine at every try must not keep the accelerator
// busy with restarts: three hangs with less than ten minutes between them, or
// ten since the Mac started, and the rest is left to Apple's driver alone. An
// engine that did not come back is not tried again.
constexpr uint32_t kMostInARow = 3;
constexpr uint32_t kMost = 10;
constexpr uint64_t kForgetMs = 10 * 60 * 1000;
struct Limits {
  uint32_t inARow = 0;
  uint32_t total = 0;
  uint64_t last = 0;  // ms of the last hang
  bool ended = false;
};
// A hang at `now`: null when the engine may be restarted, else why not.
inline const char* hang(Limits& l, uint64_t now) {
  if (now - l.last >= kForgetMs) l.inARow = 0;
  l.last = now;
  if (l.ended) return "it did not come back the last time";
  if (l.inARow >= kMostInARow) return "it hung too many times in a few minutes";
  if (l.total >= kMost) return "it hung too many times since the Mac started";
  return nullptr;
}

// ---- one hang ----
enum class Outcome : uint8_t {
  None,       // no video queue was reset
  Restarted,  // the engine works again
  Failed,     // it did not start
  Left,       // only Apple's part was done; why says the reason
};
struct Report {
  Outcome outcome = Outcome::None;
  const char* why = "";
  uint32_t queues = 0;  // started again
  bool resend = false;  // the engine's other channels lost their work
};

constexpr const char* kUnknown = "this version does not know this video engine";

struct Running {
  void* queue[kQueues]{};
  size_t count = 0;
};
// Null when the engine and its queues are the ones that were read, all that
// run are in `r`, and the hung one is among them; else what is different.
inline const char* studied(const Library& lib, void* ctx, void* queue,
                           Running& r) {
  if (ctx == nullptr || queue == nullptr) return "there is no such queue";
  void* engine = rd<void*>(ctx, kCtxEngine);
  void* manager = rd<void*>(ctx, kCtxManager);
  if (engine == nullptr || manager == nullptr) return "there is no such queue";
  if (rd<uint8_t>(ctx, kCtxScheduled) != 0 ||
      rd<const void*>(engine, lib.at.initialize) != lib.initialize ||
      rd<const void*>(engine, lib.at.uninitialize) != lib.uninitialize ||
      rd<const void*>(engine, lib.at.pauseDpg) != lib.pauseDpg)
    return kUnknown;
  if ((rd<uint32_t>(engine, 0) & (kEngineUp | kEngineForced)) != kEngineUp)
    return "it was not running";
  bool hung = false;
  for (size_t i = 0; i < kQueues; i++) {
    void* q = rd<void*>(manager, kManagerQueues + i * sizeof(void*));
    if (q == nullptr) continue;
    uint32_t flags = rd<uint32_t>(q, 0);
    if ((flags & kQueueStarted) == 0) continue;
    const void* init = rd<const void*>(q, kQueueInitRing);
    if (rd<void*>(q, kQueueCtx) != ctx ||
        rd<uint32_t>(q, kQueueType) != i + 1 ||
        (init != lib.decodeInitRing && init != lib.encodeInitRing))
      return kUnknown;
    if (q == queue)
      hung = true;
    else if ((flags & kQueuePageFault) != 0)
      return "another of its queues has a fault of its own";
    r.queue[r.count++] = q;
  }
  if (!hung) return "the queue was not running";
  if (rd<uint32_t>(manager, kManagerStarted) != r.count)
    return "its count of queues is not right";
  return nullptr;
}

// A video queue that hung. `apple` does the driver's part, and what it answers
// is the answer, always.
template <typename Apple>
inline uint32_t reset(const Library& lib, void* ctx, void* queue, Limits& l,
                      uint64_t now, Report& report, Apple apple) {
  Running run;
  report = {Outcome::Left, studied(lib, ctx, queue, run), 0, false};
  bool known = report.why == nullptr;
  bool fault = known && (rd<uint32_t>(queue, 0) & kQueuePageFault) != 0;
  if (known) report.why = hang(l, now);
  uint32_t result = apple();
  if (!known) return result;
  if (result != 0) {
    report.why = "Apple's driver could not stop it";
    return result;
  }
  if (fault) {
    // A bad address, not a hang: Apple's part waits for the engine to report
    // it and starts the ring again by itself, without the frame number when
    // it is an encode ring.
    report.why = "Apple's driver repaired it (a bad address)";
    if ((rd<uint32_t>(queue, 0) & kQueuePageFault) == 0)
      wr<uint32_t>(queue, kQueueFrame, 0);
    else
      report.why = "Apple's driver could not repair a bad address";
    return result;
  }
  if (report.why != nullptr) return result;
  l.inARow++;
  l.total++;
  for (size_t i = 0; i < run.count; i++)
    if (run.queue[i] != queue) lib.reset(ctx, run.queue[i]);
  void* engine = rd<void*>(ctx, kCtxEngine);
  bool off = (rd<uint32_t>(engine, 0) & kEngineUp) == 0;
  bool up = true;
  for (size_t i = 0; i < run.count && up; i++) {
    void* q = run.queue[i];
    if ((rd<uint32_t>(q, 0) & kQueueStarted) != 0) continue;
    lib.start(ctx, q);
    up = (rd<uint32_t>(engine, 0) & kEngineUp) != 0;
    if (up) {
      wr<uint32_t>(q, kQueueFrame, 0);
      report.queues++;
    } else {
      lib.reset(ctx, q);  // Apple's start marks it as running all the same
    }
  }
  report.resend = up;
  report.outcome = off && up ? Outcome::Restarted : Outcome::Failed;
  report.why = off ? "it did not start" : "it did not power down";
  if (report.outcome == Outcome::Failed) l.ended = true;
  return result;
}

// ---- the accelerator's side ----
constexpr size_t kEngineType = 12;
constexpr uint32_t kVcn0 = 8, kVcn1 = 9;
constexpr size_t kEngineRings = 72;  // how many rings it has
constexpr size_t kMostRings = 14;
constexpr size_t kEngineChannels = 192;
constexpr size_t kChannelIndex = 288;  // of its virtual functions

// The channels of an engine, as the bits AMDHWEngine::reset answers with.
inline uint32_t channelsOf(void* engine) {
  uint32_t bits = 0;
  uint32_t rings = rd<uint32_t>(engine, kEngineRings);
  for (size_t i = 0; i < rings && i < kMostRings; i++) {
    void* channel = rd<void*>(engine, kEngineChannels + i * sizeof(void*));
    if (channel == nullptr) continue;
    auto index = rd<uint32_t (*)(void*)>(rd<void*>(channel, 0), kChannelIndex);
    uint32_t bit = index(channel);
    if (bit < 32) bits |= 1u << bit;
  }
  return bits;
}

// The resets that are going on, by the thread that makes them: how the hook in
// the hardware library knows that the accelerator asked, and answers it.
struct Passes {
  static constexpr size_t kMany = 4;
  struct Pass {
    const void* thread;
    Report report;
  } pass[kMany]{};
  Pass* enter(const void* thread) {
    for (Pass& p : pass) {
      const void* nobody = nullptr;
      if (__atomic_compare_exchange_n(&p.thread, &nobody, thread, false,
                                      __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) {
        p.report = {};
        return &p;
      }
    }
    return nullptr;
  }
  Pass* of(const void* thread) {
    for (Pass& p : pass)
      if (__atomic_load_n(&p.thread, __ATOMIC_RELAXED) == thread) return &p;
    return nullptr;
  }
  static void leave(Pass* p) {
    __atomic_store_n(&p->thread, static_cast<const void*>(nullptr),
                     __ATOMIC_RELEASE);
  }
};

// The hook of AMDHWEngine::reset. `mask` is where it answers with the channels
// that lost their work.
using EngineReset = bool (*)(void* engine, uint32_t ring, uint32_t* mask);
inline bool resetEngine(EngineReset apple, Passes& passes, const void* thread,
                        void* engine, uint32_t ring, uint32_t* mask,
                        Report& report) {
  uint32_t type = rd<uint32_t>(engine, kEngineType);
  Passes::Pass* pass =
      type == kVcn0 || type == kVcn1 ? passes.enter(thread) : nullptr;
  if (pass == nullptr) return apple(engine, ring, mask);
  bool done = apple(engine, ring, mask);
  report = pass->report;
  Passes::leave(pass);
  if (done && report.resend) *mask |= channelsOf(engine);
  return done;
}

// What is known of each engine, by its context.
struct Engines {
  static constexpr size_t kMany = 4;
  struct Entry {
    const void* ctx;
    Limits limits;
  } entry[kMany]{};
  Limits* of(const void* ctx) {
    for (Entry& e : entry) {
      const void* was = nullptr;
      if (__atomic_compare_exchange_n(&e.ctx, &was, ctx, false,
                                      __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE) ||
          was == ctx)
        return &e.limits;
    }
    return nullptr;
  }
};

// The hook of TtlRtsResetEngine. Only a reset the accelerator is waiting for,
// on this thread, gets more than Apple's function.
inline uint32_t resetEngineQueue(const Library& lib, Passes& passes,
                                 Engines& engines, const void* thread,
                                 void* ttl, void* handle, uint64_t now) {
  auto apple = [&] { return lib.resetEngine(ttl, handle); };
  Passes::Pass* pass = passes.of(thread);
  if (pass == nullptr || ttl == nullptr || handle == nullptr ||
      rd<uint32_t>(handle, kHandleClient) != kClientVcn)
    return apple();
  void* ipi = lib.ipiOf(ttl);
  void* vcn = ipi != nullptr ? lib.vcnOf(ipi) : nullptr;
  auto list = vcn != nullptr ? rd<const uint8_t*>(vcn, kIpiEngines) : nullptr;
  if (list == nullptr) return apple();
  list += lib.at.perEngine * rd<uint32_t>(handle, kHandleEngine);
  void* ctx = rd<void*>(list, kIpiCtx);
  Limits* limits = engines.of(ctx);
  if (rd<Library::Call>(list, kIpiReset) != lib.reset || limits == nullptr) {
    pass->report = {Outcome::Left, kUnknown, 0, false};
    return apple();
  }
  return reset(lib, ctx, rd<void*>(handle, kHandleQueue), *limits, now,
               pass->report, apple);
}

}  // namespace vcnrecover
