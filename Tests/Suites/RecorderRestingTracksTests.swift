// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AVFoundation
import Foundation

/// A recording that is cut off can be opened up to a few seconds before the
/// cut, also when one of its sources had nothing to say, and sound that comes
/// late, stops or changes its format is heard where it was.
enum RecorderRestingTracksTests {
    static func run(_ suite: TestSuite) {
        RecorderFixtures.wait(suite, "a recording cut off while a source rests") { try await cutOff(suite) }
        RecorderFixtures.wait(suite, "sound that comes and goes") { try await sound(suite) }
    }

    private static let origin = 100.0

    private static func writer(_ url: URL, microphone: Bool = false) throws -> RecorderWriter {
        guard let writer = RecorderWriter(url: url, pixelSize: CGSize(width: RecorderFixtures.width,
                                                                      height: RecorderFixtures.height),
                                          frameRate: 30, capturesSystemAudio: true, capturesMicrophone: microphone,
                                          pauseClock: RecorderPauseClock(), encoding: RecorderFixtures.software()),
              writer.start() else { throw RecorderFixtures.Failure.write }
        writer.beginSession(at: CMTime(seconds: origin, preferredTimescale: 600))
        return writer
    }

    private static func frame(_ index: Int, at time: Double, to writer: RecorderWriter) async throws {
        try await RecorderFixtures.feed(
            RecorderFixtures.sample(RecorderFixtures.grey(index),
                                    at: CMTime(seconds: origin + time, preferredTimescale: 600)), .video, to: writer)
    }

    // MARK: - Cut off

    private static func cutOff(_ suite: TestSuite) async throws {
        enum Rest: CaseIterable { case nothing, stillScreen, silentApp, silentAppAndMicrophone, soundThatStops }
        try RecorderFixtures.requireSoftwareEncoder(.h264)
        try await RecorderFixtures.withFolder("recorder-rest-test") { folder in
            for rest in Rest.allCases {
                let url = folder.appendingPathComponent("\(rest).mov")
                let writer = try writer(url, microphone: rest == .silentAppAndMicrophone)
                // The encoder on the processor holds back dozens of frames,
                // so at fewer than some four a second the file waits for it
                // whatever the sources do.
                let seconds = 30, rate = 5
                for second in 0..<seconds {
                    for index in 0..<rate where rest != .stillScreen || second + index == 0 {
                        try await frame(second * rate + index, at: Double(second) + Double(index) / Double(rate), to: writer)
                    }
                    let sounds = switch rest {
                    case .nothing, .stillScreen: true
                    case .silentApp, .silentAppAndMicrophone: false
                    case .soundThatStops: second < 5
                    }
                    if sounds {
                        try await RecorderFixtures.feed(RecorderFixtures.audio(count: 48_000,
                            at: CMTime(seconds: origin + Double(second), preferredTimescale: 600)), .systemAudio, to: writer)
                    }
                    writer.fillRestingTracks(at: origin + Double(second + 1))
                    try await Task.sleep(nanoseconds: 5_000_000)
                }
                if rest != .stillScreen {
                    try await Task.sleep(nanoseconds: 300_000_000)
                    let cut = folder.appendingPathComponent("\(rest)-cut.mov")
                    try FileManager.default.copyItem(at: url, to: cut)
                    let left = (try? await RecorderFixtures.inspect(cut).picture) ?? 0
                    suite.expect(left >= 10, "\(rest): the file can be opened before it is closed (\(left) of \(seconds) s)")
                }

                let closed = await writer.finish(at: CMTime(seconds: origin + Double(seconds), preferredTimescale: 600))
                suite.expect(closed && !writer.didFail, "\(rest): and it is closed as always")
                guard closed else { continue }
                let whole = try await RecorderFixtures.inspect(url)
                suite.expect(abs(whole.picture - Double(seconds)) < 0.1, "\(rest): with its whole length (\(whole.picture))")
                let levels = try await RecorderFixtures.shownLevels(url)
                if rest == .stillScreen {
                    let longest = zip(whole.times, whole.times.dropFirst()).map { $1 - $0 }.max() ?? .infinity
                    // Once for each index of the file: the card is woken for every frame.
                    suite.expect(longest > 7 && longest <= 10, "\(rest): the picture is written again while it rests (\(longest) s)")
                }
                let last = rest == .stillScreen ? 0 : seconds * rate - 1
                suite.expect(abs((levels.last ?? 0) - RecorderFixtures.level(last)) <= 7, "\(rest): and its last picture")
                suite.expect(writer.systemAudioBufferCount == (rest == .nothing || rest == .stillScreen ? seconds
                                                               : rest == .soundThatStops ? 5 : 0)
                             && writer.videoFrameCount == (rest == .stillScreen ? 1 : seconds * rate),
                             "\(rest): what was filled in is not taken for something captured")
            }
        }
    }

    // MARK: - Sound in its place

    private struct Tone { var from, to, rate: Double; var channels = 2 }

    /// Fed in the small buffers that a device delivers.
    private static func feed(_ tone: Tone, until limit: Double, from position: inout Int,
                             to writer: RecorderWriter) async throws {
        let frames = 512, total = Int(((tone.to - tone.from) * tone.rate).rounded())
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: tone.rate,
                                         channels: AVAudioChannelCount(tone.channels), interleaved: true)
        else { throw RecorderFixtures.Failure.write }
        while position < total, tone.from + Double(position) / tone.rate < limit {
            let count = min(frames, total - position)
            var samples = (0..<count * tone.channels).map {
                Float(0.5 * sin(2 * .pi * 440 * Double(position + $0 / tone.channels) / tone.rate))
            }
            let size = samples.count * MemoryLayout<Float>.size
            var block: CMBlockBuffer?
            guard CMBlockBufferCreateWithMemoryBlock(
                allocator: nil, memoryBlock: nil, blockLength: size, blockAllocator: nil, customBlockSource: nil,
                offsetToData: 0, dataLength: size, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
                let block, CMBlockBufferReplaceDataBytes(with: &samples, blockBuffer: block, offsetIntoDestination: 0,
                                                         dataLength: size) == noErr
            else { throw RecorderFixtures.Failure.write }
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: CMTimeScale(tone.rate)),
                presentationTimeStamp: CMTime(seconds: origin + tone.from + Double(position) / tone.rate,
                                              preferredTimescale: 600_000_000), decodeTimeStamp: .invalid)
            var bytes = 4 * tone.channels
            var sample: CMSampleBuffer?
            guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format.formatDescription,
                                            sampleCount: count, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                            sampleSizeEntryCount: 1, sampleSizeArray: &bytes, sampleBufferOut: &sample) == noErr,
                  let sample else { throw RecorderFixtures.Failure.write }
            try await RecorderFixtures.feed(sample, .systemAudio, to: writer)
            position += count
        }
    }

    /// Where a player hears sound, on both sides.
    private static func heard(_ url: URL) async throws -> [(from: Double, to: Double)] {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { return [] }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderAudioMixOutput(audioTracks: [track], audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
        ])
        reader.add(output)
        guard reader.startReading() else { throw RecorderFixtures.Failure.read }
        var ranges: [(from: Double, to: Double)] = []
        while let sample = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            let start = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            var samples = [Float](repeating: 0, count: CMBlockBufferGetDataLength(block) / 4)
            guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: samples.count * 4,
                                             destination: &samples) == noErr else { throw RecorderFixtures.Failure.read }
            for window in stride(from: 0, to: samples.count - 959, by: 960) {
                let part = samples[window..<window + 960]
                let left = stride(from: part.startIndex, to: part.endIndex, by: 2).map { abs(part[$0]) }.max() ?? 0
                let right = stride(from: part.startIndex + 1, to: part.endIndex, by: 2).map { abs(part[$0]) }.max() ?? 0
                guard min(left, right) > 0.2 else { continue }
                let time = start + Double(window) / 96_000
                if let last = ranges.last, time - last.to < 0.025 { ranges[ranges.count - 1].to = time + 0.01 } else {
                    ranges.append((time, time + 0.01))
                }
            }
        }
        guard reader.status == .completed else { throw RecorderFixtures.Failure.read }
        return ranges
    }

    private static func sound(_ suite: TestSuite) async throws {
        let cases: [(name: String, tones: [Tone], filled: Bool, late: Double)] = [
            ("an app that plays late", [Tone(from: 12, to: 20, rate: 48_000)], true, 0),
            ("one that plays late at 44.1 kHz", [Tone(from: 12, to: 20, rate: 44_100)], true, 0),
            ("one that plays late at 96 kHz", [Tone(from: 12, to: 20, rate: 96_000)], true, 0),
            ("a headset that wakes late", [Tone(from: 12, to: 20, rate: 16_000, channels: 1)], true, 0),
            ("sound that stops and comes back", [Tone(from: 0, to: 3, rate: 48_000), Tone(from: 11, to: 20, rate: 48_000)], true, 0),
            ("a short stop", [Tone(from: 0, to: 9, rate: 44_100), Tone(from: 9.5, to: 20, rate: 44_100)], true, 0),
            ("another device in the middle", [Tone(from: 0, to: 9, rate: 48_000), Tone(from: 9.5, to: 20, rate: 44_100)], true, 0),
            ("a late start that nobody filled", [Tone(from: 5, to: 20, rate: 44_100)], false, 0),
            ("sound that reaches the recorder four seconds late", [Tone(from: 0, to: 20, rate: 48_000)], true, 4),
        ]
        try RecorderFixtures.requireSoftwareEncoder(.h264)
        try await RecorderFixtures.withFolder("recorder-sound-test") { folder in
            for (index, item) in cases.enumerated() {
                let url = folder.appendingPathComponent("\(index).mov")
                let writer = try writer(url)
                var positions = item.tones.map { _ in 0 }
                for second in 0..<20 {
                    try await frame(second, at: Double(second), to: writer)
                    for tone in item.tones.indices {
                        try await feed(item.tones[tone], until: Double(second + 1) - item.late, from: &positions[tone], to: writer)
                    }
                    if item.filled { writer.fillRestingTracks(at: origin + Double(second + 1)) }
                    try await Task.sleep(nanoseconds: 5_000_000)
                }
                for tone in item.tones.indices where item.late > 0 {
                    try await feed(item.tones[tone], until: 20, from: &positions[tone], to: writer)
                }
                let closed = await writer.finish(at: CMTime(seconds: origin + 20, preferredTimescale: 600))
                suite.expect(closed && !writer.didFail, "\(item.name): the file is closed")
                guard closed else { continue }
                let ranges = try await heard(url)
                let right = ranges.count == item.tones.count && zip(ranges, item.tones).allSatisfy {
                    abs($0.from - $1.from) < 0.05 && abs($0.to - $1.to) < 0.05
                }
                suite.expect(right, "\(item.name): it is heard where it was, on both sides (\(ranges))")
                let file = try await RecorderFixtures.inspect(url)
                suite.expect(abs((file.sound ?? 0) - 20) < 0.05 && abs(file.picture - 20) < 0.1,
                             "\(item.name): and it lasts as long as the picture (\(file.sound ?? 0))")
            }
        }
    }
}
