//
//  DimmSensors.hpp
//  AMDRyzenCPUPowerManagement
//
//  Temperatures of memory modules that have a sensor, over the SMBus
//  controller of AMD's chipset. Only with the boot argument -amddimm.
//
//  The bus is the memory's own, and the modules keep on it what the BIOS needs
//  to start: so every transaction here is a read, only at the addresses of the
//  modules' information (0x50-0x57) and of their sensors (0x18-0x1F), and the
//  address is read back from the controller before it starts. The page of the
//  information (0x36, 0x37) and the bus port are never touched: when somebody
//  else has another port selected, there is no reading.
//
//  Registers and steps as in Linux 7.4: i2c-piix4.c (piix4_access_sb800,
//  piix4_transaction), jc42.c for DDR4, spd5118.c for DDR5.
//
//  Kept apart from IOKit so that tests/ can run it against a model of the
//  controller. One thread at a time.
//

#ifndef DimmSensors_hpp
#define DimmSensors_hpp

#include <IOKit/IOLib.h>
#include <architecture/i386/pio.h>
#include <stdint.h>
#include <string.h>

class DimmSensors {
public:
    static constexpr uint32_t kSLOTS = 8;
    static constexpr uint32_t kPASS_MS = 5000;      // between two passes
    static constexpr uint64_t kSTALE_MS = 15000;    // an older reading is none
    static constexpr uint32_t kGIVE_UP = 10;        // passes in a row without the bus
    // A read takes half a millisecond. One that is still going after this
    // never ends, and nothing else is started then.
    static constexpr uint32_t kREAD_LIMIT_MS = 50;
    static constexpr uint32_t kSEMAPHORE_LIMIT_MS = 20;

    enum Kind : uint8_t { kNOT_ASKED = 0, kNO_SENSOR = 1, kDDR4 = 4, kDDR5 = 5 };
    struct Module {
        Kind kind;
        int32_t milliCelsius;
        uint64_t readAtMs;      // 0 = no reading
    };
    Module modules[kSLOTS] {};

    // Set from another thread to end a pass before its next transaction.
    volatile bool cancelled = false;

    // The first four bytes of the FCH's power management block (0xFED80300),
    // which are only read: bus on, its address, the port that is selected.
    void attach(const volatile uint8_t *powerManagement) { pm = powerManagement; }

    bool alive() const { return pm && !dead; }
    // Every slot was asked and there is nothing to read.
    bool nothingThere() const {
        for (const Module &m : modules) if (m.kind != kNO_SENSOR) return false;
        return true;
    }
    // Before a sleep: what was read says nothing about after it.
    void forget() { memset(modules, 0, sizeof(modules)); }

    void read(uint64_t nowMs) {
        for (uint8_t slot = 0; slot < kSLOTS; slot++) {
            if (cancelled || !alive()) return;
            Answer answer = modules[slot].kind == kNOT_ASKED ? identify(slot) : kDONE;
            if (answer != kBUS_NOT_FREE && modules[slot].kind >= kDDR4) answer = readTemperature(slot, nowMs);
            if (answer == kBUS_NOT_FREE) {
                if (!dead && ++failures >= kGIVE_UP) {
                    dead = true;
                    IOLog("AMDRyzenCPUPowerManagement: the memory bus is never free, leaving it alone\n");
                }
                return;
            }
        }
        failures = 0;
    }

private:
    enum Answer : uint8_t { kDONE, kNOBODY, kBUS_NOT_FREE };
    enum Protocol : uint8_t { kBYTE = 0x08, kWORD = 0x0C };
    static constexpr uint16_t kBASE = 0x0B00;
    enum Register : uint16_t {
        kSTATUS = kBASE + 0, kCONTROL = kBASE + 2, kCOMMAND = kBASE + 3, kADDRESS = kBASE + 4,
        kDATA0 = kBASE + 5, kDATA1 = kBASE + 6, kSEMAPHORE = kBASE + 8,
    };
    static constexpr uint8_t kBUSY = 0x01, kNO_ANSWER = 0x04, kCOLLISION = 0x08, kFAILED = 0x10;
    static constexpr uint8_t kSTART = 0x40, kPROTOCOL_MASK = 0x1C;
    static constexpr uint8_t kTAKE = 0x10, kGIVE = 0x20;

    const volatile uint8_t *pm = nullptr;
    bool dead = false;
    uint32_t failures = 0;

    static constexpr bool mayRead(uint8_t address) {
        return (address >= 0x18 && address <= 0x1F) || (address >= 0x50 && address <= 0x57);
    }
    // On, where every Zen has it, and with the modules' port selected.
    bool busAsExpected() const {
        return (pm[0] & 0x10) && pm[1] == (kBASE >> 8) && !(pm[2] & 0x18);
    }

    // The semaphore keeps the firmware out. It does not know of a second
    // driver in the system: that is the caller's to rule out.
    Answer transfer(uint8_t address, uint8_t command, Protocol protocol, uint16_t &value) {
        if (cancelled || !mayRead(address) || !busAsExpected()) return kBUS_NOT_FREE;
        uint8_t semaphore = inb(kSEMAPHORE);
        for (uint32_t ms = 0;; ms++) {
            outb(kSEMAPHORE, semaphore | kTAKE);
            semaphore = inb(kSEMAPHORE);
            if (semaphore & kTAKE) break;
            if (ms >= kSEMAPHORE_LIMIT_MS || cancelled) return kBUS_NOT_FREE;
            IOSleep(1);
        }
        const Answer answer = transact((uint8_t)(address << 1 | 1), command, protocol, value);
        outb(kSEMAPHORE, semaphore | kGIVE);
        return answer;
    }

    Answer transact(uint8_t readAddress, uint8_t command, Protocol protocol, uint16_t &value) {
        uint8_t status = inb(kSTATUS);
        if (status & kBUSY) return kBUS_NOT_FREE;       // somebody's transaction, not ours to end
        if (status) {
            outb(kSTATUS, status);
            if (inb(kSTATUS)) return kBUS_NOT_FREE;
        }
        outb(kADDRESS, readAddress);
        outb(kCOMMAND, command);
        outb(kCONTROL, protocol);
        // The lowest bit of the address makes it a read. Started with an
        // address somebody else put there, it could be a write.
        if (!ours(readAddress, command, protocol)) return kBUS_NOT_FREE;
        outb(kCONTROL, protocol | kSTART);
        uint32_t ms = 0;
        do {
            IOSleep(1);
            status = inb(kSTATUS);
        } while ((status & kBUSY) && ++ms < kREAD_LIMIT_MS);
        if (status & kBUSY) {
            dead = true;
            IOLog("AMDRyzenCPUPowerManagement: the memory bus does not finish a read, leaving it alone\n");
            return kBUS_NOT_FREE;
        }
        value = inb(kDATA0);
        if (protocol == kWORD) value = (uint16_t)(value | inb(kDATA1) << 8);
        const bool stillOurs = ours(readAddress, command, protocol);
        if (status) outb(kSTATUS, status);
        if ((status & (kCOLLISION | kFAILED)) || !stillOurs) return kBUS_NOT_FREE;
        return status & kNO_ANSWER ? kNOBODY : kDONE;
    }

    bool ours(uint8_t readAddress, uint8_t command, Protocol protocol) const {
        return inb(kADDRESS) == readAddress && inb(kCOMMAND) == command
            && (inb(kCONTROL) & kPROTOCOL_MASK) == protocol && busAsExpected();
    }

    // What sits in a slot, until it was found out once.
    Answer identify(uint8_t slot) {
        const uint8_t module = (uint8_t)(0x50 | slot), sensor = (uint8_t)(0x18 | slot);
        uint16_t first = 0, second = 0;
        Kind kind = kNO_SENSOR;
        Answer answer = transfer(module, 0, kBYTE, first);
        if (answer == kDONE) answer = transfer(module, 1, kBYTE, second);
        if (answer == kDONE && first == 0x51 && second == 0x18) {
            // DDR5: the hub is the sensor too (MR5 bit 1, and MR26 bit 0 when
            // somebody switched it off).
            uint16_t can = 0, off = 0;
            answer = transfer(module, 5, kBYTE, can);
            if (answer == kDONE) answer = transfer(module, 26, kBYTE, off);
            if (answer == kDONE && (can & 0x02) && !(off & 0x01)) kind = kDDR5;
        } else if (answer == kDONE) {
            // DDR4: its kind in byte 2, a sensor in bit 7 of byte 14.
            uint16_t type = 0, has = 0, can = 0, set = 0;
            answer = transfer(module, 2, kBYTE, type);
            if (answer == kDONE && type == 0x0C) answer = transfer(module, 14, kBYTE, has);
            if (answer == kDONE && type == 0x0C && (has & 0x80)) {
                answer = transfer(sensor, 0, kWORD, can);
                if (answer == kDONE) answer = transfer(sensor, 1, kWORD, set);
                // The words come high byte first. Linux's check of a real
                // sensor, and one that is not shut down (bit 8).
                if (answer == kDONE && !(swapped(can) & 0xFF00) && !(swapped(set) & 0xF920)) kind = kDDR4;
            }
        }
        if (answer != kBUS_NOT_FREE) modules[slot].kind = kind;
        return answer;
    }

    Answer readTemperature(uint8_t slot, uint64_t nowMs) {
        Module &m = modules[slot];
        uint16_t word = 0;
        const Answer answer = m.kind == kDDR5 ? transfer((uint8_t)(0x50 | slot), 49, kWORD, word)
                                              : transfer((uint8_t)(0x18 | slot), 5, kWORD, word);
        if (answer != kDONE) return answer;
        const int32_t milli = m.kind == kDDR5 ? signedBits(word >> 2, 11) * 250 : signedBits(swapped(word), 13) * 125 / 2;
        // No module of a running computer is at 0 degrees, or at 125.
        const bool sane = milli >= 1000 && milli < 125000;
        m.milliCelsius = sane ? milli : 0;
        m.readAtMs = sane ? nowMs : 0;
        return kDONE;
    }

    static constexpr uint16_t swapped(uint16_t word) { return (uint16_t)(word << 8 | word >> 8); }
    static constexpr int32_t signedBits(uint32_t value, int bits) {
        const uint32_t sign = 1u << (bits - 1);
        return (int32_t)((value & ((1u << bits) - 1)) ^ sign) - (int32_t)sign;
    }
};

#endif /* DimmSensors_hpp */
