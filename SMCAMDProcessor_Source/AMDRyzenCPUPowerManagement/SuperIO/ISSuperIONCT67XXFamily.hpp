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
#include "ISSuperIONCT67XXModel.hpp"

#define CHIP_NCT610XD 0xC452
#define CHIP_NCT6106D 0xC450
#define CHIP_NCT6116D 0xD280
#define CHIP_NCT6126D 0xD283
#define CHIP_NCT6122D 0xD2A0
#define CHIP_NCT6771F 0xB470
#define CHIP_NCT6775F 0xB470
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

#define NCT67XX_MAX_NUMFAN 7

#define CHIP_SIO_OPEN 0x87
#define CHIP_SIO_CLOSE 0xaa
#define CHIP_HWM_LDN 0x0b
#define CHIP_LDN_12 0x12

#define CHIP_IO_SPACE_LOCK 0x28
#define CHIP_ENABLE_REG 0x30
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
                           uint8_t presentMask = 0x7F);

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
    // or its PWM output. The probe reads the pin configuration as Linux
    // nct6775_check_fan_inputs() does; a channel marked not wired that turns
    // out to read a turning fan is set again in updateFanRPMS(), so a misread
    // configuration can never hide a real fan.
    uint8_t fanPresentMask = 0x7F;

    // Configuration registers of the pin check: global CR1A..CR2F, CRE6 of
    // the hardware monitor (LDN 0x0B), CRE0/CREB/CRED of LDN 0x12, plus the
    // logical-device enable for NCT6776.
    using NCTPinConfig = NCT67XXModel::PinConfig;
    using NCT6799PinConfig = NCT67XXModel::PinConfig;

    // Linux nct6775_check_fan_inputs() for the NCT6799D; kept as named
    // wrappers over the model's all-chip pin check.
    static uint8_t nct6799FanInputMask(const NCT6799PinConfig &c);
    static uint8_t nct6799PWMOutputMask(const NCT6799PinConfig &c);
    static NCT67XXModel::Kind nctKind(uint16_t chipIntel) {
        return NCT67XXModel::kindOf(chipIntel);
    }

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

    // Register 0x30 of the hardware monitor (its enable, and on later chips
    // the pins of three fans) as the probe found it. resume() says once when
    // the firmware brings the chip back with another value. Only with the boot
    // argument -amdsioenable does it switch on again what is missing (Linux
    // nct6775_resume() always writes the old value).
    uint8_t enableRegister = 0;
    bool enableRegisterChanged = false;
    static bool restoreEnableRegister;

    // Every method that touches the chip brackets itself with these; the bank
    // register is found and left alike.
    void beginAccess() override;
    void endAccess() override;

    uint8_t readReg(uint16_t reg) override;
    void writeReg(uint16_t reg, uint8_t val) override;

    void updateVoltages() override;

    // Analog inputs, from Linux drivers/hwmon/nct6775-core.c (register
    // addresses and scaling only). The NCT6779D-and-later table is bank 4
    // (0x480..0x48F), plus 0x470/0x471 on the NCT6799D class; the complete
    // per-chip table lives in ISSuperIONCT67XXModel.hpp.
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
    // 0xD428..0xD42F is nct6798, 0xD800..0xD807 is nct6799. The NCT6796D_ALT
    // (0xD428) and NCT6796DR (0xD42A) ids are in the NCT6798 class; the
    // NCT6701D (0xD806) is in the NCT6799 class.
    static bool isNCT6798Class(uint16_t chipIntel) { return (chipIntel & 0xFFF8) == 0xD428; }
    static bool isNCT6799Class(uint16_t chipIntel) { return (chipIntel & 0xFFF8) == 0xD800; }

    // Every chip Linux nct6775 lists has a REG_VBAT and nct6775_init_device()
    // sets bit 0: NCT6106/6116/6126 use bank 3 register 0x318, the rest 0x5D.
    static bool linuxVBATMonitor(uint16_t chipIntel) {
        return NCT67XXModel::kindOf(chipIntel) != NCT67XXModel::Kind::NONE;
    }

private:

    // Per-chip register tables selected by Linux chip class in the constructor.
    uint16_t fanRpmRegs[NCT67XX_MAX_NUMFAN]{};
    uint16_t fanPwmRegs[NCT67XX_MAX_NUMFAN]{};
    uint16_t fanModeRegs[NCT67XX_MAX_NUMFAN]{};
    const uint16_t *voltageRegs = nullptr;
    int fanCount = 0;
    uint16_t vbatCtrlRegValue = 0x05D;
    // 13-bit tachometer counts of the same inputs (LibreHardwareMonitor's
    // table for NCT6779D and later, rpm = 1350000 / count). Read once at
    // probe on an NCT6799D for the log only; the RPM registers above stay
    // the source of every reading, as in Linux nct6775 and VirtualSMC.
    static constexpr uint16_t kFAN_COUNT_REGS[] = { 0x4b0, 0x4b2, 0x4b4, 0x4b6, 0x4b8, 0x4ba, 0x4cc };



    int lpcPortSel = 0;

    uint16_t chipAddr = 0;
    NCT67XXModel::Kind chipKind = NCT67XXModel::Kind::NONE;
    // The chip is one Linux turns the VBAT monitor on for (see
    // linuxVBATMonitor), and whether this device already logged turning it
    // back on in updateVoltages().
    bool vbatMonitorWritable = false;
    bool vbatEnableLogged = false;
    // What the firmware had (see readFirmwareFanState).
    uint8_t fanDefaultControlMode[NCT67XX_MAX_NUMFAN]{};
    uint8_t fanDefaultDuty[NCT67XX_MAX_NUMFAN]{};
    void readFirmwareFanState(int fan);

    int accessDepth = 0;      // beginAccess() nesting; callers hold superIOLock
    uint8_t savedBank = 0;    // bank register found when the access began

    uint8_t readByte(uint16_t addr);
    uint16_t readWord(uint16_t addr);

    void writeByte(uint16_t addr, uint8_t val);
};

#endif /* ISSuperIONCT67XXFamily_hpp */
