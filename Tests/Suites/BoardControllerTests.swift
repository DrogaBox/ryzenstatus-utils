// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// The sensors of the motherboard's embedded controller (selector 108): what
/// is read out of the kext's answer, when it is asked, and what is shown.
enum BoardControllerTests {
    static func run(_ suite: TestSuite) {
        recordedAnswer(suite)
        shortAndLong(suite)
        strangeRecords(suite)
        states(suite)
        rows(suite)
        strings(suite)
        menuBar(suite)
        kextSource(suite)
        MainActor.assumeIsolated {
            cadence(suite)
            sharing(suite)
            finalAnswers(suite)
            missedAnswers(suite)
            displaysAndSession(suite)
            probe(suite)
        }
    }

    // MARK: - Fixtures

    /// One record as the kext packs it.
    private static func record(_ name: String, _ value: Int32, unit: UInt32, status: UInt32 = 1,
                               age: UInt32 = 500) -> [UInt8] {
        var bytes = Array(name.utf8.prefix(16))
        bytes += [UInt8](repeating: 0, count: 16 - bytes.count)
        for word in [UInt32(bitPattern: value), unit, status, age] {
            bytes += (0..<4).map { UInt8(truncatingIfNeeded: word >> (8 * $0)) }
        }
        return bytes
    }

    private static func sensors(_ bytes: [UInt8], state: UInt64 = 1) -> [BoardControllerSensor]? {
        guard case .reading(let reading) = BoardControllerAnswer.parse(state: state, bytes: bytes) else { return nil }
        return reading.sensors
    }

    private static func answer(pump: Int32, vrm: Int32 = 45) -> BoardControllerAnswer {
        .parse(state: 1, bytes: record("AIO Pump", pump, unit: 2) + record("VRM", vrm, unit: 1)
                   + record("Chipset", 47, unit: 1))
    }

    // MARK: - Parsing

    /// What kext 3.48.0 answered on a ROG Crosshair VII Hero with a pump and
    /// no water loop connected.
    private static func recordedAnswer(_ suite: TestSuite) {
        let hex = """
        41494f2050756d700000000000000000f80b0000020000000100000086060000\
        4350552043757272656e7400000000001c000000030000000100000086060000\
        56524d000000000000000000000000002d0000000100000001000000c8160000\
        436869707365740000000000000000002f0000000100000001000000c8160000\
        545f53656e736f720000000000000000000000000100000000000000c8160000\
        576174657220496e0000000000000000000000000100000000000000c8160000\
        5761746572204f757400000000000000000000000100000000000000c8160000\
        576174657220466c6f77000000000000000000000400000002000000c8160000
        """
        let digits = Array(hex.utf8)
        let bytes = stride(from: 0, to: digits.count, by: 2).compactMap {
            UInt8(String(decoding: digits[$0..<$0 + 2], as: UTF8.self), radix: 16)
        }
        suite.expect(bytes.count == 256, "the recorded answer has eight records")
        let read = sensors(bytes) ?? []
        suite.expect(read.map(\.kind) == [.pump, .cpuCurrent, .vrm, .chipset, .tSensor, .waterIn, .waterOut, .waterFlow],
                     "the kext's names are the ones the app knows (got \(read.map(\.name)))")
        suite.expect(read.map(\.value) == [.rpm(3064), .ampere(28), .celsius(45), .celsius(47),
                                           .noReading, .noReading, .noReading, .zeroSinceStart],
                     "values, readings that are missing and a flow meter that never turned (got \(read.map(\.value)))")
    }

    private static func shortAndLong(_ suite: TestSuite) {
        let pump = record("AIO Pump", 3000, unit: 2), vrm = record("VRM", 45, unit: 1)
        suite.expect(BoardControllerAnswer.parse(state: 1, bytes: []) == .unavailable,
                     "an answer without a sensor is no answer")
        suite.expect(BoardControllerAnswer.parse(state: 1, bytes: Array(pump.prefix(31))) == .unavailable,
                     "half a record is no record")
        for extra in [1, 16, 31] {
            suite.expect(sensors(pump + vrm.prefix(extra))?.map(\.value) == [.rpm(3000)],
                         "a record cut at \(extra) bytes is left out and the one before it stays")
        }
        suite.expect(BoardControllerAnswer.parse(state: nil, bytes: pump) == .unavailable,
                     "numbers without the controller's state are not shown")
        let long = (0..<100).flatMap { record("S\($0)", 40, unit: 1) }
        suite.expect(sensors(long)?.count == BoardControllerAnswer.maxSensors,
                     "a longer answer than any board has is cut, not read past its end")
    }

    private static func strangeRecords(_ suite: TestSuite) {
        func value(_ value: Int32, unit: UInt32, status: UInt32 = 1, age: UInt32 = 0) -> BoardControllerSensor.Value? {
            sensors(record("VRM", value, unit: unit, status: status, age: age))?.first?.value
        }
        suite.expect(value(45, unit: 1) == .celsius(45), "a plain temperature is read")
        suite.expect(value(0, unit: 2) == .rpm(0), "a pump that turned and now stands still is 0 RPM, a number")
        suite.expect(value(0, unit: 2, status: 2) == .zeroSinceStart, "one that never turned is not")
        suite.expect(value(45, unit: 1, status: 0) == .noReading, "status 0 has no number, whatever the value says")
        for (raw, unit) in [(-1, 1), (0, 1), (255, 1), (-5, 2), (65_535, 2), (-3, 3), (70_000, 4)] as [(Int32, UInt32)] {
            suite.expect(value(raw, unit: unit) == .noReading, "\(raw) in unit \(unit) makes no sense and is no reading")
        }
        for unit in [0, 5, UInt32.max] {
            suite.expect(value(45, unit: unit) == .noReading, "a unit this app does not know (\(unit)) has no number")
        }
        for status in [3, 99, UInt32.max] {
            suite.expect(value(45, unit: 1, status: status) == .noReading, "nor has an unknown status (\(status))")
        }
        suite.expect(value(45, unit: 1, status: 2) == .noReading, "a temperature cannot be at 0 since startup")
        suite.expect(value(45, unit: 1, age: 15_000) == .celsius(45), "15 s is the oldest reading that counts")
        suite.expect(value(45, unit: 1, age: 15_001) == .noReading && value(45, unit: 1, age: .max) == .noReading,
                     "an older one, or one never taken, is none")

        // Names: sixteen bytes without a zero, broken text, nothing at all.
        let full = record("SIXTEEN_BYTES_OK", 40, unit: 1)
        suite.expect(sensors(full)?.first?.name == "SIXTEEN_BYTES_OK", "a name that fills its field ends there")
        var broken = record("VRM", 40, unit: 1)
        broken[3] = 0xFF
        broken[4] = 0x0A
        suite.expect(sensors(broken)?.first?.name == "VRM", "bytes that are no text are left out of a name")
        suite.expect(sensors(record("", 40, unit: 1) + record("VRM", 41, unit: 1))?.map(\.value) == [.celsius(41)],
                     "a sensor without a name is not shown")
        let other = sensors(record("New Sensor", 40, unit: 1))?.first
        suite.expect(other?.kind == nil && other.map { FeatureStrings.boardController(.es).name(of: $0) } == "New Sensor",
                     "a sensor of a later kext keeps the firmware's name")
    }

    private static func states(_ suite: TestSuite) {
        let pump = record("AIO Pump", 3000, unit: 2)
        for state in [2, 3, 4] as [UInt64] {
            suite.expect(sensors(pump, state: state)?.map(\.value) == [.noReading],
                         "state \(state) never comes with a number, even when the record has one")
            suite.expect(BoardControllerAnswer.parse(state: state, bytes: []).isFinal
                             && BoardControllerAnswer.parse(state: state, bytes: []) != .unavailable,
                         "state \(state) is an answer without sensors too, and it lasts until a restart")
        }
        suite.expect(BoardControllerAnswer.parse(state: 0, bytes: pump) == .unavailable
                         && BoardControllerAnswer.parse(state: 5, bytes: pump) == .unavailable,
                     "a state this app does not know shows nothing")
        suite.expect(!answer(pump: 1).isFinal && !BoardControllerAnswer.unavailable.isFinal
                         && BoardControllerAnswer.absent.isFinal,
                     "an answering controller and a missing kext are asked again; a board without one is not")
        if case .reading(let reading) = answer(pump: 3000) {
            suite.expect(reading.withoutValues.sensors.map(\.name) == reading.sensors.map(\.name)
                             && reading.withoutValues.sensors.allSatisfy { $0.value == .noReading },
                         "what stays when nobody looks are the names")
        }
    }

    // MARK: - Showing

    private static func rows(_ suite: TestSuite) {
        let strings = FeatureStrings.boardController(.enUS)
        func row(_ name: String, _ value: Int32, _ unit: UInt32, status: UInt32 = 1,
                 in degrees: TemperatureUnit = .celsius) -> BoardControllerRow? {
            sensors(record(name, value, unit: unit, status: status))?.first
                .map { BoardControllerRow($0, strings: strings, unit: degrees) }
        }
        let pump = row("AIO Pump", 3064, 2)
        suite.expect(pump?.name == "AIO pump" && pump?.value == "3064 RPM" && pump?.isNumber == true, "the pump in RPM")
        suite.expect(row("CPU Current", 38, 3)?.value == "38 A", "the CPU current in amperes")
        suite.expect(row("VRM", 45, 1)?.value == "45 °C" && row("VRM", 45, 1, in: .fahrenheit)?.value == "113 °F",
                     "temperatures follow the app's unit")
        suite.expect(row("Water Flow", 120, 4)?.value == "120", "the flow has no unit, because nobody knows it")
        let none = row("VRM", 0, 1, status: 0), still = row("AIO Pump", 0, 2, status: 2)
        suite.expect(none?.value == strings.noReading && none?.isNumber == false
                         && still?.value == strings.zeroSinceStart && still?.isNumber == false,
                     "no reading and 0 since startup are words, not numbers")
        suite.expect(["drop", "waveform.path.ecg", "thermometer.medium", "sensor"].allSatisfy {
            NSImage(systemSymbolName: $0, accessibilityDescription: nil) != nil
        }, "the symbols exist")
    }

    private static func strings(_ suite: TestSuite) {
        for language in AppLanguage.allCases {
            let s = FeatureStrings.boardController(language)
            let texts = Mirror(reflecting: s).children.compactMap { $0.value as? String }
            suite.expect(texts.count == 18 && texts.allSatisfy { !$0.trimmingCharacters(in: .whitespaces).isEmpty },
                         "\(language.rawValue) has every text")
            suite.expect(Set([s.noReading, s.zeroSinceStart, s.silent, s.switchedOff, s.notFound]).count == 5,
                         "\(language.rawValue) tells the states apart")
            suite.expect(s.switchedOff.contains("-amdnoec") && s.footer.contains("BIOS"),
                         "\(language.rawValue) names the boot argument and sends to the BIOS to compare")
            if language != .enUS {
                suite.expect(s.footer != FeatureStrings.boardController(.enUS).footer, "\(language.rawValue) is translated")
            }
        }
        let states = [2, 3, 4].compactMap { BoardControllerReading.State(rawValue: $0) }
        let words = states.compactMap { FeatureStrings.boardController(.enUS).explanation(of: $0) }
        suite.expect(Set(words).count == 3
                         && FeatureStrings.boardController(.enUS).explanation(of: .answering) == nil,
                     "each reason for no numbers has its own explanation")
    }

    private static func menuBar(_ suite: TestSuite) {
        let latest = BoardControllerLatest.shared
        defer { latest.forget() }
        // The menu bar speaks the app's language, whichever it is here.
        let words = FeatureStrings.boardController(L10n.shared.language)
        let metrics: [MenuBarMetric] = [.boardPump, .boardVRM, .boardChipset]
        func rendered(_ answer: BoardControllerAnswer) -> MenuBarRender {
            var reading: BoardControllerReading?
            if case .reading(let value) = answer { reading = value }
            latest.keep(answer, reading: reading)
            var settings = MenuBarRenderSettings.current(defaults: ScratchDefaults.make("board-render"))
            settings.temperatureUnit = .celsius
            return MenuBarRenderer.render(for: SystemSnapshot(), metrics: metrics, settings: settings,
                                          widthMemory: MenuBarWidthMemory())
        }
        latest.forget()
        suite.expect(MenuBarRenderer.render(for: SystemSnapshot(), metrics: metrics,
                                            settings: .current(defaults: ScratchDefaults.make("board-render"))).string.length == 0,
                     "nothing is drawn before the first answer")
        suite.expect(rendered(answer(pump: 3064)).spoken
                         == "\(words.pump) 3064 RPM, \(words.vrmTemperature) 45°, \(words.chipsetTemperature) 47°",
                     "VoiceOver hears each reading with its name")
        let silent = rendered(.parse(state: 4, bytes: record("AIO Pump", 3064, unit: 2)))
        suite.expect(silent.spoken == "\(words.pump) \(words.noReading)",
                     "a silent controller leaves its place without a number (got \(silent.spoken))")
        suite.expect(rendered(.parse(state: 1, bytes: record("AIO Pump", 0, unit: 2, status: 2))).spoken
                         == "\(words.pump) \(words.zeroSinceStart)", "a pump that never turned is not 0 RPM")

        let defaults = ScratchDefaults.make("board-metrics")
        defaults.set(true, forKey: AppFeature.monitorCPU.availabilityKey)
        // Other suites register the app's defaults, where some are on.
        MenuBarMetric.allCases.forEach { defaults.set(metrics.contains($0), forKey: $0.defaultsKey) }
        latest.keep(.absent, reading: nil)
        suite.expect(!metrics.contains(where: MenuBarMetric.enabled(in: defaults).contains)
                         && !MenuBarMetric.anyEnabled(in: defaults),
                     "settings from another Mac pin nothing on a board without a controller")
        latest.keep(answer(pump: 1), reading: nil)
        suite.expect(MenuBarMetric.enabled(in: defaults) == metrics, "on a board that has one they are there")
        latest.keep(.parse(state: 2, bytes: []), reading: nil)
        suite.expect(latest.presence == .absent, "a controller that is switched off offers nothing to choose")
        suite.expect(metrics.allSatisfy { Defaults.registeredDefaults[$0.defaultsKey] as? Bool == false },
                     "they are off until somebody picks them")
    }

    // MARK: - Asking

    /// The kext's side: what it answers, and when it was asked.
    private final class FakeKext: @unchecked Sendable {
        private let lock = NSLock()
        private var next: BoardControllerAnswer
        private var times: [TimeInterval] = []
        private var onMain = false

        init(_ answer: BoardControllerAnswer) { next = answer }

        var count: Int { lock.withLock { times.count } }
        var askedOnMain: Bool { lock.withLock { onMain } }
        var gaps: [TimeInterval] { lock.withLock { zip(times.dropFirst(), times).map { $0 - $1 } } }
        func answer(_ answer: BoardControllerAnswer) { lock.withLock { next = answer } }
        func ask() -> BoardControllerAnswer {
            lock.withLock {
                times.append(ProcessInfo.processInfo.systemUptime)
                onMain = onMain || Thread.isMainThread
                return next
            }
        }
    }

    private static let step: TimeInterval = 0.05

    @MainActor
    private static func service(_ kext: FakeKext, _ center: NotificationCenter = NotificationCenter())
        -> BoardControllerService {
        BoardControllerService(interval: step, workspace: center, latest: BoardControllerLatest()) { kext.ask() }
    }

    private static func wait(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
    }

    private static func wait(for done: () -> Bool) {
        let end = Date(timeIntervalSinceNow: 5)
        while !done(), Date() < end { RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.005)) }
    }

    @MainActor
    private static func cadence(_ suite: TestSuite) {
        suite.expect(BoardControllerService.interval == 2, "the kext is asked every two seconds, the pace it reads at")
        let kext = FakeKext(answer(pump: 3000))
        let service = service(kext)
        wait(step * 4)
        suite.expect(kext.count == 0 && !service.isAsking, "with nobody looking nothing is asked")

        service.setWatching(.sensorsPage, true)
        wait { service.reading != nil && kext.count >= 3 }
        suite.expect(service.reading?.value(of: .pump) == .rpm(3000), "a page that shows it gets the reading")
        kext.answer(answer(pump: 3100))
        wait { service.reading?.value(of: .pump) == .rpm(3100) }
        suite.expect(service.reading?.value(of: .pump) == .rpm(3100), "and the next one")
        suite.expect(!kext.askedOnMain, "the kext is never asked from the main thread")
        suite.expect(kext.gaps.allSatisfy { $0 > step * 0.5 }, "the questions keep their distance")

        service.setWatching(.sensorsPage, false)
        suite.expect(!service.isAsking, "closing the page ends the timer")
        wait(step)
        let after = kext.count
        wait(step * 6)
        suite.expect(kext.count == after, "and nothing is asked any more (\(kext.count - after) questions)")
        suite.expect(service.reading?.value(of: .pump) == .noReading, "the old number does not wait for the next visit")
    }

    @MainActor
    private static func sharing(_ suite: TestSuite) {
        let kext = FakeKext(answer(pump: 3000))
        let service = service(kext)
        service.setWatching(.menuBar, true)
        service.setWatching(.menuBar, true)
        service.setWatching(.sensorsPage, true)
        service.setWatching(.fansPage, true)
        wait { kext.count >= 4 }
        suite.expect(kext.gaps.allSatisfy { $0 > step * 0.5 }, "three places that show it share one timer")
        service.setWatching(.sensorsPage, false)
        service.setWatching(.fansPage, false)
        suite.expect(service.isAsking && service.reading?.value(of: .pump) == .rpm(3000),
                     "the menu bar keeps it going when the window closes")
        service.setWatching(.menuBar, false)
        suite.expect(!service.isAsking, "and saying twice that it watches needs one goodbye")

        // Opening and closing a group does not ask each time.
        wait(step)
        let before = kext.count
        for _ in 0..<5 {
            service.setWatching(.sensorsPage, true)
            wait(0.001)
            service.setWatching(.sensorsPage, false)
        }
        suite.expect(kext.count <= before + 2, "a group opened and closed five times asks once (\(kext.count - before))")
    }

    @MainActor
    private static func finalAnswers(_ suite: TestSuite) {
        for (name, answer) in [("a board without a controller", BoardControllerAnswer.absent),
                               ("one switched off", .parse(state: 2, bytes: [])),
                               ("a BIOS without the methods", .parse(state: 3, bytes: [])),
                               ("a silent controller", .parse(state: 4, bytes: record("AIO Pump", 1, unit: 2)))] {
            let kext = FakeKext(answer)
            let service = service(kext)
            service.setWatching(.sensorsPage, true)
            wait { !service.isAsking }
            wait(step * 4)
            suite.expect(kext.count <= 2 && !service.isAsking, "\(name) is not asked over and over (\(kext.count))")
            suite.expect((service.reading == nil) == (answer == .absent),
                         "\(name): nothing at all for an unknown board, its reason for the others")
            let asked = kext.count
            service.setWatching(.sensorsPage, false)
            wait(step)
            service.setWatching(.sensorsPage, true)
            wait { kext.count > asked }
            suite.expect(kext.count > asked, "\(name) is asked again on the next visit")
        }
    }

    @MainActor
    private static func missedAnswers(_ suite: TestSuite) {
        let kext = FakeKext(answer(pump: 3000))
        let service = service(kext)
        service.setWatching(.sensorsPage, true)
        wait { service.reading?.value(of: .pump) == .rpm(3000) }
        kext.answer(.unavailable)
        wait { service.reading?.value(of: .pump) == .noReading }
        suite.expect(service.reading?.value(of: .pump) == .noReading && service.isAsking,
                     "a missed answer takes the number away, keeps the row and is asked again")
        kext.answer(answer(pump: 2900))
        wait { service.reading?.value(of: .pump) == .rpm(2900) }
        suite.expect(service.reading?.value(of: .pump) == .rpm(2900), "and the next good one brings it back")

        let none = FakeKext(.unavailable)
        let patient = Self.service(none)
        patient.setWatching(.menuBar, true)
        wait { !patient.isAsking }
        suite.expect(!patient.isAsking && none.count <= BoardControllerService.patience + 1 && patient.reading == nil,
                     "without the kext it gives up instead of polling for ever (\(none.count))")
    }

    @MainActor
    private static func displaysAndSession(_ suite: TestSuite) {
        let pairs = [(NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification, "the displays sleep"),
                     (NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification,
                      "another user is in front")]
        for (away, back, name) in pairs {
            let center = NotificationCenter()
            let kext = FakeKext(answer(pump: 3000))
            let service = service(kext, center)
            service.setWatching(.menuBar, true)
            wait { kext.count >= 2 }
            center.post(name: away, object: nil)
            wait { !service.isAsking }
            wait(step)
            let resting = kext.count
            wait(step * 5)
            suite.expect(!service.isAsking && kext.count == resting, "nothing is asked while \(name)")
            center.post(name: back, object: nil)
            wait { kext.count > resting }
            suite.expect(service.isAsking && kext.count > resting, "it goes on afterwards (\(name))")
            service.setWatching(.menuBar, false)
            center.post(name: back, object: nil)
            wait(step * 2)
            suite.expect(!service.isAsking, "with nobody watching the notice starts nothing (\(name))")
        }
    }

    @MainActor
    private static func probe(_ suite: TestSuite) {
        let kext = FakeKext(answer(pump: 3000))
        let latest = BoardControllerLatest()
        let service = BoardControllerService(interval: step, workspace: NotificationCenter(), latest: latest) { kext.ask() }
        suite.expect(latest.presence == .unknown, "nothing is known before anybody asked")
        service.probe()
        service.probe()
        wait { service.reading != nil }
        wait(step * 4)
        suite.expect(kext.count == 1 && !service.isAsking, "to know whether there is a controller one question is enough")
        suite.expect(latest.presence == .present && service.reading?.value(of: .pump) == .noReading,
                     "it tells the sensors and gives no number that would grow old")
    }

    // MARK: - The kext's side

    private static func kextSource(_ suite: TestSuite) {
        let root = SourceText.root.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("SMCAMDProcessor_Source/AMDRyzenCPUPowerManagement")
        func text(_ path: String) -> String {
            (try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? ""
        }
        let client = text("AMDRyzenCPUPMUserClient.cpp"), controller = text("SuperIO/AsusEC.hpp")
        suite.expect(AMDKextSelector.boardControllerRead.rawValue == 108 && client.contains("case 108: {")
                         && text("AMDRyzenCPUPowerManagement.hpp")
                             .contains("static_assert(sizeof(BoardECReading) == 32, \"selector 108 layout\")"),
                     "selector 108 and its record size are the kext's")
        for kind in BoardControllerSensor.Kind.allCases {
            suite.expect(controller.contains("{ \"\(kind.rawValue)\","), "the kext has a sensor called \(kind.rawValue)")
        }
        suite.expect(controller.contains("kSTALE_MS = 15000") && controller.contains("kPASS_MS = 2000"),
                     "the age limit and the pace are the kext's")
    }
}
