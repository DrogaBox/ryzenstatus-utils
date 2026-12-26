//
//  A fan curve that follows the GPU, on the driver's own evaluateFanCurves():
//  the temperature a program sends (selector 103) counts while it is recent.
//  A program that hangs keeps its connection open, so nothing else would tell
//  its last value from a live one. run.sh cuts the driver's lines out.
//

#include <initializer_list>
#include <stdint.h>
#include <stdio.h>

struct IOLock {};
static void IOLockLock(IOLock *) {}
static void IOLockUnlock(IOLock *) {}
static uint64_t gNowMs = 3600000;
static uint64_t getCurrentTimeNs() { return gNowMs * 1000000; }

#define HF_TEMP_SAMPLE_PERIOD 500
#include "fan_curve_constants.inc"

struct Handover { bool suspended() { return false; } };
struct Chip {
    int duty = -1;      // -1: the firmware's
    int turning = 0;    // at duty 0 the drivers give the duty the rotor's speed would take
    int getNumberOfFans() { return 1; }
    void updateFanControl() {}
    bool getFanAutoControlMode(int) { return duty < 0; }
    uint8_t getFanThrottle(int) { return duty < 0 ? 0 : duty == 0 ? (uint8_t)turning : (uint8_t)duty; }
    bool isFanHeld(int) { return duty >= 0; }
    uint8_t getHeldDuty(int) { return duty < 0 ? 0 : (uint8_t)duty; }
    void beginAccess() {}
    void endAccess() {}
    void overrideFanControl(int, uint8_t pwm) { duty = pwm; }
    void setDefaultFanControl(int) { duty = -1; }
};

struct AMDRyzenCPUPowerManagement {
    static constexpr int kMAX_FANS = 16;
    static constexpr uint64_t kFAN_REASSERT_MS = 5000;
    IOLock lock, *superIOLock = &lock;
    Chip chip, *superIO = &chip;
    Handover fanHandover;
    float package = 40.0f;
    FanCurveConfig fanCurves[MAX_FAN_CURVES] {};
    int8_t fanToCurveMap[kMAX_FANS] {};
    const void *fanOwner[kMAX_FANS] {};
    uint8_t lastAppliedPWM[kMAX_FANS] {};
    uint64_t lastPWMUpdateTime[kMAX_FANS] {}, lastPWMAssertMs[kMAX_FANS] {};
#include "fan_curve_gpu.inc"
    float curveSmoothedTemp[MAX_FAN_CURVES] {}, curveRawSourceTemp[MAX_FAN_CURVES] {}, lastAppliedTemp[MAX_FAN_CURVES] {};
    bool curveSmoothedSeeded[MAX_FAN_CURVES] {}, curveSmoothedValid[MAX_FAN_CURVES] {}, lastAppliedTempSeeded[MAX_FAN_CURVES] {};

    float getPackageTemp() { return package; }
    void feedFirmwareCPUTemp(float, uint64_t) {}
    void evaluateFanCurves();

    AMDRyzenCPUPowerManagement() {
        for (int i = 0; i < kMAX_FANS; i++) fanToCurveMap[i] = -1;
        for (int t = 0; t < 256; t++) fanCurves[0].lut[t] = (uint8_t)(t < 125 ? 2 * t : 250);
        fanCurves[0].sourceSensor = 1;
        fanCurves[0].hysteresis = 2;
        fanCurves[0].rampRate = 100;
        fanToCurveMap[0] = 0;
    }
    void run(uint64_t ms) {
        for (uint64_t end = gNowMs + ms; gNowMs < end; gNowMs += HF_TEMP_SAMPLE_PERIOD) evaluateFanCurves();
    }
};
#include "fan_curve.inc"

static int gChecks, gFailed;
#define CHECK(condition, ...) do { \
    gChecks++; \
    if (!(condition)) { gFailed++; printf("FAIL line %d: ", __LINE__); printf(__VA_ARGS__); printf("\n"); } \
} while (0)

int main() {
    using Kext = AMDRyzenCPUPowerManagement;
    // The app sends it every 3 s with its windows closed.
    {
        Kext k;
        for (int i = 0; i < 200; i++) { k.setGPUTemp(60.0f); k.run(3000); }
        CHECK(k.chip.duty == 120, "a live 60 C: duty %d", k.chip.duty);
        // One that comes late now and then changes nothing.
        k.setGPUTemp(60.0f);
        k.run(12000);
        CHECK(k.chip.duty == 120, "12 s without a word: duty %d", k.chip.duty);
    }
    // The app hangs with a cool GPU, then a game heats the machine.
    {
        Kext k;
        k.setGPUTemp(35.0f);
        k.run(3000);
        CHECK(k.chip.duty == 70, "a live 35 C: duty %d", k.chip.duty);
        k.package = 80.0f;
        k.run(60000);
        CHECK(k.chip.duty >= 155, "the CPU at 80 C and the app gone silent: duty %d", k.chip.duty);
        k.setGPUTemp(90.0f);
        k.run(500);
        k.package = 40.0f;
        k.setGPUTemp(90.0f);
        k.run(10000);
        CHECK(k.chip.duty >= 200, "back to the GPU's at its next word: duty %d", k.chip.duty);
    }
    // An old hot one does not hold the guard for ever either.
    {
        Kext k;
        k.setGPUTemp(110.0f);
        k.run(2000);
        CHECK(k.chip.duty >= 200, "110 C: duty %d", k.chip.duty);
        k.run(120000);
        CHECK(k.chip.duty >= 78 && k.chip.duty <= 84, "the CPU at 40 C: duty %d", k.chip.duty);
    }
    // A manual fan at duty 0 whose rotor still turns fast, and the CPU at 90 C.
    for (int turning : { 0, 250 }) {
        const int guard = turning > kTHERMAL_GUARD_PWM ? turning : kTHERMAL_GUARD_PWM;
        Kext k;
        k.fanToCurveMap[0] = -1;
        k.fanOwner[0] = &k;
        k.chip.duty = 0;
        k.chip.turning = turning;
        k.run(500);
        CHECK(k.chip.duty == 0, "manual, at 40 C: duty %d", k.chip.duty);
        k.package = 90.0f;
        k.run(500);
        CHECK(k.chip.duty == guard, "manual at 0, at 90 C, the rotor at %d: duty %d", turning, k.chip.duty);
    }
    // Never sent, and 0 ("no reading").
    for (bool sent : { false, true }) {
        Kext k;
        if (sent) k.setGPUTemp(0.0f);
        k.run(2000);
        CHECK(k.chip.duty == 80, "no GPU temperature: duty %d", k.chip.duty);
    }
    printf("fan curve on the GPU: %d checks, %d failed\n", gChecks, gFailed);
    return gFailed ? 1 : 0;
}
