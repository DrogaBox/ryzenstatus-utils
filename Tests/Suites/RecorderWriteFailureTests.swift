// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AVFoundation
import Darwin
import Foundation

/// A recording whose file stops taking media ends right there, and what it
/// already had is kept.
enum RecorderWriteFailureTests {
    static func run(_ suite: TestSuite) {
        fullDisk(suite)
        wiring(suite)
        RecorderFixtures.wait(suite, "a write that fails") { try await failedWrite(suite) }
    }

    private static func fullDisk(_ suite: TestSuite) {
        func wrapped(_ domain: String, _ code: Int) -> NSError {
            NSError(domain: AVFoundationErrorDomain, code: AVError.Code.unknown.rawValue,
                    userInfo: [NSUnderlyingErrorKey: NSError(domain: domain, code: code)])
        }
        suite.expect(RecorderWriter.isOutOfSpace(AVError(.diskFull))
                     && RecorderWriter.isOutOfSpace(wrapped(NSPOSIXErrorDomain, Int(ENOSPC)))
                     && RecorderWriter.isOutOfSpace(wrapped(NSOSStatusErrorDomain, Int(dskFulErr))),
                     "a full disk is recognized, also inside another error")
        suite.expect(!RecorderWriter.isOutOfSpace(wrapped(NSPOSIXErrorDomain, Int(EFBIG)))
                     && !RecorderWriter.isOutOfSpace(AVError(.unknown)) && !RecorderWriter.isOutOfSpace(nil),
                     "and nothing else is called one")
    }

    /// The session needs a real screen, so how it uses the pieces is read from
    /// its source.
    private static func wiring(_ suite: TestSuite) {
        let service = SourceText.service("Recorder/ScreenRecorderService.swift")
        suite.expect(service.contains("writer.onFailure = {") && service.contains("session.tendFile(at: now)"),
                     "the session hears of a failed file, also with a still and silent screen")
        suite.expect(service.contains("await RecorderTakeStore.shared.holdsReadableVideo(take)"),
                     "a video that could not be closed is looked at before it is deleted")
        suite.expect(service.components(separatedBy: "physicalBytes: RecorderTakeStore.shared.physicalBytes()").count == 4,
                     "both ways to start and the check while recording look at the real room")
    }

    /// The limit on the size of a file makes the system refuse a write in the
    /// middle of a recording, as a full disk does, without filling one.
    private static func failedWrite(_ suite: TestSuite) async throws {
        try RecorderFixtures.requireSoftwareEncoder(.h264)
        try await RecorderFixtures.withFolder("recorder-write-failure-test") { folder in
            let store = RecorderTakeStore(root: folder.appendingPathComponent("App/Recordings", isDirectory: true))
            guard let take = store.makeTake(),
                  let writer = RecorderWriter(url: take.videoURL,
                                              pixelSize: CGSize(width: RecorderFixtures.width, height: RecorderFixtures.height),
                                              frameRate: 30, capturesSystemAudio: true, capturesMicrophone: false,
                                              pauseClock: RecorderPauseClock(), encoding: RecorderFixtures.software())
            else { throw RecorderFixtures.Failure.write }
            var failures: [RecorderFailure] = []
            writer.onFailure = { failures.append($0) }
            guard writer.start() else { throw RecorderFixtures.Failure.write }
            let origin = CMTime(value: 100, timescale: 1)
            writer.beginSession(at: origin)

            func second(_ index: Int) async throws {
                let at = origin + CMTime(value: Int64(index), timescale: 1)
                // The encoder on the processor holds back dozens of frames.
                var samples: [(CMSampleBuffer, RecorderCaptureEngine.Kind)] = try (0..<5).map {
                    (try RecorderFixtures.sample(RecorderFixtures.grey(index * 5 + $0),
                                                 at: at + CMTime(value: Int64($0), timescale: 5)), .video)
                }
                samples.append((try RecorderFixtures.audio(count: 48_000, at: at), .systemAudio))
                for (sample, kind) in samples {
                    var tries = 0
                    while writer.append(sample, kind: kind) == .notReady, writer.failure == nil {
                        tries += 1
                        guard tries < 4_000 else { throw RecorderFixtures.Failure.dropped }
                        try await Task.sleep(nanoseconds: 1_000_000)
                    }
                }
            }
            var index = 0
            while index < 25 { try await second(index); index += 1 }
            try await Task.sleep(nanoseconds: 300_000_000)
            suite.expect(failures.isEmpty && writer.failure == nil, "a healthy recording reports nothing")

            var original = rlimit()
            guard getrlimit(RLIMIT_FSIZE, &original) == 0 else { throw RecorderFixtures.Failure.write }
            let handler = signal(SIGXFSZ, SIG_IGN)
            defer {
                setrlimit(RLIMIT_FSIZE, &original)
                signal(SIGXFSZ, handler)
            }
            var limit = original
            limit.rlim_cur = rlim_t((try take.videoURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) + 1)
            guard setrlimit(RLIMIT_FSIZE, &limit) == 0 else { throw RecorderFixtures.Failure.write }
            while index < 120, writer.failure == nil { try await second(index); index += 1 }
            try await second(index)
            writer.reportFailure()
            setrlimit(RLIMIT_FSIZE, &original)

            suite.expect(failures == [.writerFailed], "a file that stops taking media is reported once (\(failures))")
            let closed = await writer.finish(at: origin + CMTime(value: Int64(index + 2), timescale: 1))
            suite.expect(!closed, "a failed file is never taken for a complete one")
            let readable = await store.holdsReadableVideo(take)
            let kept = try await RecorderFixtures.inspect(take.videoURL).picture
            suite.expect(readable && kept >= 10, "what was recorded before is there to keep (\(kept) of \(index) s)")

            try Data("not a movie".utf8).write(to: take.videoURL)
            let broken = await store.holdsReadableVideo(take)
            store.delete(take)
            let gone = await store.holdsReadableVideo(take)
            suite.expect(!broken && !gone, "a file without picture, or none at all, is not kept")
        }
    }
}
