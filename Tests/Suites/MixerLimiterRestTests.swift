// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import CoreAudio
import Foundation

/// The mixer's limiter works sample by sample only while it has something to
/// limit. What it plays is held here, bit for bit, to the plain algorithm.
enum MixerLimiterRestTests {
    private static let look = BoostLookaheadLimiter.lookaheadFrames

    /// The limiter written out one frame at a time, over interleaved samples.
    private struct Plain {
        let channels: Int
        var delay: [Float]
        var position = 0, filled = 0, attackFrames = 0, hold = 0
        var gain: Float = 1, target: Float = 1, attackStep: Float = 0

        init(channels: Int) {
            self.channels = channels
            delay = [Float](repeating: 0, count: look * channels)
        }

        mutating func process(_ signal: [Float], release: Float) -> [Float] {
            let input = signal.map { $0.isFinite ? $0 : 0 }
            var output = input
            for frame in 0..<(input.count / channels) {
                var peak: Float = 0
                for channel in 0..<channels { peak = max(peak, abs(input[frame * channels + channel])) }
                let required = peak > BoostLimiter.ceiling ? BoostLimiter.ceiling / peak : 1
                if required < target {
                    target = required
                    let step = (target - gain) / Float(look)
                    attackStep = attackFrames > 0 ? min(attackStep, step) : step
                    attackFrames = look
                }
                if required < 1 { hold = look }
                if attackFrames > 0 {
                    gain += attackStep
                    attackFrames -= 1
                    if gain <= target { gain = target; attackFrames = 0 }
                } else if required == 1 {
                    if hold > 0 { hold -= 1 } else { gain = 1 + (gain - 1) * release; target = gain }
                }
                for channel in 0..<channels {
                    let slot = position * channels + channel
                    output[frame * channels + channel] = (filled < look ? 0 : delay[slot]) * gain
                    delay[slot] = input[frame * channels + channel]
                }
                position = (position + 1) % look
                filled = min(look, filled + 1)
            }
            return output
        }
    }

    /// Runs `signal` through the limiter in blocks, laid out over buffers of
    /// the given widths, and counts the blocks after which it was at rest.
    private static func play(_ signal: [Float], widths: [Int], block: Int, release: Float,
                             on limiter: BoostLookaheadBufferListLimiter) -> (samples: [Float], atRest: Int) {
        let channels = widths.reduce(0, +)
        var output = signal
        var atRest = 0
        for start in stride(from: 0, to: signal.count / channels, by: block) {
            let frames = min(block, signal.count / channels - start)
            let list = AudioBufferList.allocate(maximumBuffers: widths.count)
            defer { free(list.unsafeMutablePointer) }
            var offsets: [Int] = []
            for (index, width) in widths.enumerated() {
                offsets.append(widths[..<index].reduce(0, +))
                let data = UnsafeMutablePointer<Float>.allocate(capacity: frames * width)
                for sample in 0..<(frames * width) {
                    data[sample] = signal[(start + sample / width) * channels + offsets[index] + sample % width]
                }
                list[index] = AudioBuffer(mNumberChannels: UInt32(width), mDataByteSize: UInt32(frames * width * 4),
                                          mData: data)
            }
            _ = limiter.process(list, frames: frames, release: release)
            if limiter.isAtRest(release: release) { atRest += 1 }
            for (index, width) in widths.enumerated() {
                guard let data = list[index].mData?.assumingMemoryBound(to: Float.self) else { continue }
                for sample in 0..<(frames * width) {
                    output[(start + sample / width) * channels + offsets[index] + sample % width] = data[sample]
                }
                data.deallocate()
            }
        }
        return (output, atRest)
    }

    private static func tone(_ parts: [(level: Float, frames: Int)], channels: Int) -> [Float] {
        var samples: [Float] = []
        var frame = 0
        for part in parts {
            for _ in 0..<part.frames {
                for channel in 0..<channels {
                    samples.append(part.level * Float(sin(Double(frame) * (0.057 + 0.013 * Double(channel)))))
                }
                frame += 1
            }
        }
        return samples
    }

    private static func same(_ left: [Float], _ right: [Float]) -> Bool {
        left.count == right.count && zip(left, right).allSatisfy { $0.bitPattern == $1.bitPattern || $0.isNaN && $1.isNaN }
    }

    static func run(_ suite: TestSuite) {
        // The lowest rate there is recovers in the fewest frames.
        let release = BoostLimiter.release(sampleRate: 8_000)
        // Quiet, a boost past the ceiling, a recovery long enough to settle,
        // and a second one from there.
        let parts: [(level: Float, frames: Int)] = [(0.4, 1_500), (1.7, 700), (0.5, 14_000), (0.9, 700),
                                                    (1.2, 600), (0.3, 1_500)]
        for (name, widths, capacity) in [("stereo", [2], 2), ("one channel of two", [1], 2), ("two planes", [1, 1], 2),
                                         ("two, two and one", [2, 2, 1], 5)] {
            let signal = tone(parts, channels: widths.reduce(0, +))
            var plain = Plain(channels: widths.reduce(0, +))
            let expected = plain.process(signal, release: release)
            for block in [512, 37] {
                let limiter = BoostLookaheadBufferListLimiter(channelCapacity: capacity)
                let played = play(signal, widths: widths, block: block, release: release, on: limiter)
                suite.expect(same(played.samples, expected), "\(name), blocks of \(block): every sample is what it was")
                suite.expect(played.atRest > 0 && played.atRest < signal.count / widths.reduce(0, +) / block,
                             "\(name), blocks of \(block): and the limiter rested, though not while it limited")
            }
        }

        let quiet = tone([(0.9, 4_000)], channels: 2)
        let limiter = BoostLookaheadBufferListLimiter(channelCapacity: 2)
        let played = play(quiet, widths: [2], block: 480, release: release, on: limiter)
        suite.expect(Array(played.samples.dropFirst(look * 2)) == Array(quiet.dropLast(look * 2)),
                     "audio inside the ceiling comes out untouched, only later")
        _ = play(tone([(1.6, 300)], channels: 2), widths: [2], block: 300, release: release, on: limiter)
        suite.expect(!limiter.isAtRest(release: release), "a peak wakes the limiter")
        _ = play(tone([(0.5, 16_000)], channels: 2), widths: [2], block: 480, release: release, on: limiter)
        suite.expect(limiter.isAtRest(release: release), "and once the gain has recovered it rests again")

        // Beside a sample that is not a number the vector scan loses some
        // peaks: in a block of four stereo frames, 12 of the 56 places the two
        // can take. Such a block always takes the long way.
        var hidden = 0
        var differing = 0
        for bad in 0..<8 {
            for peak in 0..<8 where peak != bad {
                var signal = tone([(0.3, 2 * look + 300)], channels: 2)
                signal[4 * look + bad] = .nan
                signal[4 * look + peak] = 1.6
                var plain = Plain(channels: 2)
                let result = play(signal, widths: [2], block: 4, release: release,
                                  on: BoostLookaheadBufferListLimiter(channelCapacity: 2)).samples
                if !same(result, plain.process(signal, release: release)) { differing += 1 }
                if result.contains(where: { abs($0) > BoostLimiter.ceiling + 0.0001 }) { hidden += 1 }
            }
        }
        suite.expect(hidden == 0 && differing == 0, "a sample that is not a number never lets a peak through")

        // And one that has no end does not silence what comes after it.
        for bad in [Float.infinity, -.infinity, .nan] {
            var signal = tone([(0.3, 2 * look + 300)], channels: 2)
            signal[4 * look] = bad
            let clean = signal.map { $0.isFinite ? $0 : 0 }
            let long = play(signal, widths: [2], block: 100, release: release,
                            on: BoostLookaheadBufferListLimiter(channelCapacity: 2)).samples
            let wanted = play(clean, widths: [2], block: 100, release: release,
                              on: BoostLookaheadBufferListLimiter(channelCapacity: 2)).samples
            suite.expect(same(long, wanted), "the mixer plays \(bad) as silence, and the rest as it was")

            var recorded = signal, streamed = signal, streamedClean = clean, spread = signal
            var recorder = BoostLimiter()
            recorder.process(&recorded, frames: recorded.count / 2, channels: 2, release: release)
            suite.expect(same(recorded, clean), "so does the recorder")
            BoostLookaheadLimiter(channels: 2).process(&streamed, frames: streamed.count / 2, channels: 2, release: release)
            BoostLookaheadLimiter(channels: 2).process(&streamedClean, frames: streamed.count / 2, channels: 2, release: release)
            suite.expect(same(streamed, streamedClean), "and AirPlay")
            let frames = spread.count / 2
            spread.withUnsafeMutableBufferPointer { samples in
                let list = AudioBufferList.allocate(maximumBuffers: 1)
                defer { free(list.unsafeMutablePointer) }
                list[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(samples.count * 4), mData: samples.baseAddress)
                var fallback = BoostBufferListLimiter()
                fallback.process(list, frames: frames, release: release)
            }
            suite.expect(same(spread, clean), "and an output of an unexpected shape")
        }
    }
}
