//
//  The board controller's sensors: what is published, what is left alone and
//  how long the controller's lock is held, against a model of the controller.
//

#include "fake_asus_ec.hpp"
#include "../AsusEC.hpp"

FakeAsusEC gEC;
void IOLog(const char *format, ...) { gLog.push_back(format); }

static int gChecks, gFailures;
#define CHECK(condition, ...) do { \
    gChecks++; \
    if (!(condition)) { gFailures++; printf("FAIL %s:%d: ", __FILE__, __LINE__); printf(__VA_ARGS__); printf("\n"); } \
} while (0)

struct TestLock : AsusEC::Lock {
    bool busy = false;
    int taken = 0;
    uint64_t since = 0, longest = 0;
    bool take() override {
        if (busy) return false;
        gEC.locked = true; taken++; since = gEC.nowUs;
        return true;
    }
    void give() override {
        gEC.locked = false;
        if (gEC.nowUs - since > longest) longest = gEC.nowUs - since;
    }
};

enum { kPump, kCurrent, kVRM, kChipset, kTSensor, kWaterIn, kWaterOut, kFlow };

static void expect(const AsusEC &ec, int sensor, int value, int status, const char *what) {
    const AsusEC::Reading &r = ec.readings[sensor];
    CHECK(r.value == value && r.status == status, "%s: %s reads %d (status %d), expected %d (status %d)",
          what, AsusEC::kSENSORS[sensor].name, r.value, r.status, value, status);
}

// Only the bank register is ever written, nothing is touched without the
// lock, no byte is sent too early and no answer is left behind.
static void expectManners(const char *what) {
    CHECK(gEC.unlocked == 0, "%s: %d accesses without the lock", what, gEC.unlocked);
    CHECK(gEC.elsewhere == 0, "%s: %d accesses to other ports", what, gEC.elsewhere);
    for (int p = 0; p < 2; p++) {
        for (const auto &w : gEC.port[p].writes) CHECK(w.first == 0xFF, "%s: register 0x%02X written", what, w.first);
        CHECK(gEC.port[p].overruns == 0 && gEC.port[p].lost == 0, "%s: port %d, %d overruns, %d lost answers", what, p,
              gEC.port[p].overruns, gEC.port[p].lost);
        CHECK(!gEC.port[p].outputFull && !gEC.port[p].outputAt, "%s: an answer waits at port %d", what, p);
    }
}

static void testReadings() {
    fillBoard(gEC);
    TestLock lock;
    AsusEC ec;
    CHECK(ec.read(lock, 1000), "the lock is free");
    expect(ec, kPump, 2860, AsusEC::kVALID, "first pass");
    expect(ec, kCurrent, 38, AsusEC::kVALID, "first pass");
    expect(ec, kVRM, 47, AsusEC::kVALID, "first pass");
    expect(ec, kChipset, 52, AsusEC::kVALID, "first pass");
    expect(ec, kTSensor, 0, AsusEC::kNO_READING, "nothing connected");
    expect(ec, kWaterIn, 0, AsusEC::kNO_READING, "nothing connected");
    expect(ec, kWaterOut, 0, AsusEC::kNO_READING, "nothing connected");
    expect(ec, kFlow, 0, AsusEC::kNEVER_TURNED, "nothing connected");
    CHECK(gEC.port[1].bank == 0, "bank %d is left behind at 0x68", gEC.port[1].bank);
    CHECK(gEC.port[0].writes.empty(), "bank 0 is selected already at 0x62, nothing to write");
    expectManners("first pass");
    printf("  a full pass: %ld port accesses, %.1f ms under the lock\n", gEC.accesses, (double)lock.longest / 1000);

    // Temperatures move slowly: they are read in every third pass.
    gEC.forgetHistory();
    gEC.set16(1, 0, 0xB6, 2900);
    gEC.set(0, 0, 0x3E, 60);
    for (int i = 0; i < 2; i++) {
        ec.read(lock, 3000);
        expect(ec, kPump, 2900, AsusEC::kVALID, "short pass");
        expect(ec, kVRM, 47, AsusEC::kVALID, "short pass");
    }
    CHECK(gEC.port[0].reads.size() == 4, "%zu reads at 0x62 in two short passes: the bank and the current", gEC.port[0].reads.size());
    CHECK(gEC.port[1].reads.size() == 6, "%zu reads at 0x68 in two short passes: the pump", gEC.port[1].reads.size());
    printf("  a short pass: %ld port accesses\n", gEC.accesses / 2);
    ec.read(lock, 7000);
    expect(ec, kVRM, 60, AsusEC::kVALID, "the third pass");
    expectManners("short passes");
}

static void testNonsense() {
    fillBoard(gEC);
    TestLock lock;
    AsusEC ec;
    // A pump that stops after it has turned is a real 0.
    ec.read(lock, 1);
    gEC.set16(1, 0, 0xB6, 0);
    ec.read(lock, 2);
    expect(ec, kPump, 0, AsusEC::kVALID, "the pump stopped");
    AsusEC other;
    other.read(lock, 3);
    expect(other, kPump, 0, AsusEC::kNEVER_TURNED, "no pump on the header");
    for (int raw : { 0xFFFF, 15001, 0xFF00 }) {
        gEC.set16(1, 0, 0xB6, (uint16_t)raw);
        other.read(lock, 4);
        expect(other, kPump, 0, AsusEC::kNO_READING, "not a speed");
    }
    for (int raw : { 0, 121, 0xD8, 0xFF }) {
        gEC.set(0, 0, 0x3E, (uint8_t)raw);
        AsusEC fresh;
        fresh.read(lock, 5);
        expect(fresh, kVRM, 0, AsusEC::kNO_READING, "not a temperature");
    }
    gEC.set(0, 0, 0xF4, 0xFF);
    other.read(lock, 6);
    expect(other, kCurrent, 0, AsusEC::kNO_READING, "not a current");

    // 2815 -> 2816 rpm between both halves: 0x0AFF, 0x0B00.
    fillBoard(gEC);
    gEC.set16(1, 0, 0xB6, 0x0AFF);
    gEC.onRead = [](FakeAsusEC &e, uint16_t address) { if (address == 0x00B7) e.set16(1, 0, 0xB6, 0x0B00); };
    AsusEC torn;
    torn.read(lock, 7);
    expect(torn, kPump, 0x0B00, AsusEC::kVALID, "the value changed while it was read");
    expectManners("nonsense");
}

static void testBankIsGivenBack() {
    fillBoard(gEC);
    gEC.port[0].bank = 1;
    TestLock lock;
    AsusEC ec;
    ec.read(lock, 1);
    expect(ec, kVRM, 47, AsusEC::kVALID, "from bank 0");
    CHECK(gEC.port[0].bank == 1, "bank %d is left behind at 0x62", gEC.port[0].bank);
    CHECK(gEC.port[0].writes.size() == 2, "%zu writes at 0x62", gEC.port[0].writes.size());
    expectManners("another bank");
}

// Somebody gave up on a question and left the answer.
static void testStaleAnswer() {
    fillBoard(gEC);
    for (auto &p : gEC.port) { p.output = 77; p.outputFull = true; }
    TestLock lock;
    AsusEC ec;
    ec.read(lock, 1);
    expect(ec, kPump, 2860, AsusEC::kVALID, "after a stale answer");
    expect(ec, kVRM, 47, AsusEC::kVALID, "after a stale answer");
    expect(ec, kChipset, 52, AsusEC::kVALID, "after a stale answer");
}

static void testSlowController() {
    fillBoard(gEC);
    for (auto &p : gEC.port) p.stepUs = 1500;
    TestLock lock;
    AsusEC ec;
    for (int i = 0; i < 6; i++) ec.read(lock, (uint64_t)i + 1);
    expect(ec, kPump, 2860, AsusEC::kVALID, "1.5 ms for each step");
    CHECK(lock.longest <= 450000, "%.1f ms under the lock", (double)lock.longest / 1000);
    CHECK(ec.alive(), "slow is not dead");
    CHECK(gEC.unlocked == 0 && gEC.elsewhere == 0, "slow controller");
}

static void testControllerThatDoesNotAnswer() {
    for (int kind = 0; kind < 3; kind++) {
        fillBoard(gEC);
        gLog.clear();
        TestLock lock;
        AsusEC ec;
        ec.read(lock, 1);
        for (auto &p : gEC.port) { if (kind == 0) p.present = false; else p.hung = true; }
        if (kind == 2) gEC.port[1].hung = false;
        int passes = 0;
        while (ec.alive() && passes < 50) { ec.read(lock, 100); passes++; if (kind == 2 && passes == 20) break; }
        CHECK(kind == 2 ? ec.alive() && passes == 20 : !ec.alive() && passes == 10, "kind %d: %d passes", kind, passes);
        CHECK(gLog.size() == (kind == 2 ? 1u : 2u), "kind %d: %zu lines in the log", kind, gLog.size());
        CHECK(lock.longest <= 250000, "kind %d: %.1f ms under the lock", kind, (double)lock.longest / 1000);
        CHECK(ec.readings[kVRM].readAtMs == 1, "kind %d: the last reading keeps its age", kind);
        if (kind == 2) expect(ec, kPump, 2860, AsusEC::kVALID, "the other port goes on");
        const long before = gEC.accesses;
        const int taken = lock.taken;
        if (kind != 2) {
            ec.read(lock, 200);
            CHECK(gEC.accesses == before, "kind %d: a dead controller is left alone", kind);
        }
        CHECK(!gEC.locked && taken >= passes, "the lock is given back");
    }
}

static void testLock() {
    fillBoard(gEC);
    TestLock lock;
    lock.busy = true;
    AsusEC ec;
    for (int i = 0; i < 30; i++) CHECK(!ec.read(lock, 1), "the lock is somebody else's");
    CHECK(gEC.accesses == 0 && ec.alive(), "nothing is touched without the lock");
    lock.busy = false;
    ec.read(lock, 1);
    expect(ec, kPump, 2860, AsusEC::kVALID, "after the lock came free");
}

// A sleep in the middle of a pass: the sensor under way is finished, so no
// answer stays behind, and the banks are as the firmware expects them.
static void testCancel() {
    for (int at = 0; at < 13; at++) {      // as many as a full pass reads
        fillBoard(gEC);
        gEC.port[0].bank = 1;
        static AsusEC *running;
        static int countdown;
        AsusEC ec;
        running = &ec;
        countdown = at;
        gEC.onRead = [](FakeAsusEC &, uint16_t) { if (countdown-- == 0) running->cancelled = true; };
        TestLock lock;
        ec.read(lock, 1);
        CHECK(gEC.port[1].bank == 0 && gEC.port[0].bank == 1, "read %d: banks %d and %d", at, gEC.port[1].bank, gEC.port[0].bank);
        CHECK(!gEC.locked, "read %d: the lock is given back", at);
        expectManners("cancelled");
        CHECK(ec.alive(), "a cancelled pass is not a failure");
        gEC.forgetHistory();
        CHECK(!ec.read(lock, 2) && gEC.accesses == 0, "nothing runs until it is resumed");
    }
}

static void testPortLeftAlone() {
    fillBoard(gEC);
    TestLock lock;
    AsusEC ec;
    ec.leaveAlone(AsusEC::kPORT_62);
    ec.read(lock, 1);
    expect(ec, kPump, 2860, AsusEC::kVALID, "without 0x62");
    expect(ec, kVRM, 0, AsusEC::kNO_READING, "without 0x62");
    CHECK(gEC.port[0].reads.empty() && gEC.port[0].writes.empty() && ec.alive(), "0x62 is somebody else's");
}

static void testBoards() {
    const char *asus = "ASUSTeK COMPUTER INC.";
    CHECK(AsusEC::knownBoard(asus, "ROG CROSSHAIR VII HERO"), "the board this was read from");
    for (const char *name : { "ROG CROSSHAIR VII HERO (WI-FI)", "ROG CROSSHAIR VIII HERO", "ROG CROSSHAIR VII HERO ", "PRIME X470-PRO",
                              "rog crosshair vii hero", "Unknown Platform", "" })
        CHECK(!AsusEC::knownBoard(asus, name), "'%s' was not read", name);
    CHECK(!AsusEC::knownBoard("Unknown Vendor", "ROG CROSSHAIR VII HERO"), "another maker");
}

int main() {
    testReadings();
    testNonsense();
    testBankIsGivenBack();
    testStaleAnswer();
    testSlowController();
    testControllerThatDoesNotAnswer();
    testLock();
    testCancel();
    testPortLeftAlone();
    testBoards();
    printf("board controller: %d checks, %d failures\n", gChecks, gFailures);
    return gFailures ? 1 : 0;
}
