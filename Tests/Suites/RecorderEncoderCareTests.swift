// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import AVFoundation
import Foundation

/// How the recorder treats the video engine of a Radeon: when it may ask for
/// HEVC, what it does once the engine has failed, and how often it opens it.
/// No encoder is opened here, not even the processor's: a stand-in answers.
enum RecorderEncoderCareTests {
    static func run(_ suite: TestSuite) {
        engineStates(suite)
        hevcNeedsBoth(suite)
        readAgainAfterTheFrame(suite)
        failedEngine(suite)
        asBeforeWithoutTrouble(suite)
        fewestQuestions(suite)
        forgets(suite)
        keepsOnlyWhatWorked(suite)
        registry(suite)
        everyEncoder(suite)
        texts(suite)
    }

    static let healthy = RadeonVideoEngine(
        recovery: ["State": "on", "Hangs": 0, "Restarts": 0, "SwitchedOff": 0, "Refused": 0],
        power: ["State": "on", "Pauses": 0, "Uneven": 0, "Forced": 0, "Retried": 0, "Refused": 0])

    private static func recovery(_ key: String, _ value: Any?) -> RadeonVideoEngine {
        var engine = healthy
        engine.recovery?[key] = value
        return engine
    }

    private static func power(_ key: String, _ value: Any?) -> RadeonVideoEngine {
        var engine = healthy
        engine.power?[key] = value
        return engine
    }

    /// Every counter that says the engine has failed.
    private static let troubles: [(name: String, engine: RadeonVideoEngine)] =
        ["Hangs", "Restarts", "SwitchedOff", "Refused"].map { ("VCNRecovery \($0)", recovery($0, 1)) }
        + ["Forced", "Retried", "Refused"].map { ("VCNPower \($0)", power($0, 1)) }

    private static func codec(_ settings: [String: Any]?) -> AVVideoCodecType? {
        settings?[AVVideoCodecKey] as? AVVideoCodecType
    }

    private static func onProcessor(_ settings: [String: Any]?) -> Bool {
        (settings?[AVVideoEncoderSpecificationKey] as? NSDictionary)?
            .isEqual(to: RecorderVideoEncoding.softwareSpecification) == true
    }

    private static func screen(_ codec: AVVideoCodecType, _ width: Int = 1920, _ height: Int = 1080,
                               rate: Int = 60) -> [String: Any] {
        RecorderWriter.videoSettings(width: width, height: height, frameRate: rate, codec: codec)
    }

    private static func same(_ a: [String: Any]?, _ b: [String: Any]?) -> Bool {
        (a as NSDictionary?) == (b as NSDictionary?)
    }

    /// A Mac with a Radeon: its HEVC encoder refuses the key frame limit in
    /// seconds, and everything it is asked is written down.
    private final class Radeon {
        var engine = RecorderEncoderCareTests.healthy
        var isOn = true
        var memory: RecorderEncodingMemory?
        /// The times the engine was opened, and those the processor was asked.
        var opened: [String] = []
        var processor: [String] = []
        var takesHEVC = true
        var frameWorks = true
        var processorTakes = true
        var processorFrameWorks = true
        /// What opening the engine does to it.
        var afterFrame: ((Radeon) -> Void)?
        var afterQuestion: ((Radeon, AVVideoCodecType) -> Void)?

        func settings(_ encoding: RecorderVideoEncoding = .automatic, container: AVFileType = .mov,
                      for make: (AVVideoCodecType) -> [String: Any]) -> [String: Any]? {
            opened = []
            processor = []
            return encoding.settings(canApply: { [self] settings in
                let codec = codec(settings) ?? .h264
                if onProcessor(settings) {
                    processor.append(codec.rawValue)
                    return processorTakes
                }
                opened.append(codec.rawValue)
                defer { afterQuestion?(self, codec) }
                let compression = settings[AVVideoCompressionPropertiesKey] as? [String: Any]
                return codec != .hevc || takesHEVC && compression?[AVVideoMaxKeyFrameIntervalDurationKey] == nil
            }, encodes: { [self] codec, _, onProcessor in
                if onProcessor {
                    processor.append("frame")
                    return processorFrameWorks
                }
                opened.append("frame")
                defer { afterFrame?(self) }
                return frameWorks
            }, radeonIsOn: { [self] in isOn }, radeonEngine: { [self] in engine }, memory: memory, container: container,
               for: make)
        }
    }

    // MARK: What the engine says

    private static func engineStates(_ suite: TestSuite) {
        suite.expect(healthy.hevc == .ready && !healthy.hasFailed, "both parts on and idle: HEVC may be used")
        for (name, engine) in [("nothing", RadeonVideoEngine()), ("no VCNPower", .init(recovery: healthy.recovery)),
                               ("no VCNRecovery", .init(power: healthy.power))] {
            suite.expect(engine.hevc == .missing && !engine.hasFailed, "\(name): the extension is missing or old")
        }
        for state in ["on, looking (-vcnpowerlook)", "off: -vcnpoweroff", "waiting for the AMD driver", "", nil] as [String?] {
            suite.expect(power("State", state).hevc == .notActive && !power("State", state).hasFailed,
                         "VCNPower \(state ?? "without a state") does not count as on")
            suite.expect(recovery("State", state).hevc == .notActive, "nor does VCNRecovery")
        }
        for (name, engine) in troubles {
            suite.expect(engine.hevc == .failed && engine.hasFailed, "\(name) says that the engine has failed")
        }
        for engine in [recovery("Hangs", nil), recovery("SwitchedOff", nil), power("Forced", nil), power("Retried", nil),
                       power("Refused", nil), power("Forced", "0")] {
            suite.expect(engine.hevc == .notActive && !engine.hasFailed, "a counter that is not there is not a 0, nor a failure")
        }
        for engine in [power("Pauses", 40), power("Uneven", 3)] {
            suite.expect(engine.hevc == .ready && !engine.hasFailed, "the counters of ordinary work are no failure")
        }
        suite.expect(healthy.standing == power("Pauses", 40).standing && healthy.standing != power("Uneven", 1).standing
                     && healthy.standing != recovery("Hangs", 1).standing && healthy.standing != RadeonVideoEngine().standing,
                     "only what goes up with every video is not news")
    }

    // MARK: HEVC

    private static func hevcNeedsBoth(_ suite: TestSuite) {
        let mac = Radeon()
        suite.expect(codec(mac.settings { screen($0) }) == .hevc, "HEVC on a Radeon that is looked after")
        for (name, engine) in [("no extension", RadeonVideoEngine()), ("one from before VCNPower", .init(recovery: healthy.recovery)),
                               ("VCNPower alone", .init(power: healthy.power)),
                               ("VCNPower on trial", power("State", "on, looking (-vcnpowerlook)")),
                               ("VCNPower off", power("State", "off: -vcnpoweroff")),
                               ("VCNRecovery off", recovery("State", "off: -vcnrecoveroff")),
                               ("a counter missing", power("Forced", nil))] {
            mac.engine = engine
            suite.expect(same(mac.settings { screen($0) }, screen(.h264)) && !mac.opened.contains("frame") && mac.processor.isEmpty,
                         "with \(name) it is the card's H.264, as with the switch off (\(mac.opened))")
            suite.expect(codec(mac.settings(.init(codec: .hevc)) { screen($0) }) == .h264 && !mac.opened.contains("frame"),
                         "with \(name) not even who asks for HEVC gets it from the card")
        }
    }

    private static func readAgainAfterTheFrame(_ suite: TestSuite) {
        for (name, engine) in troubles {
            for works in [true, false] {
                let mac = Radeon()
                mac.frameWorks = works
                mac.afterFrame = { $0.engine = engine }
                let settings = mac.settings { screen($0) }
                suite.expect(codec(settings) == .h264 && onProcessor(settings),
                             "\(name) goes up with the blank frame: the recording leaves the card alone")
                suite.expect(mac.opened.last == "frame", "\(name): the engine is not asked for H.264 either (\(mac.opened))")
            }
        }
        let mac = Radeon()
        mac.afterFrame = { $0.engine = power("State", "off: Apple's AMD driver could not be hooked") }
        suite.expect(same(mac.settings { screen($0) }, screen(.h264)), "a protection that went away with the frame leaves H.264")
        let explicit = Radeon()
        explicit.afterFrame = { $0.engine = power("Forced", 1) }
        suite.expect(onProcessor(explicit.settings(.init(codec: .hevc)) { screen($0) }), "the same for who asks for HEVC")
        for isOn in [true, false] {
            let late = Radeon()
            late.isOn = isOn
            late.takesHEVC = false
            late.afterQuestion = { mac, codec in if codec == .h264 { mac.engine = power("Forced", 1) } }
            suite.expect(onProcessor(late.settings { screen($0) }), "nor does H.264 start on an engine that failed at its own question")
        }
    }

    // MARK: H.264

    private static func failedEngine(_ suite: TestSuite) {
        let videos: [(name: String, encoding: RecorderVideoEncoding, make: (AVVideoCodecType) -> [String: Any])] = [
            ("a recording", .automatic, { screen($0) }),
            ("a small area", .automatic, { screen($0, 320, 180) }),
            ("a saved video", .automatic, {
                RecorderExporter.videoSettings(size: CGSize(width: 1920, height: 1080), frameRate: 60, quality: .high, codec: $0)
            }),
            ("a shared video", .init(codec: .h264), { _ in
                RecorderExporter.sharingVideoSettings(size: CGSize(width: 1280, height: 720), frameRate: 30, bitRate: 500_000)
            }),
            ("one who asks for HEVC", .init(codec: .hevc), { screen($0) }),
        ]
        for (name, engine) in troubles {
            for video in videos {
                for isOn in [true, false] {
                    let mac = Radeon()
                    mac.engine = engine
                    mac.isOn = isOn
                    mac.memory = RecorderEncodingMemory(center: NotificationCenter(), lastWake: { 0 }, graphics: { [] })
                    let settings = mac.settings(video.encoding, for: video.make)
                    var expected = video.make(.h264)
                    expected[AVVideoEncoderSpecificationKey] = RecorderVideoEncoding.softwareSpecification
                    suite.expect(same(settings, expected), "\(name): \(video.name) is H.264 from the processor")
                    suite.expect(mac.opened.isEmpty && mac.processor == ["avc1", "frame"],
                                 "\(name): \(video.name) does not open the card's engine (\(mac.opened))")
                }
            }
        }
        for frame in [true, false] {
            let mac = Radeon()
            mac.engine = recovery("Hangs", 1)
            mac.processorTakes = frame
            mac.processorFrameWorks = false
            suite.expect(mac.settings { screen($0) } == nil && mac.opened.isEmpty,
                         "without an encoder on the processor there is no recording, and the card is not tried")
        }
        suite.expect(SourceText.service("Recorder/ScreenRecorderService.swift").contains("""
                        guard let writer else {
                            self.indicator?.hide()
                            self.indicator = nil
                            RecorderTakeStore.shared.delete(take)
                            QuickToolHUD.show(icon: "record.circle", message: self.strings.recordFailed)
            """), "and the recorder says so as it says that any recording cannot start")
    }

    private static func asBeforeWithoutTrouble(_ suite: TestSuite) {
        for (name, engine) in [("no extension", RadeonVideoEngine()), ("an older one", .init(recovery: healthy.recovery)),
                               ("a healthy engine", healthy), ("an engine at work", power("Pauses", 12)),
                               ("an engine put right in time", power("Uneven", 2))] {
            let mac = Radeon()
            mac.isOn = false
            mac.engine = engine
            suite.expect(same(mac.settings { screen($0) }, screen(.h264)) && mac.opened == ["hvc1", "avc1"] && mac.processor.isEmpty,
                         "\(name), HEVC off: the card's H.264 as it always was (\(mac.opened))")
        }
        let slow = Radeon()
        slow.frameWorks = false
        suite.expect(same(slow.settings { screen($0) }, screen(.h264)) && slow.processor.isEmpty,
                     "a frame that fails without trouble in the engine falls back to the card's H.264")
    }

    // MARK: How often the engine is opened

    private static func fresh(_ change: (Radeon) -> Void = { _ in }) -> Radeon {
        let mac = Radeon()
        mac.memory = RecorderEncodingMemory(center: NotificationCenter(), lastWake: { 0 }, graphics: { [1] })
        change(mac)
        return mac
    }

    private static func fewestQuestions(_ suite: TestSuite) {
        for isOn in [true, false] {
            let mac = fresh { $0.isOn = isOn }
            let name = isOn ? "HEVC" : "H.264"
            let first = mac.settings { screen($0) }
            suite.expect(mac.opened == (isOn ? ["hvc1", "frame"] : ["hvc1", "avc1"]),
                         "\(name): the first recording asks what it cannot know (\(mac.opened))")
            mac.engine.power?["Pauses"] = 7
            for _ in 0..<3 {
                suite.expect(same(mac.settings { screen($0) }, first) && first != nil && mac.opened.isEmpty,
                             "\(name): from the second one on the same is recorded and nothing is asked (\(mac.opened))")
            }
            for (what, make) in [("size", { screen($0, 2560, 1440) }), ("height", { screen($0, 1920, 1200) }),
                                 ("rate", { screen($0, rate: 30) }),
                                 ("quality", { RecorderExporter.videoSettings(size: CGSize(width: 1920, height: 1080), frameRate: 60,
                                                                              quality: .high, codec: $0) })]
                as [(String, (AVVideoCodecType) -> [String: Any])] {
                _ = mac.settings(for: make)
                suite.expect(!mac.opened.isEmpty, "\(name): another \(what) is another question")
                _ = mac.settings(for: make)
                suite.expect(mac.opened.isEmpty, "\(name): once")
            }
            _ = mac.settings(container: .mp4) { screen($0) }
            suite.expect(!mac.opened.isEmpty, "\(name): so is another kind of file")
            _ = mac.settings { screen($0) }
            suite.expect(mac.opened.isEmpty, "\(name): and the first answer is still there")
            mac.isOn.toggle()
            suite.expect(codec(mac.settings { screen($0) }) == (isOn ? .h264 : .hevc) && !mac.opened.isEmpty,
                         "\(name): the switch is obeyed at once")
            suite.expect(codec(mac.settings(.init(codec: .h264)) { screen($0) }) == .h264 && !mac.opened.isEmpty,
                         "\(name): and so is a codec that was asked for")
        }
        let many = fresh()
        for width in 0..<(RecorderEncodingMemory.limit + 1) { _ = many.settings { screen($0, 1920 + 64 * width, 1080, rate: 30) } }
        _ = many.settings { screen($0, 1920 + 64, 1080, rate: 30) }
        suite.expect(many.opened.isEmpty, "it holds \(RecorderEncodingMemory.limit) kinds of video")
        _ = many.settings { screen($0, 1920, 1080, rate: 30) }
        suite.expect(!many.opened.isEmpty, "and lets the oldest go")
    }

    private static func forgets(_ suite: TestSuite) {
        final class Mac { var wake: Int64 = 0; var cards: [UInt64] = [1]; let center = NotificationCenter() }
        let changes: [(name: String, change: (Mac, Radeon) -> Void)] = [
            ("the Mac wakes up", { mac, _ in mac.wake = 5 }),
            ("a display changes", { mac, _ in mac.center.post(name: NSApplication.didChangeScreenParametersNotification, object: nil) }),
            ("the graphics card changes", { mac, _ in mac.cards = [2] }),
            ("a graphics card arrives", { mac, _ in mac.cards = [1, 2] }),
            ("Uneven goes up", { _, radeon in radeon.engine.power?["Uneven"] = 1 }),
            ("the extension says something else", { _, radeon in radeon.engine.recovery?["LastResult"] = "restarted" }),
        ]
        for isOn in [true, false] {
            for (name, change) in changes {
                let mac = Mac()
                let radeon = Radeon()
                radeon.isOn = isOn
                radeon.memory = RecorderEncodingMemory(center: mac.center, lastWake: { mac.wake }, graphics: { mac.cards })
                _ = radeon.settings { screen($0) }
                _ = radeon.settings { screen($0, 2560, 1440) }
                _ = radeon.settings { screen($0) }
                suite.expect(radeon.opened.isEmpty, "known until \(name)")
                change(mac, radeon)
                _ = radeon.settings { screen($0) }
                suite.expect(!radeon.opened.isEmpty, "asked again after \(name)")
                _ = radeon.settings { screen($0, 2560, 1440) }
                suite.expect(!radeon.opened.isEmpty, "for every kind of video")
                _ = radeon.settings { screen($0) }
                suite.expect(radeon.opened.isEmpty, "and known again")
            }
            for (name, engine) in troubles {
                let radeon = fresh { $0.isOn = isOn }
                _ = radeon.settings { screen($0) }
                radeon.engine = engine
                suite.expect(onProcessor(radeon.settings { screen($0) }) && radeon.opened.isEmpty,
                             "\(name): what the engine took before it failed does not count")
            }
        }
        let radeon = fresh()
        _ = radeon.settings { screen($0) }
        radeon.engine = .init(recovery: healthy.recovery)
        suite.expect(same(radeon.settings { screen($0) }, screen(.h264)), "nor does HEVC without the extension")
    }

    private static func keepsOnlyWhatWorked(_ suite: TestSuite) {
        let refused = fresh { $0.frameWorks = false }
        for _ in 0..<2 {
            suite.expect(codec(refused.settings { screen($0) }) == .h264 && refused.opened.contains("frame"),
                         "a frame that did not work is tried again the next time")
        }
        refused.frameWorks = true
        suite.expect(codec(refused.settings { screen($0) }) == .hevc, "and HEVC comes back when it does")
        let neither = fresh { $0.takesHEVC = false }
        for _ in 0..<2 {
            suite.expect(codec(neither.settings { screen($0) }) == .h264 && neither.opened.contains("hvc1"),
                         "HEVC settings that were refused are asked again")
        }
        for change in [{ $0.engine.power?["Uneven"] = 1 }, { $0.engine = power("State", "off") }] as [(Radeon) -> Void] {
            let mac = fresh { $0.afterFrame = change }
            _ = mac.settings { screen($0) }
            mac.afterFrame = nil
            _ = mac.settings { screen($0) }
            suite.expect(!mac.opened.isEmpty, "an answer with a change in the middle is not kept")
            _ = mac.settings { screen($0) }
            suite.expect(mac.opened.isEmpty, "and the next one, without it, is")
        }
        let processor = fresh { $0.engine = recovery("Hangs", 1) }
        _ = processor.settings { screen($0) }
        _ = processor.settings { screen($0) }
        suite.expect(processor.processor == ["avc1", "frame"], "the processor is asked every time: that costs the card nothing")
    }

    // MARK: The rest of the app

    /// The real readers, which only look at the registry.
    private static func registry(_ suite: TestSuite) {
        let memory = RecorderEncodingMemory(center: NotificationCenter())
        suite.expect(memory.moment(healthy) == memory.moment(healthy), "nothing changes from one moment to the next by itself")
        suite.expect(RecorderEncodingMemory.graphicsCards() == RecorderEncodingMemory.graphicsCards()
                     && RecorderEncodingMemory.systemLastWake() == RecorderEncodingMemory.systemLastWake(),
                     "nor do the cards and the last wake")
        suite.expect(RadeonVideoEngine.now().standing == RadeonVideoEngine.now().standing, "nor what the engine says")
    }

    /// Settings that nobody checked, or that reach a card that has failed, can
    /// only come in through a second door.
    private static func everyEncoder(_ suite: TestSuite) {
        let files = FileManager.default.enumerator(at: SourceText.root, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
        func using(_ text: String) -> [String] {
            files.filter { (try? String(contentsOf: $0, encoding: .utf8))?.contains(text) == true }
                .map(\.lastPathComponent).sorted()
        }
        suite.expect(using("canApply(outputSettings:") == ["RecorderVideoEncoding.swift"], "one place asks the writers")
        suite.expect(using("AVAssetWriterInput(mediaType: .video") == ["MediaVideoTargetEncoder.swift", "RecorderExporter.swift",
                                                                       "RecorderWriter.swift"],
                     "and three files write video")
        suite.expect(using(".settings(for: writer") == ["MediaVideoTargetEncoder.swift", "RecorderExporter.swift",
                                                        "RecorderWriter.swift"], "all of which ask there")
        suite.expect(using("VTCompressionSessionCreate(") == ["RecorderWriter.swift"], "the blank frame is the only other encoder")
    }

    private static func texts(_ suite: TestSuite) {
        let english = RecorderHEVCStrings.localized(.enUS)
        for language in AppLanguage.allCases {
            let strings = RecorderHEVCStrings.localized(language)
            let states: [RadeonVideoEngine.HEVC] = [.ready, .missing, .notActive, .failed]
            let captions = states.map(strings.caption(for:))
            suite.expect(captions.first == strings.caption && Set(captions).count == 4 && captions.allSatisfy { $0.contains("H.264") },
                         "\(language.rawValue): each reason has its words, and says what is used")
            suite.expect(strings.missing.contains("GPU") && strings.missing.contains("DMG")
                         && [strings.missing, strings.notActive].allSatisfy { $0.contains("Encoding fix") },
                         "\(language.rawValue): and where to get what is missing")
            suite.expect(language == .enUS || zip(captions, states).allSatisfy { $0 != english.caption(for: $1) },
                         "\(language.rawValue): in its own language")
        }
        let page = SourceText.file("UI/Settings/ScreenRecorderSettings.swift")
        suite.expect(page.contains("Toggle(hevc.toggle, isOn: radeonEngine == .ready ? $radeonHEVC : .constant(false))")
                     && page.contains(".disabled(radeonEngine != .ready)") && page.contains("Text(hevc.caption(for: radeonEngine))"),
                     "the switch is off and dimmed when it cannot be used, with the reason under it")
        suite.expect(page.contains("await Task.detached { RadeonVideoEngine.now().hevc }.value"),
                     "and the page reads it without holding the main thread")
    }
}
