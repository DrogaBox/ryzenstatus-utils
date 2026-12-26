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
    /// switched on, under `RadeonVideoEncoding` and with the card's engine
    /// looked after (`RadeonVideoEngine`); anything else stays on H.264, and
    /// not even the one frame of `encodes` is tried. An engine that has failed
    /// since the Mac started gets no work at all: H.264 then comes from the
    /// processor, or there are no settings.
    ///
    /// Every `canApply` opens the encoder, and so does the frame, which on a
    /// Radeon turns the whole engine on and off again. Both stay the first
    /// time: settings that the encoder refuses raise an exception when the
    /// input is made, and only the frame tells that the size works. What was
    /// taken is kept in `memory`, and the next video of the same kind asks
    /// nothing.
    ///
    /// `encodes` gets the codec, the seconds its frame may take and whether the
    /// processor encodes it. Nil seconds are as long as it needs, for the
    /// encoders that take the limit in seconds.
    func settings(canApply: ([String: Any]) -> Bool,
                  encodes: (_ codec: AVVideoCodecType, _ seconds: Double?, _ onProcessor: Bool) -> Bool,
                  radeonIsOn: () -> Bool = { RadeonVideoEncoding.isOffered && RadeonVideoEncoding.isOn() },
                  radeonEngine: () -> RadeonVideoEngine = RadeonVideoEngine.now,
                  memory: RecorderEncodingMemory? = nil,
                  container: AVFileType = .mov,
                  for make: (AVVideoCodecType) -> [String: Any]) -> [String: Any]? {
        guard !softwareOnly else {
            let hevc = codec == .h264 ? nil : self.hevc(Self.onProcessor(make(.hevc)), canApply: canApply,
                                                        encodes: { encodes(.hevc, $0, true) },
                                                        radeonIsAsked: false, takesFrames: codec == .hevc)
            return hevc?.settings ?? VideoKeyFrameLimit.accepted(Self.onProcessor(make(.h264)), canApply: canApply)
        }
        func fromProcessor() -> [String: Any]? {
            guard let settings = VideoKeyFrameLimit.accepted(Self.onProcessor(make(.h264)), canApply: canApply),
                  encodes(.h264, nil, true) else { return nil }
            return settings
        }

        var engine = radeonEngine()
        guard !engine.hasFailed else { return fromProcessor() }
        let radeon = codec != .h264 && radeonIsOn()
        let question = RecorderEncodingMemory.Question(container: container, codec: codec, radeonHEVC: radeon,
                                                       hevc: make(.hevc), h264: make(.h264))
        let moment = memory?.moment(engine)
        if let memory, let moment, let known = memory.answer(to: question, at: moment) { return known }

        var taken: [String: Any]?
        var hevcFell = false
        if codec != .h264 {
            let settings = make(.hevc)
            let answer = hevc(settings, canApply: canApply, encodes: { encodes(.hevc, $0, false) },
                              radeonIsAsked: codec == nil && radeon && engine.hevc == .ready
                                  && RadeonVideoEncoding.covers(settings),
                              takesFrames: codec == .hevc && engine.hevc == .ready)
            // Those questions went through the engine: it is looked at again
            // before anything else does, the recording first of all.
            engine = radeonEngine()
            guard !engine.hasFailed else { return fromProcessor() }
            hevcFell = answer.fell
            if !answer.onRadeon || engine.hevc == .ready { taken = answer.settings }
        }
        if taken == nil {
            taken = VideoKeyFrameLimit.accepted(make(.h264), canApply: canApply)
            engine = radeonEngine()
            guard !engine.hasFailed else { return fromProcessor() }
        }
        // Only what worked is kept, and only when nothing changed meanwhile.
        if let memory, let moment, let taken, !hevcFell {
            memory.keep(taken, for: question, asked: moment, now: memory.moment(engine))
        }
        return taken
    }

    /// The same for a file that `writer` is about to write.
    func settings(for writer: AVAssetWriter,
                  make: (AVVideoCodecType) -> [String: Any]) -> [String: Any]? {
        settings(canApply: {
            writer.canApply(outputSettings: $0, forMediaType: .video)
        }, encodes: { codec, seconds, onProcessor in
            let settings = make(codec)
            guard let width = settings[AVVideoWidthKey] as? Int,
                  let height = settings[AVVideoHeightKey] as? Int else { return false }
            return RecorderWriter.encodes(codec, width: width, height: height, within: seconds, onProcessor: onProcessor)
        }, memory: .shared, container: writer.outputFileType, for: make)
    }

    private static func onProcessor(_ settings: [String: Any]) -> [String: Any] {
        var settings = settings
        settings[AVVideoEncoderSpecificationKey] = softwareSpecification
        return settings
    }

    /// The HEVC settings that work, if any. `fell` when HEVC was meant to be
    /// used and did not work, which another try may change.
    private func hevc(_ settings: [String: Any], canApply: ([String: Any]) -> Bool, encodes: (Double?) -> Bool,
                      radeonIsAsked: Bool, takesFrames: Bool)
        -> (settings: [String: Any]?, onRadeon: Bool, fell: Bool) {
        // The encoder is the Radeon's: whether it takes seconds is known, and
        // asking would open it once more for nothing.
        if radeonIsAsked, let inFrames = VideoKeyFrameLimit.inFrames(settings), canApply(inFrames) {
            return encodes(RadeonVideoEncoding.frameSeconds) ? (inFrames, true, false) : (nil, true, true)
        }
        if canApply(settings) { return encodes(nil) ? (settings, false, false) : (nil, false, true) }
        if takesFrames, let inFrames = VideoKeyFrameLimit.inFrames(settings), canApply(inFrames),
           encodes(RadeonVideoEncoding.frameSeconds) {
            return (inFrames, true, false)
        }
        return (nil, false, radeonIsAsked || takesFrames)
    }
}

/// When the recorder may use the HEVC encoder of a Radeon card. It is off
/// until someone turns it on, and off means not a single question about it.
///
/// An HEVC encode of tiny pictures has hung the encoder block of such a card:
/// the driver restarted it over and over and the whole Mac went down with it.
/// So two things have to hold. The block must be looked after
/// (`RadeonVideoEngine`), and the video must be of the kind the encoder has
/// been run with. H.264 serves every other video.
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
}

/// What the driver extension of the GPU package says about the video engine of
/// a Radeon, which encodes H.264 and HEVC alike.
///
/// It publishes two things. `VCNRecovery` brings an engine that hung back, and
/// `VCNPower`, since 1.5.8, keeps Apple's driver from handing work to an engine
/// that is not listening, which is how the encoder hung in December 2026. Both
/// count what went wrong since the Mac started.
struct RadeonVideoEngine {
    var recovery: [String: Any]?
    var power: [String: Any]?

    enum HEVC: Equatable, Sendable {
        case ready
        /// No extension, or one from before `VCNPower`.
        case missing
        /// It is there and is not doing its work, or it is on trial.
        case notActive
        case failed
    }

    private static let recoveryTroubles = ["Hangs", "SwitchedOff"]
    private static let powerTroubles = ["Forced", "Retried", "Refused"]

    /// Whether HEVC may use the engine: both parts in charge, with nothing to
    /// do since the Mac started. `VCNPower` also has a trial mode, whose state
    /// begins the same way and leaves part of the fault in.
    var hevc: HEVC {
        guard !hasFailed else { return .failed }
        guard let recovery, let power else { return .missing }
        guard recovery["State"] as? String == "on", power["State"] as? String == "on",
              Self.recoveryTroubles.allSatisfy({ Self.count($0, in: recovery) == 0 }),
              Self.powerTroubles.allSatisfy({ Self.count($0, in: power) == 0 }) else { return .notActive }
        return .ready
    }

    /// Whether the engine has let someone down since the Mac started. Such an
    /// engine is left in peace until the next start. `Pauses` goes up with
    /// every video, and `Uneven` counts what was put right before it could do
    /// any harm: neither is a failure.
    var hasFailed: Bool {
        (Self.recoveryTroubles + ["Restarts", "Refused"]).contains { (Self.count($0, in: recovery) ?? 0) != 0 }
            || Self.powerTroubles.contains { (Self.count($0, in: power) ?? 0) != 0 }
    }

    /// All that both say, without what goes up with every video.
    var standing: NSDictionary {
        var power = power
        power?["Pauses"] = nil
        return ["recovery": recovery ?? [:], "power": power ?? [:]] as NSDictionary
    }

    private static func count(_ key: String, in properties: [String: Any]?) -> Int64? {
        (properties?[key] as? NSNumber)?.int64Value
    }

    /// Two reads of the registry, asked for when a video is about to be
    /// encoded. Nothing of it reaches the card.
    static func now() -> RadeonVideoEngine {
        let entry = IORegistryEntryFromPath(kIOMainPortDefault, "IOService:/IOResources")
        guard entry != MACH_PORT_NULL else { return RadeonVideoEngine() }
        defer { IOObjectRelease(entry) }
        func read(_ name: String) -> [String: Any]? {
            IORegistryEntryCreateCFProperty(entry, name as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? [String: Any]
        }
        return RadeonVideoEngine(recovery: read("VCNRecovery"), power: read("VCNPower"))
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
