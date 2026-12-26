//
//  ISSuperIONCT67XXFamily.hpp
//  AMDRyzenCPUPowerManagement
//
//  Created by trulyspinach, modified by Droga (2026) on 5/14/20.
//

#ifndef ISSuperIONCT67XXFamily_hpp
#define ISSuperIONCT67XXFamily_hpp

#include <IOKit/IOLib.h>

#include <architecture/i386/pio.h>

#include "ISLPCPort.h"
#include "ISSuperIOSMCFamily.hpp"

#define CHIP_NCT610XD 0xC452
#define CHIP_NCT6771F 0xB470
#define CHIP_NCT6776F 0xC330
#define CHIP_NCT6779D 0xC560
#define CHIP_NCT6791D 0xC803
#define CHIP_NCT6792D 0xC911
#define CHIP_NCT6792DA 0xC913
#define CHIP_NCT6793D 0xD121
#define CHIP_NCT6795D 0xD352
#define CHIP_NCT6796D 0xD423
#define CHIP_NCT6796D_ALT 0xD428
#define CHIP_NCT6796DR 0xD42A
#define CHIP_NCT6797D 0xD451
#define CHIP_NCT6798D 0xD42B
#define CHIP_NCT6799D 0xD802
#define CHIP_NCT6701D 0xD806

// Linux drivers/hwmon/nct6775-platform.c masks chip IDs with SIO_ID_MASK
// (0xFFF8) so every silicon stepping of a supported Nuvoton family probes
// cleanly instead of failing on minor revision increments.
#define CHIP_SIO_ID_MASK 0xFFF8
#define CHIP_NCT6779_BASE 0xC560
#define CHIP_NCT6791_BASE 0xC800
#define CHIP_NCT6792_BASE 0xC910
#define CHIP_NCT6793_BASE 0xD120
#define CHIP_NCT6795_BASE 0xD350
#define CHIP_NCT6796_BASE 0xD420
#define CHIP_NCT6797_BASE 0xD450
#define CHIP_NCT6798_BASE 0xD428
#define CHIP_NCT6799_BASE 0xD800

#define NCT67XX_MAX_NUMFAN 7

#define CHIP_SIO_OPEN 0x87
#define CHIP_SIO_CLOSE 0xaa
#define CHIP_HWM_LDN 0x0b
#define CHIP_LDN_12 0x12

#define CHIP_IO_SPACE_LOCK 0x28
#define CHIP_SIO_REG_ENABLE 0x30
#define CHIP_ADDR_REG_OFFSET 0x05
#define CHIP_DAT_REG_OFFSET 0x06
#define CHIP_BANK_SEL_REG 0x4E


class ISSuperIONCT67XXFamily : public ISSuperIOSMCFamily {


public:
    // The NCT6799D's seventh fan channel. SMCSuperIO names it AUXFAN4 and
    // Linux lists PECI labels only on temperature inputs ("PECI Agent"), so
    // the old "PECI" name did not belong to a fan channel at all.
    static constexpr const char *kFAN_READABLE_STRS[] = {
        "Pump",
        "CPU",
        "AUX_0",
        "AUX_1",
        "AUX_2",
        "AUX_3",
        "AUXFAN4"
    };

    static ISSuperIONCT67XXFamily* getDevice(uint16_t *chipIntel, bool allowUnlock = true);


    ISSuperIONCT67XXFamily(int psel, uint16_t addr, uint16_t chipIntel,
                           uint8_t presentMask = 0x7F,
                           uint8_t savedSioEnable = 0,
                           bool hasSioEnable = false);

    int fanRPMs[NCT67XX_MAX_NUMFAN]{};
    uint8_t fanThrottles[NCT67XX_MAX_NUMFAN]{};
    uint8_t fanControlMode[NCT67XX_MAX_NUMFAN]{};
    uint16_t fanPeakRPMs[NCT67XX_MAX_NUMFAN]{};
    // Per-fan trust flag for the last tachometer read. False means
    // the last word was implausible (0xFFFF / torn / out of range) and
    // fanRPMs[i] holds a stale-but-good value instead.
    bool fanRPMValid[NCT67XX_MAX_NUMFAN]{};

    int activeFansOnSystem = 0;

    // Bit i set: fan channel i is wired on this board, its tachometer input
    // or its PWM output. All set unless the chip can say otherwise
    // (NCT6799D, from its pin configuration at probe time); a channel marked
    // not wired that turns out to read a turning fan is set again in
    // updateFanRPMS(), so a misread configuration can never hide a real fan.
    uint8_t fanPresentMask = 0x7F;

    // The Super I/O configuration registers the NCT6799D pin check reads:
    // global CR1B..CR2F, CRE6 of the hardware monitor (LDN 0x0B), CRE0,
    // CREB and CRED of LDN 0x12.
    struct NCT6799PinConfig {
        uint8_t cr1b, cr1c, cr1d, cr2a, cr2b, cr2d, cr2f, cre6, cre0, creb, cred;
    };

    // Linux nct6775_check_fan_inputs() for the NCT6799D: which of the seven
    // tachometer inputs (has_fan) and PWM outputs (has_pwm) the board wired.
    // Channels 0 and 1 are always wired.
    static uint8_t nct6799FanInputMask(const NCT6799PinConfig &c);
    static uint8_t nct6799PWMOutputMask(const NCT6799PinConfig &c);
    // Linux nct6775_check_fan_inputs() for the NCT6798D (0xD428..0xD42F).
    static uint8_t nct6798FanInputMask(const NCT6799PinConfig &c);
    static uint8_t nct6798PWMOutputMask(const NCT6799PinConfig &c);

    int getNumberOfFans() override;
    const char *getReadableStringForFan(int fan) override;

    uint32_t getRPMForFan(int fan) override;
    bool getFanRPMValid(int fan) override;
    bool getFanAutoControlMode(int fan) override;
    uint8_t getFanThrottle(int fan) override;

    void updateFanRPMS() override;
    void updateFanControl() override;

    bool isFanPresent(int fan) override;

    void overrideFanControl(int fan, uint8_t thr) override;
    void setDefaultFanControl(int fan) override;
    void resume() override;

    // The probe cleared the hardware-monitor I/O-space lock (privileged
    // callers, NCT6791D and later); resume() clears it again if firmware
    // set it back on wake.
    bool ioSpaceUnlockRequested = false;

    uint8_t readReg(uint16_t reg) override { return readByte(reg); }
    void writeReg(uint16_t reg, uint8_t val) override { writeByte(reg, val); }

    void updateVoltages() override;
    void updateTemperatures() override;

    // Temperature registers for NCT6798D / NCT6799D (Linux nct6775-core.c).
    // 0x150 (CPUTIN) is 16-bit word-sized; the others in kNCT6798_TEMP_REGS
    // are 8-bit signed bytes. kNCT6796_TSI_TEMP_REGS are 16-bit unsigned 8.3
    // fixed-point AMD SB-TSI mirrors: (word >> 5) * 125 mC.
    static constexpr int kNCT6798_TEMP_COUNT = 8;
    static constexpr int kNCT6796_TSI_TEMP_COUNT = 2;
    static constexpr uint16_t kNCT6798_TEMP_REGS[kNCT6798_TEMP_COUNT] = {
        0x027, 0x150, 0x670, 0x672, 0x674, 0x676, 0x678, 0x67A };
    static constexpr uint16_t kNCT6798_TEMP_SOURCE_REGS[kNCT6798_TEMP_COUNT] = {
        0x621, 0x622, 0xC26, 0xC27, 0xC28, 0xC29, 0xC2A, 0xC2B };
    static constexpr uint16_t kNCT6796_TSI_TEMP_REGS[kNCT6796_TSI_TEMP_COUNT] = {
        0x409, 0x40B };
    static constexpr const char *kNCT6798_TEMP_LABELS[32] = {
        "", "SYSTIN", "CPUTIN", "AUXTIN0", "AUXTIN1", "AUXTIN2", "AUXTIN3", "AUXTIN4",
        "SMBUS0", "SMBUS1", "VirtTemp0", "VirtTemp1", "", "", "", "",
        "PECI0", "PECI1", "PCH_MAX", "PCH_CHIP", "PCH_CPU", "PCH_MCH",
        "DIMM0A", "DIMM1A", "DIMM0B", "DIMM1B", "BYTE0", "BYTE1",
        "PECI0Cal", "PECI1Cal", "", "VirtTemp2" };
    // Decode helpers (unit-testable without I/O ports).
    static bool decodeTempWord88(uint16_t word, int16_t &deciC);
    static bool decodeTempByte(uint8_t byte, int16_t &deciC);
    static bool decodeTsiTemp(uint16_t word, int16_t &deciC);

    // Analog inputs, from Linux drivers/hwmon/nct6775-core.c (register
    // addresses and scaling only): NCT6779_REG_IN, scale_in and
    // scale_in_6798. Bank 4 (0x480..0x48F), plus 0x470/0x471 on the
    // NCT6799D class. The labels are the chip's pin names, as Linux lists
    // them for the NCT6779D and later.
    static constexpr uint16_t kVOLTAGE_REGS[] = {
        0x480, 0x481, 0x482, 0x483, 0x484, 0x485, 0x486, 0x487,
        0x488, 0x489, 0x48a, 0x48b, 0x48c, 0x48d, 0x48e, 0x48f,
        0x470, 0x471 };
    static constexpr const char *kVOLTAGE_NAMES[] = {
        "CPUVCORE", "VIN1", "AVSB", "3VCC", "VIN0", "VIN8", "VIN4", "3VSB",
        "VBAT", "VTT", "VIN5", "VIN6", "VIN2", "VIN3", "VIN7", "VIN9",
        "VHIF", "VIN10" };
    // Inputs read through an internal /2 divider (16 mV steps instead of
    // 8 mV). scale_in: in2, in3, in7, in8. scale_in_6798 adds in9, in10,
    // in11 and in16.
    static constexpr uint32_t kVOLTAGE_DOUBLED_6779 = 0x0018C;
    static constexpr uint32_t kVOLTAGE_DOUBLED_6798 = 0x10F8C;
    // Bit 0 of bank 0 register 0x5D turns the VBAT monitor on (Linux
    // NCT6775_REG_VBAT). Linux sets it at load, on every chip this register
    // belongs to; this driver used to only read it, and an input the
    // firmware left off is reported as not present, so on the X670E Hero
    // the CMOS battery never showed. The probe now sets the bit when it is
    // off, and updateVoltages() sets it again if firmware clears it across
    // a sleep.
    static constexpr uint16_t kVBAT_CTRL_REG = 0x05d;
    static constexpr int kVBAT_INPUT = 8;

    // The Linux driver class of a chip id, by its SIO_ID_MASK (0xFFF8):
    // 0xD428..0xD42F is nct6798, 0xD800..0xD807 is nct6799. That puts the
    // ids this driver calls NCT6796D_ALT (0xD428) and NCT6796DR (0xD42A)
    // with the NCT6798D, and the NCT6701D (0xD806) with the NCT6799D.
    static bool isNCT6798Class(uint16_t chipIntel) { return (chipIntel & 0xFFF8) == 0xD428; }
    static bool isNCT6799Class(uint16_t chipIntel) { return (chipIntel & 0xFFF8) == 0xD800; }

    // Linux nct6775-core.c gives the NCT6776, 6779, 6791, 6792, 6793, 6795,
    // 6796, 6797, 6798 and 6799 their REG_VBAT = 0x5D and sets bit 0 in
    // nct6775_init_device(). It has no NCT6771F or NCT6701D, so those two
    // are not turned on here either.
    static bool linuxVBATMonitor(uint16_t chipIntel) {
        if (chipIntel == CHIP_NCT6701D) return false;
        switch (chipIntel & CHIP_SIO_ID_MASK) {
            case CHIP_NCT6776F:
            case CHIP_NCT6779_BASE:
            case CHIP_NCT6791_BASE:
            case CHIP_NCT6792_BASE:
            case CHIP_NCT6793_BASE:
            case CHIP_NCT6795_BASE:
            case CHIP_NCT6796_BASE:
            case CHIP_NCT6797_BASE:
            case CHIP_NCT6798_BASE:
            case CHIP_NCT6799_BASE:
                return true;
            default:
                return false;
        }
    }

private:

    static constexpr uint16_t kFAN_RPM_REGS[] = { 0x4c0, 0x4c2, 0x4c4, 0x4c6, 0x4c8, 0x4ca, 0x4ce };
    // 13-bit tachometer counts of the same inputs (LibreHardwareMonitor's
    // table for NCT6779D and later, rpm = 1350000 / count). Read once at
    // probe on an NCT6799D for the log only; the RPM registers above stay
    // the source of every reading, as in Linux nct6775 and VirtualSMC.
    static constexpr uint16_t kFAN_COUNT_REGS[] = { 0x4b0, 0x4b2, 0x4b4, 0x4b6, 0x4b8, 0x4ba, 0x4cc };
    static constexpr uint16_t kFAN_PWMCMD_REGS[] = { 0x109, 0x209, 0x309, 0x809, 0x909, 0xA09, 0xB09 };
    // Live PWM duty read-back registers (Linux nct6775-core.c NCT6775_REG_PWM_READ).
    // Channels 0-4 expose the actual duty applied in SmartFan/Auto mode.
    static constexpr uint16_t kFAN_PWMREAD_REGS[] = { 0x001, 0x003, 0x011, 0x013, 0x015, 0xA09, 0xB09 };
    static constexpr uint16_t kFAN_CTRL_MODE_REGS[] = { 0x102, 0x202, 0x302, 0x802, 0x902, 0xA02, 0xB02 };

    int lpcPortSel = 0;

    uint16_t chipAddr = 0;
    uint8_t sioRegEnable = 0;
    bool sioRegEnableSaved = false;
    bool tempSensorsSupported = false;
    // The chip is one Linux turns the VBAT monitor on for (see
    // linuxVBATMonitor), and whether this device already logged turning it
    // back on in updateVoltages().
    bool vbatMonitorWritable = false;
    bool vbatEnableLogged = false;
    uint8_t fanDefaultControlMode[NCT67XX_MAX_NUMFAN]{};

    uint8_t readByte(uint16_t addr);
    uint16_t readWord(uint16_t addr);

    void writeByte(uint16_t addr, uint8_t val);
};

#endif /* ISSuperIONCT67XXFamily_hpp */
