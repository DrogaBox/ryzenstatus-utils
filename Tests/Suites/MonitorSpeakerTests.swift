// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// Monitor speakers that answer the mute control in their own way, on a pretend monitor.
enum MonitorSpeakerTests {
    private final class Monitor {
        var volume: UInt16
        /// What the mute control reads: 1 muted, 2 unmuted, whatever is asked of it when `stuck`.
        var mute: UInt16
        var stuck = false
        /// A level the firmware puts back by itself when it is unmuted.
        var restores: UInt16?
        var writes: [(code: UInt8, value: UInt16)] = []
        var ignored = false

        init(volume: UInt16, mute: UInt16) {
            self.volume = volume
            self.mute = mute
        }

        @discardableResult
        func change(_ change: BrightnessSupport.SpeakerChange, native: Bool = true, provenMute: Bool = false)
            -> (level: UInt16, muted: Bool?)? {
            var needsUnmute = false, confirmedZero = false
            return BrightnessSupport.applySpeakerChange(
                change, hasNativeMute: native, unmutesLeavingZero: false, muteVersion: nil, hasEndpointID: true,
                keySettings: MonitorVolumeKeySettings(), unmuteCeiling: { $0 }, canVerifyUnmute: { true },
                needsUnmute: &needsUnmute, confirmedZeroUnmute: &confirmedZero,
                onIgnoredNativeMute: provenMute ? nil : { self.ignored = true },
                read: { code in
                    code == BrightnessSupport.audioVolumeCode ? (current: self.volume, maximum: 100)
                        : (current: self.mute, maximum: 2)
                },
                write: { code, value in
                    self.writes.append((code: code, value: value))
                    if code == BrightnessSupport.audioVolumeCode { self.volume = value }
                    if code == BrightnessSupport.audioMuteCode {
                        if !self.stuck { self.mute = value }
                        if value == BrightnessSupport.audioUnmutedValue, let level = self.restores { self.volume = level }
                    }
                    return value
                }).map { ($0.level.raw, $0.muted) }
        }
    }

    static func run(_ suite: TestSuite) {
        let up = BrightnessSupport.SpeakerChange.step(levels: [{ $0 + 0.1 }], raises: true)

        // A Dell or LG that says "muted" whatever it is told.
        let stuck = Monitor(volume: 40, mute: BrightnessSupport.audioMutedValue)
        stuck.stuck = true
        let first = stuck.change(up)
        suite.expect(first != nil && first?.muted == nil && stuck.ignored,
                     "a monitor that always reads muted is turned up, and its mute reading is no longer believed")
        suite.expect(stuck.volume == 10, "from the quiet end, never loud")
        stuck.change(up, native: false)
        suite.expect(stuck.volume == 20, "and the next presses go on from there")

        let set = Monitor(volume: 40, mute: BrightnessSupport.audioMutedValue)
        set.stuck = true
        suite.expect(set.change(.set(volume: 0.3, muted: nil))?.level == 30 && set.ignored, "its slider works too")

        // A working mute keeps every protection.
        let proven = Monitor(volume: 40, mute: BrightnessSupport.audioMutedValue)
        proven.stuck = true
        suite.expect(proven.change(up, provenMute: true) == nil && !proven.ignored,
                     "a mute control that worked before and fails now is a failure, not a habit")
        let loud = Monitor(volume: 40, mute: BrightnessSupport.audioMutedValue)
        loud.stuck = true
        loud.restores = 90
        suite.expect(loud.change(up) == nil && !loud.ignored,
                     "a monitor that jumps to its own level on unmute is not taken for one of these")
        let button = Monitor(volume: 40, mute: BrightnessSupport.audioMutedValue)
        button.stuck = true
        suite.expect(button.change(.toggleMute) == nil && !button.ignored,
                     "the mute button alone proves nothing about the volume")
        let normal = Monitor(volume: 40, mute: BrightnessSupport.audioMutedValue)
        suite.expect(normal.change(up)?.muted == false && !normal.ignored, "an ordinary monitor is unmuted as before")

        // A Samsung that stays silent after zero until it is told to unmute.
        suite.expect(BrightnessSupport.unmutesLeavingZero(muteReply: 0, maximum: 255)
                        && BrightnessSupport.unmutesLeavingZero(muteReply: 0, maximum: 2),
                     "both answers of these Samsung monitors get the unmute as they leave zero")
        suite.expect(!BrightnessSupport.unmutesLeavingZero(muteReply: 1, maximum: 255)
                        && !BrightnessSupport.unmutesLeavingZero(muteReply: 0, maximum: 100)
                        && !BrightnessSupport.unmutesLeavingZero(muteReply: 0, maximum: 0),
                     "other answers do not")
    }
}
