// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import CoreAudio
import Foundation

/// A playing app keeps its tap when the slider passes through 100 %, where
/// letting go would be heard, and gets its own sound back when the tap has
/// nothing to give.
enum MixerUnityTapTests {
    private static func keeps(volume: Double = 1, isPlaying: Bool = true, hasHeardSound: Bool = true,
                              engineMatchesRoute: Bool = true) -> Bool {
        MixerRoutingSupport.keepsTapAtUnity(volume: volume, isPlaying: isPlaying, hasHeardSound: hasHeardSound,
                                            engineMatchesRoute: engineMatchesRoute)
    }

    static func run(_ suite: TestSuite) {
        suite.expect(keeps(), "a playing app keeps its tap at 100%, so the sound does not drop")
        suite.expect(!keeps(hasHeardSound: false), "a tap that only gave silence hands the app back at 100%")
        suite.expect(!keeps(isPlaying: false), "a quiet app gets its own output back, where nobody hears the switch")
        suite.expect(!keeps(engineMatchesRoute: false), "a tap on another output is not kept")
        suite.expect(!keeps(volume: 0.99), "under 100% the tap is needed, not merely kept")

        let speakers: AudioObjectID = 71, headphones: AudioObjectID = 72
        func sole(_ outputs: [[AudioObjectID]], idle: Set<Int> = []) -> AudioObjectID? {
            MixerRoutingSupport.soleOutput(processOutputs: outputs) { idle.contains($0) }
        }
        suite.expect(sole([[speakers]]) == speakers, "one process, one output")
        suite.expect(sole([[speakers], [speakers]]) == speakers, "two processes on the same output")
        suite.expect(sole([[speakers], []], idle: [1]) == speakers,
                     "a browser's idle helper does not hide where the browser plays")
        suite.expect(sole([[], [speakers], []], idle: [0, 2]) == speakers, "wherever the helpers stand in the list")
        suite.expect(sole([[speakers], []]) == nil, "a helper that plays, or cannot be read, may be anywhere")
        suite.expect(sole([[speakers], [headphones]], idle: [1]) == nil,
                     "an output still listed counts, even by a process that has just stopped")
        suite.expect(sole([[speakers, headphones]]) == nil, "one process on two outputs has no single one")
        suite.expect(sole([[], []], idle: [0, 1]) == nil && sole([]) == nil, "nobody playing is no output at all")

        // The tap's own samples decide, and only the frames it delivered.
        var samples = [Float](repeating: 0, count: 16)
        samples.withUnsafeMutableBufferPointer { data in
            var buffer = AudioBuffer(mNumberChannels: 2, mDataByteSize: 64, mData: data.baseAddress)
            suite.expect(!MixerRender.containsSignal(buffer, frames: 8), "digital silence is not sound")
            data[15] = -0.00001
            suite.expect(MixerRender.containsSignal(buffer, frames: 8), "the faintest sample of one channel is")
            suite.expect(!MixerRender.containsSignal(buffer, frames: 7), "what lies past the frames played does not count")
            buffer.mDataByteSize = 60
            suite.expect(!MixerRender.containsSignal(buffer, frames: 8), "nor does half a frame")
            buffer.mData = nil
            suite.expect(!MixerRender.containsSignal(buffer, frames: 8), "an empty buffer holds no sound")
        }
    }
}
