//
//  ISSuperIONCT67XXModel.hpp
//  AMDRyzenCPUPowerManagement
//
//  Chip classes, register tables and pin checks transcribed from Linux
//  drivers/hwmon/nct6775-platform.c (nct6775_find, nct6775_check_fan_inputs)
//  and drivers/hwmon/nct6775-core.c (nct6775_probe, scale_in*). Plain C++ so
//  the same table can be built and tested in user space.
//

#ifndef ISSuperIONCT67XXModel_hpp
#define ISSuperIONCT67XXModel_hpp

#include <stdint.h>

namespace NCT67XXModel {

enum class Kind : uint8_t {
    NONE,
    NCT6106,
    NCT6116,
    NCT6126,
    NCT6775,
    NCT6776,
    NCT6779,
    NCT6791,
    NCT6792,
    NCT6793,
    NCT6795,
    NCT6796,
    NCT6797,
    NCT6798,
    NCT6799
};

// Linux nct6775_find(): ID masked with SIO_ID_MASK (0xFFF8), with the two
// exact IDs 0xD283/0xD284 that live inside the 0xD280 range and are NCT6126
// rather than NCT6116.
inline Kind kindOf(uint16_t chipIntel) {
    switch (chipIntel & 0xFFF8) {
        case 0xC450: return Kind::NCT6106;
        case 0xD280:
            return (chipIntel == 0xD283 || chipIntel == 0xD284)
                ? Kind::NCT6126 : Kind::NCT6116;
        case 0xD2A0: return Kind::NCT6126;
        case 0xB470: return Kind::NCT6775;
        case 0xC330: return Kind::NCT6776;
        case 0xC560: return Kind::NCT6779;
        case 0xC800: return Kind::NCT6791;
        case 0xC910: return Kind::NCT6792;
        case 0xD120: return Kind::NCT6793;
        case 0xD350: return Kind::NCT6795;
        case 0xD420: return Kind::NCT6796;
        case 0xD450: return Kind::NCT6797;
        case 0xD428: return Kind::NCT6798;
        case 0xD800: return Kind::NCT6799;
        default: return Kind::NONE;
    }
}

inline const char *kindName(Kind kind) {
    switch (kind) {
        case Kind::NCT6106: return "NCT6106D";
        case Kind::NCT6116: return "NCT6116D";
        case Kind::NCT6126: return "NCT6122D/NCT6126D";
        case Kind::NCT6775: return "NCT6775F";
        case Kind::NCT6776: return "NCT6776D/F";
        case Kind::NCT6779: return "NCT6779D";
        case Kind::NCT6791: return "NCT6791D";
        case Kind::NCT6792: return "NCT6792D";
        case Kind::NCT6793: return "NCT6793D";
        case Kind::NCT6795: return "NCT6795D";
        case Kind::NCT6796: return "NCT6796D";
        case Kind::NCT6797: return "NCT6797D";
        case Kind::NCT6798: return "NCT6798D";
        case Kind::NCT6799: return "NCT6799D";
        default: return "NCT67XX";
    }
}

enum class FanRead : uint8_t { RPM, COUNT13, COUNT16 };

// Linux core data->pwm_num is the number of controllable fan channels; the
// driver keeps one slot per channel. 6775 and 6776 have extra tachometer
// inputs without a PWM output, not exposed by this single-array interface.
inline uint8_t fanCount(Kind kind) {
    switch (kind) {
        case Kind::NCT6106: return 3;
        case Kind::NCT6116: return 5;
        case Kind::NCT6126: return 5;
        case Kind::NCT6775: return 3;
        case Kind::NCT6776: return 3;
        case Kind::NCT6779: return 5;
        case Kind::NCT6791:
        case Kind::NCT6792:
        case Kind::NCT6793:
        case Kind::NCT6795: return 6;
        case Kind::NCT6796:
        case Kind::NCT6797:
        case Kind::NCT6798:
        case Kind::NCT6799: return 7;
        default: return 0;
    }
}

inline FanRead fanReadKind(Kind kind) {
    switch (kind) {
        case Kind::NCT6775: return FanRead::COUNT16;
        case Kind::NCT6106:
        case Kind::NCT6116:
        case Kind::NCT6126:
        case Kind::NCT6776: return FanRead::COUNT13;
        default: return FanRead::RPM;
    }
}

// Linux nct6775_find(): only NCT6791 and later have the I/O-space lock bit.
inline bool hasIoSpaceLock(Kind kind) {
    switch (kind) {
        case Kind::NCT6791:
        case Kind::NCT6792:
        case Kind::NCT6793:
        case Kind::NCT6795:
        case Kind::NCT6796:
        case Kind::NCT6797:
        case Kind::NCT6798:
        case Kind::NCT6799:
            return true;
        default:
            return false;
    }
}

// VBAT monitor control register (Linux REG_VBAT), and every recognized
// Linux part sets bit 0 in nct6775_init_device().
inline uint16_t vbatCtrlReg(Kind kind) {
    switch (kind) {
        case Kind::NCT6106:
        case Kind::NCT6116:
        case Kind::NCT6126:
            return 0x318;
        default:
            return 0x05D;
    }
}

inline uint16_t vbatCtrlReg(uint16_t chipIntel) {
    return vbatCtrlReg(kindOf(chipIntel));
}

// Linux REG_FAN tables.
inline const uint16_t *fanRpmRegs(Kind kind) {
    static constexpr uint16_t k6106[3] = { 0x20, 0x22, 0x24 };
    static constexpr uint16_t k6116[5] = { 0x20, 0x22, 0x24, 0x26, 0x28 };
    static constexpr uint16_t k6775[5] = { 0x630, 0x632, 0x634, 0x636, 0x638 };
    static constexpr uint16_t k6779[7] = { 0x4c0, 0x4c2, 0x4c4, 0x4c6, 0x4c8, 0x4ca, 0x4ce };
    switch (kind) {
        case Kind::NCT6106: return k6106;
        case Kind::NCT6116:
        case Kind::NCT6126: return k6116;
        case Kind::NCT6775:
        case Kind::NCT6776: return k6775;
        default: return k6779;
    }
}

// Linux REG_FAN_MODE tables, bits 7:4 are the control mode (0 = manual).
inline const uint16_t *fanModeRegs(Kind kind) {
    static constexpr uint16_t k6116[5] = { 0x113, 0x123, 0x133, 0x193, 0x1a3 };
    static constexpr uint16_t k6775[7] = { 0x102, 0x202, 0x302, 0x802, 0x902, 0xa02, 0xb02 };
    switch (kind) {
        case Kind::NCT6106:
        case Kind::NCT6116:
        case Kind::NCT6126: return k6116;
        default: return k6775;
    }
}

// Linux REG_PWM[0] tables (manual duty register).
inline const uint16_t *fanPwmRegs(Kind kind) {
    static constexpr uint16_t k6116[5] = { 0x119, 0x129, 0x139, 0x199, 0x1a9 };
    static constexpr uint16_t k6775[7] = { 0x109, 0x209, 0x309, 0x809, 0x909, 0xa09, 0xb09 };
    switch (kind) {
        case Kind::NCT6106:
        case Kind::NCT6116:
        case Kind::NCT6126: return k6116;
        default: return k6775;
    }
}

// Linux REG_PWM_READ tables: the duty the chip gives the fan right now. In an
// automatic mode it is not in the register above. The last two fans have one
// register for both.
inline const uint16_t *fanLivePwmRegs(Kind kind) {
    static constexpr uint16_t k6106[5] = { 0x04a, 0x04b, 0x04c, 0x0d8, 0x0d9 };
    static constexpr uint16_t k6775[7] = { 0x001, 0x003, 0x011, 0x013, 0x015, 0xa09, 0xb09 };
    switch (kind) {
        case Kind::NCT6106:
        case Kind::NCT6116:
        case Kind::NCT6126: return k6106;
        default: return k6775;
    }
}

// Linux fan_from_reg13 / fan_from_reg16 / fan_from_reg_rpm.
inline uint32_t fanRpmFromReg(Kind kind, uint16_t reg, uint8_t fanDiv) {
    switch (fanReadKind(kind)) {
        case FanRead::COUNT13:
            if ((reg & 0xff1f) == 0xff1f)
                return 0;
            reg = (uint16_t)((reg & 0x001f) | ((reg & 0xff00) >> 3));
            if (reg == 0)
                return 0;
            return 1350000u / reg;
        case FanRead::COUNT16:
            if (reg == 0 || reg == 0xffff)
                return 0;
            return 1350000u / ((uint32_t)reg << fanDiv);
        default:
            return reg;
    }
}

// Linux store_pwm_enable(): the chip keeps the low nibble and replaces bits
// 7:4 with the mode; reg_to_pwm_enable() reads bits 7:4 only (bit 7 ignored).
inline bool fanAutoMode(uint8_t modeReg) {
    return ((modeReg >> 4) & 0x07) != 0;
}

inline uint8_t manualModeValue(uint8_t modeReg) {
    return (uint8_t)(modeReg & 0x0F);
}

struct PinConfig {
    uint8_t sioEnable = 0;
    uint8_t cr1a = 0, cr1b = 0, cr1c = 0, cr1d = 0;
    uint8_t cr24 = 0, cr27 = 0;
    uint8_t cr2a = 0, cr2b = 0, cr2c = 0, cr2d = 0, cr2f = 0;
    uint8_t cre6 = 0, cre0 = 0, creb = 0, cred = 0;
};

struct PinMasks {
    uint8_t fan;
    uint8_t pwm;
};

// Linux nct6775_check_fan_inputs(), all branches. Linux numbers channels
// from 1, so fan3/pwm3 are channel 2 here. Returns has_fan and has_pwm.
inline PinMasks pinMasks(Kind kind, const PinConfig &c) {
    bool fan3 = false, fan4 = false, fan5 = false, fan6 = false, fan7 = false;
    bool pwm3 = false, pwm4 = false, pwm5 = false, pwm6 = false, pwm7 = false;

    switch (kind) {
        case Kind::NCT6775:
            fan3 = (c.cr2c & 0x40) != 0;
            pwm3 = (c.cr2c & 0x80) != 0;
            fan4 = !(c.cr2a & 0x80);
            break;
        case Kind::NCT6776: {
            const bool gpok = (c.cr27 & 0x80) != 0;
            if (c.sioEnable & 0x80)
                fan3 = gpok;
            else
                fan3 = !(c.cr24 & 0x40);
            if (c.sioEnable & 0x40)
                fan4 = gpok;
            else
                fan4 = (c.cr1c & 0x01) != 0;
            if (c.sioEnable & 0x20)
                fan5 = gpok;
            else
                fan5 = (c.cr1c & 0x02) != 0;
            pwm3 = fan3;
            break;
        }
        case Kind::NCT6106:
            fan3 = !(c.cr24 & 0x80);
            pwm3 = (c.cr24 & 0x08) != 0;
            break;
        case Kind::NCT6116:
        case Kind::NCT6126:
            fan3 = !(c.cr2b & 0x10);
            fan4 = (c.cr2b & 0x80) || (!(c.cr2f & 0x10) && (c.cr1a & 0x04));
            fan5 = (c.cr2b & 0x80) || (!(c.cr1b & 0x03) && (c.cr2a & 0x02));
            pwm3 = fan3 && (c.cr24 & 0x08);
            pwm4 = fan4;
            pwm5 = fan5;
            break;
        default: {
            const bool vsbCtlEn = (c.cr2f & 0x01) != 0;
            const bool dswEn = (c.cr2f & 0x08) != 0;
            const bool ddr4En = (c.cr2f & 0x10) != 0;
            const bool asSeq1En = (c.cr2f & 0x80) != 0;

            fan3 = !(c.cr1c & 0x20);
            fan4 = !(c.cr1c & 0x40);
            fan5 = !(c.cr1c & 0x80);
            pwm3 = !(c.cr1c & 0x01);
            pwm4 = !(c.cr1c & 0x02);
            pwm5 = !(c.cr1c & 0x04);

            switch (kind) {
                case Kind::NCT6791:
                    fan6 = (c.cr2d & 0x02) != 0;
                    pwm6 = (c.cr2d & 0x01) != 0;
                    break;
                case Kind::NCT6792:
                    fan6 = !dswEn && (c.cr2d & 0x02);
                    pwm6 = !dswEn && (c.cr2d & 0x01);
                    break;
                case Kind::NCT6793:
                    fan5 = fan5 || (c.cr1b & 0x20) || (c.creb & 0x20);
                    fan6 = (!dswEn && (c.cr2d & 0x02)) || (c.creb & 0x08);
                    pwm5 = pwm5 || (c.cr2d & 0x80)
                        || ((c.creb & 0x10) && !(c.cr2a & 0x01));
                    pwm6 = (!dswEn && (c.cr2d & 0x01)) || (c.creb & 0x04);
                    break;
                case Kind::NCT6795:
                    fan5 = fan5 || (c.cr1b & 0x20) || (c.creb & 0x20);
                    fan6 = ((c.cr2a & 0x10) && (!dswEn || (c.cred & 0x10)))
                        || (c.creb & 0x08);
                    pwm5 = pwm5 || (c.cr2d & 0x80)
                        || ((c.creb & 0x10) && !(c.cr2a & 0x01));
                    pwm6 = ((c.cr2a & 0x08) && (c.cred & 0x04))
                        || (c.creb & 0x04);
                    break;
                case Kind::NCT6796:
                    fan5 = fan5 || (c.cr1b & 0x20)
                        || ((c.cre0 & 0x08) && !(c.cr1b & 0x01))
                        || (c.creb & 0x20);
                    fan6 = ((c.cr2a & 0x10) && (!dswEn || (c.cred & 0x10)))
                        || (c.creb & 0x08);
                    fan7 = !(c.cr2b & 0x04);
                    pwm5 = pwm5 || (c.cr2d & 0x80)
                        || ((c.cre0 & 0x10) && !(c.cr1b & 0x01))
                        || ((c.creb & 0x10) && !(c.cr2a & 0x01));
                    pwm6 = ((c.cr2a & 0x08) && (c.cred & 0x04))
                        || (c.creb & 0x04);
                    pwm7 = !(c.cr1d & 0x0C);
                    break;
                case Kind::NCT6797:
                    fan5 = fan5 || (!ddr4En && (c.cr1b & 0x20))
                        || (c.creb & 0x20);
                    fan6 = (c.cr2a & 0x10) || (c.creb & 0x08);
                    fan7 = (c.cr1a & 0x02) != 0;
                    pwm5 = pwm5
                        || ((c.creb & 0x10) && !(c.cr2a & 0x01))
                        || (!ddr4En && (c.cr2d & 0x80));
                    pwm6 = (c.creb & 0x04) || (c.cred & 0x04);
                    pwm7 = (c.cr1d & 0x10) != 0;
                    break;
                case Kind::NCT6798:
                    fan6 = (!(c.cr1b & 0x01) && (c.cre0 & 0x08))
                        || (c.cr2a & 0x10) || (c.creb & 0x20);
                    fan7 = (c.cr1b & 0x20) || !(c.cr2b & 0x04)
                        || (c.creb & 0x08);
                    pwm6 = (!(c.cr1b & 0x01) && (c.cre0 & 0x10))
                        || (!(c.cred & 0x04) && (c.cr2a & 0x08))
                        || ((c.creb & 0x10) && !(c.cr2a & 0x01));
                    pwm7 = !(c.cr1d & 0x0C) || (c.cr2d & 0x80)
                        || (c.creb & 0x04);
                    break;
                case Kind::NCT6799:
                    fan4 = (c.cr1c & 0x40) != 0;
                    fan5 = (c.cr1c & 0x80) != 0;
                    fan6 = (!(c.cr1b & 0x01) && (c.cre0 & 0x08))
                        || (c.cre6 & 0x20) || (c.creb & 0x20)
                        || (!asSeq1En && (c.cr2a & 0x10));
                    fan7 = (c.cr1b & 0x20)
                        || (!vsbCtlEn && !(c.cr2b & 0x04))
                        || (c.creb & 0x08);
                    pwm6 = (!(c.cr1b & 0x01) && (c.cre0 & 0x10))
                        || (!asSeq1En && !(c.cred & 0x04) && (c.cr2a & 0x08))
                        || ((c.creb & 0x10) && !(c.cr2a & 0x01))
                        || (c.cre6 & 0x08);
                    pwm7 = (!vsbCtlEn && !(c.cr1d & 0x0C))
                        || (c.creb & 0x04) || (c.cr2d & 0x80);
                    break;
                default: // NCT6779D
                    break;
            }
            break;
        }
    }

    PinMasks out;
    out.fan = (uint8_t)(0x03 | (fan3 << 2) | (fan4 << 3) | (fan5 << 4)
                        | (fan6 << 5) | (fan7 << 6));
    out.pwm = (uint8_t)(0x03 | (pwm3 << 2) | (pwm4 << 3) | (pwm5 << 4)
                        | (pwm6 << 5) | (pwm7 << 6));
    return out;
}

inline uint8_t wiredMask(Kind kind, const PinConfig &c) {
    const PinMasks m = pinMasks(kind, c);
    const uint8_t count = fanCount(kind);
    const uint8_t all = (uint8_t)(count >= 8 ? 0xFF : ((1u << count) - 1u));
    return (uint8_t)((m.fan | m.pwm) & all);
}

// Analog inputs (Linux REG_VIN and scale_in* tables).
inline int voltageCount(Kind kind) {
    switch (kind) {
        case Kind::NCT6106:
        case Kind::NCT6116:
        case Kind::NCT6775:
        case Kind::NCT6776:
            return 9;
        case Kind::NCT6126:
            return 10;
        case Kind::NCT6799:
            return 18;
        default:
            return 15;
    }
}

inline const uint16_t *voltageRegs(Kind kind) {
    static constexpr uint16_t k6106[9] = {
        0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x07, 0x08, 0x09 };
    static constexpr uint16_t k6126[10] = {
        0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09 };
    static constexpr uint16_t k6775[9] = {
        0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x550, 0x551 };
    static constexpr uint16_t k6779[18] = {
        0x480, 0x481, 0x482, 0x483, 0x484, 0x485, 0x486, 0x487,
        0x488, 0x489, 0x48a, 0x48b, 0x48c, 0x48d, 0x48e, 0x48f,
        0x470, 0x471 };
    switch (kind) {
        case Kind::NCT6106:
        case Kind::NCT6116: return k6106;
        case Kind::NCT6126: return k6126;
        case Kind::NCT6775:
        case Kind::NCT6776: return k6775;
        default: return k6779;
    }
}

inline uint32_t voltageDoubledMask(Kind kind) {
    // scale_in: { 800, 800, 1600, 1600, 800, 800, 800, 1600, 1600, 800, ... }
    // scale_in_6126: adds in6 (1600).
    // scale_in_6798: adds in9, in10, in11 and in16 (1600).
    switch (kind) {
        case Kind::NCT6126:
            return 0x001CCu;
        case Kind::NCT6798:
        case Kind::NCT6799:
            return 0x10F8Cu;
        default:
            return 0x0018Cu;
    }
}

inline const char *voltageName(Kind kind, int index) {
    static constexpr const char *kNames18[18] = {
        "CPUVCORE", "VIN1", "AVSB", "3VCC", "VIN0", "VIN8", "VIN4", "3VSB",
        "VBAT", "VTT", "VIN5", "VIN6", "VIN2", "VIN3", "VIN7", "VIN9",
        "VHIF", "VIN10" };
    static constexpr const char *kNames6126[10] = {
        "CPUVCORE", "VIN0", "AVSB", "3VCC", "VIN1", "VIN2", "VHIF",
        "3VSB", "VBAT", "VTT" };
    if (index < 0 || index >= voltageCount(kind))
        return "";
    if (kind == Kind::NCT6126)
        return kNames6126[index];
    return kNames18[index];
}

// Temperature inputs (Linux nct6775). On the NCT6779D and later every pin has
// its own register, the reg_temp_alternate table. The older parts have three
// or six monitoring registers, and firmware picks what each one shows: the
// source register says which pin (1 SYSTIN, 2 CPUTIN, 3 AUXTIN; higher
// numbers are SMBus, PECI and chipset values, which are left out).
struct TemperatureInput {
    uint16_t reg;
    uint16_t sourceReg;     // 0: the register belongs to one pin
    const char *name;       // that pin
};

inline int temperatureInputs(Kind kind, const TemperatureInput *&inputs) {
    static constexpr TemperatureInput k6106[] = {
        { 0x010, 0x0b0, nullptr }, { 0x011, 0x0b1, nullptr }, { 0x012, 0x0b2, nullptr },
        { 0x013, 0x0b3, nullptr }, { 0x014, 0x0b4, nullptr }, { 0x015, 0x0b5, nullptr } };
    static constexpr TemperatureInput k6775[] = {
        { 0x027, 0x621, nullptr }, { 0x150, 0x622, nullptr }, { 0x250, 0x623, nullptr } };
    static constexpr TemperatureInput k6779[] = {
        { 0x490, 0, "SYSTIN" }, { 0x491, 0, "CPUTIN" },
        { 0x492, 0, "AUXTIN0" }, { 0x493, 0, "AUXTIN1" }, { 0x494, 0, "AUXTIN2" }, { 0x495, 0, "AUXTIN3" },
        { 0x496, 0, "AUXTIN4" },    // NCT6796D and later
        { 0x4a2, 0, "AUXTIN5" } };  // NCT6799D class
    inputs = nullptr;
    switch (kind) {
        case Kind::NONE: return 0;
        case Kind::NCT6106:
        case Kind::NCT6116:
        case Kind::NCT6126: inputs = k6106; return 6;
        case Kind::NCT6775:
        case Kind::NCT6776: inputs = k6775; return 3;
        case Kind::NCT6796:
        case Kind::NCT6797:
        case Kind::NCT6798: inputs = k6779; return 7;
        case Kind::NCT6799: inputs = k6779; return 8;
        default: inputs = k6779; return 6;
    }
}

} // namespace NCT67XXModel

#endif /* ISSuperIONCT67XXModel_hpp */
