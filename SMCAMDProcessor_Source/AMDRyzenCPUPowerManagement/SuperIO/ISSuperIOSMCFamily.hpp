//
//  ISSuperIOSMCFamily.hpp
//  AMDRyzenCPUPowerManagement
//
//  Created by trulyspinach, modified by Droga (2026) on 5/17/20.
//

#ifndef ISSuperIOSMCFamily_hpp
#define ISSuperIOSMCFamily_hpp

class ISSuperIOSMCFamily {

    
public:
    virtual ~ISSuperIOSMCFamily() = default;
    
    // Every driver overrides these. They have bodies all the same: the kernel
    // refuses to load a kext with a virtual function that is nowhere, and only
    // says so then.
    virtual int getNumberOfFans() { return 0; }
    virtual const char *getReadableStringForFan(int fan) { return nullptr; }
    
    virtual uint32_t getRPMForFan(int fan) { return 0; }
    // Does getRPMForFan(fan) reflect a tachometer sample the driver trusts?
    // Every driver here tracks it per fan (an implausible sample is held back
    // and flagged); selector 94 reports it and the selector 95 start-up floor
    // only trusts a valid reading. The default keeps a family without tracking
    // usable.
    virtual bool getFanRPMValid(int fan) { return true; }
    virtual bool getFanAutoControlMode(int fan) { return false; }
    virtual uint8_t getFanThrottle(int fan) { return 0; }
    
    virtual void updateFanRPMS() {}
    virtual void updateFanControl() {}
    
    virtual void overrideFanControl(int fan, uint8_t thr) {}
    virtual void setDefaultFanControl(int fan) {}

    // Called from the work loop after a wake from sleep. Firmware may put the
    // chip back to its power-on state on resume (Linux it87 and nct6683 have
    // resume handlers for this), so a family re-applies here whatever its
    // probe set up. The default has nothing to redo.
    virtual void resume() {}

    // Brackets a batch of register accesses. A family whose chip is shared
    // with another master (ITE: the board's embedded controller, over SMBus)
    // takes the chip here and gives it back in endAccess(). Calls nest; every
    // I/O method of such a family brackets itself, so a caller only needs
    // these to turn several calls into one hand-over.
    virtual void beginAccess() {}
    virtual void endAccess() {}

    // The CPU temperature for the firmware's own fan curves. On some boards
    // those curves run on a chip input that only holds the last value written
    // to it, and nothing writes it under macOS: the curves then follow the
    // temperature of the moment the board booted or woke. A family whose chip
    // has such an input writes it here and returns true; the default has no
    // such input. Caller holds superIOLock.
    virtual bool feedCPUTemperature(uint8_t celsius) { return false; }

    virtual uint8_t readReg(uint16_t reg) { return 0; }
    virtual void writeReg(uint16_t reg, uint8_t val) {}

    // Is a fan input wired up on this board? A chip can have more tachometer
    // inputs than the board connects: the firmware gives the pins of unused
    // inputs to other functions, and their registers then read 0 rpm forever.
    // A family that can tell (NCT6799D reads its pin configuration, as Linux
    // nct6775 does) returns false for those, and selector 94 flags them so the
    // app leaves them out. Fan indices never move: an input that is not wired
    // keeps its slot. Kept last so the vtable layout of the entries above is
    // unchanged. The default is that every input is wired.
    virtual bool isFanPresent(int fan) { return true; }

    // ------------------------------------------------------------------
    // Board voltages (kext 3.44.0).
    //
    // A family reads the analog inputs of its chip in updateVoltages(),
    // called from the same once-a-second pass as the tachometers
    // (refreshFanTelemetryIfStale, caller holds superIOLock, inside
    // beginAccess/endAccess). It keeps the raw ADC codes; the app turns them
    // into volts: code x the chip's ADC step (getVoltageStep), doubled where
    // the chip divides the input by two internally (kVOLTAGE_DOUBLED). What
    // an input is wired to on a given board, and the board's resistor
    // divider, the chip cannot know: the app takes that from a board table.
    // Kept last so the vtable layout of the entries above is unchanged.
    // ------------------------------------------------------------------
    static constexpr int kMAX_VOLTAGES = 24;
    // getVoltageFlags() bits, published as bits 16+ of selector 105.
    static constexpr uint8_t kVOLTAGE_SAMPLED = 0x01; // code holds a real read
    static constexpr uint8_t kVOLTAGE_PRESENT = 0x02; // input enabled on this chip/board
    static constexpr uint8_t kVOLTAGE_DOUBLED = 0x04; // internal /2 divider: volts = 2 x code x step

    virtual void updateVoltages() {}

    // The chip's fans can be read but not driven: fan writes are refused
    // (user client) or dropped (curve engine, thermal guard).
    virtual bool isFanControlReadOnly() { return false; }

    int getNumberOfVoltages() const { return voltageCount; }
    // The ADC step in units of 10 uV (800 = 8 mV); 0 when the chip has none.
    uint16_t getVoltageStep() const { return voltageCount > 0 ? voltageStep : 0; }
    uint16_t getVoltageCode(int input) const {
        return (input >= 0 && input < voltageCount) ? voltageCodes[input] : 0;
    }
    uint8_t getVoltageFlags(int input) const {
        return (input >= 0 && input < voltageCount) ? voltageFlags[input] : 0;
    }
    // The chip's own name for the input (its pin, or "" for a plain one).
    const char *getVoltageName(int input) const {
        if (input < 0 || input >= voltageCount || !voltageNames[input]) return "";
        return voltageNames[input];
    }

    // ------------------------------------------------------------------
    // Fans taken from the firmware (kext 3.47.0).
    //
    // overrideFanControl() takes a fan: the first call for a fan the
    // firmware has reads what the firmware had in that fan's registers, and
    // setDefaultFanControl() puts all of it back, the duty as well as the
    // mode. A header the BIOS runs in manual mode has no curve behind it:
    // with only its mode restored it kept our last duty for ever.
    // setDefaultFanControl() on a fan the firmware already has writes
    // nothing. Reading at the take, not at the probe, also means that a chip
    // probed again, or one the firmware programmed differently on wake, is
    // given back what the firmware had last.
    // ------------------------------------------------------------------
    static constexpr int kMAX_HELD_FANS = 16;
    bool isFanHeld(int fan) const {
        return fan >= 0 && fan < kMAX_HELD_FANS && fanHeld[fan];
    }
    // The duty last written to a fan this driver holds.
    uint8_t getHeldDuty(int fan) const { return isFanHeld(fan) ? fanHeldDuty[fan] : 0; }

    // ------------------------------------------------------------------
    // Board temperatures (kext 3.47.0).
    //
    // The constructor of a family lists the chip's temperature inputs with
    // addTemperature(); updateTemperatures() reads one byte for each, in
    // degrees Celsius, inside the caller's sensor pass (superIOLock held). An
    // input nothing is wired to reads a value no running computer has (0,
    // below 0, or the end of the scale); it reports 0 here, "no reading". An
    // open thermistor input can also read a believable number, and nothing in
    // the chip tells that apart, so the names are the chip's own pins and
    // only the inputs that board makers use alike carry a role.
    // ------------------------------------------------------------------
    static constexpr int kMAX_TEMPERATURES = 16;
    enum TemperatureRole : uint8_t { kTEMP_OTHER = 0, kTEMP_CPU = 1, kTEMP_BOARD = 2 };

    virtual void updateTemperatures();

    int getNumberOfTemperatures() const { return temperatureCount; }
    // Degrees Celsius, 0 for no reading.
    uint8_t getTemperature(int input) const {
        return (input >= 0 && input < temperatureCount) ? temperatures[input] : 0;
    }
    const char *getTemperatureName(int input) const {
        return (input >= 0 && input < temperatureCount) ? temperatureNames[input] : "";
    }
    uint8_t getTemperatureRole(int input) const {
        return (input >= 0 && input < temperatureCount) ? temperatureRoles[input] : (uint8_t)kTEMP_OTHER;
    }
    // The motherboard's own temperature, 0 when the chip has none.
    uint8_t getBoardTemperature() const {
        for (int i = 0; i < temperatureCount; i++) {
            if (temperatureRoles[i] == kTEMP_BOARD) return temperatures[i];
        }
        return 0;
    }

protected:
    int temperatureCount = 0;
    uint16_t temperatureRegs[kMAX_TEMPERATURES]{};
    const char *temperatureNames[kMAX_TEMPERATURES]{};
    uint8_t temperatureRoles[kMAX_TEMPERATURES]{};
    uint8_t temperatures[kMAX_TEMPERATURES]{};

    void addTemperature(uint16_t reg, const char *name, uint8_t role) {
        if (temperatureCount >= kMAX_TEMPERATURES) return;
        temperatureRegs[temperatureCount] = reg;
        temperatureNames[temperatureCount] = name;
        temperatureRoles[temperatureCount] = role;
        temperatureCount++;
    }
    // The register is a signed byte. LibreHardwareMonitor drops the same
    // ends of the scale.
    void storeTemperature(int i, uint8_t raw) {
        const int8_t celsius = (int8_t)raw;
        temperatures[i] = (celsius > 0 && celsius < 125) ? raw : 0;
    }

    bool fanHeld[kMAX_HELD_FANS]{};
    uint8_t fanHeldDuty[kMAX_HELD_FANS]{};

    void noteFanTaken(int fan, uint8_t duty) {
        if (fan < 0 || fan >= kMAX_HELD_FANS) return;
        fanHeld[fan] = true;
        fanHeldDuty[fan] = duty;
    }
    void noteFanGivenBack(int fan) {
        if (fan >= 0 && fan < kMAX_HELD_FANS) fanHeld[fan] = false;
    }

    int voltageCount = 0;
    uint16_t voltageStep = 0;
    uint16_t voltageCodes[kMAX_VOLTAGES]{};
    uint8_t voltageFlags[kMAX_VOLTAGES]{};
    const char *voltageNames[kMAX_VOLTAGES]{};

    // Records one read of input i.
    void storeVoltage(int i, uint16_t code) {
        if (i < 0 || i >= voltageCount) return;
        voltageCodes[i] = code;
        voltageFlags[i] = (uint8_t)(voltageFlags[i] | kVOLTAGE_SAMPLED);
    }
};

// One hand-over of the chip for the lifetime of the object; nests.
class ISSuperIOAccess {
    ISSuperIOSMCFamily &chip;
public:
    explicit ISSuperIOAccess(ISSuperIOSMCFamily &c) : chip(c) { chip.beginAccess(); }
    ~ISSuperIOAccess() { chip.endAccess(); }
    ISSuperIOAccess(const ISSuperIOAccess &) = delete;
    ISSuperIOAccess &operator=(const ISSuperIOAccess &) = delete;
};

inline void ISSuperIOSMCFamily::updateTemperatures() {
    ISSuperIOAccess access(*this);
    for (int i = 0; i < temperatureCount; i++) storeTemperature(i, readReg(temperatureRegs[i]));
}

#endif /* ISSuperIOSMCFamily_hpp */
