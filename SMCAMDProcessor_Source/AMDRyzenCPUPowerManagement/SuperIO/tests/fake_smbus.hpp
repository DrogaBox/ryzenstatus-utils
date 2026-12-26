//
//  The SMBus controller of AMD's chipset behind its ports at 0xB00, with
//  memory modules on the bus, for tests of DimmSensors and its worker. A
//  transaction runs with what the registers hold when the start bit is
//  written, so one that is not a read ends up in `writes`.
//

#pragma once
#include <IOKit/IOLib.h>
#include <architecture/i386/pio.h>
#include <map>
#include <string>
#include <vector>

struct FakeSMBus {
    // 0xFED80300: bus on, 0xB00, port 0.
    volatile uint8_t pm[4] = { 0x91, 0x0B, 0x00, 0x00 };
    std::map<uint8_t, std::map<uint8_t, uint8_t>> bytes;        // address, register
    std::map<uint8_t, std::map<uint8_t, uint16_t>> words;       // as the bus sends them, low byte first

    uint8_t status = 0, control = 0, command = 0, address = 0, data0 = 0, data1 = 0;
    bool firmwareHasIt = false, held = false;
    bool hung = false;              // a transaction never ends
    long nowUs = 1000000, endsAt = 0;
    uint8_t outcome = 0;

    // What happened.
    long accesses = 0, transactions = 0;
    std::vector<uint8_t> writes, addresses;
    int withoutSemaphore = 0, whileBusy = 0;
    // Called before each port access: somebody else at work.
    void (*meanwhile)(FakeSMBus &, uint16_t port, bool out) = nullptr;

    void forgetHistory() { accesses = transactions = 0; writes.clear(); addresses.clear(); withoutSemaphore = whileBusy = 0; }

    void settle() {
        if (!(status & 0x01) || hung || nowUs < endsAt) return;
        status = outcome;
    }
    void start() {
        transactions++;
        if (!held) withoutSemaphore++;
        if (status & 0x01) whileBusy++;
        const uint8_t who = address >> 1;
        addresses.push_back(who);
        if (!(address & 1)) { writes.push_back(who); }
        const uint8_t protocol = control & 0x1C;
        outcome = 0x02;
        if (pm[2] & 0x18) {
            outcome = 0x04;         // nobody on that port
        } else if (protocol == 0x08 && bytes.count(who)) {
            data0 = bytes[who][command];
        } else if (protocol == 0x0C && (words.count(who) || bytes.count(who))) {
            const uint16_t w = words[who].count(command) ? words[who][command]
                : (uint16_t)(bytes[who][command] | bytes[who][(uint8_t)(command + 1)] << 8);
            data0 = (uint8_t)w; data1 = (uint8_t)(w >> 8);
        } else {
            outcome = 0x04;
        }
        status = 0x01;
        endsAt = nowUs + 500;
    }

    void out(uint16_t port, uint8_t value) {
        accesses++;
        if (meanwhile) meanwhile(*this, port, true);
        settle();
        switch (port - 0xB00) {
            case 0: status = (uint8_t)(status & ~(value & 0xFE)); break;
            case 2: control = (uint8_t)(value & ~0x40); if (value & 0x40) start(); break;
            case 3: command = value; break;
            case 4: address = value; break;
            case 8:
                if (value & 0x20) held = false;
                else if ((value & 0x10) && !firmwareHasIt) held = true;
                break;
        }
    }
    uint8_t in(uint16_t port) {
        accesses++;
        if (meanwhile) meanwhile(*this, port, false);
        settle();
        switch (port - 0xB00) {
            case 0: return status;
            case 2: return control;
            case 3: return command;
            case 4: return address;
            case 5: return data0;
            case 6: return data1;
            case 8: return held ? 0x10 : 0x00;
        }
        return 0xFF;
    }

    static uint16_t swapped(uint16_t w) { return (uint16_t)(w << 8 | w >> 8); }
    // `eighths`: of a degree; the sensor has sixteenths.
    void addDDR4(uint8_t slot, int eighths, bool sensor = true) {
        bytes[0x50 | slot] = { { 0, 0x23 }, { 1, 0x12 }, { 2, 0x0C }, { 14, (uint8_t)(sensor ? 0x80 : 0x00) } };
        if (!sensor) return;
        words[0x18 | slot] = { { 0, swapped(0x00EF) }, { 1, swapped(0x0000) }, { 6, swapped(0x104A) } };
        setDDR4(slot, eighths);
    }
    void setDDR4(uint8_t slot, int eighths) { words[0x18 | slot][5] = swapped((uint16_t)(0xC000 | ((eighths * 2) & 0x1FFF))); }
    void addDDR5(uint8_t slot, int quarters) {
        const uint16_t w = (uint16_t)((quarters << 2) & 0x1FFC);
        bytes[0x50 | slot] = { { 0, 0x51 }, { 1, 0x18 }, { 5, 0x03 }, { 26, 0x00 }, { 49, (uint8_t)w }, { 50, (uint8_t)(w >> 8) } };
    }
};

static FakeSMBus gBus;
static std::vector<std::string> gLog;

void outb(i386_ioport_t port, uint8_t value) { gBus.out(port, value); }
uint8_t inb(i386_ioport_t port) { return gBus.in(port); }
void IODelay(unsigned us) { gBus.nowUs += us; }
void IOSleep(unsigned ms) { gBus.nowUs += 1000L * ms; }

static int gChecks, gFailures;
#define CHECK(condition, ...) do { \
    gChecks++; \
    if (!(condition)) { gFailures++; printf("FAIL %s:%d: ", __FILE__, __LINE__); printf(__VA_ARGS__); printf("\n"); } \
} while (0)
