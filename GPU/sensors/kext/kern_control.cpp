//
//  kern_control.cpp - the GPU control part of GPUSensors.
//
//  1. The boot profile. macOS fixes the power firmware's workload profile at
//     16 (compute) on every Navi 21: the framebuffer copies
//     PP_WorkLoadPolicyMask = 16 onto the GPU when its controller starts, and
//     the power management reads it once when it starts (ppInitialize ->
//     PP_InitializeEX -> PhwNavi21_Initialize). With the boot argument
//     gpuprofile=N (N = 0, 1, 2, 4 or 16), this file sets the property to N on
//     the card right before ppInitialize runs, which is after the framebuffer's
//     copy. 0 is "automatic": the library then uses what its own clients ask
//     for (the video profile while a video session runs, the firmware's
//     default otherwise) instead of replacing it. 1 is 3D full screen, 2 is
//     power saving, 4 is video. Without the boot argument nothing is set.
//
//  2. Watching. Phw_SwSmu_WorkLoadPolicyManager gets the profile the clients
//     ask for; this file keeps the last one, every bit seen and a count, and
//     passes the call through unchanged.
//
//  3. The power limit, watched (0.4.0). The limit the framebuffer reads
//     (Phw_SwSmu_GetPowerLimit, at boot and after each wake: the first answer
//     is the boot limit), every limit sent to the power firmware
//     (smu_11_0_7_set_power_limit, whoever sends it), and each sleep and wake
//     (AtiPowerPlayServices::ppSleep, ppWake). Each call goes through
//     unchanged.
//
//  4. The power limit, written (0.5.0, design v2). See section 10 for what one
//     program may hold together. One program at a time may
//     LOWER the limit between the card's floor (200 W until 0.8.0) and the
//     boot limit, in 10 W steps, through
//     the IOUserClient in kern_service.cpp, once an administrator armed the
//     control since restart. Every decision is in control_logic.hpp (tested on
//     the CPU); this file carries them out:
//     - ppInitialize is routed always now (still pass-through) to keep the
//       AtiPowerPlayServices object. The only driver function called is
//       ppCWDDE on it, with two escapes: 0x2a (is the GPU up) before every
//       0x6e (set the package power limit).
//     - Every driver call runs on one kernel thread of this file (the
//       worker), one at a time. The user client's thread hands its request to
//       a single pending slot and waits 5 s at most.
//     - The routed functions store numbers with atomic builtins and take no
//       lock, except ppSleep: before the original runs it sets the sleep
//       flag under gStateLock and waits (3 s at most) for a ppCWDDE call in
//       flight, so no call can interleave with the sleep. ppSleep and ppWake
//       signal the worker's semaphore; set_power_limit records what it saw on
//       the worker's own thread, which confirms each 0x6e. After wake the
//       worker waits for the framebuffer's read of the limit, then 2 s more.
//     - gStateLock is a leaf: held only around Owner and slot updates (and
//       ppSleep's handshake, which sleeps on it, releasing it), never across
//       a driver call, never in a routed function that runs under the
//       PowerPlay lock.
//     - The boot limit goes back when the program asks, closes or crashes,
//       after 30 s without its word, and after a wake that followed a change.
//       A change that is not confirmed sends the boot limit once and turns
//       writing off until restart; so does a way back that fails three times.
//
//  5. OD8, read only (0.6.0, design-od8.md v2 phase A). The worker sends the
//     two escapes that only read the driver's own OD8 data, 0x9f (ranges and
//     defaults) and 0xa0 (current values): 2 s after the framebuffer's first
//     read of the power limit, and again after each wake's margin. Nothing
//     goes to the power firmware. The count word is preset to exactly 38 and
//     a sentinel tells "asleep, nothing written" from data; every entry is
//     checked against report.md 11.3. The first 0x9f is kept as "stock". An
//     answer that does not fit stops the reads until restart. OD8 changes
//     (0xa1) are not in this version.
//
//  6. OD8, written (0.7.0, design-od8-b.md v3.1). Through the same channel
//     and owner rules as the power limit (arm, one program, alive, the way
//     back on release, close, 30 s of silence and after a wake), a program
//     may hold a fan curve with more air than stock, zero RPM off, and a
//     lower GFX maximum (1500 MHz up to stock). Each change: fresh 0x9f +
//     0xa0, every check of
//     control_logic.hpp, the whole 0xa1 built from the wanted state (all ten
//     curve entries in every call; the stock state is the all-ten reset,
//     zero RPM at stock and the GFX pair at stock), sent with the no-replay
//     flag, then both read back and compared, and the driver's replay list
//     must still be empty. A call that fails or reads back wrong is followed
//     by the stock call at once and writing goes off until restart. While a
//     curve is held, a watchdog reads the hotspot and fan once a second from
//     the PMLog copy: too hot with the fan under 90 %, or 95 C, or no
//     readings for 10 s, and the stock call goes out and writing goes off.
//     A curve is only taken while that copy is fresh. Whenever writing goes
//     off with a change maybe still on the card, the stock call gets 3 tries
//     500 ms apart, once; then nothing more is sent.
//
//  7. 0.8.0. disarm (any program) closes writing again without a restart
//     (refused while anything is applied). The power floor is the card's own
//     (PowerRange in control_logic.hpp, from the first clean 0x9f): until it is
//     known no lower limit is taken. The RX 6900 XT (73BF revision C0) is
//     read and, from 0.9.4, written exactly like the RX 6800 XT. A card that is
//     read but not allowed (RX 6800 rev C3, XTXH, 6950 XT and Navi 23 since
//     0.9.5) never opens writing
//     (WriteOff::ReadOnlyCard): set, setOd8 and arm
//     answer "off", and the only escapes it can reach are the read-only 0x9f
//     and 0xa0 (0x2a and 0x6e are sent only by runSet and runRevert, 0xa1 only
//     by od8Commit, and none of them can run; each sender checks again).
//
//  8. 0.9.0. A raised GFX minimum clock (OD8 id 1) joins the OD8 state: in
//     the card's own range for it and never above the GFX maximum of the
//     same state (the driver's FMIN <= FMAX rule), through the same setOd8
//     (14 scalars; the 13-scalar form still works and keeps the stock
//     minimum), the same owner rules and the same way back (the stock pair).
//     It is the first setting that can make the card warmer at idle, so it
//     is taken only while the watchdog has fresh readings, and the watchdog
//     runs while it is held: 95 C or no readings for 10 s puts stock back
//     and turns writing off. The "too hot with the fan under 90 %" rule
//     stays with the curve: the stock fan climbs slowly by design.
//
//  9. 0.9.0 also. Three more, all inside the card's own OverDrive range (the
//     0x9f read, the same limits AMD's own tool offers) and never past it:
//     a lower GFX voltage (OD8 id 37, VddGfxOffset; lower only, 25 mV steps,
//     read back exactly, and carried in every call so a way back always puts
//     the stock offset back), and two raises that a request must ask for
//     with its own flag: a GFX maximum above stock up to the 0x9f maximum
//     (setOd8 flag 4), and a power limit above the start-up one up to the
//     0x9f power percent (at most +15 %; set's 3-scalar form). A raise is
//     taken only while the watchdog has fresh readings and is held under it
//     (95 C or no readings for 10 s: stock back, writing off). Memory clock
//     and fast memory timings stay out: on macOS the driver's memory
//     overclock start (IRI 0x110018) is not implemented by Apple's DAL glue,
//     so the driver never applies them (control_logic.hpp, OD8 writes).
//
//  10. 0.10.0. One program may hold a power limit and an OD8 state together
//     (until 0.9.6 the second one got "busy"). gHeld (Held in
//     control_logic.hpp) is the one record of both, and runRevert the one way
//     back: whatever ends a hold takes back all of the record, in nextBack's
//     order, and strikes each part when it is confirmed. A sleep in the middle
//     leaves the rest for after the wake. If one part fails the other one goes
//     back all the same, writing goes off, whatever is left gets 3 more tries,
//     and WriteState NotBack names what could not be confirmed. An 0xa1 writes
//     the whole OD8 table, the power percent included, so a held limit is sent
//     again and confirmed after each one; that second send is the only one
//     that does not wait the 2 s between writes, besides the way back.
//
//  11. 0.10.1. An OD8 state never gets more power than was held with it: while
//     it may be on the card a lower limit is not taken off, and is sent again
//     whenever something may have put the start-up one in its place (an 0xa1, a
//     sleep, a new start of the driver). If OD8 never goes back to stock the
//     lower limit stays, writing off or not. A sleep takes the limit but not
//     the OD8 state, so both go back before it (beforeSleepLocked): when the
//     system announces the sleep, or else at the start of the driver's own.
//
//  12. 0.10.2. The same when the limit comes from the driver. wrapSetLimit
//     keeps the last limit that somebody else sent (gOthersLimit) and, if it is
//     above what the OD8 state on the card may have (gOd8Top), signals the
//     worker, which sends the held one again: at once, or four times a second
//     when the driver does not stop (Outdone in control_logic.hpp, answerDriver).
//     The kext's own sends do not count, so it never answers itself. With no
//     OD8 state held nothing is done.
//     The other way round, a limit of the driver below the kext's is macOS
//     keeping the card cooler: gDriver keeps the last one asked for, and
//     sendLimit never sends more than that, whatever for, the way back included.
//     Asked for higher again, what is held counts again. The driver may ask for
//     the start-up limit to say "as usual" or to take a raised one down, and
//     nothing tells the two apart (driverTop in control_logic.hpp).
//     The driver's word is forgotten when the card starts over: at its sleep, at
//     a new start of the power management, and when the framebuffer reads a
//     limit above it (it reads one each time it powers the card up).
//     When the power source changes, the driver reads the limit and sends the
//     same again. That is the kext's own number coming back (gOwnW), and no
//     wish of the driver.
//
//  Only on an RX 6800 XT (73BF revision C1) or, read only, an RX 6900 XT (C0),
//  and only when each function starts with the bytes in control_logic.hpp.
//  Writing needs more: an RX 6800 XT, exactly one AMD GPU,
//  AMDRadeonX6000HWLibs, every watcher routed, ppCWDDE as expected, and the
//  start-up limit inside the card's own window unless -gpumpt is given.
//  -gpuctloff turns all of this off and leaves the sensors as they were.
//
#include "kern_control.hpp"

#include <IOKit/IOLib.h>
#include <IOKit/IOLocks.h>
#include <IOKit/IOMessage.h>
#include <IOKit/IORegistryEntry.h>
#include <IOKit/IOService.h>
#include <IOKit/pwr_mgt/RootDomain.h>
#include <kern/clock.h>
#include <kern/thread.h>
#include <libkern/OSAtomic.h>
#include <libkern/c++/OSArray.h>
#include <libkern/c++/OSData.h>
#include <libkern/c++/OSDictionary.h>
#include <libkern/c++/OSNumber.h>
#include <libkern/c++/OSString.h>
#include <mach/semaphore.h>
#include <mach/task.h>
#include <pexpert/pexpert.h>

#include <Headers/kern_api.hpp>
#include <Headers/kern_devinfo.hpp>
#include <Headers/kern_iokit.hpp>
#include <Headers/kern_patcher.hpp>
#include <Headers/kern_util.hpp>

#include "control_logic.hpp"
#include "kern_pmlog.hpp"
#include "pmlog_logic.hpp"

namespace {

constexpr size_t kMaxGpus = 4;
IORegistryEntry* gGpus[kMaxGpus]{};  // retained for the whole uptime
size_t gGpuCount{0};                 // readable cards (deviceReadable)
size_t gWritableGpus{0};  // of those, allowed to write (deviceAllowed)
// Set once by findGpus, before the library comes and before any thread of
// this file starts: a readable card that is not allowed is there. Nothing is
// ever written to the GPU while it is true (each sender checks it again).
bool gReadOnlyCard{false};
uint32_t gAmdGpus{0};  // every AMD GPU, allowed or not
// Set by findGpus from the one readable card: its power window, and whether
// -gpumpt lets a table outside that window through.
gpuctl::CardKind gCardKind{gpuctl::CardKind::Unknown};
bool gAllowMpt{false};

bool gOff{false};
bool gAsked{false};  // a valid gpuprofile= was given
uint32_t gAskedValue{0};
bool gRefused{false};     // gpuprofile= was given with a value not allowed
bool gTried{false};       // a library was handled (only one ever is)
bool gScanned{false};     // findGpus ran
bool gScanFailed{false};  // findGpus had no list of devices
bool gMissedScan{false};  // the library came before findGpus
bool gWatching{false};
bool gPPInitRouted{false};

// Set by the routed ppInitialize, read by ioreg readers.
volatile UInt32 gSetCards{0};
volatile UInt32 gSetDone{0};

volatile UInt32 gLastRequest{0};
volatile UInt32 gSeenRequests{0};
volatile SInt64 gRequestCalls{0};

mach_vm_address_t orgPPInit{0};
mach_vm_address_t orgPolicy{0};
mach_vm_address_t orgGetLimit{0};
mach_vm_address_t orgSetLimit{0};
mach_vm_address_t orgSleep{0};
mach_vm_address_t orgWake{0};
// The power watch: which functions are routed, and what they saw.
bool gWatchGet{false}, gWatchSet{false}, gWatchSleep{false}, gWatchWake{false};
// Written in the driver's threads, read by ioreg readers, all with atomic
// builtins. The boot value is (1 << 32 | watts), set once by the first read.
// Each counter is bumped after the values it covers, and readers load the
// counter first, so a count above 0 means its values are already there.
uint64_t gBoot{0};
uint32_t gLastReadW{0};
uint64_t gReads{0};
uint32_t gLastSetW{0};
uint32_t gLastSetSource{0};
uint32_t gLastSetResult{0};
uint64_t gSets{0};
uint32_t gSleeps{0};
uint32_t gWakes{0};

// ---------------------------------------------------------- the write path --
//
// Set by routed functions, with atomic builtins only:
void* gPP{nullptr};         // the last AtiPowerPlayServices, after its init
void* gHwmgr{nullptr};      // the first hwmgr GetPowerLimit was called with
uint32_t gSecondObject{0};  // 1: another object or hwmgr showed up
uint32_t gInSleep{0};       // 1 from ppSleep's start to ppWake's end, and
                            // while the driver starts again
uint64_t gSleepGen{0};      // bumped each time gInSleep is set
uint64_t gReadsAtWake{0};   // gReads right before ppWake ran
uint64_t gReadsAtNew{0};    // gReads right before a second object's init
thread_t gWorkerThread{nullptr};
// Written by set_power_limit only on the worker's thread, cleared by the
// worker before each 0x6e and read by it after: never shared.
uint32_t gTagCount{0}, gTagW{0}, gTagResult{0};
bool gOwnSend{false};  // worker-only: its 0x6e is running
// The last limit that is not the kext's own 0x6e (0.10.2): 1 << 63 | a number |
// watts, or 0 once the kext has sent one after it.
uint64_t gOthersLimit{0};
uint32_t gOthersSent{0};
// What an OD8 state on the card may have at most, for set_power_limit to look
// at; ~0 while there is none. Written under gStateLock (publishTopLocked).
uint32_t gOd8Top{~0U};

// The last limit the driver asked for, 1 << 63 | a number | watts, or 0 when it
// did not since the card started over. Unlike gOthersLimit the kext's own sends
// do not touch it.
uint64_t gDriver{0};
// The kext's own limit while it is the last one that was sent, else 0.
uint32_t gOwnW{0};

semaphore_t gSem{nullptr};  // wakes the worker; signalled lock-free
// 1 while a token is in the semaphore (or being taken): signals coalesce, so
// the semaphore never holds more than one and the worker's timed waits wait.
uint32_t gSignalled{0};
mach_vm_address_t gCwdde{0};
bool gX6000{false};

// Under gStateLock (a leaf lock):
IOLock* gStateLock{nullptr};
gpuctl::Owner gOwner;
gpuctl::SetSlot gSlot;
gpuctl::WriteOff gWriteOff{gpuctl::WriteOff::None};
uint64_t gPendingRevert{0};  // the way back the worker has to send, or 0
bool gWorkerUp{false};       // the worker runs and its notifiers are set
bool gTornDown{false};       // no driver call ever again
bool gInFlight{false};       // a ppCWDDE call is running
gpuctl::Held gHeld;          // everything that is not at its start-up state
gpuctl::Outdone gOutdone;    // how often the driver put a higher limit
uint64_t gAnswerAt{0};       // the answer that waits (kOutdonePaceMs), or 0
uint64_t gOthersSeen{0};     // the gOthersLimit that gHeld knows of
uint64_t gChanges{0}, gReverts{0};
gpuctl::Reply gLastReply{gpuctl::Reply::Ok};
uint64_t gNextClient{0};
// OD8 writes (0.7.0), also under gStateLock:
uint64_t gOd8Changes{0}, gOd8Reverts{0};
gpuctl::Od8Check gOd8LastCheck{gpuctl::Od8Check::Ok};
uint64_t gOd8SentPower{0};  // 0xa1 calls during which a power limit went out
// The watchdog tripped: writing goes off with this reason once the way back is
// over (runRevert).
gpuctl::WriteOff gOffAfterWayBack{gpuctl::WriteOff::None};
uint32_t gSlotKind{0};   // 0 power, 1 OD8: what the slot's request is
bool gSlotRaise{false};  // 0.9.0: the power request carries the raise flag
gpuctl::Od8Want gSlotWant{};
uint32_t gSlotCheck{0};  // the worker's Od8Check for a refused setOd8

const char* gStatus{"waiting for the driver's library"};

// OD8 phase A: what the worker read, under gOd8Lock (a leaf, never held
// across a driver call; ioreg readers build their dictionary under it).
IOLock* gOd8Lock{nullptr};
gpuctl::Od8Read gOd8State{gpuctl::Od8Read::Waiting};
uint32_t gOd8LastRet{0};
uint32_t gOd8OddEntry{0};   // 0, or the first odd entry + 1
uint32_t gOd8OddEscape{0};  // which answer had it
uint32_t gOd8Reads{0};      // complete reads (both escapes)
uint32_t gOd8Tries{0};      // every try, failed ones too
bool gOd8HaveStock{false};  // the first complete 0x9f after boot
gpuctl::Od8InitialOut gOd8Stock{};
bool gOd8HaveCurrent{false};
gpuctl::Od8CurrentOut gOd8Current{};      // the last complete 0xa0
gpuctl::Od8CurrentOut gOd8BootCurrent{};  // the first complete 0xa0
bool gOd8DefaultsMoved{false};            // a later 0x9f differs from the first
bool gOd8StockOdd{false};                 // stock came from an odd 0x9f
gpuctl::Od8InitialOut gOd8Latest{};       // the last complete 0x9f
uint64_t gOd8LastReadMs{0};               // when the last complete read was

using t_ppinit = uint64_t (*)(void*, void*);
using t_policy = uint64_t (*)(void*, uint32_t);
using t_getlimit = uint64_t (*)(void*, uint32_t*);
using t_setlimit = uint64_t (*)(void*, const gpuctl::SetLimit*);
using t_event = uint64_t (*)(void*);
using t_cwdde = uint32_t (*)(void*, const void*, uint32_t, void*, uint32_t*);

uint64_t nowMs() {
  uint64_t ns = 0;
  absolutetime_to_nanoseconds(mach_absolute_time(), &ns);
  return ns / 1000000;
}
uint64_t msToAbs(uint64_t ms) {
  uint64_t abs = 0;
  nanoseconds_to_absolutetime(ms * 1000000, &abs);
  return abs;
}
// Callers change the state first, then signal. Only the 0 -> 1 change of
// gSignalled posts a token; the worker clears it after a wait took that token
// (waitUntil), then looks at the state, so no signal is lost.
void signalWorker() {
  semaphore_t s = __atomic_load_n(&gSem, __ATOMIC_ACQUIRE);
  if (s != nullptr &&
      __atomic_exchange_n(&gSignalled, 1, __ATOMIC_SEQ_CST) == 0)
    semaphore_signal(s);
}
uint32_t bootW() {
  uint64_t boot = __atomic_load_n(&gBoot, __ATOMIC_ACQUIRE);
  return (boot >> 32) != 0 ? static_cast<uint32_t>(boot) : 0;
}

// The sleep handshake (control_logic.hpp, kSleepWaitMs), also used when the
// driver starts its power management again. Before the original takes the
// PowerPlay lock, under gStateLock: the sleep flag is set, then a ppCWDDE call
// already in flight is waited for, 3 s at most. callCwdde checks the flag and
// marks its call in flight under the same lock, so a call either ends before
// the sleep starts (the SMU still fully up) or is never made.
// gInSleep is set before the generation moves, so a worker that sees the new
// generation also sees the sleep. Nothing else here blocks or allocates; the
// log lines are only for a call that outlived the 3 s and for a hold that had
// to go back first (`sleep`: beforeSleepLocked, 1 s at most, before the flag).
// Returns whether the calls were paused already; `gen` gets this pause's number.
enum class SleepBack { Nothing, Done, NotDone };
SleepBack beforeSleepLocked();
void logSleepBack(SleepBack b, const char* when);
bool pauseCalls(const char* why, bool sleep, uint64_t* gen = nullptr) {
  bool late = false;
  SleepBack back = SleepBack::Nothing;
  IOLock* lock = gStateLock;  // made in init(), before anything is routed
  if (lock != nullptr) IOLockLock(lock);
  if (lock != nullptr && sleep) back = beforeSleepLocked();
  bool already = __atomic_exchange_n(&gInSleep, 1, __ATOMIC_SEQ_CST) != 0;
  uint64_t mine = __atomic_add_fetch(&gSleepGen, 1, __ATOMIC_SEQ_CST);
  if (gen != nullptr) *gen = mine;
  if (lock != nullptr) {
    if (gInFlight) {
      uint64_t deadline = 0;
      clock_interval_to_deadline(static_cast<uint32_t>(gpuctl::kSleepWaitMs),
                                 kMillisecondScale, &deadline);
      while (gInFlight)
        if (IOLockSleepDeadline(lock, &gInFlight, deadline, THREAD_UNINT) ==
            THREAD_TIMED_OUT) {
          late = gInFlight;
          break;
        }
    }
    IOLockUnlock(lock);
  }
  // The card starts over. Not before: the way back above still went by it.
  __atomic_store_n(&gDriver, 0, __ATOMIC_SEQ_CST);
  __atomic_store_n(&gOwnW, 0, __ATOMIC_SEQ_CST);
  signalWorker();
  logSleepBack(back, "at the driver's sleep");
  if (late)
    SYSLOG("gpuctl", "%s: a ppCWDDE call still runs after %u ms; going on", why,
           static_cast<unsigned>(gpuctl::kSleepWaitMs));
  return already;
}
// The other end, in two steps: noteReads before the original runs (the
// framebuffer's next read of the limit is counted from there), resumeCalls
// after it. The worker then still waits for that read and the margin.
void noteReads() {
  __atomic_store_n(&gReadsAtWake, __atomic_load_n(&gReads, __ATOMIC_ACQUIRE),
                   __ATOMIC_RELAXED);
}
// With `gen`, only the pause of that number is ended: a sleep that began after it
// has its own ppWake. Both sides look under gStateLock, so none slips between.
void resumeCalls(const uint64_t* gen = nullptr) {
  IOLock* lock = gen != nullptr ? gStateLock : nullptr;
  if (lock != nullptr) IOLockLock(lock);
  bool ours = gen == nullptr ||
              __atomic_load_n(&gSleepGen, __ATOMIC_SEQ_CST) == *gen;
  if (ours) __atomic_store_n(&gInSleep, 0, __ATOMIC_SEQ_CST);
  if (lock != nullptr) IOLockUnlock(lock);
  if (!ours) return;
  // A copy read before the sleep is not a reading of the card that just woke,
  // and the clock its age comes from may pause while the Mac sleeps. Drop it
  // so nothing is published until the driver samples again.
  PMLogCopy::invalidate();
  signalWorker();
}

// Runs where the framebuffer starts the power management (thread context,
// before PowerPlay takes its lock), so setting a property is fine here.
//
// A later start (0.10.0) is handled like a sleep and its wake, on the same
// object or a new one: no call runs into it, the program loses its hold, and
// what was held goes back to stock once the framebuffer read the limit again.
// With a new object the old one is not called any more (it may be gone): the
// way back goes to the new one, never before that read, and writing goes off.
uint64_t wrapPPInit(void* self, void* config) {
  // The boot profile changes the card's behaviour: never on a read-only card.
  if (gAsked && gWatching && gGpuCount != 0 && !gReadOnlyCard) {
    UInt32 set = 0;
    for (size_t i = 0; i < gGpuCount; i++)
      if (gGpus[i]->setProperty(gpuctl::kProfileKey,
                                static_cast<unsigned long long>(gAskedValue),
                                32))
        set++;
    gSetCards = set;
    gSetDone = 1;
  }
  void* before = __atomic_load_n(&gPP, __ATOMIC_ACQUIRE);
  bool again = before != nullptr, already = false;
  uint64_t pause = 0;
  if (again) {
    already = pauseCalls("the driver starts again", false, &pause);
    noteReads();
    if (before != self)
      __atomic_store_n(&gReadsAtNew, __atomic_load_n(&gReads, __ATOMIC_ACQUIRE),
                       __ATOMIC_RELAXED);
  }
  uint64_t result = reinterpret_cast<t_ppinit>(orgPPInit)(self, config);
  // The object the control calls ppCWDDE on, kept once its init returned.
  if (before != self) __atomic_store_n(&gPP, self, __ATOMIC_RELEASE);
  if (again) {
    if (before != self) __atomic_store_n(&gSecondObject, 1, __ATOMIC_RELEASE);
    SYSLOG("gpuctl", "the driver started its power management again (%s)",
           before == self ? "the same object" : "a new object");
    // Inside a sleep, begun before this start or during it, ppWake does it.
    if (!already) resumeCalls(&pause);
  }
  return result;
}

uint64_t wrapPolicy(void* hwmgr, uint32_t mask) {
  gLastRequest = mask;
  OSBitOrAtomic(mask, &gSeenRequests);
  OSIncrementAtomic64(&gRequestCalls);
  return reinterpret_cast<t_policy>(orgPolicy)(hwmgr, mask);
}

// The power watch. These run in the driver's own path. GetPowerLimit and
// set_power_limit (which runs under the PowerPlay lock) only store numbers
// and take no lock; besides the original, set_power_limit only asks which
// thread it runs on (design v2, F6) and signals the worker for a limit above
// the one held with an OD8 state (0.10.2), and GetPowerLimit signals it at
// its first read and when it sees a second hwmgr. ppSleep and ppWake signal the
// worker's semaphore (F5), and ppSleep alone also takes gStateLock for the
// sleep handshake: it is entered with no AMD lock held, before the original
// takes the PowerPlay lock (phase 0d, sleep-race section 4).
uint64_t wrapGetLimit(void* hwmgr, uint32_t* watts) {
  uint64_t result = reinterpret_cast<t_getlimit>(orgGetLimit)(hwmgr, watts);
  if (static_cast<uint32_t>(result) == gpuctl::kPPResultOK && watts) {
    uint32_t w = *watts;
    uint64_t none = 0;
    bool first =
        __atomic_compare_exchange_n(&gBoot, &none, (1ULL << 32) | w, false,
                                    __ATOMIC_RELEASE, __ATOMIC_RELAXED);
    __atomic_store_n(&gLastReadW, w, __ATOMIC_RELAXED);
    // The card has more than the driver asked for: it lost that in a reset.
    uint64_t driver = __atomic_load_n(&gDriver, __ATOMIC_SEQ_CST);
    if (w > static_cast<uint32_t>(driver))
      __atomic_compare_exchange_n(&gDriver, &driver, 0, false, __ATOMIC_SEQ_CST,
                                  __ATOMIC_SEQ_CST);
    __atomic_fetch_add(&gReads, 1, __ATOMIC_RELEASE);
    // The first read: the worker reads OD8 2 s later, and turns writing off
    // now if the start-up limit is unbelievable.
    if (first) signalWorker();
  }
  void* known = nullptr;
  if (hwmgr != nullptr &&
      !__atomic_compare_exchange_n(&gHwmgr, &known, hwmgr, false,
                                   __ATOMIC_RELAXED, __ATOMIC_RELAXED) &&
      known != hwmgr) {
    __atomic_store_n(&gSecondObject, 1, __ATOMIC_RELEASE);
    signalWorker();
  }
  return result;
}
uint64_t wrapSetLimit(void* smu, const gpuctl::SetLimit* request) {
  // Read before the call (the request is the caller's), stored after it, so
  // the watts, source and result published always belong to one call.
  bool have = request != nullptr;
  uint32_t w = have ? request->watts : 0;
  uint32_t source = have ? request->source : 0;
  thread_t worker = __atomic_load_n(&gWorkerThread, __ATOMIC_ACQUIRE);
  bool mine = worker != nullptr && current_thread() == worker;
  uint64_t others = __atomic_load_n(&gOthersLimit, __ATOMIC_SEQ_CST);
  // Somebody else's, also when the driver sends one during an 0xa1. It counts
  // whatever the result: the firmware may have it all the same.
  bool own = mine && gOwnSend;
  uint64_t last = 0;
  if (have && !own) {
    uint64_t n = __atomic_add_fetch(&gOthersSent, 1, __ATOMIC_RELAXED);
    last = 1ULL << 63 | n << 32 | w;
    // Before the send: sendLimit looks at it again after each of its own, so
    // one that crosses that either is seen there or reaches the card later.
    // Not the kext's own limit sent once more (a change of the power source).
    if (w != 0 && w != __atomic_load_n(&gOwnW, __ATOMIC_SEQ_CST)) {
      __atomic_store_n(&gOwnW, 0, __ATOMIC_SEQ_CST);
      __atomic_store_n(&gDriver, last, __ATOMIC_SEQ_CST);
    }
  }
  uint64_t result = reinterpret_cast<t_setlimit>(orgSetLimit)(smu, request);
  if (have) {
    __atomic_store_n(&gLastSetW, w, __ATOMIC_RELAXED);
    __atomic_store_n(&gLastSetSource, source, __ATOMIC_RELAXED);
    __atomic_store_n(&gLastSetResult, static_cast<uint32_t>(result),
                     __ATOMIC_RELAXED);
    __atomic_fetch_add(&gSets, 1, __ATOMIC_RELEASE);
    // The worker's own 0x6e: it confirms the send with these.
    if (!own) {
      __atomic_store_n(&gOthersLimit, last, __ATOMIC_SEQ_CST);
      // Stored before gOd8Top is read, and the worker writes that one before
      // it reads this: one of the two always sees the other.
      if (w > __atomic_load_n(&gOd8Top, __ATOMIC_SEQ_CST)) signalWorker();
    } else if (static_cast<uint32_t>(result) == 0) {
      __atomic_store_n(&gOwnW, w, __ATOMIC_SEQ_CST);
      // Only what was there before this send. The driver's own way here
      // (setPowerTuneLimit) does not take the PowerPlay lock, so one that came
      // during the send may be the one the card has: it stays.
      __atomic_compare_exchange_n(&gOthersLimit, &others, 0, false,
                                  __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST);
    }
    if (mine) {
      __atomic_store_n(&gTagW, w, __ATOMIC_RELAXED);
      __atomic_store_n(&gTagResult, static_cast<uint32_t>(result),
                       __ATOMIC_RELAXED);
      __atomic_fetch_add(&gTagCount, 1, __ATOMIC_RELAXED);
    }
  }
  return result;
}
// Before the driver's own sleep starts; see pauseCalls.
uint64_t wrapSleep(void* self) {
  __atomic_fetch_add(&gSleeps, 1, __ATOMIC_RELAXED);
  pauseCalls("sleep", true);
  return reinterpret_cast<t_event>(orgSleep)(self);
}
// Between the GPU's power-up (before ppWake) and the end of ppWake nothing is
// sent (phase 0d, window C), so the calls go on only after the original.
uint64_t wrapWake(void* self) {
  noteReads();
  uint64_t result = reinterpret_cast<t_event>(orgWake)(self);
  __atomic_fetch_add(&gWakes, 1, __ATOMIC_RELAXED);
  resumeCalls();
  return result;
}
void turnOffLocked(gpuctl::WriteOff why);
void findGpus(void*, KernelPatcher&) {
  if (gTried) return;  // the library already came: nothing would use the cards
  auto info = DeviceInfo::create();
  if (info == nullptr) {
    gScanFailed = true;
    gScanned = true;
    return;
  }
  uint32_t vendor = 0, device = 0, revision = 0;
  if (info->videoBuiltin != nullptr &&
      WIOKit::getOSDataValue(info->videoBuiltin, "vendor-id", vendor) &&
      (vendor & 0xffff) == gpuctl::kVendorAMD)
    gAmdGpus++;
  for (size_t i = 0; i < info->videoExternal.size(); i++) {
    auto& gpu = info->videoExternal[i];
    if (gpu.video == nullptr ||
        !WIOKit::getOSDataValue(gpu.video, "vendor-id", vendor))
      continue;
    // Every AMD GPU counts, also one whose other ids cannot be read.
    if ((vendor & 0xffff) == gpuctl::kVendorAMD) gAmdGpus++;
    if (!WIOKit::getOSDataValue(gpu.video, "device-id", device) ||
        !WIOKit::getOSDataValue(gpu.video, "revision-id", revision))
      continue;
    if (!gpuctl::deviceReadable(vendor & 0xffff, device & 0xffff,
                                revision & 0xff) ||
        gGpuCount >= kMaxGpus)
      continue;
    gpu.video->retain();
    gGpus[gGpuCount++] = gpu.video;
    if (gGpuCount == 1)
      gCardKind = gpuctl::cardKind(vendor & 0xffff, device & 0xffff,
                                   revision & 0xff);
    if (gpuctl::deviceAllowed(vendor & 0xffff, device & 0xffff,
                              revision & 0xff))
      gWritableGpus++;
  }
  DeviceInfo::deleter(info);
  // Any readable card that may not write: every sender refuses from now on.
  gReadOnlyCard = gWritableGpus != gGpuCount;
  gpuctl::WriteOff scan = gpuctl::scanReason(
      static_cast<uint32_t>(gGpuCount), static_cast<uint32_t>(gWritableGpus));
  if (scan != gpuctl::WriteOff::None && gStateLock != nullptr) {
    // Off from the scan on, before the library or any program can ask. Only
    // the one card being read only marks it so (two cards: NotOneCard).
    IOLockLock(gStateLock);
    if (scan == gpuctl::WriteOff::ReadOnlyCard) gOwner.markReadOnly();
    turnOffLocked(scan);
    IOLockUnlock(gStateLock);
  }
  gScanned = true;
  SYSLOG("gpuctl", "%u readable card(s), %u of them writable, %u AMD GPU(s)",
         static_cast<unsigned>(gGpuCount), static_cast<unsigned>(gWritableGpus),
         static_cast<unsigned>(gAmdGpus));
}

// Routes one function after checking its first bytes. False changes nothing.
bool routeOne(KernelPatcher& patcher, size_t index, mach_vm_address_t address,
              size_t size, const char* symbol, const uint8_t* want, size_t n,
              void* wrapper, mach_vm_address_t& org, const char* name) {
  auto at = patcher.solveSymbol(index, symbol, address, size);
  if (at == 0) {
    patcher.clearError();
    SYSLOG("gpuctl", "%s: %s not found", name, symbol);
    return false;
  }
  if (at < address || at >= address + size) {
    SYSLOG("gpuctl", "%s: %s outside the library", name, symbol);
    return false;
  }
  auto entry = reinterpret_cast<const uint8_t*>(at);
  size_t available = static_cast<size_t>(address + size - at);
  if (gpusens::entryIsRouted(entry, available)) {
    SYSLOG("gpuctl", "%s: %s already routed by another kext", name, symbol);
    return false;
  }
  if (!gpuctl::bytesMatch(entry, available, want, n)) {
    SYSLOG("gpuctl", "%s: %s does not start as expected", name, symbol);
    return false;
  }
  KernelPatcher::RouteRequest requests[]{{symbol, wrapper, org}};
  bool routed = patcher.routeMultipleLong(index, requests, address, size);
  auto error = patcher.getError();
  patcher.clearError();
  if (routed && error == KernelPatcher::Error::NoError && org != 0 &&
      gpusens::entryIsRouted(entry, available))
    return true;
  SYSLOG("gpuctl", "%s: %s route failed (%d)", name, symbol, error);
  return false;
}

// ppCWDDE is called, not routed: found and checked like a routed function,
// and left alone when another kext routes it.
void findCwdde(KernelPatcher& patcher, size_t index, mach_vm_address_t address,
               size_t size, const char* name) {
  auto at = patcher.solveSymbol(index, gpuctl::kCwddeSymbol, address, size);
  if (at == 0) {
    patcher.clearError();
    SYSLOG("gpuctl", "%s: ppCWDDE not found", name);
    return;
  }
  if (at < address || at >= address + size) return;
  auto entry = reinterpret_cast<const uint8_t*>(at);
  size_t available = static_cast<size_t>(address + size - at);
  if (gpusens::entryIsRouted(entry, available) ||
      !gpuctl::bytesMatch(entry, available, gpuctl::kCwddeEntry,
                          gpuctl::kCwddeBytes)) {
    SYSLOG("gpuctl", "%s: ppCWDDE does not start as expected", name);
    return;
  }
  gCwdde = at;
}

// ---------------------------------------------------------------- worker --

// The way back after writing went off (under gStateLock): a change may still
// be on the card, a limit as well as an OD8 state, so the start-up state goes
// out from the worker, kRevertTries tries 500 ms apart, once per boot. Then
// nothing more is sent.
bool gOffBackArmed{false};
uint32_t gOffBackLeft{0};
uint64_t gOffBackAt{0};

// Under gStateLock. Writing off until restart: the first reason is kept. A
// set still waiting in the slot is answered "off" at once (a running one is
// finished by the worker). A change that may still be on the card gets the
// way back above (gOffBack*).
void turnOffLocked(gpuctl::WriteOff why) {
  // The first reason, unless a read-only card's gives way (keptReason).
  gWriteOff = gpuctl::keptReason(gWriteOff, why);
  gOwner.turnOff();
  gPendingRevert = 0;
  if (gHeld.any() && !gTornDown && !gOffBackArmed && !gReadOnlyCard) {
    gOffBackArmed = true;
    gOffBackLeft = gpuctl::kRevertTries;
    gOffBackAt = nowMs() + gpuctl::kRevertRetryMs;
    signalWorker();
  }
  uint64_t t = 0, c = 0;
  uint32_t w = 0;
  if (gSlot.take(&t, &c, &w)) {
    gSlot.finish(t, gpuctl::Reply::Off);
    gLastReply = gpuctl::Reply::Off;
  }
  IOLockWakeup(gStateLock, &gSlot, false);
}
// Under gStateLock, after gHeld changed: what set_power_limit compares with.
void publishTopLocked() {
  __atomic_store_n(&gOd8Top, gHeld.od8 ? gHeld.top(bootW()) : ~0U,
                   __ATOMIC_SEQ_CST);
}
// Under gStateLock: whether somebody else's limit is on the card, above the one
// held with the OD8 state there, and gHeld did not know of it. It does now.
bool noteOthersLocked() {
  uint64_t last = __atomic_load_n(&gOthersLimit, __ATOMIC_SEQ_CST);
  uint32_t w = static_cast<uint32_t>(last);
  if (last == 0 || last == gOthersSeen || !gHeld.od8 || w <= gHeld.top(bootW()))
    return false;
  gOthersSeen = last;
  gHeld.limitUnsure(w);
  return true;
}
// Under gStateLock: the program loses all it holds, and the worker sends the
// way back if there is anything to send. Whether it has to be signalled.
bool dropLocked(uint64_t client) {
  uint64_t id = gOwner.release(client);
  if (id != 0) gPendingRevert = id;
  return id != 0;
}
bool sleepingLocked() {
  return gOwner.isSleeping() ||
         __atomic_load_n(&gInSleep, __ATOMIC_SEQ_CST) != 0;
}
// What programs are told: also once a sleep took their hold in advance.
bool saysSleepingLocked() {
  return sleepingLocked() || gOwner.sleepIsNear(nowMs());
}
bool readyLocked() {
  return gWorkerUp && !gTornDown && gCwdde != 0 &&
         __atomic_load_n(&gPP, __ATOMIC_ACQUIRE) != nullptr &&
         gpuctl::bootValuePlausible(bootW(), gCardKind, gAllowMpt);
}
// Whether something may not be at its start-up state. Once off, Owner keeps
// its "changed" mark for good; what the kext confirmed decides then.
bool changedLocked() {
  if (gOwner.isOff()) return gHeld.any();
  return gOwner.isChanged();
}

// kOd8Held*: a change that is on its way counts as not confirmed.
uint64_t od8HeldLocked() {
  if (!gHeld.od8) return 0;
  return gHeld.od8Bits != 0 ? gHeld.od8Bits : gpuctl::kOd8HeldUnknown;
}

// The worker's view of sleep and wake (worker-only).
uint64_t wSeenGen{0};

// One ppCWDDE call on the worker's thread. False: nothing was called (torn
// down, no object yet, or asleep, also a whole sleep and wake the worker has
// not seen yet: checked under the lock right before).
bool callCwdde(const void* in, uint32_t inSize, void* out, uint32_t* outSize,
               uint32_t* ret) {
  IOLockLock(gStateLock);
  void* pp = __atomic_load_n(&gPP, __ATOMIC_ACQUIRE);
  // A second object is only known to be up once the framebuffer read the limit
  // after its init: without that read nothing is sent to it.
  bool notUp = __atomic_load_n(&gSecondObject, __ATOMIC_ACQUIRE) != 0 &&
               __atomic_load_n(&gReads, __ATOMIC_ACQUIRE) ==
                   __atomic_load_n(&gReadsAtNew, __ATOMIC_RELAXED);
  // Without the sleep and wake watchers the sleep count never moves, so an
  // object from before a sleep would pass: refuse here as well, not only in
  // the start-up refusal (review F4).
  if (gTornDown || pp == nullptr || notUp || gCwdde == 0 || !gWatchSleep ||
      !gWatchWake || sleepingLocked() ||
      __atomic_load_n(&gSleepGen, __ATOMIC_SEQ_CST) != wSeenGen) {
    IOLockUnlock(gStateLock);
    return false;
  }
  gInFlight = true;
  IOLockUnlock(gStateLock);
  *ret = reinterpret_cast<t_cwdde>(gCwdde)(pp, in, inSize, out, outSize);
  IOLockLock(gStateLock);
  gInFlight = false;
  IOLockWakeup(gStateLock, &gInFlight, false);
  IOLockUnlock(gStateLock);
  return true;
}
gpuctl::Access askAccess() {
  if (gReadOnlyCard) return gpuctl::Access::No;  // the only 0x2a: never here
  gpuctl::EscapeHeader q = gpuctl::accessQuery();
  gpuctl::AccessOut out = gpuctl::accessAnswer();
  uint32_t outSize = sizeof(out), ret = 0;
  if (!callCwdde(&q, sizeof(q), &out, &outSize, &ret))
    return gpuctl::Access::No;
  return gpuctl::classifyAccess(ret, outSize, out);
}
// Worker-only: whether a limit of the last sendLimit is on the card, also when
// a later try of it was not taken.
bool wLimitOut{false};
// Worker-only: the driver's last limit when a program asked for a raise.
uint64_t wDriverAtRaise{0};
// The most the driver wants the card to have now, ~0 = it said nothing.
uint32_t driverTop() {
  return gpuctl::driverTop(__atomic_load_n(&gDriver, __ATOMIC_SEQ_CST),
                           wDriverAtRaise, bootW());
}
gpuctl::Sent sendOnce(gpuctl::SetLimitIn in) {
  uint32_t watts = in.watts;
  __atomic_store_n(&gTagCount, 0, __ATOMIC_RELAXED);
  __atomic_store_n(&gTagW, 0, __ATOMIC_RELAXED);
  __atomic_store_n(&gTagResult, 0, __ATOMIC_RELAXED);
  uint32_t outSize = 0, ret = 0;
  gOwnSend = true;
  bool called = callCwdde(&in, sizeof(in), nullptr, &outSize, &ret);
  gOwnSend = false;
  if (!called) return gpuctl::Sent::NotSent;
  gpuctl::SendSeen seen{__atomic_load_n(&gTagCount, __ATOMIC_RELAXED),
                        __atomic_load_n(&gTagW, __ATOMIC_RELAXED),
                        __atomic_load_n(&gTagResult, __ATOMIC_RELAXED)};
  gpuctl::Sent sent = gpuctl::classifySend(ret, seen, watts);
  SYSLOG("gpuctl", "0x6e %u W: ppCWDDE 0x%x, %u send(s) seen (%u W, %u): %s",
         watts, ret, seen.count, seen.watts, seen.result,
         sent == gpuctl::Sent::Confirmed ? "confirmed"
         : sent == gpuctl::Sent::NotSent ? "not sent"
                                         : "NOT CONFIRMED");
  return sent;
}
// ceil: the card's ceiling for a request with the raise flag (0.9.0), 0 for
// everything else (then nothing above the start-up value is built). What goes
// out is never above driverTop (0.10.2); that one may be below the card's floor
// or no step of 10 W, because the driver sent it itself. If the driver changed
// its mind during the send, again.
gpuctl::Sent sendLimit(uint32_t boot, uint32_t floor, uint32_t watts,
                       uint32_t ceil = 0) {
  wLimitOut = false;
  if (gReadOnlyCard) return gpuctl::Sent::NotSent;  // never on a read-only card
  gpuctl::SetLimitIn in;
  if (!gpuctl::makeSetLimit(boot, floor, watts, &in, ceil, gCardKind,
                            gAllowMpt))
    return gpuctl::Sent::Failed;
  for (uint32_t tryNo = 1;; tryNo++) {
    uint32_t top = driverTop();
    in.watts = top < watts ? top : watts;
    gpuctl::Sent sent = sendOnce(in);
    wLimitOut |= sent == gpuctl::Sent::Confirmed;
    top = driverTop();
    bool still = in.watts == (top < watts ? top : watts);
    if (sent != gpuctl::Sent::Confirmed || still || tryNo == 3) return sent;
  }
}

bool wAsleep{false};
bool wWakeWaiting{false};
bool wWakeRead{false};  // the read (or 10 s) came: the margin runs
uint64_t wWakeGen{0}, wWakeReads{0}, wWakeStart{0}, wWakeReadMs{0};

bool sleepStarted() {
  return __atomic_load_n(&gSleepGen, __ATOMIC_SEQ_CST) != wSeenGen ||
         __atomic_load_n(&gInSleep, __ATOMIC_SEQ_CST) != 0;
}
// Waits on the semaphore until `untilMs` (0 = until signalled). A signal
// ends the wait early; the caller looks at everything again. Only a wait
// that took the token clears gSignalled (signalWorker), so the semaphore
// holds one token at most and a timed wait really waits.
void waitUntil(uint64_t untilMs) {
  kern_return_t kr;
  if (untilMs == 0) {
    kr = semaphore_wait(gSem);
  } else {
    uint64_t now = nowMs();
    if (untilMs <= now) return;
    kr = semaphore_wait_deadline(gSem,
                                 mach_absolute_time() + msToAbs(untilMs - now));
  }
  if (kr == KERN_SUCCESS) __atomic_store_n(&gSignalled, 0, __ATOMIC_SEQ_CST);
}

// A request in the slot while the Mac sleeps: answered at once.
void refuseWaiting(gpuctl::Reply reply) {
  uint64_t t = 0, c = 0;
  uint32_t w = 0;
  IOLockLock(gStateLock);
  if (gSlot.take(&t, &c, &w)) {
    gSlot.finish(t, reply);
    gLastReply = reply;
    IOLockWakeup(gStateLock, &gSlot, false);
  }
  IOLockUnlock(gStateLock);
}

enum class Od8Result : uint32_t {
  Confirmed,   // sent and read back as sent
  NotApplied,  // the GPU did not take it (asleep, blocked): nothing changed
               // that is known; the staged state is unknown
  Refused,     // the checks refused it: nothing sent
  Failed,      // an error, or a read-back that does not match
};
// Whether phase A read OD8 cleanly, so a change can be checked at all.
bool od8Ready() {
  if (gOd8Lock == nullptr) return false;
  IOLockLock(gOd8Lock);
  bool ok = gOd8HaveStock && !gOd8StockOdd && gOd8State == gpuctl::Od8Read::Ok;
  IOLockUnlock(gOd8Lock);
  return ok;
}

// The card's power range now (0.8.0): the start-up limit and the first clean
// 0x9f. Takes gOd8Lock only: call it before gStateLock, never under it.
gpuctl::PowerRange rangeNow() {
  uint32_t boot = bootW();
  if (gOd8Lock == nullptr)
    return gpuctl::powerRange(boot, false, false, gpuctl::Od8InitialOut{},
                              gCardKind, gAllowMpt);
  IOLockLock(gOd8Lock);
  gpuctl::PowerRange r =
      gpuctl::powerRange(boot, gOd8HaveStock, gOd8StockOdd, gOd8Stock,
                         gCardKind, gAllowMpt);
  IOLockUnlock(gOd8Lock);
  return r;
}
Od8Result od8WayBackOnce();
void runSetOd8(uint64_t t, uint64_t client, const gpuctl::Od8Want& want);

// Under gStateLock, for the log.
const char* leftTextLocked() {
  if (gHeld.od8 && gHeld.lower(bootW()) && gHeld.unsureW == 0)
    return "OD8 is not confirmed back, so the lower limit stays";
  return gHeld.both()    ? "the limit and OD8 are not confirmed back"
         : gHeld.power() ? "the limit is not confirmed back"
         : gHeld.od8     ? "OD8 is not confirmed back"
                         : "nothing is left";
}
// Sends a limit that is taken already, once: the start-up one (whatever the
// floor), or the held one again.
gpuctl::TryResult limitOnce(uint32_t watts) {
  uint32_t boot = bootW(), floor = 0, ceil = 0;
  if (watts != boot) {
    gpuctl::PowerRange range = rangeNow();
    floor = range.floorW;
    if (watts > boot) ceil = range.ceilW;
  }
  gpuctl::Access a = askAccess();
  gpuctl::Sent s = a == gpuctl::Access::Yes
                       ? sendLimit(boot, floor, watts, ceil)
                       : gpuctl::Sent::NotSent;
  return gpuctl::tryResult(a, s);
}
gpuctl::TryResult od8Once() {
  Od8Result o = od8WayBackOnce();
  return o == Od8Result::Confirmed    ? gpuctl::TryResult::Confirmed
         : o == Od8Result::NotApplied ? gpuctl::TryResult::Transient
                                      : gpuctl::TryResult::Failed;
}
// One round of the way back: each part of the record gets one try, in
// nextBack's order, and is struck when it is confirmed. A raised limit the GPU
// was too busy for ends the round, so the next round starts with it again and
// the order holds; with `all` (writing goes off: better one of them at stock
// than none) OD8 is tried all the same. OD8 that did not go back keeps a lower
// limit where it is (0.10.1), and nothing else. The worst result, Confirmed
// when nothing is left.
//
// A higher limit that somebody else sent (0.10.2) is looked at once, before the
// first part: a driver that sends one after each of ours cannot keep the round
// from its end. workerPass sees what comes later.
gpuctl::TryResult backRound(bool all) {
  gpuctl::TryResult worst = gpuctl::TryResult::Confirmed;
  uint32_t boot = bootW(), skip = 0;
  IOLockLock(gStateLock);
  noteOthersLocked();
  IOLockUnlock(gStateLock);
  for (;;) {
    IOLockLock(gStateLock);
    gpuctl::Part part = gpuctl::nextBack(gHeld, boot, skip);
    uint32_t watts = part == gpuctl::kPartLower ? gHeld.watts : boot;
    IOLockUnlock(gStateLock);
    if (part == gpuctl::kPartNone) return worst;
    gpuctl::TryResult r =
        part == gpuctl::kPartOd8 ? od8Once() : limitOnce(watts);
    bool ok = r == gpuctl::TryResult::Confirmed;
    bool failed = r == gpuctl::TryResult::Failed;
    IOLockLock(gStateLock);
    if (part == gpuctl::kPartLower) {
      if (ok) gHeld.unsureW = 0;
    } else if (part == gpuctl::kPartPower) {
      if (ok) {
        gHeld.powerBack();
        gReverts++;
      } else if (failed) {
        gHeld.limitUnsure(boot);
      }
    } else if (ok) {
      gHeld.od8Back();
      gOd8Reverts++;
    } else if (failed) {
      gHeld.od8Bits |= gpuctl::kOd8HeldUnknown;
    }
    publishTopLocked();
    IOLockUnlock(gStateLock);
    if (ok) continue;
    skip |= part;
    // The lower limit was to make OD8's way back safe: OD8 goes back all the
    // same, which is as good, and says how the round went.
    if (part == gpuctl::kPartLower) continue;
    // That 0xa1 may have cost the lower limit: it may be sent once more.
    if (part == gpuctl::kPartOd8) skip &= ~uint32_t(gpuctl::kPartLower);
    if (worst != gpuctl::TryResult::Failed) worst = r;
    if (!failed && !all && part == gpuctl::kPartPower) return worst;
  }
}

// The one way back (0.10.0), whoever asked for it: a release, a closed
// connection, 30 s of silence, a wake, the watchdog or a change that was not
// taken. It takes back all of the record (gHeld).
void runRevert() {
  IOLockLock(gStateLock);
  uint64_t id = gPendingRevert;
  IOLockUnlock(gStateLock);
  if (id == 0) return;
  for (uint32_t tryNo = 1;; tryNo++) {
    // Before every try: still this way back, writing still on, not torn
    // down. A turnOff during the wait between tries clears gPendingRevert;
    // then nothing more is sent here.
    IOLockLock(gStateLock);
    bool stillWanted =
        gPendingRevert == id && !gOwner.isOff() && !gTornDown && !gReadOnlyCard;
    IOLockUnlock(gStateLock);
    if (!stillWanted) return;
    gpuctl::TryResult r = gpuctl::TryResult::Transient;
    if (!sleepStarted()) r = backRound(false);
    // willSleep drops a way back a sleep ran into; the parts still in the
    // record go back after the wake.
    gpuctl::Next next = gpuctl::afterRevertTry(tryNo, r, sleepStarted());
    if (next == gpuctl::Next::Abort) return;
    IOLockLock(gStateLock);
    bool current = gPendingRevert == id;
    const char* left = leftTextLocked();
    if (next == gpuctl::Next::Done) {
      gOwner.reverted(id, nowMs());
      if (current) {
        gPendingRevert = 0;
        if (gOffAfterWayBack != gpuctl::WriteOff::None)
          turnOffLocked(gOffAfterWayBack);
      }
    } else if (next == gpuctl::Next::GiveUp) {
      gOwner.revertFailed(id);
      if (current) gPendingRevert = 0;
      // Writing goes off, and the off-back tries again.
      if (gOwner.isOff())
        turnOffLocked(gOffAfterWayBack == gpuctl::WriteOff::Od8Watchdog
                          ? gOffAfterWayBack
                          : gpuctl::WriteOff::RevertFailed);
    }
    IOLockUnlock(gStateLock);
    if (next == gpuctl::Next::Done) {
      SYSLOG("gpuctl", "way back %llu: all at start-up values (try %u)", id,
             tryNo);
      return;
    }
    if (next == gpuctl::Next::GiveUp) {
      SYSLOG("gpuctl", "way back %llu failed after %u tries (%s): writing off",
             id, tryNo, left);
      return;
    }
    if (!current) return;  // a newer one replaced it: the next pass runs it
    uint64_t until = nowMs() + gpuctl::kRevertRetryMs;
    while (nowMs() < until && !sleepStarted()) waitUntil(until);
  }
}
// A change went wrong: the program loses everything it holds, each part gets
// one try to go back, and writing goes off until restart (the off-back then
// tries for whatever is left).
void undoAndTurnOff(uint64_t client, gpuctl::WriteOff why) {
  IOLockLock(gStateLock);
  gOwner.release(client);
  gPendingRevert = 0;
  IOLockUnlock(gStateLock);
  backRound(true);
  IOLockLock(gStateLock);
  turnOffLocked(why);
  IOLockUnlock(gStateLock);
}

bool od8DogSees();

// Under gStateLock. A change that was being sent when a coming sleep took the
// hold: it is on its way back already, so the program hears "sleeping".
gpuctl::Reply afterSleepTookLocked(gpuctl::Reply reply) {
  return reply == gpuctl::Reply::Ok && gOwner.sleepIsNear(nowMs())
             ? gpuctl::Reply::Sleeping
             : reply;
}

void runSet() {
  uint64_t t = 0, client = 0;
  uint32_t watts = 0;
  IOLockLock(gStateLock);
  bool have = gSlot.take(&t, &client, &watts);
  bool off = have && gOwner.isOff();
  bool od8 = have && gSlotKind == 1;
  bool raise = have && gSlotKind == 0 && gSlotRaise;
  gpuctl::Od8Want want = gSlotWant;
  gSlotKind = 0;
  gSlotRaise = false;
  if (off) {  // off: answered at once, nothing is asked of the driver
    gSlot.finish(t, gpuctl::Reply::Off);
    gLastReply = gpuctl::Reply::Off;
    IOLockWakeup(gStateLock, &gSlot, false);
  }
  IOLockUnlock(gStateLock);
  if (!have || off) return;
  if (od8) {
    runSetOd8(t, client, want);
    return;
  }
  uint32_t boot = bootW();
  gpuctl::PowerRange range = rangeNow();
  uint32_t floor = range.floorW;  // fixed once known; 0 = not known
  // The ceiling only for a request that asked to raise (0.9.0).
  uint32_t ceil = raise ? range.ceilW : 0;
  // 0.10.0: the start-up value, asked for while an OD8 state is held too: only
  // the limit goes back, and that is taken whatever the floor.
  bool back = watts == boot;
  if (back) floor = 0;
  // A raised limit is held under the watchdog: never one it cannot watch.
  bool blind = raise && watts > boot && !od8DogSees();
  // 0x2a first: a GPU that is not up changes nothing, not even Owner.
  gpuctl::Access access = blind ? gpuctl::Access::No : askAccess();
  IOLockLock(gStateLock);
  gpuctl::Reply reply = gpuctl::Reply::Ok;
  bool go = false;
  if (!gSlot.wanted(t))
    reply = gpuctl::Reply::Cancelled;
  else if (sleepingLocked())
    reply = gpuctl::Reply::Sleeping;
  else if (blind)
    reply = gpuctl::Reply::NoReadings;
  else if (access != gpuctl::Access::Yes)
    reply = gpuctl::Reply::NotReady;
  else if (!back && gpuctl::routeSet(boot, floor, watts, ceil, gCardKind,
                                     gAllowMpt) != gpuctl::SetRoute::Change)
    reply = gpuctl::Reply::BadArgs;  // the client routed it already
  else {
    reply = gpuctl::replyFor(gOwner.change(client, nowMs()));
    go = reply == gpuctl::Reply::Ok;
    // Before the send, like Owner's mark. If it is not confirmed the card may
    // have either limit, or the start-up one.
    if (go) gHeld.limitUnsure(watts > boot ? watts : boot);
    if (go && watts > boot)
      wDriverAtRaise = __atomic_load_n(&gDriver, __ATOMIC_SEQ_CST);
  }
  if (!go) {
    gSlot.finish(t, reply);
    gLastReply = reply;
    IOLockWakeup(gStateLock, &gSlot, false);
    IOLockUnlock(gStateLock);
    return;
  }
  IOLockUnlock(gStateLock);

  gpuctl::Sent sent = sendLimit(boot, floor, watts, ceil);
  // Not confirmed: the limit is not known. Everything goes back once, then
  // writing is off until restart. The program hears "failed" only once all of
  // that is done.
  if (sent == gpuctl::Sent::Failed)
    undoAndTurnOff(client, gpuctl::WriteOff::SendFailed);

  IOLockLock(gStateLock);
  if (sent == gpuctl::Sent::Failed) {
    reply = gpuctl::Reply::Failed;
  } else if (sent == gpuctl::Sent::Confirmed) {
    gHeld.unsureW = 0;
    gHeld.watts = back ? 0 : watts;
    publishTopLocked();
    (back ? gReverts : gChanges)++;
    if (!gHeld.any()) dropLocked(client);
    reply = gpuctl::Reply::Ok;
  } else if (gHeld.od8 && !wLimitOut) {
    // Busy or not ready: nothing reached the firmware, so the card still has
    // what it had, and the program keeps it (0.10.0).
    gHeld.unsureW = 0;
    reply = gpuctl::Reply::Busy;
  } else {
    // The same with nothing else held, or a limit went out and the next one,
    // for a driver that changed its mind meanwhile, did not: all goes back
    // (always safe); the program hears "busy".
    dropLocked(client);
    reply = gpuctl::Reply::Busy;
  }
  reply = afterSleepTookLocked(reply);
  gSlot.finish(t, reply);
  gLastReply = reply;
  IOLockWakeup(gStateLock, &gSlot, false);
  IOLockUnlock(gStateLock);
  if (sent == gpuctl::Sent::Confirmed)
    SYSLOG("gpuctl", "change: %u W %s (boot %u W)", watts,
           back ? "again, OD8 stays held" : "held", boot);
  if (sent == gpuctl::Sent::Failed)
    SYSLOG("gpuctl", "a change to %u W was not confirmed: writing off", watts);
}

// OD8 phase A, on the worker's thread only: the two read-only escapes, once
// 2 s after the framebuffer's first read of the power limit and once after
// each wake's margin (design-od8.md v2). Nothing is sent to the firmware.
gpuctl::Od8InitialOut wOd8Init{};  // worker-only buffers, not on the stack
gpuctl::Od8CurrentOut wOd8Cur{};
bool wOd8BootSeen{false};
bool wOd8Due{false};
bool wOd8Stopped{false};  // an answer that did not fit: no more reads
uint64_t wOd8At{0};
uint32_t wOd8TriesNow{0};

void od8Due(uint64_t at) {
  wOd8BootSeen = true;
  wOd8Due = !wOd8Stopped;
  wOd8At = at;
  wOd8TriesNow = 0;
}

// One try of both reads. Returns what to publish: Ok or Odd only when both
// answers carried data (then wOd8Init and wOd8Cur are this try's). An odd
// 0x9f still sends 0xa0, so the numbers published always belong together;
// *initOdd says the defaults themselves were odd.
gpuctl::Od8Read od8Try(uint32_t* ret, uint32_t* odd, uint32_t* oddEscape,
                       bool* initOdd) {
  *ret = 0;
  *odd = 0;
  *oddEscape = 0;
  *initOdd = false;
  gpuctl::EscapeHeader q = gpuctl::od8Query(gpuctl::kEscapeOd8Initial);
  gpuctl::od8PrepareInitial(&wOd8Init);
  uint32_t size = sizeof(wOd8Init);
  if (!callCwdde(&q, sizeof(q), &wOd8Init, &size, ret))
    return gpuctl::Od8Read::NotCalled;
  gpuctl::Od8Read ri = gpuctl::od8CheckInitial(*ret, size, wOd8Init, odd);
  if (ri != gpuctl::Od8Read::Ok && ri != gpuctl::Od8Read::Odd) return ri;
  if (ri == gpuctl::Od8Read::Odd) {
    *oddEscape = gpuctl::kEscapeOd8Initial;
    *initOdd = true;
  }
  q = gpuctl::od8Query(gpuctl::kEscapeOd8Current);
  gpuctl::od8PrepareCurrent(&wOd8Cur);
  size = sizeof(wOd8Cur);
  uint32_t retCur = 0, oddCur = 0;
  if (!callCwdde(&q, sizeof(q), &wOd8Cur, &size, &retCur)) {
    *odd = 0;
    *oddEscape = 0;
    return gpuctl::Od8Read::NotCalled;
  }
  *ret = retCur;
  gpuctl::Od8Read rc = gpuctl::od8CheckCurrent(retCur, size, wOd8Cur, &oddCur);
  if (rc != gpuctl::Od8Read::Ok && rc != gpuctl::Od8Read::Odd) {
    *odd = 0;
    *oddEscape = 0;
    return rc;
  }
  if (rc == gpuctl::Od8Read::Odd && *odd == 0) {
    *odd = oddCur;
    *oddEscape = gpuctl::kEscapeOd8Current;
  }
  return ri == gpuctl::Od8Read::Odd || rc == gpuctl::Od8Read::Odd
             ? gpuctl::Od8Read::Odd
             : gpuctl::Od8Read::Ok;
}

// Publishes one try's result (wOd8Init / wOd8Cur when complete). A try that
// will be repeated publishes its state only while nothing was ever read.
void od8Publish(gpuctl::Od8Read r, uint32_t ret, uint32_t odd,
                uint32_t oddEscape, bool initOdd, bool again, uint64_t now) {
  bool complete = r == gpuctl::Od8Read::Ok || r == gpuctl::Od8Read::Odd;
  IOLockLock(gOd8Lock);
  gOd8Tries++;
  if (!again || !gOd8HaveCurrent) {
    gOd8State = r;
    gOd8LastRet = ret;
    gOd8OddEntry = odd;
    gOd8OddEscape = oddEscape;
  }
  if (complete) {
    // "Stock" is the first complete read; StockOdd marks one whose defaults
    // were not as expected (then no OD8 change is ever made).
    if (!gOd8HaveStock) {
      gOd8Stock = wOd8Init;
      gOd8StockOdd = initOdd;
      gOd8HaveStock = true;
    } else if (!gpuctl::od8SameDefaults(gOd8Stock, wOd8Init)) {
      gOd8DefaultsMoved = true;
    }
    gOd8Latest = wOd8Init;
    if (!gOd8HaveCurrent) gOd8BootCurrent = wOd8Cur;
    gOd8Current = wOd8Cur;
    gOd8HaveCurrent = true;
    gOd8Reads++;
    gOd8LastReadMs = now;
  }
  IOLockUnlock(gOd8Lock);
}

void od8Run() {
  uint32_t ret = 0, odd = 0, oddEscape = 0;
  bool initOdd = false;
  gpuctl::Od8Read r = od8Try(&ret, &odd, &oddEscape, &initOdd);
  wOd8TriesNow++;
  bool again = gpuctl::od8Retry(r) && wOd8TriesNow < gpuctl::kOd8Tries;
  if (r == gpuctl::Od8Read::Error) wOd8Stopped = true;
  uint64_t now = nowMs();
  od8Publish(r, ret, odd, oddEscape, initOdd, again, now);
  if (again) {
    wOd8At = now + gpuctl::kOd8RetryMs;
    return;
  }
  wOd8Due = false;
  SYSLOG("gpuctl", "OD8 read (try %u): %s, ppCWDDE 0x%x, odd entry %u of 0x%x",
         wOd8TriesNow, gpuctl::od8ReadText(r), ret, odd, oddEscape);
}

// ------------------------------------------------- OD8 writes (worker only) --
//
// design-od8-b.md v3.1. Each change: read 0x9f + 0xa0 fresh, check, build the
// whole call, send 0xa1, read both back and compare, and check that the
// driver kept nothing for its replay. The way back is the same call for the
// stock state, checked only for an unchanged layout.

gpuctl::Od8InitialOut wOd8First{};   // a copy of stock, worker-only
gpuctl::Od8InitialOut wOd8Fresh{};   // the 0x9f right before a call
gpuctl::Od8CurrentOut wOd8Before{};  // the 0xa0 right before a call
gpuctl::Od8CurrentOut wOd8Out{};     // 0xa1's own answer
gpuctl::Od8SetIn wOd8In{};
uint32_t wOd8Mismatch{0};  // the last read-back's odd entry + 1, or 0
gpuctl::Od8Watch wDog{};   // the fan watchdog's state

const uint8_t kEmptyReplay[12] = {0x0c, 0, 0, 0, 0, 0, 0, 0, 0x02, 0, 0, 0};
// The driver's replay list on the GPU is still the empty one (report.md
// 11.7): it kept none of our calls. Unknown (no property) counts as not.
bool replayEmpty() {
  auto gpu = gGpus[0];
  if (gpu == nullptr) return false;
  auto d = OSDynamicCast(OSData, gpu->getProperty("PP_CNEscapeInput"));
  return d != nullptr && d->getLength() == sizeof(kEmptyReplay) &&
         memcmp(d->getBytesNoCopy(), kEmptyReplay, sizeof(kEmptyReplay)) == 0;
}

// Reads 0x9f + 0xa0 now and publishes them (the same as a phase A read).
gpuctl::Od8Read od8ReadNow() {
  uint32_t ret = 0, odd = 0, oddEscape = 0;
  bool initOdd = false;
  gpuctl::Od8Read r = od8Try(&ret, &odd, &oddEscape, &initOdd);
  // One read that did not work does not take back that OD8 can be used here:
  // until 0.10.2 every change was refused from then on, until the next wake.
  // The next request reads again anyway. A read that a sleep stopped is
  // published: the wake reads again.
  bool passes = gpuctl::od8Retry(r) && r != gpuctl::Od8Read::NotCalled;
  od8Publish(r, ret, odd, oddEscape, initOdd, passes, nowMs());
  return r;
}

// Step 1 of a change or a way back: fresh read, checks, the bytes. On
// Confirmed, wOd8In / wOd8Before hold the call and the values before it.
Od8Result od8Prepare(const gpuctl::Od8Want& want, bool wayBack,
                     gpuctl::Od8Check* check) {
  *check = gpuctl::Od8Check::Ok;
  gpuctl::Od8Read r = od8ReadNow();
  if (r == gpuctl::Od8Read::NoData || r == gpuctl::Od8Read::NotCalled)
    return Od8Result::NotApplied;
  bool haveStock, stockOdd;
  IOLockLock(gOd8Lock);
  haveStock = gOd8HaveStock;
  stockOdd = gOd8StockOdd;
  if (haveStock) wOd8First = gOd8Stock;
  IOLockUnlock(gOd8Lock);
  if (wayBack) {
    // Never refused by the request checks (design v3.1 D): stock must be
    // known and the layout the same, that is all.
    if (!haveStock || r == gpuctl::Od8Read::Error ||
        r == gpuctl::Od8Read::Refused || r == gpuctl::Od8Read::Unsupported)
      return Od8Result::Failed;
    if (!gpuctl::od8SameLayout(wOd8First, wOd8Init)) return Od8Result::Failed;
  } else {
    if (!haveStock || stockOdd || r != gpuctl::Od8Read::Ok) {
      *check = gpuctl::Od8Check::NotRead;
      return Od8Result::Refused;
    }
    *check = gpuctl::od8CheckWant(want, wOd8First, wOd8Init, wOd8Cur);
    if (*check != gpuctl::Od8Check::Ok) return Od8Result::Refused;
  }
  // A way back over an odd fresh 0x9f takes the first read's defaults.
  wOd8Fresh = r == gpuctl::Od8Read::Ok ? wOd8Init : wOd8First;
  wOd8Before = wOd8Cur;
  gpuctl::od8Build(want, wOd8First, wOd8Fresh, &wOd8In);
  if (!gpuctl::od8ShapeOk(wOd8In)) return Od8Result::Failed;
  return Od8Result::Confirmed;
}

// Step 2: send wOd8In, read back, compare. *sentPower: the driver sent a
// power limit during the call (its own watcher saw it).
Od8Result od8Commit(bool* sentPower, uint32_t* retOut) {
  *sentPower = false;
  *retOut = 0;
  wOd8Mismatch = 0;
  if (gReadOnlyCard) return Od8Result::NotApplied;  // the only 0xa1: never here
  gpuctl::od8PrepareCurrent(&wOd8Out);
  uint32_t size = sizeof(wOd8Out), ret = 0;
  uint64_t setsBefore = __atomic_load_n(&gSets, __ATOMIC_ACQUIRE);
  bool called = callCwdde(&wOd8In, sizeof(wOd8In), &wOd8Out, &size, &ret);
  *sentPower = __atomic_load_n(&gSets, __ATOMIC_ACQUIRE) != setsBefore;
  *retOut = ret;
  if (!called) return Od8Result::NotApplied;
  uint32_t odd = 0;
  gpuctl::Od8Read a = gpuctl::od8CheckCurrent(ret, size, wOd8Out, &odd);
  if (a == gpuctl::Od8Read::NoData) return Od8Result::NotApplied;
  // The call was made, whatever came of it: a lower limit held with it counts
  // as lost until it is sent again (0.10.1; why: runSetOd8).
  // So does one that the driver asked for below the start-up limit (0.10.2).
  IOLockLock(gStateLock);
  gHeld.lowerLost(bootW());
  if (driverTop() < bootW()) gHeld.limitUnsure(bootW());
  IOLockUnlock(gStateLock);
  if (a != gpuctl::Od8Read::Ok) return Od8Result::Failed;
  gpuctl::Od8Read back = od8ReadNow();
  if (back == gpuctl::Od8Read::NoData || back == gpuctl::Od8Read::NotCalled)
    return Od8Result::NotApplied;
  if (back != gpuctl::Od8Read::Ok) return Od8Result::Failed;
  wOd8Mismatch = gpuctl::od8VerifyAfter(wOd8In, wOd8Before, wOd8Cur);
  if (wOd8Mismatch != 0) return Od8Result::Failed;
  if (!replayEmpty()) {
    wOd8Mismatch = 40;  // the driver kept the call for its replay
    return Od8Result::Failed;
  }
  return Od8Result::Confirmed;
}

// raised: the GFX maximum is above stock (od8RaisesGfxMax, 0.9.0).
uint64_t od8HeldFlags(const gpuctl::Od8Want& w, bool raised) {
  return (w.curve ? gpuctl::kOd8HeldCurve : 0) |
         (w.zeroRpmOff ? gpuctl::kOd8HeldZeroRpmOff : 0) |
         (w.gfxMaxMHz != 0 ? gpuctl::kOd8HeldGfx : 0) |
         (w.gfxMinMHz != 0 ? gpuctl::kOd8HeldGfxMin : 0) |
         (w.voltMV != 0 ? gpuctl::kOd8HeldVolt : 0) |
         (raised ? gpuctl::kOd8HeldGfxUp : 0);
}

// The fixed way back once (design v3.1 B). Confirmed: stock again.
Od8Result od8WayBackOnce() {
  gpuctl::Od8Want stock{};
  gpuctl::Od8Check check;
  Od8Result p = od8Prepare(stock, true, &check);
  if (p != Od8Result::Confirmed) return p;
  bool sentPower = false;
  uint32_t ret = 0;
  Od8Result c = od8Commit(&sentPower, &ret);
  IOLockLock(gStateLock);
  if (sentPower) gOd8SentPower++;
  IOLockUnlock(gStateLock);
  SYSLOG("gpuctl", "OD8 way back: %s (ppCWDDE 0x%x, read-back %u)",
         c == Od8Result::Confirmed    ? "stock again"
         : c == Od8Result::NotApplied ? "not applied"
                                      : "FAILED",
         ret, wOd8Mismatch);
  return c;
}

// Called by workerPass when nothing else is to do, awake and past the wake
// margin. Returns when to look again (0 = only when signalled).
uint64_t od8Pass() {
  if (__atomic_load_n(&gSecondObject, __ATOMIC_ACQUIRE) != 0) return 0;
  uint64_t now = nowMs();
  if (!wOd8BootSeen) {
    // GetPowerLimit signals its first read.
    if (__atomic_load_n(&gReads, __ATOMIC_ACQUIRE) == 0) return 0;
    od8Due(now + gpuctl::kWakeReadyMarginMs);
  }
  if (!wOd8Due) return 0;
  if (now < wOd8At) return wOd8At;
  od8Run();
  return wOd8Due ? wOd8At : 0;
}
uint64_t earliest(uint64_t a, uint64_t b) {
  if (a == 0) return b;
  if (b == 0) return a;
  return a < b ? a : b;
}

// The fan watchdog's readings (worker-only).
uint8_t wDogLog[gpusens::kLogBytes];
uint64_t wDogNextMs{0};
// Whether the watchdog can see now: a fresh PMLog copy with the hotspot (27)
// and the fan (15).
bool od8DogSees() {
  uint64_t ageNs = 0, samples = 0;
  uint32_t hot = 0, fan = 0;
  bool have = PMLogCopy::snapshot(wDogLog, &ageNs, &samples) &&
              gpusens::entry(wDogLog, 27, &hot) &&
              gpusens::entry(wDogLog, 15, &fan);
  return gpuctl::od8DogCanWatch(have, ageNs / 1000000);
}

// Sends the held limit once more: Confirmed, or why it may be lost.
gpuctl::TryResult limitAgain(uint32_t watts) {
  uint32_t boot = bootW();
  gpuctl::TryResult r = limitOnce(watts);
  IOLockLock(gStateLock);
  if (r == gpuctl::TryResult::Confirmed)
    gHeld.unsureW = 0;
  else
    gHeld.limitUnsure(watts > boot ? watts : boot);
  IOLockUnlock(gStateLock);
  return r;
}

// The answer to a higher limit from somebody else: whatever is held, the
// start-up one included, once more. Not if a later one of theirs is not above
// it. That one is on the card, it may be macOS cooling it, and there is nothing
// left to answer.
gpuctl::TryResult heldAgain() {
  IOLockLock(gStateLock);
  uint32_t watts = gHeld.top(bootW());
  uint64_t last = __atomic_load_n(&gOthersLimit, __ATOMIC_SEQ_CST);
  bool lowered =
      last != 0 && last != gOthersSeen && static_cast<uint32_t>(last) <= watts;
  if (lowered) gHeld.unsureW = 0;
  IOLockUnlock(gStateLock);
  return lowered ? gpuctl::TryResult::Confirmed : limitAgain(watts);
}

// Somebody else put a limit above the one held with the OD8 state on the card
// (0.10.2): Outdone says whether the held one goes out now or a moment later.
// workerPass calls this with no way back running; `due`: that moment is over.
void answerDriver(bool due) {
  IOLockLock(gStateLock);
  bool off = gOwner.isOff(), again = due ? !off : gOutdone.again(nowMs());
  bool quiet = due || gOutdone.known();
  gAnswerAt = again || off ? 0 : nowMs() + gpuctl::kOutdonePaceMs;
  uint32_t top = gHeld.top(bootW()), got = gHeld.unsureW;
  if (off && again && !gReadOnlyCard) {
    // OD8 never went back, so there is no hold to let go of: the off-back once
    // more, which sends the limit first.
    gOffBackLeft = gpuctl::kRevertTries;
    gOffBackAt = nowMs();
  }
  IOLockUnlock(gStateLock);
  if (!quiet)
    SYSLOG("gpuctl", "the driver sent %u W, an OD8 state is held at %u W: %s",
           got, top,
           again ? "sending that again"
           : off ? "it keeps doing so, nothing more is sent"
                 : "it keeps doing so, that goes out 4 times a second");
  if (off || !again) return;
  gpuctl::TryResult r = gpuctl::TryResult::Transient;
  for (uint32_t tryNo = 1;; tryNo++) {
    IOLockLock(gStateLock);
    bool still = gHeld.od8 && gPendingRevert == 0 && !gOwner.isOff();
    IOLockUnlock(gStateLock);
    // Its program gave it back, or a sleep began: whoever goes on from here
    // finds in gHeld that the limit is not sure.
    if (!still || sleepStarted()) return;
    r = heldAgain();
    if (r != gpuctl::TryResult::Transient || tryNo == gpuctl::kOutdoneTries)
      break;
    uint64_t until = nowMs() + gpuctl::kOutdoneRetryMs;
    while (nowMs() < until && !sleepStarted()) waitUntil(until);
  }
  if (r == gpuctl::TryResult::Confirmed) return;
  IOLockLock(gStateLock);
  uint64_t client = gOwner.owner();
  // The way back sends the held limit first, then OD8. Nobody to take it from:
  // off, and the off-back does the same.
  if (r != gpuctl::TryResult::Failed && !dropLocked(client) &&
      gPendingRevert == 0)
    turnOffLocked(gpuctl::WriteOff::RevertFailed);
  IOLockUnlock(gStateLock);
  if (r == gpuctl::TryResult::Failed)
    undoAndTurnOff(client, gpuctl::WriteOff::SendFailed);
}

// A program's OD8 state, taken from the slot. Mirrors runSet: nothing is
// counted as changed before the checks passed; Owner counts the change before
// the send (a failed send is undone by going back, which is always safe).
void runSetOd8(uint64_t t, uint64_t client, const gpuctl::Od8Want& want) {
  IOLockLock(gStateLock);
  gpuctl::Reply reply = gpuctl::Reply::Ok;
  if (!gSlot.wanted(t))
    reply = gpuctl::Reply::Cancelled;
  else if (sleepingLocked())
    reply = gpuctl::Reply::Sleeping;
  IOLockUnlock(gStateLock);
  // 0.10.0: the stock state, asked for while a limit is held too: only OD8
  // goes back. Like any way back it is not refused by the request checks.
  bool toStock = gpuctl::od8IsStock(want);
  gpuctl::Od8Check check = gpuctl::Od8Check::Ok;
  Od8Result p = Od8Result::Confirmed;
  if (reply == gpuctl::Reply::Ok &&
      (want.curve || want.gfxMinMHz != 0 || want.overclock) && !od8DogSees()) {
    // never a curve, a raised GFX minimum or (0.9.0) an overclock it cannot
    // watch
    check = gpuctl::Od8Check::NoReadings;
    p = Od8Result::Refused;
    reply = gpuctl::Reply::Od8Refused;
  }
  if (reply == gpuctl::Reply::Ok) {
    p = od8Prepare(want, toStock, &check);
    if (p == Od8Result::Refused) reply = gpuctl::Reply::Od8Refused;
    if (p == Od8Result::NotApplied) reply = gpuctl::Reply::NotReady;
    if (p == Od8Result::Failed) reply = gpuctl::Reply::Od8Refused;
  }
  IOLockLock(gStateLock);
  bool go = false, over = false;
  if (reply == gpuctl::Reply::Ok) {
    if (!gSlot.wanted(t))
      reply = gpuctl::Reply::Cancelled;
    else if (sleepingLocked())
      reply = gpuctl::Reply::Sleeping;
    else {
      reply = gpuctl::replyFor(gOwner.change(client, nowMs()));
      go = reply == gpuctl::Reply::Ok;
      if (go) {
        gHeld.od8 = true;  // before the send, like Owner's mark
        publishTopLocked();
        // 0.10.2: with no OD8 state nobody minded a higher limit, but this one
        // must not start under it.
        over = noteOthersLocked();
      }
    }
  }
  if (p == Od8Result::Refused || p == Od8Result::Failed) gOd8LastCheck = check;
  if (toStock && p == Od8Result::Failed) {
    // The stock call could not even be built: the full way back tries again,
    // and says so if it cannot either.
    dropLocked(client);
    reply = gpuctl::Reply::Busy;
  }
  if (!go) {
    gSlot.finish(t, reply);
    gLastReply = reply;
    gSlotCheck = static_cast<uint32_t>(check);
    IOLockWakeup(gStateLock, &gSlot, false);
    IOLockUnlock(gStateLock);
    return;
  }
  IOLockUnlock(gStateLock);

  gpuctl::TryResult limit = gpuctl::TryResult::Confirmed;
  if (over) limit = heldAgain();
  bool sentPower = false;
  uint32_t ret = 0, mismatch = 0;
  Od8Result c = Od8Result::NotApplied;
  if (limit == gpuctl::TryResult::Confirmed) {
    c = od8Commit(&sentPower, &ret);
    mismatch = wOd8Mismatch;
  }
  // wOd8First / wOd8Fresh are the reads od8Prepare checked the state against.
  bool raised = gpuctl::od8RaisesGfxMax(want, wOd8First, wOd8Fresh);
  IOLockLock(gStateLock);
  if (sentPower) gOd8SentPower++;
  if (c == Od8Result::Confirmed && toStock) {
    gHeld.od8Back();
    gOd8Reverts++;
  } else if (c == Od8Result::Confirmed) {
    gHeld.od8Bits = od8HeldFlags(want, raised);
    gHeld.want = want;
    gOd8Changes++;
    gOd8LastCheck = gpuctl::Od8Check::Ok;
    wDog = gpuctl::Od8Watch{};
  } else {
    // Not taken, or not read back: the staged state is unknown.
    gHeld.od8Bits = gpuctl::kOd8HeldUnknown;
  }
  publishTopLocked();
  bool sendIt = gHeld.power();
  uint32_t heldW = gHeld.top(bootW());
  IOLockUnlock(gStateLock);

  // 0.10.0: the call writes the whole OD8 table, the power percent included.
  // Whether the firmware then forgets a limit it got before is not known, so a
  // held limit is sent again, and confirmed, after every one. 0.10.2: so is a
  // lower one of the driver's (od8Commit marks it), with or without a held one.
  if (c == Od8Result::Confirmed && sendIt) limit = limitAgain(heldW);

  if (c == Od8Result::Failed)
    undoAndTurnOff(client, gpuctl::WriteOff::Od8Failed);
  else if (limit == gpuctl::TryResult::Failed)
    undoAndTurnOff(client, gpuctl::WriteOff::SendFailed);

  IOLockLock(gStateLock);
  if (c == Od8Result::Failed || limit == gpuctl::TryResult::Failed) {
    reply = gpuctl::Reply::Failed;
  } else if (c == Od8Result::NotApplied) {
    // The fixed way back goes out once the GPU answers.
    dropLocked(client);
    reply = gpuctl::Reply::NotReady;
  } else if (limit == gpuctl::TryResult::Transient) {
    // The limit may be the start-up one again: everything goes back.
    dropLocked(client);
    reply = gpuctl::Reply::Busy;
  } else {
    if (!gHeld.any()) dropLocked(client);
    reply = gpuctl::Reply::Ok;
  }
  reply = afterSleepTookLocked(reply);
  const char* left = leftTextLocked();
  gSlot.finish(t, reply);
  gLastReply = reply;
  gSlotCheck = 0;
  IOLockWakeup(gStateLock, &gSlot, false);
  IOLockUnlock(gStateLock);
  if (c == Od8Result::Confirmed)
    SYSLOG("gpuctl",
           "OD8 change held: curve %d, zero RPM off %d, GFX max %d%s, GFX "
           "min %d, GFX voltage %d mV",
           want.curve, want.zeroRpmOff, want.gfxMaxMHz,
           raised ? " (above stock)" : "", want.gfxMinMHz, want.voltMV);
  if (reply == gpuctl::Reply::Failed)
    SYSLOG("gpuctl",
           "OD8 change FAILED (ppCWDDE 0x%x, read-back %u, limit %s), way "
           "back: %s: writing off",
           ret, mismatch,
           limit == gpuctl::TryResult::Failed ? "NOT kept" : "ok", left);
}

// The fan watchdog (design v3.1 F), once a second while a curve or (0.9.0)
// a raised GFX minimum is held. Without a curve the stock fan runs, which
// climbs slowly by design (75 % at 76 C, 2026-11-19), so only the 95 C limit
// and the missing readings count then: the target temperature goes in as 0.
uint64_t od8DogPass() {
  uint32_t boot = bootW();
  IOLockLock(gStateLock);
  bool on = !gTornDown && !gOwner.isOff() && !gReadOnlyCard &&
            gOffAfterWayBack == gpuctl::WriteOff::None;
  bool live = gHeld.od8 && on;
  bool curve = live && (gHeld.od8Bits &
                        (gpuctl::kOd8HeldCurve | gpuctl::kOd8HeldUnknown)) != 0;
  // A raised GFX minimum, or (0.9.0) a GFX maximum above stock.
  bool low = live && (gHeld.od8Bits &
                      (gpuctl::kOd8HeldGfxMin | gpuctl::kOd8HeldGfxUp)) != 0;
  // 0.9.0: a power limit above the start-up one, with or without OD8.
  bool power = on && gHeld.watts > boot;
  IOLockUnlock(gStateLock);
  if (!curve && !low && !power) return 0;
  uint64_t now = nowMs();
  if (now < wDogNextMs) return wDogNextMs;
  wDogNextMs = now + 1000;
  uint64_t ageNs = 0, samples = 0;
  bool have = PMLogCopy::snapshot(wDogLog, &ageNs, &samples);
  uint32_t hot = 0, fan = 0;
  have = have && gpusens::entry(wDogLog, 27, &hot) &&
         gpusens::entry(wDogLog, 15, &fan);
  int32_t target = curve ? wOd8First.e[gpuctl::kOd8TargetTemp].def : 0;
  gpuctl::Od8Dog d =
      gpuctl::od8Watchdog(&wDog, have, ageNs / 1000000, hot, fan, target, now);
  if (d == gpuctl::Od8Dog::Fine) return wDogNextMs;
  // Everything held goes back through runRevert (its 3 tries, and after a wake
  // if a sleep comes first); writing goes off once that is over.
  SYSLOG("gpuctl", "watchdog: %s (hotspot %u C, fan %u %%): all goes back",
         d == gpuctl::Od8Dog::Trip ? "too hot" : "no readings", hot, fan);
  IOLockLock(gStateLock);
  gOffAfterWayBack = curve || low ? gpuctl::WriteOff::Od8Watchdog
                                  : gpuctl::WriteOff::PowerWatchdog;
  // Nobody to take it from and no way back running: off now, and the off-back
  // sends the start-up state.
  if (!dropLocked(gOwner.owner()) && gPendingRevert == 0)
    turnOffLocked(gOffAfterWayBack);
  IOLockUnlock(gStateLock);
  signalWorker();
  return 0;
}

// The way back after writing went off (gOffBack*). Returns when to look again
// (0 = only when signalled).
uint64_t offBackPass() {
  IOLockLock(gStateLock);
  bool due = gOffBackLeft != 0 && gHeld.any() && !gTornDown && !gReadOnlyCard;
  uint64_t at = gOffBackAt;
  IOLockUnlock(gStateLock);
  if (!due) return 0;
  uint64_t now = nowMs();
  if (now < at) return at;
  gpuctl::TryResult r = backRound(true);
  bool done = r == gpuctl::TryResult::Confirmed;
  bool slept = r == gpuctl::TryResult::Transient && sleepStarted();
  IOLockLock(gStateLock);
  if (done) {
    gOffBackLeft = 0;
  } else if (!slept) {
    gOffBackLeft--;  // a sleep does not count: tried again after the wake
    gOffBackAt = now + gpuctl::kRevertRetryMs;
    if (gHeld.od8) gHeld.od8Bits |= gpuctl::kOd8HeldUnknown;
  }
  uint32_t left = gOffBackLeft;
  const char* text = leftTextLocked();
  IOLockUnlock(gStateLock);
  if (done)
    SYSLOG("gpuctl", "writing off: all back at start-up values");
  else if (!slept && left == 0)
    SYSLOG("gpuctl", "writing off: %s after %u more tries", text,
           static_cast<unsigned>(gpuctl::kRevertTries));
  return left != 0 && !slept ? now + gpuctl::kRevertRetryMs : 0;
}

// Checks that only become known after start: a second object, the boot value.
void checkRuntime() {
  bool second = __atomic_load_n(&gSecondObject, __ATOMIC_ACQUIRE) != 0;
  uint64_t boot = __atomic_load_n(&gBoot, __ATOMIC_ACQUIRE);
  bool implausible =
      (boot >> 32) != 0 &&
      !gpuctl::bootValuePlausible(static_cast<uint32_t>(boot), gCardKind,
                                  gAllowMpt);
  if (!second && !implausible) return;
  gpuctl::WriteOff why = second ? gpuctl::WriteOff::SecondObject
                                : gpuctl::WriteOff::BootImplausible;
  IOLockLock(gStateLock);
  bool was = gOwner.isOff();
  turnOffLocked(why);
  IOLockUnlock(gStateLock);
  if (!was)
    SYSLOG("gpuctl", "writing off: %s", gpuctl::writeOffText(why, gCardKind));
}

// One pass: everything there is to do now. Returns when to look again (ms,
// 0 = only when signalled).
uint64_t workerPass() {
  for (;;) {
    checkRuntime();
    uint64_t gen = __atomic_load_n(&gSleepGen, __ATOMIC_SEQ_CST);
    bool inSleep = __atomic_load_n(&gInSleep, __ATOMIC_SEQ_CST) != 0;
    if (gen != wSeenGen) {
      // A sleep started (it may be over already): forget the owner and any
      // way back, send nothing; after wake Owner decides.
      wSeenGen = gen;
      wAsleep = true;
      wWakeWaiting = false;
      IOLockLock(gStateLock);
      gOwner.willSleep();
      gPendingRevert = 0;
      gHeld.lowerLost(bootW());  // the driver sends its own limit at the wake
      IOLockUnlock(gStateLock);
      continue;
    }
    if (wAsleep) {
      if (inSleep) {
        refuseWaiting(gpuctl::Reply::Sleeping);
        return 0;  // ppWake signals
      }
      uint64_t now = nowMs();
      if (!wWakeWaiting) {
        wWakeWaiting = true;
        wWakeRead = false;
        wWakeGen = gen;
        wWakeReads = __atomic_load_n(&gReadsAtWake, __ATOMIC_RELAXED);
        wWakeStart = now;
      }
      // First the framebuffer's read (or 10 s), then the 2 s margin.
      gpuctl::WakeWait w =
          wWakeRead
              ? gpuctl::wakeMargin(wWakeGen, gen, inSleep, wWakeReadMs, now)
              : gpuctl::wakeWait(wWakeGen, gen, inSleep, wWakeReads,
                                 __atomic_load_n(&gReads, __ATOMIC_ACQUIRE),
                                 wWakeStart, now);
      if (w == gpuctl::WakeWait::Abort) {
        wWakeWaiting = false;
        continue;
      }
      if (w == gpuctl::WakeWait::Done && !wWakeRead) {
        wWakeRead = true;
        wWakeReadMs = now;
        continue;
      }
      if (w == gpuctl::WakeWait::Keep) {
        refuseWaiting(gpuctl::Reply::Sleeping);
        return now + 100;  // neither is signalled: look every 100 ms
      }
      wAsleep = false;
      wWakeWaiting = false;
      od8Due(now);  // OD8 is read again once the way back, if any, is done
      IOLockLock(gStateLock);
      uint64_t id = gOwner.didWake();
      if (id != 0) gPendingRevert = id;
      // Writing is off with an OD8 state that never went back, and the wake
      // took the lower limit it had: the off-back again, which sends that limit
      // first (0.10.1).
      bool again = gOwner.isOff() && gHeld.od8 && gHeld.lower(bootW());
      if (again) {
        gOffBackLeft = gpuctl::kRevertTries;
        gOffBackAt = now;
      }
      IOLockUnlock(gStateLock);
      if (id != 0 || again) SYSLOG("gpuctl", "after wake: going back");
      continue;
    }
    IOLockLock(gStateLock);
    uint64_t id = gOwner.expired(nowMs());
    if (id != 0) gPendingRevert = id;
    bool over = noteOthersLocked();  // a way back sees it in gHeld
    bool revert = gPendingRevert != 0;
    bool set = gSlot.waiting();
    // A change that waits goes out under the held limit, so that one is first.
    bool due = gAnswerAt != 0 && (set || gAnswerAt <= nowMs());
    uint64_t deadline = earliest(gOwner.deadline(), gAnswerAt);
    IOLockUnlock(gStateLock);
    if (id != 0) SYSLOG("gpuctl", "30 s without word: going back");
    if (revert) {
      runRevert();
      continue;
    }
    if (over || due) {
      answerDriver(due);
      continue;
    }
    if (set) {
      runSet();
      continue;
    }
    uint64_t offBack = offBackPass();
    if (offBack != 0 && offBack <= nowMs()) continue;
    uint64_t dog = od8DogPass();
    uint64_t od8 = od8Pass();
    if (od8 != 0 && od8 <= nowMs()) continue;  // a retry is due already
    return earliest(earliest(deadline, offBack), earliest(od8, dog));
  }
}

// Power off and restart (0.10.0), under gStateLock, before the teardown. By
// then every program is gone and what it held is going back since its
// connection closed; if that is not over, or a change was still being sent, it
// gets kPowerOffWaitMs at most, looked at every 10 ms. The drivers hear of the
// power off after the priority clients (this one), so the GPU is still up. With
// nothing held it does not wait. Before a sleep (0.10.1) it is over as soon as
// no OD8 state is left under a lower limit.
void finishWayBackLocked(bool sleep) {
  uint64_t until = nowMs() + gpuctl::kPowerOffWaitMs;
  while ((sleep ? gHeld.od8UnderLower(bootW()) : gHeld.any()) && gWorkerUp &&
         !gTornDown && !sleepingLocked() && nowMs() < until) {
    dropLocked(gOwner.owner());
    // Nobody left to send it: every try was used.
    if (gPendingRevert == 0 && gOffBackLeft == 0 && !gSlot.busy()) return;
    signalWorker();
    uint64_t soon = 0;
    clock_interval_to_deadline(10, kMillisecondScale, &soon);
    IOLockSleepDeadline(gStateLock, &gHeld, soon, THREAD_UNINT);
  }
}

// Before a sleep (0.10.1), under gStateLock. The driver comes back with its own
// limit and the OD8 state still there, and nothing may be sent until some
// seconds after the wake, so an OD8 state held under a lower limit goes back
// now: OD8, then the limit. Asked twice. First when the system announces the
// sleep: like the power off, this priority client hears of it before any driver
// is told to sleep. Then at the start of the driver's own sleep, for one that
// came unannounced or a hold taken since; ppSleep is entered with the GPU up
// and no AMD lock held, so this wait blocks nobody (phase 0d, sleep-race). With
// any other hold it does nothing. What is not back in time goes back after the
// wake, the lower limit first.
SleepBack beforeSleepLocked() {
  if (!gHeld.od8UnderLower(bootW()) || !gWorkerUp || gTornDown ||
      sleepingLocked())
    return SleepBack::Nothing;
  if (!gOwner.isOff()) gOwner.sleepNears(nowMs());
  finishWayBackLocked(true);
  return gHeld.od8UnderLower(bootW()) ? SleepBack::NotDone : SleepBack::Done;
}
void logSleepBack(SleepBack b, const char* when) {
  if (b == SleepBack::Nothing) return;
  SYSLOG("gpuctl", "%s: a change under a lower limit %s", when,
         b == SleepBack::Done
             ? "went back first"
             : "is NOT back; after the wake, the lower limit goes first");
}

// Teardown: the GPU went away, or the Mac is powering off or restarting.
// Nothing is sent from now on. Power off and restart only wait while something
// is held (finishWayBackLocked); GPU termination waits at most kTeardownWaitMs
// for one call already running.
void teardown(bool gpuGone) {
  bool late = false;
  IOLockLock(gStateLock);
  if (!gpuGone) finishWayBackLocked(false);
  gTornDown = true;
  // The object dies with the GPU: drop it here too, so the pointer itself
  // never names a dead object (review F3; gTornDown already stops every call).
  __atomic_store_n(&gPP, static_cast<void*>(nullptr), __ATOMIC_RELEASE);
  turnOffLocked(gpuctl::WriteOff::Teardown);
  if (gpuGone && gInFlight) {
    uint64_t deadline = 0;
    clock_interval_to_deadline(static_cast<uint32_t>(gpuctl::kTeardownWaitMs),
                               kMillisecondScale, &deadline);
    while (gInFlight)
      if (IOLockSleepDeadline(gStateLock, &gInFlight, deadline, THREAD_UNINT) ==
          THREAD_TIMED_OUT) {
        late = gInFlight;
        break;
      }
  }
  IOLockUnlock(gStateLock);
  if (late)
    SYSLOG("gpuctl",
           "teardown: a ppCWDDE call still runs after %u ms; going on",
           static_cast<unsigned>(gpuctl::kTeardownWaitMs));
}
IOReturn onSystemPower(void*, void*, UInt32 message, IOService*, void*,
                       vm_size_t) {
  if (message == kIOMessageSystemWillPowerOff ||
      message == kIOMessageSystemWillRestart)
    teardown(false);
  if (message == kIOMessageSystemWillSleep) {
    IOLockLock(gStateLock);
    SleepBack back = beforeSleepLocked();
    IOLockUnlock(gStateLock);
    logSleepBack(back, "a sleep is coming");
  }
  return kIOReturnSuccess;
}
IOReturn onGpuMessage(void*, void*, UInt32 message, IOService*, void*,
                      vm_size_t) {
  if (message == kIOMessageServiceIsTerminated) teardown(true);
  return kIOReturnSuccess;
}

// The worker publishes its own thread and semaphore before anything else,
// so set_power_limit's thread check and the wrappers' signals see them from
// the start. If a notification cannot be registered, writing is off, the
// other notification is removed and the thread ends. The semaphore stays
// (a wrapper may hold it); with the coalescing it keeps one token at most.
void workerMain(void* param, wait_result_t) {
  __atomic_store_n(&gWorkerThread, current_thread(), __ATOMIC_RELEASE);
  __atomic_store_n(&gSem, static_cast<semaphore_t>(param), __ATOMIC_RELEASE);
  IONotifier* power =
      registerPrioritySleepWakeInterest(onSystemPower, nullptr, nullptr);
  auto gpu = OSDynamicCast(IOService, gGpus[0]);
  IONotifier* gone = power != nullptr && gpu != nullptr
                         ? gpu->registerInterest(gIOGeneralInterest,
                                                 onGpuMessage, nullptr, nullptr)
                         : nullptr;
  bool ok = power != nullptr && gone != nullptr;
  IOLockLock(gStateLock);
  if (ok)
    gWorkerUp = true;
  else
    turnOffLocked(gpuctl::WriteOff::Start);
  IOLockUnlock(gStateLock);
  SYSLOG("gpuctl", "worker %s",
         ok ? "running" : "could not register its notifications: off");
  if (!ok) {
    if (power != nullptr) power->remove();
    __atomic_store_n(&gWorkerThread, nullptr, __ATOMIC_RELEASE);
    thread_terminate(current_thread());
    return;
  }
  for (;;) waitUntil(workerPass());
}

void startWriting(const char* library) {
  gpuctl::WritePrereqs p{
      false,
      static_cast<uint32_t>(gGpuCount),
      gAmdGpus,
      gX6000,
      gPPInitRouted && gWatchGet && gWatchSet && gWatchSleep && gWatchWake,
      gCwdde != 0,
      gReadOnlyCard};
  gpuctl::WriteOff refusal = gpuctl::staticRefusal(p);
  if (refusal == gpuctl::WriteOff::ReadOnlyCard) {
    // Off before the worker exists: nothing can arm, set or send from here
    // on, and the worker only reads.
    IOLockLock(gStateLock);
    gOwner.markReadOnly();
    turnOffLocked(refusal);
    IOLockUnlock(gStateLock);
  }
  if (gpuctl::workerStarts(refusal)) {
    semaphore_t sem = nullptr;
    thread_t thread = nullptr;
    if (semaphore_create(kernel_task, &sem, SYNC_POLICY_FIFO, 0) !=
        KERN_SUCCESS) {
      refusal = gpuctl::WriteOff::Start;
    } else if (kernel_thread_start(workerMain, sem, &thread) != KERN_SUCCESS) {
      // Nobody has seen the semaphore yet: it can go.
      semaphore_destroy(kernel_task, sem);
      refusal = gpuctl::WriteOff::Start;
    } else {
      thread_deallocate(thread);  // the thread keeps running
    }
  }
  if (refusal != gpuctl::WriteOff::None &&
      refusal != gpuctl::WriteOff::ReadOnlyCard) {
    IOLockLock(gStateLock);
    turnOffLocked(refusal);
    IOLockUnlock(gStateLock);
  }
  SYSLOG("gpuctl", "%s: writing %s%s", library,
         refusal == gpuctl::WriteOff::None           ? "closed until armed"
         :          refusal == gpuctl::WriteOff::ReadOnlyCard ? "never (reads only): "
                                                     : "off: ",
         gpuctl::writeOffText(refusal, gCardKind));
}

}  // namespace

uint64_t GPUControl::sleepCount() {
  return __atomic_load_n(&gSleepGen, __ATOMIC_RELAXED);
}
bool GPUControl::inSleep() {
  return __atomic_load_n(&gInSleep, __ATOMIC_SEQ_CST) != 0;
}

// Wider than what the fan watchdog runs on (od8DogPass, which watches a curve,
// an unknown state, raised GFX clocks and a raised power limit only): an OD8
// state not confirmed stock, or a power limit above the start-up one. Nothing
// is kept fresh while writing is off, the card is only read, or the GPU went
// away.
bool GPUControl::holdsAny() {
  if (gStateLock == nullptr) return false;
  uint32_t boot = bootW();
  IOLockLock(gStateLock);
  bool on = !gTornDown && !gOwner.isOff() && !gReadOnlyCard;
  bool od8 = gHeld.od8;
  bool power = gHeld.watts > boot && gOffAfterWayBack == gpuctl::WriteOff::None;
  IOLockUnlock(gStateLock);
  return on && (od8 || power);
}

void GPUControl::init() {
  gStateLock = IOLockAlloc();
  gOd8Lock = IOLockAlloc();
  gAllowMpt = checkKernelArgument("-gpumpt");
  if (checkKernelArgument("-gpuctloff")) {
    gOff = true;
    gStatus = "off: -gpuctloff";
    if (gStateLock) {
      IOLockLock(gStateLock);
      turnOffLocked(gpuctl::WriteOff::CtlOff);
      IOLockUnlock(gStateLock);
    }
    SYSLOG("gpuctl", "%s", gStatus);
    return;
  }
  if (gStateLock == nullptr || gOd8Lock == nullptr) {
    gOff = true;
    gStatus = "off: the control could not start";
    if (gStateLock) {
      IOLockLock(gStateLock);
      turnOffLocked(gpuctl::WriteOff::Start);
      IOLockUnlock(gStateLock);
    }
    SYSLOG("gpuctl", "%s", gStatus);
    return;
  }
  // The kernel's number parser: decimal, 0x hex, a leading 0 for octal (020
  // is 16, 016 is 14 and refused), k/m/g suffixes. Whatever it reads, only 0,
  // 1, 2, 4 and 16 are taken; a text value lands as bytes and is refused. A
  // bare "gpuprofile" with no value reads as 1, as the kernel does for any
  // argument, so it asks for 3D full screen.
  uint64_t value = ~0ULL;
  if (PE_parse_boot_argn("gpuprofile", &value, sizeof(value))) {
    if (value <= 0xff && gpuctl::profileAllowed(static_cast<uint32_t>(value))) {
      gAsked = true;
      gAskedValue = static_cast<uint32_t>(value);
    } else {
      gRefused = true;
    }
  }
  if (lilu.onPatcherLoad(findGpus, nullptr) != LiluAPI::Error::NoError) {
    gOff = true;
    gStatus = "off: could not register with Lilu";
    IOLockLock(gStateLock);
    turnOffLocked(gpuctl::WriteOff::Start);
    IOLockUnlock(gStateLock);
  }
}

void GPUControl::onLibrary(KernelPatcher& patcher, size_t index,
                           mach_vm_address_t address, size_t size,
                           const char* name) {
  if (gOff || gTried) return;
  gTried = true;
  // Writing stays off unless startWriting below finds everything in place;
  // each early return keeps it off with its reason.
  auto offFor = [](gpuctl::WriteOff why) {
    IOLockLock(gStateLock);
    turnOffLocked(why);
    IOLockUnlock(gStateLock);
  };
  // Lilu runs the patcher callbacks (findGpus) before any kext callback; if
  // that ever changes, nothing is routed and ioreg says why.
  if (!gScanned) {
    gMissedScan = true;
    gStatus = "off: the library loaded before the card scan";
    SYSLOG("gpuctl", "%s", gStatus);
    offFor(gpuctl::WriteOff::NotOneCard);
    return;
  }
  if (gScanFailed) {
    gStatus = "off: no list of devices";
    SYSLOG("gpuctl", "%s", gStatus);
    offFor(gpuctl::WriteOff::NotOneCard);
    return;
  }
  if (gGpuCount == 0) {
    // None of the cards in deviceReadable. The app knows this case only by how
    // this text starts (GPUControlStatus.noSupportedCardPrefix), so it keeps
    // naming the two cards the control can write on.
    gStatus = "off: no RX 6800 XT or RX 6900 XT (73BF rev C1 or C0) found";
    SYSLOG("gpuctl", "%s", gStatus);
    offFor(gpuctl::WriteOff::NotOneCard);
    return;
  }
  gX6000 = strcmp(name, "AMDRadeonX6000HWLibs") == 0;
  gWatching = routeOne(patcher, index, address, size, gpuctl::kPolicySymbol,
                       gpuctl::kPolicyEntry, gpuctl::kPolicyBytes,
                       reinterpret_cast<void*>(wrapPolicy), orgPolicy, name);
  // ppInitialize always (0.5.0): it keeps the PowerPlay object for writing.
  // The boot profile is only set when the profile watcher is routed too.
  gPPInitRouted =
      routeOne(patcher, index, address, size, gpuctl::kPPInitSymbol,
               gpuctl::kPPInitEntry, gpuctl::kPPInitBytes,
               reinterpret_cast<void*>(wrapPPInit), orgPPInit, name);
  // The power watch: each function on its own; one that fails is left out.
  gWatchGet =
      routeOne(patcher, index, address, size, gpuctl::kGetLimitSymbol,
               gpuctl::kGetLimitEntry, gpuctl::kGetLimitBytes,
               reinterpret_cast<void*>(wrapGetLimit), orgGetLimit, name);
  gWatchSet =
      routeOne(patcher, index, address, size, gpuctl::kSetLimitSymbol,
               gpuctl::kSetLimitEntry, gpuctl::kSetLimitBytes,
               reinterpret_cast<void*>(wrapSetLimit), orgSetLimit, name);
  gWatchSleep = routeOne(patcher, index, address, size, gpuctl::kSleepSymbol,
                         gpuctl::kSleepWakeEntry, gpuctl::kSleepWakeBytes,
                         reinterpret_cast<void*>(wrapSleep), orgSleep, name);
  gWatchWake = routeOne(patcher, index, address, size, gpuctl::kWakeSymbol,
                        gpuctl::kSleepWakeEntry, gpuctl::kSleepWakeBytes,
                        reinterpret_cast<void*>(wrapWake), orgWake, name);
  findCwdde(patcher, index, address, size, name);
  SYSLOG("gpuctl",
         "%s: power watch: limit read %d, limit sent %d, sleep %d, "
         "wake %d",
         name, gWatchGet, gWatchSet, gWatchSleep, gWatchWake);
  gStatus = gWatching ? "watching the profile requests"
                      : "off: the profile function could not be routed";
  SYSLOG("gpuctl", "%s: %s; boot profile %s", name, gStatus,
         !gAsked                      ? "not asked"
         : gPPInitRouted && gWatching ? "armed"
                                      : "not routed");
  startWriting(name);
}

const char* GPUControl::statusText() { return gStatus; }
const char* GPUControl::powerText() {
  if (gOff) return "off";
  if (!gTried) return "waiting for the driver's library";
  if (gMissedScan) return "off: the library loaded before the card scan";
  if (gScanFailed) return "off: no list of devices";
  if (gGpuCount == 0) return "off: no RX 6800 XT or RX 6900 XT";
  int n = gWatchGet + gWatchSet + gWatchSleep + gWatchWake;
  if (n == 4) return "watching the power limit, sleep and wake";
  if (n == 0) return "off: none of its functions could be routed";
  return "watching in part: see PowerWatch";
}
bool GPUControl::power(PowerWatch* out) {
  if (out == nullptr || gOff || !gTried || gGpuCount == 0) return false;
  int n = gWatchGet + gWatchSet + gWatchSleep + gWatchWake;
  if (n == 0) return false;
  *out = PowerWatch{};
  out->watchRead = gWatchGet;
  out->watchSent = gWatchSet;
  out->watchSleep = gWatchSleep;
  out->watchWake = gWatchWake;
  out->reads = __atomic_load_n(&gReads, __ATOMIC_ACQUIRE);
  out->lastReadW = __atomic_load_n(&gLastReadW, __ATOMIC_RELAXED);
  uint64_t boot = __atomic_load_n(&gBoot, __ATOMIC_ACQUIRE);
  out->haveBoot = (boot >> 32) != 0;
  out->bootW = static_cast<uint32_t>(boot);
  out->sends = __atomic_load_n(&gSets, __ATOMIC_ACQUIRE);
  out->lastSentW = __atomic_load_n(&gLastSetW, __ATOMIC_RELAXED);
  out->lastSentSource = __atomic_load_n(&gLastSetSource, __ATOMIC_RELAXED);
  out->lastSentResult = __atomic_load_n(&gLastSetResult, __ATOMIC_RELAXED);
  out->sleeps = __atomic_load_n(&gSleeps, __ATOMIC_RELAXED);
  out->wakes = __atomic_load_n(&gWakes, __ATOMIC_RELAXED);
  return true;
}

const char* GPUControl::profileText() {
  if (gOff) return "off";
  if (gRefused) return "refused: gpuprofile must be 0, 1, 2, 4 or 16";
  if (!gAsked) return "not asked: macOS keeps its 16 (compute)";
  if (!gTried) return "asked: waiting for the driver's library";
  if (gMissedScan) return "not set: the library loaded before the card scan";
  if (gScanFailed) return "not set: no list of devices";
  if (gGpuCount == 0) return "not set: no RX 6800 XT or RX 6900 XT found";
  if (gReadOnlyCard) return "not set: a card here can only be read";
  if (!gWatching) return "not set: the profile function could not be routed";
  if (!gPPInitRouted)
    return "not set: the start of the power management could not be routed";
  if (gSetDone == 0) return "asked: waiting for the power management to start";
  return gSetCards == gGpuCount ? "set before the power management started"
                                : "not set: the GPU did not take the property";
}

bool GPUControl::profileSetValue(uint32_t* value) {
  if (gSetDone == 0 || gSetCards == 0 || gSetCards != gGpuCount) return false;
  if (value) *value = gAskedValue;
  return true;
}

bool GPUControl::requests(uint32_t* last, uint32_t* seen, uint64_t* calls) {
  if (!gWatching) return false;
  if (last) *last = gLastRequest;
  if (seen) *seen = gSeenRequests;
  if (calls) *calls = static_cast<uint64_t>(gRequestCalls);
  return true;
}

// ------------------------------------------------------ the channel's side --
//
// Called on the program's own thread (the user client's externalMethod, no
// command gate). Only set waits, on gStateLock, for the worker's answer.

uint64_t GPUControl::openClient() {
  if (gStateLock == nullptr) return 0;
  IOLockLock(gStateLock);
  uint64_t id = ++gNextClient;
  IOLockUnlock(gStateLock);
  return id;
}

void GPUControl::status(uint64_t client, uint64_t out[gpuctl::kStatusCount]) {
  for (uint32_t i = 0; i < gpuctl::kStatusCount; i++) out[i] = 0;
  out[gpuctl::kStReply] = static_cast<uint64_t>(gpuctl::Reply::Ok);
  out[gpuctl::kStVersion] = gpuctl::kChannelVersion;
  out[gpuctl::kStBootW] = bootW();
  if (gStateLock == nullptr) {
    out[gpuctl::kStFlags] = gpuctl::kFlagOff;
    out[gpuctl::kStWriteOff] = static_cast<uint64_t>(gpuctl::WriteOff::Start);
    return;
  }
  checkRuntime();
  bool od8ok = od8Ready();
  IOLockLock(gStateLock);
  uint64_t f = 0;
  if (od8ok) f |= gpuctl::kFlagOd8Ready;
  f |= gpuctl::kFlagGfxMin;  // 0.9.0: setOd8 takes a GFX minimum
  f |= gpuctl::kFlagVolt;    // 0.9.0: setOd8 takes a GFX voltage
  f |= gpuctl::kFlagRaise;   // 0.9.0: the overclock flag and set's raise form
  f |= gpuctl::kFlagBoth;    // 0.10.0: a limit and an OD8 state together
  if (gOwner.isArmed()) f |= gpuctl::kFlagArmed;
  if (gOwner.isOff()) f |= gpuctl::kFlagOff;
  if (saysSleepingLocked()) f |= gpuctl::kFlagSleeping;
  if (gOwner.isReverting() || gPendingRevert != 0) f |= gpuctl::kFlagReverting;
  if (changedLocked()) f |= gpuctl::kFlagChanged;
  if (gOwner.owner() != 0) f |= gpuctl::kFlagOwned;
  if (client != 0 && gOwner.owner() == client) f |= gpuctl::kFlagMine;
  if (readyLocked()) f |= gpuctl::kFlagReady;
  out[gpuctl::kStFlags] = f;
  out[gpuctl::kStHeldW] = gHeld.watts != 0 ? gHeld.watts : bootW();
  out[gpuctl::kStWriteOff] = static_cast<uint64_t>(gWriteOff);
  out[gpuctl::kStChanges] = gChanges;
  out[gpuctl::kStReverts] = gReverts;
  out[gpuctl::kStLastReply] = static_cast<uint64_t>(gLastReply);
  out[gpuctl::kStOd8Held] = od8HeldLocked();
  out[gpuctl::kStOd8Changes] = gOd8Changes;
  out[gpuctl::kStOd8Reverts] = gOd8Reverts;
  out[gpuctl::kStOd8Check] = static_cast<uint64_t>(gOd8LastCheck);
  IOLockUnlock(gStateLock);
}

gpuctl::Reply GPUControl::arm(bool administrator) {
  if (!administrator) return gpuctl::Reply::NotPrivileged;
  if (gStateLock == nullptr) return gpuctl::Reply::Off;
  // The one way writing opens: never on a read-only card, whoever asks.
  if (gReadOnlyCard) return gpuctl::Reply::Off;
  checkRuntime();
  IOLockLock(gStateLock);
  gpuctl::Reply r =
      gpuctl::armCheck(administrator, gOwner,
                       gpuctl::bootValuePlausible(bootW(), gCardKind,
                                                  gAllowMpt),
                       readyLocked());
  if (r == gpuctl::Reply::Ok && !gOwner.arm()) r = gpuctl::Reply::Off;
  IOLockUnlock(gStateLock);
  if (r == gpuctl::Reply::Ok) SYSLOG("gpuctl", "armed until restart");
  return r;
}
gpuctl::Reply GPUControl::disarm(bool administrator) {
  // No privilege needed (disarmCheck): closing only makes it safer.
  if (gStateLock == nullptr) return gpuctl::Reply::Off;
  IOLockLock(gStateLock);
  // What only the kext knows is still applied or being handled: a lower
  // limit or an OD8 state not confirmed back, a way back waiting, a request
  // waiting or running in the slot (an answer not collected yet is not).
  bool holds =
      changedLocked() || gHeld.any() || gPendingRevert != 0 || gSlot.busy();
  bool was = gOwner.isArmed();
  gpuctl::Reply r = gpuctl::disarmCheck(administrator, gOwner, holds);
  if (r == gpuctl::Reply::Ok && !gOwner.disarm())
    r = gpuctl::Reply::StillApplied;
  IOLockUnlock(gStateLock);
  if (r == gpuctl::Reply::Ok && was)
    SYSLOG("gpuctl", "closed again (disarm by %s)",
           administrator ? "an administrator" : "a program");
  return r;
}

gpuctl::Reply GPUControl::set(uint64_t client, uint64_t rawWatts,
                              uint64_t rawFlags, const uint32_t* closedFlag) {
  if (gStateLock == nullptr) return gpuctl::Reply::Off;
  checkRuntime();
  uint32_t boot = bootW();
  // Before gStateLock (it takes gOd8Lock); fixed once known.
  gpuctl::PowerRange range = rangeNow();
  uint32_t floor = range.floorW;
  uint32_t watts = 0;
  bool raise = false;
  IOLockLock(gStateLock);
  // The connection's own flag, set by closed() under this lock: a set that
  // got past externalMethod's check while the connection closed stops here.
  if (closedFlag != nullptr && __atomic_load_n(closedFlag, __ATOMIC_ACQUIRE)) {
    IOLockUnlock(gStateLock);
    return gpuctl::Reply::Cancelled;
  }
  uint64_t now = nowMs();
  bool wake = false;
  uint64_t id = gOwner.expired(now);
  if (id != 0) {
    gPendingRevert = id;
    wake = true;
  }
  gpuctl::Reply r = gpuctl::Reply::Ok;
  uint64_t ticket = 0;
  // 0.10.0: this program holds a limit and an OD8 state.
  bool both = client != 0 && gOwner.owner() == client && gHeld.both();
  if (client == 0) {
    r = gpuctl::Reply::BadArgs;
  } else if (gReadOnlyCard) {
    r = gpuctl::Reply::Off;
  } else if ((r = gpuctl::setWireRaise(gOwner, rawWatts, rawFlags, &watts,
                                       &raise)) != gpuctl::Reply::Ok) {
    // off or not armed, before the value; then a value that is no watts, or
    // a flag the kext does not know
  } else {
    // The card's ceiling only when the request asked to raise (0.9.0).
    uint32_t ceil = raise ? range.ceilW : 0;
    gpuctl::SetRoute route =
        gpuctl::routeSet(boot, floor, watts, ceil, gCardKind, gAllowMpt);
    // With both held only the limit goes back: the worker's work, like a
    // change.
    if (route == gpuctl::SetRoute::Release && both)
      route = gpuctl::SetRoute::Change;
    switch (route) {
      case gpuctl::SetRoute::Refuse:
        r = gpuctl::replyFor(gpuctl::checkPower(boot, floor, watts, ceil,
                                                gCardKind, gAllowMpt));
        break;
      case gpuctl::SetRoute::Release:
        // The start-up value is going back, never a change.
        gSlot.abandonClient(client);
        IOLockWakeup(gStateLock, &gSlot, false);  // its other set, if any
        id = gOwner.release(client);
        if (id != 0) {
          gPendingRevert = id;
          wake = true;
        }
        break;
      case gpuctl::SetRoute::Change:
        r = gpuctl::replyFor(gOwner.wouldChange(client, now));
        if (r == gpuctl::Reply::Ok && !readyLocked())
          r = gpuctl::Reply::NotReady;
        if (r == gpuctl::Reply::Ok) {
          ticket = gSlot.post(client, watts);
          if (ticket == 0) {
            r = gpuctl::Reply::Busy;
          } else {
            gSlotKind = 0;
            gSlotRaise = raise;
          }
        }
        break;
    }
  }
  if (ticket != 0) {
    IOLockUnlock(gStateLock);
    signalWorker();
    IOLockLock(gStateLock);
    uint64_t deadline = 0;
    clock_interval_to_deadline(static_cast<uint32_t>(gpuctl::kSetWaitMs),
                               kMillisecondScale, &deadline);
    while (!gSlot.collect(ticket, &r)) {
      int w =
          IOLockSleepDeadline(gStateLock, &gSlot, deadline, THREAD_ABORTSAFE);
      if (w == THREAD_AWAKENED) continue;
      if (gSlot.collect(ticket, &r)) break;
      // 5 s, or interrupted: drop the request; whatever this program holds
      // goes back, after any 0x6e still running.
      gSlot.abandon(ticket);
      if (gOwner.owner() == client) {
        id = gOwner.release(client);
        if (id != 0) gPendingRevert = id;
      }
      r = gpuctl::Reply::Timeout;
      wake = true;
      break;
    }
  }
  if (ticket != 0 || r != gpuctl::Reply::Ok) gLastReply = r;
  IOLockUnlock(gStateLock);
  if (wake) signalWorker();
  return r;
}

gpuctl::Reply GPUControl::alive(uint64_t client) {
  if (gStateLock == nullptr) return gpuctl::Reply::Off;
  IOLockLock(gStateLock);
  bool ok = gOwner.alive(client, nowMs());
  IOLockUnlock(gStateLock);
  if (ok) signalWorker();  // the owner's deadline moved; anyone else: nothing
  return ok ? gpuctl::Reply::Ok : gpuctl::Reply::NotOwner;
}

gpuctl::Reply GPUControl::release(uint64_t client) {
  if (gStateLock == nullptr) return gpuctl::Reply::Off;
  IOLockLock(gStateLock);
  gSlot.abandonClient(client);  // a release always wins over its own set
  uint64_t id = gOwner.release(client);
  if (id != 0) gPendingRevert = id;
  IOLockWakeup(gStateLock, &gSlot, false);
  IOLockUnlock(gStateLock);
  if (id != 0) signalWorker();
  return gpuctl::Reply::Ok;
}

bool GPUControl::closed(uint64_t client, uint32_t* closedFlag) {
  if (gStateLock == nullptr) {
    uint32_t was = 0;
    return closedFlag == nullptr ||
           __atomic_compare_exchange_n(closedFlag, &was, 1, false,
                                       __ATOMIC_ACQ_REL, __ATOMIC_RELAXED);
  }
  IOLockLock(gStateLock);
  if (closedFlag != nullptr) {
    if (__atomic_load_n(closedFlag, __ATOMIC_ACQUIRE) != 0) {
      IOLockUnlock(gStateLock);
      return false;  // closed once already
    }
    __atomic_store_n(closedFlag, 1, __ATOMIC_RELEASE);
  }
  if (client == 0) {
    IOLockUnlock(gStateLock);
    return true;
  }
  gSlot.abandonClient(client);
  uint64_t id = gOwner.closed(client);
  if (id != 0) gPendingRevert = id;
  IOLockWakeup(gStateLock, &gSlot, false);  // its set, if one waits
  IOLockUnlock(gStateLock);
  if (id != 0) signalWorker();
  return true;
}

const char* GPUControl::writeOffReason() {
  gpuctl::WriteOff off;
  IOLockLock(gStateLock);
  off = gWriteOff;
  IOLockUnlock(gStateLock);
  return gpuctl::writeOffText(off, gCardKind);
}
const char* GPUControl::writeText() {
  if (gStateLock == nullptr) return "off";
  checkRuntime();
  IOLockLock(gStateLock);
  const char* text;
  if (gOwner.isReadOnly())
    text = !gTried ? "read only: this card can only be read; waiting for the "
                     "driver's library"
                   : "read only: this card can only be read (see WriteState)";
  else if (gOwner.isOff())
    text = "off until restart: see WriteState";
  else if (!readyLocked())
    text = gWorkerUp ? "waiting for the power management and its start-up limit"
                     : "waiting for the driver's library";
  else if (!gOwner.isArmed())
    text = "closed: sudo gpucontrol arm opens it until restart";
  else if (saysSleepingLocked())
    text = "armed: the Mac is between sleep and wake";
  else if (gOwner.isReverting() || gPendingRevert != 0)
    text = "armed: going back to the start-up limit";
  // Owner marks a limit and an OD8 change alike: say which one it is. With
  // both held (0.10.0) this text is about the limit, OD8Write about the other.
  else if (gOwner.owner() != 0 && gOwner.isChanged() && gHeld.watts > bootW())
    text = "armed: a program holds a raised limit (watchdog on)";
  else if (gOwner.owner() != 0 && gOwner.isChanged() && gHeld.watts != 0)
    text = "armed: a program holds a lower limit";
  else if (gOwner.owner() != 0 && gOwner.isChanged() && gHeld.od8)
    text =
        "armed: a program holds a fan or clock change (OD8Write); the "
        "power limit is the start-up one";
  else if (gOwner.owner() != 0 && gOwner.isChanged())
    text = "armed: a program is setting a limit";
  else
    text = "armed: nothing held";
  IOLockUnlock(gStateLock);
  return text;
}

bool GPUControl::writeState(WriteState* out) {
  if (out == nullptr || gStateLock == nullptr) return false;
  checkRuntime();
  IOLockLock(gStateLock);
  out->off = gWriteOff;
  out->armed = gOwner.isArmed();
  out->owned = gOwner.owner() != 0;
  out->heldW = gHeld.watts != 0 ? gHeld.watts : bootW();
  out->changes = gChanges;
  out->reverts = gReverts;
  out->lastReply = gLastReply;
  // While a program holds something, or a way back is on its way, it is not
  // "left": only once writing is off.
  out->left = !gOwner.isOff() ? 0
                              : (gHeld.power() ? gpuctl::kPartPower : 0) |
                                    (gHeld.od8 ? gpuctl::kPartOd8 : 0);
  IOLockUnlock(gStateLock);
  return true;
}

// ----------------------------------------------------------------- OD8 ----

const char* GPUControl::od8Text() {
  if (gOff || gStateLock == nullptr || gOd8Lock == nullptr) return "off";
  if (__atomic_load_n(&gSecondObject, __ATOMIC_ACQUIRE) != 0)
    return "off: a second power object showed up";
  IOLockLock(gStateLock);
  bool up = gWorkerUp;
  IOLockUnlock(gStateLock);
  IOLockLock(gOd8Lock);
  gpuctl::Od8Read r = gOd8State;
  IOLockUnlock(gOd8Lock);
  if (r == gpuctl::Od8Read::Waiting) {
    if (!gTried) return "waiting for the driver's library";
    if (!up) return "off: the control's worker does not run (see WriteState)";
  }
  return gpuctl::od8ReadText(r);
}

namespace {
void od8Number(OSDictionary* d, const char* key, uint32_t v) {
  auto n = OSNumber::withNumber(static_cast<unsigned long long>(v), 32);
  if (n) {
    d->setObject(key, n);
    n->release();
  }
}
void od8Signed(OSDictionary* d, const char* key, int32_t v) {
  od8Number(d, key, static_cast<uint32_t>(v));
}
// [[temperature C, speed %] x 5] from one set of 38 values.
OSArray* od8Curve(const int32_t* values) {
  auto a = OSArray::withCapacity(gpuctl::kOd8CurvePoints);
  if (a == nullptr) return nullptr;
  for (uint32_t k = 0; k < gpuctl::kOd8CurvePoints; k++) {
    auto p = OSArray::withCapacity(2);
    if (p == nullptr) continue;
    uint32_t pair[2] = {
        static_cast<uint32_t>(values[gpuctl::od8CurveTempId(k)]),
        static_cast<uint32_t>(values[gpuctl::od8CurveSpeedId(k)])};
    for (uint32_t v : pair) {
      auto n = OSNumber::withNumber(static_cast<unsigned long long>(v), 32);
      if (n) {
        p->setObject(n);
        n->release();
      }
    }
    a->setObject(p);
    p->release();
  }
  return a;
}
}  // namespace

namespace {
// What od8Dictionary copies under gOd8Lock (about 2.3 KB, on the heap).
struct Od8Copy {
  uint32_t reads, tries, lastRet, oddEntry, oddEscape;
  bool haveStock, haveCurrent, stockOdd, defaultsMoved, currentMoved;
  uint64_t lastReadMs;
  gpuctl::Od8InitialOut stock;
  gpuctl::Od8InitialOut latest;
  gpuctl::Od8CurrentOut current;
};
}  // namespace

OSDictionary* GPUControl::od8Dictionary() {
  if (gOff || gOd8Lock == nullptr) return nullptr;
  auto c = static_cast<Od8Copy*>(IOMalloc(sizeof(Od8Copy)));
  if (c == nullptr) return nullptr;
  IOLockLock(gOd8Lock);
  c->tries = gOd8Tries;
  c->reads = gOd8Reads;
  c->lastRet = gOd8LastRet;
  c->oddEntry = gOd8OddEntry;
  c->oddEscape = gOd8OddEscape;
  c->haveStock = gOd8HaveStock;
  c->haveCurrent = gOd8HaveCurrent;
  c->stockOdd = gOd8StockOdd;
  c->defaultsMoved = gOd8DefaultsMoved;
  c->currentMoved = !gpuctl::od8SameCurrent(gOd8BootCurrent, gOd8Current);
  c->lastReadMs = gOd8LastReadMs;
  c->stock = gOd8Stock;
  c->latest = gOd8Latest;
  c->current = gOd8Current;
  IOLockUnlock(gOd8Lock);
  OSDictionary* d = c->tries != 0 ? OSDictionary::withCapacity(16) : nullptr;
  if (d != nullptr) {
    od8Number(d, "Reads", c->reads);
    od8Number(d, "Tries", c->tries);
    od8Number(d, "LastResult", c->lastRet);
    if (c->oddEntry != 0) {
      od8Number(d, "OddEntry", c->oddEntry);
      od8Number(d, "OddEscape", c->oddEscape);
    }
    if (c->haveStock && c->haveCurrent) {
      uint64_t now = nowMs();
      od8Number(d, "LastReadAgeS",
                static_cast<uint32_t>((now - c->lastReadMs) / 1000));
      od8Number(d, "Caps", c->stock.caps);
      od8Number(d, "NotAllowed", c->current.notAllowed);
      od8Number(d, "StockOdd", c->stockOdd);
      od8Number(d, "DefaultsMoved", c->defaultsMoved);
      od8Number(d, "CurrentMoved", c->currentMoved);
      int32_t stock[gpuctl::kOd8Count];
      for (uint32_t i = 0; i < gpuctl::kOd8Count; i++)
        stock[i] = c->stock.e[i].def;
      if (auto a = od8Curve(stock)) {
        d->setObject("FanCurveStock", a);
        a->release();
      }
      if (auto a = od8Curve(c->current.cur)) {
        d->setObject("FanCurve", a);
        a->release();
      }
      auto all = OSDictionary::withCapacity(gpuctl::kOd8Count);
      if (all) {
        for (uint32_t i = 0; i < gpuctl::kOd8Count; i++) {
          const gpuctl::Od8Entry& e = c->stock.e[i];
          int32_t cur = c->current.cur[i];
          if (e.feature == 0 && e.min == 0 && e.max == 0 && e.def == 0 &&
              cur == 0)
            continue;  // nothing there for this card
          auto s = OSDictionary::withCapacity(6);
          if (s == nullptr) continue;
          od8Number(s, "Feature", e.feature);
          od8Signed(s, "Min", e.min);
          od8Signed(s, "Max", e.max);
          od8Signed(s, "Stock", e.def);
          od8Signed(s, "Default", c->latest.e[i].def);
          od8Signed(s, "Current", cur);
          all->setObject(gpuctl::od8Name(i), s);
          s->release();
        }
        d->setObject("Settings", all);
        all->release();
      }
    }
  }
  IOFree(c, sizeof(Od8Copy));
  return d;
}

// ---------------------------------------------------- OD8 writes, channel ----

gpuctl::Reply GPUControl::setOd8(uint64_t client, const uint64_t* in,
                                 uint32_t count, const uint32_t* closedFlag,
                                 uint32_t* check) {
  *check = 0;
  gpuctl::Od8Want want{};
  if (gStateLock == nullptr) return gpuctl::Reply::Off;
  checkRuntime();
  bool ready = od8Ready();
  IOLockLock(gStateLock);
  if (closedFlag != nullptr && __atomic_load_n(closedFlag, __ATOMIC_ACQUIRE)) {
    IOLockUnlock(gStateLock);
    return gpuctl::Reply::Cancelled;
  }
  uint64_t now = nowMs();
  bool wake = false;
  uint64_t id = gOwner.expired(now);
  if (id != 0) {
    gPendingRevert = id;
    wake = true;
  }
  gpuctl::Reply r = gpuctl::Reply::Ok;
  uint64_t ticket = 0;
  if (client == 0) {
    r = gpuctl::Reply::BadArgs;
  } else if (gReadOnlyCard) {
    r = gpuctl::Reply::Off;
  } else if ((r = gpuctl::od8Wire(gOwner, in, count, &want)) !=
             gpuctl::Reply::Ok) {
    // off or not armed, before any value; then a malformed state
  } else if (gpuctl::od8IsStock(want) &&
             !(gOwner.owner() == client && gHeld.both())) {
    // The stock state is the way back, never a change. (With a limit held too,
    // only OD8 goes back: below, the worker's work like a change.)
    if (gOwner.owner() != 0 && gOwner.owner() != client) {
      r = gpuctl::Reply::Busy;  // another program's change: not this one's
    } else if (gHeld.od8 || gOwner.owner() == client) {
      gSlot.abandonClient(client);
      IOLockWakeup(gStateLock, &gSlot, false);
      id = gOwner.release(client);
      if (id != 0) {
        gPendingRevert = id;
        wake = true;
      }
    }
  } else {
    r = gpuctl::replyFor(gOwner.wouldChange(client, now));
    if (r == gpuctl::Reply::Ok && (!readyLocked() || !ready))
      r = gpuctl::Reply::NotReady;
    if (r == gpuctl::Reply::Ok) {
      ticket = gSlot.post(client, 0);
      if (ticket == 0) {
        r = gpuctl::Reply::Busy;
      } else {
        gSlotKind = 1;
        gSlotWant = want;
        gSlotCheck = 0;
      }
    }
  }
  if (ticket != 0) {
    IOLockUnlock(gStateLock);
    signalWorker();
    IOLockLock(gStateLock);
    uint64_t deadline = 0;
    clock_interval_to_deadline(static_cast<uint32_t>(gpuctl::kSetWaitMs),
                               kMillisecondScale, &deadline);
    while (!gSlot.collect(ticket, &r)) {
      int w =
          IOLockSleepDeadline(gStateLock, &gSlot, deadline, THREAD_ABORTSAFE);
      if (w == THREAD_AWAKENED) continue;
      if (gSlot.collect(ticket, &r)) break;
      gSlot.abandon(ticket);
      if (gOwner.owner() == client) {
        id = gOwner.release(client);
        if (id != 0) gPendingRevert = id;
      }
      r = gpuctl::Reply::Timeout;
      wake = true;
      break;
    }
    if (r == gpuctl::Reply::Od8Refused) *check = gSlotCheck;
  }
  if (ticket != 0 || r != gpuctl::Reply::Ok) gLastReply = r;
  IOLockUnlock(gStateLock);
  if (wake) signalWorker();
  return r;
}

const char* GPUControl::od8WriteText() {
  if (gStateLock == nullptr) return "off";
  bool ready = od8Ready();
  IOLockLock(gStateLock);
  const char* text;
  if (gOwner.isReadOnly())
    text = !gTried ? "read only: this card can only be read; waiting for the "
                     "driver's library"
                   : "read only: this card can only be read (see WriteState)";
  else if (gOwner.isOff())
    text = "off until restart: see WriteState";
  else if (!ready)
    text = "waiting for a clean OD8 read (OD8State)";
  else if (!gOwner.isArmed())
    text = "closed: sudo gpucontrol arm opens it until restart";
  else if ((gHeld.od8Bits & gpuctl::kOd8HeldUnknown) != 0)
    text = "armed: the last OD8 call was not taken; going back to stock";
  else if (gHeld.od8 && gHeld.od8Bits != 0)
    text = "armed: a program holds a fan, clock or voltage change";
  else if (gHeld.od8)
    text = "armed: going back to stock";
  else
    text = "armed: OD8 at stock";
  IOLockUnlock(gStateLock);
  return text;
}

bool GPUControl::od8WriteState(Od8WriteState* out) {
  if (out == nullptr || gStateLock == nullptr) return false;
  IOLockLock(gStateLock);
  out->held = gHeld.od8 ? gHeld.od8Bits : 0;
  out->dirty = gHeld.od8;
  out->changes = gOd8Changes;
  out->reverts = gOd8Reverts;
  out->lastCheck = gOd8LastCheck;
  out->sentPower = gOd8SentPower;
  out->want = gHeld.od8 ? gHeld.want : gpuctl::Od8Want{};
  IOLockUnlock(gStateLock);
  return true;
}
// ------------------------------------------------- the card's power range ----
bool GPUControl::powerRange(gpuctl::PowerRange* out) {
  if (out == nullptr || gOff || !gTried || gGpuCount == 0) return false;
  *out = rangeNow();
  return true;
}
const char* GPUControl::powerRangeText() {
  if (gOff) return "off";
  if (!gTried) return "waiting for the driver's library";
  if (gGpuCount == 0) return "off: no RX 6800 XT or RX 6900 XT";
  return gpuctl::floorStateText(rangeNow().state);
}
