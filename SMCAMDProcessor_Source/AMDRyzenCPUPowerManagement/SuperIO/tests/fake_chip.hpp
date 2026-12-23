//
//  A Super I/O chip behind its real ports, for tests of the drivers: the
//  configuration pair at 0x2E or 0x4E with its unlock keys, and the hardware
//  monitor with its banks at base + 5..6 (an EC chip has pages, at base + 0..2,
//  the window the driver uses). It records every register read and
//  written and counts the port accesses, which is what a pass costs on the
//  LPC bus (about 1 us each).
//

#pragma once
#include <IOKit/IOLib.h>
#include <architecture/i386/pio.h>
#include <map>
#include <stdarg.h>
#include <stdio.h>
#include <string>
#include <utility>
#include <vector>

enum class Maker { Nuvoton, NuvotonEC, ITE };

struct FakeChip {
    static constexpr uint16_t kBase = 0x290;

    Maker maker = Maker::Nuvoton;
    uint16_t configPort = 0x2E;

    // Configuration space.
    bool configOpen = false;
    uint8_t configIndex = 0;
    uint8_t logicalDevice = 0;
    std::vector<uint8_t> keys;
    std::map<uint16_t, uint8_t> config;     // logical device << 8 | register; global ones under 0xFF

    // Hardware monitor. Register addresses are bank << 8 | register.
    uint8_t index = 0;
    uint8_t bankRegister = 0;
    uint8_t page = 0;
    bool pageUnlocked = false;
    std::map<uint16_t, uint8_t> monitor;
    bool monitorLocked = false;             // I/O-space lock: reads 0xFF, writes lost

    // What happened.
    long portAccesses = 0;
    std::vector<std::pair<uint16_t, uint8_t>> writes;   // monitor registers, the bank register aside
    std::vector<uint16_t> reads;
    std::vector<std::pair<uint16_t, uint8_t>> configWrites;
    int sharedAccesses = 0;                 // monitor accesses while the EC could reach the chip too
    std::vector<std::string> log;
    void (*onDelay)(FakeChip &, unsigned microseconds) = nullptr;
    long delayedMicroseconds = 0;
    // An EC chip opens its fan commands 1 ms after a request (0x80 in 0xA01),
    // and drops any that comes sooner or after the request is closed (0x40).
    long requestedAt = -1;
    int droppedCommands = 0;

    void forgetHistory() {
        portAccesses = 0;
        writes.clear(); reads.clear(); configWrites.clear();
        sharedAccesses = 0;
        delayedMicroseconds = 0;
    }

    uint16_t configKey(uint8_t reg) const { return reg < 0x30 ? (uint16_t)(0xFF00 | reg) : (uint16_t)(logicalDevice << 8 | reg); }
    void setId(uint16_t id) { config[0xFF20] = (uint8_t)(id >> 8); config[0xFF21] = (uint8_t)id; }
    void setBase(uint8_t device, uint8_t reg = 0x60) {
        config[(uint16_t)(device << 8 | reg)] = kBase >> 8;
        config[(uint16_t)(device << 8 | (reg + 1))] = kBase & 0xFF;
    }

    uint8_t bankShift() const { return maker == Maker::ITE ? 5 : 0; }
    uint8_t bankRegisterIndex() const { return maker == Maker::ITE ? 0x06 : 0x4E; }
    uint16_t monitorAddress() const {
        const uint8_t bank = maker == Maker::ITE ? (bankRegister >> 5) & 3 : bankRegister & 0x0F;
        return (uint16_t)(bank << 8 | index);
    }

    void out(uint16_t port, uint8_t value) {
        portAccesses++;
        if (port == configPort) return configSelect(value);
        if (port == configPort + 1) return configWrite(value);
        if (maker == Maker::NuvotonEC) {
            if (port == kBase + 0) {
                if (value == 0xFF) pageUnlocked = true;
                else if (pageUnlocked) { page = value; pageUnlocked = false; }
            }
            if (port == kBase + 1) index = value;
            if (port == kBase + 2) monitorWrite(value);
            return;
        }
        if (port == kBase + 5) { index = value; return; }
        if (port == kBase + 6) return monitorWrite(value);
    }

    uint8_t in(uint16_t port) {
        portAccesses++;
        if (port == configPort + 1) {
            if (!configOpen) return 0xFF;
            const auto it = config.find(configKey(configIndex));
            return it == config.end() ? 0 : it->second;
        }
        if (port == kBase + (maker == Maker::NuvotonEC ? 2 : 6)) return monitorRead();
        return 0xFF;
    }

    void configSelect(uint8_t value) {
        if (!configOpen) {
            keys.push_back(value);
            const size_t n = keys.size();
            if (maker != Maker::ITE && n >= 2 && keys[n - 1] == 0x87 && keys[n - 2] == 0x87) configOpen = true;
            if (maker == Maker::ITE && n >= 4 && keys[n - 4] == 0x87 && keys[n - 3] == 0x01 && keys[n - 2] == 0x55
                && keys[n - 1] == (configPort == 0x4E ? 0xAA : 0x55)) configOpen = true;
            if (configOpen) keys.clear();
            return;
        }
        if (maker != Maker::ITE && value == 0xAA) { configOpen = false; return; }
        configIndex = value;
    }

    void configWrite(uint8_t value) {
        if (!configOpen) return;
        if (maker == Maker::ITE && configIndex == 0x02 && (value & 0x02)) { configOpen = false; return; }
        if (configIndex == 0x07) { logicalDevice = value; return; }
        config[configKey(configIndex)] = value;
        configWrites.push_back({ configKey(configIndex), value });
    }

    // The board's embedded controller reaches the ITE monitor over SMBus
    // while bit 2 of configuration register 0xF3 is set.
    void noteSharing() { if (maker == Maker::ITE && (config[0x04F3] & 0x04)) sharedAccesses++; }

    uint8_t monitorRead() {
        if (monitorLocked) return 0xFF;
        noteSharing();
        if (maker != Maker::NuvotonEC && index == bankRegisterIndex()) return bankRegister;
        const uint16_t address = maker == Maker::NuvotonEC ? (uint16_t)(page << 8 | index) : monitorAddress();
        reads.push_back(address);
        const auto it = monitor.find(address);
        return it == monitor.end() ? 0 : it->second;
    }

    void monitorWrite(uint8_t value) {
        if (monitorLocked) return;
        noteSharing();
        if (maker != Maker::NuvotonEC && index == bankRegisterIndex()) { bankRegister = value; return; }
        const uint16_t address = maker == Maker::NuvotonEC ? (uint16_t)(page << 8 | index) : monitorAddress();
        if (maker == Maker::NuvotonEC) {
            if (address == 0xA01) requestedAt = value & 0x80 ? delayedMicroseconds : -1;
            if (address >= 0xA28 && address < 0xA30 && (requestedAt < 0 || delayedMicroseconds - requestedAt < 1000)) {
                droppedCommands++;
                return;
            }
        }
        monitor[address] = value;
        writes.push_back({ address, value });
    }
};

static FakeChip gChip;

void outb(i386_ioport_t port, uint8_t value) { gChip.out(port, value); }
uint8_t inb(i386_ioport_t port) { return gChip.in(port); }
void IODelay(unsigned microseconds) {
    gChip.delayedMicroseconds += microseconds;
    if (gChip.onDelay) gChip.onDelay(gChip, microseconds);
}
void IOSleep(unsigned milliseconds) { IODelay(milliseconds * 1000); }
void IOLog(const char *format, ...) {
    char line[512];
    va_list args;
    va_start(args, format);
    vsnprintf(line, sizeof(line), format, args);
    va_end(args);
    gChip.log.push_back(line);
}

static int gChecks, gFailures;
#define CHECK(condition, ...) do { \
    gChecks++; \
    if (!(condition)) { gFailures++; printf("FAIL %s:%d: ", __FILE__, __LINE__); printf(__VA_ARGS__); printf("\n"); } \
} while (0)
