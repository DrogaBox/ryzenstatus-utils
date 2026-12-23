// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import CoreAudio
import Foundation

/// A device that comes and goes does not touch the engine of an app that
/// never left its own output.
enum MixerTapWhereaboutsTests {
    static func run(_ suite: TestSuite) {
        var tap = MixerTapWhereabouts()
        suite.expect(tap.verdict(for: .unchanged, now: 10) == .keep(recheckAfter: nil),
                     "a tap that is where it was asks for nothing")
        suite.expect(tap.verdict(for: .changed, now: 10) == .rebuild, "a changed format cannot wait")

        // A monitor drops its audio for a second every ten: the app reports
        // another device for a moment, and its engine must not be rebuilt.
        var rebuilds = 0
        for flap in 0..<126 {
            let start = Double(flap) * 10.5
            for reading in [(MixerTapWhereabouts.Reading.elsewhere, 0.0), (.unchanged, 0.4), (.elsewhere, 0.9), (.unchanged, 1.3)]
            where tap.verdict(for: reading.0, now: start + reading.1) == .rebuild { rebuilds += 1 }
        }
        suite.expect(rebuilds == 0, "a monitor that comes and goes 126 times rebuilds nothing (rebuilt \(rebuilds) times)")

        tap = MixerTapWhereabouts()
        suite.expect(tap.verdict(for: .elsewhere, now: 20) == .keep(recheckAfter: 1), "a move is read again after a second")
        suite.expect(tap.verdict(for: .elsewhere, now: 20.4) == .keep(recheckAfter: 1 - (20.4 - 20)),
                     "a second notice does not start the second over")
        suite.expect(tap.verdict(for: .elsewhere, now: 20.995) == .rebuild,
                     "an app that did move gets a new tap, a hair early or not")

        suite.expect(!MixerTapWhereabouts.suspendsRendering([kAudioProcessPropertyDevices]),
                     "a notice about the app's devices never silences it")
        suite.expect(MixerTapWhereabouts.suspendsRendering([kAudioTapPropertyFormat])
                        && MixerTapWhereabouts.suspendsRendering([kAudioProcessPropertyDevices, kAudioTapPropertyFormat])
                        && MixerTapWhereabouts.suspendsRendering([kAudioDevicePropertyNominalSampleRate]),
                     "one about a format or a rate still does")
    }
}
