//
//  Which CPUs get their instruction counter switched on, and that nothing else
//  of the register changes. run.sh cuts reapplyPerCoreConfig() and the model
//  check out of the driver (generated/instruction_counter*.inc).
//

#include <initializer_list>
#include <map>
#include <stdint.h>
#include <stdio.h>

using SInt32 = int32_t;
enum { eax, ebx, ecx, edx };
struct CPUInfo { static constexpr uint32_t MaxCpus = 64; };
static constexpr uint32_t kMSR_HWCR = 0xC0010015, kMSR_AMD_CPPC_CAP1 = 0xC00102B0, kMSR_MPERF = 0xE7, kMSR_APERF = 0xE8,
    kMSR_PERF_IRPC = 0xC00000E9, kMSR_CSTATE_ADDR = 0xC0010073;

static std::map<uint32_t, uint64_t> gMSR;

static void OSIncrementAtomic(volatile SInt32 *value) { *value = *value + 1; }
static void mp_rendezvous_no_intrs(void (*handler)(void *), void *arg) { handler(arg); }
static int cpu_number() { return 0; }
static void do_cpuid(uint32_t, uint32_t *) {}
static uint64_t rdtsc64() { return 1; }
static bool pmRyzen_cpu_is_master(uint32_t) { return true; }
static bool pmRyzen_cpu_primary_in_core(uint32_t) { return true; }
static uint32_t pmRyzen_cpu_phys_num(uint32_t cpu) { return cpu; }
static void IOLog(const char *, ...) {}

struct AMDRyzenCPUPowerManagement {
#include "instruction_counter_check.inc"
    uint8_t cpuFamily = 0, cpuModel = 0;
    int cpbRequested = -1;
    bool idleResidencySampled = true, cppcSupported = false, c6IdleActive = false;
    uint64_t cstateAddrConfig = 0;
    uint32_t cstateIoBase = 0;
    uint32_t apicId_perCpu[64] {};
    uint8_t cppcHighestPerf_perCore[64] {}, idlePercent_perCpu[64] {};
    uint64_t lastMPERFResidency_perCpu[64] {}, lastTSCResidency_perCpu[64] {}, lastInstructionDelta_perCore[64] {},
        lastAPERF_perCore[64] {}, lastMPERF_perCore[64] {}, lastCoreEnergyTSC_perCore[64] {};
    bool read_msr(uint32_t msr, uint64_t *value) { *value = gMSR[msr]; return true; }
    bool write_msr(uint32_t msr, uint64_t value) { gMSR[msr] = value; return true; }
    void readPstateDefs(bool) {}
    void decodePstateClocks(bool) {}
    void setC6Idle(bool) {}
    void reapplyPerCoreConfig();
};

#include "instruction_counter.inc"

int main() {
    struct { uint8_t family, model; bool on; const char *name; } kCpus[] = {
        { 0x17, 0x01, false, "Ryzen 1000" }, { 0x17, 0x08, false, "Ryzen 2000" }, { 0x17, 0x11, false, "Ryzen 2000G" },
        { 0x17, 0x18, false, "Ryzen 3000G" }, { 0x17, 0x20, false, "Athlon 3000" }, { 0x17, 0x31, true, "Threadripper 3000" },
        { 0x17, 0x71, true, "Ryzen 3000" }, { 0x19, 0x21, true, "Ryzen 5000" }, { 0x19, 0x61, true, "Ryzen 7000" },
        { 0x1A, 0x44, true, "Ryzen 9000" } };
    int checks = 0, failures = 0;
    for (const auto &cpu : kCpus) {
        for (uint64_t firmware : { 0x109000011ull, 0x149000011ull }) {
            gMSR[kMSR_HWCR] = firmware;
            AMDRyzenCPUPowerManagement kext;
            kext.cpuFamily = cpu.family;
            kext.cpuModel = cpu.model;
            kext.reapplyPerCoreConfig();
            const uint64_t want = cpu.on ? firmware | 1ull << 30 : firmware;
            checks++;
            if (gMSR[kMSR_HWCR] != want) {
                failures++;
                printf("FAIL %s: HWCR %llX, wanted %llX\n", cpu.name, gMSR[kMSR_HWCR], want);
            }
        }
    }
    printf("instruction counter: %d checks, %d failures\n", checks, failures);
    return failures ? 1 : 0;
}
