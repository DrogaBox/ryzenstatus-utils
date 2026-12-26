//
//  ISSuperIOSMCFamily.hpp
//  AMDRyzenCPUPowerManagement
//
//  Created by trulyspinach, modified by Droga (2026) on 5/17/20.
//

#ifndef ISSuperIOSMCFamily_hpp
#define ISSuperIOSMCFamily_hpp

#include <stdint.h>

class ISSuperIOSMCFamily {

    
public:
    virtual ~ISSuperIOSMCFamily() = default;
    
    virtual int getNumberOfFans() { return 0; }
    virtual const char *getReadableStringForFan(int fan) { return ""; }
    
    virtual uint32_t getRPMForFan(int fan) { return 0; }
    // Does getRPMForFan(fan) reflect a tachometer sample the driver trusts?
    // Every driver here tracks it per fan (an implausible sample is held back
    // and flagged); selector 94 reports it and the selector 95 start-up floor
    // only trusts a valid reading. The default keeps a family without tracking
    // usable.
    virtual bool getFanRPMValid(int fan) { return true; }
    virtual bool getFanAutoControlMode(int fan) { return true; }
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

protected:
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

public:
    // ------------------------------------------------------------------
    // Board temperatures (Linux nct6775-core.c NCT6798/6799 + SB-TSI).
    //
    // Signed 0.1 C units (deci-C); INT16_MIN marks invalid/unsampled.
    // Kept at the end of the class so existing vtable slots stay intact.
    // ------------------------------------------------------------------
    static constexpr int kMAX_TEMPS = 12;
    static constexpr uint8_t kTEMP_SAMPLED   = 0x01;
    static constexpr uint8_t kTEMP_VALID     = 0x02;
    static constexpr uint8_t kTEMP_DUPLICATE = 0x04;
    static constexpr int16_t kTEMP_DECI_INVALID = (int16_t)-32768;

    virtual void updateTemperatures() {}

    int getNumberOfTemperatures() const { return tempCount; }
    int16_t getTemperatureDeciC(int input) const {
        return (input >= 0 && input < tempCount) ? tempDeciC[input] : kTEMP_DECI_INVALID;
    }
    uint8_t getTemperatureFlags(int input) const {
        return (input >= 0 && input < tempCount) ? tempFlags[input] : 0;
    }
    const char *getTemperatureName(int input) const {
        if (input < 0 || input >= tempCount || !tempNames[input]) return "";
        return tempNames[input];
    }

protected:
    int tempCount = 0;
    int16_t tempDeciC[kMAX_TEMPS]{};
    uint8_t tempFlags[kMAX_TEMPS]{};
    const char *tempNames[kMAX_TEMPS]{};

    void storeTemperature(int i, int16_t deciC, bool valid) {
        if (i < 0 || i >= tempCount) return;
        const uint8_t persist = (uint8_t)(tempFlags[i] & kTEMP_DUPLICATE);
        tempDeciC[i] = valid ? deciC : kTEMP_DECI_INVALID;
        tempFlags[i] = (uint8_t)(persist | kTEMP_SAMPLED | (valid ? kTEMP_VALID : 0));
    }
};

#endif /* ISSuperIOSMCFamily_hpp */
