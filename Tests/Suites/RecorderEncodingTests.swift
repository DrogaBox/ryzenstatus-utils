// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AVFoundation
import CoreVideo
import Foundation

/// Which codec a video gets, and how far apart its key frames are when the
/// encoder counts them in frames and not in seconds.
enum RecorderEncodingTests {
    static func run(_ suite: TestSuite) {
        limitInFrames(suite)
        choice(suite)
        for codec in [AVVideoCodecType.hevc, .h264] {
            for rate in [60, 144] {
                RecorderFixtures.wait(suite, "\(codec.rawValue) at \(rate)") {
                    try await files(suite, codec: codec, rate: rate)
                }
            }
        }
    }

    private static let size = CGSize(width: 160, height: 96)

    private static func compression(_ settings: [String: Any]?) -> [String: Any] {
        settings?[AVVideoCompressionPropertiesKey] as? [String: Any] ?? [:]
    }

    private static func seconds(_ settings: [String: Any]?) -> Double? {
        (compression(settings)[AVVideoMaxKeyFrameIntervalDurationKey] as? NSNumber)?.doubleValue
    }

    private static func frames(_ settings: [String: Any]?) -> Int? {
        compression(settings)[AVVideoMaxKeyFrameIntervalKey] as? Int
    }

    private static func recording(_ codec: AVVideoCodecType, rate: Int = 60) -> [String: Any] {
        RecorderWriter.videoSettings(width: Int(size.width), height: Int(size.height), frameRate: rate, codec: codec)
    }

    private static func saved(_ codec: AVVideoCodecType) -> [String: Any] {
        RecorderExporter.videoSettings(size: size, frameRate: 60, quality: .balanced, codec: codec)
    }

    private static func limitInFrames(_ suite: TestSuite) {
        let sharing = RecorderExporter.sharingVideoSettings(size: size, frameRate: 30, bitRate: 500_000)
        let smaller = MediaVideoTargetEncoder.videoSettings(
            plan: MediaVideoSizePlan(size: size, videoBitRate: 500_000, audioBitRate: 64_000), frameRate: 25)
        suite.expect(frames(VideoKeyFrameLimit.inFrames(recording(.hevc))) == 120
                     && frames(VideoKeyFrameLimit.inFrames(recording(.hevc, rate: 144))) == 288
                     && frames(VideoKeyFrameLimit.inFrames(saved(.hevc))) == 600
                     && frames(VideoKeyFrameLimit.inFrames(sharing)) == 120
                     && frames(VideoKeyFrameLimit.inFrames(smaller)) == 100,
                     "the limit covers the same time at the rate of the video")
        let counted = VideoKeyFrameLimit.inFrames(recording(.h264))
        var others = compression(recording(.h264))
        others[AVVideoMaxKeyFrameIntervalDurationKey] = nil
        var kept = compression(counted)
        kept[AVVideoMaxKeyFrameIntervalKey] = nil
        suite.expect(seconds(counted) == nil && !others.isEmpty && (kept as NSDictionary).isEqual(to: others),
                     "and nothing else changes")
        suite.expect(VideoKeyFrameLimit.inFrames([AVVideoCompressionPropertiesKey: [AVVideoExpectedSourceFrameRateKey: 60]]) == nil
                     && VideoKeyFrameLimit.inFrames([AVVideoCompressionPropertiesKey: [AVVideoMaxKeyFrameIntervalDurationKey: 2]]) == nil,
                     "without a limit or a rate there is nothing to count")
        suite.expect(seconds(VideoKeyFrameLimit.accepted(saved(.h264)) { _ in true }) == 10,
                     "an encoder that takes seconds gets seconds")
    }

    private static func choice(_ suite: TestSuite) {
        func codec(_ settings: [String: Any]?) -> AVVideoCodecType? { settings?[AVVideoCodecKey] as? AVVideoCodecType }
        var probes = 0
        func pick(_ encoding: RecorderVideoEncoding = .automatic, encodes: Bool = true,
                  canApply: @escaping ([String: Any]) -> Bool,
                  for make: (AVVideoCodecType) -> [String: Any]) -> [String: Any]? {
            probes = 0
            return encoding.settings(canApply: canApply, hevcEncodes: { probes += 1; return encodes }, for: make)
        }
        // A Radeon: its HEVC encoder refuses the limit in seconds.
        func radeon(_ settings: [String: Any]) -> Bool { codec(settings) != .hevc || seconds(settings) == nil }
        let chosen = RecorderVideoEncoding(codec: .hevc)
        for (name, make) in [("recording", { recording($0) }), ("saving", { saved($0) })]
            as [(String, (AVVideoCodecType) -> [String: Any])] {
            let automatic = pick(canApply: radeon, for: make)
            suite.expect(automatic.map { ($0 as NSDictionary).isEqual(to: make(.h264)) } == true && probes == 0,
                         "\(name) on a Radeon stays on H.264, and its HEVC encoder is not even tried")
            let asked = pick(chosen, canApply: radeon, for: make)
            suite.expect(codec(asked) == .hevc && seconds(asked) == nil && frames(asked) != nil && probes == 1,
                         "\(name) in HEVC there is for who asked for it, with the limit in frames")
            suite.expect(codec(pick(chosen, encodes: false, canApply: radeon, for: make)) == .h264,
                         "\(name) falls back to H.264 where HEVC does not encode")
            let elsewhere = pick(canApply: { _ in true }, for: make)
            suite.expect(codec(elsewhere) == .hevc && seconds(elsewhere) != nil && probes == 1,
                         "\(name) picks HEVC as before on every other Mac")
            suite.expect(codec(pick(encodes: false, canApply: { _ in true }, for: make)) == .h264,
                         "\(name) picks H.264 as before where HEVC does not encode")
            let counted = pick(canApply: { seconds($0) == nil }, for: make)
            suite.expect(codec(counted) == .h264 && frames(counted) != nil && probes == 0,
                         "\(name) in H.264 counts in frames too where the encoder wants it")
            suite.expect(pick(canApply: { _ in false }, for: make) == nil, "\(name) stops when nothing is taken")
            suite.expect(codec(pick(.init(codec: .h264), canApply: { _ in true }, for: make)) == .h264 && probes == 0,
                         "\(name) in H.264 is kept when it was chosen")
        }
        suite.expect(RecorderVideoEncoding.automatic.codec == nil && !RecorderVideoEncoding.automatic.softwareOnly,
                     "the app leaves the choice to the recorder")
    }

    /// A detailed picture that moves two points per frame, so a frame shown in
    /// the place of another is told apart.
    private static func picture(_ index: Int) throws -> CVPixelBuffer {
        try RecorderFixtures.pixels(width: Int(size.width), height: Int(size.height)) { x, y in
            let moved = x + index * 2
            let ramp = UInt8(40 + (y * 150) / 96)
            let bar = (moved / 16) % 2 == 0
            return bar ? (ramp, 90, UInt8(220 - Int(ramp) / 2)) : (UInt8(230 - Int(ramp) / 2), ramp, 70)
        }
    }

    private static func files(_ suite: TestSuite, codec: AVVideoCodecType, rate: Int) async throws {
        let label = "\(codec == .hevc ? "HEVC" : "H.264") at \(rate)"
        let count = rate * 9 / 2
        let interval = 2 * rate
        let pictures = try (0..<count).map { (place: $0, pixels: try picture($0)) }
        let settings = recording(codec, rate: rate)
        guard let counted = VideoKeyFrameLimit.inFrames(settings) else {
            suite.expect(false, "\(label): has a limit in frames")
            return
        }
        try await RecorderFixtures.withFolder("recorder-encoding-test") { folder in
            for (name, settings) in [("in seconds", settings), ("in frames", counted)] {
                let url = folder.appendingPathComponent("\(name).mp4")
                try await RecorderFixtures.save(pictures, rate: rate, seconds: 4.5, settings: settings, to: url)
                let file = try await RecorderFixtures.inspect(url)
                suite.expect(codec == .hevc ? file.isHEVC : file.isH264, "\(label), \(name): the codec is the one asked for")
                suite.expect(file.times.count == count && abs(file.picture - 4.5) < 0.004,
                             "\(label), \(name): all its frames, 4.5 s (\(file.times.count), \(file.picture))")
                let keys = file.keyTimes.map { Int(($0 * Double(rate)).rounded()) }
                let gaps = zip(keys + [count], keys.dropFirst() + [count]).map { $1 - $0 }
                suite.expect(keys.first == 0 && keys.count >= 3 && gaps.allSatisfy { $0 <= interval },
                             "\(label), \(name): a key frame every \(interval) frames at most (\(keys))")
                var index = 0
                var worst = Double.infinity
                var sum = 0.0
                var mistaken = 0
                try await RecorderFixtures.decode(url) { _, shown in
                    defer { index += 1 }
                    guard index < count, index % 25 == 0 || keys.contains(index) else { return }
                    let same = RecorderFixtures.psnr(pictures[index].pixels, shown)
                    worst = min(worst, same)
                    sum += 1
                    if index > 0, RecorderFixtures.psnr(pictures[index - 1].pixels, shown) >= same { mistaken += 1 }
                }
                suite.expect(index == count && worst > 30 && mistaken == 0,
                             "\(label), \(name): every picture is the right one (\(index) shown, worst "
                                + "\(String(format: "%.1f", worst)) dB, \(mistaken) mistaken)")
            }
        }
    }
}
