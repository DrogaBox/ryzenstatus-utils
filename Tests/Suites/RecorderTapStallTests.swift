// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import CoreMedia
import Foundation

/// When a recording stops waiting for the audio tap and takes the stream's sound.
enum RecorderTapStallTests {
    static func run(_ suite: TestSuite) {
        let base = mach_absolute_time()
        let zero = CMClockMakeHostTimeFromSystemUnits(base)
        func at(_ seconds: Double) -> CMTime { zero + CMTime(seconds: seconds, preferredTimescale: 1_000_000) }
        func start(_ seconds: Double) -> UInt64 { CMClockConvertHostTimeToSystemUnits(at(seconds)) }
        func stalled(_ time: Double, start pipeline: UInt64, last: Double?) -> Bool {
            RecorderSupport.tapDeliveryStalled(at: at(time), pipelineStart: pipeline, lastSample: last.map(at) ?? .invalid)
        }
        suite.expect(!stalled(3.4, start: base, last: 3), "a short gap between two buffers is ordinary")
        suite.expect(stalled(3.6, start: base, last: 3), "half a second without a buffer hands the sound to the stream")
        suite.expect(!stalled(0.4, start: base, last: nil) && stalled(0.6, start: base, last: nil),
                     "a tap that starts and never delivers is given half a second")
        suite.expect(!stalled(9.3, start: start(9), last: 3) && stalled(9.6, start: start(9), last: 3),
                     "and so is one that was made again")
        suite.expect(!stalled(60, start: 0, last: nil), "a tap that waits for an app to play is not late")
        suite.expect(!RecorderSupport.tapDeliveryStalled(at: .invalid, pipelineStart: base, lastSample: zero),
                     "a buffer without a time decides nothing")
    }
}
