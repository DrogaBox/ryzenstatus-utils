//
//  The temperature inputs of the Super I/O: which ones each chip has, what
//  they are called, and what a value that makes no sense turns into.
//

#include "drivers.hpp"
#include <string.h>

static int find(const ISSuperIOSMCFamily &chip, const char *name) {
    for (int i = 0; i < chip.getNumberOfTemperatures(); i++) {
        if (!strcmp(chip.getTemperatureName(i), name)) return i;
    }
    return -1;
}

static int read(ISSuperIOSMCFamily &chip, const char *name) {
    const int i = find(chip, name);
    return i < 0 ? -1 : chip.getTemperature(i);
}

// One pass: nothing written, the bank back, one register read an input.
static void pass(ISSuperIOSMCFamily &chip, uint16_t id) {
    const uint8_t bank = gChip.bankRegister;
    gChip.forgetHistory();
    chip.updateTemperatures();
    CHECK(gChip.writes.empty(), "%04X: reading temperatures writes no register", id);
    CHECK(gChip.bankRegister == bank, "%04X: bank register back", id);
    CHECK((int)gChip.reads.size() == chip.getNumberOfTemperatures(), "%04X: %zu reads for %d inputs", id,
          gChip.reads.size(), chip.getNumberOfTemperatures());
    CHECK(gChip.sharedAccesses == 0, "%04X: the EC is kept out", id);
}

// NCT6779D and later: a register for each pin.
static void testDirectNuvoton() {
    struct { uint16_t id; int inputs; } kChips[] = {
        { 0xC562, 6 }, { 0xC803, 6 }, { 0xC911, 6 }, { 0xD121, 6 }, { 0xD352, 6 },
        { 0xD423, 7 }, { 0xD451, 7 }, { 0xD42B, 7 }, { 0xD428, 7 }, { 0xD802, 8 }, { 0xD806, 8 } };
    static const char *const kNames[] = {
        "SYSTIN", "CPUTIN", "AUXTIN0", "AUXTIN1", "AUXTIN2", "AUXTIN3", "AUXTIN4", "AUXTIN5" };
    for (const auto &c : kChips) {
        resetNuvoton(c.id);
        for (int i = 0; i < 7; i++) gChip.monitor[(uint16_t)(0x490 + i)] = (uint8_t)(31 + i);
        gChip.monitor[0x4A2] = 38;
        const Chip chip = probe();
        CHECK(chip && chip->getNumberOfTemperatures() == c.inputs, "%04X: %d inputs", c.id, c.inputs);
        pass(*chip, c.id);
        for (int i = 0; i < c.inputs; i++) {
            CHECK(read(*chip, kNames[i]) == 31 + i, "%04X: %s reads %d", c.id, kNames[i], read(*chip, kNames[i]));
        }
        CHECK(chip->getBoardTemperature() == 31, "%04X: SYSTIN is the motherboard", c.id);
        CHECK(chip->getTemperatureRole(find(*chip, "CPUTIN")) == ISSuperIOSMCFamily::kTEMP_CPU, "%04X: CPUTIN", c.id);
        CHECK(chip->getTemperatureRole(find(*chip, "AUXTIN0")) == ISSuperIOSMCFamily::kTEMP_OTHER, "%04X: AUXTIN0", c.id);
    }
}

// The older parts: firmware chooses what a register shows.
static void testSelectedNuvoton() {
    for (uint16_t id : { 0xB472, 0xC333 }) {
        resetNuvoton(id);
        // The first register shows the CPU over PECI, the others two pins.
        gChip.monitor[0x621] = 0x0C; gChip.monitor[0x622] = 0x02; gChip.monitor[0x623] = 0xE1;
        gChip.monitor[0x027] = 70; gChip.monitor[0x150] = 44; gChip.monitor[0x250] = 33;
        const Chip chip = probe();
        CHECK(chip->getNumberOfTemperatures() == 2, "%04X: %d pins", id, chip->getNumberOfTemperatures());
        pass(*chip, id);
        CHECK(read(*chip, "CPUTIN") == 44 && read(*chip, "SYSTIN") == 33 && chip->getBoardTemperature() == 33,
              "%04X: by source, not by register", id);
    }
    for (uint16_t id : { 0xC452, 0xD281, 0xD283, 0xD2A3 }) {
        resetNuvoton(id);
        gChip.monitor[0x0B0] = 1; gChip.monitor[0x0B1] = 1; gChip.monitor[0x0B2] = 3;
        gChip.monitor[0x010] = 35; gChip.monitor[0x011] = 35; gChip.monitor[0x012] = 41;
        const Chip chip = probe();
        CHECK(chip->getNumberOfTemperatures() == 2, "%04X: a pin shown twice is listed once", id);
        pass(*chip, id);
        CHECK(chip->getBoardTemperature() == 35 && read(*chip, "AUXTIN") == 41, "%04X: SYSTIN and AUXTIN", id);
    }
}

static void testITE() {
    // The registers of a ROG Crosshair VII Hero as it was read: input 1 is
    // written by the firmware, 2 is the motherboard's, 3-6 are one sensor.
    resetITE(0x8665, 0x70);
    gChip.monitor[0x21D] = 0x1A; gChip.monitor[0x21E] = 0x00; gChip.monitor[0x21F] = 0x00;
    gChip.monitor[0x029] = 0x24; gChip.monitor[0x02A] = 0x21;
    for (uint16_t reg = 0x02B; reg <= 0x02E; reg++) gChip.monitor[reg] = 0x28;
    Chip chip = probe();
    CHECK(chip->getNumberOfTemperatures() == 3, "8665: %d inputs", chip->getNumberOfTemperatures());
    pass(*chip, 0x8665);
    CHECK(chip->getBoardTemperature() == 33 && read(*chip, "TMPIN1") == 36 && read(*chip, "TMPIN3") == 40,
          "8665: motherboard %u, CPU %d, third %d", chip->getBoardTemperature(), read(*chip, "TMPIN1"), read(*chip, "TMPIN3"));
    CHECK(chip->getTemperatureRole(0) == ISSuperIOSMCFamily::kTEMP_CPU, "8665: input 1 is the CPU's");

    // Another board of the same chip, with a sensor of its own on each input.
    resetITE(0x8665, 0x70);
    gChip.monitor[0x21D] = 0x10; gChip.monitor[0x21E] = 0x32; gChip.monitor[0x21F] = 0x54;
    chip = probe();
    CHECK(chip->getNumberOfTemperatures() == 6, "8665: six sources, six inputs");

    // Gigabyte: 1 system, 3 CPU, and 4-6 where register 0x77 gives them the pin.
    for (uint16_t id : { 0x8686, 0x8688, 0x8689 }) {
        for (bool smbus : { true, false }) {
            resetITE(id, 0x70, smbus);
            gChip.monitor[0x077] = 0x26;    // 4 temperature, 5 voltage, 6 temperature
            for (uint16_t i = 0; i < 6; i++) gChip.monitor[(uint16_t)(0x029 + i)] = (uint8_t)(35 + i);
            chip = probe();
            CHECK(chip->getNumberOfTemperatures() == 5 && find(*chip, "TMPIN5") < 0, "%04X: a voltage pin is no input", id);
            pass(*chip, id);
            CHECK(chip->getBoardTemperature() == 35 && read(*chip, "TMPIN6") == 40, "%04X: values", id);
            CHECK(chip->getTemperatureRole(find(*chip, "TMPIN3")) == ISSuperIOSMCFamily::kTEMP_CPU, "%04X: CPU", id);
        }
    }
}

static void testNuvotonEC() {
    for (uint16_t id : { 0xC732, 0xB270, 0xD592 }) {
        resetNuvotonEC(id);
        gChip.monitor[0x1A0] = 0x46;            // CPU over TSI: not an input of the chip
        gChip.monitor[0x1A1] = 0x0C;            // thermistor 1
        gChip.monitor[0x1A2] = 0x81;            // local, with the flag bit
        gChip.monitor[0x1A3] = 0x60;            // VCC
        gChip.monitor[0x102] = 47; gChip.monitor[0x104] = 39; gChip.monitor[0x106] = 200;
        const Chip chip = probe();
        CHECK(chip && chip->getNumberOfTemperatures() == 2 && chip->getNumberOfVoltages() == 1, "%04X: channels", id);
        pass(*chip, id);
        CHECK(read(*chip, "Thermistor 1") == 47 && read(*chip, "Local") == 39, "%04X: values", id);
        CHECK(chip->getBoardTemperature() == 0, "%04X: no input is called the motherboard's", id);
    }
}

static void testValuesThatMakeNoSense() {
    resetNuvoton(0xD42B);
    const Chip chip = probe();
    struct { uint8_t raw; int celsius; } kValues[] = {
        { 1, 1 }, { 45, 45 }, { 124, 124 },
        { 0x00, 0 }, { 0x7D, 0 }, { 0x7F, 0 }, { 0x80, 0 }, { 0xC2, 0 }, { 0xFF, 0 } };
    for (const auto &v : kValues) {
        gChip.monitor[0x490] = v.raw;
        chip->updateTemperatures();
        CHECK(chip->getBoardTemperature() == v.celsius, "raw 0x%02X is %d, got %u", v.raw, v.celsius,
              chip->getBoardTemperature());
    }
    gChip.monitor[0x490] = 45;
    gChip.monitorLocked = true;
    chip->updateTemperatures();
    CHECK(chip->getBoardTemperature() == 0, "a chip that does not answer has no temperature");
    CHECK(chip->getTemperature(-1) == 0 && chip->getTemperature(99) == 0 && !chip->getTemperatureName(99)[0], "out of range");
}

int main() {
    testDirectNuvoton();
    testSelectedNuvoton();
    testITE();
    testNuvotonEC();
    testValuesThatMakeNoSense();
    printf("board temperatures: %d checks, %d failures\n", gChecks, gFailures);
    return gFailures ? 1 : 0;
}
