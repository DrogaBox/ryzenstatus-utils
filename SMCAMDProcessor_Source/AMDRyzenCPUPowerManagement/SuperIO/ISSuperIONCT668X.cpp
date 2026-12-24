//
//  ISSuperIONCT668X.cpp
//  AMDRyzenCPUPowerManagement
//
//  Created by trulyspinach, modified by Droga (2026) on 5/17/20.
//

#include "ISSuperIONCT668X.hpp"

ISSuperIONCT668X::ISSuperIONCT668X(int psel, uint16_t addr, uint16_t chipIntel, bool altFanMap){
    lpcPortSel = psel;
    chipAddr = addr;
    activeFansOnSystem = NCT668X_MAX_NUMFAN;
    is6687 = (chipIntel & NCT668X_ID_MASK) == CHIP_NCT6687;
    altFanMap6687 = is6687 && altFanMap;
    fanWritesAllowed = !is6687;
    if (is6687) {
        IOLog("NCT6687D: %s fan map, fans read-only\n", altFanMap6687 ? "MSI alternate" : "default");
    }
    // No control-mode backup: setDefaultFanControl() hands a fan back to the
    // EC by writing PWM command 0, which is "automatic" on this family.

    // Which monitoring channels firmware gave to voltages (see the header).
    voltageStep = 1600;  // 16 mV
    voltageCount = 0;
    for (int ch = 0; ch < kMON_CHANNELS && voltageCount < kMAX_VOLTAGES; ch++) {
        const uint8_t src = static_cast<uint8_t>(readByte(static_cast<uint16_t>(kMON_CFG_REG + ch)) & 0x7f);
        // Sources 1-0x18 are the chip's own temperature inputs. Which one the
        // board maker put where is not known, so none carries a role.
        if (src >= 1 && src <= kTEMPERATURE_SOURCES)
            addTemperature(static_cast<uint16_t>(kMON_REG + 2 * ch), kTEMPERATURE_SOURCE_NAMES[src - 1], kTEMP_OTHER);
        if (src < kMON_SRC_VOLTAGE_FIRST || src >= kMON_SRC_VOLTAGE_FIRST + kVOLTAGE_SOURCES)
            continue;
        const int n = src - kMON_SRC_VOLTAGE_FIRST;
        // VCC, VSB, AVSB (0x60-0x62) and VBAT (0x64) are doubled.
        const bool doubled = n <= 2 || n == 4;
        voltageChannel[voltageCount] = static_cast<uint8_t>(ch);
        voltageNames[voltageCount] = kVOLTAGE_SOURCE_NAMES[n];
        voltageFlags[voltageCount] = (uint8_t)(kVOLTAGE_PRESENT | (doubled ? kVOLTAGE_DOUBLED : 0));
        voltageCount++;
    }
    IOLog("NCT668X voltages: %d input(s) assigned by firmware\n", voltageCount);
}

// Super-I/O config mode, as Linux nct6683 superio_enter/superio_exit.
static void superioEnter(i386_ioport_t regport){
    outb(regport, CHIP_SIO_OPEN);
    outb(regport, CHIP_SIO_OPEN);
}

static void superioExit(int portSel){
    const i386_ioport_t regport = ISLPCPort::kREGISTER_PORTS[portSel];
    outb(regport, CHIP_SIO_CLOSE);
    outb(regport, 0x02);
    outb(ISLPCPort::kVALUE_PORTS[portSel], 0x02);
}

// haystack contains needle (DMI_MATCH is a substring match).
static bool containsString(const char *haystack, const char *needle){
    for (; *haystack; haystack++) {
        const char *h = haystack, *n = needle;
        while (*n && *h == *n) { h++; n++; }
        if (!*n) return true;
    }
    return false;
}

bool ISSuperIONCT668X::usesAlternateFanMap6687(const char *boardName){
    if (!boardName || !boardName[0]) return false;
    for (const char *board : kALT_FAN_BOARDS_6687) {
        if (containsString(boardName, board)) return true;
    }
    return false;
}

ISSuperIONCT668X* ISSuperIONCT668X::getDevice(uint16_t *chipIntel, bool allowUnlock, const char *boardName){
    IOLog("probe NCT668X\n");

    for (int portSel = 0; portSel < 2; portSel++) {
        superioEnter(ISLPCPort::kREGISTER_PORTS[portSel]);

        const uint8_t idHigh = ISLPCPort::readByte(portSel, ISLPCPort::kCHIP_ID_REG);
        const uint8_t idLow = ISLPCPort::readByte(portSel, ISLPCPort::kCHIP_REVISION_REG);
        const uint16_t chipID = (uint16_t)((idHigh << 8) | idLow);
        *chipIntel = chipID;

        // The low nibble is the silicon revision (Linux SIO_ID_MASK).
        switch (chipID & NCT668X_ID_MASK) {
            case CHIP_NCT6681:
            case CHIP_NCT6683:
            case CHIP_NCT6687:
                break;
            default:
                superioExit(portSel);
                continue;
        }

        IOLog("NCT668X chip identified (id 0x%04X)\n", chipID);
        ISLPCPort::select(portSel, CHIP_HWM_LDN);

        const uint16_t devAddr = ISLPCPort::readWord(portSel, ISLPCPort::kBASE_ADDRESS_REGISTER) & ~7;
        IODelay(10);
        const uint16_t devAddrVerify = ISLPCPort::readWord(portSel, ISLPCPort::kBASE_ADDRESS_REGISTER) & ~7;
        if (devAddrVerify != devAddr) {
            IOLog("NCT668X address verification failed: 0x%X != 0x%X\n", devAddrVerify, devAddr);
            superioExit(portSel);
            return nullptr;
        }
        IOLog("NCT668X EC address: 0x%X\n", devAddr);

        // Register 0x30 bit 0 activates the EC logical device. Linux nct6683
        // sets it when firmware left it off ("forcibly enabling EC access");
        // that is a firmware-configuration write, so it stays limited to
        // privileged callers like every other unlock in this driver.
        const uint8_t enable = ISLPCPort::readByte(portSel, NCT668X_SIO_REG_ENABLE);
        if (!(enable & 0x01)) {
            if (allowUnlock) {
                IOLog("NCT668X: EC logical device was disabled; enabling it\n");
                ISLPCPort::writeByte(portSel, NCT668X_SIO_REG_ENABLE, enable | 0x01);
            } else {
                IOLog("NCT668X: EC logical device is disabled; readings may be unusable\n");
            }
        }

        superioExit(portSel);
        const bool altFanMap = (chipID & NCT668X_ID_MASK) == CHIP_NCT6687 && usesAlternateFanMap6687(boardName);
        ISSuperIONCT668X *device = new ISSuperIONCT668X(portSel, devAddr, chipID, altFanMap);
        if (device) device->ecEnableRequested = allowUnlock;
        return device;
    }

    return nullptr;
}

// The probe's EC enable again, after a wake.
void ISSuperIONCT668X::resume(){
    if (!ecEnableRequested) return;
    superioEnter(ISLPCPort::kREGISTER_PORTS[lpcPortSel]);
    ISLPCPort::select(lpcPortSel, CHIP_HWM_LDN);
    const uint8_t enable = ISLPCPort::readByte(lpcPortSel, NCT668X_SIO_REG_ENABLE);
    if (!(enable & 0x01)) {
        ISLPCPort::writeByte(lpcPortSel, NCT668X_SIO_REG_ENABLE, enable | 0x01);
    }
    superioExit(lpcPortSel);
}

uint8_t ISSuperIONCT668X::readByte(uint16_t addr){
    outb(chipAddr + EC_BANK_REG_OFFSET, 0xff);
    outb(chipAddr + EC_BANK_REG_OFFSET, static_cast<uint8_t>(addr >> 8));
    outb(chipAddr + EC_INDEX_REG_OFFSET, static_cast<uint8_t>(addr & 0xff));
    return inb(chipAddr + EC_DAT_REG_OFFSET);
}

uint16_t ISSuperIONCT668X::readWord(uint16_t addr){
    // Tear-resistant 16-bit read (same rationale as
    // ISSuperIONCT67XXFamily::readWord): re-read the high byte after the low;
    // persistent disagreement reports the 0xFFFF sentinel for the caller's
    // Plausibility filter to reject.
    for (int attempt = 0; attempt < 3; attempt++) {
        uint8_t hi  = readByte(addr);
        uint8_t lo  = readByte(static_cast<uint16_t>(addr + 1));
        uint8_t hi2 = readByte(addr);
        if (hi == hi2) {
            return (uint16_t)((hi << 8) | lo);
        }
    }
    return 0xFFFF;
}

void ISSuperIONCT668X::writeByte(uint16_t addr, uint8_t val){
    outb(chipAddr + EC_BANK_REG_OFFSET, 0xff);
    outb(chipAddr + EC_BANK_REG_OFFSET, static_cast<uint8_t>(addr >> 8));
    outb(chipAddr + EC_INDEX_REG_OFFSET, static_cast<uint8_t>(addr & 0xff));
    outb(chipAddr + EC_DAT_REG_OFFSET, val);
}

int ISSuperIONCT668X::getNumberOfFans(){
    return activeFansOnSystem;
}

const char *ISSuperIONCT668X::getReadableStringForFan(int fan){
    if (fan < 0 || fan >= activeFansOnSystem) return nullptr;
    if (is6687) return kFAN_READABLE_STRS_6687[fan];
    const int kLabelCount = (int)(sizeof(kFAN_READABLE_STRS) / sizeof(kFAN_READABLE_STRS[0]));
    if (fan >= kLabelCount) return "Fan";
    return kFAN_READABLE_STRS[fan];
}

uint32_t ISSuperIONCT668X::getRPMForFan(int fan){
    if(fan < 0 || fan >= activeFansOnSystem) return 0;
    return static_cast<uint32_t>(fanRPMs[fan]);
}

bool ISSuperIONCT668X::getFanRPMValid(int fan){
    if(fan < 0 || fan >= activeFansOnSystem) return false;
    return fanRPMValid[fan];
}

bool ISSuperIONCT668X::getFanAutoControlMode(int fan){
    if(fan < 0 || fan >= activeFansOnSystem) return 0;
    return fanControlMode[fan] != 0;
}

uint8_t ISSuperIONCT668X::getFanThrottle(int fan){
    if(fan < 0 || fan >= activeFansOnSystem) return 0;
    return fanThrottles[fan];
}

void ISSuperIONCT668X::updateFanRPMS(){
    //
    // Validate every tachometer word before publishing it
    // (same rationale as ISSuperIONCT67XXFamily::updateFanRPMS).
    //
    static const int kMAX_PLAUSIBLE_RPM = 10500;

    for (int i = 0; i < activeFansOnSystem; i++) {
        int v = (int)readWord(fanRPMReg(i));

        if (v == 0xFFFF || v < 0 || v > kMAX_PLAUSIBLE_RPM) {
            fanRPMValid[i] = false;
            continue;
        }

        fanRPMs[i] = v;
        fanRPMValid[i] = true;

        if ((uint32_t)v > fanPeakRPMs[i]) {
            fanPeakRPMs[i] = (uint16_t)v;
        }
    }
}

void ISSuperIONCT668X::updateFanControl(){
    for (int i = 0; i < activeFansOnSystem; i++) {
        if (is6687) {
            // Nothing here drives these fans, so the BIOS has them. The
            // alternate map reads system fans 1-6 duty at 0xE05 down to 0xE00.
            fanControlMode[i] = 1;
            const uint16_t pwmReg = altFanMap6687 && i >= 2
                ? static_cast<uint16_t>(kFAN_PWM_REG_6687_ALT_SYS1 - (i - 2))
                : static_cast<uint16_t>(FAN_PWM_REGS(i));
            fanThrottles[i] = readByte(pwmReg);
        } else {
            uint8_t mode = readByte(static_cast<uint16_t>(FAN_PWMCMD_REGS(i)));
            fanControlMode[i] = (mode == 0) ? 1 : 0;
            // FAN_PWM_REGS: actual PWM duty cycle register.
            // In Auto mode this register should be updated by the EC firmware,
            // but some firmware versions don't update it -> read 0.
            fanThrottles[i] = readByte(static_cast<uint16_t>(FAN_PWM_REGS(i)));
        }

        // Fallback: if register reports 0 but fan is spinning,
        // estimate throttle from RPM/peakRPM ratio.
        // Only estimate from a validated tach sample.
        if (fanThrottles[i] == 0 && fanRPMValid[i] && fanRPMs[i] > 100 && fanPeakRPMs[i] > 200) {
            uint32_t est = (uint32_t)((uint64_t)fanRPMs[i] * 255 / fanPeakRPMs[i]);
            fanThrottles[i] = est > 255 ? 255 : (uint8_t)est;
        }
    }
}

// The EC takes a fan command only after it has answered a request, and Linux
// nct6683 gives it 1 to 2 ms for that. After 50 us, the wait there was here,
// it could still be busy and drop the command. The caller holds superIOLock, a
// mutex: whoever wants the chip meanwhile waits those 2 ms, and the CPU is
// free. The last write also takes the request back, as it must: firmware waits
// for ever on one that is left standing.
void ISSuperIONCT668X::writeFanCommand(int fan, uint8_t command){
    writeByte(FAN_CFG_CTRL_REG, FAN_CFG_REQ);
    IOSleep(kFAN_CFG_WAIT_MS);
    writeByte(static_cast<uint16_t>(FAN_PWMCMD_REGS(fan)), command);
    writeByte(FAN_CFG_CTRL_REG, FAN_CFG_DONE);
}

void ISSuperIONCT668X::overrideFanControl(int fan, uint8_t thr){
    if(fan < 0 || fan >= activeFansOnSystem || !fanWritesAllowed) return;
    writeFanCommand(fan, thr);
    noteFanTaken(fan, thr);
}

void ISSuperIONCT668X::setDefaultFanControl(int fan){
    if(fan < 0 || fan >= activeFansOnSystem || !fanWritesAllowed) return;
    writeFanCommand(fan, 0);
    fanControlMode[fan] = 1;
    noteFanGivenBack(fan);
}

// One byte per assigned channel, in the fan pass and under its lock.
void ISSuperIONCT668X::updateVoltages(){
    for (int i = 0; i < voltageCount; i++) {
        storeVoltage(i, readByte(static_cast<uint16_t>(kMON_REG + 2 * voltageChannel[i])));
    }
}
