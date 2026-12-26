//
//  recover.cpp - hooks the functions behind the recovery of a hung video
//  engine (recover_logic.hpp, which tells what is done and why):
//
//    AMDRadeonX6000, AMDHWEngine::reset      the accelerator resets a ring that
//                                            IOAcceleratorFamily2 found hung
//    AMDRadeonX6000HWLibs or X6800HWLibs,    where that goes for the hardware's
//    TtlRtsResetEngine                       part, on the same thread
//    AMDRadeonX6000, AMDVCN2DecChannel and   the last step of every video job
//    AMDVCN2EncChannel::commitIndirectCommandBuffer
//    AMDRadeonX6000,                         a program opens the video engine
//    AMDAccelVideoContext::contextStart
//    AMDRadeonX6000HWLibs or X6800HWLibs,    the first program opens the video
//    vcn_start_queue, engine_3_0_pause_dpg   engine and the last one closes it
//    and engine_3_0_dpg_uninitialize         (power_logic.hpp)
//
//  The second only does more than Apple's function while the first is on the
//  stack, so in a reset that comes from anywhere else the driver does what it
//  always did. The next two are not called by the graphics, and a video job that
//  is not empty costs two reads. Each library is only touched while the
//  functions this relies on are the ones that were read (recover_code.txt).
//  With the hardware library unknown, a hung engine cannot be started again and
//  is switched off.
//
//  It cannot be proved on a card without hanging one on purpose, which was
//  not done: tests/recover_test.cpp runs it on a made-up engine.
//
//  What it did is in the property "VCNRecovery" of IOResources (ioreg -rd1 -c
//  IOResources -k VCNRecovery): State, Hangs (video rings that Apple's driver
//  reset), Restarts, SwitchedOff (0 or 1: no video on the card until the Mac
//  restarts), Refused (how many times a program was told so), and of the last
//  hang LastTime (seconds since 1970), LastEngine (0 or 1) and LastResult. And
//  one line in the log each time.
//
//  The last three hooks are apart: -vcnpoweroff leaves them out, and when they
//  cannot be set the recovery goes on without them. The property "VCNPower"
//  says what they did: State, Pauses (an encoder opened with no decoder open),
//  Uneven (times the decode ring would have come back with old work in it),
//  Forced (times the engine did not turn off by itself), Retried, Refused, and
//  Last* with what the registers said the last time one of those four went up.
//  -vcnpowerlook does not empty the decode ring when a decoder closes, only
//  when the next encoder opens: if Uneven goes up then, the reports of 23
//  December 2026 are explained.
//
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wshadow"
#include <Headers/kern_api.hpp>
#include <Headers/kern_iokit.hpp>
#include <Headers/kern_patcher.hpp>
#include <Headers/kern_util.hpp>
#pragma clang diagnostic pop
#include <IOKit/IOLocks.h>
#include <IOKit/IOService.h>
#include <kern/clock.h>
#include <kern/thread.h>
#include <libkern/c++/OSDictionary.h>

#include "code_find.hpp"
#include "power_logic.hpp"
#include "recover.hpp"
#include "recover_code.hpp"
#include "recover_logic.hpp"

namespace vr = vcnrecover;
namespace rc = recovercode;

namespace recover {

static const codecheck::Table* const kCode[kLibraries]{&rc::kVcn6000,
                                                       &rc::kVcn6800};
static constexpr vr::Layout kLayout[kLibraries]{vr::kIn6000, vr::kIn6800};
static constexpr vr::PowerLayout kPowerLayout[kLibraries]{vr::kPowerIn6000,
                                                          vr::kPowerIn6800};

static const char* kAccelPaths[]{
    "/System/Library/Extensions/AMDRadeonX6000.kext/Contents/MacOS/"
    "AMDRadeonX6000"};
static KernelPatcher::KextInfo kAccel[]{
    {"com.apple.kext.AMDRadeonX6000",
     kAccelPaths,
     arrsize(kAccelPaths),
     {},
     {},
     KernelPatcher::KextInfo::Unloaded},
};

static bool gOn = false;
static bool gPowerOn = false, gPowerLook = false;
static vr::Library gLibrary[kLibraries]{};
static vr::Power gPower[kLibraries]{};
static vr::EngineReset orgEngineReset = nullptr;
static vr::Passes gPasses;
static vr::Engines gEngines;
static vr::SwitchedOff gOff;
static vr::Commit orgCommit[2]{};  // decode, encode
static vr::Poll gPoll = nullptr;
using VideoOpen = bool (*)(void* context);
static VideoOpen orgVideoOpen = nullptr;

// What VCNRecovery shows. The lock guards all of it: two cards can be in a
// reset at once, and the drivers load on another thread.
static IOLock* gLock = nullptr;
static bool gLibraryIn = false, gAccelIn = false;
static char gState[320] = "";
static uint32_t gHangs = 0, gRestarts = 0, gRefused = 0;
static bool gSwitchedOff = false;
static uint32_t gLastEngine = 0;
static uint64_t gLastTime = 0;
static const char* gLastResult = nullptr;

static void publishLocked() {
  IOService* res = IOService::getResourceService();
  OSDictionary* d = OSDictionary::withCapacity(8);
  if (res == nullptr || d == nullptr) {
    OSSafeReleaseNULL(d);
    return;
  }
  auto str = [d](const char* key, const char* value) {
    OSString* s = OSString::withCString(value);
    if (s != nullptr) d->setObject(key, s);
    OSSafeReleaseNULL(s);
  };
  auto num = [d](const char* key, uint64_t value) {
    OSNumber* n = OSNumber::withNumber(value, 64);
    if (n != nullptr) d->setObject(key, n);
    OSSafeReleaseNULL(n);
  };
  str("State", gState);
  num("Hangs", gHangs);
  num("Restarts", gRestarts);
  num("SwitchedOff", gSwitchedOff);
  num("Refused", gRefused);
  if (gLastResult != nullptr) {
    num("LastTime", gLastTime);
    num("LastEngine", gLastEngine);
    str("LastResult", gLastResult);
  }
  res->setProperty("VCNRecovery", d);
  d->release();
}

static void record(uint32_t engine, const vr::Report& r) {
  clock_sec_t seconds = 0;
  clock_usec_t micro = 0;
  clock_get_calendar_microtime(&seconds, &micro);
  IOLockLock(gLock);
  gHangs++;
  if (r.outcome == vr::Outcome::Restarted) gRestarts++;
  if (r.outcome == vr::Outcome::Off) {
    gSwitchedOff = true;
    snprintf(gState, sizeof(gState),
             "video is off until the Mac restarts: the video engine hung and "
             "%s",
             r.why);
  }
  gLastEngine = engine;
  gLastTime = seconds;
  gLastResult = r.outcome == vr::Outcome::Restarted ? "restarted" : r.why;
  uint32_t hangs = gHangs;
  publishLocked();
  IOLockUnlock(gLock);
  if (r.outcome == vr::Outcome::Restarted)
    SYSLOG("vcnfloor",
           "video engine %u hung (%u since the start): restarted, with %u "
           "queues",
           engine, hangs, r.queues);
  else
    SYSLOG("vcnfloor", "video engine %u hung (%u since the start): %s: %s",
           engine, hangs,
           r.outcome == vr::Outcome::Off
               ? "switched off until the Mac restarts"
               : "not restarted",
           r.why);
}

// What VCNPower shows, under the same lock.
static char gPowerState[320] = "";
static uint32_t gPauses = 0, gUneven = 0, gForced = 0, gRetried = 0,
                gNotGiven = 0;
static vr::Seen gLastSeen;
static uint64_t gLastSeenTime = 0;

static void publishPowerLocked() {
  IOService* res = IOService::getResourceService();
  OSDictionary* d = OSDictionary::withCapacity(16);
  if (res == nullptr || d == nullptr) {
    OSSafeReleaseNULL(d);
    return;
  }
  OSString* state = OSString::withCString(gPowerState);
  if (state != nullptr) d->setObject("State", state);
  OSSafeReleaseNULL(state);
  auto num = [d](const char* key, uint64_t value) {
    OSNumber* n = OSNumber::withNumber(value, 64);
    if (n != nullptr) d->setObject(key, n);
    OSSafeReleaseNULL(n);
  };
  num("Pauses", gPauses);
  num("Uneven", gUneven);
  num("Forced", gForced);
  num("Retried", gRetried);
  num("Refused", gNotGiven);
  if (gLastSeen.looked) {
    num("LastTime", gLastSeenTime);
    num("LastPowerStatus", gLastSeen.power);
    num("LastPause", gLastSeen.asked);
    num("LastDecodeRead", gLastSeen.read);
    num("LastDecodeWrite", gLastSeen.write);
    num("LastSharedRead", gLastSeen.sharedRead);
    num("LastSharedWrite", gLastSeen.sharedWrite);
  }
  res->setProperty("VCNPower", d);
  d->release();
}
static void showPower(const char* state) {
  IOLockLock(gLock);
  strlcpy(gPowerState, state, sizeof(gPowerState));
  publishPowerLocked();
  IOLockUnlock(gLock);
}
static void note(const vr::Seen& s) {
  if (!s.any()) return;
  clock_sec_t seconds = 0;
  clock_usec_t micro = 0;
  clock_get_calendar_microtime(&seconds, &micro);
  IOLockLock(gLock);
  gPauses += s.pause;
  gUneven += s.uneven;
  gForced += s.forced;
  gRetried += s.retried;
  gNotGiven += s.refused;
  if (s.looked) {
    gLastSeen = s;
    gLastSeenTime = seconds;
  }
  publishPowerLocked();
  IOLockUnlock(gLock);
  if (s.forced || s.retried || s.refused)
    SYSLOG("vcnfloor",
           "video engine: %s (power 0x%x, pause 0x%x, decode ring 0x%x 0x%x)",
           s.refused   ? "it does not listen, not started"
           : s.retried ? "it did not listen, loaded again"
                       : "it did not turn off by itself, turned off",
           s.power, s.asked, s.read, s.write);
}

// ---- the hooks ----
static uint64_t uptimeMs() {
  uint64_t t = 0, ns = 0;
  clock_get_uptime(&t);
  absolutetime_to_nanoseconds(t, &ns);
  return ns / 1000000;
}
static void sleepMs() { IOSleep(1); }

template <size_t K>
static uint32_t wrapLibraryReset(void* ttl, void* handle) {
  return vr::resetEngineQueue(gLibrary[K], gPasses, gEngines, current_thread(),
                              ttl, handle, uptimeMs());
}
template <size_t K>
static uint32_t wrapStart(void* ctx, void* queue) {
  vr::Seen s;
  uint32_t r = vr::startQueue(gPower[K], ctx, queue, s);
  note(s);
  return r;
}
template <size_t K>
static uint32_t wrapPause(void* ctx) {
  vr::Seen s;
  uint32_t r = vr::pause(gPower[K], ctx, s);
  note(s);
  return r;
}
template <size_t K>
static uint32_t wrapTurnOff(void* ctx) {
  vr::Seen s;
  uint32_t r = vr::turnOff(gPower[K], ctx, s);
  note(s);
  return r;
}
struct PowerHooks {
  vr::Library::Call start;
  vr::Fn pause, off;
};
static const PowerHooks kPowerHooks[]{
    {wrapStart<0>, wrapPause<0>, wrapTurnOff<0>},
    {wrapStart<1>, wrapPause<1>, wrapTurnOff<1>}};
static_assert(arrsize(kPowerHooks) == kLibraries, "one set per library");
static const vr::Library::Reset kWrappers[]{wrapLibraryReset<0>,
                                            wrapLibraryReset<1>};
static_assert(arrsize(kWrappers) == kLibraries, "one wrapper per library");

static bool wrapEngineReset(void* engine, uint32_t ring, uint32_t* mask) {
  vr::Report report;
  bool done = vr::resetEngine(orgEngineReset, gPasses, gOff, current_thread(),
                              engine, ring, mask, report);
  if (report.outcome != vr::Outcome::None)
    record(vr::rd<uint32_t>(engine, vr::kEngineType) - vr::kVcn0, report);
  return done;
}

template <size_t Ring>
static uint32_t wrapCommit(void* channel, void* job) {
  return vr::commit(orgCommit[Ring], gPoll, gOff, channel, job,
                    [] { IOSleep(1); });
}

// Apple's own function can answer false too: the program is told that it gets
// no video engine, and the context is let go.
static bool wrapVideoOpen(void* context) {
  if (__atomic_load_n(&gOff.any, __ATOMIC_ACQUIRE) == 0)
    return orgVideoOpen(context);
  IOLockLock(gLock);
  gRefused++;
  publishLocked();
  IOLockUnlock(gLock);
  return false;
}

// ---- the drivers ----
static void show(const char* state) {
  IOLockLock(gLock);
  strlcpy(gState, state, sizeof(gState));
  publishLocked();
  IOLockUnlock(gLock);
}
// Finds and checks the functions of `code`. When the driver is not the one that
// was read, the state says so and nothing is hooked. `in` is true when the
// other hardware library, on a Mac that loads both, is hooked already.
static bool known(KernelPatcher& patcher, size_t index,
                  mach_vm_address_t address, size_t size,
                  const codecheck::Table& code, const uint8_t** found,
                  bool* stripped, bool in) {
  codecheck::Fault f =
      codecheck::find(patcher, index, address, size, code, found, stripped);
  if (f.ok()) return true;
  char why[sizeof(gState)];
  codecheck::explain(why, sizeof(why), code, f);
  SYSLOG("vcnfloor", "recovery of a hung video engine %s", why);
  if (!in) show(why);
  return false;
}
static void hooked(bool done, bool& in) {
  if (!done) {
    if (!in) show("off: Apple's AMD driver could not be hooked");
    return;
  }
  if (gSwitchedOff) return;
  in = true;
  if (gLibraryIn && gAccelIn) {
    SYSLOG("vcnfloor", "a hung video engine will be restarted");
    show("on");
  }
}

void library(size_t k, KernelPatcher& patcher, size_t index,
             mach_vm_address_t address, size_t size) {
  if (!gOn || k >= kLibraries) return;
  const uint8_t* found[rc::kVcn6000Count]{};
  bool stripped = false;
  if (!known(patcher, index, address, size, *kCode[k], found, &stripped,
             gLibraryIn)) {
    if (gPowerOn && gPower[k ^ 1].pause == nullptr)
      showPower("off: this version does not know Apple's AMD driver");
    return;
  }
  vr::Library& lib = gLibrary[k];
  lib.at = kLayout[k];
  auto to = [&](size_t fn) { return reinterpret_cast<uintptr_t>(found[fn]); };
  lib.ipiOf = reinterpret_cast<vr::Library::Of>(to(rc::kIpiOf));
  lib.vcnOf = reinterpret_cast<vr::Library::Of>(to(rc::kVcnOf));
  lib.reset = reinterpret_cast<vr::Library::Call>(to(rc::kQueueReset));
  lib.start = reinterpret_cast<vr::Library::Call>(to(rc::kStartQueue));
  lib.initialize = found[rc::kSecureInitialize];
  lib.uninitialize = found[rc::kUninitialize];
  lib.pauseDpg = found[rc::kPauseDpg];
  lib.decodeInitRing = found[rc::kDecodeInitRing];
  lib.encodeInitRing = found[rc::kEncodeInitRing];
  auto route = [&](size_t fn, auto hook, auto& original) {
    return codecheck::route(patcher, index, address, size,
                            kCode[k]->functions[fn], found[fn], stripped,
                            reinterpret_cast<mach_vm_address_t>(hook),
                            reinterpret_cast<mach_vm_address_t&>(original));
  };
  hooked(route(rc::kResetEngine, kWrappers[k], lib.resetEngine), gLibraryIn);
  if (!gPowerOn) return;
  vr::Power& power = gPower[k];
  power.at = kPowerLayout[k];
  power.pauseDpg = lib.pauseDpg;
  power.reset = lib.reset;
  power.decodeInitRing = reinterpret_cast<vr::Fn>(to(rc::kDecodeInitRing));
  power.encodeInitRing = lib.encodeInitRing;
  power.read = reinterpret_cast<vr::Power::Read>(to(rc::kReadRegister));
  power.write = reinterpret_cast<vr::Power::Write>(to(rc::kWriteRegister));
  power.look = gPowerLook;
  power.now = uptimeMs;
  power.sleep = sleepMs;
  // In this order: each one is safe without those after it. A pause that says
  // no needs the start that listens to it.
  const PowerHooks& hooks = kPowerHooks[k];
  bool done = route(rc::kUninitialize, hooks.off, power.off) &&
              route(rc::kStartQueue, hooks.start, power.start) &&
              route(rc::kPauseDpg, hooks.pause, power.pause);
  showPower(!done        ? "off: Apple's AMD driver could not be hooked"
            : gPowerLook ? "on, looking (-vcnpowerlook)"
                         : "on");
}

static void onAccelLoad(void*, KernelPatcher& patcher, size_t index,
                        mach_vm_address_t address, size_t size) {
  if (kAccel[0].loadIndex != index) return;
  const uint8_t* found[rc::kAccelCount]{};
  bool stripped = false;
  if (!known(patcher, index, address, size, rc::kAccel, found, &stripped,
             false))
    return;
  auto route = [&](size_t fn, auto hook, auto& original) {
    return codecheck::route(patcher, index, address, size,
                            rc::kAccel.functions[fn], found[fn], stripped,
                            reinterpret_cast<mach_vm_address_t>(hook),
                            reinterpret_cast<mach_vm_address_t&>(original));
  };
  gPoll = reinterpret_cast<vr::Poll>(
      reinterpret_cast<uintptr_t>(found[rc::kPoll]));
  // In this order: each one is safe without those after it.
  hooked(route(rc::kDecodeCommit, wrapCommit<0>, orgCommit[0]) &&
             route(rc::kEncodeCommit, wrapCommit<1>, orgCommit[1]) &&
             route(rc::kVideoOpen, wrapVideoOpen, orgVideoOpen) &&
             route(rc::kEngineReset, wrapEngineReset, orgEngineReset),
         gAccelIn);
}

void start() {
  gLock = IOLockAlloc();
  if (gLock == nullptr) return;
  if (checkKernelArgument("-vcnrecoveroff")) {
    show("off: -vcnrecoveroff");
    showPower("off: -vcnrecoveroff");
    return;
  }
  show("waiting for the AMD driver");
  gPowerOn = !checkKernelArgument("-vcnpoweroff");
  gPowerLook = checkKernelArgument("-vcnpowerlook");
  showPower(gPowerOn ? "waiting for the AMD driver" : "off: -vcnpoweroff");
  gOn = lilu.onKextLoad(kAccel, arrsize(kAccel), onAccelLoad, nullptr) ==
        LiluAPI::Error::NoError;
  if (!gOn) show("off: Lilu refused the kext load callback");
}

}  // namespace recover
