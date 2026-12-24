// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AVFoundation
import Foundation

/// A video is drawn and saved at the rate it was recorded at, whatever its
/// average says.
enum RecorderCaptureRateTests {
    static func run(_ suite: TestSuite) {
        names(suite)
        RecorderFixtures.wait(suite, "the rate of a recording") { try await recordings(suite) }
        everyReader(suite)
    }

    private static func names(_ suite: TestSuite) {
        let values = RecorderSupport.frameRates.compactMap {
            RecorderCaptureRate.trackMetadata(frameRate: $0).first?.value as? String
        }
        suite.expect(values.compactMap(RecorderCaptureRate.frameRate(named:)) == RecorderSupport.frameRates,
                     "every rate a recording can have is read back")
        for value in ["", "60", "com.ryzenstatus.recorder.video.rate.", "com.ryzenstatus.recorder.video.rate.0",
                      "com.ryzenstatus.recorder.video.rate.600", "com.ryzenstatus.recorder.video.rate.6O",
                      "com.ryzenstatus.recorder.audio.system"] {
            suite.expect(RecorderCaptureRate.frameRate(named: value) == nil, "\"\(value)\" names no rate")
        }
        suite.expect(RecorderCaptureRate.resolved(stored: 30, nominal: 60) == 30
                     && RecorderCaptureRate.resolved(stored: 60, nominal: 30) == 60, "what the file says comes first")
        suite.expect(RecorderCaptureRate.resolved(stored: nil, nominal: 29.97) == 30
                     && RecorderCaptureRate.resolved(stored: nil, nominal: 60) == 60
                     && RecorderCaptureRate.resolved(stored: nil, nominal: 25) == 60,
                     "a file that does not say is read by its average, as before")
        for broken in [Float.nan, .infinity, -.infinity, .greatestFiniteMagnitude] {
            suite.expect(RecorderCaptureRate.resolved(stored: nil, nominal: broken) == 60, "\(broken) is no rate")
        }
    }

    private static func recordings(_ suite: TestSuite) async throws {
        try await RecorderFixtures.withFolder("recorder-rate-test") { folder in
            func track(_ url: URL) async throws -> AVAssetTrack {
                guard let track = try await AVURLAsset(url: url).loadTracks(withMediaType: .video).first
                else { throw RecorderFixtures.Failure.read }
                return track
            }
            // Made at 30 with a rest, and made at 60 with a frame in every
            // other place: the averages say 15 and 30.
            for (rate, slots) in [(30, Array(0..<30)), (60, Array(stride(from: 0, to: 120, by: 2)))] {
                let take = try await RecorderFixtures.record(rate: rate, slots: slots, seconds: 2, sound: true,
                                                             in: folder.appendingPathComponent(UUID().uuidString))
                let video = try await track(take.videoURL)
                let average = Int(try await video.load(.nominalFrameRate).rounded())
                suite.expect(RecorderSupport.sanitizedFrameRate(average) != rate,
                             "the average of this recording is misleading (\(average) for \(rate))")
                let read = await RecorderCaptureRate.frameRate(of: video)
                suite.expect(read == rate, "a recording made at \(rate) is read at \(rate) (\(read))")
                let sources = await RecorderAudioSource.tracks(in: AVURLAsset(url: take.videoURL))
                suite.expect(Array(sources.keys) == [.system], "and its sound is still told apart")
            }
            let imported = folder.appendingPathComponent("imported.mp4")
            let grey = try RecorderFixtures.grey(3)
            try await RecorderFixtures.save((0..<30).map { (place: $0, pixels: grey) }, rate: 30, seconds: 1,
                                            settings: RecorderExporter.videoSettings(
                                                size: CGSize(width: RecorderFixtures.width, height: RecorderFixtures.height),
                                                frameRate: 30, quality: .balanced, codec: .h264), to: imported)
            let video = try await track(imported)
            let read = await RecorderCaptureRate.frameRate(of: video)
            suite.expect(read == 30, "an imported video is read by its average (\(read))")
        }
    }

    private static func everyReader(_ suite: TestSuite) {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/RyzenStatus/Services/Recorder")
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let guessing = files.filter {
            $0.lastPathComponent != "RecorderComposition.swift"
                && ((try? String(contentsOf: $0, encoding: .utf8)) ?? "").contains(".nominalFrameRate")
        }
        suite.expect(files.count > 10 && guessing.isEmpty,
                     "nothing else in the recorder guesses the rate (\(guessing.map(\.lastPathComponent)))")
    }
}
