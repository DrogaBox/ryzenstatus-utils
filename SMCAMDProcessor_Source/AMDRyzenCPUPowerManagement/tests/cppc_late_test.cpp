//
//  An ACPI CPPC request that gets no answer in time, and that the firmware
//  takes afterwards: the caller had its error, but the status must say what the
//  CPU runs on. run.sh cuts the driver's lines out. Behind them is a firmware
//  with a state of its own, which shares only the PCC channel with the driver
//  and can be slow.
//

#include <initializer_list>
#include <new>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

struct CPUInfo { static constexpr uint32_t MaxCpus = 64; };
struct OSData {
    static OSData *withBytes(const void *, unsigned) { return nullptr; }
    void release() {}
};
struct IOLock { bool held; };
static IOLock gLock;
static void IOLockLock(IOLock *lock) { if (lock->held) __builtin_trap(); lock->held = true; }
static void IOLockUnlock(IOLock *lock) { if (!lock->held) __builtin_trap(); lock->held = false; }
struct IOService { static void publishResource(const char *, OSData *) {} };
struct IOMemoryMap {
    uintptr_t address;
    uintptr_t getVirtualAddress() const { return address; }
    void release() {}
};
__attribute__((format(printf, 1, 2))) static void IOLog(const char *, ...) {}
using SInt32 = int;
static void OSIncrementAtomic(volatile SInt32 *v) { *v = *v + 1; }
static void mp_rendezvous(void (*)(void *), void (*)(void *), void (*)(void *), void *) { __builtin_trap(); }

static constexpr float kTHERMAL_THROTTLE_TEMP_C = 95.0f, kTHERMAL_THROTTLE_CLEAR_C = 85.0f;
struct LogTemp { int whole, tenth; explicit LogTemp(float c) : whole((int)c), tenth(0) {} };

static void firmwareRuns();
static uint64_t gNow;
static uint64_t getCurrentTimeNs() { return gNow; }
static void IODelay(uint32_t us) { gNow += us * 1000ull; firmwareRuns(); }

class AMDRyzenCPUPowerManagement {
public:
    static constexpr uint32_t kMSR_AMD_CPPC_CAP1 = 0, kMSR_AMD_CPPC_ENABLE = 0, kMSR_AMD_CPPC_REQ = 0;
#include "cppc_declarations.inc"
    uint32_t apicId_perCpu[CPUInfo::MaxCpus] {};
    uint32_t totalNumberOfLogicalCores {0};
    bool cppcMsrSupported {false};
    bool cppcEppSupported() const { return cppcMsrSupported || acpiCppc.supported; }
    IOLock *rendezvousLock {&gLock};
    bool applyEPPControl();
    bool applyEPPControlLocked();
    bool read_msr(uint32_t, uint64_t *) { return false; }
    bool write_msr(uint32_t, uint64_t) { return false; }
    void wakes() {
#include "cppc_reset.inc"
    }
};
using Kext = AMDRyzenCPUPowerManagement;

// MARK: the firmware

static constexpr uint32_t kCpus = 32, kStride = 0x20;
static constexpr uint32_t kFirst = 8;                 // registers start behind the channel's header
static constexpr uint8_t kLowest = 25, kHighest = 230;
enum class Takes { yes, refuses, ignores };           // what a write does in the end
struct Channel {
    alignas(8) uint8_t memory[0x1000];
    uint8_t state[kCpus][Kext::kCpcUsedCount];        // what the CPUs run on
    bool running;
    uint64_t doneAt;
    int reads, writes;
};
static Channel gChannel[2];
static uint32_t gChannels = 1;
static uint64_t gLateNs;                              // how long the next writes take
static int gLateWrites;                               // for this many of them
static bool gLateReads;                               // the reads as well
static Takes gTakes;
static bool gGivesBack;                               // a read brings the request registers too

static uint8_t *block(Channel &c, uint32_t cpu) { return c.memory + kFirst + cpu * kStride; }
static bool owns(uint32_t channel, uint32_t cpu) { return cpu % gChannels == channel; }
static void finish(Channel &c, uint32_t id) {
    uint16_t command, status = 1;
    memcpy(&command, c.memory + 4, 2);
    if (command == 0) {
        c.reads++;
        for (uint32_t cpu = 0; cpu < kCpus; cpu++) if (owns(id, cpu)) memcpy(block(c, cpu), c.state[cpu], gGivesBack ? Kext::kCpcUsedCount : Kext::kSlotDesired);
    } else {
        c.writes++;
        if (gTakes == Takes::refuses) status |= 4;
        for (uint32_t cpu = 0; cpu < kCpus && gTakes == Takes::yes; cpu++) {
            if (!owns(id, cpu)) continue;
            for (uint32_t slot = Kext::kSlotDesired; slot < Kext::kCpcUsedCount; slot++) c.state[cpu][slot] = block(c, cpu)[slot];
        }
    }
    memcpy(c.memory + 6, &status, 2);
    c.running = false;
}
static void firmwareRuns() {
    for (uint32_t id = 0; id < gChannels; id++) if (gChannel[id].running && gNow >= gChannel[id].doneAt) finish(gChannel[id], id);
}
static void doorbell(uint16_t port) {
    Channel &c = gChannel[port];
    if (c.running) __builtin_trap();                  // rung while the last command still runs
    uint16_t command;
    memcpy(&command, c.memory + 4, 2);
    uint64_t takes = 50000;
    if (gLateWrites > 0 && (command == 1 || gLateReads)) {
        takes = gLateNs;
        if (command == 1) gLateWrites--;
    }
    c.running = true;
    c.doneAt = gNow + takes;
}
static uint8_t inb(uint16_t) { return 0; }
static uint16_t inw(uint16_t) { return 0; }
static uint32_t inl(uint16_t) { return 0; }
static void outb(uint16_t port, uint8_t) { doorbell(port); }
static void outw(uint16_t port, uint16_t) { doorbell(port); }
static void outl(uint16_t port, uint32_t) { doorbell(port); }

#include "cppc_mode.inc"
#include "cppc_acpi.inc"

// MARK: tests

static int gChecks, gFailed;
#define CHECK(condition, ...) do { \
    gChecks++; \
    if (!(condition)) { gFailed++; printf("FAIL line %d: ", __LINE__); printf(__VA_ARGS__); printf("\n"); } \
} while (0)

static Kext *boot(uint32_t channels = 1) {
    static Kext kext;
    kext.~AMDRyzenCPUPowerManagement();
    new (&kext) Kext();
    kext.totalNumberOfLogicalCores = kCpus;
    gChannels = channels;
    gLateWrites = 0; gLateReads = false; gTakes = Takes::yes; gGivesBack = true; gLateNs = 100000000ull;
    static IOMemoryMap maps[2];
    kext.acpiCppc.supported = true;
    kext.acpiCppc.cpuCount = kCpus;
    for (uint32_t id = 0; id < channels; id++) {
        Channel &c = gChannel[id];
        memset(&c, 0, sizeof(c));
        c.memory[6] = 1;
        for (auto &s : c.state) { s[Kext::kSlotHighest] = kHighest; s[Kext::kSlotNominal] = 148; s[Kext::kSlotLowestNonlinear] = 76; s[Kext::kSlotLowest] = kLowest; }
        maps[id].address = (uintptr_t)c.memory;
        auto &p = kext.acpiCppc.pcc[id];
        p.present = true;
        p.length = sizeof(c.memory);
        p.doorbell = { 1, 8, 0, 0, id };
        p.latencyUs = 100;
        p.shm = &maps[id];
    }
    for (uint32_t cpu = 0; cpu < CPUInfo::MaxCpus; cpu++) {
        kext.acpiCppc.apicId[cpu] = Kext::kNoApicId;
        kext.apicId_perCpu[cpu] = cpu;
        for (uint32_t slot = 0; slot < Kext::kCpcUsedCount && cpu < kCpus; slot++)
            kext.acpiCppc.cpc[cpu][slot] = { true, 0, { 0x0A, 8, 0, (uint8_t)(cpu % channels), cpu * kStride + slot } };
    }
    return &kext;
}
// What the CPUs run on: the EPP, -1 without CPPC, -2 when they differ.
static int running() {
    int all = -3;
    for (uint32_t cpu = 0; cpu < kCpus; cpu++) {
        const uint8_t *s = gChannel[cpu % gChannels].state[cpu];
        const int epp = s[Kext::kSlotEnable] && s[Kext::kSlotAutoSel] ? s[Kext::kSlotEpp] : -1;
        all = all == -3 || all == epp ? epp : -2;
    }
    return all;
}
// Selector 23, as the user client answers it.
static int status(const Kext &k) { return k.cppcActiveMode && k.cppcEngaged ? k.cppcAppliedEPP : -1; }
static void tick(Kext &k, float temperature = 50) {
    IODelay(500000);
    k.updateCppcThrottle(temperature);
}
static int commands() { return gChannel[0].reads + gChannel[0].writes + gChannel[1].reads + gChannel[1].writes; }

int main() {
    // On, taken too late: the caller heard an error, but the CPU runs on it.
    for (uint32_t channels : { 1u, 2u }) {
        Kext &k = *boot(channels);
        gLateWrites = 1;
        CHECK(!k.setCppcMode(true, 0x40), "a request without an answer is an error");
        CHECK(status(k) == -1, "nothing is known to be on");
        const int before = gChannel[0].writes;
        tick(k);
        CHECK(status(k) == (channels == 1 ? running() : 0x40), "the CPU runs on %d, the status says %d", running(), status(k));
        CHECK(gChannel[0].writes == before + 1, "nothing but the late one was written");
        const int all = commands();
        for (int i = 0; i < 1000; i++) tick(k);
        CHECK(commands() == all, "and that is the end of it");
        k.updateCppcThrottle(96);
        CHECK(running() == 0xFF && status(k) == 0xFF, "the heat throttle knows of it");
        k.updateCppcThrottle(80);
        CHECK(running() == 0x40, "and lets it go (%d)", running());
        CHECK(k.setCppcMode(false, 0x40) && running() == 0 && status(k) == -1, "it can be switched off");
        CHECK(k.setCppcMode(true, 0x80) && running() == 0x80 && status(k) == 0x80, "and on again");
    }

    // It ends in an error, or nothing comes of it: off, as before. The channel
    // may still hold what was refused; that is no state.
    for (bool givesBack : { true, false }) {
        for (Takes takes : { Takes::refuses, Takes::ignores }) {
            if (takes == Takes::ignores && !givesBack) continue;   // nobody could tell
            Kext &k = *boot();
            gGivesBack = givesBack; gLateWrites = 1; gTakes = takes;
            CHECK(!k.setCppcMode(true, 0x40), "no answer");
            for (int i = 0; i < 100; i++) tick(k);
            CHECK(running() == -1 && status(k) == -1 && !k.cppcActiveMode && !k.cppcLate, "it is off and says so (%d)", status(k));
            CHECK(gChannel[0].writes == 1, "nothing more is written: %d", gChannel[0].writes);
        }
    }
    {
        Kext &k = *boot();
        gGivesBack = false; gLateWrites = 1;
        CHECK(!k.setCppcMode(true, 0x40), "no answer");
        tick(k);
        CHECK(status(k) == 0x40 && running() == 0x40, "a read that brings only the range says enough");
    }

    // With one in force the retries bring it back, as before.
    {
        Kext &k = *boot();
        CHECK(k.setCppcMode(true, 0x40), "on");
        gLateWrites = 1;
        CHECK(!k.setCppcMode(true, 0xC0) && !k.cppcLate, "no answer, and an old one to write again");
        for (int i = 0; i < 2 * Kext::kCppcRetryTicks; i++) tick(k);
        CHECK(running() == 0x40 && status(k) == 0x40 && !k.cppcPending, "the old EPP is back: %d", running());
    }

    // It takes many ticks, and the program asks again meanwhile. Until then
    // nothing but a look at the channel.
    {
        Kext &k = *boot();
        gLateWrites = 1; gLateNs = 20000000000ull;
        CHECK(!k.setCppcMode(true, 0x40) && !k.setCppcMode(true, 0x80), "no answer, twice");
        const uint64_t start = gNow;
        int ticks = 0;
        while (gChannel[0].running && ticks < 100) { tick(k); ticks++; }
        CHECK(ticks == 40 && gNow - start < 20600000000ull, "%d ticks without a wait", ticks);
        CHECK(status(k) == 0x40 && running() == 0x40, "then it is known: %d", status(k));
    }

    // Switched off while the firmware still works on it: off is the last word,
    // which for a CPU that runs on CPPC is full performance.
    for (bool again : { false, true }) {
        Kext &k = *boot();
        gLateWrites = 1; gLateNs = 2000000000ull;
        CHECK(!k.setCppcMode(true, 0x40), "no answer");
        CHECK(k.setCppcMode(false, 0x40), "off is taken");
        if (again) CHECK(!k.setCppcMode(true, 0x80), "and on once more, no answer");
        for (int i = 0; i < 4 + 2 * Kext::kCppcRetryTicks; i++) tick(k);
        CHECK(status(k) == (again ? 0x40 : -1) && k.cppcActiveMode == again, "the last word counts: %d", status(k));
        CHECK(running() == (again ? 0x40 : 0), "the CPU runs on %d", running());
        const int before = commands();
        for (int i = 0; i < 100; i++) tick(k);
        CHECK(commands() == before, "and that is the end of it");
    }

    // The channel gets slow for good: one read, and no more.
    {
        Kext &k = *boot();
        gLateWrites = 1000000; gLateReads = true;
        k.setCppcMode(true, 0x40);
        for (int i = 0; i < 100; i++) tick(k);
        const int before = commands();
        const uint64_t start = gNow;
        for (int i = 0; i < 1000; i++) tick(k);
        CHECK(commands() == before && gNow - start == 500000000000ull, "nothing more is asked (%d)", commands() - before);
    }

    // A sleep in between: the CPU wakes without CPPC, and nothing old counts.
    {
        Kext &k = *boot();
        gLateWrites = 1;
        CHECK(!k.setCppcMode(true, 0x40), "no answer");
        k.wakes();
        CHECK(!k.cppcLate && status(k) == -1, "forgotten");
    }

    // A program asks again and is served.
    {
        Kext &k = *boot();
        gLateWrites = 1; gLateNs = 1500000;
        CHECK(!k.setCppcMode(true, 0x40), "no answer");
        CHECK(k.setCppcMode(true, 0x80) && running() == 0x80 && status(k) == 0x80, "the second one waits and is taken");
        const int before = commands();
        for (int i = 0; i < 20; i++) tick(k);
        CHECK(commands() == before && status(k) == 0x80, "nothing is left to look at");
    }

    printf("late CPPC requests: %d checks, %d failed\n", gChecks, gFailed);
    return gFailed ? 1 : 0;
}
