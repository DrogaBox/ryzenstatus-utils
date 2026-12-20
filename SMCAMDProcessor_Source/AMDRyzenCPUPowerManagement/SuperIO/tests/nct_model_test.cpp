// Exercises ISSuperIONCT67XXModel.hpp against the Linux nct6775 tables it
// transcribes. Run: tests/run.sh
#include <cstdio>
#include <cstring>
#include "../ISSuperIONCT67XXModel.hpp"

using namespace NCT67XXModel;

static int failures, checks;
#define CHECK(c) do { checks++; if (!(c)) { failures++; printf("FAIL line %d: %s\n", __LINE__, #c); } } while (0)

struct ChipCase { uint16_t id; Kind kind; uint8_t fans; uint16_t vbat; int volts; };
static const ChipCase kChips[] = {
    { 0xC450, Kind::NCT6106, 3, 0x318, 9 },
    { 0xD280, Kind::NCT6116, 5, 0x318, 9 },
    { 0xD281, Kind::NCT6116, 5, 0x318, 9 },
    { 0xD282, Kind::NCT6116, 5, 0x318, 9 },
    { 0xD283, Kind::NCT6126, 5, 0x318, 10 },
    { 0xD284, Kind::NCT6126, 5, 0x318, 10 },
    { 0xD2A0, Kind::NCT6126, 5, 0x318, 10 },
    { 0xD2A7, Kind::NCT6126, 5, 0x318, 10 },
    { 0xB470, Kind::NCT6775, 3, 0x05D, 9 },
    { 0xB477, Kind::NCT6775, 3, 0x05D, 9 },
    { 0xC330, Kind::NCT6776, 3, 0x05D, 9 },
    { 0xC337, Kind::NCT6776, 3, 0x05D, 9 },
    { 0xC560, Kind::NCT6779, 5, 0x05D, 15 },
    { 0xC567, Kind::NCT6779, 5, 0x05D, 15 },
    { 0xC800, Kind::NCT6791, 6, 0x05D, 15 },
    { 0xC803, Kind::NCT6791, 6, 0x05D, 15 },
    { 0xC807, Kind::NCT6791, 6, 0x05D, 15 },
    { 0xC910, Kind::NCT6792, 6, 0x05D, 15 },
    { 0xC911, Kind::NCT6792, 6, 0x05D, 15 },
    { 0xC913, Kind::NCT6792, 6, 0x05D, 15 },
    { 0xC917, Kind::NCT6792, 6, 0x05D, 15 },
    { 0xD120, Kind::NCT6793, 6, 0x05D, 15 },
    { 0xD121, Kind::NCT6793, 6, 0x05D, 15 },
    { 0xD127, Kind::NCT6793, 6, 0x05D, 15 },
    { 0xD350, Kind::NCT6795, 6, 0x05D, 15 },
    { 0xD352, Kind::NCT6795, 6, 0x05D, 15 },
    { 0xD357, Kind::NCT6795, 6, 0x05D, 15 },
    { 0xD420, Kind::NCT6796, 7, 0x05D, 15 },
    { 0xD423, Kind::NCT6796, 7, 0x05D, 15 },
    { 0xD427, Kind::NCT6796, 7, 0x05D, 15 },
    { 0xD428, Kind::NCT6798, 7, 0x05D, 15 },
    { 0xD429, Kind::NCT6798, 7, 0x05D, 15 },
    { 0xD42A, Kind::NCT6798, 7, 0x05D, 15 },
    { 0xD42B, Kind::NCT6798, 7, 0x05D, 15 },
    { 0xD42F, Kind::NCT6798, 7, 0x05D, 15 },
    { 0xD450, Kind::NCT6797, 7, 0x05D, 15 },
    { 0xD451, Kind::NCT6797, 7, 0x05D, 15 },
    { 0xD457, Kind::NCT6797, 7, 0x05D, 15 },
    { 0xD800, Kind::NCT6799, 7, 0x05D, 18 },
    { 0xD802, Kind::NCT6799, 7, 0x05D, 18 },
    { 0xD806, Kind::NCT6799, 7, 0x05D, 18 },
    { 0xD807, Kind::NCT6799, 7, 0x05D, 18 },
};

static void testChips() {
    for (const auto &c : kChips) {
        CHECK(kindOf(c.id) == c.kind);
        CHECK(fanCount(c.kind) == c.fans);
        CHECK(vbatCtrlReg(c.kind) == c.vbat);
        CHECK(vbatCtrlReg(c.id) == c.vbat);
        CHECK(voltageCount(c.kind) == c.volts);
        CHECK(kindName(c.kind) != nullptr && kindName(c.kind)[0] != 0);
        // Every chip has its own register tables and every channel has an address.
        for (uint8_t i = 0; i < c.fans; i++) {
            CHECK(fanRpmRegs(c.kind)[i] != 0);
            CHECK(fanModeRegs(c.kind)[i] != 0);
            CHECK(fanPwmRegs(c.kind)[i] != 0);
        }
        CHECK(voltageRegs(c.kind) != nullptr);
        for (int i = 0; i < c.volts; i++) {
            CHECK(voltageName(c.kind, i) != nullptr && voltageName(c.kind, i)[0] != 0);
        }
    }
    // Linux does not list these ids: not recognized by the masked probe.
    CHECK(kindOf(0x0000) == Kind::NONE);
    CHECK(kindOf(0xFFFF) == Kind::NONE);
    CHECK(kindOf(0xC451) == Kind::NCT6106);
    CHECK(kindOf(0xC458) == Kind::NONE);
    CHECK(kindOf(0xD429) == Kind::NCT6798);
    CHECK(kindOf(0xD410) == Kind::NONE);
    CHECK(kindOf(0xD801) == Kind::NCT6799);
    CHECK(fanCount(Kind::NONE) == 0);

    // Linux lock list: NCT6791 and later only.
    CHECK(!hasIoSpaceLock(Kind::NCT6106));
    CHECK(!hasIoSpaceLock(Kind::NCT6775));
    CHECK(!hasIoSpaceLock(Kind::NCT6779));
    CHECK(hasIoSpaceLock(Kind::NCT6791));
    CHECK(hasIoSpaceLock(Kind::NCT6792));
    CHECK(hasIoSpaceLock(Kind::NCT6793));
    CHECK(hasIoSpaceLock(Kind::NCT6795));
    CHECK(hasIoSpaceLock(Kind::NCT6796));
    CHECK(hasIoSpaceLock(Kind::NCT6797));
    CHECK(hasIoSpaceLock(Kind::NCT6798));
    CHECK(hasIoSpaceLock(Kind::NCT6799));

    // Fan count matches Linux pwm_num and per-chip register bases.
    CHECK(fanRpmRegs(Kind::NCT6106)[0] == 0x20);
    CHECK(fanModeRegs(Kind::NCT6106)[0] == 0x113);
    CHECK(fanPwmRegs(Kind::NCT6106)[0] == 0x119);
    CHECK(fanRpmRegs(Kind::NCT6775)[0] == 0x630);
    CHECK(fanModeRegs(Kind::NCT6775)[0] == 0x102);
    CHECK(fanPwmRegs(Kind::NCT6775)[0] == 0x109);
    CHECK(fanRpmRegs(Kind::NCT6799)[6] == 0x4CE);
    CHECK(fanModeRegs(Kind::NCT6799)[6] == 0xB02);
    CHECK(fanPwmRegs(Kind::NCT6799)[6] == 0xB09);
}

static void testFanMode() {
    // Linux reg_to_pwm_enable(): (reg >> 4) & 7, bit 7 ignored.
    CHECK(!fanAutoMode(0x00));
    CHECK(!fanAutoMode(0x0F));
    CHECK(!fanAutoMode(0x80));
    CHECK(fanAutoMode(0x10));
    CHECK(fanAutoMode(0x70));
    CHECK(fanAutoMode(0xF0));
    CHECK(!fanAutoMode(0x8F));
    // Linux store_pwm_enable(manual): reg &= 0x0f; bits 7:4 become 0, low nibble kept.
    CHECK(manualModeValue(0xAB) == 0x0B);
    CHECK(manualModeValue(0x80) == 0x00);
    CHECK(manualModeValue(0xFF) == 0x0F);
}

static void testFanRead() {
    // RPM register: straight value.
    CHECK(fanRpmFromReg(Kind::NCT6799, 0x03E8, 0) == 1000);
    // 13-bit count: 1350000 / count.
    CHECK(fanRpmFromReg(Kind::NCT6776, 0x0001, 0) == 1350000u);
    CHECK(fanRpmFromReg(Kind::NCT6776, 0x0002, 0) == 675000u);
    CHECK(fanRpmFromReg(Kind::NCT6116, 0xFF1F, 0) == 0);
    CHECK(fanRpmFromReg(Kind::NCT6126, 0xFFFF, 0) == 0);
    CHECK(fanRpmFromReg(Kind::NCT6106, 0x1F00, 0) == 1350000u / 0x3E0);
    // 16-bit count with divider.
    CHECK(fanRpmFromReg(Kind::NCT6775, 100, 0) == 13500u);
    CHECK(fanRpmFromReg(Kind::NCT6775, 100, 1) == 6750u);
    CHECK(fanRpmFromReg(Kind::NCT6775, 0xFFFF, 0) == 0);
    CHECK(fanRpmFromReg(Kind::NCT6775, 0, 7) == 0);
}

static void testPins() {
    PinConfig c{};
    PinMasks m;

    // NCT6775: CR2C bits 6/7, fan4 on CR2A bit 7 clear.
    c = PinConfig{};
    m = pinMasks(Kind::NCT6775, c);
    CHECK(m.fan == 0x0B); // channels 0,1 + fan4 (bit3 is outside fanCount 3)
    CHECK(m.pwm == 0x03);
    c.cr2c = 0xC0;
    c.cr2a = 0x80;
    m = pinMasks(Kind::NCT6775, c);
    CHECK(m.fan == 0x07); // 0x43 & ... = bits 0,1,6 -> Wait 0x03 | (fan3<<2)=0x07; fan4 false
    CHECK(m.fan == 0x07);
    CHECK(m.pwm == 0x07);

    // NCT6776: enable bits pick gpok or CR24/CR1C.
    c = PinConfig{};
    m = pinMasks(Kind::NCT6776, c);
    CHECK(m.fan == 0x07); // fan3 on unless CR24 bit 6
    CHECK(m.pwm == 0x07);
    c.cr24 = 0x40; // fan3 disabled
    c.cr1c = 0x03; // fan4, fan5 enabled
    m = pinMasks(Kind::NCT6776, c);
    CHECK(m.fan == 0x1B); // bits 0,1,3,4
    CHECK(m.pwm == 0x03);
    c.sioEnable = 0xE0;
    c.cr27 = 0x80; // gpok -> fan3,4,5 all high
    m = pinMasks(Kind::NCT6776, c);
    CHECK(m.fan == 0x1F);
    CHECK(m.pwm == 0x07);

    // NCT6106.
    c = PinConfig{};
    m = pinMasks(Kind::NCT6106, c);
    CHECK(m.fan == 0x07);
    CHECK(m.pwm == 0x03);
    c.cr24 = 0x88; // fan3 disabled, pwm3 set
    m = pinMasks(Kind::NCT6106, c);
    CHECK(m.fan == 0x03);
    CHECK(m.pwm == 0x07);

    // NCT6116 / NCT6126.
    c = PinConfig{};
    m = pinMasks(Kind::NCT6116, c);
    CHECK(m.fan == 0x07);
    CHECK(m.pwm == 0x03);
    c.cr2b = 0x90; // fan3 disabled (bit4 set), fan4/fan5 on bit7
    c.cr24 = 0x08;
    m = pinMasks(Kind::NCT6116, c);
    CHECK(m.fan == 0x1B);
    CHECK(m.pwm == 0x1B);
    c = PinConfig{};
    c.cr2a = 0x02; // fan5 via pin 94
    c.cr1a = 0x04; // fan4 via pin 65
    c.cr24 = 0x08;
    m = pinMasks(Kind::NCT6126, c);
    CHECK(m.fan == 0x1F);
    CHECK(m.pwm == 0x1F);

    // NCT6779D default shared branch: CR1C active-low bits.
    c = PinConfig{};
    m = pinMasks(Kind::NCT6779, c);
    CHECK(m.fan == 0x1F);
    CHECK(m.pwm == 0x1F);
    c.cr1c = 0xE7; // disable fan3-5 and pwm3-5
    m = pinMasks(Kind::NCT6779, c);
    CHECK(m.fan == 0x03);
    CHECK(m.pwm == 0x03);

    // Channel 7 check on every chip that has one.
    c = PinConfig{};
    m = pinMasks(Kind::NCT6796, c);
    CHECK((m.fan & 0x40) != 0); // !(CR2B bit 2)
    CHECK((m.pwm & 0x40) != 0); // !(CR1D bits 2|3)
    c.cr2b = 0x04;
    c.cr1d = 0x0C;
    m = pinMasks(Kind::NCT6796, c);
    CHECK((m.fan & 0x40) == 0);
    CHECK((m.pwm & 0x40) == 0);

    c = PinConfig{};
    m = pinMasks(Kind::NCT6797, c);
    CHECK((m.fan & 0x40) == 0); // CR1A bit 1 clear
    CHECK((m.pwm & 0x40) == 0); // CR1D bit 4 clear
    c.cr1a = 0x02;
    c.cr1d = 0x10;
    m = pinMasks(Kind::NCT6797, c);
    CHECK((m.fan & 0x40) != 0);
    CHECK((m.pwm & 0x40) != 0);

    c = PinConfig{};
    c.cr2b = 0x04; // disable fan7 default source
    c.cr1d = 0x0C; // disable pwm7 default source
    m = pinMasks(Kind::NCT6798, c);
    CHECK((m.fan & 0x40) == 0);
    CHECK((m.pwm & 0x40) == 0);
    c.cr1b = 0x20; // fan7 alt
    c.creb = 0x04; // pwm7 alt
    m = pinMasks(Kind::NCT6798, c);
    CHECK((m.fan & 0x40) != 0);
    CHECK((m.pwm & 0x40) != 0);

    // NCT6799: CR1C bits 6/7 enable fan4/fan5 when SET.
    c = PinConfig{};
    m = pinMasks(Kind::NCT6779, c);
    CHECK((m.fan & 0x18) == 0x18);
    m = pinMasks(Kind::NCT6799, c);
    CHECK((m.fan & 0x18) == 0); // both clear on 6799
    CHECK((m.pwm & 0x18) == 0x18);
    CHECK((m.fan & 0x40) != 0); // !(CR2B bit2) with VSB_CTL off
    CHECK((m.pwm & 0x40) != 0); // !(CR1D bits) with VSB_CTL off
    c.cr1c = 0xC0;
    m = pinMasks(Kind::NCT6799, c);
    CHECK((m.fan & 0x18) == 0x18);
    c.cr2b = 0x04;
    c.cr1d = 0x0C;
    m = pinMasks(Kind::NCT6799, c);
    CHECK((m.fan & 0x40) == 0);
    CHECK((m.pwm & 0x40) == 0);
    c.cr2f = 0x01; // VSB_CTL removes the remaining default source
    m = pinMasks(Kind::NCT6799, c);
    CHECK((m.fan & 0x40) == 0);
    CHECK((m.pwm & 0x40) == 0);
    c.cre6 = 0x28; // fan6 + pwm6 alt bits
    m = pinMasks(Kind::NCT6799, c);
    CHECK((m.fan & 0x20) != 0);
    CHECK((m.pwm & 0x20) != 0);

    // wiredMask never reports a channel past the chip's fan count.
    c = PinConfig{};
    CHECK(wiredMask(Kind::NCT6775, c) == 0x03); // count 3, fan3 not wired
    CHECK(wiredMask(Kind::NCT6106, c) == 0x07);
    CHECK(wiredMask(Kind::NCT6796, c) == 0x5F);
    CHECK(wiredMask(Kind::NCT6799, c) == 0x5F);
}

static void testVoltages() {
    CHECK(voltageRegs(Kind::NCT6106)[0] == 0x00);
    CHECK(voltageRegs(Kind::NCT6106)[6] == 0x07);
    CHECK(voltageRegs(Kind::NCT6126)[6] == 0x06);
    CHECK(voltageRegs(Kind::NCT6775)[7] == 0x550);
    CHECK(voltageRegs(Kind::NCT6775)[8] == 0x551);
    CHECK(voltageRegs(Kind::NCT6799)[15] == 0x48F);
    CHECK(voltageRegs(Kind::NCT6799)[16] == 0x470);
    CHECK(voltageRegs(Kind::NCT6799)[17] == 0x471);
    CHECK(voltageDoubledMask(Kind::NCT6106) == 0x0018C);
    CHECK(voltageDoubledMask(Kind::NCT6126) == 0x001CC);
    CHECK(voltageDoubledMask(Kind::NCT6797) == 0x0018C);
    CHECK(voltageDoubledMask(Kind::NCT6798) == 0x10F8C);
    CHECK(voltageDoubledMask(Kind::NCT6799) == 0x10F8C);
    CHECK(strcmp(voltageName(Kind::NCT6126, 6), "VHIF") == 0);
    CHECK(strcmp(voltageName(Kind::NCT6799, 8), "VBAT") == 0);
    CHECK(strcmp(voltageName(Kind::NCT6799, 17), "VIN10") == 0);
    CHECK(voltageName(Kind::NCT6106, 9)[0] == 0);
}

int main() {
    testChips();
    testFanMode();
    testFanRead();
    testPins();
    testVoltages();
    printf("nct_model_test: %d checks, %d failures\n", checks, failures);
    return failures ? 1 : 0;
}
