// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AVFoundation

/// How far apart the key frames of a video may be, asked in the way the
/// encoder of this Mac understands.
///
/// The limit is a number of seconds. Some encoders have no such setting: the
/// HEVC one of Radeon cards takes only a number of frames, and the writer
/// refuses everything else in the same settings along with it. Handing an
/// input settings that the writer refused raises an exception, so whoever
/// builds an input asks here first.
enum VideoKeyFrameLimit {
    /// `settings` as the writer takes them: as they are, or with the limit in
    /// frames. Nil when the writer refuses both.
    static func accepted(_ settings: [String: Any],
                         canApply: ([String: Any]) -> Bool) -> [String: Any]? {
        if canApply(settings) { return settings }
        guard let inFrames = inFrames(settings), canApply(inFrames) else { return nil }
        return inFrames
    }

    /// The same settings with the limit counted in frames of the rate they
    /// name, or nil when they name no limit or no rate.
    static func inFrames(_ settings: [String: Any]) -> [String: Any]? {
        guard var compression = settings[AVVideoCompressionPropertiesKey] as? [String: Any],
              let seconds = compression.removeValue(forKey: AVVideoMaxKeyFrameIntervalDurationKey) as? NSNumber,
              let rate = compression[AVVideoExpectedSourceFrameRateKey] as? NSNumber
        else { return nil }
        compression[AVVideoMaxKeyFrameIntervalKey] = max(1, Int((seconds.doubleValue * rate.doubleValue).rounded()))
        var result = settings
        result[AVVideoCompressionPropertiesKey] = compression
        return result
    }
}
