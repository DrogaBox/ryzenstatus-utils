// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import Combine
import Foundation
import IOKit

/// Keep Awake sessions on a pretend laptop: nothing here holds this Mac awake, closes its lid or
/// changes `pmset`.
enum KeepAwakeSessionTests {
    private final class Laptop {
        var battery: BatteryInfo? = Laptop.onPower
        var configured = true
        var pmsetAnswers = true
        var sleepDisabled = false
        var sleepWrites: [Bool] = []
        var restoresOnQuit = 0
        var lidClosed = false
        /// How many times the lid check still describes the session that ended.
        var staleLidChecks = 0
        var sleepAnswers: [IOReturn] = []
        var sleepRequests = 0
        var statusChecks = 0
        var assertions = Set<IOPMAssertionID>()
        private var nextAssertion: IOPMAssertionID = 1

        static let onPower = BatteryInfo(percent: 80, isCharging: true, isOnBattery: false, isOnExternalPower: true)
        static let onBattery = BatteryInfo(percent: 80, isCharging: false, isOnBattery: true, isOnExternalPower: false)
        /// macOS lists the battery but not where the power comes from.
        static let unclear = BatteryInfo(percent: 80, isCharging: false, isOnBattery: false, isOnExternalPower: false)

        func manager() -> KeepAwakeManager {
            var system = KeepAwakeSystem()
            system.battery = { self.battery }
            system.externalDisplay = { false }
            system.createAssertion = { _, _, id in
                id = self.nextAssertion
                self.nextAssertion += 1
                self.assertions.insert(id)
                return kIOReturnSuccess
            }
            system.releaseAssertion = { self.assertions.remove($0) }
            system.closedLidStatus = {
                self.statusChecks += 1
                return (self.configured, self.pmsetAnswers ? self.sleepDisabled : nil)
            }
            system.setSleepDisabled = { on, done in
                self.sleepWrites.append(on)
                self.sleepDisabled = on
                done(true)
            }
            system.restoreSleepNow = {
                self.restoresOnQuit += 1
                self.sleepDisabled = false
                return true
            }
            system.lidClosed = { self.lidClosed }
            system.lidSleepIsAllowed = {
                guard self.staleLidChecks > 0 else { return true }
                self.staleLidChecks -= 1
                return false
            }
            system.requestSleep = {
                self.sleepRequests += 1
                return self.sleepAnswers.isEmpty ? kIOReturnSuccess : self.sleepAnswers.removeFirst()
            }
            let manager = KeepAwakeManager(system: system)
            // Ready to follow the automatic rules, as after a launch.
            manager.recoverIfNeeded()
            return manager
        }
    }

    /// Lets what was sent to the main queue run.
    private static func settle(_ seconds: TimeInterval = 0.05) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private static func wait(_ limit: TimeInterval = 4, until done: () -> Bool) {
        let end = Date().addingTimeInterval(limit)
        while !done(), Date() < end { settle(0.02) }
    }

    /// The managers keep observers for as long as they live, as the app's own does.
    private static var kept: [KeepAwakeManager] = []

    private static func session(_ laptop: Laptop, minutes: Int? = 0,
                                _ body: (KeepAwakeManager) -> Void) {
        let manager = laptop.manager()
        kept.append(manager)
        if let minutes { manager.activate(minutes: minutes) }
        settle()
        body(manager)
        manager.deactivate(reason: .manual)
        settle()
        manager.deactivate(reason: .quit)
    }

    static func run(_ suite: TestSuite) {
        let defaults = UserDefaults.standard
        let keys = [DefaultsKey.keepAwakeConnectedToPower, DefaultsKey.keepAwakePowerDisconnectDelay,
                    DefaultsKey.keepAwakeRunningApps, DefaultsKey.keepAwakeExternalDisplay,
                    DefaultsKey.keepAwakeAutomationRequireAll, DefaultsKey.keepAwakePauseWhenLocked,
                    DefaultsKey.clamshellPreferred, DefaultsKey.sleepDisabledFlag, DefaultsKey.batteryLimit,
                    DefaultsKey.keepAwakeSessionEnd, DefaultsKey.defaultDuration,
                    DefaultsKey.keepAwakeSwitchUsesUntil, DefaultsKey.dimScreenOnLidClose,
                    AppFeature.keepAwake.availabilityKey]
        let before = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, before) { defaults.set(value, forKey: key) } }
        func prefer(power: Bool = false, delay: Int = 0, lid: Bool = false, all: Bool = false,
                    display: Bool = false, limit: Int = 0) {
            for key in keys { defaults.removeObject(forKey: key) }
            defaults.set(true, forKey: AppFeature.keepAwake.availabilityKey)
            defaults.set(power, forKey: DefaultsKey.keepAwakeConnectedToPower)
            defaults.set(delay, forKey: DefaultsKey.keepAwakePowerDisconnectDelay)
            defaults.set(lid, forKey: DefaultsKey.clamshellPreferred)
            defaults.set(all, forKey: DefaultsKey.keepAwakeAutomationRequireAll)
            defaults.set(display, forKey: DefaultsKey.keepAwakeExternalDisplay)
            defaults.set(limit, forKey: DefaultsKey.batteryLimit)
            settle()
        }
        // A session with no end, started by hand.
        prefer(power: true)
        var laptop = Laptop()
        session(laptop) { manager in
            suite.expect(manager.isActive && manager.sessionTrigger == .manual && !laptop.assertions.isEmpty,
                         "a session started by hand on power runs")
            laptop.battery = Laptop.unclear
            manager.syncWithPreferences()
            suite.expect(manager.isActive, "a reading that does not name the power source is not an unplug")
            laptop.battery = nil
            manager.syncWithPreferences()
            suite.expect(manager.isActive, "neither is one that failed")
            laptop.battery = Laptop.onBattery
            manager.syncWithPreferences()
            suite.expect(!manager.isActive && laptop.assertions.isEmpty,
                         "unplugging ends it when Keep Awake follows the power")
        }

        laptop = Laptop()
        laptop.battery = Laptop.onBattery
        session(laptop) { manager in
            manager.syncWithPreferences()
            suite.expect(manager.isActive, "a session started on battery on purpose goes on")
        }

        laptop = Laptop()
        laptop.battery = nil
        session(laptop) { manager in
            manager.syncWithPreferences()
            suite.expect(manager.isActive, "a desktop has no battery, and nothing changes there")
        }

        laptop = Laptop()
        session(laptop, minutes: 60) { manager in
            laptop.battery = Laptop.onBattery
            manager.syncWithPreferences()
            suite.expect(manager.isActive && manager.endDate != nil, "a session with an end keeps it")
        }

        prefer(power: true, all: true, display: true)
        laptop = Laptop()
        session(laptop) { manager in
            manager.syncWithPreferences()
            suite.expect(manager.isActive, "another rule that is not met does not end it on power")
        }

        prefer()
        laptop = Laptop()
        session(laptop) { manager in
            laptop.battery = Laptop.onBattery
            manager.syncWithPreferences()
            suite.expect(manager.isActive, "without the rule, unplugging does nothing")
        }

        // The delay the person chose counts from the first unplug.
        prefer(power: true, delay: 60)
        laptop = Laptop()
        session(laptop) { manager in
            laptop.battery = Laptop.onBattery
            manager.syncWithPreferences()
            suite.expect(manager.isActive && manager.waitingForPower, "unplugging waits for the chosen delay first")
            laptop.battery = Laptop.onPower
            manager.syncWithPreferences()
            suite.expect(manager.isActive && !manager.waitingForPower, "and plugging in again calls it off")
        }
        prefer(power: true, delay: 60)
        laptop = Laptop()
        session(laptop, minutes: nil) { manager in
            suite.expect(manager.isActive && manager.sessionTrigger == .automation, "power alone starts a session")
            laptop.battery = Laptop.onBattery
            manager.syncWithPreferences()
            suite.expect(manager.isActive && manager.waitingForPower, "which waits for the delay too")
        }
        prefer(power: true, delay: 60, limit: 20)
        laptop = Laptop()
        session(laptop) { manager in
            laptop.battery = BatteryInfo(percent: 15, isCharging: false, isOnBattery: true, isOnExternalPower: false)
            manager.syncWithPreferences()
            suite.expect(!manager.isActive, "a battery under the limit does not wait")
        }

        // The lid: what the page says is what the Mac does.
        prefer(lid: true)
        laptop = Laptop()
        session(laptop) { manager in
            wait { manager.clamshellActive }
            suite.expect(manager.clamshellActive && laptop.sleepDisabled, "the session covers the lid")
            laptop.sleepWrites = []
            laptop.sleepDisabled = false
            manager.refreshPasswordlessStatus()
            wait { laptop.sleepDisabled && manager.clamshellActive }
            settle()
            suite.expect(laptop.sleepWrites == [true] && manager.clamshellActive,
                         "a lid that macOS stopped covering is covered again, once")
            laptop.sleepWrites = []
            laptop.pmsetAnswers = false
            manager.refreshPasswordlessStatus()
            settle(0.15)
            suite.expect(laptop.sleepWrites.isEmpty && manager.clamshellActive, "no answer changes nothing")
        }

        prefer(lid: true)
        laptop = Laptop()
        session(laptop) { manager in
            wait { manager.clamshellActive }
            laptop.sleepWrites = []
            laptop.sleepDisabled = false
            laptop.configured = false
            manager.refreshPasswordlessStatus()
            wait { !manager.clamshellActive }
            settle(0.1)
            suite.expect(laptop.sleepWrites.isEmpty && !manager.clamshellActive && manager.isActive,
                         "a lid that would need a password is reported as not covered, without asking")
        }

        prefer(lid: true)
        laptop = Laptop()
        session(laptop) { manager in
            wait { manager.clamshellActive }
            manager.deactivate(reason: .quit)
            suite.expect(laptop.restoresOnQuit == 1 && !laptop.sleepDisabled
                            && !defaults.bool(forKey: DefaultsKey.sleepDisabledFlag),
                         "quitting gives the Mac its sleep back before it returns")
        }

        // Every settings write reads the rules again; the panel redraws only when something changed.
        func announcements(_ manager: KeepAwakeManager) -> Int {
            var count = 0
            let watch = manager.objectWillChange.sink { _ in count += 1 }
            defer { watch.cancel() }
            for _ in 0..<3 { manager.syncWithPreferences() }
            return count
        }
        prefer()
        laptop = Laptop()
        session(laptop, minutes: nil) { manager in
            suite.expect(!manager.isActive && announcements(manager) == 0, "at rest nothing is announced")
        }
        prefer(power: true, delay: 60)
        laptop = Laptop()
        session(laptop) { manager in
            manager.syncWithPreferences()
            suite.expect(manager.isActive && announcements(manager) == 0, "a session that goes on announces nothing")
            laptop.battery = Laptop.onBattery
            manager.syncWithPreferences()
            suite.expect(manager.waitingForPower && announcements(manager) == 0, "nor does one that waits for power")
        }

        // A lid that was closed when the session ended.
        func closedLid(stale: Int, answers: [IOReturn] = [], expected: Int, _ message: String) {
            prefer(power: true, lid: true)
            let laptop = Laptop()
            session(laptop) { manager in
                wait { manager.clamshellActive }
                laptop.lidClosed = true
                laptop.staleLidChecks = stale
                laptop.sleepAnswers = answers
                laptop.battery = Laptop.onBattery
                manager.syncWithPreferences()
                wait(stale > 0 || !answers.isEmpty ? 2.5 : 0.5) { laptop.sleepRequests >= expected }
                settle()
                suite.expect(laptop.sleepRequests == expected && !laptop.sleepDisabled,
                             "\(message): asked \(laptop.sleepRequests) times")
            }
        }
        closedLid(stale: 0, expected: 1, "unplugging with the lid closed puts the Mac to sleep")
        closedLid(stale: 2, expected: 1, "also when the power source still looks connected for a second")
        closedLid(stale: 0, answers: [kIOReturnNotPermitted], expected: 2, "a refused sleep is asked for again")

        prefer(lid: true)
        laptop = Laptop()
        session(laptop) { manager in
            wait { manager.clamshellActive }
            laptop.lidClosed = true
            laptop.staleLidChecks = 1
            manager.deactivate(reason: .manual)
            settle()
            laptop.lidClosed = false
            settle(0.7)
            suite.expect(laptop.sleepRequests == 0, "a lid that was opened meanwhile is left alone")
        }

        // Sleep switched back on behind the mode is noticed without opening a page.
        prefer(lid: true)
        laptop = Laptop()
        session(laptop) { manager in
            wait { manager.clamshellActive }
            settle()
            suite.expect(manager.watchesLid, "closed-lid mode listens to the lid, with the screen left alone too")
            for (event, name) in [({ manager.powerManagementSent(KeepAwakeManager.clamshellStateChange) }, "the lid moves"),
                                  ({ NSWorkspace.shared.notificationCenter.post(
                                        name: NSWorkspace.didWakeNotification, object: nil) }, "the Mac wakes")] {
                laptop.sleepDisabled = false
                laptop.sleepWrites = []
                event()
                wait { laptop.sleepWrites == [true] }
                wait { manager.clamshellActive }
                suite.expect(laptop.sleepWrites == [true] && manager.clamshellActive,
                             "sleep that came back is switched off again when \(name)")
            }
            settle()
            var checks = laptop.statusChecks
            manager.powerManagementSent(0xe003_4110)
            settle(0.15)
            suite.expect(laptop.statusChecks == checks, "the kernel's other messages ask nothing")

            laptop.configured = false
            laptop.sleepDisabled = false
            manager.powerManagementSent(KeepAwakeManager.clamshellStateChange)
            wait { !manager.clamshellActive }
            settle()
            suite.expect(!manager.clamshellActive && laptop.sleepWrites == [true] && !manager.clamshellSetupInProgress,
                         "with its permission gone the mode says it is off, and asks for no password")
            suite.expect(!manager.watchesLid, "a mode that is off listens to nothing")
            checks = laptop.statusChecks
            manager.powerManagementSent(KeepAwakeManager.clamshellStateChange)
            NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
            settle(0.15)
            suite.expect(laptop.statusChecks == checks, "nor does an event that was already on its way")
        }

        prefer()
        laptop = Laptop()
        session(laptop) { manager in
            manager.dimScreenOnLidClose = true
            settle()
            suite.expect(!manager.watchesLid, "dimming the screen alone listens to nothing")
            manager.dimScreenOnLidClose = false
        }
    }
}
