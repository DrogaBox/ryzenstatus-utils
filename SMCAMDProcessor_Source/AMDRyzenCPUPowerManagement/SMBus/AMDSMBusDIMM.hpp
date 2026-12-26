//
//  AMDSMBusDIMM.hpp
//  AMDRyzenCPUPowerManagement
//
//  Read-only AMD FCH SMBus (1022:790b / Hudson-2 & Kerncz) + JEDEC JC42.4
//  (DDR4) & SPD5118 (DDR5) DIMM temperature sensor reader + SPD diagnostics.
//
//  Cleanroom reference:
//   - Linux drivers/i2c/busses/i2c-piix4.c & amd-fch.h
//   - Linux drivers/hwmon/jc42.c & drivers/hwmon/spd5118.c
//   - Apple AppleSMBusControllerICH::acquireHostController (24H241)
//
//  Strictly read-only: never force-enables the SMBus controller and never
//  writes JC42/SPD5118 configuration, page-select, or threshold registers.
//  Always restores the prior SB800/Kerncz SMBus port selection and releases
//  the SMBSLVCNT semaphore.
//

#ifndef AMDSMBusDIMM_hpp
#define AMDSMBusDIMM_hpp

#include <stdint.h>

class AMDSMBusDIMM {
public:
    static constexpr int kMAX_DIMMS = 8;
    static constexpr uint8_t kJC42_ADDR_FIRST = 0x18;
    static constexpr uint8_t kJC42_ADDR_LAST  = 0x1F;
    static constexpr uint8_t kSPD_ADDR_FIRST  = 0x50;
    static constexpr uint8_t kSPD_ADDR_LAST   = 0x57;
    static constexpr int16_t kTEMP_DECI_INVALID = (int16_t)-32768;

    // Temperature/status flags (packed into bits 16..23 of selector 112).
    static constexpr uint8_t kFLAG_SAMPLED    = 0x01;
    static constexpr uint8_t kFLAG_VALID      = 0x02;
    static constexpr uint8_t kFLAG_EXTENDED   = 0x04;
    static constexpr uint8_t kFLAG_SHUTDOWN   = 0x08;
    static constexpr uint8_t kFLAG_ALARM_MIN  = 0x10;
    static constexpr uint8_t kFLAG_ALARM_MAX  = 0x20;
    static constexpr uint8_t kFLAG_ALARM_CRIT = 0x40;
    static constexpr uint8_t kFLAG_SPD5118    = 0x80;

    // AMD FCH constants (linux/platform_data/x86/amd-fch.h & i2c-piix4.c).
    static constexpr uint16_t kAMD_VENDOR_ID        = 0x1022;
    static constexpr uint16_t kAMD_KERNCZ_SMBUS_ID  = 0x790B;
    static constexpr uint16_t kAMD_HUDSON2_SMBUS_ID = 0x780B;
    static constexpr uint8_t  kKERNCZ_MMIO_MIN_REV  = 0x51;
    static constexpr uint32_t kFCH_PM_BASE          = 0xFED80300u;
    static constexpr uint32_t kFCH_PM_SIZE          = 8u;
    static constexpr uint16_t kSB800_SMB_IDX        = 0x0CD6u;
    static constexpr uint16_t kSB800_SMB_DATA       = 0x0CD7u;

    // PIIX4 SMBus register offsets from piix4_smba.
    static constexpr uint16_t kSMBHSTSTS  = 0x00;
    static constexpr uint16_t kSMBHSTCNT  = 0x02;
    static constexpr uint16_t kSMBHSTCMD  = 0x03;
    static constexpr uint16_t kSMBHSTADD  = 0x04;
    static constexpr uint16_t kSMBHSTDAT0 = 0x05;
    static constexpr uint16_t kSMBHSTDAT1 = 0x06;
    static constexpr uint16_t kSMBSLVCNT  = 0x08;

    static constexpr uint8_t  kPIIX4_BYTE_DATA = 0x08;
    static constexpr uint8_t  kPIIX4_WORD_DATA = 0x0C;
    static constexpr uint8_t  kPIIX4_START     = 0x40;

    // JC42.4 16-bit big-endian registers (drivers/hwmon/jc42.c).
    static constexpr uint8_t  kJC42_REG_CAP    = 0x00;
    static constexpr uint8_t  kJC42_REG_CONFIG = 0x01;
    static constexpr uint8_t  kJC42_REG_TEMP   = 0x05;
    static constexpr uint8_t  kJC42_REG_MANID  = 0x06;
    static constexpr uint8_t  kJC42_REG_DEVID  = 0x07;

    // DDR5 SPD5118 registers (drivers/hwmon/spd5118.c).
    static constexpr uint8_t  kSPD5118_REG_TYPE_LO  = 0x00; // MR0
    static constexpr uint8_t  kSPD5118_REG_TYPE_HI  = 0x01; // MR1
    static constexpr uint8_t  kSPD5118_REG_CAP      = 0x05; // MR5 (bit 1 = TS support)
    static constexpr uint8_t  kSPD5118_REG_TEMP_CFG = 0x1A; // MR26 (bit 0 = TS disable)
    static constexpr uint8_t  kSPD5118_REG_TEMP_LO  = 0x31; // MR49
    static constexpr uint8_t  kSPD5118_REG_TEMP_HI  = 0x32; // MR50
    static constexpr uint8_t  kSPD5118_REG_TEMP_STS = 0x33; // MR51

    struct Sensor {
        uint8_t  port;
        uint8_t  addr;
        uint16_t manid;
        uint16_t devid;
        int16_t  deciC;
        uint8_t  flags;
        char     name[24];
    };

    struct Diagnostics {
        uint8_t  found;           // 1 if 1022:790b / 780b found on PCI
        uint8_t  enabled;         // 1 if firmware enabled SMBus controller
        uint8_t  useMMIO;         // 1 if FCH PMIO MMIO used (rev >= 0x51)
        uint8_t  revId;           // PCI rev ID
        uint16_t devId;           // PCI device ID
        uint16_t smba;            // SMBus I/O base address (e.g. 0x0B00)
        uint8_t  spdMask;         // bitmask for 0x50..0x57 responding on port 0
        uint8_t  spdThermalMask;  // bitmask for DDR4 byte 14 bit 7 or SPD5118 TS
        uint8_t  ddrType;         // 0x0C = DDR4, 0x12 = DDR5 (first responding slot)
        uint8_t  jc42Count;       // JC42.4 sensors detected
        uint8_t  spd5118Count;    // SPD5118 sensors detected
        uint8_t  semTimeouts;     // SMBSLVCNT semaphore acquisition timeouts (saturated)
    };

    // Pure helpers (unit-testable without hardware or IOKit).
    static bool matchJC42Chip(uint16_t cap, uint16_t config, uint16_t manid, uint16_t devid);
    static bool decodeJC42TempDeciC(uint16_t rawWord, bool extended, int16_t &deciC, uint8_t &alarmFlags);
    static bool decodeSPD5118TempDeciC(uint16_t rawWordLE, uint8_t statusByte, int16_t &deciC, uint8_t &alarmFlags);
    static const char *manufacturerName(uint16_t manid);

    AMDSMBusDIMM() = default;
    ~AMDSMBusDIMM();

    bool probe();
    void teardown();
    void updateTemperatures();

    bool isSupported() const { return controllerReady && sensorCount > 0; }
    bool hasController() const { return diag.found != 0; }
    const Diagnostics &getDiagnostics() const { return diag; }
    int getCount() const { return sensorCount; }
    int16_t getTempDeciC(int i) const {
        return (i >= 0 && i < sensorCount) ? sensors[i].deciC : kTEMP_DECI_INVALID;
    }
    uint8_t getFlags(int i) const {
        return (i >= 0 && i < sensorCount) ? sensors[i].flags : 0;
    }
    uint8_t getAddr(int i) const {
        return (i >= 0 && i < sensorCount) ? sensors[i].addr : 0;
    }
    uint8_t getPort(int i) const {
        return (i >= 0 && i < sensorCount) ? sensors[i].port : 0;
    }
    const char *getName(int i) const {
        return (i >= 0 && i < sensorCount) ? sensors[i].name : "";
    }

private:
#ifndef AMDSMBUS_HOST_TEST
    void *fchPmMap {nullptr};
    volatile uint8_t *fchPmRegs {nullptr};
    bool     useMMIO {false};
    uint8_t  portSelReg {0x02};
    uint8_t  portSelMask {0x18};
    uint8_t  portSelShift {3};
#endif
    bool        controllerReady {false};
    uint16_t    smba {0};
    int         sensorCount {0};
    Sensor      sensors[kMAX_DIMMS] {};
    Diagnostics diag {};

    uint8_t readFchPmByte(uint8_t offset);
    void    writeFchPmByte(uint8_t offset, uint8_t val);
    uint8_t selectPort(uint8_t port);
    bool    acquireAndSelect(uint8_t port, int &savedSem, uint8_t &savedPort);
    void    releaseAndRestore(int savedSem, uint8_t savedPort);
    bool    readByteData(uint8_t port, uint8_t addr, uint8_t cmd, uint8_t &outByte);
    bool    readWordSwapped(uint8_t port, uint8_t addr, uint8_t cmd, uint16_t &outWord);
};

#endif /* AMDSMBusDIMM_hpp */
