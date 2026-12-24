// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// An app's lane in the AirPlay mix is empty after its engine rested. Its
/// sound has to come back in one piece, however the two clocks fall.
enum AirPlayLaneTests {
    private static let chunk = 2_048

    /// Feeds a lane the way a renderer does, a chunk whenever one is due on a
    /// 25 ms timer, while an engine writes `sound` from `start` on.
    private static func play(rate: Double, start: Double, seconds: Double,
                             sound: (Int) -> Float) -> [Float] {
        let ring = AudioRingBuffer(sampleRate: rate)
        let lane = LinearResampler(buffer: ring)
        var played: [Float] = []
        var out = [Float](repeating: 0, count: chunk * 2)
        var written = 0
        var due = 0.0
        for step in 0..<Int(seconds / 0.025) {
            let now = Double(step) * 0.025
            while start + Double(written + 512) / rate <= now {
                let block = (0..<512).flatMap { frame in [Float](repeating: sound(written + frame), count: 2) }
                ring.write(frames: block, frameCount: 512, gain: 1)
                written += 512
            }
            while due <= now {
                lane.read(into: &out, frameCount: chunk)
                played += (0..<chunk).map { out[$0 * 2] }
                due += Double(chunk) / 44_100
            }
        }
        return played
    }

    static func run(_ suite: TestSuite) {
        for rate in [44_100.0, 48_000, 96_000] {
            var holes = 0
            var latest = 0.0
            for phase in stride(from: 0, to: 25, by: 4) {
                let start = 1 + Double(phase) / 1_000
                let played = play(rate: rate, start: start, seconds: 2) { _ in 0.5 }
                guard let first = played.firstIndex(where: { $0 != 0 }),
                      let last = played.lastIndex(where: { $0 != 0 }) else { holes += 1; continue }
                holes += played[first...last].filter { $0 == 0 }.count
                latest = max(latest, Double(first) / 44_100 - start)
            }
            suite.expect(holes == 0, "\(Int(rate)) Hz: no hole in a sound that comes back to an empty lane (\(holes) frames)")
            suite.expect(latest < 0.2, "\(Int(rate)) Hz: and it is held back only a moment (\(latest) s)")
        }

        // At the mix's own rate nothing is resampled: the first sample played
        // is the first one written, and none is missing after it.
        let counted = play(rate: 44_100, start: 1.007, seconds: 3) { Float($0 + 1) }
        let heard = Array(counted.drop { $0 == 0 })
        suite.expect(heard.count > 44_100 && heard == (1...heard.count).map { Float($0) },
                     "the first frames are held back, never dropped")

        // A chunk longer than a lane may hold still plays.
        let ring = AudioRingBuffer(sampleRate: 44_100)
        let lane = LinearResampler(buffer: ring)
        var long = [Float](repeating: 0, count: 20_000 * 2)
        lane.read(into: &long, frameCount: 20_000)
        ring.write(frames: [Float](repeating: 0.5, count: 9_000 * 2), frameCount: 9_000, gain: 1)
        lane.read(into: &long, frameCount: 20_000)
        suite.expect(long[0] == 0.5, "a lane never waits for more than it is allowed to hold")
    }
}
