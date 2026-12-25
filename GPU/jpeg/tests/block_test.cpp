//
//  block_test - host checks of kext/block_ctl.hpp, which turns the JPEG block
//  on and off, built with the address and undefined-behaviour sanitizers by
//  jpeg/build.sh. The header is the kext's own; under it stands a made-up card
//  and a made-up JPEG module that keeps its state at the driver's offsets
//  (jpeg_layout.hpp) and does things in the driver's order: starting a queue
//  brings the engine up only when it is not marked as up, stopping one waits
//  for the ring first and takes the engine down with the last queue.
//
//  Nothing here can say how the real block behaves when it hangs; it has not
//  been made to on purpose. What is tested is the order of calls and that the
//  driver's own state always ends where a new start begins from nothing.
//
#include <cstdarg>
#include <cstdio>
#include <cstring>

#include "health_logic.hpp"
#include "idle_logic.hpp"
#include "jpeg_layout.hpp"

static int fails = 0;
#define CHECK(cond, text)                           \
  do {                                              \
    bool ok_ = (cond);                              \
    if (!ok_) fails++;                              \
    printf("%s %s\n", ok_ ? "ok  " : "FAIL", text); \
  } while (0)

template <typename T>
static T& at(void* base, size_t off) {
  return *reinterpret_cast<T*>(static_cast<uint8_t*>(base) + off);
}

// ---- the card: what is lost when it loses power ----
struct Card {
  bool on = true;         // the system is awake
  bool client = false;    // PowerPlay client 21 is active
  bool engineUp = false;  // the block was initialised since the last power loss
  uint64_t ring = 0;      // the ring's address as the block has it
  uint32_t rptr = 0, wptr = 0;
  bool wedged = false;  // a job hangs in the decoder
  int bad = 0;          // so many of the next jobs hang it
  bool deaf = false;    // the soft reset does not free a hung decoder
  int startFails = 0;   // so many of the next starts of the engine fail
};
static Card card;

// ---- the driver's JPEG module ----
alignas(16) static uint8_t mCtx[64], mEngine[680], mMgr[48], mQueue[208];
static int startCalls = 0, stopCalls = 0, resetCalls = 0;
static bool available = true;  // what ttlIsHwAvailable says
static constexpr uint64_t kRingAddress = 0x8000100000;

static uint32_t waitIdle(void*) { return card.rptr == card.wptr ? 0 : 1; }
static void hwInitRing(void* q) {
  at<uint32_t>(q, jl::kQCur) = 0;
  if (!card.on) return;
  card.ring = at<uint64_t>(q, jl::kQGpuAddr);
  card.rptr = card.wptr = 0;
}
using t_queueOp = uint32_t (*)(void* queue);
// queue_jpeg_decode_2_0_reset_queue
static uint32_t resetQueue(void* q) {
  resetCalls++;
  if (!card.deaf) card.wedged = false;
  hwInitRing(q);
  if (card.wedged) card.wptr = card.rptr + 1;  // still busy
  return 0;
}
static uint32_t startQueue(void* q) {
  uint32_t rc = 0;
  if (at<uint32_t>(mEngine, jl::kEngInit) == 0) {
    if (card.startFails > 0) {
      card.startFails--;
      rc = 1;
    } else {
      // the engine comes up with a fresh decoder: its power went off and on
      card.engineUp = card.on && card.client;
      card.wedged = false;
      at<uint32_t>(mEngine, jl::kEngInit) = 1;
    }
  }
  if ((at<uint32_t>(q, jl::kQFlags) & 1) == 0) {
    at<uint32_t>(q, jl::kQFlags) |= 1;
    at<uint32_t>(mMgr, jl::kMgrActive)++;
    hwInitRing(q);
  }
  return rc;
}
static uint32_t stopQueue(void* q) {
  uint32_t rc = at<t_queueOp>(q, jl::kQWaitIdle)(q);
  if (rc != 0) return rc;
  if ((at<uint32_t>(q, jl::kQFlags) & 1) != 0) {
    at<uint32_t>(q, jl::kQFlags) &= ~1u;
    at<uint32_t>(mMgr, jl::kMgrActive)--;
  }
  if (at<uint32_t>(mEngine, jl::kEngInit) != 0 &&
      at<uint32_t>(mMgr, jl::kMgrActive) == 0) {
    card.engineUp = false;
    at<uint32_t>(mEngine, jl::kEngInit) = 0;
  }
  return 0;
}
static uint32_t fnNotifyEngine(void*, uint32_t type, uint32_t index,
                               uint32_t event) {
  if (type != jl::kQueueTypeJpegDecode || index != 0) return 0xe00002c2;
  if (!card.on || !available) return 0xe00002bc;  // ttlIsHwAvailable said no
  if (event == jl::kEventStart) {
    startCalls++;
    return startQueue(mQueue);
  }
  stopCalls++;
  return stopQueue(mQueue);
}
// One frame through the ring: true when the block took and finished it.
static bool submit() {
  void* q = mQueue;
  at<uint32_t>(q, jl::kQCur) = (at<uint32_t>(q, jl::kQCur) + 1) % 256;
  if (!card.on || !card.client) return false;
  card.wptr = at<uint32_t>(q, jl::kQCur) * 64;
  if (!card.engineUp || card.ring != at<uint64_t>(q, jl::kQGpuAddr))
    return false;
  if (card.bad > 0) {
    card.bad--;
    card.wedged = true;
  }
  if (card.wedged) return false;
  card.rptr = card.wptr;
  return true;
}

// ---- what kern_start.cpp gives the header in the kext ----
static uint8_t poolByte;
static uint8_t* gPool = &poolByte;
static void* gTtl = &poolByte;
static bool gCreated = true, gStarted = false, gGone = false, gStuck = false,
            gPowerResolved = true;
static uint32_t gPowerOns = 0, gFailures = 0, gSleeps = 0, gResets = 0;
static jidle::Idle gIdle;
static jhealth::Health gHealth;
static uint64_t clockMs = 1000;
static uint64_t nowMs() { return clockMs; }
static const char* gStateText = "";
static int timerDrops = 0, powerGiven = 0;
static bool findJpegModule(void* ttl, bool) { return ttl != nullptr; }
static void* jpegQueue() {
  return at<t_queueOp>(mQueue, jl::kQWaitIdle) == waitIdle ? mQueue : nullptr;
}
static bool jpegEngineUp(void* q) {
  return (at<uint32_t>(q, jl::kQFlags) & 1) != 0 ||
         at<uint32_t>(mEngine, jl::kEngInit) != 0;
}
static bool powerAsk() {
  if (!card.on) return false;
  card.client = true;
  return true;
}
static void powerGiveBack(const char*) {
  if (card.client) powerGiven++;
  card.client = false;
}
static void publish(const char* s) { gStateText = s; }
__attribute__((format(printf, 1, 2))) static void say(const char* fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  printf("     log: ");
  vprintf(fmt, ap);
  printf("\n");
  va_end(ap);
}
static void idleCancel() { timerDrops++; }
#include "block_ctl.hpp"

// ---- the test's own steps ----
static void reset() {
  card = Card{};
  memset(mCtx, 0, sizeof(mCtx));
  memset(mEngine, 0, sizeof(mEngine));
  memset(mMgr, 0, sizeof(mMgr));
  memset(mQueue, 0, sizeof(mQueue));
  at<uint64_t>(mQueue, jl::kQGpuAddr) = kRingAddress;
  at<t_queueOp>(mQueue, jl::kQWaitIdle) = waitIdle;
  at<t_queueOp>(mQueue, jl::kQResetQueue) = resetQueue;
  startCalls = stopCalls = resetCalls = timerDrops = powerGiven = 0;
  available = true;
  gCreated = gPowerResolved = true;
  gStarted = gGone = false;
  blockForget();
  gPowerOns = gFailures = gSleeps = gResets = 0;
  gIdle = jidle::Idle{};
  gPool = &poolByte;
  gAsleep = 0;
}
// decodeRun's part: one picture through the block, and what follows it.
static bool picture() {
  if (!blockOn()) return false;
  if (submit()) {
    jhealth::worked(gHealth);
    return true;
  }
  clockMs += 3000;
  blockFailed("timeout");
  return false;
}
// The Mac sleeps and wakes: the card forgets everything, the driver's memory
// stays. told = the kext hears about it.
static void cardSleeps() { card = Card{}, card.on = false; }
static void cardWakes() { card.on = true; }
static void sleepAndWake(bool told, bool lockFree = true) {
  if (told) {
    blockSleepBegins();
    if (lockFree) blockSleep();
  }
  cardSleeps();
  cardWakes();
  if (told) blockWake();
}
static bool moduleDown() {
  return at<uint32_t>(mEngine, jl::kEngInit) == 0 &&
         at<uint32_t>(mMgr, jl::kMgrActive) == 0 &&
         (at<uint32_t>(mQueue, jl::kQFlags) & 1) == 0;
}

static void testSleep() {
  reset();
  CHECK(picture() && picture(), "two pictures decode");
  sleepAndWake(false);
  card.client = true;  // even with the power still there
  CHECK(!submit(),
        "a sleep nobody is told of: the driver has the queue as running, the "
        "next picture never finishes");

  reset();
  picture();
  blockSleepBegins();
  CHECK(!blockOn(), "from the notice on, no client gets the block");
  gIdle.armed = true;
  blockSleep();
  CHECK(moduleDown() && !card.client && !gIdle.on && !gStarted &&
            stopCalls == 1 && powerGiven == 1,
        "before the sleep the queue is stopped and the power given back");
  CHECK(timerDrops == 1 && !gIdle.armed, "the idle timer is dropped");
  CHECK(strcmp(gStateText, "asleep, block off") == 0 && gSleeps == 1,
        "the state says asleep");
  cardSleeps();
  CHECK(!blockOn() && startCalls == 1 && gFailures == 0,
        "asleep: a request for the block is refused, nothing is sent");
  cardWakes();
  CHECK(!blockOn(), "the card is back, the system is not yet: still refused");
  blockWake();
  CHECK(strcmp(gStateText, "ready, block off") == 0 && !blockAsleep(),
        "awake: ready again");
  CHECK(picture() && startCalls == 2,
        "the first picture after the sleep starts the block and decodes");

  reset();
  sleepAndWake(true);
  CHECK(stopCalls == 0 && powerGiven == 0 && picture(),
        "a sleep with the block off sends nothing, and decoding works after");

  reset();
  picture();
  blockSleepBegins();
  blockSleep();
  blockWake();  // called off: the card never lost power
  CHECK(picture(), "a sleep that is called off costs one start of the block");

  reset();
  bool all = true;
  for (int i = 0; i < 50; i++) {
    all = all && picture() && picture();
    sleepAndWake(true);
  }
  CHECK(all && gSleeps == 50 && gFailures == 0 && !gStuck,
        "fifty sleeps in a row, two pictures between each");

  reset();
  picture();
  sleepAndWake(true, false);  // the lock was held: the block stayed on
  CHECK(moduleDown() && !gIdle.on && picture(),
        "a sleep that could not wait: the block is taken down at the wake, and "
        "decoding works after");

  reset();
  gCreated = false;
  gStateText = "off: createEngine failed";
  sleepAndWake(true);
  CHECK(strcmp(gStateText, "off: createEngine failed") == 0,
        "a decoder that never started keeps saying why");
  reset();
  gPool = nullptr;
  sleepAndWake(true);
  CHECK(strcmp(gStateText, "off: no buffers") == 0,
        "and so does one without buffers");
}

static void testHang() {
  reset();
  picture();
  card.bad = 1;
  submit();
  CHECK(
      fnNotifyEngine(gTtl, jl::kQueueTypeJpegDecode, 0, jl::kEventStop) != 0 &&
          !moduleDown(),
      "a hung job: the driver's own stop refuses and leaves all as running");

  reset();
  card.bad = 1;
  CHECK(!picture(), "a picture that hangs the block fails");
  CHECK(resetCalls == 1 && moduleDown() && !card.client && !gIdle.on &&
            !gStarted && gResets == 1 && !gStuck,
        "the block is reset, stopped and its power given back");
  CHECK(strcmp(gStateText, "ready, block off") == 0, "the state says ready");
  CHECK(picture() && startCalls == 2 && picture(),
        "the next one starts it from nothing and decodes");

  reset();
  card.bad = 1;
  card.deaf = true;
  CHECK(!picture() && moduleDown() && !card.client && jpegQueue() == mQueue,
        "a decoder that ignores the soft reset: the queue is stopped anyway, "
        "and the driver's own wait is back in its place");
  CHECK(picture(), "and the power that went off and on brings it back");

  reset();
  bool all = true;
  for (int i = 0; i < 40;
       i++) {  // one bad picture among good ones, now and then
    card.bad = 1;
    all = all && !picture() && picture() && picture();
    clockMs += jhealth::kForgetMs;
  }
  CHECK(all && gResets == 40 && !blockResting(),
        "one bad picture every ten minutes never stops the decoder");

  reset();
  card.bad = 2;
  picture();
  picture();
  int starts = startCalls;
  CHECK(!blockOn() && startCalls == starts && blockResting() &&
            strncmp(gStateText, "paused", 6) == 0,
        "two in a row: the block rests, nothing is sent to it");
  uint64_t left = blockRestTick();
  CHECK(left > 0 && left <= jhealth::kRestMs, "the timer is told how long");
  clockMs += left;
  CHECK(blockRestTick() == 0 && strcmp(gStateText, "ready, block off") == 0,
        "a minute later the state says ready");
  CHECK(picture() && picture(), "and it decodes again");

  reset();
  card.bad = 1000;  // really broken
  int sent = 0;
  uint64_t began = clockMs;
  for (int i = 0; i < 100000; i++) {  // a program that asks every 100 ms
    if (blockOn()) {
      sent++;
      picture();
    }
    clockMs += 100;
  }
  CHECK(sent == 6 && gResets == 6 && gHealth.ended && moduleDown() &&
            !card.client && clockMs > began + 9000000,
        "a broken block gets six pictures in two and a half hours, and is off");
  CHECK(strncmp(gStateText, "stuck", 5) == 0 && blockRestTick() == 0,
        "the state says so until the next restart");
  sleepAndWake(true);
  CHECK(!blockOn() && strncmp(gStateText, "stuck", 5) == 0,
        "a sleep does not bring it back");

  reset();
  card.startFails = 1;
  CHECK(!blockOn() && moduleDown() && !card.client && gFailures == 1 &&
            gResets == 1,
        "a block that does not start is taken down and counted");
  CHECK(picture(), "and the next picture tries again");

  reset();
  picture();
  available = false;
  blockOff("idle");
  CHECK(!moduleDown() && !card.client && gLeftUp,
        "a stop the driver refuses altogether is remembered");
  available = true;
  CHECK(picture() && moduleDown() == false && startCalls == 2 && gResets == 0,
        "the next picture stops the queue first, then starts it");

  reset();
  picture();
  available = false;
  blockOff("idle");
  for (int i = 0; i < 100000; i++) {
    blockOn();
    clockMs += 100;
  }
  CHECK(gHealth.ended && gResets == jhealth::kMost && !card.client,
        "one that always refuses is given up after six");
}

int main() {
  testSleep();
  testHang();
  printf("%s\n", fails == 0 ? "ALL PASSED" : "FAILED");
  return fails == 0 ? 0 : 1;
}
