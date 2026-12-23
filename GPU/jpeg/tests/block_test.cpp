//
//  block_test - host checks of kext/block_ctl.hpp, which turns the JPEG block
//  on and off, built with the address and undefined-behaviour sanitizers by
//  jpeg/build.sh. The header is the kext's own; under it stands a made-up card
//  and a made-up JPEG module that keeps its state at the driver's offsets
//  (jpeg_layout.hpp) and does things in the driver's order: starting a queue
//  brings the engine up only when it is not marked as up, stopping one waits
//  for the ring first and takes the engine down with the last queue.
//
#include <cstdarg>
#include <cstdio>
#include <cstring>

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
};
static Card card;

// ---- the driver's JPEG module ----
alignas(16) static uint8_t mCtx[64], mEngine[680], mMgr[48], mQueue[208];
static int startCalls = 0, stopCalls = 0;
static constexpr uint64_t kRingAddress = 0x8000100000;

static uint32_t waitIdle(void*) { return card.rptr == card.wptr ? 0 : 1; }
static void hwInitRing(void* q) {
  at<uint32_t>(q, jl::kQCur) = 0;
  if (!card.on) return;
  card.ring = at<uint64_t>(q, jl::kQGpuAddr);
  card.rptr = card.wptr = 0;
}
static uint32_t startQueue(void* q) {
  if (at<uint32_t>(mEngine, jl::kEngInit) == 0) {
    card.engineUp = card.on && card.client;
    at<uint32_t>(mEngine, jl::kEngInit) = 1;
  }
  if ((at<uint32_t>(q, jl::kQFlags) & 1) == 0) {
    at<uint32_t>(q, jl::kQFlags) |= 1;
    at<uint32_t>(mMgr, jl::kMgrActive)++;
    hwInitRing(q);
  }
  return 0;
}
static uint32_t stopQueue(void* q) {
  uint32_t rc = waitIdle(q);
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
  if (!card.on) return 0xe00002d8;  // ttlIsHwAvailable said no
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
  card.rptr = card.wptr;
  return true;
}

// ---- what kern_start.cpp gives the header in the kext ----
static uint8_t poolByte;
static uint8_t* gPool = &poolByte;
static void* gTtl = &poolByte;
static bool gCreated = true, gStarted = false, gGone = false, gStuck = false,
            gPowerResolved = true;
static uint32_t gPowerOns = 0, gFailures = 0, gSleeps = 0;
static jidle::Idle gIdle;
static const char* gStateText = "";
static int timerDrops = 0, powerGiven = 0;
static bool findJpegModule(void* ttl, bool) { return ttl != nullptr; }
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
  startCalls = stopCalls = timerDrops = powerGiven = 0;
  gCreated = gPowerResolved = true;
  gStarted = gGone = gStuck = false;
  gPowerOns = gFailures = gSleeps = 0;
  gIdle = jidle::Idle{};
  gPool = &poolByte;
  gAsleep = 0;
}
static bool picture() { return blockOn() && submit(); }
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

int main() {
  testSleep();
  printf("%s\n", fails == 0 ? "ALL PASSED" : "FAILED");
  return fails == 0 ? 0 : 1;
}
