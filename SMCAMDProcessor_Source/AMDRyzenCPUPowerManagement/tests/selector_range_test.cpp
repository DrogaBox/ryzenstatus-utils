//
//  Selectors 98, 99 and 101: a raw Super I/O register and a fan curve. What a
//  program sends is wider than what the kext keeps, and a number that does not
//  fit must not turn into one that does. run.sh cuts the selectors out of the
//  user client.
//

#include <initializer_list>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

struct IOLock {};
static void IOLockLock(IOLock *) {}
static void IOLockUnlock(IOLock *) {}
using IOReturn = int;
enum { kIOReturnSuccess = 0, kIOReturnNoDevice = -1, kIOReturnNotPrivileged = -2, kIOReturnBadArgument = -3 };
#define MAX_FAN_CURVES 4

struct Chip {
    int reads = 0, writes = 0;
    uint16_t reg = 0;
    uint8_t value = 0;
    int getNumberOfFans() { return 6; }
    uint8_t readReg(uint16_t r) { reads++; reg = r; return 0x5A; }
    void writeReg(uint16_t r, uint8_t v) { writes++; reg = r; value = v; }
};
struct Curve { uint8_t sourceSensor, hysteresis, rampRate, lut[256]; };
struct AMDRyzenCPUPowerManagement {
    IOLock lock, *superIOLock = &lock;
    Chip chip, *superIO = &chip;
    Curve fanCurves[MAX_FAN_CURVES] {};
    int8_t fanToCurveMap[16] {};
    const void *fanOwner[16] {};
};
struct Arguments {
    uint64_t scalarInput[16];
    uint32_t scalarInputCount;
    const void *structureInput;
    uint32_t structureInputSize;
    void *structureOutput;
    uint32_t structureOutputSize;
};
struct Client {
    AMDRyzenCPUPowerManagement *provider;
    bool fModifiedFanControl = false;
    bool hasPrivilege(uint32_t) { return true; }
    IOReturn externalMethod(uint32_t selector, Arguments *arguments) {
        switch (selector) {
#include "selector_range.inc"
        }
        return kIOReturnSuccess;
    }
};

static int gChecks, gFailed;
#define CHECK(condition, ...) do { \
    gChecks++; \
    if (!(condition)) { gFailed++; printf("FAIL line %d: ", __LINE__); printf(__VA_ARGS__); printf("\n"); } \
} while (0)

// As the app packs it.
struct __attribute__((packed)) Upload { uint32_t index, sensor, hysteresis, ramp; uint8_t lut[256]; };

int main() {
    using ull = unsigned long long;
    for (uint64_t reg : { 0ULL, 0x4B0ULL, 0xFFFFULL, 0x10000ULL, 0x104B0ULL, 1ULL << 32, (1ULL << 40) + 5, ~0ULL }) {
        const bool good = reg <= 0xFFFF;
        AMDRyzenCPUPowerManagement kext;
        Client client { &kext };
        uint64_t out = 0;
        Arguments a { { reg }, 1, nullptr, 0, &out, sizeof(out) };
        CHECK(client.externalMethod(98, &a) == (good ? kIOReturnSuccess : kIOReturnBadArgument), "read of register 0x%llX", (ull)reg);
        CHECK(kext.chip.reads == good && (!good || (kext.chip.reg == reg && out == 0x5A)), "register 0x%llX reads 0x%X", (ull)reg, kext.chip.reg);
        for (uint64_t value : { 0ULL, 0xFFULL, 0x100ULL, 0x1FFULL, 1ULL << 32, ~0ULL }) {
            const bool fits = good && value <= 0xFF;
            Arguments w { { reg, value }, 2, nullptr, 0, nullptr, 0 };
            kext.chip.writes = 0;
            CHECK(client.externalMethod(99, &w) == (fits ? kIOReturnSuccess : kIOReturnBadArgument),
                  "write of 0x%llX to 0x%llX", (ull)value, (ull)reg);
            CHECK(kext.chip.writes == fits && (!fits || (kext.chip.reg == reg && kext.chip.value == value)),
                  "0x%llX to 0x%llX writes 0x%X to 0x%X", (ull)value, (ull)reg, kext.chip.value, kext.chip.reg);
        }
    }

    const auto upload = [](AMDRyzenCPUPowerManagement &kext, uint32_t index, uint32_t sensor, uint32_t hysteresis, uint32_t ramp) {
        Client client { &kext };
        Upload u { index, sensor, hysteresis, ramp, {} };
        memset(u.lut, 77, sizeof(u.lut));
        Arguments a { {}, 0, &u, sizeof(u), nullptr, 0 };
        return client.externalMethod(101, &a);
    };
    for (uint32_t index : { 0u, 3u, 4u, 256u, 0x10000u, 0xFFFFFFFFu })
        for (uint32_t sensor : { 0u, 1u, 2u, 256u, 257u, 0xFFFFFF01u }) {
            const bool good = index < 4 && sensor < 2;
            AMDRyzenCPUPowerManagement kext;
            CHECK(upload(kext, index, sensor, 2, 5) == (good ? kIOReturnSuccess : kIOReturnBadArgument), "curve %u from sensor %u", index, sensor);
            int changed = 0;
            for (const Curve &c : kext.fanCurves) changed += c.lut[0] == 77;
            CHECK(changed == good && (!good || kext.fanCurves[index].sourceSensor == sensor), "curve %u from sensor %u: %d changed", index, sensor, changed);
        }
    // Too much is the most there is, however much it is.
    struct Limit { uint32_t sent, hysteresis, ramp; };
    for (const Limit &l : { Limit { 0, 0, 1 }, { 1, 1, 1 }, { 10, 10, 10 }, { 11, 10, 11 }, { 100, 10, 100 }, { 101, 10, 100 },
                            { 255, 10, 100 }, { 256, 10, 100 }, { 257, 10, 100 }, { 0x10003, 10, 100 }, { 0xFFFFFFFF, 10, 100 } }) {
        AMDRyzenCPUPowerManagement kext;
        CHECK(upload(kext, 1, 0, l.sent, l.sent) == kIOReturnSuccess, "%u is taken", l.sent);
        CHECK(kext.fanCurves[1].hysteresis == l.hysteresis && kext.fanCurves[1].rampRate == l.ramp, "%u becomes a hysteresis of %u and a ramp of %u",
              l.sent, kext.fanCurves[1].hysteresis, kext.fanCurves[1].rampRate);
    }
    printf("selector ranges: %d checks, %d failed\n", gChecks, gFailed);
    return gFailed ? 1 : 0;
}
