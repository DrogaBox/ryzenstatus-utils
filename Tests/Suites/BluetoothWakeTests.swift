// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// Bluetooth after a sleep, against a pretend controller: the real one is never read or switched.
enum BluetoothWakeTests {
    private final class Radio {
        /// What each look finds; the last one stays.
        var states: [Bool?]
        /// Whether the controller obeys the switch.
        var obeys = true
        var asked = 0, looks = 0, settled = 0
        private var pending: [() -> Void] = []
        private(set) lazy var restore = BluetoothWakeRestore(
            isOn: {
                self.looks += 1
                return self.states.count > 1 ? self.states.removeFirst() : self.states[0]
            },
            turnOn: {
                self.asked += 1
                if self.obeys { self.states = [true] }
            },
            settled: { self.settled += 1 },
            schedule: { self.pending.append($0) })

        init(_ states: Bool?...) { self.states = states }

        /// One second goes by.
        func second() {
            let due = pending
            pending = []
            due.forEach { $0() }
        }

        func finish() { for _ in 0..<60 { second() } }
        var isQuiet: Bool { pending.isEmpty }
    }

    static func run(_ suite: TestSuite) {
        typealias Support = BluetoothSleepSupport

        let ordinary = Radio(false)
        ordinary.restore.start(ifOwed: true)
        suite.expect(ordinary.asked == 0, "the controller is not asked in the instant of the wake")
        ordinary.finish()
        suite.expect(ordinary.asked == 1 && ordinary.settled == 1 && ordinary.isQuiet,
                     "Bluetooth is asked to come back once, and it did")

        let slow = Radio(nil, nil, nil, false)
        slow.restore.start(ifOwed: true)
        slow.second(); slow.second()
        suite.expect(slow.asked == 0, "nobody is asked while there is no controller")
        slow.finish()
        suite.expect(slow.asked == 1 && slow.settled == 1, "a controller that takes seconds to wake up is still asked")

        let deaf = Radio(false)
        deaf.obeys = false
        deaf.restore.start(ifOwed: true)
        deaf.finish()
        suite.expect(deaf.asked == 1, "a controller that does not obey is asked once, never in a loop")
        suite.expect(deaf.looks == 2 + BluetoothWakeRestore.looksAfterAsking && deaf.settled == 1 && deaf.isQuiet && !deaf.restore.isRunning,
                     "and the looks end too")

        // A USB controller that is away for the first 15 seconds of the wake.
        let usb = Radio(false)
        usb.states = Array(repeating: nil, count: 16) + [false]
        usb.restore.start(ifOwed: true)
        usb.finish()
        suite.expect(usb.asked == 1 && usb.settled == 1 && usb.isQuiet,
                     "a USB controller that comes back 15 seconds after the wake is still asked, once")

        let missing = Radio(nil)
        missing.restore.start(ifOwed: true)
        missing.finish()
        suite.expect(missing.asked == 0 && missing.settled == 1 && missing.isQuiet
                         && missing.looks == BluetoothWakeRestore.patience,
                     "with no controller at all the looks end without asking")

        let alone = Radio(nil, true)
        alone.restore.start(ifOwed: true)
        alone.finish()
        suite.expect(alone.asked == 0 && alone.settled == 1 && alone.looks == 2, "one that came back by itself is left alone")

        let nothingOwed = Radio(false)
        nothingOwed.restore.start(ifOwed: false)
        nothingOwed.finish()
        suite.expect(nothingOwed.looks == 0 && nothingOwed.asked == 0,
                     "Bluetooth that was off before the sleep is not even looked at")

        let twice = Radio(false)
        twice.obeys = false
        twice.restore.start(ifOwed: true)
        twice.second()
        twice.restore.start(ifOwed: true)
        twice.finish()
        suite.expect(twice.asked == 1, "a second notice of the same wake does not ask again")

        // Back to sleep before Bluetooth returned.
        let interrupted = Radio(nil)
        interrupted.restore.start(ifOwed: true)
        interrupted.restore.cancel()
        interrupted.finish()
        suite.expect(interrupted.asked == 0 && interrupted.settled == 0 && interrupted.looks == 1,
                     "a new sleep stops the looks and leaves the way back owed")
        let off = Support.sleepPlan(isPoweredOn: false, restoresOnWake: true)
        suite.expect(Support.owesRestoreAfterSleep(plan: off, owedBefore: true, restoresOnWake: true),
                     "Bluetooth still off because of the app is owed after the second sleep too")
        suite.expect(!Support.owesRestoreAfterSleep(plan: off, owedBefore: false, restoresOnWake: true),
                     "Bluetooth the person turned off is not")
        suite.expect(!Support.owesRestoreAfterSleep(plan: off, owedBefore: true, restoresOnWake: false),
                     "and nothing is owed once the way back is switched off")
        let on = Support.sleepPlan(isPoweredOn: true, restoresOnWake: true)
        suite.expect(on.powersOff && Support.owesRestoreAfterSleep(plan: on, owedBefore: false, restoresOnWake: true),
                     "Bluetooth that was on is owed")
    }
}
