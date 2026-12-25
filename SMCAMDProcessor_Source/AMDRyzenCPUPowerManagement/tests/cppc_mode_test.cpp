//
//  What stays in force when the CPU does not take a CPPC mode, an EPP or a
//  perf range: the old one, on every CPU, and the status says so. And a
//  throttle or a wake whose first try fails is tried again, but not for ever.
//  run.sh cuts the driver's lines out (cppc_mode_*.inc); behind them are a CPU
//  with the CPPC registers and, below applyEPPAcpi(), a firmware channel.
//

#include <map>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

struct CPUInfo { static constexpr uint32_t MaxCpus = 64; };
struct OSData;
struct IOMemoryMap;
struct IOService;
using SInt32 = int;
static void OSIncrementAtomic(volatile SInt32 *v) { *v = *v + 1; }
struct IOLock { bool held; };
static void IOLockLock(IOLock *lock) { if (lock->held) __builtin_trap(); lock->held = true; }
static void IOLockUnlock(IOLock *lock) { if (!lock->held) __builtin_trap(); lock->held = false; }
static IOLock gLock;
__attribute__((format(printf, 1, 2))) static void IOLog(const char *, ...) {}

static constexpr float kTHERMAL_THROTTLE_TEMP_C = 95.0f, kTHERMAL_THROTTLE_CLEAR_C = 85.0f;
struct LogTemp { int whole, tenth; explicit LogTemp(float c) : whole((int)c), tenth(0) {} };

static constexpr uint32_t kCpus = 32;
static uint32_t gCpu;                   // the one a rendezvous is on
static uint32_t gBrokenFrom, gFailures; // CPUs from this one on refuse the next gFailures applies
static int gApplies;
static uint64_t gEnable[kCpus], gRequest[kCpus];
static void mp_rendezvous(void (*)(void *), void (*action)(void *), void (*)(void *), void *arg) {
    gApplies++;
    for (gCpu = 0; gCpu < kCpus; gCpu++) action(arg);
    if (gFailures) gFailures--;
}

class AMDRyzenCPUPowerManagement {
public:
    static constexpr uint32_t kMSR_AMD_CPPC_CAP1 = 0xC00102B0, kMSR_AMD_CPPC_ENABLE = 0xC00102B1, kMSR_AMD_CPPC_REQ = 0xC00102B3;
#include "cppc_declarations.inc"
    bool cppcMsrSupported {true};
    bool cppcEppSupported() const { return cppcMsrSupported || acpiCppc.supported; }
    IOLock *rendezvousLock {&gLock};
    bool applyEPPControl();
    bool applyEPPControlLocked();
    bool read_msr(uint32_t msr, uint64_t *value) {
        if (!gLock.held) __builtin_trap();
        *value = msr == kMSR_AMD_CPPC_CAP1 ? 0xE6944C19ull : msr == kMSR_AMD_CPPC_ENABLE ? gEnable[gCpu] : gRequest[gCpu];
        return true;
    }
    bool write_msr(uint32_t msr, uint64_t value) {
        if (msr == kMSR_AMD_CPPC_ENABLE) { gEnable[gCpu] = value; return true; }
        if (gFailures && gCpu >= gBrokenFrom) return false;
        gRequest[gCpu] = value;
        return true;
    }
};
using Kext = AMDRyzenCPUPowerManagement;
#include "cppc_mode.inc"

// The same through ACPI: one channel for all of them, so all or nothing.
static uint64_t gAcpiEPP;
bool Kext::applyEPPAcpi(uint8_t epp, uint8_t, uint8_t) {
    if (!gLock.held) __builtin_trap();
    gApplies++;
    if (gFailures) { gFailures--; return false; }
    gAcpiEPP = epp;
    cppcEngaged = true;
    return true;
}

void Kext::settleLateCppc() {}   // cppc_late_test.cpp

static int gChecks, gFailed;
#define CHECK(condition, ...) do { \
    gChecks++; \
    if (!(condition)) { gFailed++; printf("FAIL line %d: ", __LINE__); printf(__VA_ARGS__); printf("\n"); } \
} while (0)

static bool everywhere(uint8_t epp, uint8_t minPerf = 0x19, uint8_t maxPerf = 0xE6) {
    for (uint32_t cpu = 0; cpu < kCpus; cpu++) {
        if ((gRequest[cpu] & 0xFFFFFFFF) != (maxPerf | ((uint64_t)minPerf << 8) | ((uint64_t)epp << 24))) return false;
    }
    return true;
}
// Selector 23, as the user client answers it.
static int status(const Kext &k) { return k.cppcActiveMode && k.cppcEngaged ? k.cppcAppliedEPP : -1; }

static Kext fresh(bool msr = true) {
    memset(gEnable, 0, sizeof(gEnable));
    memset(gRequest, 0, sizeof(gRequest));
    gApplies = 0; gFailures = 0; gBrokenFrom = 0; gAcpiEPP = 0x100;
    Kext k;
    k.cppcMsrSupported = msr;
    k.acpiCppc.supported = !msr;
    return k;
}

int main() {
    for (uint32_t brokenFrom : { 0u, 1u, 17u, 31u }) {
        Kext k = fresh();
        gBrokenFrom = brokenFrom;
        CHECK(k.setCppcMode(true, 0x40) && status(k) == 0x40 && everywhere(0x40), "switched on");

        gFailures = 1;
        CHECK(!k.setCppcMode(true, 0xC0), "a refused EPP is an error");
        CHECK(k.cppcEPPValue == 0x40 && status(k) == 0x40, "the old EPP is the one in force: %d", status(k));
        CHECK(everywhere(0x40), "also on the CPUs that had taken the new one (from %u)", brokenFrom);
        CHECK(k.applyEPPControl() && everywhere(0x40), "the next wake does not bring the refused one");

        gFailures = 1;
        CHECK(!k.setCppcMode(false, 0x40), "switching it off can fail too");
        CHECK(k.cppcActiveMode && status(k) == 0x40 && everywhere(0x40), "then it is on, and the status says so");
        CHECK(k.setCppcMode(false, 0x40) && status(k) == -1 && everywhere(0), "off");
        gFailures = 1;
        CHECK(!k.setCppcMode(true, 0x80) && status(k) == -1 && everywhere(0), "and it stays off when on is refused");

        k = fresh();
        gBrokenFrom = brokenFrom;
        k.setCppcMode(true, 0x40);
        CHECK(k.setCppcPerfLimits(0x30, 0x90) && everywhere(0x40, 0x30, 0x90), "a range");
        gFailures = 1;
        CHECK(!k.setCppcPerfLimits(0x30, 0x40), "a refused range is an error");
        CHECK(k.cppcMinPerfLimit == 0x30 && k.cppcMaxPerfLimit == 0x90 && everywhere(0x40, 0x30, 0x90), "the old range stays");
        // The program that set it died: the full range is wanted whatever the CPU says.
        gFailures = 1;
        CHECK(!k.setCppcPerfLimits(0, 0) && k.cppcMinPerfLimit == 0 && k.cppcMaxPerfLimit == 0, "lifting is kept");
        for (int tick = 0; tick < Kext::kCppcRetryTicks; tick++) k.updateCppcThrottle(50);
        CHECK(everywhere(0x40), "and done by the timer");
    }

    for (bool msr : { true, false }) {
        const auto inForce = [&](uint8_t epp) { return msr ? everywhere(epp) : gAcpiEPP == epp; };
        // Too hot, and the firmware is busy at that very moment.
        Kext k = fresh(msr);
        k.setCppcMode(true, 0x40);
        int before = gApplies;
        for (int i = 0; i < 100; i++) k.updateCppcThrottle(70);
        CHECK(gApplies == before, "nothing to do, nothing sent");
        gFailures = 2;
        k.updateCppcThrottle(96);
        CHECK(k.cppcThrottled && !inForce(0xFF), "the throttle was refused");
        int ticks = 0;
        while (!inForce(0xFF) && ticks < 100) { k.updateCppcThrottle(96); ticks++; }
        CHECK(ticks == 2 * Kext::kCppcRetryTicks, "in force after %d ticks", ticks);
        before = gApplies;
        for (int i = 0; i < 100; i++) k.updateCppcThrottle(96);
        CHECK(gApplies == before, "and left alone from then on");
        k.updateCppcThrottle(90);
        CHECK(inForce(0xFF), "still throttled between the two limits");
        k.updateCppcThrottle(84);
        CHECK(!k.cppcThrottled && inForce(0x40), "back when it has cooled down");

        // A channel that never answers again is not asked for ever.
        gFailures = 1000000;
        k.updateCppcThrottle(96);
        before = gApplies;
        for (int i = 0; i < 1000; i++) k.updateCppcThrottle(96);
        CHECK(gApplies - before == Kext::kCppcRetries, "%d tries", gApplies - before);
        // The next change of state starts again.
        gFailures = 0;
        k.updateCppcThrottle(80);
        CHECK(inForce(0x40), "it answers again");

        // The post-wake tick, with the CPU as S3 leaves it.
        k.cppcEngaged = false;
        k.cppcRetriesLeft = Kext::kCppcRetries;
        memset(gRequest, 0, sizeof(gRequest));
        gAcpiEPP = 0x100;
        gFailures = 1;
        CHECK(!k.applyEPPControl() && k.cppcPending && !inForce(0x40), "the first try after the wake fails");
        for (int i = 0; i < Kext::kCppcRetryTicks; i++) k.updateCppcThrottle(50);
        CHECK(status(k) == 0x40 && inForce(0x40), "the mode from before the sleep is back");

        // Never switched on: the firmware's state is not touched.
        k = fresh(msr);
        before = gApplies;
        for (int i = 0; i < 100; i++) k.updateCppcThrottle(i % 2 ? 99 : 40);
        CHECK(gApplies == before && !k.cppcThrottled, "nothing is sent while CPPC is off");
    }

    // Linux e1737a75a580 and d2047ad9b525: the least a core may run at never
    // lifts the most it may, whatever is asked for on whatever core.
    for (uint32_t lowest = 1; lowest <= 255; lowest += 6) {
        for (uint32_t highest = lowest; highest <= 255; highest += 5) {
            for (uint32_t least = 0; least <= 255; least += 5) {
                for (uint32_t most = 0; most <= 255; most += 5) {
                    uint64_t a = 0, b = 0;
                    Kext::cppcPerfRange((uint8_t)least, (uint8_t)most, lowest, highest, a, b);
                    if (a < lowest || a > b || b > highest || (most && most >= lowest && b > most)) {
                        CHECK(false, "%u..%u on a core of %u..%u gives %llu..%llu", least, most, lowest, highest, a, b);
                    }
                }
            }
        }
    }
    gChecks++;
    printf("CPPC modes: %d checks, %d failed\n", gChecks, gFailed);
    return gFailed ? 1 : 0;
}
