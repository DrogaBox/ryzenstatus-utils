// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// The decisions behind Bluetooth on sleep, kept free of AppKit and IOKit so
/// they can be tested directly.
///
/// The rule the whole feature turns on: RyzenStatus only ever puts back what it
/// took away. Bluetooth already off when the Mac went to sleep is never
/// switched on for the user, which is the part a plain sleep-and-wake toggle
/// gets wrong.
enum BluetoothSleepSupport {
    /// What to do as the Mac goes to sleep.
    struct SleepPlan: Equatable {
        /// Whether Bluetooth should be switched off now.
        let powersOff: Bool
        /// Whether a later wake owes the user a restore.
        let owesRestore: Bool
    }

    static func sleepPlan(isPoweredOn: Bool, restoresOnWake: Bool) -> SleepPlan {
        guard isPoweredOn else { return SleepPlan(powersOff: false, owesRestore: false) }
        return SleepPlan(powersOff: true, owesRestore: restoresOnWake)
    }

    /// Whether the way back stays owed through this sleep. A Mac that goes back
    /// to sleep before Bluetooth returned finds it off because of the app, not
    /// because of the person.
    static func owesRestoreAfterSleep(plan: SleepPlan, owedBefore: Bool, restoresOnWake: Bool) -> Bool {
        plan.owesRestore || (owedBefore && restoresOnWake)
    }
}

/// Bluetooth back on after a wake (or a launch that finds it still owed,
/// because the Mac was shut down while asleep). The switch says nothing about
/// whether it worked, and right after a wake the controller may not be there to
/// hear it, so the app only looks once a second, and asks one single time: when
/// a controller answers that it is off. It never switches anything off. A USB
/// controller can be gone for some 15 seconds after a wake, so while nothing
/// answers the looks go on for longer, and then they end all the same.
/// Bluetooth that comes back by itself, or that the person turned on, settles it.
final class BluetoothWakeRestore {
    /// What the controller says: on, off, or nil while there is none to ask.
    private let isOn: () -> Bool?
    private let turnOn: () -> Void
    private let settled: () -> Void
    private let schedule: (@escaping () -> Void) -> Void
    private var generation = 0
    private(set) var isRunning = false

    /// Looks in all, a second apart, when no controller ever answers.
    static let patience = 30
    /// Looks after asking, to see whether it came back.
    static let looksAfterAsking = 6

    init(isOn: @escaping () -> Bool?, turnOn: @escaping () -> Void,
         settled: @escaping () -> Void, schedule: @escaping (@escaping () -> Void) -> Void) {
        self.isOn = isOn
        self.turnOn = turnOn
        self.settled = settled
        self.schedule = schedule
    }

    func start(ifOwed owed: Bool) {
        guard owed, !isRunning else { return }
        isRunning = true
        look(left: Self.patience - 1, isFirst: true, asked: false)
    }

    /// The Mac sleeps again: what is owed stays owed for the next wake.
    func cancel() {
        generation += 1
        isRunning = false
    }

    /// `left` is how many more looks may follow this one.
    private func look(left: Int, isFirst: Bool, asked: Bool) {
        let state = isOn()
        // Never at the first look: the controller is still waking up.
        let asks = !asked && !isFirst && state == false
        guard state != true, asks || left > 0 else {
            // Settled also when it did not work, so that Bluetooth the person
            // turns off later stays off.
            cancel()
            settled()
            return
        }
        if asks { turnOn() }
        let next = asks ? Self.looksAfterAsking - 1 : left - 1
        schedule { [weak self, generation] in
            guard let self, self.generation == generation else { return }
            self.look(left: next, isFirst: false, asked: asked || asks)
        }
    }
}
