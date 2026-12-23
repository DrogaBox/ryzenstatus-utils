//
//  AsusEC.hpp
//  AMDRyzenCPUPowerManagement
//
//  Sensors that only the embedded controller of some ASUS boards has: the AIO
//  pump, the CPU current, the VRM, chipset and T_Sensor temperatures and the
//  water loop. Nothing is ever written to them.
//
//  The controller is the firmware's, and this reads it the way the firmware's
//  own method UPEC (ACPI device AMW0) does: the same two pairs of ports, the
//  same commands, and the ACPI global lock around all of it. The only byte
//  that is written is the bank of the next read, as UPEC does. UPEC itself is
//  of no use here: it reads the first pair through the ACPI device EC0, which
//  macOS has no driver for, and gets 0xFF from it.
//
//  Kept apart from IOKit so that tests/ can run it against a model of the
//  controller. One thread at a time.
//

#ifndef AsusEC_hpp
#define AsusEC_hpp

#include <IOKit/IOLib.h>
#include <architecture/i386/pio.h>
#include <stdint.h>
#include <string.h>

class AsusEC {
public:
    // What every ACPI method that reads the controller holds meanwhile.
    struct Lock {
        virtual bool take() = 0;
        virtual void give() = 0;
    protected:
        ~Lock() = default;
    };

    enum Unit : uint8_t { kCELSIUS = 1, kRPM = 2, kAMPERE = 3, kFLOW = 4 };
    enum Status : uint8_t {
        kNO_READING = 0,    // not read yet, or a value that makes no sense
        kVALID = 1,
        kNEVER_TURNED = 2,  // reads 0 and has not turned since boot: most likely nothing connected
    };
    enum Port : uint8_t { kPORT_62 = 0, kPORT_68 = 1, kPORTS = 2 };

    struct Sensor {
        const char *name;
        Unit unit;
        Port port;
        uint8_t bank;
        uint8_t reg;            // the high byte when it has two
        uint8_t bytes;
        uint16_t least, most;   // outside of this it is not a reading
        bool slow;              // every kSLOW_EVERY-th pass is enough
    };
    // From UPEC of the ROG CROSSHAIR VII HERO, BIOS 5901 and 6102; the names
    // are those of the firmware's own list of sensors. The unit of the flow is
    // not stated anywhere: the number is passed on as it is.
    static constexpr Sensor kSENSORS[] = {
        { "AIO Pump",    kRPM,     kPORT_68, 0, 0xB6, 2, 0, 15000, false },
        { "CPU Current", kAMPERE,  kPORT_62, 0, 0xF4, 1, 0, 250,   false },
        { "VRM",         kCELSIUS, kPORT_62, 0, 0x3E, 1, 1, 120,   true },
        { "Chipset",     kCELSIUS, kPORT_62, 0, 0x3A, 1, 1, 120,   true },
        { "T_Sensor",    kCELSIUS, kPORT_62, 0, 0x3D, 1, 1, 120,   true },
        { "Water In",    kCELSIUS, kPORT_68, 1, 0x0D, 1, 1, 120,   true },
        { "Water Out",   kCELSIUS, kPORT_68, 1, 0x0B, 1, 1, 120,   true },
        { "Water Flow",  kFLOW,    kPORT_68, 0, 0xB4, 2, 0, 0xFFFE, true },
    };
    static constexpr uint32_t kCOUNT = sizeof(kSENSORS) / sizeof(kSENSORS[0]);

    static constexpr uint32_t kPASS_MS = 2000;      // between two passes
    static constexpr uint32_t kSLOW_EVERY = 3;      // temperatures: every 6 s
    static constexpr uint64_t kSTALE_MS = 15000;    // an older reading is none
    // One step of the controller takes some microseconds, some milliseconds
    // at worst. A pass gives up long before anybody could notice the lock.
    static constexpr uint32_t kSPIN_US = 200;
    static constexpr uint32_t kSTEP_MS = 20;
    static constexpr uint32_t kPASS_LIMIT_MS = 200;
    static constexpr uint32_t kGIVE_UP = 10;        // failures in a row

    // The boards whose firmware was read. Others have other registers.
    static bool knownBoard(const char *vendor, const char *name) {
        return !strcmp(vendor, "ASUSTeK COMPUTER INC.") && !strcmp(name, "ROG CROSSHAIR VII HERO");
    }
    // The firmware's methods that prove the map below is still the one it uses.
    static constexpr const char *kMETHODS[] = { "UPEC", "REC1", "REC2", "WECB" };

    struct Reading {
        uint16_t value;
        uint8_t status;
        uint64_t readAtMs;      // 0 = never
    };
    Reading readings[kCOUNT] {};

    // Set from another thread to end a pass before its next sensor. Never in
    // the middle of one: the answer nobody fetched would be the firmware's
    // next one.
    volatile bool cancelled = false;

    // A port somebody else drives stays untouched.
    void leaveAlone(Port port) { off[port] = true; }
    bool alive() const { return !(off[kPORT_62] && off[kPORT_68]); }

    // Before a sleep: what was read says nothing about after it.
    void forget() {
        memset(readings, 0, sizeof(readings));
        pass = 0;
    }

    // One pass under the lock. False when the lock was not free.
    bool read(Lock &lock, uint64_t nowMs) {
        if (cancelled || !lock.take()) return false;
        const bool slow = pass++ % kSLOW_EVERY == 0;
        sleptMs = 0;
        for (uint8_t p = 0; p < kPORTS; p++) {
            // The pump first.
            const Port port = p == 0 ? kPORT_68 : kPORT_62;
            if (off[port]) continue;
            if (port == kPORT_68 ? readPort68(slow, nowMs) : readPort62(slow, nowMs)) {
                failures[port] = 0;
            } else if (++failures[port] >= kGIVE_UP) {
                off[port] = true;
                IOLog("AMDRyzenCPUPowerManagement: the board controller does not answer at port 0x%X, leaving it alone\n",
                      kPORT_AT[port].data);
            }
        }
        lock.give();
        return true;
    }

private:
    struct PortAt { uint16_t data, command; uint8_t readCommand, writeCommand; };
    static constexpr PortAt kPORT_AT[kPORTS] = {
        { 0x62, 0x66, 0x80, 0x81 },     // EC0, behind REC1 and WECB (ACPI 12.3: RD_EC, WR_EC)
        { 0x68, 0x6C, 0x90, 0x91 },     // REC2
    };
    static constexpr uint8_t kOUTPUT_FULL = 0x01, kINPUT_FULL = 0x02;
    static constexpr uint8_t kBANK_REGISTER = 0xFF;

    bool off[kPORTS] {};
    uint32_t failures[kPORTS] {};
    uint32_t pass = 0;
    uint32_t sleptMs = 0;
    uint32_t turned = 0;        // sensors seen above 0 since boot

    bool waitFor(const PortAt &at, uint8_t bit, uint8_t value) {
        for (uint32_t us = 0; us < kSPIN_US; us += 10) {
            const uint8_t status = inb(at.command);
            if (status == 0xFF) return false;       // nobody there
            if ((status & bit) == value) return true;
            IODelay(10);
        }
        for (uint32_t ms = 0; ms < kSTEP_MS && sleptMs < kPASS_LIMIT_MS; ms++, sleptMs++) {
            IOSleep(1);
            if ((inb(at.command) & bit) == value) return true;
        }
        return false;
    }

    bool send(const PortAt &at, uint16_t port, uint8_t value) {
        if (!waitFor(at, kINPUT_FULL, 0)) return false;
        outb(port, value);
        return true;
    }

    bool selectBank(const PortAt &at, uint8_t bank) {
        return send(at, at.command, at.writeCommand) && send(at, at.data, kBANK_REGISTER) && send(at, at.data, bank);
    }

    bool readByte(const PortAt &at, uint8_t reg, uint8_t &value) {
        // An answer that came after its question was given up would be taken
        // for this one's.
        for (int i = 0; i < 4 && (inb(at.command) & kOUTPUT_FULL); i++) { (void)inb(at.data); IODelay(10); }
        if (!send(at, at.command, at.readCommand) || !send(at, at.data, reg)
            || !waitFor(at, kOUTPUT_FULL, kOUTPUT_FULL)) return false;
        value = inb(at.data);
        return true;
    }

    // UPEC selects the bank before every byte it reads at 0x68.
    bool readRegister(const Sensor &sensor, uint8_t reg, uint8_t &value) {
        const PortAt &at = kPORT_AT[sensor.port];
        return (sensor.port != kPORT_68 || selectBank(at, sensor.bank)) && readByte(at, reg, value);
    }

    bool readSensor(uint32_t i, uint64_t nowMs) {
        const Sensor &sensor = kSENSORS[i];
        uint8_t high = 0, low = 0;
        if (sensor.bytes == 1) {
            if (!readRegister(sensor, sensor.reg, low)) return false;
        } else {
            uint8_t again = 0;
            if (!readRegister(sensor, sensor.reg, high) || !readRegister(sensor, (uint8_t)(sensor.reg + 1), low)
                || !readRegister(sensor, sensor.reg, again)) return false;
            if (again != high) {    // it changed between both halves
                high = again;
                if (!readRegister(sensor, (uint8_t)(sensor.reg + 1), low)) return false;
            }
        }
        const uint16_t value = (uint16_t)(high << 8 | low);
        const bool rotor = sensor.unit == kRPM || sensor.unit == kFLOW;
        const bool sane = value >= sensor.least && value <= sensor.most;
        if (sane && value) turned |= 1u << i;
        readings[i].value = sane ? value : 0;
        readings[i].status = !sane ? kNO_READING : rotor && !(turned & 1u << i) ? kNEVER_TURNED : kVALID;
        readings[i].readAtMs = nowMs;
        return true;
    }

    bool readGroup(Port port, uint8_t bank, bool slow, uint64_t nowMs) {
        for (uint32_t i = 0; i < kCOUNT; i++) {
            const Sensor &sensor = kSENSORS[i];
            if (cancelled || sensor.port != port || sensor.bank != bank || (sensor.slow && !slow)) continue;
            if (!readSensor(i, nowMs)) return false;
        }
        return true;
    }

    // Bank 1 first, so the controller is left in bank 0, as UPEC leaves it.
    bool readPort68(bool slow, uint64_t nowMs) {
        const bool done = readGroup(kPORT_68, 1, slow, nowMs) && readGroup(kPORT_68, 0, slow, nowMs);
        if (slow && (!done || cancelled)) selectBank(kPORT_AT[kPORT_68], 0);
        return done;
    }

    bool readPort62(bool slow, uint64_t nowMs) {
        const PortAt &at = kPORT_AT[kPORT_62];
        uint8_t bank = 0;
        if (!readByte(at, kBANK_REGISTER, bank) || bank > 0x0F) return false;
        if (bank != 0 && !selectBank(at, 0)) return false;
        const bool done = readGroup(kPORT_62, 0, slow, nowMs);
        if (bank != 0) selectBank(at, bank);
        return done;
    }
};

#endif /* AsusEC_hpp */
