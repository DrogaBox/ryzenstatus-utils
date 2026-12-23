//
//  What each family's temperature register turns into. run.sh cuts the real
//  constants and functions out of AMDGPU.cpp (generated/*.inc).
//

#include <initializer_list>
#include <stdint.h>
#include <stdio.h>

using UInt16 = uint16_t;
using UInt32 = uint32_t;
using IOReturn = int;
static constexpr IOReturn kIOReturnSuccess = 0, kIOReturnUnsupported = 1, kIOReturnBadArgument = 2;

static UInt32 gRegister;

struct AMDGPUDevice {
    enum class Family { Unknown, SouthernIslands, SeaIslands, VolcanicIslands, Vega, Raven, Navi };
    Family family;
    bool isVega20 = false;
    IOReturn ensureRMMIOMapped() { return kIOReturnSuccess; }
    UInt32 readReg32(UInt32) { return gRegister; }
    UInt32 soc15ReadReg32(UInt32) { return gRegister; }
    UInt32 readIndirectSMC(UInt32) { return gRegister; }
    IOReturn ctfTempFrom(UInt32 status, UInt16 *celsius);
    IOReturn thm10GetTemp(UInt16 *celsius);
    IOReturn getTemperature(UInt16 *celsius);
};

#include "gpu_temperature.inc"

static int gChecks, gFailures;

static void expect(AMDGPUDevice::Family family, UInt32 value, unsigned celsius, const char *what) {
    AMDGPUDevice gpu { family };
    gRegister = value;
    UInt16 got = 999;
    gChecks++;
    if (gpu.getTemperature(&got) != kIOReturnSuccess || got != celsius) {
        gFailures++;
        printf("FAIL %s: 0x%08X is %u, got %u\n", what, value, celsius, got);
    }
}

int main() {
    using Family = AMDGPUDevice::Family;
    for (Family family : { Family::Raven, Family::Navi }) {
        expect(family, (62u * 8) << 21, 62, "plain range");
        expect(family, ((62u + 49) * 8) << 21 | 0x80000, 62, "range that starts at -49");
        expect(family, (20u * 8) << 21 | 0x80000, 0, "below zero");
        expect(family, 0xFFFFFFFF, 0, "no answer");
    }
    for (Family family : { Family::SouthernIslands, Family::SeaIslands, Family::VolcanicIslands }) {
        expect(family, 71u << 9 | 0x1FF, 71, "GCN, with the highest temperature beside it");
        expect(family, 0xFFFFFFFF, 0, "GCN, no answer");
    }
    expect(Family::Vega, 83u << 9, 83, "Vega");
    expect(Family::Vega, 0xFFFFFFFF, 0, "Vega, no answer");
    printf("GPU temperature: %d checks, %d failures\n", gChecks, gFailures);
    return gFailures ? 1 : 0;
}
