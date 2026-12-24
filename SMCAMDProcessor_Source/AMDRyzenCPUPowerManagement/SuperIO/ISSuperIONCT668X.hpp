//
//  ISSuperIONCT668X.hpp
//  AMDRyzenCPUPowerManagement
//
//  Created by trulyspinach, modified by Droga (2026) on 5/17/20.
//

#ifndef ISSuperIONCT668X_hpp
#define ISSuperIONCT668X_hpp

#include <IOKit/IOLib.h>

#include <architecture/i386/pio.h>

#include "ISLPCPort.h"
#include "ISSuperIOSMCFamily.hpp"

#define CHIP_NCT6681 0xb270
#define CHIP_NCT6683 0xc730
// NCT6687D (MSI boards): Linux nct6683.c SIO_NCT6687_ID; LibreHardwareMonitor
// lists it with its revision, 0xD592. Same EC window and monitoring map as
// the NCT6683; read-only here (see fanWritesAllowed).
#define CHIP_NCT6687 0xd590
#define NCT668X_ID_MASK 0xfff0
#define NCT668X_SIO_REG_ENABLE 0x30


#define NCT668X_MAX_NUMFAN 8

#define CHIP_SIO_OPEN 0x87
#define CHIP_SIO_CLOSE 0xaa
#define CHIP_HWM_LDN 0x0b

#define CHIP_ADDR_REG_OFFSET 0x05
#define CHIP_DAT_REG_OFFSET 0x06
#define CHIP_BANK_SEL_REG 0x4E

#define EC_BANK_REG_OFFSET  0
#define EC_INDEX_REG_OFFSET 1
#define EC_DAT_REG_OFFSET  2

#define FAN_RPM_REGS(x) (0x140 + (x) * 2)
#define FAN_PWMCMD_REGS(x) (0xa28 + (x))
#define FAN_PWM_REGS(x) (0x160 + (x))

#define FAN_CFG_CTRL_REG 0xa01
#define FAN_CFG_REQ      0x80
#define FAN_CFG_DONE     0x40

class ISSuperIONCT668X : public ISSuperIOSMCFamily {


public:
    // Generic NCT668X header labels (chip maps vary by board; user can rename in GUI).
    static constexpr const char *kFAN_READABLE_STRS[] = {
        "CPU",
        "SYS_1",
        "SYS_2",
        "SYS_3",
        "SYS_4",
        "SYS_5",
        "Pump",
        "AUX",
    };
    // NCT6687D headers, in the order of its tachometers (Linux nct6687d
    // default map: CPU, pump, system fans 1-6).
    static constexpr const char *kFAN_READABLE_STRS_6687[] = {
        "CPU", "Pump", "SYS_1", "SYS_2", "SYS_3", "SYS_4", "SYS_5", "SYS_6",
    };
    // NCT6687D tachometers. Default map 0x140 + 2i; the NCT6687D-R on MSI's
    // B840/B850/X870 boards moves system fans 1-6 to 0x15E down to 0x154
    // (Linux nct6687d nct6687_fan_config_msi_alt, picked by DMI board name).
    static constexpr uint16_t kFAN_RPM_REGS_6687_ALT[NCT668X_MAX_NUMFAN] = {
        0x140, 0x142, 0x15e, 0x15c, 0x15a, 0x158, 0x156, 0x154 };
    static constexpr uint16_t kFAN_PWM_REG_6687_ALT_SYS1 = 0xe05;
    // The boards nct6687d gives the alternate map (its nct6687_msi_alt_boards,
    // AMD ones), matched as it matches DMI: the board name contains one.
    static constexpr const char *kALT_FAN_BOARDS_6687[] = {
        "PRO B840-P WIFI (MS-7E57)", "B840M GAMING PLUS WIFI6E (MS-7E77)",
        "B850 GAMING PLUS WIFI (MS-7E56)", "B850 GAMING PLUS WIFI6E (MS-7E80)",
        "B850M GAMING PLUS WIFI6E (MS-7E81)", "B850 GAMING PRO WIFI6E (MS-7E89)",
        "PRO B850-P WIFI (MS-7E56)", "PRO B850M-A WIFI (MS-7E66)", "PRO B850M-P WIFI (MS-7E71)",
        "MAG B850M MORTAR WIFI (MS-7E61)", "MAG B850 TOMAHAWK MAX WIFI (MS-7E62)",
        "MPG B850 EDGE TI WIFI (MS-7E62)", "MPG B850I EDGE TI WIFI (MS-7E79)",
        "B850MPOWER (MS-7E83)", "PRO B850-S WIFI6E (MS-7E80)",
        "X870 GAMING PLUS WIFI (MS-7E47)", "X870E GAMING PLUS WIFI (MS-7E70)",
        "MAG X870 TOMAHAWK WIFI (MS-7E51)", "PRO X870-P WIFI (MS-7E47)", "PRO X870E-P WIFI (MS-7E70)",
        "MAG X870E TOMAHAWK WIFI (MS-7E59)", "MAG X870E TOMAHAWK MAX WIFI PZ (MS-7E84)",
        "MPG X870E CARBON WIFI (MS-7E49)", "MPG X870E EDGE TI WIFI (MS-7E59)",
        "MEG X870E GODLIKE (MS-7E48)",
    };
    static bool usesAlternateFanMap6687(const char *boardName);

    // Mirror NCT67XX allowUnlock privilege gating. boardName (OpenCore
    // oem-board, or the platform's) picks the NCT6687D fan map.
    static ISSuperIONCT668X* getDevice(uint16_t *chipIntel, bool allowUnlock = true,
                                       const char *boardName = nullptr);


    ISSuperIONCT668X(int psel, uint16_t addr, uint16_t chipIntel, bool altFanMap = false);

    // false on the NCT6687D: MSI's EC takes fan commands through a request
    // handshake (and the NCT6687D-R through a curve engine) that nothing
    // here has been checked against, so its fans stay with the BIOS and
    // every PWM write is dropped. Readings are unaffected.
    bool fanWritesAllowed = true;
    bool isFanControlReadOnly() override { return !fanWritesAllowed; }

    int fanRPMs[NCT668X_MAX_NUMFAN]{};
    uint8_t fanThrottles[NCT668X_MAX_NUMFAN]{};
    uint8_t fanControlMode[NCT668X_MAX_NUMFAN]{};
    uint16_t fanPeakRPMs[NCT668X_MAX_NUMFAN]{};
    // Per-fan trust flag for the last tachometer read. False means
    // the last word was implausible (0xFFFF / torn / out of range) and
    // fanRPMs[i] holds a stale-but-good value instead.
    bool fanRPMValid[NCT668X_MAX_NUMFAN]{};

    int activeFansOnSystem = 0;

    int getNumberOfFans() override;
    const char *getReadableStringForFan(int fan) override;

    uint32_t getRPMForFan(int fan) override;
    bool getFanRPMValid(int fan) override;
    bool getFanAutoControlMode(int fan) override;
    uint8_t getFanThrottle(int fan) override;

    void updateFanRPMS() override;
    void updateFanControl() override;

    void overrideFanControl(int fan, uint8_t thr) override;
    void setDefaultFanControl(int fan) override;
    void resume() override;

    // The probe turned the EC logical device on (privileged callers);
    // resume() turns it on again if firmware switched it off on wake.
    bool ecEnableRequested = false;

    uint8_t readReg(uint16_t reg) override { return readByte(reg); }
    void writeReg(uint16_t reg, uint8_t val) override { writeByte(reg, val); }

    void updateVoltages() override;

    //
    // Analog inputs, as Linux drivers/hwmon/nct6683.c finds them: 32
    // monitoring channels, each assigned by firmware to a source through
    // MON_CFG (0x1A0 + channel, low 7 bits). Sources 0x60-0x76 are
    // voltages (VCC, VSB, AVSB, VTT, VBAT, VREF, VIN0-VIN16); the channel's
    // reading is the byte at MON (0x100 + 2 x channel), in 16 mV steps,
    // doubled for VCC, VSB, AVSB and VBAT (in_from_reg). The map is read
    // once, at probe; a channel is read only when firmware assigned it.
    //
    static constexpr int kMON_CHANNELS = 32;
    static constexpr uint16_t kMON_CFG_REG = 0x1a0;
    static constexpr uint16_t kMON_REG = 0x100;
    static constexpr uint8_t kMON_SRC_VOLTAGE_FIRST = 0x60;
    static constexpr const char *kVOLTAGE_SOURCE_NAMES[] = {
        "VCC", "VSB", "AVSB", "VTT", "VBAT", "VREF",
        "VIN0", "VIN1", "VIN2", "VIN3", "VIN4", "VIN5", "VIN6", "VIN7", "VIN8",
        "VIN9", "VIN10", "VIN11", "VIN12", "VIN13", "VIN14", "VIN15", "VIN16" };
    static constexpr int kVOLTAGE_SOURCES = 23;
    // Sources 0x01-0x18 (Linux nct6683_mon_label), in degrees Celsius.
    static constexpr const char *kTEMPERATURE_SOURCE_NAMES[] = {
        "Local", "Diode 0 (curr)", "Diode 1 (curr)", "Diode 2 (curr)",
        "Diode 0 (volt)", "Diode 1 (volt)", "Diode 2 (volt)",
        "Thermistor 14", "Thermistor 15", "Thermistor 16",
        "Thermistor 0", "Thermistor 1", "Thermistor 2", "Thermistor 3", "Thermistor 4",
        "Thermistor 5", "Thermistor 6", "Thermistor 7", "Thermistor 8", "Thermistor 9",
        "Thermistor 10", "Thermistor 11", "Thermistor 12", "Thermistor 13" };
    static constexpr int kTEMPERATURE_SOURCES = sizeof(kTEMPERATURE_SOURCE_NAMES) / sizeof(kTEMPERATURE_SOURCE_NAMES[0]);

private:
    uint8_t voltageChannel[kMAX_VOLTAGES]{};
    bool is6687 = false;
    bool altFanMap6687 = false;
    uint16_t fanRPMReg(int fan) const {
        return altFanMap6687 ? kFAN_RPM_REGS_6687_ALT[fan] : static_cast<uint16_t>(FAN_RPM_REGS(fan));
    }


    int lpcPortSel = 0;

    uint16_t chipAddr = 0;

    uint8_t readByte(uint16_t addr);
    uint16_t readWord(uint16_t addr);

    void writeByte(uint16_t addr, uint8_t val);

    static constexpr unsigned kFAN_CFG_WAIT_MS = 2;
    void writeFanCommand(int fan, uint8_t command);
};

#endif /* ISSuperIONCT668X_hpp */
