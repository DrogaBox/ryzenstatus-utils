// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AVFoundation
import IOKit
import VideoToolbox

/// What a recording or a saved video is encoded with.
struct RecorderVideoEncoding {
    /// The codec the person chose. Nil leaves it to the recorder.
    var codec: AVVideoCodecType?
    /// Leaves the graphics card alone and encodes on the processor.
    var softwareOnly = false

    static let automatic = RecorderVideoEncoding()

    static let softwareSpecification: [String: Any] = [
        kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: false,
    ]

    /// The settings of `make` that the writer takes: HEVC, or H.264 where the
    /// recorder does not pick HEVC by itself or this Mac cannot encode it.
    ///
    /// The encoder of Radeon cards refuses the key frame limit in seconds,
    /// which is how it is told apart, and takes it in frames
    /// (`VideoKeyFrameLimit`). There the recorder picks HEVC by itself only
    /// under `RadeonVideoEncoding`; anything else stays on H.264, and not even
    /// the one frame of `hevcEncodes` is tried.
    func settings(canApply: ([String: Any]) -> Bool,
                  hevcEncodes: () -> Bool,
                  radeonRecovery: () -> [String: Any]? = RadeonVideoEncoding.recovery,
                  for make: (AVVideoCodecType) -> [String: Any]) -> [String: Any]? {
        func wanted(_ codec: AVVideoCodecType) -> [String: Any] {
            var settings = make(codec)
            if softwareOnly { settings[AVVideoEncoderSpecificationKey] = Self.softwareSpecification }
            return settings
        }
        if codec != .h264 {
            let hevc = wanted(.hevc)
            let taken: [String: Any]?
            if canApply(hevc) {
                taken = hevc
            } else if codec == .hevc
                        || RadeonVideoEncoding.covers(hevc) && RadeonVideoEncoding.recovers(radeonRecovery()) {
                taken = VideoKeyFrameLimit.accepted(hevc, canApply: canApply)
            } else {
                taken = nil
            }
            if let taken, hevcEncodes() { return taken }
        }
        return VideoKeyFrameLimit.accepted(wanted(.h264), canApply: canApply)
    }
}

/// When the recorder may use the HEVC encoder of a Radeon card without being
/// asked to.
///
/// An HEVC encode of tiny pictures has hung the encoder block of such a card:
/// the driver restarted it over and over and the whole Mac went down with it.
/// So two things have to hold. Something must be there to bring the block back
/// if it stops, and the video must be of the kind the encoder has been run
/// with. H.264 serves every other video.
enum RadeonVideoEncoding {
    /// Sizes and rates between the smallest and the largest that the encoder
    /// has kept up with, all of them whole 64-pixel blocks wide.
    static func covers(_ settings: [String: Any]) -> Bool {
        guard let width = settings[AVVideoWidthKey] as? Int, let height = settings[AVVideoHeightKey] as? Int,
              let compression = settings[AVVideoCompressionPropertiesKey] as? [String: Any],
              let rate = (compression[AVVideoExpectedSourceFrameRateKey] as? NSNumber)?.doubleValue
        else { return false }
        return (1920...7680).contains(width) && (1080...4320).contains(height) && width % 64 == 0
            && rate > 0 && rate <= 60
            && Double(width * height) * rate <= Double(5120 * 2880 * 60)
    }

    /// Whether the driver extension that brings a stopped encoder back is in
    /// charge and has had nothing to do since the Mac started. A card that has
    /// hung once is left in peace until the next start.
    static func recovers(_ recovery: [String: Any]?) -> Bool {
        guard let recovery, recovery["State"] as? String == "on" else { return false }
        return ["Hangs", "SwitchedOff"].allSatisfy { (recovery[$0] as? NSNumber)?.intValue == 0 }
    }

    /// What that extension says of itself, or nil on a Mac without it. One
    /// read of one property, asked for when a video is about to be encoded.
    static func recovery() -> [String: Any]? {
        let entry = IORegistryEntryFromPath(kIOMainPortDefault, "IOService:/IOResources")
        guard entry != MACH_PORT_NULL else { return nil }
        defer { IOObjectRelease(entry) }
        return IORegistryEntryCreateCFProperty(entry, "VCNRecovery" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? [String: Any]
    }
}

/// An encoder about to be asked for one blank frame.
protocol BlankFrameEncoder {
    /// Hands the frame over. `result` hears whether it came out encoded.
    func encode(_ result: @escaping @Sendable (Bool) -> Void) -> Bool
    /// Waits until the encoder is done with it.
    func finish() -> Bool
    func close()
}

/// One blank frame through an encoder, which is the only way to know that it
/// works, with a limit on the wait: an encoder whose hardware stopped never
/// answers, and the recording must start all the same.
final class BlankFrameTest: @unchecked Sendable {
    private let lock = NSLock()
    private let seconds: Double
    private var stalled = false

    init(seconds: Double = 10) { self.seconds = seconds }

    /// False too, at once, after an encoder has once run out of time: it is
    /// not asked again for as long as the app runs. The encoder that did not
    /// answer is closed by whoever waits for it, if it ever comes back.
    func passes(_ open: @escaping @Sendable () -> (any BlankFrameEncoder)?) -> Bool {
        guard !lock.withLock({ stalled }) else { return false }
        let produced = Answer()
        let passed = Answer()
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            defer { done.signal() }
            guard let encoder = open() else { return }
            defer { encoder.close() }
            guard encoder.encode({ produced.value = $0 }), encoder.finish() else { return }
            passed.value = produced.value
        }
        guard done.wait(timeout: .now() + seconds) == .success else {
            lock.withLock { stalled = true }
            return false
        }
        return passed.value
    }

    private final class Answer: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = false
        var value: Bool {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }
}
