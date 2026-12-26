//
//  The real Super I/O drivers against a model of the chip: a fan goes back to
//  the firmware exactly as it was found, whoever lets go of it, and a sensor
//  pass writes nothing.
//

#include "drivers.hpp"
#include "../FanHandover.hpp"

struct FanRegisters { uint16_t mode, duty; };

static FanRegisters nuvotonFan(uint16_t id, int fan) {
    const auto kind = NCT67XXModel::kindOf(id);
    return { NCT67XXModel::fanModeRegs(kind)[fan], NCT67XXModel::fanPwmRegs(kind)[fan] };
}

static FanRegisters iteFan(uint16_t id, int fan) {
    static const uint16_t kMode[] = { 0x15, 0x16, 0x17, 0x7F, 0xA7, 0xAF };
    static const uint16_t kMode8665[] = { 0x15, 0x16, 0x17, 0x1E, 0x1F, 0x92 };
    static const uint16_t kDuty[] = { 0x63, 0x6B, 0x73, 0x7B, 0xA3, 0xAB };
    return { id == 0x8665 ? kMode8665[fan] : kMode[fan], kDuty[fan] };
}

// MARK: one fan

template <typename Reset, typename Registers>
static void testFanGoesBack(uint16_t id, Reset reset, Registers registersOf) {
    struct Firmware { uint8_t mode, duty; const char *name; };
    static const Firmware kFirmware[] = {
        { 0x03, 0x60, "manual at a fixed duty" },
        { 0x47, 0x33, "Smart Fan" },
        { 0xA2, 0x80, "automatic" },
        { 0x00, 0x00, "manual, stopped" } };
    for (const Firmware &firmware : kFirmware) {
        reset();
        Chip probed = probe();
        CHECK(probed != nullptr, "%04X is found", id);
        if (!probed) return;
        const int fans = probed->getNumberOfFans();
        probed.reset();
        for (int fan = 0; fan < fans; fan++) {
            reset();
            const FanRegisters r = registersOf(id, fan);
            gChip.monitor[r.mode] = firmware.mode;
            gChip.monitor[r.duty] = firmware.duty;
            const Chip chip = probe();
            const auto before = gChip.monitor;
            const uint8_t bank = gChip.bankRegister;

            chip->setDefaultFanControl(fan);
            CHECK(gChip.monitor == before, "%04X fan %d: not ours, so nothing is written", id, fan);

            chip->overrideFanControl(fan, 0x20);
            chip->overrideFanControl(fan, 0xE0);
            CHECK(gChip.monitor[r.duty] == 0xE0, "%04X fan %d takes our duty", id, fan);
            CHECK(chip->isFanHeld(fan) && chip->getHeldDuty(fan) == 0xE0, "%04X fan %d is ours", id, fan);
            CHECK(gChip.bankRegister == bank, "%04X fan %d: bank register back after a write", id, fan);

            chip->setDefaultFanControl(fan);
            CHECK(!chip->isFanHeld(fan), "%04X fan %d is the firmware's again", id, fan);
            CHECK(gChip.monitor[r.mode] == firmware.mode && gChip.monitor[r.duty] == firmware.duty,
                  "%04X fan %d, %s: mode 0x%02X duty 0x%02X given back, firmware had 0x%02X 0x%02X", id, fan,
                  firmware.name, gChip.monitor[r.mode], gChip.monitor[r.duty], firmware.mode, firmware.duty);
            CHECK(gChip.monitor == before, "%04X fan %d, %s: every register as found", id, fan, firmware.name);
            CHECK(gChip.bankRegister == bank, "%04X fan %d: bank register back", id, fan);

            // The firmware changed its mind between two takes.
            gChip.monitor[r.duty] = 0x77;
            chip->overrideFanControl(fan, 0xFF);
            chip->setDefaultFanControl(fan);
            CHECK(gChip.monitor[r.duty] == 0x77, "%04X fan %d: what the firmware had last, not at the probe", id, fan);
        }
    }
}

// ITE channels 0-2 also have a bit in register 0x13.
static void testITEMainControlBit(uint16_t id) {
    for (int bits = 0; bits < 8; bits++) {
        const uint8_t firmware = (uint8_t)(0x70 | bits);
        resetITE(id, firmware);
        const Chip chip = probe();
        for (int fan = 0; fan < 6; fan++) chip->overrideFanControl(fan, 0x90);
        CHECK(gChip.monitor[0x013] == 0x77, "%04X: channels 0-2 switched to PWM", id);
        for (int fan = 0; fan < 6; fan++) chip->setDefaultFanControl(fan);
        CHECK(gChip.monitor[0x013] == firmware, "%04X: register 0x13 is 0x%02X, firmware had 0x%02X", id,
              gChip.monitor[0x013], firmware);
        CHECK(gChip.sharedAccesses == 0, "%04X: no monitor access while the EC could reach the chip", id);
        CHECK(gChip.config[0x04F3] == 0x17, "%04X: the EC has its access back", id);
    }
}

// After a wake the firmware may have locked the monitor's ports again; every
// register then reads 0xFF. That is not what the firmware had.
static void testUnreadableChipKeepsTheLastReading() {
    resetNuvoton(0xD42B);
    const FanRegisters r = nuvotonFan(0xD42B, 1);
    gChip.monitor[r.mode] = 0x03;
    gChip.monitor[r.duty] = 0x60;
    const Chip chip = probe();
    gChip.monitorLocked = true;
    chip->overrideFanControl(1, 0xFF);
    gChip.monitorLocked = false;
    chip->overrideFanControl(1, 0xFF);
    chip->setDefaultFanControl(1);
    CHECK(gChip.monitor[r.mode] == 0x03 && gChip.monitor[r.duty] == 0x60,
          "locked at the take: the probe's reading is given back, got 0x%02X 0x%02X",
          gChip.monitor[r.mode], gChip.monitor[r.duty]);
}

// MARK: sleep, shutdown, a client that dies

static const uint8_t kStartDuty = 40;
static const uint32_t kStoppedRPM = 100;

template <typename Reset, typename Registers>
static void testSleepAndShutdown(uint16_t id, Reset reset, Registers registersOf) {
    reset();
    for (int fan = 0; fan < 5; fan++) {
        gChip.monitor[registersOf(id, fan).mode] = 0x03;
        gChip.monitor[registersOf(id, fan).duty] = (uint8_t)(0x50 + fan);
    }
    const Chip chip = probe();
    const auto firmware = gChip.monitor;
    FanHandover handover(kStartDuty, kStoppedRPM);
    int8_t curve[FanHandover::kMAX_FANS];
    const void *owner[FanHandover::kMAX_FANS] = {};
    for (int8_t &c : curve) c = -1;
    const int appToken = 0, otherToken = 0;

    // Fan 0 manual, 1 on a curve, 2 manual by a client that dies during the
    // sleep, 3 manual and then given back by the client, 4 never touched.
    owner[0] = owner[1] = owner[3] = &appToken;
    owner[2] = &otherToken;
    curve[1] = 0;
    handover.setManualDuty(*chip, 0, 0xB0);
    chip->overrideFanControl(1, 0xC0);
    handover.setManualDuty(*chip, 2, 0xD0);
    handover.setManualDuty(*chip, 3, 0xE0);
    handover.forget(3);
    chip->setDefaultFanControl(3);
    CHECK(!handover.suspended(), "awake");

    CHECK(handover.suspend(chip.get(), curve) == 3, "%04X: three fans were held", id);
    CHECK(gChip.monitor == firmware, "%04X: the firmware has every register back before the sleep", id);
    CHECK(handover.suspended(), "nobody takes a fan now");

    // The app answers late, when the machine is on its way down.
    handover.setManualDuty(*chip, 0, 0xA8);
    CHECK(gChip.monitor == firmware, "%04X: a duty sent now waits", id);

    owner[2] = nullptr;
    CHECK(handover.resume(chip.get(), owner) == 1, "%04X: one manual fan comes back", id);
    CHECK(gChip.monitor[registersOf(id, 0).duty] == 0xA8, "%04X: with the last duty asked for", id);
    for (int fan = 1; fan < 5; fan++) CHECK(!chip->isFanHeld(fan), "%04X fan %d stays with the firmware", id, fan);
    CHECK(handover.resume(chip.get(), owner) == 0, "nothing left to restore");

    // The client dies: its fans go back like with any other release.
    CHECK(FanHandover::giveBackAll(*chip) == 1 && gChip.monitor == firmware, "%04X: a dead client's fan goes back", id);
    CHECK(handover.suspend(nullptr, curve) == 0 && handover.resume(nullptr, owner) == 0, "no chip");
}

static void testStartDuty() {
    resetNuvoton(0xD42B);
    const FanRegisters r = nuvotonFan(0xD42B, 0);
    const Chip chip = probe();
    FanHandover handover(kStartDuty, kStoppedRPM);
    const uint16_t rpmRegister = NCT67XXModel::fanRpmRegs(NCT67XXModel::kindOf(0xD42B))[0];
    chip->updateFanRPMS();
    handover.setManualDuty(*chip, 0, 20);
    CHECK(gChip.monitor[r.duty] == kStartDuty, "a fan that stands still gets the start duty");
    handover.setManualDuty(*chip, 0, 0);
    CHECK(gChip.monitor[r.duty] == 0, "0 is a request to stop");
    gChip.monitor[rpmRegister] = 800 >> 8;
    gChip.monitor[(uint16_t)(rpmRegister + 1)] = 800 & 0xFF;
    chip->updateFanRPMS();
    handover.setManualDuty(*chip, 0, 20);
    CHECK(gChip.monitor[r.duty] == 20, "a turning fan keeps the duty asked for");
}

// MARK: the duty of a fan the firmware drives

// Linux nct6775 REG_PWM_READ: where each chip says what it drives the fan with.
static uint16_t liveDuty(uint16_t id, int fan) {
    static const uint16_t k6106[] = { 0x04A, 0x04B, 0x04C, 0x0D8, 0x0D9 };
    static const uint16_t k6775[] = { 0x001, 0x003, 0x011, 0x013, 0x015, 0xA09, 0xB09 };
    const auto kind = NCT67XXModel::kindOf(id);
    const bool small = kind == NCT67XXModel::Kind::NCT6106 || kind == NCT67XXModel::Kind::NCT6116
        || kind == NCT67XXModel::Kind::NCT6126;
    return small ? k6106[fan] : k6775[fan];
}

static void testLiveDuty() {
    for (uint16_t id : kNuvotonIds) {
        resetNuvoton(id);
        const int fans = probe()->getNumberOfFans();
        for (int fan = 0; fan < fans; fan++) {
            resetNuvoton(id);
            const FanRegisters r = nuvotonFan(id, fan);
            const uint16_t live = liveDuty(id, fan);
            // Fans 5 and 6 have one register for both, which holds the live duty.
            const bool shared = live == r.duty;
            gChip.monitor[r.mode] = 0x47;       // Smart Fan IV
            gChip.monitor[r.duty] = 0x99;       // the manual duty nobody applies
            gChip.monitor[live] = 0x5C;
            const Chip chip = probe();
            chip->updateFanControl();
            CHECK(chip->getFanThrottle(fan) == 0x5C, "%04X fan %d: automatic, the chip gives it 0x5C, not 0x%02X", id,
                  fan, chip->getFanThrottle(fan));

            // Ours: what we set is what counts, whatever the other register says.
            chip->overrideFanControl(fan, 0xC0);
            if (!shared) gChip.monitor[live] = 0x5C;
            chip->updateFanControl();
            CHECK(chip->getFanThrottle(fan) == 0xC0, "%04X fan %d: manual, the duty that was set", id, fan);

            // And the firmware gets its own duty back, not the live one.
            chip->setDefaultFanControl(fan);
            CHECK(gChip.monitor[r.duty] == (shared ? 0x5C : 0x99) && gChip.monitor[r.mode] == 0x47,
                  "%04X fan %d goes back as it was", id, fan);
        }
    }
}

// The start of a hand-over is not the place to learn that the chip answers 0.
static void testLiveDutyZero() {
    resetNuvoton(0xD42B);
    const FanRegisters r = nuvotonFan(0xD42B, 0);
    gChip.monitor[r.mode] = 0x47;
    const uint16_t rpm = NCT67XXModel::fanRpmRegs(NCT67XXModel::kindOf(0xD42B))[0];
    const Chip chip = probe();
    gChip.monitor[rpm] = 1000 >> 8;
    gChip.monitor[(uint16_t)(rpm + 1)] = 1000 & 0xFF;
    chip->updateFanRPMS();
    chip->updateFanControl();
    CHECK(chip->getFanThrottle(0) == 255, "a turning fan with a duty of 0 keeps the estimate from its speed");
}

// MARK: the chip after a sleep

static void testEnableRegisterAfterAWake() {
    for (bool allowed : { false, true }) {
        for (bool changed : { false, true }) {
            resetNuvoton(0xD42B);
            gChip.config[0x0B30] = 0xE1;
            const Chip chip = probe();
            ISSuperIONCT67XXFamily::restoreEnableRegister = allowed;
            if (changed) gChip.config[0x0B30] = 0x01;       // what the firmware set up on wake
            gChip.config[0xFF28] = 0x10;
            gChip.log.clear();
            gChip.forgetHistory();
            chip->resume();
            CHECK(gChip.config[0x0B30] == (changed && !allowed ? 0x01 : 0xE1), "the enable register, changed %d, allowed %d",
                  changed, allowed);
            CHECK(gChip.config[0xFF28] == 0x00, "the I/O-space lock is open again");
            CHECK(gChip.configWrites.size() == (changed && allowed ? 2u : 1u), "%zu configuration writes",
                  gChip.configWrites.size());
            CHECK(gChip.log.size() == (changed ? 1u : 0u), "a change is said once (%zu lines)", gChip.log.size());
            CHECK(!gChip.configOpen, "the configuration is closed again");
            chip->resume();
            CHECK(gChip.log.size() == (changed && allowed ? 1u : changed ? 1u : 0u), "and not at every wake");
        }
    }
    // What was not there before is left alone, and so is a chip that did not
    // answer the probe or does not answer now.
    struct { uint8_t probed, woke, after; } kCases[] = {
        { 0x01, 0xE1, 0xE1 }, { 0x00, 0x01, 0x01 }, { 0xFF, 0x01, 0x01 }, { 0xE1, 0xFF, 0xFF }, { 0x21, 0x41, 0x61 } };
    for (const auto &c : kCases) {
        resetNuvoton(0xD42B);
        gChip.config[0x0B30] = c.probed;
        const Chip chip = probe();
        gChip.config[0x0B30] = c.woke;
        chip->resume();
        CHECK(gChip.config[0x0B30] == c.after, "probed 0x%02X, woke 0x%02X: 0x%02X", c.probed, c.woke, gChip.config[0x0B30]);
    }
    ISSuperIONCT67XXFamily::restoreEnableRegister = false;
}

// MARK: reading writes nothing

static void testSensorPass() {
    for (uint16_t id : kNuvotonIds) {
        resetNuvoton(id);
        const Chip chip = probe();
        CHECK(gChip.bankRegister == 0x85, "%04X: bank register back after the probe", id);
        CHECK(gChip.config[0xFF28] == (NCT67XXModel::hasIoSpaceLock(NCT67XXModel::kindOf(id)) ? 0x00 : 0x10),
              "%04X: I/O-space lock", id);
        gChip.forgetHistory();
        sensorPass(*chip);
        CHECK(gChip.writes.empty() && gChip.configWrites.empty(), "%04X: a sensor pass writes no register", id);
        CHECK(gChip.bankRegister == 0x85, "%04X: bank register back after a pass", id);
        // Four port accesses a register, and four to find and put back the bank.
        CHECK(gChip.portAccesses == (long)gChip.reads.size() * 4 + 4, "%04X: %ld accesses for %zu registers", id,
              gChip.portAccesses, gChip.reads.size());
    }
    for (uint16_t id : { 0x8665, 0x8686, 0x8688, 0x8689 }) {
        for (bool smbus : { true, false }) {
            resetITE(id, 0x70, smbus);
            const uint8_t ec = gChip.config[0x04F3];
            const Chip chip = probe();
            gChip.forgetHistory();
            sensorPass(*chip);
            CHECK(gChip.writes.empty(), "%04X: a sensor pass writes no register", id);
            CHECK(gChip.bankRegister == 0x46, "%04X: bank register back after a pass", id);
            CHECK(gChip.sharedAccesses == 0, "%04X: the EC is kept out during the pass", id);
            CHECK(gChip.config[0x04F3] == ec, "%04X: and has its access back", id);
            // The firmware left bank 2, with or without SMBus access to take.
            for (uint16_t reg : gChip.reads) CHECK(reg < 0x100, "%04X: the pass reads 0x%03X, not of bank 0", id, reg);
        }
    }
}

// What the driver writes outside a pass goes to bank 0 too, with the EC kept out, and where the firmware has the
// EC's access off nobody touches its register.
static void testITELoneWrites() {
    for (uint16_t id : { 0x8665, 0x8686, 0x8688, 0x8689 }) {
        for (bool smbus : { true, false }) {
            resetITE(id, 0x70, smbus);
            gChip.monitor[0x00C] = 0x00;
            const Chip chip = probe();
            for (int what = 0; what < 2; what++) {
                gChip.monitor[0x00C] = 0x00;        // the firmware put the counters back to 8 bits
                gChip.forgetHistory();
                if (what == 0) chip->resume();
                else if (!chip->feedCPUTemperature(50)) continue;
                const char *name = what == 0 ? "after a wake" : "a CPU temperature";
                CHECK(!gChip.writes.empty(), "%04X, %s: something is written", id, name);
                for (const auto &w : gChip.writes) CHECK(w.first < 0x100, "%04X, %s: 0x%03X is not of bank 0", id, name, w.first);
                CHECK(gChip.sharedAccesses == 0, "%04X, %s: the EC is kept out", id, name);
                CHECK(gChip.bankRegister == 0x46, "%04X, %s: bank register back", id, name);
                if (!smbus) CHECK(gChip.configWrites.empty(), "%04X, %s: the EC's access is left alone", id, name);
            }
        }
    }
}

// MARK: the EC chips

static void testNuvotonEC() {
    for (uint16_t id : { 0xC732, 0xB270 }) {
        resetNuvotonEC(id);
        const Chip chip = probe();
        for (int fan = 0; fan < chip->getNumberOfFans(); fan++) {
            const uint16_t command = (uint16_t)(0xA28 + fan);
            chip->overrideFanControl(fan, 0x90);
            CHECK(gChip.monitor[command] == 0x90, "%04X fan %d takes the duty", id, fan);
            CHECK(!(gChip.monitor[0xA01] & 0x80), "%04X fan %d: no request left standing", id, fan);
            CHECK(FanHandover::giveBackAll(*chip) == 1 && gChip.monitor[command] == 0, "%04X fan %d goes back", id, fan);
            CHECK(!(gChip.monitor[0xA01] & 0x80), "%04X fan %d: no request left standing, going back", id, fan);
        }
        CHECK(gChip.droppedCommands == 0, "%04X: the EC dropped %d commands", id, gChip.droppedCommands);
        gChip.forgetHistory();
        sensorPass(*chip);
        CHECK(gChip.writes.empty(), "%04X: a sensor pass writes no register", id);
    }
    // The NCT6687D's fans are read only here.
    resetNuvotonEC(0xD592);
    const Chip chip = probe();
    gChip.forgetHistory();
    chip->overrideFanControl(0, 0x90);
    chip->setDefaultFanControl(0);
    CHECK(gChip.writes.empty() && !chip->isFanHeld(0), "D592: no fan command");
}

int main() {
    for (uint16_t id : kNuvotonIds) {
        testFanGoesBack(id, [id] { resetNuvoton(id); }, nuvotonFan);
    }
    for (uint16_t id : { 0x8665, 0x8686, 0x8688, 0x8689 }) {
        for (bool smbus : { true, false }) testFanGoesBack(id, [id, smbus] { resetITE(id, 0x70, smbus); }, iteFan);
        testITEMainControlBit(id);
    }
    testITELoneWrites();
    testUnreadableChipKeepsTheLastReading();
    testSleepAndShutdown(0xD42B, [] { resetNuvoton(0xD42B); }, nuvotonFan);
    testSleepAndShutdown(0x8665, [] { resetITE(0x8665, 0x75); }, iteFan);
    testStartDuty();
    testLiveDuty();
    testLiveDutyZero();
    testEnableRegisterAfterAWake();
    testSensorPass();
    testNuvotonEC();
    printf("fan handover: %d checks, %d failures\n", gChecks, gFailures);
    return gFailures ? 1 : 0;
}
