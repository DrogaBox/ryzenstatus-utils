//
//  A tick of a timer that is under way when the Mac goes to sleep, restarts or
//  shuts down. xnu does not wait for it when the timer is disabled, only the
//  gate of the work loop does (IOTimerEventSource::disable, IOWorkLoop::runAction),
//  and the work loop here behaves the same. run.sh cuts the driver's lines out.
//

#include <functional>
#include <initializer_list>
#include <stdint.h>
#include <stdio.h>

using IOReturn = int;
using IOOptionBits = uint32_t;
enum { kIOReturnSuccess = 0, kIOPMAckImplied = 0 };
#define HF_TEMP_SAMPLE_PERIOD 500
static void IOLog(const char *, ...) {}
static uint64_t gNow = 1000;
static uint64_t rdtsc64() { return gNow; }
struct OSObject {};

struct IOTimerEventSource {
    bool enabled = true;
    uint64_t deadline = 0;      // abstime of the real one: kept while disabled
    bool scheduled = false;     // a thread call is waiting for it
    void setTimeoutMS(uint32_t ms) { deadline = gNow + ms; scheduled = enabled; }
    void cancelTimeout() { deadline = 0; scheduled = false; }
    void disable() { enabled = false; scheduled = false; }
    void enable() { enabled = true; scheduled = deadline != 0; }
};
static void armCoalescedTimeout(IOTimerEventSource *timer, uint32_t ms) { timer->setTimeoutMS(ms); }

struct IOWorkLoop {
    IOTimerEventSource *timers[2] {};
    std::function<void()> underWay;     // holds the gate until it returns
    using Action = IOReturn (*)(OSObject *, void *, void *, void *, void *);
    void finishTick() { if (underWay) { auto tick = underWay; underWay = nullptr; tick(); } }
    IOReturn runAction(Action action, OSObject *target) { finishTick(); return action(target, nullptr, nullptr, nullptr, nullptr); }
    void disableAllEventSources() { for (auto *t : timers) if (t) t->disable(); }
    void enableAllEventSources() { for (auto *t : timers) if (t) t->enable(); }
};

struct IOService : OSObject { void systemWillShutdown(IOOptionBits) {} };
struct AMDRyzenCPUPowerManagement : IOService {
    IOWorkLoop loop;
    IOTimerEventSource main, sensors;
    IOWorkLoop *workLoop = &loop;
    IOTimerEventSource *timerEvent_main = &main, *timerEvent_tempe = &sensors;
    bool mainSamplingIdle = false, seedNextSample = false, serviceInitialized = true, pendingReinit = false;
    bool pwrEnergySeeded = true, wentToSleep = false;
    uint64_t pwrLastTSC = 0;

    bool fansHeld = true;       // by this driver, else by the firmware
    int ticksWhileOff = 0;
    bool off = false;

    AMDRyzenCPUPowerManagement() { loop.timers[0] = &main; loop.timers[1] = &sensors; }
    void suspendBoardEC() {}
    void resumeBoardEC() {}
    void suspendDimms() {}
    void resumeDimms() {}
    void forgetSMUSettingsForSleep() {}
    void suspendFans(const char *) { fansHeld = false; }
    void stopWorkLoop();
    void resumeWorkLoop();
    IOReturn setPowerState(unsigned long ordinal, IOService *);
    void systemWillShutdown(IOOptionBits);

    // What the first tick after a wake does last, and any tick at its end.
    void postWakeTick() {
        if (off) ticksWhileOff++;
        pendingReinit = false;
        fansHeld = true;
        armCoalescedTimeout(timerEvent_main, 1000);
    }
    void firstTick() {
        if (off) ticksWhileOff++;
        serviceInitialized = true;
        timerEvent_main->setTimeoutMS(1);
    }
    void sensorTick() {
        if (off) ticksWhileOff++;
        armCoalescedTimeout(timerEvent_tempe, 500);
    }
};
using Kext = AMDRyzenCPUPowerManagement;
#include "sleep.inc"

static int gChecks, gFailed;
#define CHECK(condition, ...) do { \
    gChecks++; \
    if (!(condition)) { gFailed++; printf("FAIL line %d: ", __LINE__); printf(__VA_ARGS__); printf("\n"); } \
} while (0)

int main() {
    for (int which = 0; which < 4; which++) {
        for (bool shutdown : { false, true }) {
            Kext k;
            k.main.setTimeoutMS(10);
            k.sensors.setTimeoutMS(10);
            if (which == 1) k.loop.underWay = [&] { k.postWakeTick(); };
            if (which == 2) k.loop.underWay = [&] { k.firstTick(); };
            if (which == 3) k.loop.underWay = [&] { k.sensorTick(); };
            if (shutdown) k.systemWillShutdown(0);
            else k.setPowerState(0, nullptr);
            k.off = true;
            k.loop.finishTick();
            CHECK(k.ticksWhileOff == 0, "tick %d goes on after the driver said it was ready", which);
            CHECK(!k.fansHeld, "tick %d took the fans back", which);
            CHECK(!k.serviceInitialized, "tick %d", which);
            CHECK(!k.main.scheduled && !k.sensors.scheduled, "a timer is waiting while off");
            if (shutdown) continue;

            k.off = false;
            gNow += 1000000;
            k.setPowerState(1, nullptr);
            CHECK(k.pendingReinit && k.serviceInitialized && !k.pwrEnergySeeded, "the first tick will set everything up again");
            CHECK(k.main.scheduled && k.main.deadline == gNow + 250, "250 ms after the wake, not at once");
            CHECK(k.sensors.scheduled && k.sensors.deadline == gNow + 500, "the sensors after them");
        }
    }
    // Asleep again before that first tick.
    Kext k;
    k.setPowerState(0, nullptr);
    k.setPowerState(1, nullptr);
    k.setPowerState(0, nullptr);
    CHECK(k.pendingReinit && !k.main.scheduled, "still to do at the next wake");

    // A deadline left behind would fire the moment the timers are enabled,
    // before the wake has set its flags.
    Kext w;
    w.loop.underWay = [&] { w.postWakeTick(); };
    w.setPowerState(0, nullptr);
    w.loop.enableAllEventSources();
    CHECK(!w.main.scheduled && !w.sensors.scheduled, "no old deadline survives the sleep");

    printf("sleep: %d checks, %d failed\n", gChecks, gFailed);
    return gFailed ? 1 : 0;
}
