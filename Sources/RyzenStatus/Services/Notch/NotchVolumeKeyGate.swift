// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

struct NotchVolumeKeyGate {
    enum Action: Equatable {
        case passThrough, consume, cancelFeedback, toggleMute
        case step(Int)
    }

    private var held: [Int32: UUID] = [:]

    mutating func handle(keyCode: Int32, state: Int, isRepeat: Bool, outputLifetime: UUID,
                         enabled: Bool, acceptsNewPress: Bool, hasVolume: Bool, hasMute: Bool,
                         option: Bool, shift: Bool, commandOrControl: Bool) -> Action {
        guard let key = PreciseVolumeMediaKey(rawValue: keyCode), key != .play else { return .passThrough }
        let released = state == 0x0b
        guard state == 0x0a || released else { return .passThrough }
        // A press keeps its owner through visibility changes, but its steps
        // and release click must never follow a switch to another output.
        if released || isRepeat {
            guard let original = held[keyCode] else { return .passThrough }
            if released { held[keyCode] = nil }
            guard original == outputLifetime else { return .cancelFeedback }
            if released { return .consume }
        } else {
            // The release of an earlier press can be lost, and a new press must
            // not be swallowed on its account.
            held[keyCode] = nil
        }
        guard enabled, (isRepeat || acceptsNewPress), !commandOrControl, !option || shift,
              key == .mute ? hasMute : hasVolume else { return held[keyCode] == nil ? .passThrough : .consume }
        if !isRepeat { held[keyCode] = outputLifetime }
        if key == .mute { return isRepeat ? .consume : .toggleMute }
        return .step(key == .volumeUp ? 1 : -1)
    }

    /// Matches macOS: Shift inverts "Play feedback when volume is changed",
    /// except with Option, where Option-Shift only selects fine steps.
    static func playsFeedback(setting: Bool, option: Bool, shift: Bool) -> Bool {
        shift && !option ? !setting : setting
    }
}

/// A volume key that went to macOS, which shows its own indicator for it.
struct NotchNativeVolumeKey {
    let lifetime: UUID
    let generation: Int
    let pressedAt: TimeInterval

    /// Whether a reading that arrives now is this press's work. Outputs report
    /// a held key, or one step in parts, in several readings, so all of them
    /// count for a second. A slider moved meanwhile, or a reconnected output,
    /// ends that at once.
    func moved(lifetime: UUID, generation: Int, at time: TimeInterval) -> Bool {
        self.lifetime == lifetime && self.generation == generation && time < pressedAt + 1
    }
}
