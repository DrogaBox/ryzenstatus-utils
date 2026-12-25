//
//  Selector 102, a fan onto a curve: what a program sends is 64 bits wide, and
//  a number that is not a fan or a curve must not turn into one that is.
//  run.sh cuts the selector out of the user client.
//

#include <initializer_list>
#include <stdint.h>
#include <stdio.h>

struct IOLock {};
static void IOLockLock(IOLock *) {}
static void IOLockUnlock(IOLock *) {}
using IOReturn = int;
enum { kIOReturnSuccess = 0, kIOReturnNoDevice = -1, kIOReturnNotPrivileged = -2, kIOReturnBadArgument = -3, kIOReturnUnsupported = -4 };
#define MAX_FAN_CURVES 4

struct Chip {
    int fans = 6, backToFirmware = 0;
    int getNumberOfFans() { return fans; }
    bool isFanControlReadOnly() { return false; }
    void setDefaultFanControl(int) { backToFirmware++; }
};
struct Handover { void forget(int) {} };
struct AMDRyzenCPUPowerManagement {
    static constexpr int kMAX_FANS = 16;
    IOLock lock, *superIOLock = &lock;
    Chip chip, *superIO = &chip;
    Handover fanHandover;
    int8_t fanToCurveMap[kMAX_FANS];
    const void *fanOwner[kMAX_FANS] {};
    uint64_t lastPWMAssertMs[kMAX_FANS] {};
    AMDRyzenCPUPowerManagement() { for (auto &m : fanToCurveMap) m = 2; }
};
struct Arguments { uint64_t scalarInput[16]; uint32_t scalarInputCount; };
struct Client {
    AMDRyzenCPUPowerManagement *provider;
    bool fModifiedFanControl = false;
    bool hasPrivilege(uint32_t) { return true; }
    IOReturn externalMethod(uint32_t selector, Arguments *arguments) {
        switch (selector) {
#include "fan_mapping_selector.inc"
        }
        return kIOReturnSuccess;
    }
};

static int gChecks, gFailed;
#define CHECK(condition, ...) do { \
    gChecks++; \
    if (!(condition)) { gFailed++; printf("FAIL line %d: ", __LINE__); printf(__VA_ARGS__); printf("\n"); } \
} while (0)

int main() {
    const uint64_t kAuto = (uint64_t)(int64_t)-1;     // as the app sends it
    for (uint64_t fan : { 0ULL, 5ULL })
        for (uint64_t curve : { 0ULL, 3ULL, (unsigned long long)kAuto }) {
            AMDRyzenCPUPowerManagement kext;
            Client client { &kext };
            Arguments a { { fan, curve }, 2 };
            CHECK(client.externalMethod(102, &a) == kIOReturnSuccess, "fan %llu, curve %lld", (unsigned long long)fan, (long long)curve);
            CHECK(kext.fanToCurveMap[fan] == (int8_t)curve, "fan %llu follows %d", (unsigned long long)fan, kext.fanToCurveMap[fan]);
            CHECK(kext.chip.backToFirmware == (curve == kAuto), "only Auto gives the fan back");
            CHECK(kext.fanOwner[fan] == &client && client.fModifiedFanControl, "the fan is this program's");
        }
    struct Bad { uint64_t fan, curve; };
    for (const Bad &b : { Bad { 6, 0 }, { 16, 0 }, { kAuto, 0 }, { 1ULL << 32, 0 }, { (1ULL << 32) + 3, 1 }, { 0, 4 },
                          { 0, 1ULL << 32 }, { 0, (1ULL << 40) + 1 }, { 0, 0xFFFFFFFFULL }, { 0, kAuto - 1 } }) {
        AMDRyzenCPUPowerManagement kext;
        Client client { &kext };
        Arguments a { { b.fan, b.curve }, 2 };
        CHECK(client.externalMethod(102, &a) == kIOReturnBadArgument, "fan 0x%llX curve 0x%llX is taken",
              (unsigned long long)b.fan, (unsigned long long)b.curve);
        bool same = !client.fModifiedFanControl && kext.chip.backToFirmware == 0;
        for (auto m : kext.fanToCurveMap) same &= m == 2;
        CHECK(same, "fan 0x%llX curve 0x%llX changes a fan", (unsigned long long)b.fan, (unsigned long long)b.curve);
    }
    printf("fan mapping: %d checks, %d failed\n", gChecks, gFailed);
    return gFailed ? 1 : 0;
}
