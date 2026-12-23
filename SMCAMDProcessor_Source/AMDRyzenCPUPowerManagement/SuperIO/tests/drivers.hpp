//
//  The real Super I/O drivers, built for user space on top of the model of
//  the chip, and the state each family's firmware leaves behind.
//

#pragma once
#include "fake_chip.hpp"
#include "../ISSuperIONCT67XXFamily.cpp"
#undef CHIP_ADDR_REG_OFFSET
#undef CHIP_DAT_REG_OFFSET
#include "../ISSuperIOIT86XXEFamily.cpp"
#include "../ISSuperIONCT668X.cpp"
#include <memory>

using Chip = std::unique_ptr<ISSuperIOSMCFamily>;

static const uint16_t kNuvotonIds[] = {
    0xC452, 0xD281, 0xD283, 0xD2A3, 0xB472, 0xC333, 0xC562, 0xC803, 0xC911, 0xD121,
    0xD352, 0xD423, 0xD428, 0xD42A, 0xD42B, 0xD451, 0xD802, 0xD806 };

static void resetNuvoton(uint16_t id) {
    gChip = FakeChip();
    gChip.maker = Maker::Nuvoton;
    gChip.setId(id);
    gChip.setBase(0x0B);
    gChip.config[0xFF28] = 0x10;    // I/O-space lock, set by the firmware
    gChip.bankRegister = 0x85;      // whatever the firmware left there, bit 7 included
    gChip.monitor[0x05D] = gChip.monitor[0x318] = 0x01;     // battery monitor on
}

// The IT8665E of a ROG Crosshair VII Hero: its EC shares the chip over SMBus.
static void resetITE(uint16_t id, uint8_t mainControl, bool smbus = true) {
    gChip = FakeChip();
    gChip.maker = Maker::ITE;
    gChip.setId(id);
    gChip.setBase(0x04);
    gChip.setBase(0x07, 0x62);
    gChip.config[0x04F3] = smbus ? 0x17 : 0x11;
    gChip.bankRegister = 0x46;
    gChip.monitor[0x013] = mainControl;
    gChip.monitor[0x00C] = 0x3F;
    gChip.monitor[0x21D] = 0x1A;
}

// The EC chips (NCT6683 and family): pages instead of banks.
static void resetNuvotonEC(uint16_t id) {
    gChip = FakeChip();
    gChip.maker = Maker::NuvotonEC;
    gChip.setId(id);
    gChip.setBase(0x0B);
    gChip.config[0x0B30] = 0x01;
}

static Chip probe() {
    uint16_t id = 0;
    if (gChip.maker == Maker::ITE) return Chip(ISSuperIOIT86XXEFamily::getDevice(&id, true));
    if (gChip.maker == Maker::NuvotonEC) return Chip(ISSuperIONCT668X::getDevice(&id, true));
    return Chip(ISSuperIONCT67XXFamily::getDevice(&id, true));
}

static void sensorPass(ISSuperIOSMCFamily &chip) {
    chip.beginAccess();
    chip.updateFanRPMS();
    chip.updateFanControl();
    chip.updateVoltages();
    chip.endAccess();
}
