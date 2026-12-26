//
//  ISSuperIONCT67XXFamily.cpp
//  AMDRyzenCPUPowerManagement
//
//  Created by trulyspinach, modified by Droga (2026) on 5/14/20.
//

#include "ISSuperIONCT67XXFamily.hpp"

ISSuperIONCT67XXFamily::ISSuperIONCT67XXFamily(int psel, uint16_t addr, uint16_t chipIntel,
                                               uint8_t presentMask,
                                               uint8_t savedSioEnable,
                                               bool hasSioEnable){
    lpcPortSel = psel;
    chipAddr = addr;
    fanPresentMask = presentMask;
    sioRegEnable = savedSioEnable;
    sioRegEnableSaved = hasSioEnable;

    switch (chipIntel & CHIP_SIO_ID_MASK) {
        case CHIP_NCT6779_BASE:
            activeFansOnSystem = 5;
            break;

        case CHIP_NCT6797_BASE:
        case CHIP_NCT6798_BASE:
        case CHIP_NCT6799_BASE:
            activeFansOnSystem = 7;
            break;

        default:
            activeFansOnSystem = 6;
            break;
    }

    //backup default ctrl mode
    for (int i = 0; i < activeFansOnSystem; i++) {
        fanDefaultControlMode[i] = readByte(kFAN_CTRL_MODE_REGS[i]);
    }

    // Analog inputs: 18 on the NCT6799D class, 15 on the others (Linux
    // in_num); the scaling follows the Linux class, not this driver's name
    // for the chip.
    const bool class6799 = isNCT6799Class(chipIntel);
    const uint32_t doubled = (class6799 || isNCT6798Class(chipIntel))
        ? kVOLTAGE_DOUBLED_6798 : kVOLTAGE_DOUBLED_6779;
    voltageCount = class6799 ? 18 : 15;
    voltageStep = 800;  // 8 mV
    for (int i = 0; i < voltageCount; i++) {
        voltageNames[i] = kVOLTAGE_NAMES[i];
        voltageFlags[i] = (uint8_t)(kVOLTAGE_PRESENT | ((doubled & (1u << i)) ? kVOLTAGE_DOUBLED : 0));
    }
    vbatMonitorWritable = linuxVBATMonitor(chipIntel);
    const uint8_t vbatCtrl = readByte(kVBAT_CTRL_REG);
    if (!(vbatCtrl & 0x01) && vbatMonitorWritable) {
        // Firmware left the battery monitor off. Linux turns it on at load
        // (nct6775_init_device); do the same, with a read-modify-write that
        // only touches bit 0.
        writeByte(kVBAT_CTRL_REG, (uint8_t)(vbatCtrl | 0x01));
        IOLog("NCT67XX: VBAT monitor was off, enabled it (0x5D bit 0)\n");
    }
    IOLog("NCT67XX voltages: %d inputs, %s scaling, VBAT monitor %s\n", voltageCount,
          doubled == kVOLTAGE_DOUBLED_6798 ? "NCT6798" : "NCT6779",
          (readByte(kVBAT_CTRL_REG) & 0x01) ? "on" : "off");

    // Motherboard + SB-TSI temperature sensors (Linux nct6775-core.c).
    if (isNCT6798Class(chipIntel) || (class6799 && chipIntel != CHIP_NCT6701D)) {
        tempSensorsSupported = true;
        tempCount = kNCT6798_TEMP_COUNT + kNCT6796_TSI_TEMP_COUNT;
        static const char *const kFallbackNames[kNCT6798_TEMP_COUNT] = {
            "TEMP0", "TEMP1", "TEMP2", "TEMP3", "TEMP4", "TEMP5", "TEMP6", "TEMP7" };
        uint8_t seenSrc[kNCT6798_TEMP_COUNT] {};
        for (int i = 0; i < kNCT6798_TEMP_COUNT; i++) {
            uint8_t src = (uint8_t)(readByte(kNCT6798_TEMP_SOURCE_REGS[i]) & 0x1F);
            seenSrc[i] = src;
            bool isDup = false;
            if (src != 0) {
                for (int j = 0; j < i; j++) {
                    if (seenSrc[j] == src) { isDup = true; break; }
                }
            }
            const char *lbl = kNCT6798_TEMP_LABELS[src];
            tempNames[i] = (lbl && lbl[0] != '\0') ? lbl : kFallbackNames[i];
            tempDeciC[i] = kTEMP_DECI_INVALID;
            tempFlags[i] = isDup ? kTEMP_DUPLICATE : 0;
        }
        tempNames[kNCT6798_TEMP_COUNT + 0] = "SB-TSI0";
        tempNames[kNCT6798_TEMP_COUNT + 1] = "SB-TSI1";
        tempDeciC[kNCT6798_TEMP_COUNT + 0] = kTEMP_DECI_INVALID;
        tempDeciC[kNCT6798_TEMP_COUNT + 1] = kTEMP_DECI_INVALID;
        tempFlags[kNCT6798_TEMP_COUNT + 0] = 0;
        tempFlags[kNCT6798_TEMP_COUNT + 1] = 0;
        IOLog("NCT67XX temperatures: %d channels enabled (8 board + 2 SB-TSI)\n", tempCount);
    }

    // One line per input for a tester's log: the RPM register every reading
    // comes from, and the 13-bit count LibreHardwareMonitor reads instead.
    // A stopped fan reads 0 in the first and a saturated 0x1FFF in the
    // second; a fan turning while the RPM register says 0 would show here.
    if (isNCT6799Class(chipIntel) && chipIntel != CHIP_NCT6701D) {
        for (int i = 0; i < activeFansOnSystem; i++) {
            const uint16_t rpm = readWord(kFAN_RPM_REGS[i]);
            const uint8_t cntHi = readByte(kFAN_COUNT_REGS[i]);
            const uint8_t cntLo = readByte(static_cast<uint16_t>(kFAN_COUNT_REGS[i] + 1));
            const uint16_t count = (uint16_t)((cntHi << 5) | (cntLo & 0x1F));
            IOLog("NCT6799D fan %d (%s): %s, rpm reg %u, count 0x%04X\n",
                  i, kFAN_READABLE_STRS[i],
                  (fanPresentMask & (1u << i)) ? "wired" : "not wired",
                  rpm, count);
        }
    }
}

// Both masks are transcribed from Linux drivers/hwmon/nct6775-platform.c,
// nct6775_check_fan_inputs(): the branch shared by the NCT6779D and later
// parts, then its nct6799 case. Linux numbers the channels from 1, so its
// fan3pin is channel 2 here. On this chip CR1C bits 6 and 7 enable the
// tachometers of channels 3 and 4 when SET, the opposite of the older parts,
// while the PWM bits of CR1C keep the older polarity.
uint8_t ISSuperIONCT67XXFamily::nct6799FanInputMask(const NCT6799PinConfig &c){
    const bool vsbCtlEn = c.cr2f & 0x01;
    const bool asSeq1En = c.cr2f & 0x80;

    const bool fan3 = !(c.cr1c & 0x20);
    const bool fan4 = c.cr1c & 0x40;
    const bool fan5 = c.cr1c & 0x80;
    const bool fan6 = (!(c.cr1b & 0x01) && (c.cre0 & 0x08))
                   || (c.cre6 & 0x20)
                   || (c.creb & 0x20)
                   || (!asSeq1En && (c.cr2a & 0x10));
    const bool fan7 = (c.cr1b & 0x20)
                   || (!vsbCtlEn && !(c.cr2b & 0x04))
                   || (c.creb & 0x08);

    return (uint8_t)(0x03 | (fan3 << 2) | (fan4 << 3) | (fan5 << 4)
                     | (fan6 << 5) | (fan7 << 6));
}

uint8_t ISSuperIONCT67XXFamily::nct6799PWMOutputMask(const NCT6799PinConfig &c){
    const bool vsbCtlEn = c.cr2f & 0x01;
    const bool asSeq1En = c.cr2f & 0x80;

    const bool pwm3 = !(c.cr1c & 0x01);
    const bool pwm4 = !(c.cr1c & 0x02);
    const bool pwm5 = !(c.cr1c & 0x04);
    const bool pwm6 = (!(c.cr1b & 0x01) && (c.cre0 & 0x10))
                   || (!asSeq1En && !(c.cred & 0x04) && (c.cr2a & 0x08))
                   || ((c.creb & 0x10) && !(c.cr2a & 0x01))
                   || (c.cre6 & 0x08);
    const bool pwm7 = (!vsbCtlEn && !(c.cr1d & 0x0C))
                   || (c.creb & 0x04)
                   || (c.cr2d & 0x80);

    return (uint8_t)(0x03 | (pwm3 << 2) | (pwm4 << 3) | (pwm5 << 4)
                     | (pwm6 << 5) | (pwm7 << 6));
}

// Linux nct6775-platform.c nct6775_check_fan_inputs() case nct6798.
// Shared CR1C polarity applies to fan3..5 and pwm3..5; fan6/7 and pwm6/7
// do not gate on as_seq1_en / vsb_ctl_en / cre6 as NCT6799D does.
uint8_t ISSuperIONCT67XXFamily::nct6798FanInputMask(const NCT6799PinConfig &c){
    const bool fan3 = !(c.cr1c & 0x20);
    const bool fan4 = !(c.cr1c & 0x40);
    const bool fan5 = !(c.cr1c & 0x80);
    const bool fan6 = (!(c.cr1b & 0x01) && (c.cre0 & 0x08))
                   || (c.cr2a & 0x10)
                   || (c.creb & 0x20);
    const bool fan7 = (c.cr1b & 0x20)
                   || !(c.cr2b & 0x04)
                   || (c.creb & 0x08);
    return (uint8_t)(0x03 | (fan3 << 2) | (fan4 << 3) | (fan5 << 4)
                     | (fan6 << 5) | (fan7 << 6));
}

uint8_t ISSuperIONCT67XXFamily::nct6798PWMOutputMask(const NCT6799PinConfig &c){
    const bool pwm3 = !(c.cr1c & 0x01);
    const bool pwm4 = !(c.cr1c & 0x02);
    const bool pwm5 = !(c.cr1c & 0x04);
    const bool pwm6 = (!(c.cr1b & 0x01) && (c.cre0 & 0x10))
                   || (!(c.cred & 0x04) && (c.cr2a & 0x08))
                   || ((c.creb & 0x10) && !(c.cr2a & 0x01));
    const bool pwm7 = !(c.cr1d & 0x0C)
                   || (c.cr2d & 0x80)
                   || (c.creb & 0x04);
    return (uint8_t)(0x03 | (pwm3 << 2) | (pwm4 << 3) | (pwm5 << 4)
                     | (pwm6 << 5) | (pwm7 << 6));
}

ISSuperIONCT67XXFamily* ISSuperIONCT67XXFamily::getDevice(uint16_t *chipIntel, bool allowUnlock){

    i386_ioport_t regport = 0;
    uint8_t deviceID=0, revision=0;
    bool found = false;
    int portSel = 0;
    IOLog("probe NCT67XX\n");

    for (; portSel < 2; portSel++) {
        regport = ISLPCPort::kREGISTER_PORTS[portSel];

        //open port
        outb(regport, CHIP_SIO_OPEN);
        outb(regport, CHIP_SIO_OPEN);


        deviceID = ISLPCPort::readByte(portSel, ISLPCPort::kCHIP_ID_REG);
        revision = ISLPCPort::readByte(portSel, ISLPCPort::kCHIP_REVISION_REG);
        found = false;

        switch (((deviceID << 8) | revision) & CHIP_SIO_ID_MASK) {
            case CHIP_NCT6779_BASE:
            case CHIP_NCT6791_BASE:
            case CHIP_NCT6792_BASE:
            case CHIP_NCT6793_BASE:
            case CHIP_NCT6795_BASE:
            case CHIP_NCT6796_BASE:
            case CHIP_NCT6797_BASE:
            case CHIP_NCT6798_BASE:
            case CHIP_NCT6799_BASE:
                found = true;
                IOLog("NCT67XX chip identified\n");
                break;

            default:
                IOLog("NCT67XX chip not identified\n");
                break;
        }


        if(found) break;
        else{
            //close port
            outb(regport, CHIP_SIO_CLOSE);
        }
    }
    *chipIntel = (uint16_t)((deviceID << 8) | revision);
    if(!found) return nullptr;

    IOLog("SMC Chip id:%X revision:%X \n", deviceID, revision);
    ISLPCPort::select(portSel, CHIP_HWM_LDN);

    uint16_t devAddr = ISLPCPort::readWord(portSel, ISLPCPort::kBASE_ADDRESS_REGISTER) & (~7);

    //verify addr
    IODelay(10);
    if((ISLPCPort::readWord(portSel, ISLPCPort::kBASE_ADDRESS_REGISTER) & (~7)) != devAddr){
        IOLog("NCT67XX address verify failed\n");
        // Failure paths here used to skip the 0xAA close, leaving
        // the SIO in PnP config mode until the next power cycle. Close the port
        // like the probe loop's not-found branch does.
        outb(ISLPCPort::kREGISTER_PORTS[portSel], CHIP_SIO_CLOSE);
        return nullptr;
    }

    IOLog("Chip address: 0x%X\n", devAddr);

    // The chip is confirmed: clear the hardware-monitor I/O space lock
    // (LibreHardwareMonitor does the same for NCT6791D and later).
    uint8_t conf = 0;
    bool unlockRequested = false;
    switch (*chipIntel & CHIP_SIO_ID_MASK) {
        // NCT6791D and later, matching Linux nct6775_find().
        case CHIP_NCT6791_BASE:
        case CHIP_NCT6792_BASE:
        case CHIP_NCT6793_BASE:
        case CHIP_NCT6795_BASE:
        case CHIP_NCT6796_BASE:
        case CHIP_NCT6797_BASE:
        case CHIP_NCT6798_BASE:
        case CHIP_NCT6799_BASE:
            conf = ISLPCPort::readByte(portSel, CHIP_IO_SPACE_LOCK);
            // Clearing the I/O-space lock is a firmware protection
            // change. Only privileged callers (root / -amdpnopchk) — the ones
            // that can drive fan control anyway — may clear it; the read-only
            // probe stays available to everyone.
            if(allowUnlock && (conf & 0x10)){
                ISLPCPort::writeByte(portSel, CHIP_IO_SPACE_LOCK, (uint8_t)(conf & ~0x10));
            }
            unlockRequested = allowUnlock;
            break;

        default:
            break;
    }

    // Save LDN 0x0B SIO_REG_ENABLE (0x30) for resume() (Linux nct6775_resume).
    const uint8_t savedEnable = ISLPCPort::readByte(portSel, CHIP_SIO_REG_ENABLE);

    // Which fan channels the board wired (NCT6798D and NCT6799D; every other
    // chip keeps all its channels listed). Reads only, in config mode, before
    // the close. A channel counts as wired when its tachometer input or its
    // PWM output is: a fan run without a tachometer stays controllable.
    uint8_t presentMask = 0x7F;
    const bool pinCheck6798 = isNCT6798Class(*chipIntel);
    const bool pinCheck6799 = isNCT6799Class(*chipIntel) && *chipIntel != CHIP_NCT6701D;
    if (pinCheck6798 || pinCheck6799) {
        NCT6799PinConfig pins{};
        // The hardware monitor (LDN 0x0B) is still selected: CRE6 is its
        // register, CR1x/CR2x are global.
        pins.cr1b = ISLPCPort::readByte(portSel, 0x1B);
        pins.cr1c = ISLPCPort::readByte(portSel, 0x1C);
        pins.cr1d = ISLPCPort::readByte(portSel, 0x1D);
        pins.cr2a = ISLPCPort::readByte(portSel, 0x2A);
        pins.cr2b = ISLPCPort::readByte(portSel, 0x2B);
        pins.cr2d = ISLPCPort::readByte(portSel, 0x2D);
        pins.cr2f = ISLPCPort::readByte(portSel, 0x2F);
        pins.cre6 = ISLPCPort::readByte(portSel, 0xE6);
        ISLPCPort::select(portSel, CHIP_LDN_12);
        pins.cre0 = ISLPCPort::readByte(portSel, 0xE0);
        pins.creb = ISLPCPort::readByte(portSel, 0xEB);
        pins.cred = ISLPCPort::readByte(portSel, 0xED);
        ISLPCPort::select(portSel, CHIP_HWM_LDN);

        const uint8_t fanMask = pinCheck6799 ? nct6799FanInputMask(pins) : nct6798FanInputMask(pins);
        const uint8_t pwmMask = pinCheck6799 ? nct6799PWMOutputMask(pins) : nct6798PWMOutputMask(pins);
        presentMask = (uint8_t)((fanMask | pwmMask) & 0x7F);
        const char *tag = pinCheck6799 ? "NCT6799D" : "NCT6798D";
        IOLog("%s pins: CR1B %02X CR1C %02X CR1D %02X CR2A %02X CR2B %02X CR2D %02X "
              "CR2F %02X CRE6 %02X, LDN12 E0 %02X EB %02X ED %02X\n",
              tag, pins.cr1b, pins.cr1c, pins.cr1d, pins.cr2a, pins.cr2b, pins.cr2d,
              pins.cr2f, pins.cre6, pins.cre0, pins.creb, pins.cred);
        IOLog("%s fan channels: tach 0x%02X pwm 0x%02X -> wired 0x%02X\n",
              tag, fanMask, pwmMask, presentMask);
    }

    //close port
    outb(regport, 0xaa);

    ISSuperIONCT67XXFamily *device = new ISSuperIONCT67XXFamily(portSel, devAddr, *chipIntel, presentMask, savedEnable, true);
    if (device) device->ioSpaceUnlockRequested = unlockRequested;
    return device;
}

// Re-apply LDN 0x0B enable and I/O-space unlock after wake (Linux nct6775_resume).
void ISSuperIONCT67XXFamily::resume(){
    if (!ioSpaceUnlockRequested && !sioRegEnableSaved) return;
    const i386_ioport_t regport = ISLPCPort::kREGISTER_PORTS[lpcPortSel];
    outb(regport, CHIP_SIO_OPEN);
    outb(regport, CHIP_SIO_OPEN);
    ISLPCPort::select(lpcPortSel, CHIP_HWM_LDN);
    if (sioRegEnableSaved) {
        const uint8_t curEn = ISLPCPort::readByte(lpcPortSel, CHIP_SIO_REG_ENABLE);
        if (curEn != sioRegEnable) {
            ISLPCPort::writeByte(lpcPortSel, CHIP_SIO_REG_ENABLE, sioRegEnable);
        }
    }
    if (ioSpaceUnlockRequested) {
        const uint8_t conf = ISLPCPort::readByte(lpcPortSel, CHIP_IO_SPACE_LOCK);
        if (conf & 0x10) {
            ISLPCPort::writeByte(lpcPortSel, CHIP_IO_SPACE_LOCK, (uint8_t)(conf & ~0x10));
        }
    }
    outb(regport, CHIP_SIO_CLOSE);
}

uint8_t ISSuperIONCT67XXFamily::readByte(uint16_t addr){
    outb(chipAddr + CHIP_ADDR_REG_OFFSET, CHIP_BANK_SEL_REG);
    outb(chipAddr + CHIP_DAT_REG_OFFSET, static_cast<uint8_t>(addr >> 8));     // select bank
    outb(chipAddr + CHIP_ADDR_REG_OFFSET, static_cast<uint8_t>(addr & 0xff));  // select register
    return inb(chipAddr + CHIP_DAT_REG_OFFSET);
}

uint16_t ISSuperIONCT67XXFamily::readWord(uint16_t addr){
    //
    // Tear-resistant 16-bit read.
    //
    // Each readByte() is its own bank-select + index + data sequence, so the
    // chip can update the tachometer counter between the high and low byte and
    // hand back a value stitched from two different samples. That is the
    // physical origin of the implausible words the plausibility check filters.
    //
    // Re-read the high byte after the low byte: if it changed, the counter
    // rolled between our accesses and the pair is inconsistent, so retry.
    //
    for (int attempt = 0; attempt < 3; attempt++) {
        uint8_t hi  = readByte(addr);
        uint8_t lo  = readByte(static_cast<uint16_t>(addr + 1));
        uint8_t hi2 = readByte(addr);
        if (hi == hi2) {
            return (uint16_t)((hi << 8) | lo);
        }
    }
    // Persistent disagreement: report the sentinel so the caller's
    // plausibility check rejects this sample.
    return 0xFFFF;
}

void ISSuperIONCT67XXFamily::writeByte(uint16_t addr, uint8_t val){
    outb(chipAddr + CHIP_ADDR_REG_OFFSET, CHIP_BANK_SEL_REG);
    outb(chipAddr + CHIP_DAT_REG_OFFSET, static_cast<uint8_t>(addr >> 8));     // select bank
    outb(chipAddr + CHIP_ADDR_REG_OFFSET, static_cast<uint8_t>(addr & 0xff));  // select register
    outb(chipAddr + CHIP_DAT_REG_OFFSET, val);
}

int ISSuperIONCT67XXFamily::getNumberOfFans(){
    return activeFansOnSystem;
}

const char *ISSuperIONCT67XXFamily::getReadableStringForFan(int fan){
    if(fan < 0 || fan >= activeFansOnSystem || fan >= 7) return nullptr;
    return kFAN_READABLE_STRS[fan];
}

uint32_t ISSuperIONCT67XXFamily::getRPMForFan(int fan){
    if(fan < 0 || fan >= activeFansOnSystem) return 0;
    return static_cast<uint32_t>(fanRPMs[fan]);
}

bool ISSuperIONCT67XXFamily::getFanRPMValid(int fan){
    if(fan < 0 || fan >= activeFansOnSystem) return false;
    return fanRPMValid[fan];
}

bool ISSuperIONCT67XXFamily::isFanPresent(int fan){
    if(fan < 0 || fan >= activeFansOnSystem) return false;
    return (fanPresentMask & (1u << fan)) != 0;
}

bool ISSuperIONCT67XXFamily::getFanAutoControlMode(int fan){
    if(fan < 0 || fan >= activeFansOnSystem) return 0;
    // Mode is in bits [7:4] (0 = manual, non-zero = SmartFan/Cruise auto);
    // bits [3:0] hold tolerance configuration (Linux nct6775-core.c).
    return (fanControlMode[fan] & 0xF0) != 0;
}

uint8_t ISSuperIONCT67XXFamily::getFanThrottle(int fan){
    if(fan < 0 || fan >= activeFansOnSystem) return 0;
    return fanThrottles[fan];
}

void ISSuperIONCT67XXFamily::updateFanRPMS(){
    //
    // Validate every tachometer word before publishing it.
    //
    // readWord() issues two independent bank/index sequences, so the high and
    // low bytes can tear across a tach update. An unpopulated header, a torn
    // read or a chip in reset all yield 0xFFFF, which used to be published
    // verbatim as 65535 RPM AND latched into fanPeakRPMs — a high-water mark
    // that only ever rises. Since fanPeakRPMs is the denominator of the
    // Auto-mode PWM estimator in updateFanControl(), one bad read permanently
    // pinned every later estimate to ~0 %, and that fabricated duty propagates
    // through selector 94 into the app's manual set-point.
    //
    static const int kMAX_PLAUSIBLE_RPM = 10500;
    // A disabled input seen turning at least this fast is listed again.
    static const int kPRESENT_RPM = 100;

    for (int i = 0; i < activeFansOnSystem; i++) {
        int v = (int)readWord(kFAN_RPM_REGS[i]);

        if (v == 0xFFFF || v < 0 || v > kMAX_PLAUSIBLE_RPM) {
            // Implausible: hold the previous good reading rather than
            // publishing garbage, and mark the sample untrusted.
            fanRPMValid[i] = false;
            continue;
        }

        // 0 is a trusted reading, not a fault: a fan that is stopped (a
        // zero-RPM fan mode, a pump or fan the curve parks) reads 0 here, and
        // so does the 13-bit count path LibreHardwareMonitor uses (it
        // saturates at 0x1FFF, which LHM reports as 0 rpm). Linux nct6775
        // and VirtualSMC publish this register as is. An input with nothing
        // connected also reads 0; where the chip says the input is not
        // wired, isFanPresent() hides it instead.
        fanRPMs[i] = v;
        fanRPMValid[i] = true;

        if (v >= kPRESENT_RPM && !(fanPresentMask & (1u << i))) {
            // The configuration said this input is not wired, yet a fan is
            // turning on it: trust the fan, list the input again.
            fanPresentMask = (uint8_t)(fanPresentMask | (1u << i));
            IOLog("NCT67XX fan %d reads %d rpm on an input marked not wired; listing it\n", i, v);
        }

        // Track peak RPM for PWM estimation in Auto mode. Only trusted samples
        // may raise the high-water mark.
        if ((uint32_t)v > fanPeakRPMs[i]) {
            fanPeakRPMs[i] = (uint16_t)v;
        }
    }
}

void ISSuperIONCT67XXFamily::updateFanControl(){
    for (int i = 0; i < activeFansOnSystem; i++) {
        fanControlMode[i] = readByte(kFAN_CTRL_MODE_REGS[i]);

        // Linux nct6775-core.c show_pwm(): in automatic/SmartFan modes
        // ((mode & 0xF0) != 0), read the live hardware duty from REG_PWM_READ;
        // in manual mode, read the configured target from kFAN_PWMCMD_REGS.
        if ((fanControlMode[i] & 0xF0) != 0) {
            fanThrottles[i] = readByte(kFAN_PWMREAD_REGS[i]);
        } else {
            fanThrottles[i] = readByte(kFAN_PWMCMD_REGS[i]);
        }

        // Fallback: if the register reports 0 but fan is spinning,
        // estimate throttle from RPM/peakRPM ratio.
        // Only estimate from a validated tach sample.
        if (fanThrottles[i] == 0 && fanRPMValid[i] && fanRPMs[i] > 100 && fanPeakRPMs[i] > 200) {
            uint32_t est = (uint32_t)((uint64_t)fanRPMs[i] * 255 / fanPeakRPMs[i]);
            fanThrottles[i] = est > 255 ? 255 : (uint8_t)est;
        }
    }
}

void ISSuperIONCT67XXFamily::overrideFanControl(int fan, uint8_t thr){
    if(fan < 0 || fan >= activeFansOnSystem) return;
    // Clear mode bits [7:4] for manual control while preserving tolerance bits [3:0]
    // (Linux nct6775-core.c store_pwm_enable).
    const uint8_t curMode = readByte(kFAN_CTRL_MODE_REGS[fan]);
    writeByte(kFAN_CTRL_MODE_REGS[fan], static_cast<uint8_t>(curMode & 0x0F));
    writeByte(kFAN_PWMCMD_REGS[fan], thr);
}

void ISSuperIONCT67XXFamily::setDefaultFanControl(int fan){
    if(fan < 0 || fan >= activeFansOnSystem) return;
    writeByte(kFAN_CTRL_MODE_REGS[fan], fanDefaultControlMode[fan]);
}

// One byte per input, in the same pass and under the same lock as the
// tachometers. readByte() selects the bank on every access, so the bank 4
// voltage registers and the fan registers in other banks never mix. A byte
// read cannot tear. The VBAT monitor's enable bit is read every pass:
// firmware may turn it on or off across a sleep, and when it is off the
// driver turns it back on the way Linux does at load (0x5D bit 0, the
// other bits kept), logging once per off episode instead of every pass.
void ISSuperIONCT67XXFamily::updateVoltages(){
    const uint8_t vbatCtrl = readByte(kVBAT_CTRL_REG);
    bool vbatOn = (vbatCtrl & 0x01) != 0;
    if (!vbatOn && vbatMonitorWritable) {
        writeByte(kVBAT_CTRL_REG, (uint8_t)(vbatCtrl | 0x01));
        vbatOn = true;
        if (!vbatEnableLogged) {
            IOLog("NCT67XX: VBAT monitor was off, enabled it (0x5D bit 0)\n");
            vbatEnableLogged = true;
        }
    }
    // Reset the once-per-episode flag only when the bit was already set by
    // the read above. After our own write vbatOn is true too, and resetting
    // it there logged the line again on every pass when firmware cleared the
    // bit each time.
    if (vbatCtrl & 0x01) {
        vbatEnableLogged = false;
    }
    for (int i = 0; i < voltageCount; i++) {
        if (i == kVBAT_INPUT) {
            voltageFlags[i] = vbatOn
                ? (uint8_t)(voltageFlags[i] | kVOLTAGE_PRESENT)
                : (uint8_t)(voltageFlags[i] & ~kVOLTAGE_PRESENT);
        }
        storeVoltage(i, readByte(kVOLTAGE_REGS[i]));
    }
}

bool ISSuperIONCT67XXFamily::decodeTempWord88(uint16_t word, int16_t &deciC) {
    if (word == 0xFFFF) return false;
    // Signed 9-bit two's-complement (0.5 C steps, LM75 format used by nct6775).
    int16_t halfDeg = (int16_t)(word) >> 7;
    int16_t val = (int16_t)(halfDeg * 5);
    if (val < -200 || val > 1250) return false;
    deciC = val;
    return true;
}

bool ISSuperIONCT67XXFamily::decodeTempByte(uint8_t byte, int16_t &deciC) {
    if (byte == 0x80) return false;  // signed sentinel
    int8_t whole = (int8_t)byte;
    int16_t val = (int16_t)(whole * 10);
    if (val < -200 || val > 1250) return false;
    deciC = val;
    return true;
}

bool ISSuperIONCT67XXFamily::decodeTsiTemp(uint16_t word, int16_t &deciC) {
    if (word == 0 || word == 0xFFFF) return false;
    // Linux tsi_temp_from_reg(): 8.3 unsigned fixed-point -> (word >> 5) * 125 mC.
    uint32_t mC = ((uint32_t)(word >> 5)) * 125u;
    int16_t val = (int16_t)(mC / 100u);
    if (val <= 0 || val > 1250) return false;
    deciC = val;
    return true;
}

void ISSuperIONCT67XXFamily::updateTemperatures() {
    if (!tempSensorsSupported) return;
    for (int i = 0; i < kNCT6798_TEMP_COUNT; i++) {
        uint16_t reg = kNCT6798_TEMP_REGS[i];
        int16_t deciC = kTEMP_DECI_INVALID;
        bool ok = false;
        if (reg == 0x150) {
            ok = decodeTempWord88(readWord(reg), deciC);
        } else {
            ok = decodeTempByte(readByte(reg), deciC);
        }
        storeTemperature(i, deciC, ok);
    }
    for (int i = 0; i < kNCT6796_TSI_TEMP_COUNT; i++) {
        int16_t deciC = kTEMP_DECI_INVALID;
        bool ok = decodeTsiTemp(readWord(kNCT6796_TSI_TEMP_REGS[i]), deciC);
        storeTemperature(kNCT6798_TEMP_COUNT + i, deciC, ok);
    }
}
