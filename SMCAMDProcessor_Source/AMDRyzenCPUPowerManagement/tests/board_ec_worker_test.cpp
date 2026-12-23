//
//  When the board controller is read: only on a board in the list, only while
//  selector 108 is called, never while the machine sleeps, and always with
//  the ACPI global lock. run.sh cuts the "Board Controller" part out of the
//  driver (board_ec_*.inc); the controller is the model of SuperIO/tests.
//

#include "../SuperIO/tests/fake_asus_ec.hpp"
#include "../SuperIO/AsusEC.hpp"

#include <stdio.h>
#include <stdlib.h>
#include <strings.h>

FakeAsusEC gEC;
void IOLog(const char *format, ...) { gLog.push_back(format); }

using UInt32 = uint32_t;
using IOReturn = int;
enum { kIOReturnSuccess = 0, kIOReturnError = -1 };
struct mach_timespec_t { unsigned tv_sec; int tv_nsec; };
#define OSDynamicCast(type, object) dynamic_cast<type *>(object)
#define OSSafeReleaseNULL(object) do { if (object) (object)->release(); (object) = nullptr; } while (0)

static int gLive;       // objects that were not released
struct OSObject {
    int count = 1;
    OSObject() { gLive++; }
    virtual ~OSObject() { gLive--; }
    void retain() { count++; }
    void release() { if (--count == 0) delete this; }
};

struct IOLock { bool held = false; };
static IOLock *IOLockAlloc() { gLive++; return new IOLock; }
static void IOLockFree(IOLock *lock) { gLive--; delete lock; }
static void IOLockLock(IOLock *lock) { if (lock->held) abort(); lock->held = true; }
static void IOLockUnlock(IOLock *lock) { if (!lock->held) abort(); lock->held = false; }

static std::string gBootArgs;
static bool checkKernelArgument(const char *name) { return gBootArgs == name; }
static uint64_t getCurrentTimeNs() { return gEC.nowUs * 1000; }

struct IOTimerEventSource : OSObject {
    using Action = void (*)(OSObject *, IOTimerEventSource *);
    OSObject *owner; Action action;
    uint64_t due = 0;       // us, 0 = not armed
    static IOTimerEventSource *timerEventSource(OSObject *owner, Action action) {
        auto *t = new IOTimerEventSource;
        t->owner = owner; t->action = action;
        return t;
    }
    void setTimeoutMS(uint32_t ms) { due = gEC.nowUs + 1000ull * ms; }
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

struct IOACPIPlatformDevice : OSObject {
    std::vector<std::string> methods;
    static inline int busyFor = 0;          // refusals before the lock comes free
    IOReturn validateObject(const char *name) {
        for (const auto &m : methods) if (m == name) return kIOReturnSuccess;
        return kIOReturnError;
    }
    IOReturn acquireGlobalLock(UInt32 *token, const mach_timespec_t *timeout) {
        if (!timeout) { printf("FAIL a wait without a limit\n"); abort(); }
        gEC.nowUs += 1000;
        if (gEC.locked || busyFor > 0) { busyFor--; return kIOReturnError; }
        gEC.locked = true; *token = 7;
        return kIOReturnSuccess;
    }
    void releaseGlobalLock(UInt32 token) { if (token != 7 || !gEC.locked) abort(); gEC.locked = false; }
};
struct AppleACPIEC : OSObject {};

static std::vector<OSObject *> gACPI, gAppleEC;
struct OSDictionary : OSObject { std::string name; };
struct OSIterator : OSObject {
    std::vector<OSObject *> *list; size_t next = 0;
    OSObject *getNextObject() { return next < list->size() ? (*list)[next++] : nullptr; }
};
static int gSearches;
static OSDictionary *serviceMatching(const char *name) { auto *d = new OSDictionary; d->name = name; return d; }
static OSIterator *getMatchingServices(OSDictionary *match) {
    gSearches++;
    auto *it = new OSIterator;
    it->list = match->name == "AppleACPIEC" ? &gAppleEC : &gACPI;
    return it;
}

struct AMDRyzenCPUPowerManagement : OSObject {
    char boardVendor[64] {}, boardName[64] {};
#include "board_ec_public.inc"
#include "board_ec_private.inc"
};
#include "board_ec_functions.inc"
using Kext = AMDRyzenCPUPowerManagement;

static int gChecks, gFailures;
#define CHECK(condition, ...) do { \
    gChecks++; \
    if (!(condition)) { gFailures++; printf("FAIL %s:%d: ", __FILE__, __LINE__); printf(__VA_ARGS__); printf("\n"); } \
} while (0)

static Kext *board(const char *name, bool methods = true) {
    fillBoard(gEC);
    gEC.nowUs = 5000000;
    gLog.clear();
    gSearches = 0;
    IOACPIPlatformDevice::busyFor = 0;
    for (OSObject *o : gACPI) o->release();
    gACPI.clear();
    gACPI.push_back(new IOACPIPlatformDevice);              // some other device
    auto *amw0 = new IOACPIPlatformDevice;
    amw0->methods = { "UPSB", "REC1", "REC2", "WECB" };
    if (methods) amw0->methods.push_back("UPEC");
    gACPI.push_back(amw0);
    Kext *k = new Kext;
    strlcpy(k->boardVendor, "ASUSTeK COMPUTER INC.", sizeof(k->boardVendor));
    strlcpy(k->boardName, name, sizeof(k->boardName));
    k->initBoardEC();
    return k;
}

// Lets the machine run: the timer fires when it is due. Returns the passes.
static int run(Kext *k, uint32_t ms) {
    const uint64_t end = gEC.nowUs + 1000ull * ms;
    int passes = 0;
    while (k->boardECTimer && k->boardECTimer->due && k->boardECTimer->due <= end) {
        if (gEC.nowUs < k->boardECTimer->due) gEC.nowUs = k->boardECTimer->due;
        k->boardECTimer->due = 0;
        k->boardECTimer->action(k, k->boardECTimer);
        passes++;
    }
    if (gEC.nowUs < end) gEC.nowUs = end;
    return passes;
}

static uint32_t ask(Kext *k, Kext::BoardECReading (&out)[AsusEC::kCOUNT]) { return k->copyBoardEC(out); }

static void testDemand() {
    Kext *k = board("ROG CROSSHAIR VII HERO");
    Kext::BoardECReading r[AsusEC::kCOUNT];
    CHECK(run(k, 60000) == 0 && gEC.accesses == 0 && gSearches == 0, "nothing runs until somebody asks");
    CHECK(ask(k, r) == Kext::kBOARD_EC_READY, "a board from the list");
    CHECK(!strcmp(r[0].name, "AIO Pump") && r[0].unit == AsusEC::kRPM && r[0].status == 0 && r[0].ageMs == UINT32_MAX,
          "the first answer has the names and no value");
    CHECK(gEC.accesses == 0, "asking never waits for the controller");
    run(k, 1000);
    ask(k, r);
    CHECK(r[0].value == 2860 && r[0].status == 1 && r[0].ageMs > 900 && r[0].ageMs < 1100, "pump %d, status %u, %u ms old",
          r[0].value, r[0].status, r[0].ageMs);
    CHECK(r[2].value == 47 && !strcmp(r[2].name, "VRM") && r[2].unit == AsusEC::kCELSIUS, "%s %d", r[2].name, r[2].value);
    CHECK(gEC.unlocked == 0, "%d accesses without the global lock", gEC.unlocked);

    // However often it is asked, the controller is read once in 2 s.
    int passes = 0;
    for (int i = 0; i < 1000; i++) { ask(k, r); passes += run(k, 10); }
    CHECK(passes >= 4 && passes <= 6, "%d passes in 10 s of 100 calls a second", passes);

    // It stops by itself, and an old value is not handed out later.
    passes = run(k, 60000);
    CHECK(passes <= 6 && !k->boardECTimer->due, "%d passes after the last call", passes);
    ask(k, r);
    CHECK(r[0].status == 0 && r[0].value == 0 && r[0].ageMs > 40000, "a reading of a minute ago is none");
    CHECK(run(k, 500) == 1, "the call started it again");
    ask(k, r);
    CHECK(r[0].value == 2860 && r[0].status == 1, "and it reads");
    k->releaseBoardEC();
    k->release();
}

static void testSleep() {
    Kext *k = board("ROG CROSSHAIR VII HERO");
    Kext::BoardECReading r[AsusEC::kCOUNT];
    ask(k, r); run(k, 1000); ask(k, r);
    CHECK(r[0].status == 1, "reads before the sleep");
    k->suspendBoardEC();
    gEC.forgetHistory();
    CHECK(ask(k, r) == Kext::kBOARD_EC_READY && r[0].status == 0, "nothing from before the sleep");
    CHECK(run(k, 60000) == 0 && gEC.accesses == 0, "nothing runs while asleep, asked or not");
    k->resumeBoardEC();
    CHECK(run(k, 60000) == 0, "nor after it by itself");
    ask(k, r); run(k, 1000); ask(k, r);
    CHECK(r[0].value == 2860 && r[0].status == 1, "reads after the wake");
    k->suspendBoardEC();
    k->suspendBoardEC();
    k->releaseBoardEC();
    k->releaseBoardEC();
    CHECK(ask(k, r) == Kext::kBOARD_EC_READY && r[0].status == 0, "a client that outlives stop()");
    k->release();
}

static void testStaysOff() {
    Kext::BoardECReading r[AsusEC::kCOUNT];
    for (const char *name : { "PRIME X470-PRO", "ROG CROSSHAIR VII HERO (WI-FI)", "Unknown Platform" }) {
        Kext *k = board(name);
        CHECK(!k->boardECLock && !k->boardECLoop && !k->boardECTimer, "%s: nothing is created", name);
        CHECK(ask(k, r) == Kext::kBOARD_EC_NONE, "%s: not in the list", name);
        k->suspendBoardEC(); k->resumeBoardEC(); k->releaseBoardEC();
        CHECK(gEC.accesses == 0, "%s: nothing is touched", name);
        k->release();
    }
    gBootArgs = "-amdnoec";
    Kext *k = board("ROG CROSSHAIR VII HERO");
    CHECK(ask(k, r) == Kext::kBOARD_EC_SWITCHED_OFF && !k->boardECLoop && gEC.accesses == 0, "-amdnoec");
    k->release();
    gBootArgs.clear();

    k = board("ROG CROSSHAIR VII HERO", false);
    ask(k, r); run(k, 1000);
    CHECK(ask(k, r) == Kext::kBOARD_EC_NOT_FOUND && gEC.accesses == 0, "a firmware without UPEC");
    CHECK(run(k, 60000) == 0 && gLog.size() == 2, "is asked once and logged once");
    k->releaseBoardEC();
    k->release();
}

static void testOthers() {
    Kext::BoardECReading r[AsusEC::kCOUNT];
    gAppleEC.push_back(new AppleACPIEC);
    Kext *k = board("ROG CROSSHAIR VII HERO");
    ask(k, r); run(k, 1000); ask(k, r);
    CHECK(r[0].value == 2860 && r[2].status == 0 && gEC.port[0].reads.empty(), "AppleACPIEC keeps port 0x62 to itself");
    k->releaseBoardEC();
    k->release();
    gAppleEC[0]->release(); gAppleEC.clear();

    k = board("ROG CROSSHAIR VII HERO");
    IOACPIPlatformDevice::busyFor = 5;
    ask(k, r); run(k, 1000); ask(k, r);
    CHECK(r[0].value == 2860, "the lock came free after five tries");
    IOACPIPlatformDevice::busyFor = 1 << 30;
    gEC.forgetHistory();
    const uint64_t before = gEC.nowUs;
    k->boardECPass(k->boardECTimer);
    CHECK(gEC.accesses == 0 && gEC.nowUs - before < 300000, "the lock is never free: %llu ms, no access",
          (unsigned long long)(gEC.nowUs - before) / 1000);
    IOACPIPlatformDevice::busyFor = 0;
    k->releaseBoardEC();
    k->release();

    k = board("ROG CROSSHAIR VII HERO");
    for (auto &p : gEC.port) p.hung = true;
    int passes = 0;
    for (int i = 0; i < 100; i++) { ask(k, r); passes += run(k, 1000); }
    CHECK(ask(k, r) == Kext::kBOARD_EC_SILENT && passes == 10, "a controller that hangs is given up after %d passes", passes);
    k->releaseBoardEC();
    k->release();
}

int main() {
    testDemand();
    testSleep();
    testStaysOff();
    testOthers();
    for (OSObject *o : gACPI) o->release();
    CHECK(gLive == 0, "%d objects left behind", gLive);
    printf("board controller worker: %d checks, %d failures\n", gChecks, gFailures);
    return gFailures ? 1 : 0;
}
