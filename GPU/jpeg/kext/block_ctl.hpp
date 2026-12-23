//
//  block_ctl.hpp - the JPEG block on and off, and what the Mac's sleep does to
//  it. No kernel call in here: kern_start.cpp includes it in the kext, and
//  tests/block_test.cpp on the host, against a made-up JPEG module that runs
//  the driver's own order of calls. Needs: gIdle, gPool, gCreated, gStarted,
//  gStuck, gGone, gTtl, gPowerResolved, gPowerOns, gFailures, gSleeps;
//  findJpegModule, fnNotifyEngine, powerAsk, powerGiveBack, publish, say, and
//  idleCancel() (drops the pending timer). Every function here runs with the
//  lock held, blockAsleep and blockSleepBegins excepted.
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

// The state to show while the block is off.
static const char* blockRestText() {
  if (gStuck) return "stuck: no more jobs until the next restart";
  if (gPool == nullptr) return "off: no buffers";
  if (blockAsleep()) return "asleep, block off";
  return "ready, block off";
}

// Stops the queue, then gives the power back (Linux's order); both are tried
// whatever the other returned.
static void blockOff(const char* why) {
  if (!gIdle.on) return;
  gIdle.on = false;
  if (gStarted) {
    uint32_t rc =
        findJpegModule(gTtl, true)
            ? fnNotifyEngine(gTtl, jl::kQueueTypeJpegDecode, 0, jl::kEventStop)
            : 0xffffffffu;
    if (rc != 0) say("%s: queue stop returned 0x%x", why, rc);
    gStarted = false;
  }
  powerGiveBack(why);
  publish(blockRestText());
}

// Powers the block and starts its queue, unless it is on already.
static bool blockOn() {
  if (blockAsleep()) return false;
  if (gIdle.on) return true;
  if (gGone || gStuck || !gPowerResolved || !gCreated || gTtl == nullptr ||
      !findJpegModule(gTtl, true))
    return false;
  if (!powerAsk()) {
    powerGiveBack("power request failed");
    gFailures++;
    return false;
  }
  uint32_t rc =
      fnNotifyEngine(gTtl, jl::kQueueTypeJpegDecode, 0, jl::kEventStart);
  gStarted = true;  // even on failure, so that blockOff sends the stop
  gIdle.on = true;
  gPowerOns++;
  if (rc != 0) {
    say("queue start returned 0x%x: decoder stuck until the next restart", rc);
    gStuck = true;
    blockOff("failed start");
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
