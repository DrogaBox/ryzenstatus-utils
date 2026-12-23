//
//  The embedded controller of an ASUS board behind its two pairs of ports,
//  for tests of AsusEC.hpp and of its worker. Each step takes the controller
//  some time, an answer waits until it is fetched, and everything a reader
//  must not do is counted.
//

#pragma once
#include <IOKit/IOLib.h>
#include <architecture/i386/pio.h>
#include <map>
#include <stdint.h>
#include <string>
#include <vector>

struct FakeAsusEC {
    struct Port {
        uint16_t data, command;
        uint8_t read, write;
        Port(uint16_t d, uint16_t c, uint8_t r, uint8_t w) : data(d), command(c), read(r), write(w) {}
        std::map<uint16_t, uint8_t> registers;      // bank << 8 | register
        uint8_t bank = 0;
        bool present = true;
        bool hung = false;                          // takes bytes, answers nothing
        uint32_t stepUs = 30;                       // to digest a byte, to answer one
        // The command under way.
        int state = 0;                              // 0 none, 1 read: register, 2 write: register, 3 write: value
        uint8_t target = 0;
        uint8_t output = 0;
        bool outputFull = false;
        uint64_t inputFullUntil = 0, outputAt = 0;
        // What happened.
        std::vector<std::pair<uint8_t, uint8_t>> writes;    // register, value
        std::vector<uint16_t> reads;
        int overruns = 0;                           // a byte sent before the last was taken
        int lost = 0;                               // an answer nobody fetched
    };
    std::vector<Port> port { { 0x62, 0x66, 0x80, 0x81 }, { 0x68, 0x6C, 0x90, 0x91 } };

    uint64_t nowUs = 0;
    bool locked = false;
    int unlocked = 0;               // accesses without the lock
    int elsewhere = 0;              // accesses to any other port
    long accesses = 0;
    void (*onRead)(FakeAsusEC &, uint16_t address) = nullptr;

    void forgetHistory() {
        for (Port &p : port) { p.writes.clear(); p.reads.clear(); p.overruns = p.lost = 0; }
        unlocked = elsewhere = 0;
        accesses = 0;
    }
    void set(int p, uint8_t bank, uint8_t reg, uint8_t value) { port[p].registers[(uint16_t)(bank << 8 | reg)] = value; }
    void set16(int p, uint8_t bank, uint8_t reg, uint16_t value) {
        set(p, bank, reg, (uint8_t)(value >> 8));
        set(p, bank, (uint8_t)(reg + 1), (uint8_t)value);
    }

    Port *find(uint16_t at) {
        accesses++;
        if (!locked) unlocked++;
        nowUs += 1;     // about what an access costs on the LPC bus
        for (Port &p : port) if (at == p.data || at == p.command) return &p;
        elsewhere++;
        return nullptr;
    }

    void settle(Port &p) {
        if (p.outputAt && nowUs >= p.outputAt) { p.outputFull = true; p.outputAt = 0; }
    }

    void out(uint16_t at, uint8_t value) {
        Port *p = find(at);
        if (!p || !p->present) return;
        settle(*p);
        if (nowUs < p->inputFullUntil) { p->overruns++; return; }
        p->inputFullUntil = p->hung ? UINT64_MAX : nowUs + p->stepUs;
        if (at == p->command) {
            if (p->outputFull) { p->lost++; }
            p->state = value == p->read ? 1 : value == p->write ? 2 : 0;
            return;
        }
        switch (p->state) {
            case 1: {
                const uint16_t address = (uint16_t)(p->bank << 8 | value);
                p->reads.push_back(address);
                if (onRead) onRead(*this, address);
                p->output = value == 0xFF ? p->bank : p->registers.count(address) ? p->registers[address] : 0;
                p->outputAt = nowUs + 2 * p->stepUs;
                p->state = 0;
                break;
            }
            case 2: p->target = value; p->state = 3; break;
            case 3:
                p->writes.push_back({ p->target, value });
                if (p->target == 0xFF) p->bank = value;
                p->state = 0;
                break;
        }
    }

    uint8_t in(uint16_t at) {
        Port *p = find(at);
        if (!p || !p->present) return 0xFF;
        settle(*p);
        if (at == p->data) { p->outputFull = false; return p->output; }
        return (uint8_t)((p->outputFull ? 1 : 0) | (nowUs < p->inputFullUntil ? 2 : 0));
    }
};

extern FakeAsusEC gEC;
inline std::vector<std::string> gLog;
void outb(i386_ioport_t port, uint8_t value) { gEC.out(port, value); }
uint8_t inb(i386_ioport_t port) { return gEC.in(port); }
void IODelay(unsigned us) { gEC.nowUs += us; }
void IOSleep(unsigned ms) { gEC.nowUs += 1000ull * ms; }

// The owner's board, at some load.
inline void fillBoard(FakeAsusEC &ec) {
    ec = FakeAsusEC();
    ec.set16(1, 0, 0xB6, 2860);     // AIO pump
    ec.set16(1, 0, 0xB4, 0);        // water flow: nothing connected
    ec.set(1, 1, 0x0D, 216);        // water in, out: nothing connected
    ec.set(1, 1, 0x0B, 216);
    ec.set(0, 0, 0xF4, 38);         // CPU current
    ec.set(0, 0, 0x3E, 47);         // VRM
    ec.set(0, 0, 0x3A, 52);         // chipset
    ec.set(0, 0, 0x3D, 216);        // T_Sensor: nothing connected
    // The same numbers of other banks are other registers.
    ec.set16(1, 1, 0xB6, 0x1234);
    ec.set(1, 0, 0x0D, 99);
    ec.set(0, 1, 0x3E, 111);
}
