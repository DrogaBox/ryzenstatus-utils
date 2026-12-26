//
//  The temperatures of memory modules against a model of the bus: what is
//  read, and above all what never happens: a write, a transaction outside of
//  the semaphore or on top of somebody else's, another port.
//

#include "fake_smbus.hpp"
#include "../DimmSensors.hpp"
#include <stdio.h>

void IOLog(const char *format, ...) { gLog.push_back(format); }

static DimmSensors reset() {
    gBus = FakeSMBus();
    gLog.clear();
    DimmSensors dimms;
    dimms.attach(gBus.pm);
    return dimms;
}

static void onlyReads(const char *what) {
    CHECK(gBus.writes.empty(), "%s: %zu writes on the memory bus", what, gBus.writes.size());
    CHECK(gBus.withoutSemaphore == 0 && gBus.whileBusy == 0, "%s: %d without the semaphore, %d on top of another", what,
          gBus.withoutSemaphore, gBus.whileBusy);
    CHECK(!gBus.held, "%s: the semaphore was given back", what);
    CHECK(gBus.pm[0] == 0x91 && gBus.pm[1] == 0x0B, "%s: the chipset's block is as it was", what);
    for (uint8_t a : gBus.addresses) {
        CHECK((a >= 0x50 && a <= 0x57) || (a >= 0x18 && a <= 0x1F), "%s: address 0x%02X", what, a);
    }
}

static void testDDR4() {
    DimmSensors d = reset();
    gBus.addDDR4(0, 8 * 41 + 4);            // 41.5
    gBus.addDDR4(1, 8 * 39);
    gBus.addDDR4(2, 0, false);              // no sensor, as most desktop modules
    d.read(1000);
    CHECK(d.modules[0].kind == DimmSensors::kDDR4 && d.modules[0].milliCelsius == 41500 && d.modules[0].readAtMs == 1000,
          "module 0: %d", d.modules[0].milliCelsius);
    CHECK(d.modules[1].milliCelsius == 39000, "module 1: %d", d.modules[1].milliCelsius);
    for (int i = 2; i < 8; i++) CHECK(d.modules[i].kind == DimmSensors::kNO_SENSOR, "slot %d has no sensor", i);
    CHECK(!d.nothingThere(), "there is something to read");
    onlyReads("DDR4");

    // From then on one read for each, and nobody else is asked again.
    gBus.forgetHistory();
    gBus.setDDR4(0, 8 * 42);
    const long before = gBus.nowUs;
    d.read(6000);
    CHECK(gBus.transactions == 2 && d.modules[0].milliCelsius == 42000, "%ld transactions", gBus.transactions);
    CHECK(gBus.nowUs - before < 5000, "a pass of two modules takes %ld us", gBus.nowUs - before);
    onlyReads("a later pass");

    // A module at 0, below it or past the scale is no reading.
    for (int eighths : { 0, -8 * 5, 8 * 125 }) {
        gBus.setDDR4(0, eighths);
        d.read(11000);
        CHECK(d.modules[0].milliCelsius == 0 && d.modules[0].readAtMs == 0, "%d eighths are no reading", eighths);
    }
}

static void testNotASensor() {
    struct { const char *name; uint8_t reg; uint16_t value; } kStrange[] = {
        { "another chip", 0, 0x5A00 }, { "reserved bits", 1, 0x0820 }, { "shut down", 1, 0x0100 } };
    for (const auto &s : kStrange) {
        DimmSensors d = reset();
        gBus.addDDR4(0, 8 * 40);
        gBus.words[0x18][s.reg] = FakeSMBus::swapped(s.value);
        d.read(1000);
        CHECK(d.modules[0].kind == DimmSensors::kNO_SENSOR && d.nothingThere(), "%s at 0x18 is not read", s.name);
        onlyReads(s.name);
    }
    DimmSensors d = reset();
    gBus.bytes[0x50] = { { 0, 0x92 }, { 1, 0x10 }, { 2, 0x0B }, { 14, 0x80 } };
    d.read(1000);
    CHECK(d.modules[0].kind == DimmSensors::kNO_SENSOR && gBus.addresses.size() == 3 + 7, "DDR3 is left alone");
}

static void testDDR5() {
    DimmSensors d = reset();
    gBus.addDDR5(1, 4 * 47 + 1);            // 47.25
    gBus.addDDR5(3, 4 * 45);
    gBus.bytes[0x53][26] = 0x01;            // switched off by somebody
    gBus.addDDR5(5, 4 * 45);
    gBus.bytes[0x55][5] = 0x01;             // a hub without a sensor
    d.read(1000);
    CHECK(d.modules[1].kind == DimmSensors::kDDR5 && d.modules[1].milliCelsius == 47250, "module 1: %d", d.modules[1].milliCelsius);
    CHECK(d.modules[3].kind == DimmSensors::kNO_SENSOR && d.modules[5].kind == DimmSensors::kNO_SENSOR,
          "one that is off stays off, and one without a sensor has none");
    onlyReads("DDR5");
}

// Whoever has the bus keeps it, and nothing of his is touched.
static void testBusNotFree() {
    DimmSensors d = reset();
    gBus.addDDR4(0, 8 * 40);
    gBus.firmwareHasIt = true;
    long before = gBus.nowUs;
    d.read(1000);
    CHECK(gBus.transactions == 0 && gBus.nowUs - before < 25000, "the firmware has the semaphore: %ld us", gBus.nowUs - before);
    gBus.firmwareHasIt = false;
    gBus.status = 0x03; gBus.endsAt = gBus.nowUs + 1000000; gBus.outcome = 0x02; gBus.address = 0xA0;
    d.read(2000);
    CHECK(gBus.transactions == 0 && gBus.address == 0xA0 && gBus.status == 0x03 && !gBus.held,
          "a transaction under way is somebody else's, its status too");
    gBus.status = 0;
    for (int what = 0; what < 3; what++) {
        d = reset();
        gBus.addDDR4(0, 8 * 40);
        if (what == 0) gBus.pm[2] = 0x08;       // another port
        if (what == 1) gBus.pm[0] = 0x81;       // the bus is off
        if (what == 2) gBus.pm[1] = 0x0C;       // or somewhere else
        d.read(1000);
        CHECK(gBus.accesses == 0, "chipset setting %d: not one port access", what);
        CHECK(d.modules[0].kind == DimmSensors::kNOT_ASKED && !d.nothingThere(), "and nothing is concluded");
    }
    // What a failed transaction before left standing is cleared, as in Linux.
    d = reset();
    gBus.addDDR4(0, 8 * 40);
    gBus.status = 0x04;
    d.read(1000);
    CHECK(d.modules[0].milliCelsius == 40000, "a status left standing does not stop it");

    // Never free: given up for good, and it costs nothing any more.
    d = reset();
    gBus.pm[2] = 0x08;
    for (int i = 0; i < 100; i++) d.read(1000 + i);
    CHECK(!d.alive() && gLog.size() == 1, "given up once, said once (%zu)", gLog.size());
}

// Somebody without the semaphore changes the address between ours and the
// start. Starting then would be a write into the module's information.
static void testAddressChangedUnderUs() {
    DimmSensors d = reset();
    gBus.addDDR4(0, 8 * 40);
    gBus.meanwhile = [](FakeSMBus &bus, uint16_t port, bool out) {
        if (port == 0xB04 && !out) bus.address = 0x50 << 1;
    };
    d.read(1000);
    CHECK(gBus.transactions == 0 && gBus.writes.empty(), "nothing is started with somebody else's address");
    CHECK(!gBus.held, "and the semaphore goes back");

    // Changed while the answer was on its way: it may be somebody else's.
    d = reset();
    gBus.addDDR4(0, 8 * 40);
    d.read(1000);
    gBus.setDDR4(0, 8 * 90);
    gBus.meanwhile = [](FakeSMBus &bus, uint16_t port, bool) { if (port == 0xB05) bus.address = 0x33; };
    d.read(6000);
    CHECK(d.modules[0].milliCelsius == 40000 && d.modules[0].readAtMs == 1000, "an answer that may be another's is not believed");
}

static void testNeverEnds() {
    DimmSensors d = reset();
    gBus.addDDR4(0, 8 * 40);
    gBus.hung = true;
    const long before = gBus.nowUs;
    d.read(1000);
    CHECK(!d.alive() && gBus.transactions == 1, "a read that never ends is the last one");
    CHECK(gBus.nowUs - before < 60000, "it took %ld ms to notice", (gBus.nowUs - before) / 1000);
    CHECK(!gBus.held, "the firmware can have the bus");
    gBus.forgetHistory();
    d.read(2000);
    CHECK(gBus.accesses == 0, "nothing is touched after that");
}

static void testCancelled() {
    DimmSensors d = reset();
    gBus.addDDR4(0, 8 * 40);
    d.cancelled = true;
    d.read(1000);
    CHECK(gBus.accesses == 0, "a pass that was called off does nothing");
    static DimmSensors *running;
    running = &d;
    d.cancelled = false;
    gBus.meanwhile = [](FakeSMBus &bus, uint16_t, bool) { if (bus.transactions == 1) running->cancelled = true; };
    d.read(1000);
    CHECK(gBus.transactions == 1 && !gBus.held, "called off in the middle, it ends after the transaction it is at (%ld)",
          gBus.transactions);
    gBus.meanwhile = nullptr;
    d.cancelled = false;
    d.read(1000);
    d.forget();
    CHECK(d.modules[0].kind == DimmSensors::kNOT_ASKED && d.modules[0].milliCelsius == 0, "nothing is kept over a sleep");
    DimmSensors unattached;
    unattached.read(1000);
    CHECK(!unattached.alive(), "without the chipset's block nothing runs");
}

int main() {
    testDDR4();
    testNotASensor();
    testDDR5();
    testBusNotFree();
    testAddressChangedUnderUs();
    testNeverEnds();
    testCancelled();
    printf("memory modules: %d checks, %d failures\n", gChecks, gFailures);
    return gFailures ? 1 : 0;
}
