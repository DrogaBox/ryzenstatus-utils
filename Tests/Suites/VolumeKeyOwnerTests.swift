// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// Who a volume key belongs to while the output changes.
enum VolumeKeyOwnerTests {
    static func run(_ suite: TestSuite) {
        let speakers = UUID(), headphones = UUID()
        let up = PreciseVolumeMediaKey.volumeUp.rawValue, mute = PreciseVolumeMediaKey.mute.rawValue
        let down = 0x0a, released = 0x0b

        var gate = NotchVolumeKeyGate()
        func key(_ code: Int32, _ state: Int, repeats: Bool = false, on output: UUID,
                 volume: Bool = true) -> NotchVolumeKeyGate.Action {
            gate.handle(keyCode: code, state: state, isRepeat: repeats, outputLifetime: output, enabled: true,
                        acceptsNewPress: true, hasVolume: volume, hasMute: true, option: false, shift: false,
                        commandOrControl: false)
        }

        suite.expect(key(up, down, on: speakers) == .step(1) && key(up, down, repeats: true, on: speakers) == .step(1),
                     "a held key goes on changing the output it was pressed on")
        suite.expect(key(up, down, repeats: true, on: headphones) == .cancelFeedback,
                     "but not the output that takes over while it is held")
        suite.expect(key(up, down, repeats: true, on: headphones) == .cancelFeedback,
                     "however long it is held")
        suite.expect(key(up, released, on: headphones) == .cancelFeedback,
                     "its release makes no click for an output it did not move, and macOS never gets half a press")
        suite.expect(key(up, released, on: headphones) == .passThrough, "a release without a press is not the app's")
        suite.expect(key(up, down, on: headphones) == .step(1) && key(up, released, on: headphones) == .consume,
                     "the next press changes the new output")

        suite.expect(key(up, down, on: speakers) == .step(1) && key(mute, down, on: headphones) == .toggleMute
                        && key(up, released, on: headphones) == .cancelFeedback && key(mute, released, on: headphones) == .consume,
                     "each key remembers its own output")
        suite.expect(key(up, down, on: speakers, volume: false) == .passThrough
                        && key(up, down, repeats: true, on: speakers) == .passThrough,
                     "a press that began with macOS stays there")
    }
}
