//
//  The ACPI CPPC code of the kext against a model of the firmware's side: a
//  PCC channel in shared memory with a doorbell port, and one _CPC for each
//  processor. run.sh cuts the real declarations and functions out of the
//  driver's source (generated/*.inc).
//

#include <initializer_list>
#include <new>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

struct CPUInfo { static constexpr uint32_t MaxCpus = 64; };

struct OSData {
    uint8_t bytes[64];
    unsigned length;
    int references;
    static OSData *withBytes(const void *from, unsigned length) {
        static OSData data;
        if (length > sizeof(data.bytes)) return nullptr;
        memcpy(data.bytes, from, length);
        data.length = length;
        data.references = 1;
        return &data;
    }
    void release() { references--; }
};
static int gPublished;
static char gResource[64];
static OSData gRanking;
struct IOLock { bool held; };
static IOLock gLock;
struct IOService {
    static void publishResource(const char *key, OSData *value) {
        snprintf(gResource, sizeof(gResource), "%s", key);
        gRanking = *value;
        gPublished++;
        if (gLock.held) __builtin_trap();   // whoever waits for it runs in here
    }
};

static uint8_t gChannel[0x4000];
struct IOMemoryMap {
    uintptr_t address;
    uintptr_t getVirtualAddress() const { return address; }
    void release() {}
};

static int gLogLines;
static char gLastLog[256];
__attribute__((format(printf, 1, 2))) static void IOLog(const char *format, ...) {
    va_list args;
    va_start(args, format);
    vsnprintf(gLastLog, sizeof(gLastLog), format, args);
    va_end(args);
    gLogLines++;
}

static uint64_t gNow;
static uint64_t getCurrentTimeNs() { return gNow; }
static void IODelay(uint32_t us) { gNow += us * 1000ull; }

static void IOLockLock(IOLock *lock) { if (lock->held) __builtin_trap(); lock->held = true; }
static void IOLockUnlock(IOLock *lock) { if (!lock->held) __builtin_trap(); lock->held = false; }

class AMDRyzenCPUPowerManagement {
public:
#include "cppc_declarations.inc"
    uint32_t apicId_perCpu[CPUInfo::MaxCpus] {};
    uint32_t totalNumberOfLogicalCores {0};
    bool cppcMsrSupported {false};
    IOLock *rendezvousLock {&gLock};
};

// MARK: the firmware

using Kext = AMDRyzenCPUPowerManagement;
static constexpr uint32_t kStride = 0x40;   // register block of one processor in the channel

enum class Firmware { answers, refuses, silent };
static Firmware gFirmware;
static uint32_t gProcessors;
static uint8_t gHighest[64], gLowest, gNonlinear, gNominal;     // by ACPI processor
static int gReads, gWrites;

static void doorbell() {
    if (gFirmware == Firmware::silent) return;
    uint16_t command, status;
    memcpy(&command, gChannel + 4, 2);
    status = 1;
    if (gFirmware == Firmware::refuses) {
        status |= 4;
    } else if (command == 0) {
        gReads++;
        for (uint32_t cpu = 0; cpu < gProcessors; cpu++) {
            uint8_t *block = gChannel + 8 + cpu * kStride;
            block[0] = gHighest[cpu];
            block[1] = gNominal;
            block[2] = gNonlinear;
            block[3] = gLowest;
        }
    } else {
        gWrites++;
    }
    memcpy(gChannel + 6, &status, 2);
}
static uint8_t inb(uint16_t) { return 0; }
static uint16_t inw(uint16_t) { return 0; }
static uint32_t inl(uint16_t) { return 0; }
static void outb(uint16_t, uint8_t) { doorbell(); }
static void outw(uint16_t, uint16_t) { doorbell(); }
static void outl(uint16_t, uint32_t) { doorbell(); }

#include "cppc_functions.inc"

// MARK: tests

static int gChecks, gFailures;
#define CHECK(condition, ...) do { \
    gChecks++; \
    if (!(condition)) { gFailures++; printf("FAIL line %d: ", __LINE__); printf(__VA_ARGS__); printf("\n"); } \
} while (0)

static Kext *boot(uint32_t processors) {
    static Kext kext;
    kext.~AMDRyzenCPUPowerManagement();
    new (&kext) Kext();
    kext.totalNumberOfLogicalCores = processors;
    memset(gChannel, 0, sizeof(gChannel));
    gChannel[6] = 1;    // command complete: the channel is free
    gFirmware = Firmware::answers;
    gProcessors = processors;
    gLowest = 25; gNonlinear = 76; gNominal = 148;
    gReads = gWrites = gLogLines = gPublished = 0;

    static IOMemoryMap map;
    map.address = (uintptr_t)gChannel;
    auto &a = kext.acpiCppc;
    a.supported = true;
    a.cpuCount = processors;
    a.pcc[0].present = true;
    a.pcc[0].length = sizeof(gChannel);
    a.pcc[0].doorbell = { 1, 8, 0, 0, 0xB2 };
    a.pcc[0].latencyUs = 100;
    a.pcc[0].shm = &map;
    for (uint32_t cpu = 0; cpu < CPUInfo::MaxCpus; cpu++) {
        a.apicId[cpu] = Kext::kNoApicId;
        kext.apicId_perCpu[cpu] = cpu;
        if (cpu >= processors) continue;
        a.apicId[cpu] = cpu;
        for (uint32_t slot = 0; slot < Kext::kCpcUsedCount; slot++) {
            a.cpc[cpu][slot] = { true, 0, { 0x0A, 8, 0, 0, cpu * kStride + slot } };
        }
    }
    return &kext;
}

int main() {
    // Two CCDs with SMT; cores 0 and 4 are the best ones of the first CCD.
    static const uint8_t kCores[16] = { 231, 226, 221, 216, 231, 211, 206, 201, 196, 191, 186, 181, 176, 171, 166, 166 };
    const auto rankCores = [] { for (uint32_t cpu = 0; cpu < 32; cpu++) gHighest[cpu] = kCores[cpu / 2]; };

    // At boot, CPPC off: the ranking is read and nothing is changed.
    Kext *kext = boot(32);
    rankCores();
    CHECK(kext->readAcpiCapabilities(), "the read succeeds");
    CHECK(gReads == 1 && gWrites == 0, "one PCC read, no write (%d, %d)", gReads, gWrites);
    for (uint32_t cpu = 0; cpu < 64; cpu++) {
        const uint8_t expected = cpu < 32 ? kCores[cpu / 2] : 0;
        CHECK(kext->cppcHighestPerf_perCore[cpu] == expected, "CPU %u ranks %u, firmware says %u", cpu,
              kext->cppcHighestPerf_perCore[cpu], expected);
    }
    CHECK(kext->cppcCapHighest == 231 && kext->cppcCapNominal == 148 && kext->cppcCapLowestNonlinear == 76
          && kext->cppcCapLowest == 25, "the perf range is known without switching CPPC on");
    CHECK(!kext->cppcEngaged, "CPPC stays off");
    CHECK(gLogLines == 1, "one log line, not one a CPU");
    for (uint32_t cpu = 0; cpu < 32; cpu++) {
        for (uint32_t slot = Kext::kSlotDesired; slot < Kext::kCpcUsedCount; slot++) {
            CHECK(gChannel[8 + cpu * kStride + slot] == 0, "CPU %u: request register %u untouched", cpu, slot);
        }
    }

    // Switching CPPC on ranks every CPU too, and says nothing new in the log.
    CHECK(kext->applyEPPAcpi(0x80, 0, 0) && gWrites == 1 && gLogLines == 1, "EPP applied with one PCC write");
    kext = boot(32);
    rankCores();
    CHECK(kext->applyEPPAcpi(0x80, 0, 0), "EPP applied");
    for (uint32_t cpu = 0; cpu < 32; cpu++) {
        CHECK(kext->cppcHighestPerf_perCore[cpu] == kCores[cpu / 2], "CPU %u ranked by the EPP path", cpu);
        const uint8_t *block = gChannel + 8 + cpu * kStride;
        CHECK(block[Kext::kSlotMin] == 25 && block[Kext::kSlotMax] == kCores[cpu / 2] && block[Kext::kSlotEpp] == 0x80
              && block[Kext::kSlotEnable] == 1 && block[Kext::kSlotAutoSel] == 1, "CPU %u: request as before", cpu);
    }

    // A firmware may give "autonomous" and "enabled" as plain numbers instead
    // of registers (Linux b400642c5e93). There is nothing to write then, and
    // it is no failure.
    kext = boot(32);
    rankCores();
    for (uint32_t cpu = 0; cpu < 32; cpu++) {
        for (uint32_t slot : { (uint32_t)Kext::kSlotEnable, (uint32_t)Kext::kSlotAutoSel }) kext->acpiCppc.cpc[cpu][slot] = { false, 1, {} };
    }
    CHECK(kext->applyEPPAcpi(0x80, 0, 0) && gWrites == 1, "EPP applied");
    for (uint32_t cpu = 0; cpu < 32; cpu++) {
        const uint8_t *block = gChannel + 8 + cpu * kStride;
        CHECK(block[Kext::kSlotEpp] == 0x80 && block[Kext::kSlotEnable] == 0 && block[Kext::kSlotAutoSel] == 0,
              "CPU %u: the EPP, and no write for a number", cpu);
    }

    // ACPI lists the processors in another order: the APIC id decides.
    kext = boot(32);
    for (uint32_t cpu = 0; cpu < 32; cpu++) {
        const uint32_t apicId = (cpu * 5 + 3) % 32;
        kext->acpiCppc.apicId[cpu] = apicId;
        gHighest[cpu] = kCores[apicId / 2];
    }
    CHECK(kext->readAcpiCapabilities(), "the read succeeds");
    for (uint32_t cpu = 0; cpu < 32; cpu++) {
        CHECK(kext->cppcHighestPerf_perCore[cpu] == kCores[cpu / 2], "CPU %u gets its own value from another entry", cpu);
    }

    // APIC ids with a hole (12 cores: 0-11 and 16-27), and a processor ACPI
    // does not list.
    kext = boot(24);
    for (uint32_t cpu = 0; cpu < 24; cpu++) {
        kext->acpiCppc.apicId[cpu] = kext->apicId_perCpu[cpu] = cpu < 12 ? cpu : cpu + 4;
        gHighest[cpu] = (uint8_t)(200 - cpu);
    }
    kext->apicId_perCpu[23] = 99;
    CHECK(kext->readAcpiCapabilities(), "the read succeeds");
    for (uint32_t cpu = 0; cpu < 24; cpu++) {
        CHECK(kext->cppcHighestPerf_perCore[cpu] == (cpu == 23 ? 0 : 200 - cpu), "CPU %u of 24", cpu);
    }

    // ACPI gives no APIC ids: the order of the processors is all there is.
    kext = boot(32);
    rankCores();
    for (uint32_t cpu = 0; cpu < 32; cpu++) kext->acpiCppc.apicId[cpu] = Kext::kNoApicId;
    CHECK(kext->readAcpiCapabilities() && kext->cppcHighestPerf_perCore[8] == 231 && kext->cppcHighestPerf_perCore[10] == 211,
          "ranked by index");

    // The firmware refuses, or never answers: no ranking, no guess, and the
    // wait has an end.
    for (Firmware bad : { Firmware::refuses, Firmware::silent }) {
        kext = boot(32);
        rankCores();
        gFirmware = bad;
        const uint64_t start = gNow;
        CHECK(!kext->readAcpiCapabilities() && !kext->applyEPPAcpi(0x80, 0, 0), "a failed read is reported");
        CHECK(kext->cppcHighestPerf_perCore[0] == 0 && kext->cppcCapHighest == 0 && gWrites == 0, "and nothing is made up");
        CHECK(gNow - start < 45000000ull, "waits %llu us", (gNow - start) / 1000);
    }
    // The ranking goes to the rest of the kernel, once and whole.
    kext = boot(32);
    rankCores();
    kext->publishCoreRanking();
    CHECK(gPublished == 0, "nothing to publish before the read");
    kext->readAcpiCapabilities();
    kext->publishCoreRanking();
    kext->publishCoreRanking();
    CHECK(gPublished == 1 && !strcmp(gResource, "AMDRyzenCoreRanking"), "published once as %s (%d)", gResource, gPublished);
    CHECK(gRanking.length == 32, "a byte for each CPU (%u)", gRanking.length);
    for (uint32_t cpu = 0; cpu < 32; cpu++) {
        CHECK(gRanking.bytes[cpu] == kCores[cpu / 2], "CPU %u is published as %u", cpu, gRanking.bytes[cpu]);
    }
    kext = boot(32);
    rankCores();
    gHighest[31] = 0;
    CHECK(kext->readAcpiCapabilities(), "the read succeeds");
    kext->publishCoreRanking();
    CHECK(gPublished == 0, "not with a CPU missing");
    kext = boot(32);
    rankCores();
    kext->readAcpiCapabilities();
    for (uint32_t cpus : { 0u, 65u, 128u }) {
        kext->totalNumberOfLogicalCores = cpus;
        kext->publishCoreRanking();
    }
    CHECK(gPublished == 0, "not for a number of CPUs the table cannot hold");

    // The driver asks at the first tick and whenever it goes to rest, until it has the ranking.
    kext = boot(32);
    rankCores();
    gFirmware = Firmware::refuses;
    kext->settleCoreRanking();
    CHECK(gPublished == 0 && kext->cppcCapHighest == 0, "the firmware was busy at the first tick");
    gFirmware = Firmware::answers;
    kext->settleCoreRanking();
    CHECK(gPublished == 1 && gReads == 1 && gRanking.bytes[8] == 231, "read and published at the next one");
    for (int i = 0; i < 10; i++) kext->settleCoreRanking();
    CHECK(gPublished == 1 && gReads == 1, "and that was it");
    kext = boot(32);
    rankCores();
    gFirmware = Firmware::refuses;
    for (int i = 0; i < 10; i++) kext->settleCoreRanking();
    CHECK(gLogLines == 3, "three tries, not one at every rest (%d)", gLogLines);
    // EPP applied later on brings it as well, and MSR CPPC has it from the cores.
    gFirmware = Firmware::answers;
    CHECK(kext->applyEPPAcpi(0x80, 0, 0), "EPP applied");
    kext->settleCoreRanking();
    CHECK(gPublished == 1 && gReads == 1, "published without another read");
    kext = boot(32);
    kext->cppcMsrSupported = true;
    kext->settleCoreRanking();
    CHECK(gPublished == 0 && gReads == 0, "no ACPI read on MSR CPPC");
    for (uint32_t cpu = 0; cpu < 32; cpu++) kext->cppcHighestPerf_perCore[cpu] = kCores[cpu / 2];
    kext->settleCoreRanking();
    CHECK(gPublished == 1, "published from the cores' values");

    kext = boot(32);
    kext->acpiCppc.supported = false;
    CHECK(!kext->readAcpiCapabilities() && gReads == 0, "no ACPI CPPC, no command");

    printf("CPPC ranking: %d checks, %d failures\n", gChecks, gFailures);
    return gFailures ? 1 : 0;
}
