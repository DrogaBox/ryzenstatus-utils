//
//  When the memory bus is read: only with -amddimm, only while selector 116 is
//  called, never while the machine sleeps, and never beside another driver of
//  the same bus. run.sh cuts the "Memory Modules" part and the selector out of
//  the driver (dimm_*.inc); the bus is the model of SuperIO/tests.
//

#include "../SuperIO/tests/fake_smbus.hpp"
#include "../SuperIO/DimmSensors.hpp"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

void IOLog(const char *format, ...) { gLog.push_back(format); }

using IOReturn = int;
using SInt32 = int;
using IOPhysicalAddress = uint64_t;
enum { kIOReturnSuccess = 0, kIOReturnNoDevice = -2, kIOReturnBadArgument = -3 };
enum { kIODirectionIn = 1, kIOMapAnywhere = 1, kIOMapInhibitCache = 2, kIOMapReadOnly = 4 };
static int kernel_task;
#define OSDynamicCast(type, object) dynamic_cast<type *>(object)
#define OSSafeReleaseNULL(object) do { if (object) (object)->release(); (object) = nullptr; } while (0)

static int gLive;       // objects that were not released
struct OSObject {
    mutable int count = 1;
    OSObject() { gLive++; }
    virtual ~OSObject() { gLive--; }
    void retain() const { count++; }
    void release() const { if (--count == 0) delete this; }
};

struct IOLock { bool held = false; };
static IOLock *IOLockAlloc() { gLive++; return new IOLock; }
static void IOLockFree(IOLock *lock) { gLive--; delete lock; }
static void (*gBeforeLock)();   // what another thread does while this one comes to the lock
static void IOLockLock(IOLock *lock) {
    if (auto before = gBeforeLock) { gBeforeLock = nullptr; before(); }
    if (lock->held) abort();
    lock->held = true;
}
static void IOLockUnlock(IOLock *lock) { if (!lock->held) abort(); lock->held = false; }

static std::string gBootArgs;
static bool checkKernelArgument(const char *name) { return gBootArgs == name; }
static uint64_t getCurrentTimeNs() { return (uint64_t)gBus.nowUs * 1000; }

static int gMaps;
struct IOMemoryMap : OSObject {
    uint64_t getVirtualAddress() { return (uint64_t)(uintptr_t)gBus.pm; }
};
struct IOMemoryDescriptor : OSObject {
    static IOMemoryDescriptor *withPhysicalAddress(IOPhysicalAddress address, size_t length, int direction) {
        if (address != 0xFED80300 || length != 4 || direction != kIODirectionIn) abort();
        return new IOMemoryDescriptor;
    }
    IOMemoryMap *createMappingInTask(int, int, int options) {
        if (!(options & kIOMapReadOnly)) abort();
        gMaps++;
        return new IOMemoryMap;
    }
};

struct IOTimerEventSource : OSObject {
    using Action = void (*)(OSObject *, IOTimerEventSource *);
    OSObject *owner; Action action;
    long due = 0;       // us, 0 = not armed
    static IOTimerEventSource *timerEventSource(OSObject *owner, Action action) {
        auto *t = new IOTimerEventSource;
        t->owner = owner; t->action = action;
        return t;
    }
    void setTimeoutMS(uint32_t ms) { due = gBus.nowUs + 1000L * ms; }
    void cancelTimeout() { due = 0; }
};
static void armCoalescedTimeout(IOTimerEventSource *timer, uint32_t ms) { timer->setTimeoutMS(ms); }

struct IOWorkLoop : OSObject {
    IOTimerEventSource *source = nullptr;
    static IOWorkLoop *workLoop() { return new IOWorkLoop; }
    IOReturn addEventSource(IOTimerEventSource *s) { source = s; return kIOReturnSuccess; }
    void removeEventSource(IOTimerEventSource *) { source = nullptr; }
    using Action = IOReturn (*)(OSObject *, void *, void *, void *, void *);
    IOReturn runAction(Action action, OSObject *target) { return action(target, nullptr, nullptr, nullptr, nullptr); }
};

// The drivers that run, and the ones the catalogue knows.
static std::vector<std::string> gRunning, gKnown;
static bool gNoAnswer;
struct OSString : OSObject {
    std::string text;
    static OSString *withCString(const char *s) { auto *o = new OSString; o->text = s; return o; }
};
struct OSDictionary : OSObject {
    std::string name, ioClass;
    static OSDictionary *withCapacity(unsigned) { return new OSDictionary; }
    bool setObject(const char *key, const OSString *value) {
        if (strcmp(key, "IOClass")) abort();
        ioClass = value->text;
        return true;
    }
    unsigned getCount() const { return ioClass.empty() ? 0 : 1; }
};
struct OSIterator : OSObject {
    int left = 0;
    OSObject *getNextObject() { return left-- > 0 ? this : nullptr; }
};
struct OSOrderedSet : OSObject {
    unsigned n = 0;
    unsigned getCount() const { return n; }
};
static OSDictionary *serviceMatching(const char *name) { auto *d = new OSDictionary; d->name = name; return d; }
static OSIterator *getMatchingServices(OSDictionary *match) {
    auto *it = new OSIterator;
    for (const auto &r : gRunning) it->left += r == match->name;
    return it;
}
struct IOCatalogue {
    OSOrderedSet *findDrivers(OSDictionary *match, SInt32 *) {
        if (gNoAnswer) return nullptr;
        auto *set = new OSOrderedSet;
        for (const auto &k : gKnown) set->n += k == match->ioClass;
        return set;
    }
};
static IOCatalogue gCatalogue, *gIOCatalogue = &gCatalogue;

struct AMDRyzenCPUPowerManagement : OSObject {
    bool resetStatusRead = true;
#include "dimm_public.inc"
#include "dimm_private.inc"
};
#include "dimm_functions.inc"
using Kext = AMDRyzenCPUPowerManagement;

struct IOExternalMethodArguments {
    uint64_t *scalarOutput; uint32_t scalarOutputCount;
    void *structureOutput; uint32_t structureOutputSize;
};
static IOReturn call(Kext *provider, IOExternalMethodArguments *arguments) {
    switch (116) {
#include "dimm_selector.inc"
    }
    return kIOReturnSuccess;
}

struct Answer { IOReturn result; uint64_t state; uint32_t size; Kext::DimmReading r[8]; };
static Answer ask(Kext *k, uint32_t room = 8 * 16) {
    Answer a {};
    std::vector<uint8_t> buffer(room);      // the sanitizer watches its end
    IOExternalMethodArguments arguments { &a.state, 1, room ? buffer.data() : nullptr, room };
    a.result = call(k, &arguments);
    a.size = arguments.structureOutputSize;
    if (a.result == kIOReturnSuccess) memcpy(a.r, buffer.data(), a.size);
    return a;
}

static Kext *machine(const char *arguments = "-amddimm") {
    gBus = FakeSMBus();
    gBus.addDDR4(1, 8 * 41);
    gBus.addDDR4(3, 8 * 43 + 4);
    gLog.clear();
    gRunning.clear(); gKnown.clear(); gNoAnswer = false;
    gBootArgs = arguments;
    Kext *k = new Kext;
    k->initDimms();
    return k;
}
static void done(Kext *k) { k->suspendDimms(); k->releaseDimms(); k->release(); }

// Lets the machine run: the timer fires when it is due. Returns the passes.
static int run(Kext *k, uint32_t ms) {
    const long end = gBus.nowUs + 1000L * ms;
    int passes = 0;
    while (k->dimmTimer && k->dimmTimer->due && k->dimmTimer->due <= end) {
        if (gBus.nowUs < k->dimmTimer->due) gBus.nowUs = k->dimmTimer->due;
        k->dimmTimer->due = 0;
        k->dimmTimer->action(k, k->dimmTimer);
        passes++;
    }
    if (gBus.nowUs < end) gBus.nowUs = end;
    return passes;
}

static void testOff() {
    for (const char *arguments : { "", "-amdnoec" }) {
        Kext *k = machine(arguments);
        CHECK(!k->dimmLock && !k->dimmLoop && !k->dimmTimer && gMaps == 0, "without -amddimm nothing is made or mapped");
        CHECK(ask(k).result == kIOReturnNoDevice, "and the selector has no device");
        k->suspendDimms(); k->resumeDimms();
        CHECK(run(k, 60000) == 0 && gBus.accesses == 0, "nor is the bus touched");
        done(k);
    }
    // No Zen, or a virtual machine: the chipset's block did not answer.
    gBootArgs = "-amddimm";
    gBus = FakeSMBus();
    Kext *k = new Kext;
    k->resetStatusRead = false;
    k->initDimms();
    CHECK(ask(k).result == kIOReturnNoDevice && gMaps == 0, "another chipset is left alone, asked for or not");
    done(k);
}

static void testDemand() {
    Kext *k = machine();
    CHECK(run(k, 60000) == 0 && gBus.accesses == 0, "nothing runs until somebody asks");
    Answer a = ask(k);
    CHECK(a.result == kIOReturnSuccess && a.state == Kext::kDIMM_READY && a.size == 0, "the first answer has no module yet");
    CHECK(gBus.accesses == 0, "asking never waits for the bus");
    run(k, 1000);
    a = ask(k);
    CHECK(a.size == 32 && a.r[0].slot == 1 && a.r[0].kind == 4 && a.r[0].milliCelsius == 41000 && a.r[1].slot == 3
              && a.r[1].milliCelsius == 43500 && a.r[0].ageMs > 900 && a.r[0].ageMs < 1100,
          "%u bytes, slot %u at %d, slot %u at %d", a.size, a.r[0].slot, a.r[0].milliCelsius, a.r[1].slot, a.r[1].milliCelsius);
    int passes = 0;
    for (int i = 0; i < 2000; i++) { ask(k); passes += run(k, 10); }
    CHECK(passes >= 3 && passes <= 5, "%d passes in 20 s of 100 calls a second", passes);
    passes = run(k, 60000);
    CHECK(passes <= 3 && !k->dimmTimer->due, "%d passes after the last call", passes);
    a = ask(k);
    CHECK(a.r[0].milliCelsius == 0 && a.r[0].ageMs > 40000, "a reading of a minute ago is none");
    CHECK(gBus.writes.empty() && gBus.withoutSemaphore == 0, "only reads, with the semaphore");
    CHECK(ask(k, 8 * 16 - 1).result == kIOReturnBadArgument && ask(k, 0).result == kIOReturnBadArgument,
          "a buffer that is too small gets nothing");
    done(k);
}

static void testSleep() {
    Kext *k = machine();
    ask(k); run(k, 1000);
    CHECK(ask(k).size == 32, "reads before the sleep");
    k->suspendDimms();
    gBus.forgetHistory();
    CHECK(ask(k).size == 0 && run(k, 60000) == 0 && gBus.accesses == 0, "nothing runs while asleep, asked or not");
    k->resumeDimms();
    CHECK(run(k, 60000) == 0, "nor after it by itself");
    ask(k); run(k, 1000);
    CHECK(ask(k).r[0].milliCelsius == 41000, "reads after the wake");
    k->suspendDimms();
    k->releaseDimms(); k->releaseDimms();
    CHECK(ask(k).size == 0, "a client that outlives stop()");
    k->release();
}

static void testOtherDrivers() {
    for (int what = 0; what < 6; what++) {
        Kext *k = machine();
        if (what == 0) gRunning = { "CandelaRAM" };
        if (what == 1) gRunning = { "IOSMBusController" };
        if (what == 2) gKnown = { "CandelaRAM" };       // loaded, not started yet
        if (what == 3) gNoAnswer = true;
        if (what == 4) gRunning = { "macUSPCIO" };
        if (what == 5) gKnown = { "macUSPCIO" };
        ask(k); run(k, 1000);
        CHECK(ask(k).state == Kext::kDIMM_BUS_TAKEN && gBus.accesses == 0, "case %d: the bus is left to the other driver", what);
        gRunning.clear(); gKnown.clear(); gNoAnswer = false;
        ask(k);
        CHECK(run(k, 60000) == 0 && gBus.accesses == 0, "case %d: until the next start", what);
        done(k);
    }
    // One that comes later, too: before every pass.
    Kext *k = machine();
    gKnown = { "SomeoneElse" };
    ask(k); run(k, 1000);
    CHECK(ask(k).size == 32, "an unrelated driver changes nothing");
    gKnown = { "CandelaRAM" };
    gBus.forgetHistory();
    for (int i = 0; i < 10; i++) { ask(k); run(k, 1000); }
    const Answer a = ask(k);
    CHECK(a.state == Kext::kDIMM_BUS_TAKEN && a.size == 0 && gBus.accesses == 0, "one that is loaded later has the bus too");
    done(k);
}

// Selector 116 is called while a pass comes to the lock, a millisecond later than the pass began to look.
static void testAskedInBetween() {
    static Kext *k;
    k = machine();
    ask(k);
    gBus.nowUs += 1000;
    k->dimmTimer->due = 0;
    gBeforeLock = [] { gBus.nowUs += 2000; ask(k); k->dimmTimer->due = 0; };
    k->dimmTimer->action(k, k->dimmTimer);
    CHECK(k->dimmTimer->due != 0, "a call that is newer than the pass keeps the passes going");
    done(k);
}

static void testEnds() {
    Kext *k = machine();
    gBus.bytes.clear(); gBus.words.clear();
    gBus.addDDR4(0, 0, false);
    ask(k); run(k, 1000);
    CHECK(ask(k).state == Kext::kDIMM_NOTHING && run(k, 60000) == 0, "modules without a sensor are asked once");
    done(k);
    k = machine();
    gBus.hung = true;
    ask(k); run(k, 1000);
    gBus.forgetHistory();
    CHECK(ask(k).state == Kext::kDIMM_SILENT && run(k, 60000) == 0 && gBus.accesses == 0, "a bus that hangs is not touched again");
    CHECK(gLog.size() == 3, "%zu lines in the log", gLog.size());
    done(k);
}

int main() {
    testOff();
    testDemand();
    testSleep();
    testOtherDrivers();
    testAskedInBetween();
    testEnds();
    CHECK(gLive == 0, "%d objects left behind", gLive);
    printf("memory modules worker: %d checks, %d failures\n", gChecks, gFailures);
    return gFailures ? 1 : 0;
}
