//
//  power_logic.hpp - keeps Apple's driver from sending work to a video engine
//  (VCN 3.0) that is not listening. No kernel parts: recover.cpp hooks three
//  functions of the hardware library with it, and tests/recover_test.cpp runs
//  it on a made-up engine, also under Apple's own functions.
//
//  What the engine does. It rests with its power cut and wakes up by itself
//  when there is something in the decode ring. The encode rings only work
//  while the driver has asked it not to rest ("pause") and it said yes. The
//  driver asks when the first encoder opens and lets go when the last one
//  closes, and the last user of all turns the engine off.
//
//  What goes wrong in Apple's driver:
//    1. engine_3_0_pause_dpg asks, and then writes both pointers of the decode
//       ring from the copy that the firmware and the driver share. When a
//       decoder closes while an encoder is open, the driver clears that copy
//       and not the pointers. The two halves of the copy have different
//       writers, so they can come back different, and then the engine runs old
//       jobs of a decoder that is gone, from memory that was given back. Linux
//       holds the engine while it writes them, and Apple's driver does it too
//       when it starts the decode ring, but not here.
//    2. engine_3_0_dpg_uninitialize waits up to 5 s for the engine to rest and
//       gives up. The engine stays marked as started, so the next program gets
//       it as it is, without loading it again.
//    3. engine_3_0_pause_dpg waits for it another 5 s, does not even ask, and
//       answers that it is done. The next job is never read.
//  The three are in the reports of 23 December 2026: a stop and a start of 5 s
//  each, no load of the engine in between, and then in the registers a pause
//  that nobody asked for, the job in its ring and the decode ring with its
//  pointers at 0x3ff0 and 0.
//
//  And one more of the same kind, read in the code and not seen on a card:
//    4. queue_encode_3_0_hw_init_ring puts the pointers of an encode ring back
//       to 0, but the driver's own place in it only when the engine was off
//       before. When a decoder kept it on, the first job of the new encoder
//       goes after those of the closed one, and the engine runs them all again.
//
//  What is done here, one for each:
//    1. with no decoder open, the decode ring is emptied with Apple's own
//       start of it, which holds the engine meanwhile: when the pause is
//       given, and when the decoder closes under an encoder;
//    2. an engine that does not rest in a second is turned off without
//       waiting, the way Apple's reset does it, so the next start cuts its
//       power and loads it again;
//    3. a pause that was not given is an error. The start is tried once more
//       with the engine loaded again, and if that fails too the program is told
//       that there is no video engine, instead of leaving its work there;
//    4. the place in the ring goes back to 0 with the pointers.
//
//  The accelerator calls all of this with its lock held, on a thread that may
//  sleep: Apple's waits sleep too, 1 ms at a time.
//
#pragma once
#include "recover_logic.hpp"

namespace vcnrecover {

// The engine's registers, in words from the start of its block.
constexpr uint32_t kBlock = 1;
constexpr uint32_t kRegPower = 4;
constexpr uint32_t kPowerMask = 3, kPowerRests = 1;
constexpr uint32_t kRegPause = 20;
constexpr uint32_t kPauseAsked = 4, kPauseGiven = 8;
constexpr uint32_t kRegDecodeRead = 736, kRegDecodeWrite = 737;
// The copy of the decode ring's pointers, in the memory the firmware shares.
constexpr size_t kSharedRead = 48, kSharedWrite = 52;
constexpr uint32_t kPointer = 0x7FFFFFFF;

constexpr uint32_t kEngineAlone = 0x80;  // one ring for everything: not these
constexpr uint32_t kDecode = 1;          // the decode ring's queue type

constexpr uint64_t kRestMs = 1000;  // a whole session takes 14 ms
constexpr uint64_t kGiveMs = 1000;
constexpr uint64_t kDrainMs = 100;
constexpr uint64_t kAppleGaveUpMs = 4000;  // its waits last 5 s

struct PowerLayout {
  size_t paused;    // what the driver believes, in the engine
  size_t shared;    // the memory shared with the firmware
  size_t pauseDpg;  // the function that pauses it
};
constexpr PowerLayout kPowerIn6000{860, 904, kIn6000.pauseDpg};
constexpr PowerLayout kPowerIn6800{780, 824, kIn6800.pauseDpg};

using Fn = uint32_t (*)(void* object);
struct Power {
  using Read = uint32_t (*)(void* ctx, uint32_t block, uint32_t reg);
  using Write = uint32_t (*)(void* ctx, uint32_t block, uint32_t reg,
                             uint32_t value);
  PowerLayout at;
  Fn off;    // Apple's engine_3_0_dpg_uninitialize, of a context, not the hook
  Fn pause;  // Apple's engine_3_0_pause_dpg, of a context, not the hook
  const void* pauseDpg;  // the same, as an engine of this version has it
  Library::Call start;   // Apple's vcn_start_queue, not the hook
  Library::Call reset;   // vcn_queue_reset
  Fn decodeInitRing;     // queue_decode_3_0_hw_init_ring, of a queue
  const void* encodeInitRing;
  Read read;
  Write write;
  bool look;          // leave the ring of a decoder that closed as Apple's
                      // driver does, to see what the copy comes back with
  uint64_t (*now)();  // ms
  void (*sleep)();    // 1 ms
};

// What was seen in one call, for the VCNPower property.
struct Seen {
  bool pause = false;    // an encoder asked, with no decoder open
  bool uneven = false;   // the two halves of the copy were different, or the
                         // pointers of a decode ring that nobody uses
  bool forced = false;   // it did not rest, and was turned off without waiting
  bool retried = false;  // started twice
  bool refused = false;  // not started: the program is told
  // of the first of those, before anything was changed
  bool looked = false;
  uint32_t power = 0, asked = 0, read = 0, write = 0;
  uint32_t sharedRead = 0, sharedWrite = 0;
  bool any() const { return pause || uneven || forced || retried || refused; }
};

inline void* engineOf(void* ctx) { return rd<void*>(ctx, kCtxEngine); }
inline uint32_t reg(const Power& p, void* ctx, uint32_t r) {
  return p.read(ctx, kBlock, r);
}
inline void look(const Power& p, void* ctx, Seen& s) {
  if (s.looked) return;
  s.looked = true;
  s.power = reg(p, ctx, kRegPower);
  s.asked = reg(p, ctx, kRegPause);
  s.read = reg(p, ctx, kRegDecodeRead);
  s.write = reg(p, ctx, kRegDecodeWrite);
  void* shared = rd<void*>(engineOf(ctx), p.at.shared);
  if (shared == nullptr) return;
  s.sharedRead = rd<uint32_t>(shared, kSharedRead);
  s.sharedWrite = rd<uint32_t>(shared, kSharedWrite);
}
template <typename Done>
inline bool within(const Power& p, uint64_t ms, Done done) {
  uint64_t from = p.now();
  while (!done()) {
    if (p.now() - from >= ms) return done();
    p.sleep();
  }
  return true;
}
inline bool rests(const Power& p, void* ctx) {
  return (reg(p, ctx, kRegPower) & kPowerMask) == kPowerRests;
}
inline void* queueOf(void* ctx, uint32_t type) {
  void* manager = rd<void*>(ctx, kCtxManager);
  return rd<void*>(manager, kManagerQueues + (type - 1) * sizeof(void*));
}
inline bool started(const void* queue) {
  return queue != nullptr && (rd<uint32_t>(queue, 0) & kQueueStarted) != 0;
}
inline bool encoding(const Power& p, void* ctx) {
  for (uint32_t type = kDecode + 1; type <= kQueues; type++) {
    const void* q = queueOf(ctx, type);
    if (started(q) && rd<const void*>(q, kQueueInitRing) == p.encodeInitRing)
      return true;
  }
  return false;
}

// The hook of engine_3_0_dpg_uninitialize: the last user is gone.
inline uint32_t turnOff(const Power& p, void* ctx, Seen& s) {
  void* engine = engineOf(ctx);
  if ((rd<uint32_t>(engine, 0) & kEngineForced) != 0 ||
      rd<uint8_t>(ctx, kCtxScheduled) != 0)
    return p.off(ctx);
  // What Apple's function waits for. When it is there it does not wait.
  bool quiet = within(p, kRestMs, [&] {
    if (!rests(p, ctx)) return false;
    uint32_t write = reg(p, ctx, kRegDecodeWrite);
    return (reg(p, ctx, kRegDecodeRead) & write) == write;
  });
  if (quiet && p.off(ctx) == 0) return 0;
  look(p, ctx, s);
  s.forced = true;
  wr<uint32_t>(engine, 0, rd<uint32_t>(engine, 0) | kEngineForced);
  uint32_t r = p.off(ctx);
  wr<uint32_t>(engine, 0, rd<uint32_t>(engine, 0) & ~kEngineForced);
  return r;
}

// The hook of engine_3_0_pause_dpg, which runs at every start and stop of a
// queue. Not 0 when an encoder needs the pause and does not have it.
inline uint32_t pause(const Power& p, void* ctx, Seen& s) {
  void* engine = engineOf(ctx);
  uint32_t flags = rd<uint32_t>(engine, 0);
  if (rd<uint8_t>(ctx, kCtxScheduled) != 0 || (flags & kEngineAlone) != 0)
    return p.pause(ctx);
  bool was = rd<uint32_t>(engine, p.at.paused) != 0;
  bool wanted = encoding(p, ctx);
  void* decode = queueOf(ctx, kDecode);
  void* shared = rd<void*>(engine, p.at.shared);
  bool empty = decode != nullptr && shared != nullptr && !started(decode) &&
               rd<Fn>(decode, kQueueInitRing) == p.decodeInitRing;

  // The decoder closed under an encoder, or the encoder is closing after it.
  // The registers only say something while the engine is awake.
  if (was && empty && !p.look &&
      (flags & (kEngineUp | kEngineForced)) == kEngineUp &&
      (reg(p, ctx, kRegPause) & kPauseGiven) != 0) {
    bool drained = within(p, kDrainMs, [&] {
      return reg(p, ctx, kRegDecodeRead) == reg(p, ctx, kRegDecodeWrite);
    });
    if (!drained) {
      look(p, ctx, s);
      s.uneven = true;
    }
    if (!drained || reg(p, ctx, kRegDecodeRead) != 0) p.decodeInitRing(decode);
  }
  if (was || !wanted) return p.pause(ctx);

  // The first encoder opens.
  if ((flags & kEngineUp) == 0) return 1;
  uint32_t before = reg(p, ctx, kRegPause) & ~(kPauseAsked | kPauseGiven);
  if (!empty) {
    // With a decoder at work Apple's way is right: the firmware keeps the copy
    // up to date. Only its answer is not to be believed.
    uint64_t from = p.now();
    uint32_t r = p.pause(ctx);
    uint32_t now = reg(p, ctx, kRegPause);
    if ((now & kPauseGiven) != 0 ||
        ((now & kPauseAsked) != 0 && p.now() - from < kAppleGaveUpMs))
      return r;
  } else {
    s.pause = true;
    if (within(p, kRestMs, [&] { return rests(p, ctx); })) {
      p.write(ctx, kBlock, kRegPause, before | kPauseAsked);
      if (within(p, kGiveMs,
                 [&] { return (reg(p, ctx, kRegPause) & kPauseGiven) != 0; })) {
        if (((rd<uint32_t>(shared, kSharedRead) ^
              rd<uint32_t>(shared, kSharedWrite)) &
             kPointer) != 0) {
          look(p, ctx, s);
          s.uneven = true;
        }
        p.decodeInitRing(decode);
        wr<uint32_t>(engine, p.at.paused, 1);
        return 0;
      }
    }
  }
  look(p, ctx, s);
  p.write(ctx, kBlock, kRegPause, before);
  wr<uint32_t>(engine, p.at.paused, 0);
  return 1;
}

// The hook of vcn_start_queue. Apple's marks the queue as started whatever
// happens, so one that did not start is stopped again here. The library uses
// the same function for older engines (the RX 5000 have VCN 2): not those.
inline uint32_t startQueue(const Power& p, void* ctx, void* queue, Seen& s) {
  if (ctx == nullptr || queue == nullptr ||
      rd<uint8_t>(ctx, kCtxScheduled) != 0 || started(queue))
    return p.start(ctx, queue);
  void* engine = engineOf(ctx);
  if (rd<const void*>(engine, p.at.pauseDpg) != p.pauseDpg)
    return p.start(ctx, queue);
  auto isUp = [&] { return (rd<uint32_t>(engine, 0) & kEngineUp) != 0; };
  for (bool again = false;; again = true) {
    uint32_t r = p.start(ctx, queue);
    if (r == 0 && isUp()) {
      if (rd<const void*>(queue, kQueueInitRing) == p.encodeInitRing)
        wr<uint32_t>(queue, kQueueFrame, 0);
      return 0;
    }
    look(p, ctx, s);
    // Apple's reset does not stop a queue marked with a bad address, it starts
    // its ring again. This one has not run: the mark is of an earlier job.
    wr<uint32_t>(queue, 0, rd<uint32_t>(queue, 0) & ~kQueuePageFault);
    p.reset(ctx, queue);
    // Still up: others are using it, and only this one goes without.
    if (again || started(queue) || isUp()) {
      s.refused = true;
      return r != 0 ? r : 1;
    }
    s.retried = true;
  }
}

}  // namespace vcnrecover
