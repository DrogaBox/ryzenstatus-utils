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
    /// (`VideoKeyFrameLimit`). There the recorder picks HEVC only when it is
    /// switched on and under `RadeonVideoEncoding`; anything else stays on
    /// H.264, and not even the one frame of `hevcEncodes` is tried.
    ///
    /// `hevcEncodes` gets the seconds that frame may take. Nil is as long as it
    /// needs, for the encoders that take the limit in seconds.
    func settings(canApply: ([String: Any]) -> Bool,
                  hevcEncodes: (_ seconds: Double?) -> Bool,
                  radeonIsOn: () -> Bool = { RadeonVideoEncoding.isOn() },
                  radeonRecovery: () -> [String: Any]? = RadeonVideoEncoding.recovery,
                  for make: (AVVideoCodecType) -> [String: Any]) -> [String: Any]? {
        func wanted(_ codec: AVVideoCodecType) -> [String: Any] {
            var settings = make(codec)
            if softwareOnly { settings[AVVideoEncoderSpecificationKey] = Self.softwareSpecification }
            return settings
        }
        if codec != .h264 {
            let hevc = wanted(.hevc)
            if canApply(hevc) {
                if hevcEncodes(nil) { return hevc }
            } else if codec == .hevc || radeonIsOn() && RadeonVideoEncoding.covers(hevc)
                        && RadeonVideoEncoding.recovers(radeonRecovery()),
                      let inFrames = VideoKeyFrameLimit.inFrames(hevc), canApply(inFrames),
                      hevcEncodes(RadeonVideoEncoding.frameSeconds) {
                return inFrames
            }
        }
        return VideoKeyFrameLimit.accepted(wanted(.h264), canApply: canApply)
    }
}

/// When the recorder may use the HEVC encoder of a Radeon card. It is off
/// until someone turns it on, and off means not a single question about it.
///
/// An HEVC encode of tiny pictures has hung the encoder block of such a card:
/// the driver restarted it over and over and the whole Mac went down with it.
/// So two things have to hold. Something must be there to bring the block back
/// if it stops, and the video must be of the kind the encoder has been run
/// with. H.264 serves every other video.
enum RadeonVideoEncoding {
    /// How long the card may take for the one frame that is tried first.
    static let frameSeconds = 10.0

    static func isOn(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: DefaultsKey.recorderRadeonHEVC)
    }

    /// Whether this Mac has the switch: a Radeon next to a processor that
    /// brings no encoder of its own. Where there is another encoder the
    /// recorder picks HEVC by itself as it always did, and a switch that is
    /// off would say the contrary.
    static let isOffered = isOffered(radeon: FramebufferDDC.isOffered,
                                     processor: ProcessorModel.sysctlString(key: "machdep.cpu.vendor"))

    static func isOffered(radeon: Bool, processor: String) -> Bool {
        radeon && processor == "AuthenticAMD"
    }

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
/// works. It can have a limit on the wait: an encoder whose hardware stopped
/// never answers, and the recording must start all the same.
final class BlankFrameTest: @unchecked Sendable {
    private let lock = NSLock()
    private var stalled = false

    /// With a limit, false too, at once, after an encoder has once run out of
    /// time: it is not asked again for as long as the app runs. The encoder
    /// that did not answer is closed by whoever waits for it, if it ever comes
    /// back.
    func passes(within seconds: Double?, _ open: @escaping @Sendable () -> (any BlankFrameEncoder)?) -> Bool {
        guard let seconds else { return Self.encodes(open) }
        guard !lock.withLock({ stalled }) else { return false }
        let passed = Answer()
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            passed.value = Self.encodes(open)
            done.signal()
        }
        guard done.wait(timeout: .now() + seconds) == .success else {
            lock.withLock { stalled = true }
            return false
        }
        return passed.value
    }

    private static func encodes(_ open: () -> (any BlankFrameEncoder)?) -> Bool {
        guard let encoder = open() else { return false }
        defer { encoder.close() }
        let produced = Answer()
        guard encoder.encode({ produced.value = $0 }), encoder.finish() else { return false }
        return produced.value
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
