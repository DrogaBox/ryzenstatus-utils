//
//  block_ctl.hpp - the JPEG block on and off, what a picture that never
//  finishes leaves behind, and what the Mac's sleep does to it. No kernel call
//  in here: kern_start.cpp includes it in the kext, and tests/block_test.cpp on
//  the host, against a made-up JPEG module that runs the driver's own order of
//  calls. Needs: gIdle, gPool, gCreated, gStarted, gStuck, gGone, gTtl,
//  gPowerResolved, gPowerOns, gFailures, gSleeps, gResets, gHealth;
//  findJpegModule, jpegQueue, jpegEngineUp, fnNotifyEngine, powerAsk,
//  powerGiveBack, publish, say, nowMs, and idleCancel() (drops the pending
//  timer). Every function here runs with the lock held, blockAsleep and
//  blockSleepBegins excepted.
//
//  A picture that never finishes. Linux takes the block down and brings it up
//  again (jpeg_v3_0_stop, jpeg_v3_0_start). The driver has the same steps, but
//  not for a queue that is busy: jpeg_stop_queue asks the ring first, and while
//  a job hangs in it stops nothing and leaves everything marked as running. So
//  blockDown first calls the driver's own reset of the ring and the decoder
//  (what it does after a page fault), then stops the queue; and if the ring
//  still says busy, stops it with that question answered for it. With the queue
//  gone the driver takes the engine down (reset of its memory interface, clocks
//  and power off), and the next picture brings it up from nothing.
//  health_logic.hpp says how often.
//
//  Sleep. The driver stops only its own video queues before the card loses
//  power; it does not know about the JPEG queue. A block left on would come
//  back without its registers while HWLibs still has it down as running, and
//  jpeg_start_queue starts nothing that is running already: every picture after
//  the wake would time out. So before the sleep the queue is stopped and the
//  power given back, as after two idle seconds; from that moment until the
//  whole system is awake no client gets the block (LOAD answers JA_BUSY, which
//  the plug-in waits out), and the first picture after it starts the block from
//  nothing.
//

// Set by the power notification before it waits for the lock, so that nothing
// new begins while it waits.
static uint32_t gAsleep = 0;

static bool blockAsleep() {
  return __atomic_load_n(&gAsleep, __ATOMIC_SEQ_CST) != 0;
}
static void blockSleepBegins() {
  __atomic_store_n(&gAsleep, 1, __ATOMIC_SEQ_CST);
}

// The queue could not be stopped: before the next picture it is tried again.
static bool gLeftUp = false;

// True while no picture may be sent to the block.
static bool blockResting() {
  return gStuck || jhealth::resting(gHealth, nowMs());
}

// The state to show while the block is off.
static const char* blockRestText() {
  if (gStuck || gHealth.ended)
    return "stuck: no more jobs until the next restart";
  if (gPool == nullptr) return "off: no buffers";
  if (blockAsleep()) return "asleep, block off";
  if (blockResting()) return "paused for a minute: two pictures did not finish";
  return "ready, block off";
}

static uint32_t queueSaysIdle(void*) { return 0; }

// Stops the queue and takes the engine down, whatever state they are in.
// `hung`: a job is known to hang in it. False when it is still up after that.
static bool blockDown(const char* why, bool hung) {
  if (!findJpegModule(gTtl, true)) return false;
  void* queue = jpegQueue();
  if (queue == nullptr) return false;
  uint8_t* q = static_cast<uint8_t*>(queue);
  t_queueOp reset, idle;
  memcpy(&reset, q + jl::kQResetQueue, sizeof(reset));
  memcpy(&idle, q + jl::kQWaitIdle, sizeof(idle));
  if (hung) {
    uint32_t rc = reset(queue);
    if (rc != 0) say("%s: queue reset returned 0x%x", why, rc);
  }
  uint32_t rc =
      fnNotifyEngine(gTtl, jl::kQueueTypeJpegDecode, 0, jl::kEventStop);
  if (rc != 0) {
    const t_queueOp yes = queueSaysIdle;
    memcpy(q + jl::kQWaitIdle, &yes, sizeof(yes));
    uint32_t again =
        fnNotifyEngine(gTtl, jl::kQueueTypeJpegDecode, 0, jl::kEventStop);
    memcpy(q + jl::kQWaitIdle, &idle, sizeof(idle));
    say("%s: queue stop returned 0x%x, forced: 0x%x", why, rc, again);
    rc = again;
  }
  return rc == 0 && !jpegEngineUp(queue);
}

// Stops the queue, then gives the power back (Linux's order); both are tried
// whatever the other returned.
static void blockOff(const char* why, bool hung = false) {
  if (!gIdle.on) return;
  gIdle.on = false;
  if (gStarted) {
    gLeftUp = !blockDown(why, hung);
    if (gLeftUp) say("%s: the queue is still up", why);
    gStarted = false;
  }
  powerGiveBack(why);
  publish(blockRestText());
}

// A picture did not finish, or the block did not start: takes it down and
// counts it. The caller's job is over either way.
static void blockFailed(const char* why) {
  jhealth::failed(gHealth, nowMs());
  gResets++;
  say("%s: block reset, failure %u of %u (%u in a row)%s", why, gHealth.recent,
      jhealth::kMost, gHealth.inRow,
      gHealth.ended    ? "; no more jobs until the next restart"
      : blockResting() ? "; resting for a minute"
                       : "");
  blockOff(why, true);
}

// The idle timer fired with the block off. During a rest, how many ms are left
// of it; when it is over, says so in the state.
static uint64_t blockRestTick() {
  if (gHealth.restUntil == 0 || gHealth.ended || gGone || !gCreated) return 0;
  uint64_t now = nowMs();
  if (now < gHealth.restUntil) return gHealth.restUntil - now;
  gHealth.restUntil = 0;
  publish(blockRestText());
  return 0;
}

// The driver goes away: nothing of its queue is remembered.
static void blockForget() {
  gHealth = jhealth::Health{};
  gLeftUp = false;
  gStuck = false;
}

// Powers the block and starts its queue, unless it is on already.
static bool blockOn() {
  if (blockAsleep()) return false;
  if (gIdle.on) return true;
  if (gGone || blockResting() || !gPowerResolved || !gCreated ||
      gTtl == nullptr || !findJpegModule(gTtl, true))
    return false;
  if (!powerAsk()) {
    powerGiveBack("power request failed");
    gFailures++;
    return false;
  }
  gIdle.on = true;
  gPowerOns++;
  gStarted = true;  // even on failure, so that blockOff sends the stop
  if (gLeftUp) gLeftUp = !blockDown("left up", true);
  uint32_t rc = gLeftUp ? 0xffffffffu
                        : fnNotifyEngine(gTtl, jl::kQueueTypeJpegDecode, 0,
                                         jl::kEventStart);
  if (rc != 0) {
    say("queue start returned 0x%x", rc);
    gFailures++;
    blockFailed("failed start");
    return false;
  }
  publish("decoding, block on");
  return true;
}

// The system is about to sleep, and the lock was free: no job is running.
static void blockSleep() {
  gSleeps++;
  if (gGone || !gCreated) return;
  idleCancel();
  gIdle.armed = false;
  blockOff("sleep");
  publish(blockRestText());
}

// The whole system is awake again. The block is off here, unless the sleep
// could not wait for the lock: then it is taken down now, late, because the
// card has lost what the queue had set.
static void blockWake() {
  if (!gGone && gCreated && gIdle.on) blockOff("wake");
  __atomic_store_n(&gAsleep, 0, __ATOMIC_SEQ_CST);
  if (!gGone && gCreated) publish(blockRestText());
}
