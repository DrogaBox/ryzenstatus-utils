// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AVFoundation
import AppKit
import CoreMedia
import os.log
import VideoToolbox

/// Writes the master file a recording produces: the pixels exactly as they
/// were on screen, plus one track per sound source. Nothing is composited
/// here and nothing is paced here, so a screen that sits still costs almost
/// nothing and every decision about how the recording finally looks stays
/// open until the editor makes it.
///
/// Everything except `start()` and `finish()` runs on the session's serial
/// writer queue. `finish()` is only called once every source has been stopped
/// and awaited, so no buffer can still be in flight.
final class RecorderWriter {

    private static let preparationQueue = DispatchQueue(label: "com.ryzenstatus.recorder.prepare",
                                                         qos: .userInitiated)
    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "ryzenstatus",
                                    category: "recorder")

    /// Encoder discovery can wait for VideoToolbox. Keep it off the UI thread
    /// and return a fully prepared writer before any capture starts.
    static func prepare(url: URL,
                        pixelSize: CGSize,
                        audioOnly: Bool = false,
                        frameRate: Int,
                        capturesSystemAudio: Bool,
                        capturesMicrophone: Bool,
                        pauseClock: RecorderPauseClock,
                        completion: @escaping (RecorderWriter?) -> Void) {
        preparationQueue.async {
            let writer = RecorderWriter(url: url, pixelSize: pixelSize, audioOnly: audioOnly, frameRate: frameRate,
                                        capturesSystemAudio: capturesSystemAudio,
                                        capturesMicrophone: capturesMicrophone, pauseClock: pauseClock)
            if audioOnly {
                onMainRunLoop { completion(writer) }
            } else {
                DispatchQueue.main.async { completion(writer) }
            }
        }
    }

    /// Audio preparation and every finalization must still reach the main
    /// thread while AppKit is waiting for a deferred termination reply: that
    /// wait may be nested in a main-queue callback, and then the main queue
    /// delivers nothing until it ends.
    static func onMainRunLoop(modes: [RunLoop.Mode] = [.default, .modalPanel],
                              _ work: @escaping () -> Void) {
        RunLoop.main.perform(inModes: modes) { work() }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    /// The modes a video uses: also while a menu is open or a window is being
    /// moved, as the main queue it replaces did.
    static let videoModes: [RunLoop.Mode] = [.common, .modalPanel]

    static func valueOnMainRunLoop<Value>(_ work: @escaping @MainActor () -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            onMainRunLoop(modes: videoModes) {
                nonisolated(unsafe) let value = MainActor.assumeIsolated { work() }
                continuation.resume(returning: value)
            }
        }
    }

    enum AppendOutcome {
        case appended
        case notReady
        case dropped
    }

    private let writer: AVAssetWriter
    /// One source of sound in the file, and how far it has got.
    private final class SoundTrack {
        let input: AVAssetWriterInput
        var interleaver: AVAudioConverter?
        /// The format of everything handed to the input. The input keeps its
        /// first one and plays sound in any other at the wrong speed.
        var format: CMFormatDescription?
        var matcher: AVAudioConverter?
        var end: CMTime = .zero
        /// The end was silence put there for want of sound.
        var endsInSilence = false

        init(_ input: AVAssetWriterInput) { self.input = input }
    }

    private let videoInput: AVAssetWriterInput?
    private let systemAudio: SoundTrack?
    private let microphone: SoundTrack?
    private let pauseClock: RecorderPauseClock
    private let writesM4A: Bool

    private var lastVideoSample: CMSampleBuffer?
    private var lastVideoTime: CMTime = .zero
    private var started = false
    private var failed = false
    private var reportedFailure = false
    private var loggedInvalidAudio = false

    /// Frames actually written, so a recording that produced nothing can be
    /// reported as a failure instead of leaving an unplayable file behind.
    private(set) var videoFrameCount = 0

    private(set) var systemAudioBufferCount = 0
    private(set) var microphoneBufferCount = 0

    var didFail: Bool { failed || loggedInvalidAudio || writer.status == .failed }

    /// Called once, on the writer queue, when the file stops taking media.
    /// Nothing captured after that reaches the disk. Set before `start()`.
    var onFailure: ((RecorderFailure) -> Void)?

    /// Why the file stopped taking media, if it did.
    var failure: RecorderFailure? {
        guard failed || writer.status == .failed else { return nil }
        return Self.isOutOfSpace(writer.error) ? .diskFull : .writerFailed
    }

    /// AVFoundation names a full disk itself or wraps the system's own error.
    static func isOutOfSpace(_ error: Error?) -> Bool {
        var next = error as NSError?
        while let error = next {
            switch error.domain {
            case AVFoundationErrorDomain where error.code == AVError.Code.diskFull.rawValue: return true
            case NSPOSIXErrorDomain where error.code == Int(ENOSPC): return true
            case NSOSStatusErrorDomain where error.code == Int(ENOSPC) || error.code == Int(dskFulErr): return true
            default: next = error.userInfo[NSUnderlyingErrorKey] as? NSError
            }
        }
        return false
    }

    var hasRequiredMedia: Bool {
        if videoInput != nil { return videoFrameCount > 0 }
        return (systemAudio == nil || systemAudioBufferCount > 0)
            && (microphone == nil || microphoneBufferCount > 0)
            && (systemAudio != nil || microphone != nil)
    }

    var hasAnyMedia: Bool {
        if videoInput != nil { return videoFrameCount > 0 }
        return systemAudioBufferCount > 0 || microphoneBufferCount > 0
    }

    var url: URL { writer.outputURL }

    init?(url: URL,
          pixelSize: CGSize,
          audioOnly: Bool = false,
          frameRate: Int,
          capturesSystemAudio: Bool,
          capturesMicrophone: Bool,
          pauseClock: RecorderPauseClock,
          encoding: RecorderVideoEncoding = .automatic) {
        guard !audioOnly || capturesSystemAudio || capturesMicrophone else { return nil }
        let container = RecorderTakeStore.AudioContainer(systemAudio: capturesSystemAudio,
                                                         microphone: capturesMicrophone)
        let writesM4A = audioOnly && container == .m4a
        guard let writer = try? AVAssetWriter(outputURL: url,
                                              fileType: writesM4A ? .m4a : .mov) else { return nil }
        // Fragmented MOV preserves recoverable media if the app is interrupted.
        // Plain M4A uses its standard AAC container metadata and finalization.
        if !writesM4A {
            writer.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 600)
        }

        var videoInput: AVAssetWriterInput?
        if !audioOnly {
            let width = Int(pixelSize.width)
            let height = Int(pixelSize.height)
            guard let resolved = encoding.settings(for: writer, make: {
                Self.videoSettings(width: width, height: height, frameRate: frameRate, codec: $0)
            }) else { return nil }

            let input = AVAssetWriterInput(mediaType: .video, outputSettings: resolved)
            videoInput = input
            input.expectsMediaDataInRealTime = true
            input.metadata = RecorderCaptureRate.trackMetadata(frameRate: frameRate)
            guard writer.canAdd(input) else { return nil }
            writer.add(input)
        }

        var systemAudioInput: AVAssetWriterInput?
        if capturesSystemAudio {
            let input = AVAssetWriterInput(mediaType: .audio,
                                           outputSettings: Self.audioSettings)
            input.expectsMediaDataInRealTime = true
            if !writesM4A { input.metadata = RecorderAudioSource.system.trackMetadata }
            if writer.canAdd(input) {
                writer.add(input)
                systemAudioInput = input
            }
        }

        var microphoneInput: AVAssetWriterInput?
        if capturesMicrophone {
            let input = AVAssetWriterInput(mediaType: .audio,
                                           outputSettings: Self.audioSettings)
            input.expectsMediaDataInRealTime = true
            if !writesM4A { input.metadata = RecorderAudioSource.microphone.trackMetadata }
            if writer.canAdd(input) {
                writer.add(input)
                microphoneInput = input
            }
        }

        if audioOnly {
            guard !capturesSystemAudio || systemAudioInput != nil,
                  !capturesMicrophone || microphoneInput != nil else { return nil }
        }
        self.writer = writer
        self.writesM4A = writesM4A
        self.videoInput = videoInput
        systemAudio = systemAudioInput.map(SoundTrack.init)
        microphone = microphoneInput.map(SoundTrack.init)
        self.pauseClock = pauseClock
    }

    // MARK: - Settings

    /// `canApply` accepts HEVC for sizes the machine's encoder then rejects on
    /// the first frame (-12902 on some Intel Macs for small frames), which
    /// fails the whole file. Encoding one blank frame is the only reliable test.
    static func encodes(_ codec: AVVideoCodecType, width: Int, height: Int, within seconds: Double?,
                        onProcessor: Bool) -> Bool {
        (onProcessor ? processorTest : hardwareTest).passes(within: seconds) {
            EncoderSession(codec: codec, width: width, height: height, onProcessor: onProcessor)
        }
    }

    private static let hardwareTest = BlankFrameTest()
    private static let processorTest = BlankFrameTest()

    private struct EncoderSession: BlankFrameEncoder {
        private let session: VTCompressionSession
        private let frame: CVPixelBuffer

        init?(codec: AVVideoCodecType, width: Int, height: Int, onProcessor: Bool) {
            var frame: CVPixelBuffer?
            guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &frame) == noErr,
                  let frame else { return nil }
            var session: VTCompressionSession?
            guard VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                             codecType: codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
                                             encoderSpecification: onProcessor
                                                 ? RecorderVideoEncoding.softwareSpecification as CFDictionary : nil,
                                             imageBufferAttributes: nil, compressedDataAllocator: nil,
                                             outputCallback: nil, refcon: nil,
                                             compressionSessionOut: &session) == noErr,
                  let session else { return nil }
            self.session = session
            self.frame = frame
        }

        func encode(_ result: @escaping @Sendable (Bool) -> Void) -> Bool {
            VTCompressionSessionEncodeFrame(session, imageBuffer: frame, presentationTimeStamp: .zero,
                                            duration: .invalid, frameProperties: nil,
                                            infoFlagsOut: nil, outputHandler: { status, _, sample in
                result(status == noErr && sample != nil)
            }) == noErr
        }

        func finish() -> Bool {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid) == noErr
        }

        func close() { VTCompressionSessionInvalidate(session) }
    }

    static func videoSettings(width: Int,
                              height: Int,
                              frameRate: Int,
                              codec: AVVideoCodecType) -> [String: Any] {
        let bitRate = RecorderSupport.averageBitRate(width: width,
                                                     height: height,
                                                     fps: frameRate,
                                                     quality: RecorderSupport.takeQuality)
        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: bitRate,
            AVVideoExpectedSourceFrameRateKey: frameRate,
            AVVideoMaxKeyFrameIntervalDurationKey: RecorderSupport.takeQuality.keyframeSeconds,
            // No reordering: screen content gains little from it and the
            // editor scrubs a file without B-frames far more smoothly.
            AVVideoAllowFrameReorderingKey: false,
        ]
        if codec == .h264 {
            compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        }
        return [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: compression,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
        ]
    }

    private static let audioSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVSampleRateKey: 48_000,
        AVNumberOfChannelsKey: 2,
        AVEncoderBitRateKey: 160_000,
    ]

    // MARK: - Writing

    func start() -> Bool {
        guard writer.startWriting() else { return false }
        return true
    }

    func beginSession(at time: CMTime) {
        guard !started, time.isNumeric, pauseClock.begin(at: time.seconds) else { return }
        writer.startSession(atSourceTime: .zero)
        started = true
    }

    @discardableResult
    func append(_ sampleBuffer: CMSampleBuffer,
                kind: RecorderCaptureEngine.Kind) -> AppendOutcome {
        let outcome = write(sampleBuffer, kind: kind)
        reportFailure()
        return outcome
    }

    /// The file can also fail between two samples, and a still and silent
    /// screen brings no next one: the session asks once a second as well.
    func reportFailure() {
        guard !reportedFailure, let failure else { return }
        reportedFailure = true
        Self.log.error("The recording's file failed: \(String(describing: self.writer.error), privacy: .public)")
        onFailure?(failure)
    }

    private func write(_ sampleBuffer: CMSampleBuffer,
                       kind: RecorderCaptureEngine.Kind) -> AppendOutcome {
        guard !failed else { return .dropped }
        let presentation = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard presentation.isValid else { return .dropped }

        guard started else { return .dropped }
        let duration = CMSampleBufferGetDuration(sampleBuffer)
        let seconds = duration.isValid && !duration.isIndefinite ? max(0, duration.seconds) : 0
        guard let mapped = pauseClock.sampleTime(start: presentation.seconds,
                                                 duration: seconds) else { return .dropped }
        let shifted = CMTime(seconds: mapped, preferredTimescale: 600_000_000)

        switch kind {
        case .video:
            // Hold the first captured image over startup latency. Keep the
            // shared origin and every later timestamp so audio stays aligned.
            var videoTime: CMTime = videoFrameCount == 0 ? .zero : shifted
            // A frame can arrive after the still one that stood in for it.
            if videoFrameCount > 0, videoTime <= lastVideoTime {
                videoTime = lastVideoTime + CMTime(value: 1, timescale: 600)
            }
            guard let videoInput else { return .dropped }
            guard videoInput.isReadyForMoreMediaData else { return .notReady }
            guard let retimed = RecorderSampleTiming.retimed(sampleBuffer, to: videoTime)
            else { return .dropped }
            if videoInput.append(retimed) {
                videoFrameCount += 1
                lastVideoSample = sampleBuffer
                lastVideoTime = videoTime
                return .appended
            } else {
                failed = true
                return .dropped
            }
        case .systemAudio:
            let outcome = append(sampleBuffer, kind, to: systemAudio, at: shifted)
            if outcome == .appended { systemAudioBufferCount += 1 }
            return outcome
        case .microphone:
            let outcome = append(sampleBuffer, kind, to: microphone, at: shifted)
            if outcome == .appended { microphoneBufferCount += 1 }
            return outcome
        }
    }

    private func append(_ sampleBuffer: CMSampleBuffer, _ kind: RecorderCaptureEngine.Kind,
                        to track: SoundTrack?, at time: CMTime) -> AppendOutcome {
        guard let track else { return .dropped }
        guard track.input.isReadyForMoreMediaData else { return .notReady }
        // Silence already stands in this place.
        if track.endsInSilence, time < track.end { return .dropped }
        guard let interleaved = Self.interleavedAudioSample(sampleBuffer, converter: &track.interleaver),
              let matched = Self.sample(interleaved, matching: track.format, converter: &track.matcher),
              let placed = audioSample(matched, at: time, after: track.end)
        else {
            reportInvalidAudio(kind)
            return .dropped
        }
        guard track.input.append(placed) else {
            failed = true
            return .dropped
        }
        track.format = CMSampleBufferGetFormatDescription(placed)
        let end = time + CMSampleBufferGetDuration(interleaved)
        // A clock that steps back and forth must not add silence at each step.
        track.end = writesM4A ? end : max(track.end, end)
        track.endsInSilence = false
        return .appended
    }

    // MARK: - Sources that rest

    /// How long a source of sound may stand still before it gets silence, how
    /// long one that never had anything, and how close to now it is brought.
    /// What was captured longer ago than that has arrived: sound that comes
    /// even later would find its place taken.
    static let restBeforeFilling = 5.0
    static let emptyBeforeFilling = 8.0
    static let filledBehindNow = 3.0

    /// How far a picture written again is from the one before, just under the
    /// time between two indexes: one frame for each is enough. The encoder of a
    /// card goes to sleep between frames, and every one of these wakes it for
    /// nothing else. The session looks once a second, so it can be one more.
    static let pictureRestBeforeFilling = 8.0

    /// The file gets its next index only once every track has gone past it. An
    /// app that has not played yet, a microphone that did not start or a still
    /// screen kept the whole recording without one, and it could not be opened
    /// if it was cut off. The session calls this once a second: a resting
    /// picture is written again and a resting source of sound gets silence.
    func fillRestingTracks(at wallClock: Double) {
        guard started, !failed, !writesM4A, writer.status == .writing else { return }
        let now = pauseClock.elapsed(at: wallClock)
        let end = CMTime(seconds: now - Self.filledBehindNow, preferredTimescale: 600_000_000)
        if let videoInput, let lastVideoSample, (end - lastVideoTime).seconds >= Self.pictureRestBeforeFilling,
           videoInput.isReadyForMoreMediaData, let again = RecorderSampleTiming.retimed(lastVideoSample, to: end) {
            if videoInput.append(again) { lastVideoTime = end } else { failed = true }
        }
        for track in [systemAudio, microphone].compactMap({ $0 }) where !failed {
            let rest = track.format == nil ? Self.emptyBeforeFilling : Self.restBeforeFilling
            guard now - track.end.seconds >= rest, track.input.isReadyForMoreMediaData,
                  let format = track.format ?? Self.silenceFormat,
                  let silence = Self.silence(from: track.end, to: end, format: format, before: nil) else { continue }
            guard track.input.append(silence) else { failed = true; return }
            track.format = format
            track.end = end
            track.endsInSilence = true
        }
    }

    /// What the tap and the stream deliver on most Macs.
    private static let silenceFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                                     channels: 2, interleaved: true)?.formatDescription

    /// Interleaved sound in the format its track started with.
    static func sample(_ sample: CMSampleBuffer, matching format: CMFormatDescription?,
                       converter: inout AVAudioConverter?) -> CMSampleBuffer? {
        guard let format, let own = CMSampleBufferGetFormatDescription(sample),
              !CMFormatDescriptionEqual(own, otherFormatDescription: format) else { return sample }
        guard let source = pcmFormat(own), let target = pcmFormat(format),
              let count = AVAudioFrameCount(exactly: CMSampleBufferGetNumSamples(sample)), count > 0,
              let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: count) else { return nil }
        if converter?.inputFormat != source || converter?.outputFormat != target {
            converter = AVAudioConverter(from: source, to: target)
            // Every buffer gives all it can at once, none is held for the next.
            converter?.primeMethod = .none
            if source.channelCount == 1 {
                converter?.channelMap = Array(repeating: 0, count: Int(target.channelCount))
            } else if source.channelCount > target.channelCount {
                converter?.downmix = true
            }
        }
        let capacity = (Double(count) * target.sampleRate / source.sampleRate).rounded(.up) + 64
        guard let converter, let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(capacity))
        else { return nil }
        input.frameLength = count
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(count),
            into: input.mutableAudioBufferList) == noErr else { return nil }
        var given = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            guard !given else { state.pointee = .noDataNow; return nil }
            given = true
            state.pointee = .haveData
            return input
        }
        guard status != .error, output.frameLength > 0 else { return nil }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(target.sampleRate)),
            presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(sample), decodeTimeStamp: .invalid)
        var result: CMSampleBuffer?
        guard CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false,
            makeDataReadyCallback: nil, refcon: nil, formatDescription: format,
            sampleCount: Int(output.frameLength), sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &result) == noErr,
            let result,
            CMSampleBufferSetDataBufferFromAudioBufferList(result, blockBufferAllocator: kCFAllocatorDefault,
                blockBufferMemoryAllocator: kCFAllocatorDefault, flags: 0, bufferList: output.audioBufferList) == noErr,
            CMSampleBufferSetDataReady(result) == noErr else { return nil }
        return result
    }

    /// A gap in the sound of a movie counts from here. Anything shorter is the
    /// jitter of the capture's clock.
    static let shortestGap = CMTime(value: 50, timescale: 1_000)

    /// AVFoundation joins AAC samples across timestamp gaps, in a movie from
    /// the first sample on and in an M4A from the start of the file. Supply
    /// the missing frames explicitly. The pause clock has already removed
    /// paused time before this method runs.
    private func audioSample(_ sample: CMSampleBuffer, at time: CMTime, after end: CMTime) -> CMSampleBuffer? {
        guard writesM4A ? time > end : end > .zero && time - end > Self.shortestGap,
              let format = CMSampleBufferGetFormatDescription(sample) else {
            return RecorderSampleTiming.retimed(sample, to: time)
        }
        return Self.silence(from: end, to: time, format: format, before: sample)
    }

    /// Silence from `start` to `time`, in one buffer with the sound that
    /// follows it.
    private static func silence(from start: CMTime, to time: CMTime, format: CMFormatDescription,
                                before sample: CMSampleBuffer?) -> CMSampleBuffer? {
        guard let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              let sampleRate = CMTimeScale(exactly: asbd.mSampleRate), sampleRate > 0 else { return nil }
        let gap = CMTimeConvertScale(time - start, timescale: sampleRate, method: .roundTowardZero)
        guard gap.value > 0 else { return sample.flatMap { RecorderSampleTiming.retimed($0, to: time) } }
        let source = sample.flatMap(CMSampleBufferGetDataBuffer)
        guard sample == nil || source != nil, let frames = Int(exactly: gap.value) else { return nil }
        let bytesPerFrame = Int(asbd.mBytesPerFrame)
        let sampleCount = sample.map(CMSampleBufferGetNumSamples) ?? 0
        let (sourceBytes, sourceOverflow) = sampleCount.multipliedReportingOverflow(by: bytesPerFrame)
        let (frameCount, countOverflow) = frames.addingReportingOverflow(sampleCount)
        guard !sourceOverflow, !countOverflow, sourceBytes == source.map(CMBlockBufferGetDataLength) ?? 0
        else { return nil }

        // Reuse a one-second zero block across the prefix so a late source
        // does not require a separate allocation for every silent frame.
        let (silenceBytes, silenceOverflow) = min(frames, Int(sampleRate)).multipliedReportingOverflow(by: bytesPerFrame)
        guard !silenceOverflow, silenceBytes > 0 else { return nil }
        var silence: CMBlockBuffer?
        var joined: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault,
            memoryBlock: nil, blockLength: silenceBytes, blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil, offsetToData: 0, dataLength: silenceBytes, flags: 0,
            blockBufferOut: &silence) == noErr, let silence,
            CMBlockBufferFillDataBytes(with: 0, blockBuffer: silence,
                offsetIntoDestination: 0, dataLength: silenceBytes) == noErr,
            CMBlockBufferCreateEmpty(allocator: kCFAllocatorDefault, capacity: 0,
                flags: 0, blockBufferOut: &joined) == noErr, let joined else { return nil }

        var remaining = frames
        while remaining > 0 {
            let count = min(remaining, Int(sampleRate))
            guard CMBlockBufferAppendBufferReference(joined, targetBBuf: silence,
                offsetToData: 0, dataLength: count * bytesPerFrame, flags: 0) == noErr else { return nil }
            remaining -= count
        }
        if let source {
            guard CMBlockBufferAppendBufferReference(joined, targetBBuf: source,
                offsetToData: 0, dataLength: sourceBytes, flags: 0) == noErr else { return nil }
        }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: sampleRate),
            presentationTimeStamp: time - gap, decodeTimeStamp: .invalid)
        var frameSize = bytesPerFrame
        var result: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: joined,
            formatDescription: format, sampleCount: frameCount, sampleTimingEntryCount: 1,
            sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &frameSize,
            sampleBufferOut: &result) == noErr else { return nil }
        return result
    }

    private func reportInvalidAudio(_ kind: RecorderCaptureEngine.Kind) {
        guard !loggedInvalidAudio else { return }
        loggedInvalidAudio = true
        Self.log.error("Dropping invalid or unsupported recorder audio from \(String(describing: kind), privacy: .public)")
    }

    /// Some devices omit speaker labels for their discrete input channels.
    /// AVAudioFormat requires a layout above stereo; preserve their order.
    private static func pcmFormat(_ description: CMFormatDescription) -> AVAudioFormat? {
        guard var asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee else { return nil }
        let layout = CMAudioFormatDescriptionGetChannelLayout(description, sizeOut: nil)
            .map { AVAudioChannelLayout(layout: $0) }
            ?? AVAudioChannelLayout(layoutTag: asbd.mChannelsPerFrame == 1
                ? kAudioChannelLayoutTag_Mono
                : asbd.mChannelsPerFrame == 2 ? kAudioChannelLayoutTag_Stereo
                    : kAudioChannelLayoutTag_DiscreteInOrder | asbd.mChannelsPerFrame)
        guard let layout else { return nil }
        return AVAudioFormat(streamDescription: &asbd, channelLayout: layout)
    }

    /// Give the encoder consistent Float32 PCM, including integer and mono
    /// inputs. Preserve the device's timing, sample rate and channel layout.
    static func interleavedAudioSample(_ sample: CMSampleBuffer,
                                       converter: inout AVAudioConverter?) -> CMSampleBuffer? {
        let sampleCount = CMSampleBufferGetNumSamples(sample)
        guard CMSampleBufferDataIsReady(sample),
              let description = CMSampleBufferGetFormatDescription(sample),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM,
              asbd.mSampleRate.isFinite, asbd.mSampleRate > 0,
              asbd.mChannelsPerFrame > 0, asbd.mBytesPerFrame > 0,
              let count = AVAudioFrameCount(exactly: sampleCount), count > 0,
              let frameCount = Int32(exactly: sampleCount) else { return nil }
        let (byteCount, overflow) = count.multipliedReportingOverflow(by: asbd.mBytesPerFrame)
        guard !overflow else { return nil }
        let planar = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        // A CMBlockBuffer may include alignment padding between channels.
        // Check the actual audio buffers, not the allocation's total length.
        let valid = try? sample.withAudioBufferList(blockBufferMemoryAllocator: nil, flags: []) { list, _ in
            list.count == (planar ? Int(asbd.mChannelsPerFrame) : 1)
                && list.allSatisfy {
                    $0.mNumberChannels == (planar ? 1 : asbd.mChannelsPerFrame)
                        && $0.mData != nil && $0.mDataByteSize == byteCount
                }
        }
        guard valid == true else { return nil }
        guard let sourceFormat = pcmFormat(description), let sourceLayout = sourceFormat.channelLayout
        else { return nil }
        if sourceFormat.commonFormat == .pcmFormatFloat32, !planar { return sample }
        if converter?.inputFormat != sourceFormat {
            let outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                sampleRate: asbd.mSampleRate, interleaved: true, channelLayout: sourceLayout)
            converter = AVAudioConverter(from: sourceFormat, to: outputFormat)
        }
        guard let converter,
              let input = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: count),
              let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: count)
        else { return nil }
        input.frameLength = count
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: frameCount,
            into: input.mutableAudioBufferList) == noErr else { return nil }
        do { try converter.convert(to: output, from: input) }
        catch { return nil }
        guard output.frameLength == count else { return nil }

        var timingCount = 0
        guard CMSampleBufferGetSampleTimingInfoArray(sample, entryCount: 0,
            arrayToFill: nil, entriesNeededOut: &timingCount) == noErr, timingCount > 0 else { return nil }
        var timing = Array(repeating: CMSampleTimingInfo(), count: timingCount)
        guard CMSampleBufferGetSampleTimingInfoArray(sample, entryCount: timingCount,
            arrayToFill: &timing, entriesNeededOut: nil) == noErr else { return nil }
        var result: CMSampleBuffer?
        guard CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false,
            makeDataReadyCallback: nil, refcon: nil, formatDescription: output.format.formatDescription,
            sampleCount: Int(output.frameLength), sampleTimingEntryCount: timingCount, sampleTimingArray: &timing,
            sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &result) == noErr,
            let result,
            CMSampleBufferSetDataBufferFromAudioBufferList(result, blockBufferAllocator: kCFAllocatorDefault,
                blockBufferMemoryAllocator: kCFAllocatorDefault, flags: 0, bufferList: output.audioBufferList) == noErr,
            CMSampleBufferSetDataReady(result) == noErr else { return nil }
        return result
    }

    /// How long the encoder may take to accept the frame that closes the file.
    static let finalFrameWait: Duration = .milliseconds(250)

    /// Closes the file. The last frame is written once more at the moment the
    /// person pressed stop, otherwise a recording that ended on a still screen
    /// would be as short as its last change instead of as long as it felt.
    ///
    /// `appendFinalFrame` is how that frame is handed over; a test takes its
    /// place to act as an encoder that is busy.
    func finish(at wallClockEnd: CMTime,
                appendFinalFrame: (AVAssetWriterInput, CMSampleBuffer) -> AppendOutcome = {
                    guard $0.isReadyForMoreMediaData else { return .notReady }
                    return $0.append($1) ? .appended : .dropped
                }) async -> Bool {
        guard writer.status == .writing else { return false }
        guard started, hasAnyMedia else {
            writer.cancelWriting()
            return false
        }
        guard !failed else {
            // A refused sample can come before the writer's own failure.
            // Cancelling would delete everything recorded until then.
            lastVideoSample = nil
            for input in [videoInput, systemAudio?.input, microphone?.input] { input?.markAsFinished() }
            if writer.status == .writing { await writer.finishWriting() }
            return false
        }
        // Every source has stopped. With the sound closed, the writer takes
        // the rest of the picture without waiting for more of it.
        systemAudio?.input.markAsFinished()
        microphone?.input.markAsFinished()
        if let lastVideoSample, let videoInput {
            self.lastVideoSample = nil
            let end = CMTime(
                seconds: pauseClock.elapsed(at: wallClockEnd.seconds),
                preferredTimescale: 600_000_000)
            if end > lastVideoTime, let tail = RecorderSampleTiming.retimed(lastVideoSample, to: end) {
                // The encoder can still be busy with the last burst. It gets a
                // moment, and the frames it already has are kept either way.
                // Only a full queue is worth another try: a refusal is final.
                let deadline = ContinuousClock.now + Self.finalFrameWait
                while writer.status == .writing, ContinuousClock.now < deadline {
                    if appendFinalFrame(videoInput, tail) != .notReady { break }
                    do { try await Task.sleep(for: .milliseconds(5)) } catch { break }
                }
            }
            guard writer.status == .writing else { return false }
            writer.endSession(atSourceTime: end)
        }
        videoInput?.markAsFinished()
        guard writer.status == .writing else { return false }
        await writer.finishWriting()
        return writer.status == .completed
    }

    func cancel() {
        lastVideoSample = nil
        guard writer.status == .writing else { return }
        writer.cancelWriting()
    }
}
