//
//  FanHandover.hpp
//  AMDRyzenCPUPowerManagement
//
//  When the fans this driver drives go back to the firmware, and which come
//  back after a sleep. Kept apart from IOKit so that tests/ can run it against
//  a model of the chip. The caller holds superIOLock for every call.
//

#ifndef FanHandover_hpp
#define FanHandover_hpp

#include "ISSuperIOSMCFamily.hpp"

class FanHandover {
public:
    static constexpr int kMAX_FANS = 16;

    // startDuty: the least duty that is sure to start a rotor that stands
    // still. stoppedRPM: a trusted tachometer below this means standing still.
    constexpr FanHandover(uint8_t startDuty, uint32_t stoppedRPM)
        : startDuty(startDuty), stoppedRPM(stoppedRPM) {}

    // From suspend() to resume() nobody may take a fan.
    bool suspended() const { return isSuspended; }

    // Every held fan back to the firmware. Returns how many.
    static int giveBackAll(ISSuperIOSMCFamily &chip) {
        ISSuperIOAccess access(chip);
        int count = 0;
        for (int fan = 0; fan < kMAX_FANS; fan++) {
            if (!chip.isFanHeld(fan)) continue;
            chip.setDefaultFanControl(fan);
            count++;
        }
        return count;
    }

    // Before a sleep, a shutdown or a restart. The fans under a curve come
    // back by themselves, with the first curve tick after the wake. A manual
    // duty has nobody to repeat it, so it is remembered here.
    int suspend(ISSuperIOSMCFamily *chip, const int8_t *fanToCurve) {
        isSuspended = true;
        if (!chip) return 0;
        for (int fan = 0; fan < kMAX_FANS; fan++) {
            if (chip->isFanHeld(fan) && fanToCurve[fan] < 0) keep(fan, chip->getHeldDuty(fan));
        }
        return giveBackAll(*chip);
    }

    // After a wake, once the chip answers again. A client that died in
    // between owns nothing any more, and its fans stay with the firmware.
    int resume(ISSuperIOSMCFamily *chip, const void *const *owner) {
        isSuspended = false;
        int count = 0;
        for (int fan = 0; fan < kMAX_FANS; fan++) {
            if (!waiting[fan]) continue;
            waiting[fan] = false;
            if (!chip || !owner[fan]) continue;
            // Which rotors stand still is only known from a fresh reading.
            if (count++ == 0) chip->updateFanRPMS();
            write(*chip, fan, duty[fan]);
        }
        return count;
    }

    // A client's manual duty. One sent while the machine goes to sleep waits
    // for the wake.
    void setManualDuty(ISSuperIOSMCFamily &chip, int fan, uint8_t pwm) {
        if (fan < 0 || fan >= kMAX_FANS) return;
        if (isSuspended) { keep(fan, pwm); return; }
        waiting[fan] = false;
        write(chip, fan, pwm);
    }

    // A client gave the fan to the firmware or to a curve.
    void forget(int fan) {
        if (fan >= 0 && fan < kMAX_FANS) waiting[fan] = false;
    }

private:
    const uint8_t startDuty;
    const uint32_t stoppedRPM;
    bool isSuspended = false;
    bool waiting[kMAX_FANS]{};
    uint8_t duty[kMAX_FANS]{};

    void keep(int fan, uint8_t pwm) {
        waiting[fan] = true;
        duty[fan] = pwm;
    }

    // A duty below startDuty may not start a stopped rotor, and nothing would
    // notice: the controller is open loop. So such a duty is raised when the
    // tachometer is trusted and reads a stopped fan. A fan that is already
    // turning keeps the requested duty (holding speed is safe at low duty, and
    // the app's guardOnlyPWM path relies on it), and an untrusted reading
    // changes nothing.
    void write(ISSuperIOSMCFamily &chip, int fan, uint8_t pwm) {
        if (pwm != 0 && pwm < startDuty
            && chip.getFanRPMValid(fan) && chip.getRPMForFan(fan) < stoppedRPM) {
            pwm = startDuty;
        }
        chip.overrideFanControl(fan, pwm);
    }
};

#endif /* FanHandover_hpp */
