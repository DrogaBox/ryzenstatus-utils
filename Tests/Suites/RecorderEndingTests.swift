// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AVFoundation
import Foundation

/// A recording holds a frame only when the screen changes, so one that came to
/// rest has its last frames far apart. It still lasts as long as it was, in its
/// own file and in the one saved from it, and nothing it holds is lost.
enum RecorderEndingTests {
    static func run(_ suite: TestSuite) {
        places(suite)
        RecorderFixtures.wait(suite, "closing a recording") { try await closing(suite) }
        RecorderFixtures.wait(suite, "saving a recording that rests") { try await saving(suite) }
        everySavedVideo(suite)
    }

    private static func places(_ suite: TestSuite) {
        func places(_ last: Int64, _ next: Int64, of frames: Int64) -> [Int64] {
            Array(RecorderExporter.repeatedFrames(after: last, before: next, of: frames))
        }
        suite.expect(places(119, 180, of: 180) == Array(172..<180), "a rest at the end is filled in its last places")
        suite.expect(places(29, 91, of: 180).isEmpty && places(119, 172, of: 180).isEmpty,
                     "a rest before the last places is left as it was recorded")
        suite.expect(places(150, 179, of: 180) == Array(172..<179) && places(174, 177, of: 180) == [175, 176],
                     "a rest among the last places is filled up to the frame that ends it")
        suite.expect((0..<180).allSatisfy { places($0, $0 + 1, of: 180).isEmpty },
                     "a file with every frame drawn gets none that it did not have")
        suite.expect(places(0, 5, of: 5) == [1, 2, 3, 4] && places(100, 400, of: 180) == Array(172..<180)
                     && places(200, 180, of: 180).isEmpty && places(0, 0, of: 0).isEmpty,
                     "no frame goes before the first or after the end")
    }

    // MARK: - The recording's own file

    private static func closing(_ suite: TestSuite) async throws {
        enum Encoder: CaseIterable { case busyForAMoment, stuck, refuses }
        try RecorderFixtures.requireSoftwareEncoder(.h264)
        try await RecorderFixtures.withFolder("recorder-ending-test") { folder in
            for encoder in Encoder.allCases {
                let url = folder.appendingPathComponent("\(encoder).mov")
                let clock = RecorderPauseClock()
                guard let writer = RecorderWriter(url: url, pixelSize: CGSize(width: RecorderFixtures.width,
                                                                              height: RecorderFixtures.height),
                                                  frameRate: 30, capturesSystemAudio: true, capturesMicrophone: false,
                                                  pauseClock: clock, encoding: RecorderFixtures.software()),
                      writer.start() else { throw RecorderFixtures.Failure.write }
                let origin = CMTime(value: 100, timescale: 1)
                writer.beginSession(at: origin)
                for index in 0..<12 {
                    let frame = try RecorderFixtures.sample(RecorderFixtures.grey(index),
                                                            at: origin + CMTime(value: Int64(index), timescale: 30))
                    try await RecorderFixtures.feed(frame, .video, to: writer)
                }
                try await RecorderFixtures.feed(RecorderFixtures.audio(count: 48_000, at: origin), .systemAudio, to: writer)
                clock.pause(at: 101)

                var tries: [Double] = []
                var accepted = 0
                let started = ContinuousClock.now
                let closed = await writer.finish(at: origin + CMTime(value: 3, timescale: 1)) { input, sample in
                    tries.append(CMSampleBufferGetPresentationTimeStamp(sample).seconds)
                    if encoder == .refuses { return .dropped }
                    guard encoder == .busyForAMoment, tries.count > 2, input.isReadyForMoreMediaData
                    else { return .notReady }
                    guard input.append(sample) else { return .dropped }
                    accepted += 1
                    return .appended
                }
                let took = ContinuousClock.now - started
                suite.expect(closed && !writer.didFail && writer.videoFrameCount == 12,
                             "\(encoder): the frames it already has are kept")
                suite.expect(!tries.isEmpty && tries.allSatisfy { abs($0 - 1) < 0.001 },
                             "\(encoder): the last frame goes where the person stopped, without the pause")
                guard closed else { continue }
                let levels = try await RecorderFixtures.shownLevels(url)
                suite.expect(levels.count >= 12 && abs((levels.last ?? 0) - RecorderFixtures.level(11)) <= 7,
                             "\(encoder): the file opens and ends on the last picture (\(levels.count) frames)")
                let file = try await RecorderFixtures.inspect(url)
                suite.expect(abs((file.sound ?? 0) - 1) < 0.03, "\(encoder): the sound lasts until the stop")
                switch encoder {
                case .busyForAMoment:
                    suite.expect(accepted == 1 && tries.count >= 3 && abs(file.picture - 1) < 0.03,
                                 "a busy encoder gets the last frame once, and the picture lasts until the stop")
                case .stuck:
                    suite.expect(accepted == 0 && took < .seconds(5), "a stuck one is not waited for (\(took))")
                case .refuses:
                    suite.expect(tries.count == 1, "a refusal is final")
                }
            }
        }
    }

    // MARK: - A video saved from it

    private static func saving(_ suite: TestSuite) async throws {
        let size = CGSize(width: RecorderFixtures.width, height: RecorderFixtures.height)
        func saved(_ codec: AVVideoCodecType) -> [String: Any] {
            RecorderExporter.videoSettings(size: size, frameRate: 60, quality: .balanced, codec: codec)
        }
        let kinds: [(name: String, settings: [String: Any])] = [
            ("H.264", saved(.h264)), ("HEVC", saved(.hevc)),
            ("a copy to share", RecorderExporter.sharingVideoSettings(size: size, frameRate: 60, bitRate: 800_000)),
        ]
        // Moves for a second and rests until 5.017; the last changes far apart;
        // a trim that ends between two frames; and one that never rests.
        let takes: [(name: String, slots: [Int], seconds: Double)] = [
            ("a long rest", Array(0..<60) + [300], 5.017),
            ("changes far apart", Array(0..<30) + [90, 200], 4),
            ("a rest cut short", Array(0..<60), 2.51),
            ("no rest", Array(0..<120), 2),
        ]
        try await RecorderFixtures.withFolder("recorder-saving-test") { folder in
            let greys = try (0..<12).map { try RecorderFixtures.grey($0) }
            for take in takes {
                let frames = take.slots.enumerated().map { (place: $0.element, pixels: greys[$0.offset % 12]) }
                for kind in kinds {
                    let label = "\(take.name), \(kind.name)"
                    let url = folder.appendingPathComponent(UUID().uuidString + ".mp4")
                    try await RecorderFixtures.save(frames, rate: 60, seconds: take.seconds, sound: true,
                                                    settings: kind.settings, to: url)
                    let file = try await RecorderFixtures.inspect(url)
                    suite.expect(abs(file.picture - take.seconds) < 0.004,
                                 "\(label): the picture lasts \(take.seconds) s (\(file.picture))")
                    suite.expect(abs((file.sound ?? 0) - take.seconds) < 0.03,
                                 "\(label): and so does the sound (\(file.sound ?? 0))")
                    let kept = take.slots.allSatisfy { slot in
                        file.times.contains { abs($0 - Double(slot) / 60) < 0.002 }
                    }
                    suite.expect(kept && file.times.count <= take.slots.count + Int(RecorderExporter.steadyEndFrames),
                                 "\(label): every frame is where it was (\(file.times.count) for \(take.slots.count))")
                    let levels = try await RecorderFixtures.shownLevels(url)
                    suite.expect(abs((levels.last ?? 0) - RecorderFixtures.level(take.slots.count - 1)) <= 7,
                                 "\(label): it ends on the last picture")
                }
            }
            // A reader that gave up halfway leaves nothing to repeat.
            var once = [try RecorderFixtures.sample(RecorderFixtures.grey(0), at: .zero)]
            let ending = RecorderSteadyEnding(timeline: CMTime(value: 1, timescale: 1), frameRate: 60,
                                              read: { once.popLast() }, readToTheEnd: { false })
            suite.expect(ending.next() != nil && ending.next() == nil && ending.next() == nil,
                         "a file that could not be read to the end is not filled up")
        }
    }

    /// The export itself reads through the graphics card, so what it does with
    /// the pieces above is read from its source.
    private static func everySavedVideo(_ suite: TestSuite) {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/RyzenStatus/Services/Recorder/RecorderExporter.swift")
        let source = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        suite.expect(source.contains("let picture = RecorderSteadyEnding(timeline: timelineDuration")
                     && source.contains("picture.next()\n") && source.contains("picture.close(writer)\n"),
                     "a saved video goes through the steady ending")
    }
}
