//
//  ISSuperIONCT67XXFamily.cpp
//  AMDRyzenCPUPowerManagement
//
//  Created by trulyspinach, modified by Droga (2026) on 5/14/20.
//

#include "ISSuperIONCT67XXFamily.hpp"

using NCT67XXModel::Kind;

static bool usesSharedPinBranch(Kind kind){
    switch (kind) {
        case Kind::NCT6779:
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

ISSuperIONCT67XXFamily::ISSuperIONCT67XXFamily(int psel, uint16_t addr, uint16_t chipIntel,
                                               uint8_t presentMask){
    lpcPortSel = psel;
    chipAddr = addr;
    chipKind = NCT67XXModel::kindOf(chipIntel);
    fanCount = NCT67XXModel::fanCount(chipKind);
    activeFansOnSystem = fanCount;

    const uint16_t *rpmRegs = NCT67XXModel::fanRpmRegs(chipKind);
    const uint16_t *pwmRegs = NCT67XXModel::fanPwmRegs(chipKind);
    const uint16_t *modeRegs = NCT67XXModel::fanModeRegs(chipKind);
    for (int i = 0; i < activeFansOnSystem && i < NCT67XX_MAX_NUMFAN; i++) {
        fanRpmRegs[i] = rpmRegs[i];
        fanPwmRegs[i] = pwmRegs[i];
        fanModeRegs[i] = modeRegs[i];
    }
    const uint8_t allMask = (uint8_t)((1u << fanCount) - 1u);
    fanPresentMask = (uint8_t)(presentMask & allMask);

    ISSuperIOAccess access(*this);
    // What the firmware runs each fan with; read again when a fan is taken.
    for (int i = 0; i < activeFansOnSystem; i++) readFirmwareFanState(i);

    // Analog inputs and scaling follow the Linux driver class, by the id
    // masked with 0xFFF8 (see ISSuperIONCT67XXModel.hpp).
    voltageCount = NCT67XXModel::voltageCount(chipKind);
    voltageRegs = NCT67XXModel::voltageRegs(chipKind);
    const uint32_t doubled = NCT67XXModel::voltageDoubledMask(chipKind);
    voltageStep = 800;  // 8 mV
    for (int i = 0; i < voltageCount; i++) {
        voltageNames[i] = NCT67XXModel::voltageName(chipKind, i);
        voltageFlags[i] = (uint8_t)(kVOLTAGE_PRESENT | ((doubled & (1u << i)) ? kVOLTAGE_DOUBLED : 0));
    }

    vbatCtrlRegValue = NCT67XXModel::vbatCtrlReg(chipKind);
    vbatMonitorWritable = linuxVBATMonitor(chipIntel);
    const uint8_t vbatCtrl = readByte(vbatCtrlRegValue);
    if (!(vbatCtrl & 0x01) && vbatMonitorWritable) {
        // Firmware left the battery monitor off. Linux turns it on at load
        // (nct6775_init_device); do the same, with a read-modify-write that
        // only touches bit 0.
        writeByte(vbatCtrlRegValue, (uint8_t)(vbatCtrl | 0x01));
        IOLog("NCT67XX: VBAT monitor was off, enabled it (0x%X bit 0)\n", vbatCtrlRegValue);
    }
    IOLog("NCT67XX %s voltages: %d inputs, step 8 mV, VBAT control 0x%X %s\n",
          NCT67XXModel::kindName(chipKind), voltageCount, vbatCtrlRegValue,
          (readByte(vbatCtrlRegValue) & 0x01) ? "on" : "off");

    // Temperature inputs. SYSTIN is the motherboard's and CPUTIN the one
    // next to the CPU on every board LibreHardwareMonitor lists.
    const NCT67XXModel::TemperatureInput *inputs = nullptr;
    const int inputCount = NCT67XXModel::temperatureInputs(chipKind, inputs);
    static constexpr const char *kPins[] = { nullptr, "SYSTIN", "CPUTIN", "AUXTIN" };
    uint8_t pinsSeen = 0;
    for (int i = 0; i < inputCount; i++) {
        const char *name = inputs[i].name;
        uint8_t pin = static_cast<uint8_t>(i + 1);
        if (inputs[i].sourceReg) {
            pin = readByte(inputs[i].sourceReg) & 0x1f;
            if (pin < 1 || pin > 3 || (pinsSeen & (1u << pin))) continue;
            pinsSeen = static_cast<uint8_t>(pinsSeen | (1u << pin));
            name = kPins[pin];
        }
        addTemperature(inputs[i].reg, name, pin == 1 ? kTEMP_BOARD : pin == 2 ? kTEMP_CPU : kTEMP_OTHER);
    }

    // One line per input for a tester's log: the RPM register every reading
    // comes from, and the 13-bit count LibreHardwareMonitor reads instead.
    // A stopped fan reads 0 in the first and a saturated 0x1FFF in the
    // second; a fan turning while the RPM register says 0 would show here.
    if (chipKind == Kind::NCT6799) {
        for (int i = 0; i < activeFansOnSystem && i < 7; i++) {
            const uint16_t rpm = readWord(fanRpmRegs[i]);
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

// Both masks are wrappers over NCT67XXModel::pinMasks(), transcribed from
// Linux drivers/hwmon/nct6775-platform.c nct6775_check_fan_inputs(). Linux
// numbers the channels from 1, so its fan3pin is channel 2 here. On the
// NCT6799D CR1C bits 6 and 7 enable the tachometers of channels 3 and 4 when
// SET, the opposite of the older parts, while the PWM bits keep the older
// polarity.
uint8_t ISSuperIONCT67XXFamily::nct6799FanInputMask(const NCT6799PinConfig &c){
    return NCT67XXModel::pinMasks(Kind::NCT6799, c).fan;
}

uint8_t ISSuperIONCT67XXFamily::nct6799PWMOutputMask(const NCT6799PinConfig &c){
    return NCT67XXModel::pinMasks(Kind::NCT6799, c).pwm;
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
        const uint16_t chipID = (uint16_t)((deviceID << 8) | revision);
        found = NCT67XXModel::kindOf(chipID) != Kind::NONE;

        if (found) {
            IOLog("NCT67XX chip identified: %s (id 0x%04X)\n",
                  NCT67XXModel::kindName(NCT67XXModel::kindOf(chipID)), chipID);
        } else {
            IOLog("NCT67XX chip not identified\n");
            //close port
            outb(regport, CHIP_SIO_CLOSE);
        }

        if (found) break;
    }
    *chipIntel = (uint16_t)((deviceID << 8) | revision);
    if(!found) return nullptr;

    const Kind kind = NCT67XXModel::kindOf(*chipIntel);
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

    // The chip is confirmed: clear the hardware-monitor I/O space lock when
    // this chip has one (Linux nct6791_enable_io_mapping(): NCT6791 and
    // later only, not NCT6779 or older).
    uint8_t conf = 0;
    bool unlockRequested = false;
    if (NCT67XXModel::hasIoSpaceLock(kind)) {
        conf = ISLPCPort::readByte(portSel, CHIP_IO_SPACE_LOCK);
        // Clearing the I/O-space lock is a firmware protection change. Only
        // privileged callers (root / -amdpnopchk), the ones that can drive
        // fan control anyway, may clear it; the read-only probe stays
        // available to everyone.
        if(allowUnlock && (conf & 0x10)){
            ISLPCPort::writeByte(portSel, CHIP_IO_SPACE_LOCK, (uint8_t)(conf & ~0x10));
        }
        unlockRequested = allowUnlock;
    }

    // Which fan channels the board wired, as Linux nct6775_check_fan_inputs()
    // does it: read the configuration registers while still in config mode,
    // before the close. A channel counts as wired when its tachometer input
    // or its PWM output is; a fan run without a tachometer stays controllable.
    NCTPinConfig pins{};
    pins.sioEnable = ISLPCPort::readByte(portSel, CHIP_ENABLE_REG);
    pins.cr1a = ISLPCPort::readByte(portSel, 0x1A);
    pins.cr1b = ISLPCPort::readByte(portSel, 0x1B);
    pins.cr1c = ISLPCPort::readByte(portSel, 0x1C);
    pins.cr1d = ISLPCPort::readByte(portSel, 0x1D);
    pins.cr24 = ISLPCPort::readByte(portSel, 0x24);
    pins.cr27 = ISLPCPort::readByte(portSel, 0x27);
    pins.cr2a = ISLPCPort::readByte(portSel, 0x2A);
    pins.cr2b = ISLPCPort::readByte(portSel, 0x2B);
    pins.cr2c = ISLPCPort::readByte(portSel, 0x2C);
    pins.cr2d = ISLPCPort::readByte(portSel, 0x2D);
    pins.cr2f = ISLPCPort::readByte(portSel, 0x2F);
    if (usesSharedPinBranch(kind)) {
        // The hardware monitor (LDN 0x0B) is still selected: CRE6 is its
        // register, CR1x/CR2x are global.
        pins.cre6 = ISLPCPort::readByte(portSel, 0xE6);
        ISLPCPort::select(portSel, CHIP_LDN_12);
        pins.cre0 = ISLPCPort::readByte(portSel, 0xE0);
        pins.creb = ISLPCPort::readByte(portSel, 0xEB);
        pins.cred = ISLPCPort::readByte(portSel, 0xED);
        ISLPCPort::select(portSel, CHIP_HWM_LDN);
    }

    const NCT67XXModel::PinMasks masks = NCT67XXModel::pinMasks(kind, pins);
    const uint8_t count = NCT67XXModel::fanCount(kind);
    const uint8_t allMask = (uint8_t)((1u << count) - 1u);
    const uint8_t presentMask = (uint8_t)((masks.fan | masks.pwm) & allMask);
    IOLog("%s pins: SIO30 %02X CR1A %02X CR1B %02X CR1C %02X CR1D %02X CR24 %02X "
          "CR27 %02X CR2A %02X CR2B %02X CR2C %02X CR2D %02X CR2F %02X "
          "CRE6 %02X, LDN12 E0 %02X EB %02X ED %02X\n",
          NCT67XXModel::kindName(kind), pins.sioEnable, pins.cr1a, pins.cr1b, pins.cr1c,
          pins.cr1d, pins.cr24, pins.cr27, pins.cr2a, pins.cr2b, pins.cr2c, pins.cr2d,
          pins.cr2f, pins.cre6, pins.cre0, pins.creb, pins.cred);
    IOLog("%s fan channels: tach 0x%02X pwm 0x%02X -> wired 0x%02X\n",
          NCT67XXModel::kindName(kind), masks.fan, masks.pwm, presentMask);

    //close port
    outb(regport, 0xaa);

    ISSuperIONCT67XXFamily *device = new ISSuperIONCT67XXFamily(portSel, devAddr, *chipIntel, presentMask);
    if (device) {
        device->ioSpaceUnlockRequested = unlockRequested;
        device->enableRegister = pins.sioEnable;
    }
    return device;
}

bool ISSuperIONCT67XXFamily::restoreEnableRegister = false;

// The probe's unlock again, after a wake: enter config mode, select the
// hardware monitor, clear the lock bit if firmware set it, close. The enable
// register is compared on the way (see the header).
void ISSuperIONCT67XXFamily::resume(){
    if (!ioSpaceUnlockRequested) return;
    const i386_ioport_t regport = ISLPCPort::kREGISTER_PORTS[lpcPortSel];
    outb(regport, CHIP_SIO_OPEN);
    outb(regport, CHIP_SIO_OPEN);
    ISLPCPort::select(lpcPortSel, CHIP_HWM_LDN);
    const uint8_t enable = ISLPCPort::readByte(lpcPortSel, CHIP_ENABLE_REG);
    const bool changed = enable != enableRegister;
    // Only what is missing goes back on: a bit the firmware set since is its
    // own business, and 0xFF is a chip that did not answer.
    const uint8_t whole = (uint8_t)(enable | enableRegister);
    const bool restore = restoreEnableRegister && whole != enable && whole != 0xFF;
    if (restore) ISLPCPort::writeByte(lpcPortSel, CHIP_ENABLE_REG, whole);
    const uint8_t conf = ISLPCPort::readByte(lpcPortSel, CHIP_IO_SPACE_LOCK);
    if (conf & 0x10) {
        ISLPCPort::writeByte(lpcPortSel, CHIP_IO_SPACE_LOCK, (uint8_t)(conf & ~0x10));
    }
    outb(regport, CHIP_SIO_CLOSE);
    if (changed && !enableRegisterChanged) {
        enableRegisterChanged = true;
        IOLog("NCT67XX: register 0x30 was 0x%02X and is 0x%02X after a wake%s\n", enableRegister, enable,
              restore ? ", put back" : "");
    }
}

// Every register access selects its own bank. The bank register is put back
// to what the firmware left there at the end of a pass: ACPI and SMM code use
// the same index and data ports.
void ISSuperIONCT67XXFamily::beginAccess(){
    if (accessDepth++ > 0) return;
    outb(chipAddr + CHIP_ADDR_REG_OFFSET, CHIP_BANK_SEL_REG);
    savedBank = inb(chipAddr + CHIP_DAT_REG_OFFSET);
}

void ISSuperIONCT67XXFamily::endAccess(){
    if (accessDepth <= 0 || --accessDepth > 0) return;
    outb(chipAddr + CHIP_ADDR_REG_OFFSET, CHIP_BANK_SEL_REG);
    outb(chipAddr + CHIP_DAT_REG_OFFSET, savedBank);
}

uint8_t ISSuperIONCT67XXFamily::readReg(uint16_t reg){
    ISSuperIOAccess access(*this);
    return readByte(reg);
}

void ISSuperIONCT67XXFamily::writeReg(uint16_t reg, uint8_t val){
    ISSuperIOAccess access(*this);
    writeByte(reg, val);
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
    return NCT67XXModel::fanAutoMode(fanControlMode[fan]);
}

uint8_t ISSuperIONCT67XXFamily::getFanThrottle(int fan){
    if(fan < 0 || fan >= activeFansOnSystem) return 0;
    return fanThrottles[fan];
}

void ISSuperIONCT67XXFamily::updateFanRPMS(){
    ISSuperIOAccess access(*this);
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

    // NCT6775 tachometers are 16-bit counts divided by the fan divider in
    // bank 5 registers 0x506/0x507 (Linux nct6775_update_fan_div).
    uint8_t fanDiv[NCT67XX_MAX_NUMFAN] = {};
    if (chipKind == Kind::NCT6775) {
        const uint8_t f1 = readByte(0x506);
        const uint8_t f2 = readByte(0x507);
        fanDiv[0] = f1 & 0x07;
        fanDiv[1] = (f1 & 0x70) >> 4;
        fanDiv[2] = f2 & 0x07;
        fanDiv[3] = (f2 & 0x70) >> 4;
    }

    for (int i = 0; i < activeFansOnSystem; i++) {
        const uint16_t raw = readWord(fanRpmRegs[i]);

        if (raw == 0xFFFF) {
            // Implausible: hold the previous good reading rather than
            // publishing garbage, and mark the sample untrusted.
            fanRPMValid[i] = false;
            continue;
        }

        int v = (int)NCT67XXModel::fanRpmFromReg(chipKind, raw, fanDiv[i]);

        if (v < 0 || v > kMAX_PLAUSIBLE_RPM) {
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
    ISSuperIOAccess access(*this);
    for (int i = 0; i < activeFansOnSystem; i++) {
        fanControlMode[i] = readByte(fanModeRegs[i]);

        // fanPwmRegs contains the manual PWM duty cycle. In an automatic mode
        // the chip keeps the duty it works out in a register of its own
        // (Linux show_pwm() makes the same choice).
        fanThrottles[i] = readByte(NCT67XXModel::fanAutoMode(fanControlMode[i])
                                   ? NCT67XXModel::fanLivePwmRegs(chipKind)[i] : fanPwmRegs[i]);

        // Fallback: if the register reports 0 but fan is spinning,
        // estimate throttle from RPM/peakRPM ratio.
        // Only estimate from a validated tach sample.
        if (fanThrottles[i] == 0 && fanRPMValid[i] && fanRPMs[i] > 100 && fanPeakRPMs[i] > 200) {
            uint32_t est = (uint32_t)((uint64_t)fanRPMs[i] * 255 / fanPeakRPMs[i]);
            fanThrottles[i] = est > 255 ? 255 : (uint8_t)est;
        }
    }
}

// The registers a fan is given back with. A chip that does not answer reads
// 0xFF everywhere (no chip has a fan mode 0xF); the last good reading is kept
// then.
void ISSuperIONCT67XXFamily::readFirmwareFanState(int fan){
    const uint8_t mode = readByte(fanModeRegs[fan]);
    if (mode == 0xFF) return;
    fanDefaultControlMode[fan] = mode;
    fanDefaultDuty[fan] = readByte(fanPwmRegs[fan]);
}

void ISSuperIONCT67XXFamily::overrideFanControl(int fan, uint8_t thr){
    if(fan < 0 || fan >= activeFansOnSystem) return;
    ISSuperIOAccess access(*this);
    if (!isFanHeld(fan)) readFirmwareFanState(fan);
    noteFanTaken(fan, thr);
    // Linux store_pwm_enable(): bits 7:4 are the mode, bits 3:0 belong to
    // the chip and are kept. Manual mode is 0 in bits 7:4.
    const uint8_t mode = readByte(fanModeRegs[fan]);
    writeByte(fanModeRegs[fan], NCT67XXModel::manualModeValue(mode));
    writeByte(fanPwmRegs[fan], thr);
}

// The mode, then the duty, the order LibreHardwareMonitor uses. In an
// automatic mode the chip works the duty out itself; in manual mode, which
// some boards leave a header in, the duty is all the fan has.
void ISSuperIONCT67XXFamily::setDefaultFanControl(int fan){
    if(!isFanHeld(fan) || fan >= activeFansOnSystem) return;
    ISSuperIOAccess access(*this);
    writeByte(fanModeRegs[fan], fanDefaultControlMode[fan]);
    writeByte(fanPwmRegs[fan], fanDefaultDuty[fan]);
    noteFanGivenBack(fan);
}

// One byte per input, in the same pass and under the same lock as the
// tachometers. readByte() selects the bank on every access, so the voltage
// registers and the fan registers in other banks never mix. A byte read
// cannot tear. The VBAT monitor's enable bit is read every pass: firmware may
// turn it on or off across a sleep, and when it is off the driver turns it
// back on the way Linux does at load (the other bits kept), logging once per
// off episode instead of every pass.
void ISSuperIONCT67XXFamily::updateVoltages(){
    ISSuperIOAccess access(*this);
    const uint8_t vbatCtrl = readByte(vbatCtrlRegValue);
    bool vbatOn = (vbatCtrl & 0x01) != 0;
    if (!vbatOn && vbatMonitorWritable) {
        writeByte(vbatCtrlRegValue, (uint8_t)(vbatCtrl | 0x01));
        vbatOn = true;
        if (!vbatEnableLogged) {
            IOLog("NCT67XX: VBAT monitor was off, enabled it (0x%X bit 0)\n", vbatCtrlRegValue);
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
        storeVoltage(i, readByte(voltageRegs[i]));
    }
}
