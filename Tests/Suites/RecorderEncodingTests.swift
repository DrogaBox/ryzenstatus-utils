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
        switchedOff(suite)
        radeonSwitch(suite)
        radeonChoice(suite)
        radeonCoverage(suite)
        radeonRecovery(suite)
        blankFrame(suite)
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

    private static func codec(_ settings: [String: Any]?) -> AVVideoCodecType? {
        settings?[AVVideoCodecKey] as? AVVideoCodecType
    }

    /// A Radeon: its HEVC encoder refuses the limit in seconds.
    private static func radeon(_ settings: [String: Any]) -> Bool {
        codec(settings) != .hevc || seconds(settings) == nil
    }

    /// What the driver extension that recovers the encoder publishes when all is well.
    private static let recovering: [String: Any] = [
        "State": "on", "Hangs": 0, "Restarts": 0, "Refused": 0, "SwitchedOff": 0,
    ]

    private static func screen(_ codec: AVVideoCodecType, _ width: Int = 1920, _ height: Int = 1080,
                               rate: Int = 60) -> [String: Any] {
        RecorderWriter.videoSettings(width: width, height: height, frameRate: rate, codec: codec)
    }

    /// The rule of 1.97, word for word, with a note of everything it asks.
    private static func earlier(canApply: ([String: Any]) -> Bool, hevcEncodes: () -> Bool,
                                for make: (AVVideoCodecType) -> [String: Any]) -> [String: Any]? {
        let hevc = make(.hevc)
        let taken = canApply(hevc) ? hevc : nil
        if let taken, hevcEncodes() { return taken }
        return VideoKeyFrameLimit.accepted(make(.h264), canApply: canApply)
    }

    /// Off, a recording and a saved video ask the same questions in the same
    /// order as before and end up with the same settings, on any graphics.
    private static func switchedOff(_ suite: TestSuite) {
        let graphics: [(name: String, canApply: ([String: Any]) -> Bool)] = [
            ("a Radeon", radeon),
            ("Apple silicon or Intel", { _ in true }),
            ("a Mac without HEVC", { codec($0) != .hevc }),
            ("an encoder that counts everything in frames", { seconds($0) == nil }),
            ("a Mac without any encoder", { _ in false }),
        ]
        let videos: [(name: String, make: (AVVideoCodecType) -> [String: Any])] = [
            ("a full screen", { screen($0) }), ("a 4K screen", { screen($0, 3840, 2160) }),
            ("a small area", { recording($0) }), ("a saved video", { saved($0) }),
            ("a saved 4K video", {
                RecorderExporter.videoSettings(size: CGSize(width: 3840, height: 2160), frameRate: 60, quality: .high, codec: $0)
            }),
        ]
        func note(_ settings: [String: Any]) -> String {
            "\(codec(settings)?.rawValue ?? "") \(seconds(settings) ?? 0) \(frames(settings) ?? 0)"
        }
        for graphic in graphics {
            for video in videos {
                for encodes in [true, false] {
                    var before: [String] = [], now: [String] = []
                    let expected = earlier(canApply: { before.append(note($0)); return graphic.canApply($0) },
                                           hevcEncodes: { before.append("frame"); return encodes }, for: video.make)
                    // The switch itself is not given: it is what the app has.
                    let got = RecorderVideoEncoding.automatic.settings(
                        canApply: { now.append(note($0)); return graphic.canApply($0) },
                        hevcEncodes: { now.append($0 == nil ? "frame" : "frame with a limit"); return encodes },
                        radeonRecovery: { now.append("recovery"); return recovering }, for: video.make)
                    let same = expected.map { expected in got.map { ($0 as NSDictionary).isEqual(to: expected) } ?? false }
                        ?? (got == nil)
                    suite.expect(same && now == before,
                                 "off: \(video.name) on \(graphic.name) is what it was in 1.97 (\(now) and \(before))")
                }
            }
        }
    }

    private static func radeonSwitch(_ suite: TestSuite) {
        let key = DefaultsKey.recorderRadeonHEVC
        suite.expect(Defaults.registeredDefaults[key] as? Bool == false, "HEVC on a Radeon is off until someone turns it on")
        suite.expect(!SettingsBackupSupport.exportKeys().contains(key), "and a backup does not turn it on in another Mac")
        let defaults = ScratchDefaults.make("recorder-hevc")
        suite.expect(!RadeonVideoEncoding.isOn(in: defaults), "nothing saved is off")
        defaults.set(true, forKey: key)
        suite.expect(RadeonVideoEncoding.isOn(in: defaults), "the switch turns it on")
        suite.expect(RadeonVideoEncoding.isOffered(radeon: true, processor: "AuthenticAMD")
                     && !RadeonVideoEncoding.isOffered(radeon: false, processor: "AuthenticAMD")
                     && !RadeonVideoEncoding.isOffered(radeon: true, processor: "GenuineIntel")
                     && !RadeonVideoEncoding.isOffered(radeon: true, processor: ""),
                     "the switch is there only where the Radeon is the one encoder")
        func finds(_ query: String, _ language: AppLanguage, _ offered: Bool) -> Bool {
            let state = SettingsSearchState(defaults: .standard, hardware: .init(
                battery: false, notchedDisplay: false, plainDisplay: true, keyboardLight: false,
                bluetoothSleep: false, brightnessOSD: false, radeonHEVC: offered))
            return SettingsDirectory.sections(Strings.localized(language), language: language, superKeySource: .capsLock,
                                              state: state)
                .flatMap(\.items).first { $0.page == .screenshot }?.keywords.contains(query) == true
        }
        for language in AppLanguage.allCases {
            let strings = RecorderHEVCStrings.localized(language)
            suite.expect(strings.toggle.contains("HEVC") && strings.caption.contains("H.264"),
                         "\(language.rawValue): the switch says what it does and what is used otherwise")
            suite.expect(language == .enUS || strings.caption != RecorderHEVCStrings.localized(.enUS).caption,
                         "\(language.rawValue): in its own words")
            suite.expect(finds(strings.toggle, language, true) && !finds(strings.toggle, language, false),
                         "\(language.rawValue): the Settings search finds it where it exists")
        }
    }

    private static func radeonChoice(_ suite: TestSuite) {
        var asked = (encoder: 0, recovery: 0)
        var limit: Double?
        func pick(_ encoding: RecorderVideoEncoding = .automatic, encodes: Bool = true,
                  recovery: [String: Any]? = recovering, canApply: @escaping ([String: Any]) -> Bool = { radeon($0) },
                  for make: (AVVideoCodecType) -> [String: Any]) -> [String: Any]? {
            asked = (0, 0)
            return encoding.settings(canApply: canApply,
                                     hevcEncodes: { asked.encoder += 1; limit = $0; return encodes }, radeonIsOn: { true },
                                     radeonRecovery: { asked.recovery += 1; return recovery }, for: make)
        }
        let recorded = pick { screen($0) }
        suite.expect(codec(recorded) == .hevc && seconds(recorded) == nil && frames(recorded) == 120
                     && asked == (1, 1),
                     "a full screen is recorded in HEVC on a Radeon, with the limit in frames")
        suite.expect(limit == 10, "and the frame that is tried first has ten seconds")
        let exported = pick {
            RecorderExporter.videoSettings(size: CGSize(width: 3840, height: 2160), frameRate: 30, quality: .high, codec: $0)
        }
        suite.expect(codec(exported) == .hevc && seconds(exported) == nil && frames(exported) == 60,
                     "and saved in HEVC too")
        let refused = pick(encodes: false) { screen($0) }
        suite.expect(refused.map { ($0 as NSDictionary).isEqual(to: screen(.h264)) } == true && asked.encoder == 1,
                     "H.264 as it always was when the card refuses the frame")
        for (state, recovery) in [("nothing to recover the encoder", nil),
                                  ("the recovery switched off", ["State": "off: -vcnrecoveroff", "Hangs": 0, "SwitchedOff": 0]),
                                  ("a hang since the Mac started", ["State": "on", "Hangs": 1, "SwitchedOff": 0])]
            as [(String, [String: Any]?)] {
            suite.expect(codec(pick(recovery: recovery) { screen($0) }) == .h264 && asked == (0, 1),
                         "H.264 with \(state), and the HEVC encoder is not touched")
        }
        suite.expect(codec(pick { recording($0) }) == .h264 && asked == (0, 0),
                     "a video the encoder has not been run with is H.264 without a single question")
        suite.expect(codec(pick(canApply: { codec($0) != .hevc }) { screen($0) }) == .h264 && asked.encoder == 0,
                     "a card that takes neither limit gets H.264")
        suite.expect(codec(pick(canApply: { _ in true }) { screen($0) }) == .hevc && asked == (1, 0) && limit == nil,
                     "an encoder that takes seconds is not asked about any recovery")
    }

    private static func radeonCoverage(_ suite: TestSuite) {
        func covers(_ width: Int, _ height: Int, _ rate: Int = 60) -> Bool {
            RadeonVideoEncoding.covers(screen(.hevc, width, height, rate: rate))
        }
        suite.expect(covers(1920, 1080) && covers(2560, 1440) && covers(3840, 2160) && covers(5120, 2880)
                     && covers(3840, 4320, 30) && covers(5120, 2160, 30) && covers(7680, 4320, 25),
                     "the sizes and rates that were run are covered")
        suite.expect(!covers(1920, 1078) && !covers(1856, 1080) && !covers(160, 96, 30) && !covers(256, 144, 30)
                     && !covers(1280, 720, 30),
                     "nothing smaller is")
        suite.expect(!covers(7680, 4320, 30) && !covers(5120, 2882) && !covers(7744, 1080, 30) && !covers(1920, 4322, 30)
                     && !covers(1920, 1080, 144),
                     "nor anything larger or faster")
        suite.expect(!covers(1922, 1080) && !covers(3440, 1440), "nor a width that is not whole blocks")
        suite.expect(!covers(1920, 1080, 0) && !RadeonVideoEncoding.covers([:])
                     && !RadeonVideoEncoding.covers([AVVideoWidthKey: 1920, AVVideoHeightKey: 1080]),
                     "nor settings that do not say what they are")
    }

    private static func radeonRecovery(_ suite: TestSuite) {
        func with(_ key: String, _ value: Any?) -> [String: Any] {
            var changed = recovering
            changed[key] = value
            return changed
        }
        suite.expect(RadeonVideoEncoding.recovers(recovering), "a recovery that is on and idle counts")
        suite.expect(!RadeonVideoEncoding.recovers(nil) && !RadeonVideoEncoding.recovers([:]), "no recovery does not")
        suite.expect(!RadeonVideoEncoding.recovers(with("State", "off: Apple's AMD driver could not be hooked"))
                     && !RadeonVideoEncoding.recovers(with("State", "")) && !RadeonVideoEncoding.recovers(with("State", nil)),
                     "nor one that is not on")
        suite.expect(!RadeonVideoEncoding.recovers(with("Hangs", 1)) && !RadeonVideoEncoding.recovers(with("SwitchedOff", 1))
                     && !RadeonVideoEncoding.recovers(with("Hangs", nil)) && !RadeonVideoEncoding.recovers(with("SwitchedOff", nil)),
                     "nor one that has had a hang, gave the card up, or does not say")
    }

    /// An encoder that does as it is told, in the place of the real one.
    private final class FakeEncoder: BlankFrameEncoder, @unchecked Sendable {
        enum Kind { case works, refusesFrame, failsFrame, silent, failsToFinish, hangs }
        let kind: Kind
        let release = DispatchSemaphore(value: 0)
        let closed = DispatchSemaphore(value: 0)
        init(_ kind: Kind) { self.kind = kind }

        func encode(_ result: @escaping @Sendable (Bool) -> Void) -> Bool {
            if kind == .hangs { release.wait() }
            if kind == .refusesFrame { return false }
            if kind != .silent { result(kind != .failsFrame) }
            return true
        }
        func finish() -> Bool { kind != .failsToFinish }
        func close() { closed.signal() }
    }

    private static func blankFrame(_ suite: TestSuite) {
        func result(_ kind: FakeEncoder.Kind, within seconds: Double?) -> (passes: Bool, closed: Bool) {
            let encoder = FakeEncoder(kind)
            let passes = BlankFrameTest().passes(within: seconds) { encoder }
            return (passes, encoder.closed.wait(timeout: .now()) == .success)
        }
        for limit in [nil, 10.0] {
            suite.expect(result(.works, within: limit) == (true, true), "an encoder that gives the frame back passes, and is closed")
            for kind in [FakeEncoder.Kind.refusesFrame, .failsFrame, .silent, .failsToFinish] {
                suite.expect(result(kind, within: limit) == (false, true), "one that does not (\(kind)) fails, and is closed")
            }
            suite.expect(!BlankFrameTest().passes(within: limit) { nil }, "nor does an encoder that cannot be opened")
        }

        let test = BlankFrameTest()
        let stuck = FakeEncoder(.hangs)
        let started = ProcessInfo.processInfo.systemUptime
        suite.expect(!test.passes(within: 0.05) { stuck } && ProcessInfo.processInfo.systemUptime - started < 5,
                     "an encoder that never answers does not hold the recording up")
        let next = FakeEncoder(.works)
        suite.expect(!test.passes(within: 0.05) { next } && next.closed.wait(timeout: .now()) == .timedOut,
                     "and is not asked again")
        suite.expect(stuck.closed.wait(timeout: .now()) == .timedOut, "it is left alone while it is stuck")
        stuck.release.signal()
        suite.expect(stuck.closed.wait(timeout: .now() + 5) == .success, "and closed when it comes back")
        suite.expect(test.passes(within: nil) { FakeEncoder(.works) }, "an encoder with no limit is asked as usual")
        let slow = FakeEncoder(.hangs)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { slow.release.signal() }
        suite.expect(BlankFrameTest().passes(within: nil) { slow }, "and waited for as long as it takes")
    }

    private static func choice(_ suite: TestSuite) {
        var probes = 0
        func pick(_ encoding: RecorderVideoEncoding = .automatic, encodes: Bool = true,
                  canApply: @escaping ([String: Any]) -> Bool,
                  for make: (AVVideoCodecType) -> [String: Any]) -> [String: Any]? {
            probes = 0
            return encoding.settings(canApply: canApply, hevcEncodes: { _ in probes += 1; return encodes },
                                     radeonIsOn: { true }, radeonRecovery: { recovering }, for: make)
        }
        let chosen = RecorderVideoEncoding(codec: .hevc)
        for (name, make) in [("recording", { recording($0) }), ("saving", { saved($0) })]
            as [(String, (AVVideoCodecType) -> [String: Any])] {
            let automatic = pick(canApply: radeon, for: make)
            suite.expect(automatic.map { ($0 as NSDictionary).isEqual(to: make(.h264)) } == true && probes == 0,
                         "\(name) a small picture on a Radeon stays on H.264, and its HEVC encoder is not even tried")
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
