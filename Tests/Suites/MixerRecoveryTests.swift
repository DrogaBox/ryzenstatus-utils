// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// An engine that could not be built while its output was away gets a fresh
/// chance when the output is back.
enum MixerRecoveryTests {
    static func run(_ suite: TestSuite) {
        let monitor = MixerEngineRecovery.Configuration(objects: [7], outputDeviceUID: "monitor")
        let headphones = MixerEngineRecovery.Configuration(objects: [8], outputDeviceUID: "headphones")
        var recovery = MixerEngineRecovery()
        // A wake: the monitor's audio is not there yet, and neither the
        // restart nor the one build after it finds it.
        suite.expect(recovery.recordFailure("player", configuration: monitor), "a first failure is tried again")
        suite.expect(!recovery.recordFailure("player", configuration: monitor), "a second one is not")
        _ = recovery.recordFailure("game", configuration: headphones)
        _ = recovery.recordFailure("game", configuration: headphones)
        recovery.outputsReturned([])
        recovery.outputsReturned(["speakers"])
        suite.expect(!recovery.allowsBuild("player", configuration: monitor), "another output coming back changes nothing")
        recovery.outputsReturned(["monitor"])
        suite.expect(recovery.allowsBuild("player", configuration: monitor),
                     "the monitor coming back lets its apps be adjusted again")
        suite.expect(!recovery.allowsBuild("game", configuration: headphones),
                     "and an output that never left is not tried over and over")
        suite.expect(recovery.recordFailure("player", configuration: monitor), "with its one retry whole")
    }
}
