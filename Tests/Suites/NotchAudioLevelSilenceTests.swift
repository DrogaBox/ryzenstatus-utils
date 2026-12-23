// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import CoreAudio
import Foundation

/// The island's live bars stop listening to a player that went silent without
/// saying so, and hear it again when its sound comes back.
enum NotchAudioLevelSilenceTests {
    /// A player seen by the analysis, thirty times a second.
    private struct Player {
        var watch = NotchAudioLevelSupport.SilenceWatch()
        var now = 0.0
        var isRunning = false
        var resting = false
        var rests = 0
        var gaveUp = false
        var asked = 0

        mutating func play(_ seconds: Double, sound: Bool) {
            // The player's output starting is what ends a rest.
            if sound, resting {
                resting = false
                watch = NotchAudioLevelSupport.SilenceWatch()
            }
            let end = now + seconds
            while now < end, !resting, !gaveUp {
                now += 1 / NotchAudioLevelSupport.updatesPerSecond
                var questions = 0
                let running = isRunning
                switch watch.step(hasSound: sound, isRunning: { questions += 1; return running }, now: now) {
                case .rest: rests += 1; resting = true
                case .giveUp: gaveUp = true
                case .listen: break
                }
                asked += questions
            }
            now = end
        }
    }

    static func run(_ suite: TestSuite) {
        var moved = Player()
        moved.play(60, sound: true)
        moved.play(20, sound: false)
        moved.play(1, sound: true)
        moved.play(20, sound: false)
        moved.play(10, sound: true)
        suite.expect(moved.rests == 0 && !moved.gaveUp && moved.asked == 0,
                     "a quiet passage or a gap between tracks keeps the bars listening")
        moved.play(600, sound: false)
        suite.expect(moved.rests == 1 && moved.resting && !moved.gaveUp && moved.asked == 1,
                     "a player whose music moved elsewhere stops being captured, after one look at its output")
        moved.play(5, sound: true)
        suite.expect(!moved.resting, "its sound coming back is read again without a new play")
        moved.play(600, sound: false)
        suite.expect(moved.rests == 2 && !moved.gaveUp, "and a later silence is let go the same way")

        var streaming = Player()
        streaming.isRunning = true
        streaming.play(5, sound: true)
        streaming.play(600, sound: false)
        suite.expect(streaming.gaveUp && streaming.rests == 0,
                     "a player that streams silence is given up instead of being woken by it over and over")

        let ring = NotchAudioRing(capacity: 64)
        func write(_ level: Float) {
            var samples = [Float](repeating: level, count: 32)
            samples.withUnsafeMutableBytes {
                ring.write(AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32($0.count), mData: $0.baseAddress))
            }
        }
        suite.expect(!ring.takeSound(gain: 1), "a new ring has heard nothing")
        write(0.0005)
        suite.expect(!ring.takeSound(gain: 1), "a level under the threshold is silence")
        write(0.0005)
        suite.expect(ring.takeSound(gain: 4) && !ring.takeSound(gain: 4),
                     "each sound is reported once, at the level the player gave it")
        write(0)
        suite.expect(!ring.takeSound(gain: 4) && ring.hasHeard(gain: 4), "silence after a sound is told apart from it")
    }
}
