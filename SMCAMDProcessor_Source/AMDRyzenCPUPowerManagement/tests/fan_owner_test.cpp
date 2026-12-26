//
//  Whose a fan is: a manual duty and the BIOS take it off its curve (selectors
//  95 to 97), and a program that only uploads a curve (101) does not take the
//  fans another one put on it (102), so closing it gives none of them back.
//  run.sh cuts the selectors and the release out of the user client.
//

#include <initializer_list>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

struct IOLock {};
static void IOLockLock(IOLock *) {}
static void IOLockUnlock(IOLock *) {}
static void IOLog(const char *, ...) {}
using IOReturn = int;
enum { kIOReturnSuccess = 0, kIOReturnNoDevice = -1, kIOReturnNotPrivileged = -2, kIOReturnBadArgument = -3, kIOReturnUnsupported = -4 };
#define MAX_FAN_CURVES 4
static constexpr float kTHERMAL_GUARD_TEMP_C = 85.0f;
static constexpr uint8_t kTHERMAL_GUARD_PWM = 200;

struct Chip {
    int duty[6];
    Chip() { for (int &d : duty) d = -1; }              // -1: the BIOS runs it
    int getNumberOfFans() { return 6; }
    bool isFanControlReadOnly() { return false; }
    void setDefaultFanControl(int fan) { duty[fan] = -1; }
};
struct Handover {
    void forget(int) {}
    void setManualDuty(Chip &chip, int fan, uint8_t duty) { chip.duty[fan] = duty; }
};
struct Curve { uint8_t sourceSensor, hysteresis, rampRate, lut[256]; };
struct AMDRyzenCPUPowerManagement {
    static constexpr int kMAX_FANS = 16;
    IOLock lock, *superIOLock = &lock, *controlLock = &lock;
    Chip chip, *superIO = &chip;
    Handover fanHandover;
    Curve fanCurves[MAX_FAN_CURVES] {};
    int8_t fanToCurveMap[kMAX_FANS];
    const void *fanOwner[kMAX_FANS] {};
    uint64_t lastPWMAssertMs[kMAX_FANS] {};
    uint8_t lastAppliedPWM[kMAX_FANS] {};
    float PACKAGE_TEMPERATURE_perPackage[1] { 50 };
    const void *cppcLimitsOwner = nullptr, *gpuTempOwner = nullptr;
    uint8_t cppcMinPerfLimit = 0, cppcMaxPerfLimit = 0;
    float gpuTempC = 0;
    bool setCppcPerfLimits(uint8_t, uint8_t) { return true; }
    AMDRyzenCPUPowerManagement() { for (int8_t &m : fanToCurveMap) m = -1; }
};
struct Arguments {
    uint64_t scalarInput[16];
    uint32_t scalarInputCount;
    const void *structureInput;
    uint32_t structureInputSize;
};
struct AMDRyzenCPUPMUserClient {
    AMDRyzenCPUPowerManagement *fProvider;
    bool fModifiedFanControl = false;
    bool hasPrivilege(uint32_t) { return true; }
    void releaseOwnedState();
    IOReturn externalMethod(uint32_t selector, Arguments *arguments) {
        AMDRyzenCPUPowerManagement *provider = fProvider;
        switch (selector) {
#include "fan_owner_selectors.inc"
        }
        return kIOReturnSuccess;
    }
    IOReturn call(uint32_t selector, uint64_t first, uint64_t second, uint32_t count) {
        Arguments a { { first, second }, count, nullptr, 0 };
        return externalMethod(selector, &a);
    }
    IOReturn upload(uint32_t curve) {
        struct __attribute__((packed)) { uint32_t index, sensor, hysteresis, ramp; uint8_t lut[256]; } u { curve, 0, 2, 5, {} };
        Arguments a { {}, 0, &u, sizeof(u) };
        return externalMethod(101, &a);
    }
};
#include "fan_owner_release.inc"

static int gChecks, gFailed;
#define CHECK(condition, ...) do { \
    gChecks++; \
    if (!(condition)) { gFailed++; printf("FAIL line %d: ", __LINE__); printf(__VA_ARGS__); printf("\n"); } \
} while (0)

int main() {
    // A fan on a curve, and then what takes it off: only 97 is for all of them.
    struct Off { const char *name; uint32_t selector; uint64_t first, second; uint32_t count; int duty; bool all; };
    for (const Off &o : { Off { "a manual duty", 95, 1, 0x60, 2, 0x60, false }, { "back to the BIOS", 96, 1, 0, 1, -1, false },
                          { "all manual", 97, 1, 0, 1, 0xC8, true }, { "all back to the BIOS", 97, 0, 0, 1, -1, true } }) {
        AMDRyzenCPUPowerManagement kext;
        AMDRyzenCPUPMUserClient app { &kext };
        CHECK(app.upload(2) == kIOReturnSuccess && app.call(102, 1, 2, 2) == kIOReturnSuccess
              && app.call(102, 3, 2, 2) == kIOReturnSuccess, "two fans on curve 2");
        CHECK(app.call(o.selector, o.first, o.second, o.count) == kIOReturnSuccess, "%s", o.name);
        CHECK(kext.fanToCurveMap[1] == -1 && kext.chip.duty[1] == o.duty, "%s: fan 1 on curve %d at %d", o.name,
              kext.fanToCurveMap[1], kext.chip.duty[1]);
        CHECK(kext.fanToCurveMap[3] == (o.all ? -1 : 2), "%s: fan 3 on curve %d", o.name, kext.fanToCurveMap[3]);
        CHECK(kext.fanOwner[1] == &app, "%s: the fan is still this program's", o.name);
    }

    AMDRyzenCPUPowerManagement kext;
    AMDRyzenCPUPMUserClient app { &kext }, other { &kext };
    CHECK(app.upload(0) == kIOReturnSuccess && app.call(102, 0, 0, 2) == kIOReturnSuccess, "the app's fan on curve 0");
    CHECK(other.upload(0) == kIOReturnSuccess, "another program uploads the same curve");
    CHECK(kext.fanOwner[0] == &app, "the fan is still the app's");
    other.releaseOwnedState();
    CHECK(kext.fanToCurveMap[0] == 0 && kext.fanOwner[0] == &app, "the other one closes and the fan follows its curve");
    app.releaseOwnedState();
    CHECK(kext.fanToCurveMap[0] == -1 && !kext.fanOwner[0] && kext.chip.duty[0] == -1, "the app closes and the BIOS has it");

    printf("fan owner: %d checks, %d failed\n", gChecks, gFailed);
    return gFailed ? 1 : 0;
}
