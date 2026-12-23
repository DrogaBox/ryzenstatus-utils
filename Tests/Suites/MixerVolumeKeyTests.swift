// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// A volume key on a muted output goes on from the level the output keeps.
enum MixerVolumeKeyTests {
    static func run(_ suite: TestSuite) {
        /// Where one press leaves the output, and whether it stays muted there.
        func press(_ direction: Int, volume: Double, muted: Bool?, fine: Bool = false) -> (level: Double, mutes: Bool) {
            let start = MixerRoutingSupport.outputKeyStart(volume: volume, muted: muted)
            let level = NotchSupport.volumeLevel(current: start, direction: direction, fine: fine)
            return (level, MixerRoutingSupport.mutesOutput(atVolume: level))
        }

        suite.expect(press(1, volume: 0.5, muted: true) == (0.5625, false),
                     "volume up while muted plays one step over the level mute left, not at the bottom")
        suite.expect(press(-1, volume: 0.5, muted: true) == (0.4375, false),
                     "volume down while muted plays one step under it, instead of doing nothing")
        suite.expect(press(-1, volume: 0.5, muted: true, fine: true) == (0.484375, false), "a fine key takes a quarter step")
        suite.expect(press(1, volume: 1, muted: true) == (1, false), "at the top, volume up only unmutes")
        suite.expect(press(-1, volume: 0.03, muted: true) == (0, true), "a step that reaches zero stays muted")
        suite.expect(press(1, volume: 0, muted: true) == (0.0625, false), "a silent level starts from the bottom")
        suite.expect(press(1, volume: 0.004, muted: true) == (0.0625, false), "and so does one shown as 0%")
        suite.expect(press(-1, volume: 0, muted: true) == (0, true), "where volume down has nothing to do")
        for muted in [false, nil] {
            suite.expect(press(1, volume: 0.004, muted: muted).level == 0.0665 && press(-1, volume: 0.5, muted: muted).level == 0.4375,
                         "an output that is not muted steps from its level as before")
        }
    }
}
