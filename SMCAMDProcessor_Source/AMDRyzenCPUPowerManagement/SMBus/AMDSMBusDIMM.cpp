//
//  AMDSMBusDIMM.cpp
//  AMDRyzenCPUPowerManagement
//
//  Read-only AMD FCH SMBus (1022:790b) + JEDEC JC42.4 (DDR4) & SPD5118 (DDR5)
//  DIMM temperature sensor reader + SPD diagnostics.
//

#include "AMDSMBusDIMM.hpp"
#include <stddef.h>

#ifndef AMDSMBUS_HOST_TEST
#include <IOKit/IOLib.h>
#include <IOKit/IOMemoryDescriptor.h>
#include <IOKit/IOService.h>
#include <IOKit/pci/IOPCIDevice.h>
#include <architecture/i386/pio.h>
#include <libkern/libkern.h>
#endif

namespace {

struct JC42ChipId {
    uint16_t manid;
    uint16_t devid;
    uint16_t devidMask;
};

static constexpr JC42ChipId kJC42Chips[] = {
    { 0x11D4, 0x0801, 0xFFFF }, // Analog Devices ADT7408
    { 0x001F, 0x8201, 0xFFFF }, // Atmel AT30TS00
    { 0x1114, 0x2200, 0xFF00 }, // Atmel TSE2004
    { 0x1C68, 0x2200, 0xFF00 }, // Giantec TSE2004
    { 0x132D, 0x3300, 0xFF00 }, // Giantec GT34TS02
    { 0x00B3, 0x2200, 0xFF00 }, // IDT TSE2004
    { 0x00B3, 0x2900, 0xFF00 }, // IDT TS3000 / TSE2002
    { 0x00B3, 0x3000, 0xFF00 }, // IDT TS3001
    { 0x004D, 0x3E00, 0xFFFF }, // Maxim MAX6604
    { 0x0054, 0x0200, 0xFFFC }, // Microchip MCP9804
    { 0x0054, 0x0400, 0xFFFC }, // Microchip MCP9808
    { 0x0054, 0x2000, 0xFFFC }, // Microchip MCP98242
    { 0x0054, 0x2100, 0xFFFC }, // Microchip MCP98243
    { 0x0054, 0x2200, 0xFF00 }, // Microchip TSE2004
    { 0x0054, 0x0000, 0xFFFE }, // Microchip MCP9843 / MCP9805
    { 0x1131, 0xA200, 0xFFFC }, // NXP SE97
    { 0x1131, 0xA100, 0xFFFC }, // NXP SE98
    { 0x1B09, 0x0800, 0xFFE0 }, // ON Semi CAT6095 / CAT34TS02
    { 0x1B09, 0x0A00, 0xFFF0 }, // ON Semi CAT34TS02C
    { 0x1B09, 0x2200, 0xFF00 }, // ON Semi TSE2004
    { 0x1C85, 0x2200, 0xFF00 }, // Seiko Instruments TSE2004
    { 0x104A, 0x0101, 0xFFFF }, // STMicro STTS424
    { 0x104A, 0x0000, 0xFFFE }, // STMicro STTS424E
    { 0x104A, 0x0300, 0xFFFF }, // STMicro STTS2002
    { 0x104A, 0x2200, 0xFF00 }, // STMicro TSE2004
    { 0x104A, 0x0200, 0xFFFF }, // STMicro STTS3000
};

#ifndef AMDSMBUS_HOST_TEST
static constexpr uint16_t kJC42_CAP_RANGE    = (1u << 2);
static constexpr uint16_t kJC42_CFG_SHUTDOWN = (1u << 8);
#endif
static constexpr uint16_t kJC42_ALARM_MIN    = (1u << 13);
static constexpr uint16_t kJC42_ALARM_MAX    = (1u << 14);
static constexpr uint16_t kJC42_ALARM_CRIT   = (1u << 15);
static constexpr uint16_t kTSE2004_DEVID     = 0x2200;
static constexpr uint16_t kTSE2004_MASK      = 0xFF00;

} // namespace

bool AMDSMBusDIMM::matchJC42Chip(uint16_t cap, uint16_t config, uint16_t manid, uint16_t devid) {
    if ((cap & 0xFF00u) != 0 || (config & 0xF820u) != 0)
        return false;
    if ((devid & kTSE2004_MASK) == kTSE2004_DEVID && (cap & 0x0062u) != 0x0062u)
        return false;
    for (size_t i = 0; i < sizeof(kJC42Chips) / sizeof(kJC42Chips[0]); i++) {
        if (manid == kJC42Chips[i].manid && (devid & kJC42Chips[i].devidMask) == kJC42Chips[i].devid)
            return true;
    }
    return false;
}

bool AMDSMBusDIMM::decodeJC42TempDeciC(uint16_t rawWord, bool extended, int16_t &deciC, uint8_t &alarmFlags) {
    alarmFlags = 0;
    if (rawWord & kJC42_ALARM_MIN)  alarmFlags |= kFLAG_ALARM_MIN;
    if (rawWord & kJC42_ALARM_MAX)  alarmFlags |= kFLAG_ALARM_MAX;
    if (rawWord & kJC42_ALARM_CRIT) alarmFlags |= kFLAG_ALARM_CRIT;

    int32_t raw = (int32_t)(rawWord & 0x1FFFu);
    if (raw & 0x1000) raw -= 0x2000;
    int32_t mC = (raw * 125) / 2;
    int32_t minMC = extended ? -40000 : -5000;
    if (mC < minMC || mC > 125000)
        return false;
    deciC = (int16_t)(mC / 100);
    return true;
}

bool AMDSMBusDIMM::decodeSPD5118TempDeciC(uint16_t rawWordLE, uint8_t statusByte, int16_t &deciC, uint8_t &alarmFlags) {
    alarmFlags = 0;
    if (statusByte & 0x02u) alarmFlags |= kFLAG_ALARM_MIN;
    if (statusByte & 0x01u) alarmFlags |= kFLAG_ALARM_MAX;
    if (statusByte & 0x0Cu) alarmFlags |= kFLAG_ALARM_CRIT;

    // Exact Linux spd5118_temp_from_reg(): 11-bit signed two's complement at bits [12:2], 0.25 C/LSB.
    int32_t raw = (int32_t)((rawWordLE >> 2) & 0x07FFu);
    if (raw & 0x0400) raw -= 0x0800;
    int32_t mC = raw * 250;
    if (mC < -40000 || mC > 125000)
        return false;
    deciC = (int16_t)(mC / 100);
    return true;
}

const char *AMDSMBusDIMM::manufacturerName(uint16_t manid) {
    switch (manid) {
        case 0x11D4: return "ADI";
        case 0x001F:
        case 0x1114: return "Atmel";
        case 0x1C68:
        case 0x132D: return "Giantec";
        case 0x00B3: return "IDT";
        case 0x004D: return "Maxim";
        case 0x0054: return "Microchip";
        case 0x1131: return "NXP";
        case 0x1B09: return "ON";
        case 0x1C85: return "Seiko";
        case 0x104A: return "ST";
        default:     return "JC42";
    }
}

AMDSMBusDIMM::~AMDSMBusDIMM() {
    teardown();
}

void AMDSMBusDIMM::teardown() {
    controllerReady = false;
    sensorCount = 0;
    smba = 0;
#ifndef AMDSMBUS_HOST_TEST
    if (fchPmMap) {
        static_cast<IOMemoryMap *>(fchPmMap)->release();
        fchPmMap = nullptr;
    }
    fchPmRegs = nullptr;
#endif
}

#ifndef AMDSMBUS_HOST_TEST

uint8_t AMDSMBusDIMM::readFchPmByte(uint8_t offset) {
    if (useMMIO && fchPmRegs) return fchPmRegs[offset];
    outb(kSB800_SMB_IDX, offset);
    return inb(kSB800_SMB_DATA);
}

void AMDSMBusDIMM::writeFchPmByte(uint8_t offset, uint8_t val) {
    if (useMMIO && fchPmRegs) { fchPmRegs[offset] = val; return; }
    outb(kSB800_SMB_IDX, offset);
    outb(kSB800_SMB_DATA, val);
}

uint8_t AMDSMBusDIMM::selectPort(uint8_t portBits) {
    uint8_t cur = readFchPmByte(portSelReg);
    uint8_t prev = (uint8_t)(cur & portSelMask);
    if (prev != (portBits & portSelMask)) {
        writeFchPmByte(portSelReg, (uint8_t)((cur & ~portSelMask) | (portBits & portSelMask)));
    }
    return prev;
}

bool AMDSMBusDIMM::acquireAndSelect(uint8_t port, int &savedSem, uint8_t &savedPort) {
    const uint16_t slvCnt = (uint16_t)(smba + kSMBSLVCNT);
    // Match Linux i2c-piix4.c (MAX_TIMEOUT=500, 1 ms sleep) and Apple
    // AppleSMBusControllerICH::acquireHostController (sleeping wait).
    int sem = inb(slvCnt);
    bool gotSem = false;
    for (int i = 0; i < 500; i++) {
        outb(slvCnt, (uint8_t)(sem | 0x10));
        sem = inb(slvCnt);
        if (sem & 0x10) {
            gotSem = true;
            break;
        }
        IOSleep(1);
    }
    if (!gotSem) {
        if (diag.semTimeouts < 255) diag.semTimeouts++;
        return false;
    }
    savedSem = sem;
    savedPort = selectPort((uint8_t)(port << portSelShift));
    return true;
}

void AMDSMBusDIMM::releaseAndRestore(int savedSem, uint8_t savedPort) {
    selectPort(savedPort);
    outb((uint16_t)(smba + kSMBSLVCNT), (uint8_t)(savedSem | 0x20));
}

bool AMDSMBusDIMM::readByteData(uint8_t port, uint8_t addr, uint8_t cmd, uint8_t &outByte) {
    if (!controllerReady || smba == 0) return false;
    int sem = 0;
    uint8_t prevPort = 0;
    if (!acquireAndSelect(port, sem, prevPort)) return false;

    const uint16_t hstSts  = (uint16_t)(smba + kSMBHSTSTS);
    const uint16_t hstCnt  = (uint16_t)(smba + kSMBHSTCNT);
    const uint16_t hstCmd  = (uint16_t)(smba + kSMBHSTCMD);
    const uint16_t hstAdd  = (uint16_t)(smba + kSMBHSTADD);
    const uint16_t hstDat0 = (uint16_t)(smba + kSMBHSTDAT0);

    bool ok = false;
    uint8_t sts = inb(hstSts);
    if (sts != 0x00) { outb(hstSts, sts); sts = inb(hstSts); }
    if (sts == 0x00) {
        outb(hstAdd, (uint8_t)((addr << 1) | 0x01));
        outb(hstCmd, cmd);
        outb(hstCnt, (uint8_t)(kPIIX4_BYTE_DATA | kPIIX4_START));
        IODelay(250);
        int timeout = 0;
        while (timeout < 200 && ((sts = inb(hstSts)) & 0x01)) {
            IODelay(250);
            timeout++;
        }
        if (timeout < 200 && (sts & 0x1C) == 0) {
            outByte = inb(hstDat0);
            ok = true;
        }
        if (inb(hstSts) != 0x00) outb(hstSts, inb(hstSts));
    }
    releaseAndRestore(sem, prevPort);
    return ok;
}

bool AMDSMBusDIMM::readWordSwapped(uint8_t port, uint8_t addr, uint8_t cmd, uint16_t &outWord) {
    if (!controllerReady || smba == 0) return false;
    int sem = 0;
    uint8_t prevPort = 0;
    if (!acquireAndSelect(port, sem, prevPort)) return false;

    const uint16_t hstSts  = (uint16_t)(smba + kSMBHSTSTS);
    const uint16_t hstCnt  = (uint16_t)(smba + kSMBHSTCNT);
    const uint16_t hstCmd  = (uint16_t)(smba + kSMBHSTCMD);
    const uint16_t hstAdd  = (uint16_t)(smba + kSMBHSTADD);
    const uint16_t hstDat0 = (uint16_t)(smba + kSMBHSTDAT0);
    const uint16_t hstDat1 = (uint16_t)(smba + kSMBHSTDAT1);

    bool ok = false;
    uint8_t sts = inb(hstSts);
    if (sts != 0x00) { outb(hstSts, sts); sts = inb(hstSts); }
    if (sts == 0x00) {
        outb(hstAdd, (uint8_t)((addr << 1) | 0x01));
        outb(hstCmd, cmd);
        outb(hstCnt, (uint8_t)(kPIIX4_WORD_DATA | kPIIX4_START));
        IODelay(250);
        int timeout = 0;
        while (timeout < 200 && ((sts = inb(hstSts)) & 0x01)) {
            IODelay(250);
            timeout++;
        }
        if (timeout < 200 && (sts & 0x1C) == 0) {
            uint8_t hi = inb(hstDat0);
            uint8_t lo = inb(hstDat1);
            outWord = (uint16_t)(((uint16_t)hi << 8) | lo);
            ok = true;
        }
        if (inb(hstSts) != 0x00) outb(hstSts, inb(hstSts));
    }
    releaseAndRestore(sem, prevPort);
    return ok;
}

bool AMDSMBusDIMM::probe() {
    teardown();
    diag = {};

    OSDictionary *matching = IOService::serviceMatching("IOPCIDevice");
    if (!matching) return false;
    OSIterator *iter = IOService::getMatchingServices(matching);
    matching->release();
    if (!iter) return false;

    bool found = false;
    uint16_t devId = 0;
    uint8_t revId = 0;
    OSObject *obj = nullptr;
    while ((obj = iter->getNextObject()) != nullptr) {
        IOPCIDevice *pci = OSDynamicCast(IOPCIDevice, obj);
        if (!pci) continue;
        uint16_t vid = pci->extendedConfigRead16(0x00);
        uint16_t did = pci->extendedConfigRead16(0x02);
        if (vid == kAMD_VENDOR_ID && (did == kAMD_KERNCZ_SMBUS_ID || did == kAMD_HUDSON2_SMBUS_ID)) {
            found = true;
            devId = did;
            revId = (uint8_t)(pci->extendedConfigRead32(0x08) & 0xFF);
            break;
        }
    }
    iter->release();

    if (!found) return false;
    diag.found = 1;
    diag.devId = devId;
    diag.revId = revId;

    useMMIO = (devId == kAMD_KERNCZ_SMBUS_ID && revId >= kKERNCZ_MMIO_MIN_REV);
    diag.useMMIO = useMMIO ? 1 : 0;
    if (useMMIO) {
        IOMemoryDescriptor *md = IOMemoryDescriptor::withPhysicalAddress(
            (IOPhysicalAddress)kFCH_PM_BASE, (IOByteCount)kFCH_PM_SIZE, kIODirectionInOut);
        if (!md) return false;
        IOMemoryMap *map = md->createMappingInTask(kernel_task, 0, kIOMapAnywhere | kIOMapInhibitCache);
        md->release();
        if (!map) return false;
        fchPmMap = map;
        fchPmRegs = reinterpret_cast<volatile uint8_t *>(map->getVirtualAddress());
    }

    uint8_t smbEnOffset = 0x2C;
    if ((devId == kAMD_HUDSON2_SMBUS_ID && revId >= 0x41) ||
        (devId == kAMD_KERNCZ_SMBUS_ID  && revId >= 0x49)) {
        smbEnOffset = 0x00;
    }
    uint8_t enLo = readFchPmByte(smbEnOffset);
    uint8_t enHi = readFchPmByte((uint8_t)(smbEnOffset + 1));
    uint8_t enabled = (smbEnOffset == 0x00) ? (enLo & 0x10) : (enLo & 0x01);
    if (!enabled) {
        IOLog("AMDSMBusDIMM: AMD SMBus %04X (rev 0x%02X) disabled by firmware\n", devId, revId);
        return false;
    }
    diag.enabled = 1;

    smba = (smbEnOffset == 0x00)
        ? (uint16_t)((uint16_t)enHi << 8)
        : (uint16_t)((((uint16_t)enHi << 8) | enLo) & 0xFFE0u);
    diag.smba = smba;
    if (smba == 0 || smba == 0xFF00) {
        IOLog("AMDSMBusDIMM: invalid SMBus base 0x%04X\n", smba);
        smba = 0;
        return false;
    }

    if (devId == kAMD_KERNCZ_SMBUS_ID || (devId == kAMD_HUDSON2_SMBUS_ID && revId >= 0x1F)) {
        portSelReg = 0x02; portSelMask = 0x18; portSelShift = 3;
    } else {
        portSelReg = 0x2E; portSelMask = 0x06; portSelShift = 1;
    }
    controllerReady = true;
    IOLog("AMDSMBusDIMM: AMD SMBus %04X rev 0x%02X at 0x%04X (%s, portSel PMx%02X)\n",
          devId, revId, smba, useMMIO ? "MMIO" : "PIO", portSelReg);

    // 1. Read-only SPD probe at 0x50..0x57 on port 0: identify DDR4/DDR5 & TS capability.
    for (uint8_t slot = 0; slot < 8; slot++) {
        uint8_t addr = (uint8_t)(kSPD_ADDR_FIRST + slot);
        uint8_t b0 = 0, b1 = 0, b2 = 0;
        if (!readByteData(0, addr, 0x00, b0)) continue;
        if (!readByteData(0, addr, 0x01, b1)) continue;
        // DDR5 SPD5118 hub: MR0=0x51, MR1=0x18 (Linux spd5118.c).
        if (b0 == 0x51 && b1 == 0x18) {
            diag.spdMask |= (uint8_t)(1u << slot);
            if (diag.ddrType == 0) diag.ddrType = 0x12;
            uint8_t cap = 0, cfg = 0;
            if (readByteData(0, addr, kSPD5118_REG_CAP, cap) && (cap & 0x02u) &&
                sensorCount < kMAX_DIMMS) {
                diag.spdThermalMask |= (uint8_t)(1u << slot);
                readByteData(0, addr, kSPD5118_REG_TEMP_CFG, cfg);
                Sensor &s = sensors[sensorCount++];
                s.port = 0; s.addr = addr; s.manid = 0; s.devid = 0x5118;
                s.deciC = kTEMP_DECI_INVALID;
                s.flags = (uint8_t)(kFLAG_SPD5118 | ((cfg & 0x01u) ? kFLAG_SHUTDOWN : 0));
                snprintf(s.name, sizeof(s.name), "DIMM%d (SPD5118 0x%02X)", sensorCount - 1, addr);
                diag.spd5118Count++;
                IOLog("AMDSMBusDIMM: found %s\n", s.name);
            }
            continue;
        }
        // DDR4 SPD: byte 2 = 0x0C, byte 14 bit 7 = thermal sensor present.
        if (readByteData(0, addr, 0x02, b2) && b2 == 0x0C) {
            diag.spdMask |= (uint8_t)(1u << slot);
            if (diag.ddrType == 0) diag.ddrType = 0x0C;
            uint8_t b14 = 0;
            if (readByteData(0, addr, 14, b14) && (b14 & 0x80u)) {
                diag.spdThermalMask |= (uint8_t)(1u << slot);
            }
        }
    }

    // 2. Read-only JC42.4 scan at 0x18..0x1F across main ports 0 and 1.
    for (uint8_t port = 0; port < 2 && sensorCount < kMAX_DIMMS; port++) {
        for (uint8_t addr = kJC42_ADDR_FIRST; addr <= kJC42_ADDR_LAST && sensorCount < kMAX_DIMMS; addr++) {
            uint16_t cap = 0, cfg = 0, manid = 0, devid = 0;
            if (!readWordSwapped(port, addr, kJC42_REG_CAP, cap)) continue;
            if (!readWordSwapped(port, addr, kJC42_REG_CONFIG, cfg)) continue;
            if (!readWordSwapped(port, addr, kJC42_REG_MANID, manid)) continue;
            if (!readWordSwapped(port, addr, kJC42_REG_DEVID, devid)) continue;
            if (!matchJC42Chip(cap, cfg, manid, devid)) continue;

            Sensor &s = sensors[sensorCount++];
            s.port = port; s.addr = addr; s.manid = manid; s.devid = devid;
            s.deciC = kTEMP_DECI_INVALID; s.flags = 0;
            if (cap & kJC42_CAP_RANGE)    s.flags |= kFLAG_EXTENDED;
            if (cfg & kJC42_CFG_SHUTDOWN) s.flags |= kFLAG_SHUTDOWN;
            snprintf(s.name, sizeof(s.name), "DIMM%d (%s 0x%02X)", sensorCount - 1, manufacturerName(manid), addr);
            diag.jc42Count++;
            IOLog("AMDSMBusDIMM: found %s port %u manid=0x%04X devid=0x%04X%s\n",
                  s.name, port, manid, devid, (s.flags & kFLAG_SHUTDOWN) ? " [shutdown]" : "");
        }
    }

    IOLog("AMDSMBusDIMM: spdMask=0x%02X ddrType=0x%02X tsMask=0x%02X jc42=%u spd5118=%u semTO=%u\n",
          diag.spdMask, diag.ddrType, diag.spdThermalMask, diag.jc42Count, diag.spd5118Count, diag.semTimeouts);

    if (sensorCount > 0) {
        updateTemperatures();
        return true;
    }
    return false;
}

void AMDSMBusDIMM::updateTemperatures() {
    if (!controllerReady || sensorCount <= 0) return;
    for (int i = 0; i < sensorCount; i++) {
        Sensor &s = sensors[i];
        uint8_t baseFlags = (uint8_t)(s.flags & (kFLAG_EXTENDED | kFLAG_SHUTDOWN | kFLAG_SPD5118));
        int16_t deciC = kTEMP_DECI_INVALID;
        uint8_t alarms = 0;
        bool valid = false;

        if (baseFlags & kFLAG_SPD5118) {
            uint8_t lo = 0, hi = 0, sts = 0;
            if (readByteData(s.port, s.addr, kSPD5118_REG_TEMP_LO, lo) &&
                readByteData(s.port, s.addr, kSPD5118_REG_TEMP_HI, hi)) {
                readByteData(s.port, s.addr, kSPD5118_REG_TEMP_STS, sts);
                uint16_t rawLE = (uint16_t)(((uint16_t)hi << 8) | lo);
                valid = decodeSPD5118TempDeciC(rawLE, sts, deciC, alarms);
            }
        } else {
            uint16_t raw = 0;
            if (readWordSwapped(s.port, s.addr, kJC42_REG_TEMP, raw)) {
                valid = decodeJC42TempDeciC(raw, (baseFlags & kFLAG_EXTENDED) != 0, deciC, alarms);
            }
        }
        s.deciC = valid ? deciC : kTEMP_DECI_INVALID;
        s.flags = (uint8_t)(baseFlags | kFLAG_SAMPLED | (valid ? kFLAG_VALID : 0) | alarms);
    }
}

#else

uint8_t AMDSMBusDIMM::readFchPmByte(uint8_t) { return 0; }
void    AMDSMBusDIMM::writeFchPmByte(uint8_t, uint8_t) {}
uint8_t AMDSMBusDIMM::selectPort(uint8_t) { return 0; }
bool    AMDSMBusDIMM::acquireAndSelect(uint8_t, int &, uint8_t &) { return false; }
void    AMDSMBusDIMM::releaseAndRestore(int, uint8_t) {}
bool    AMDSMBusDIMM::readByteData(uint8_t, uint8_t, uint8_t, uint8_t &) { return false; }
bool    AMDSMBusDIMM::readWordSwapped(uint8_t, uint8_t, uint8_t, uint16_t &) { return false; }
bool    AMDSMBusDIMM::probe() { return false; }
void    AMDSMBusDIMM::updateTemperatures() {}

#endif
