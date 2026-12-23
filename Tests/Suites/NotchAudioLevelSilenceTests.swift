// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import CoreAudio
import Foundation

/// The island's live bars stop listening to a player that went silent without
/// saying so, and hear it again when its sound comes back.
enum NotchAudioLevelSilenceTests {
    /// A player seen by the analysis: thirty times a second, or as seldom as
    /// a player that streams silence is looked at.
    private struct Player {
        var watch = NotchAudioLevelSupport.SilenceWatch()
        var now = 0.0
        var isRunning = false
        var resting = false
        var rests = 0
        var dozing = false
        var looks = 0
        var asked = 0

        mutating func play(_ seconds: Double, sound: Bool) {
            // The player's output starting is what ends a rest.
            if sound, resting {
                resting = false
                watch = NotchAudioLevelSupport.SilenceWatch()
            }
            let end = now + seconds
            while now < end, !resting {
                now += dozing ? NotchAudioLevelSupport.dozeInterval : 1 / NotchAudioLevelSupport.updatesPerSecond
                looks += 1
                var questions = 0
                let running = isRunning
                switch watch.step(hasSound: sound, isRunning: { questions += 1; return running }, now: now) {
                case .rest: rests += 1; resting = true; dozing = false
                case .doze: dozing = true
                case .listen: dozing = false
                }
                asked += questions
            }
            now = max(now, end)
        }
    }

    static func run(_ suite: TestSuite) {
        var moved = Player()
        moved.play(60, sound: true)
        moved.play(20, sound: false)
        moved.play(1, sound: true)
        moved.play(20, sound: false)
        moved.play(10, sound: true)
        suite.expect(moved.rests == 0 && !moved.dozing && moved.asked == 0,
                     "a quiet passage or a gap between tracks keeps the bars listening")
        moved.play(600, sound: false)
        suite.expect(moved.rests == 1 && moved.resting && !moved.dozing && moved.asked == 1,
                     "a player whose music moved elsewhere stops being captured, after one look at its output")
        moved.play(5, sound: true)
        suite.expect(!moved.resting, "its sound coming back is read again without a new play")
        moved.play(600, sound: false)
        suite.expect(moved.rests == 2 && !moved.dozing, "and a later silence is let go the same way")

        var streaming = Player()
        streaming.isRunning = true
        streaming.play(5, sound: true)
        streaming.play(31, sound: false)
        suite.expect(streaming.dozing && streaming.rests == 0,
                     "a player that streams silence is not put to rest, or it would be woken over and over")
        streaming.looks = 0
        streaming.asked = 0
        streaming.play(600, sound: false)
        suite.expect(streaming.dozing && streaming.looks <= 601 && streaming.asked <= 20,
                     "it is only looked at once a second (\(streaming.looks) looks in ten minutes)")
        streaming.play(1, sound: true)
        suite.expect(!streaming.dozing, "turning its own volume up again brings the bars back in the same play")
        streaming.play(31, sound: false)
        streaming.isRunning = false
        streaming.play(31, sound: false)
        suite.expect(streaming.resting, "and once its output stops, its tap rests like any other")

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
