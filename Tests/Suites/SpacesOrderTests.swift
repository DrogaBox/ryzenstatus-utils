// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// The fixed order of Spaces reads and writes the Dock's preferences with the
/// code it shares with the hidden settings. What it does with them is its own.
enum SpacesOrderTests {
    static func run(_ suite: TestSuite) {
        readings(suite)
        holdAndRelease(suite)
    }

    private static func readings(_ suite: TestSuite) {
        let readings: [(SystemPreference.Reading, SpacesRearrangeSetting)] = [
            (.unreadable, .unreadable), (.value(nil), .absent),
            (.value(true), .on), (.value(1), .on), (.value(false), .off), (.value(0), .off),
            // Text is not taken for a Boolean here, so it is never written over.
            (.value("1"), .unsupported), (.value([1]), .unsupported),
            (.managed(nil), .unsupported), (.managed(true), .unsupported), (.managed(false), .unsupported),
        ]
        for (reading, setting) in readings {
            suite.expect(SpacesOrderSupport.setting(reading) == setting, "\(reading) reads as \(setting)")
        }
        suite.expect(SpacesOrderSupport.dockDomain == "com.apple.dock" && SpacesOrderSupport.preferenceKey == "mru-spaces",
                     "it is the Dock's own preference")
    }

    /// The whole way, on a Dock that is a number.
    private static func holdAndRelease(_ suite: TestSuite) {
        for before in [nil, true, false] as [Bool?] {
            let defaults = ScratchDefaults.make("spaces-order")
            var stored: Any? = before
            var writes: [Bool?] = []
            var restarts = 0
            let hold = SpacesOrderHold(defaults: defaults, system: SpacesOrderSystem(
                read: { SpacesOrderSupport.setting(.value(stored)) },
                write: { writes.append($0); stored = $0; return true },
                restartDock: { restarts += 1; return true },
                dockPID: { pid_t(100 + restarts) }))
            let wasOff = before == false
            suite.expect(hold.reconcile(wanted: true) && stored as? Bool == false && restarts == (wasOff ? 0 : 1)
                            && writes == (wasOff ? [] : [false]),
                         "holding from \(String(describing: before)) turns it off once")
            suite.expect(hold.reconcile(wanted: true) && writes.count == (wasOff ? 0 : 1), "and is not repeated")
            suite.expect(hold.restoreForRemoval() && stored as? Bool == before && restarts == (wasOff ? 0 : 2)
                            && writes == (wasOff ? [] : [false, before])
                            && defaults.object(forKey: DefaultsKey.spacesOrderRestore) == nil
                            && defaults.object(forKey: DefaultsKey.spacesOrderRestartPending) == nil,
                         "letting go puts back \(String(describing: before))")
        }
    }
}
