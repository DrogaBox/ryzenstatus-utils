//
//  The heat guard of the fixed frequencies (selector 51): whatever mix of
//  all-core and per-CCD values the user set, in whatever order, a hot package
//  never makes a core run faster, every CCD that can go lower does, and the
//  user's own values come back. run.sh cuts the driver's lines out; behind
//  them is an SMU that keeps one frequency a core, the last one written to it.
//  And the package power over a counter that was reset.
//

#include <initializer_list>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

struct CPUInfo { static constexpr uint32_t MaxCpus = 64; };
struct IOLock { bool held; };
static IOLock gLock;
static void IOLockLock(IOLock *lock) { if (lock->held) __builtin_trap(); lock->held = true; }
static void IOLockUnlock(IOLock *lock) { if (!lock->held) __builtin_trap(); lock->held = false; }
__attribute__((format(printf, 1, 2))) static void IOLog(const char *, ...) {}
#define HF_TEMP_SAMPLE_LEN 6
#define HF_TEMP_SAMPLE_LENREP (1.0f / 6.0f)

static uint64_t gTsc, gCounter;
static uint64_t rdtsc64() { return gTsc; }

struct AMDRyzenCPUPowerManagement {
    enum { SMU_RSP_OK = 1, kAll = 0x5C, kPerCore = 0x5D };
    static constexpr uint32_t kMSR_PKG_ENERGY_STAT = 0xC001029B;
    IOLock *controlLock = &gLock;
    struct { uint32_t ocClkAll = kAll, ocClkPerCore = kPerCore; } smuCmd;
    uint32_t smuOcModeState {1}, smuCHTCLimitCelsius {0};
    uint32_t totalNumberOfPhysicalCores {16};
    uint32_t coreSmuMask[CPUInfo::MaxCpus] {};
    bool coreMapValid {true};
    float tempSamples[HF_TEMP_SAMPLE_LEN] {}, PACKAGE_TEMPERATURE_perPackage[1] {};
    static constexpr uint8_t kOC_MAX_CCDS = 8;
    uint32_t ocFreqMHzAllCores {0}, ocFreqMHzPerCcd[kOC_MAX_CCDS] {0};
    uint8_t ocThermalHotSamples {0}, ocThermalCoolSamples {0};
    bool ocThermalThrottling {false}, ocThermalFloorLogged {false}, ocThermalNoFreqLogged {false};
    float ocThermalStartC {0.0f};
    uint32_t ocThermalMHz {0}, ocUserFreqMHzAllCores {0}, ocUserFreqMHzPerCcd[kOC_MAX_CCDS] {0};
    uint64_t lastUpdateEnergyValue {0}, pwrLastTSC {0}, xnuTSCFreq {1000};
    double uniPackagePowerW {0}, pwrEnergyUnit {1.0 / 65536};
    bool pwrEnergySeeded {false};

    // MARK: the SMU
    uint32_t running[16] {};
    int failures = 0;
    int smuSendCmd(uint32_t command, uint32_t argument) {
        if (failures) { failures--; return 0xFF; }
        for (uint32_t core = 0; core < 16; core++) {
            if (command == kAll || (argument & 0xFFF00000) == coreSmuMask[core]) running[core] = argument & 0xFFFFF;
        }
        return SMU_RSP_OK;
    }
    static int smuError(int) { return -5; }

    bool smuOcSupported() const { return true; }
    bool smuOcPerCcdSupported() const { return coreMapValid; }
    void updateCppcThrottle(float) {}
    bool read_msr(uint32_t, uint64_t *value) { *value = gCounter; return true; }

    int setOverclockFreqAllCores(uint32_t mhz);
    int setOverclockFreqPerCcd(const uint32_t *mhzByCcd, uint8_t windowLen, uint8_t startCcd);
    bool physicalCcdForIndex(uint8_t index, uint32_t &physical) const;
    void updatePackageTemp();
    void ocThermalStepLocked(float tempC, float limit);
    bool ocThermalRestoreLocked(void);
    void ocThermalForgetLocked(void);
    void ocThermalEndOnUserFreqWrite(void);
    void updatePackageEnergy();
};
using Kext = AMDRyzenCPUPowerManagement;
#include "oc_heat_constants.inc"
#include "oc_heat.inc"

static int gChecks, gFailed;
#define CHECK(condition, ...) do { \
    gChecks++; \
    if (!(condition)) { gFailed++; printf("FAIL line %d: ", __LINE__); printf(__VA_ARGS__); printf("\n"); } \
} while (0)

static void sample(Kext &k, float celsius) {
    for (float &t : k.tempSamples) t = celsius;
    k.updatePackageTemp();
}
// Selector 51.
static void user(Kext &k, int ccd, uint32_t mhz) {
    const int rc = ccd < 0 ? k.setOverclockFreqAllCores(mhz) : k.setOverclockFreqPerCcd(&mhz, 1, (uint8_t)ccd);
    if (rc == 0) k.ocThermalEndOnUserFreqWrite();
}

int main() {
    // -1 is the all-core command, 0 and 1 a CCD. The second CCD of some chips
    // is not the physical one of that number.
    struct Write { int ccd; uint32_t mhz; };
    const Write orders[][4] = {
        { { -1, 4500 } }, { { 0, 4500 } }, { { 1, 4300 } },
        { { 0, 4600 }, { 1, 4400 } },
        { { -1, 4500 }, { 0, 4700 } }, { { -1, 4500 }, { 1, 2100 } },
        { { 0, 4600 }, { 1, 4500 }, { -1, 4000 } },
        { { 1, 4700 }, { -1, 3000 }, { 0, 4200 } },
        { { 0, 4600 }, { -1, 2000 } }, { { -1, 1500 }, { 0, 4600 } },
    };
    for (uint32_t secondCcd : { 1u, 2u }) {
        for (const auto &order : orders) {
            for (int refused = 0; refused < 6; refused++) {
                Kext k;
                for (uint32_t core = 0; core < 16; core++) k.coreSmuMask[core] = ((core < 8 ? 0 : secondCcd) << 28) | ((core % 8) << 20);
                for (const Write &w : order) if (w.mhz) user(k, w.ccd, w.mhz);
                uint32_t asked[16];
                memcpy(asked, k.running, sizeof(asked));

                for (int i = 0; i < 60; i++) {
                    uint32_t before[16];
                    memcpy(before, k.running, sizeof(before));
                    if (i == 6) k.failures = refused;
                    sample(k, 96);
                    uint32_t highest = 0;
                    for (int core = 0; core < 16; core++) {
                        CHECK(k.running[core] <= before[core], "core %d went from %u to %u MHz in the heat", core, before[core], k.running[core]);
                        if (k.running[core] > highest) highest = k.running[core];
                    }
                    CHECK(!k.ocThermalThrottling || k.ocThermalMHz == highest, "selector 49 says %u, a core runs at %u", k.ocThermalMHz, highest);
                }
                for (int core = 0; core < 16; core++) {
                    CHECK(k.running[core] <= 2000, "core %d is still at %u MHz after 30 s of heat", core, k.running[core]);
                }
                k.failures = refused;
                for (int i = 0; i < 20; i++) sample(k, 60);
                CHECK(!k.ocThermalThrottling && !memcmp(asked, k.running, sizeof(asked)), "the user's frequencies are back");
            }
        }
    }

    // 65536 units are 1 J, 1000 ticks 1 s: 100 W, and a counter that starts
    // over in the middle.
    Kext k;
    const auto second = [&](uint32_t joules) { gTsc += 1000; gCounter = (uint32_t)(gCounter + joules * 65536u); k.updatePackageEnergy(); };
    gCounter = 4000000000u;
    k.updatePackageEnergy();
    for (int i = 0; i < 20; i++) {
        second(100);
        CHECK(k.uniPackagePowerW > 99.9 && k.uniPackagePowerW < 100.1, "%f W", k.uniPackagePowerW);
    }
    gCounter = 3000000000u;     // before the last reading: a reset
    second(0);
    CHECK(k.uniPackagePowerW > 99.9 && k.uniPackagePowerW < 100.1, "a reset gives no reading: %f W", k.uniPackagePowerW);
    second(100);
    CHECK(k.uniPackagePowerW > 99.9 && k.uniPackagePowerW < 100.1, "nor half of one after it: %f W", k.uniPackagePowerW);

    printf("heat guard and package power: %d checks, %d failed\n", gChecks, gFailed);
    return gFailed ? 1 : 0;
}
