//
//  GPUFanSource.hpp
//  AMDRyzenCPUPowerManagement
//
//  Which GPU feeds the fan curves' GPU temperature source (selector 103's
//  fallback, gpuTempC). No kernel headers, so host tests build it directly.
//  The chosen card must be supported, must drive the display or carry fan
//  sensors, and is never a Navi 22 or Navi 24 (macOS has no driver for
//  either, and their raw thermal register is not a usable sensor here).
//
#ifndef AMDRyzenCPUPowerManagement_GPUFanSource_hpp
#define AMDRyzenCPUPowerManagement_GPUFanSource_hpp

#include <stdint.h>

namespace GPUFanSource {

struct Candidate {
    uint16_t deviceID;
    bool drivesDisplay;  // an IOFramebuffer or IOAccelerator below it
    bool hasFanSensor;   // discrete card with a usable temperature sensor
};

// Valid AMDGPUDevice ids, minus Navi 22 (0x73C0..0x73DF) and Navi 24
// (0x7420..0x7424, 0x743F, which AMDGPUDevice does not take at all).
inline bool supported(uint16_t id) {
    if (id >= 0x73C0 && id <= 0x73DF) return false;  // Navi 22
    if ((id >= 0x7420 && id <= 0x7424) || id == 0x743F) return false;  // Navi 24
    if (id >= 0x6780 && id <= 0x679F) return true;   // Tahiti
    if (id >= 0x6800 && id <= 0x681F) return true;   // Pitcairn
    if (id >= 0x6820 && id <= 0x683F) return true;   // Cape Verde
    if (id >= 0x6600 && id <= 0x663F) return true;   // Oland
    if (id >= 0x6660 && id <= 0x666F) return true;   // Hainan
    if (id >= 0x6640 && id <= 0x665F) return true;   // Bonaire
    if (id >= 0x67A0 && id <= 0x67BF) return true;   // Hawaii
    if (id >= 0x6900 && id <= 0x693F) return true;   // Topaz, Tonga
    if (id >= 0x7300 && id <= 0x730F) return true;   // Fiji
    if (id >= 0x67C0 && id <= 0x67FF) return true;   // Polaris 10/11
    if (id >= 0x6980 && id <= 0x699F) return true;   // Polaris 12
    if (id >= 0x694C && id <= 0x694F) return true;   // Vega M
    if (id >= 0x6860 && id <= 0x687F) return true;   // Vega 10
    if (id >= 0x69A0 && id <= 0x69AF) return true;   // Vega 12
    if (id >= 0x66A0 && id <= 0x66AF) return true;   // Vega 20
    if (id == 0x15D8 || id == 0x15DD || id == 0x15E7 || id == 0x1636 ||
        id == 0x1638 || id == 0x164C)
        return true;                                 // Raven family APUs
    if ((id >= 0x7310 && id <= 0x731F) ||           // Navi 10
        (id >= 0x7340 && id <= 0x734F) ||           // Navi 14
        (id >= 0x7360 && id <= 0x736F) ||           // Navi 12
        (id >= 0x73A0 && id <= 0x73BF) ||           // Navi 21
        (id >= 0x73E0 && id <= 0x73EF) || id == 0x73FF)  // Navi 23
        return true;
    return false;
}

// A card may feed the fan curve when it is supported and either drives the
// display or has fan sensors.
inline bool eligible(const Candidate &c) {
    return supported(c.deviceID) && (c.drivesDisplay || c.hasFanSensor);
}

// Index of the card that feeds the fan curve, or -1 when none qualifies.
// A card driving the display wins over a headless one; among equals the
// first in bus order wins. Navi 22/24 and unsupported cards never qualify.
inline int pick(const Candidate *list, uint32_t count) {
    if (list == nullptr) return -1;
    for (uint32_t i = 0; i < count; i++) {
        if (eligible(list[i]) && list[i].drivesDisplay) return static_cast<int>(i);
    }
    for (uint32_t i = 0; i < count; i++) {
        if (eligible(list[i])) return static_cast<int>(i);
    }
    return -1;
}

}  // namespace GPUFanSource

#endif
