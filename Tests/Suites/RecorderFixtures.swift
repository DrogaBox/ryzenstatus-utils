// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AVFoundation
import CoreVideo
import Foundation
import VideoToolbox

/// Synthetic takes for the recorder suites: frames drawn here, never a capture
/// of the screen, written by the recorder's own writer into a folder that the
/// caller deletes.
///
/// Everything here encodes and decodes on the processor. The graphics card's
/// video block is shared with the whole Mac, and a test that hangs it takes the
/// Mac down with it.
enum RecorderFixtures {
    enum Failure: Error {
        case write, dropped, read, hardware
        /// This Mac (a virtual one, for example) has no codec on the processor.
        case noSoftwareCodec
    }

    static func software(_ codec: AVVideoCodecType = .h264) -> RecorderVideoEncoding {
        RecorderVideoEncoding(codec: codec, softwareOnly: true)
    }

    /// Throws unless asking for the software encoder really gives it. Only
    /// opens a session: no frame is encoded.
    static func requireSoftwareEncoder(_ codec: AVVideoCodecType) throws {
        var session: VTCompressionSession?
        guard VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height),
            codecType: codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
            encoderSpecification: RecorderVideoEncoding.softwareSpecification as CFDictionary,
            imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
            compressionSessionOut: &session) == noErr, let session else { throw Failure.noSoftwareCodec }
        defer { VTCompressionSessionInvalidate(session) }
        var value: CFTypeRef?
        let status = withUnsafeMutablePointer(to: &value) {
            VTSessionCopyProperty(session, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                                  allocator: nil, valueOut: $0)
        }
        // An encoder with no such property is a software one.
        guard status != noErr || (value as? Bool) != true else { throw Failure.noSoftwareCodec }
    }

    static let width = 320
    static let height = 180
    /// Each frame is one grey brighter than the one before, back to the
    /// darkest every twelfth.
    static func level(_ index: Int) -> Int { 20 + (index % 12) * 19 }

    /// A temporary folder for one suite, gone when `body` ends.
    static func withFolder(_ name: String, _ body: (URL) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await body(folder)
    }

    /// Runs async checks from a suite, which is called on the main thread. The
    /// main run loop turns meanwhile, because the code under test may use it.
    /// The time is for a slow Mac with two or three cores. Without a codec on
    /// the processor the checks are left out and it is said: they never go to
    /// the graphics card instead.
    static func wait(_ suite: TestSuite, _ what: String, seconds: TimeInterval = 300,
                     _ body: @escaping @Sendable () async throws -> Void) {
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            do { try await body() } catch Failure.noSoftwareCodec {
                print("  \(what): left out, this Mac has no codec on the processor")
            } catch { suite.expect(false, "\(what): \(error)") }
            done.signal()
        }
        let deadline = Date(timeIntervalSinceNow: seconds)
        var finished = false
        while !finished, Date() < deadline {
            finished = done.wait(timeout: .now()) == .success
            if !finished { RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02)) }
        }
        suite.expect(finished, "\(what) finishes in time")
    }

    static func pixels(width: Int = width, height: Int = height,
                       _ value: (_ x: Int, _ y: Int) -> (r: UInt8, g: UInt8, b: UInt8)) throws -> CVPixelBuffer {
        var maybe: CVPixelBuffer?
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                  [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary,
                                  &maybe) == kCVReturnSuccess, let pixels = maybe else { throw Failure.write }
        CVPixelBufferLockBaseAddress(pixels, [])
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        let base = CVPixelBufferGetBaseAddress(pixels)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(pixels)
        for y in 0..<height {
            for x in 0..<width {
                let offset = y * stride + x * 4
                let color = value(x, y)
                base[offset] = color.b
                base[offset + 1] = color.g
                base[offset + 2] = color.r
                base[offset + 3] = 255
            }
        }
        return pixels
    }

    static func grey(_ index: Int) throws -> CVPixelBuffer {
        let grey = UInt8(level(index))
        return try pixels { _, _ in (grey, grey, grey) }
    }

    static func sample(_ pixels: CVPixelBuffer, at time: CMTime) throws -> CMSampleBuffer {
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixels,
                                                           formatDescriptionOut: &format) == noErr,
              let format else { throw Failure.write }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixels,
                                                       formatDescription: format, sampleTiming: &timing,
                                                       sampleBufferOut: &sample) == noErr,
              let sample else { throw Failure.write }
        return sample
    }

    /// Silence, as the capture delivers it.
    static func audio(count: Int, at time: CMTime) throws -> CMSampleBuffer {
        var format = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
        var description: CMAudioFormatDescription?
        var block: CMBlockBuffer?
        guard CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &format, layoutSize: 0, layout: nil,
                                             magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                             formatDescriptionOut: &description) == noErr,
              CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
                                                 blockLength: count * 4, blockAllocator: kCFAllocatorDefault,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: count * 4,
                                                 flags: 0, blockBufferOut: &block) == noErr, let block,
              CMBlockBufferFillDataBytes(with: 0, blockBuffer: block, offsetIntoDestination: 0,
                                         dataLength: count * 4) == noErr else { throw Failure.write }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000), presentationTimeStamp: time,
                                        decodeTimeStamp: .invalid)
        var size = 4
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block,
                                        formatDescription: description, sampleCount: count, sampleTimingEntryCount: 1,
                                        sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size,
                                        sampleBufferOut: &sample) == noErr, let sample else { throw Failure.write }
        return sample
    }

    static func feed(_ sample: CMSampleBuffer, _ kind: RecorderCaptureEngine.Kind,
                     to writer: RecorderWriter) async throws {
        for _ in 0..<4_000 {
            switch writer.append(sample, kind: kind) {
            case .appended: return
            case .dropped: throw Failure.dropped
            case .notReady: try await Task.sleep(nanoseconds: 1_000_000)
            }
        }
        throw Failure.dropped
    }

    /// A take as a capture leaves it: one frame in each of `slots`, counted in
    /// frames of `rate`, and nothing while the screen rests.
    static func record(rate: Int, slots: [Int], seconds: Double, sound: Bool = false, in folder: URL,
                       size: CGSize = CGSize(width: width, height: height),
                       encoding: RecorderVideoEncoding = software(),
                       frame: (Int) throws -> CVPixelBuffer = grey) async throws -> RecorderTakeStore.Take {
        guard encoding.softwareOnly, let codec = encoding.codec else { throw Failure.hardware }
        try requireSoftwareEncoder(codec)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let take = RecorderTakeStore.Take(id: UUID(), folder: folder)
        guard let writer = RecorderWriter(url: take.videoURL, pixelSize: size, frameRate: rate,
                                          capturesSystemAudio: sound, capturesMicrophone: false,
                                          pauseClock: RecorderPauseClock(), encoding: encoding),
              writer.start() else { throw Failure.write }
        let origin = CMTime(value: 100, timescale: 1)
        writer.beginSession(at: origin)
        var waiting = Array(slots.enumerated())
        // Sound comes a hundredth of a second at a time, and each frame goes
        // in before the sound of its own moment.
        for chunk in 0..<Int((seconds * 100).rounded()) {
            let time = CMTime(value: Int64(chunk) * 480, timescale: 48_000)
            while let next = waiting.first, CMTime(value: Int64(next.element), timescale: CMTimeScale(rate)) <= time {
                waiting.removeFirst()
                let at = origin + CMTime(value: Int64(next.element), timescale: CMTimeScale(rate))
                try await feed(try sample(try frame(next.offset), at: at), .video, to: writer)
            }
            if sound { try await feed(try audio(count: 480, at: origin + time), .systemAudio, to: writer) }
        }
        for next in waiting {
            let at = origin + CMTime(value: Int64(next.element), timescale: CMTimeScale(rate))
            try await feed(try sample(try frame(next.offset), at: at), .video, to: writer)
        }
        guard await writer.finish(at: origin + CMTime(seconds: seconds, preferredTimescale: 600))
        else { throw Failure.write }
        return take
    }

    // MARK: - Reading a file back

    struct File {
        var codec: FourCharCode = 0
        /// Where the picture and the sound end, in seconds.
        var picture = 0.0
        var sound: Double?
        /// When each stored frame is shown, sorted, and which are key frames.
        var times: [Double] = []
        var keyTimes: [Double] = []
        /// Frames are stored in another order than they are shown.
        var reordered = false
        var isHEVC: Bool { codec == kCMVideoCodecType_HEVC }
        var isH264: Bool { codec == kCMVideoCodecType_H264 }
    }

    /// Where the picture starts in the file's own time. Stored frames carry
    /// that time, and one with reordered frames does not start at zero.
    private static func start(of track: AVAssetTrack) async throws -> Double {
        try await track.load(.segments).first { !$0.isEmpty }?.timeMapping.source.start.seconds ?? 0
    }

    static func inspect(_ url: URL) async throws -> File {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw Failure.read }
        var file = File()
        file.codec = try await track.load(.formatDescriptions).first.map(CMFormatDescriptionGetMediaSubType) ?? 0
        file.picture = try await track.load(.timeRange).end.seconds
        let start = try await start(of: track)
        if let audio = try await asset.loadTracks(withMediaType: .audio).first {
            file.sound = try await audio.load(.timeRange).end.seconds
        }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        guard reader.startReading() else { throw Failure.read }
        while let sample = output.copyNextSampleBuffer() {
            guard CMSampleBufferGetNumSamples(sample) > 0 else { continue }
            let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds - start
            let marks = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
            if marks?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true { file.keyTimes.append(time) }
            file.times.append(time)
        }
        guard reader.status == .completed else { throw Failure.read }
        file.reordered = file.times != file.times.sorted()
        file.times.sort()
        file.keyTimes.sort()
        return file
    }

    /// Every frame a player shows, in order and with its time.
    static func decode(_ url: URL, _ body: (Double, CVPixelBuffer) throws -> Void) async throws {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first,
              let format = try await track.load(.formatDescriptions).first else { throw Failure.read }
        let start = try await start(of: track)
        var session: VTDecompressionSession?
        guard VTDecompressionSessionCreate(
            allocator: nil, formatDescription: format,
            decoderSpecification: [
                kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: false,
            ] as CFDictionary,
            imageBufferAttributes: [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA] as CFDictionary,
            outputCallback: nil, decompressionSessionOut: &session) == noErr, let session
        else { throw Failure.noSoftwareCodec }
        defer { VTDecompressionSessionInvalidate(session) }
        var hardware: CFTypeRef?
        let status = withUnsafeMutablePointer(to: &hardware) {
            VTSessionCopyProperty(session, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
                                  allocator: nil, valueOut: $0)
        }
        guard status != noErr || (hardware as? Bool) != true else { throw Failure.noSoftwareCodec }

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        guard reader.startReading() else { throw Failure.read }
        // Frames can be stored in another order than they are shown. No frame
        // is stored more than a few places away from where it is shown.
        var held: [(time: Double, pixels: CVPixelBuffer)] = []
        func show(keeping count: Int) throws {
            held.sort { $0.time < $1.time }
            while held.count > count {
                let next = held.removeFirst()
                CVPixelBufferLockBaseAddress(next.pixels, .readOnly)
                defer { CVPixelBufferUnlockBaseAddress(next.pixels, .readOnly) }
                try body(next.time, next.pixels)
            }
        }
        while let sample = output.copyNextSampleBuffer() {
            guard CMSampleBufferGetNumSamples(sample) > 0 else { continue }
            var decoded: CVPixelBuffer?
            // No flags: the handler has run when the call returns.
            guard VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil,
                                                    outputHandler: { _, _, image, _, _ in decoded = image }) == noErr,
                  let decoded else { throw Failure.read }
            held.append((CMSampleBufferGetPresentationTimeStamp(sample).seconds - start, decoded))
            try show(keeping: 16)
        }
        guard reader.status == .completed else { throw Failure.read }
        try show(keeping: 0)
    }

    /// Writes a file the way a saved video is written: `frames` with their
    /// places at `rate`, the end that `RecorderSteadyEnding` gives them when
    /// `steady`, and silence under all of it when asked.
    static func save(_ frames: [(place: Int, pixels: CVPixelBuffer)], rate: Int, seconds: Double, sound: Bool = false,
                     settings: [String: Any], steady: Bool = true, to url: URL) async throws {
        guard let codec = settings[AVVideoCodecKey] as? AVVideoCodecType else { throw Failure.write }
        try requireSoftwareEncoder(codec)
        var settings = settings
        settings[AVVideoEncoderSpecificationKey] = RecorderVideoEncoding.softwareSpecification
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        guard writer.canApply(outputSettings: settings, forMediaType: .video) else { throw Failure.write }
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        video.expectsMediaDataInRealTime = false
        writer.add(video)
        var audio: AVAssetWriterInput?
        if sound {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 160_000,
            ])
            input.expectsMediaDataInRealTime = false
            writer.add(input)
            audio = input
        }
        guard writer.startWriting() else { throw Failure.write }
        writer.startSession(atSourceTime: .zero)

        var left = try frames.map { try sample($0.pixels, at: CMTime(value: Int64($0.place), timescale: CMTimeScale(rate))) }[...]
        let ending = RecorderSteadyEnding(timeline: CMTime(seconds: seconds, preferredTimescale: 600), frameRate: rate,
                                          read: { left.popFirst() }, readToTheEnd: { true })
        func nextFrame() -> CMSampleBuffer? { steady ? ending.next() : left.popFirst() }
        var picture = nextFrame()
        var written = 0
        let samples = Int((seconds * 48_000).rounded())
        while picture != nil || (audio != nil && written < samples) {
            guard writer.status == .writing else { throw Failure.write }
            var moved = false
            if let next = picture, video.isReadyForMoreMediaData {
                guard video.append(next) else { throw Failure.write }
                picture = nextFrame()
                if picture == nil { video.markAsFinished() }
                moved = true
            }
            if let audio, written < samples, audio.isReadyForMoreMediaData {
                let count = min(1_024, samples - written)
                guard audio.append(try Self.audio(count: count, at: CMTime(value: Int64(written), timescale: 48_000)))
                else { throw Failure.write }
                written += count
                if written == samples { audio.markAsFinished() }
                moved = true
            }
            if !moved { try await Task.sleep(nanoseconds: 1_000_000) }
        }
        if steady { ending.close(writer) }
        await writer.finishWriting()
        guard writer.status == .completed else { throw Failure.write }
    }

    /// The grey in the middle of each frame a player shows.
    static func shownLevels(_ url: URL) async throws -> [Int] {
        var levels: [Int] = []
        try await decode(url) { _, pixels in
            let base = CVPixelBufferGetBaseAddress(pixels)!.assumingMemoryBound(to: UInt8.self)
            let row = CVPixelBufferGetHeight(pixels) / 2 * CVPixelBufferGetBytesPerRow(pixels)
            levels.append(Int(base[row + CVPixelBufferGetWidth(pixels) / 2 * 4 + 1]))
        }
        return levels
    }

    /// How close two pictures of the same size are, in decibels, over the three
    /// colours. The same picture through a good encoder stays above 30.
    static func psnr(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Double {
        CVPixelBufferLockBaseAddress(a, .readOnly)
        CVPixelBufferLockBaseAddress(b, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(a, .readOnly)
            CVPixelBufferUnlockBaseAddress(b, .readOnly)
        }
        let first = CVPixelBufferGetBaseAddress(a)!.assumingMemoryBound(to: UInt8.self)
        let second = CVPixelBufferGetBaseAddress(b)!.assumingMemoryBound(to: UInt8.self)
        let width = min(CVPixelBufferGetWidth(a), CVPixelBufferGetWidth(b))
        let height = min(CVPixelBufferGetHeight(a), CVPixelBufferGetHeight(b))
        var sum = 0
        for y in 0..<height {
            let rowA = first + y * CVPixelBufferGetBytesPerRow(a)
            let rowB = second + y * CVPixelBufferGetBytesPerRow(b)
            for x in 0..<width * 4 where x % 4 != 3 {
                let difference = Int(rowA[x]) - Int(rowB[x])
                sum += difference * difference
            }
        }
        guard sum > 0 else { return 99 }
        return 10 * log10(255 * 255 / (Double(sum) / Double(width * height * 3)))
    }
}
