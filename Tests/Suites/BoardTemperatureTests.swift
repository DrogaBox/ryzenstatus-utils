// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// The temperature inputs of the board's Super I/O chip (selector 107), and
/// the names of the rows they share a page with.
enum BoardTemperatureTests {
    static func run(_ suite: TestSuite) {
        parsing(suite)
        rows(suite)
        names(suite)
        strings(suite)
        textDump(suite)
        modules(suite)
        kextSource(suite)
    }

    /// One input as the kext packs it.
    private static func record(_ name: String, _ celsius: UInt32, role: UInt32 = 0) -> [UInt8] {
        var bytes = Array(name.utf8.prefix(16))
        bytes += [UInt8](repeating: 0, count: 16 - bytes.count)
        for word in [celsius, role] {
            bytes += (0..<4).map { UInt8(truncatingIfNeeded: word >> (8 * $0)) }
        }
        return bytes
    }

    /// The seven inputs of an NCT6798D.
    private static let nuvoton = record("SYSTIN", 34, role: 2) + record("CPUTIN", 38, role: 1)
        + record("AUXTIN0", 0) + record("AUXTIN1", 27) + record("AUXTIN2", 25) + record("AUXTIN3", 24)
        + record("AUXTIN4", 124)

    private static func parsing(_ suite: TestSuite) {
        let inputs = BoardTemperature.parse(nuvoton) ?? []
        suite.expect(inputs.map(\.name) == ["SYSTIN", "CPUTIN", "AUXTIN0", "AUXTIN1", "AUXTIN2", "AUXTIN3", "AUXTIN4"]
                        && inputs.map(\.celsius) == [34, 38, 0, 27, 25, 24, 124]
                        && inputs.map(\.role) == [.motherboard, .cpu, .other, .other, .other, .other, .other],
                     "selector 107: name, degrees and role of every input, in the chip's order")
        suite.expect(BoardTemperature.parse([]) == nil && BoardTemperature.parse(Array(nuvoton.dropLast())) == nil,
                     "a cut answer is no answer")
        // PR 236's kext answered 107 with eight bytes for each input.
        let other = (0..<9).flatMap { _ in [UInt8](arrayLiteral: 0x54, 0x01, 0, 0, 1, 0, 0, 0) }
        suite.expect(other.count.isMultiple(of: BoardTemperature.recordSize) && BoardTemperature.parse(other) == nil,
                     "another kext's answer under the same number is not read as this one")
        suite.expect(BoardTemperature.parse(record("SYSTIN", 34, role: 3)) == nil,
                     "an unknown role is not guessed")
        suite.expect(BoardTemperature.parse(record("ABCDEFGHIJKLMNOP", 34)) == nil
                        && BoardTemperature.parse(record("", 34)) == nil
                        && BoardTemperature.parse(record("SYS\u{7}IN", 34)) == nil,
                     "a name without its end, without letters or with control codes is no name")
        // The NCT668x of MSI's boards, whose names have spaces.
        let msi = BoardTemperature.parse(record("Diode 0 (curr)", 41) + record("Thermistor 14", 36)) ?? []
        suite.expect(msi.map(\.name) == ["Diode 0 (curr)", "Thermistor 14"] && Set(msi.map(\.id)).count == 2,
                     "an MSI board's inputs keep their names")
        suite.expect(BoardTemperature.parse(record("CPUTIN", 200))?.first?.celsius == 0,
                     "a reading out of range is none")
    }

    private static func rows(_ suite: TestSuite) {
        let inputs = BoardTemperature.parse(nuvoton) ?? []
        suite.expect(BoardTemperature.rows(inputs, motherboardShown: true).map(\.name)
                        == ["CPUTIN", "AUXTIN1", "AUXTIN2", "AUXTIN3", "AUXTIN4"],
                     "the motherboard's input is Te0D already, and one without a reading has no row")
        suite.expect(BoardTemperature.rows(inputs, motherboardShown: false).first?.name == "SYSTIN",
                     "without that key the motherboard's input is a row here")
        let ite = BoardTemperature.parse(record("TMPIN1", 52, role: 1) + record("TMPIN2", 33, role: 2)
                                            + record("TMPIN3", 41)) ?? []
        suite.expect(BoardTemperature.rows(ite, motherboardShown: true).map(\.name) == ["TMPIN3"],
                     "TMPIN1 of an ITE chip is what the kext writes there, not a sensor")
        suite.expect(BoardTemperature.rows([], motherboardShown: false).isEmpty, "no kext, no rows")
    }

    private static func names(_ suite: TestSuite) {
        for language in AppLanguage.allCases {
            let strings = FeatureStrings.sensors(language)
            func name(_ key: String) -> String {
                SensorsView.sensorDisplayName(for: key, strings: strings, integratedGPUKey: nil)
            }
            // The keys of memory and board that kexts for AMD publish, ours
            // and others', and the ones with one name in the table.
            let keys = ["TM0P", "TM1P", "TM0S", "TM1S", "TA0P", "TA0S", "TA1P", "TA1S", "Te0D", "Tm0P",
                        "TH0P", "TH0D", "TC0D", "TC0P", "TG0V", "TG0M", "TW0P"]
            let shown = SensorsView.distinctNames(keys.map { ($0, name($0)) })
            suite.expect(shown.count == keys.count && Set(shown.values).count == keys.count,
                         "\(language.rawValue): no two sensors have the same name")
            suite.expect(!name("TM0P").contains(String(format: strings.ramModuleFormat, 1)) && name("TM0P").contains("TM0P"),
                         "\(language.rawValue): the air around the memory is not module 1")
        }
        let rows = [(key: "TH0P", name: "Drive 1"), (key: "TH0D", name: "Drive 1"), (key: "TH1P", name: "Drive 2")]
        suite.expect(SensorsView.distinctNames(rows) == ["TH0P": "Drive 1 (TH0P)", "TH0D": "Drive 1 (TH0D)", "TH1P": "Drive 2"],
                     "two rows with one name say their key, and the rest stay as they were")
        suite.expect(SensorsView.distinctNames([(key: "TH0P", name: "Drive 1")]) == ["TH0P": "Drive 1"],
                     "a name used once stays plain")
        suite.expect(SensorsView.distinctNames([(key: "TA0P", name: "Air"), (key: "TA0P", name: "Air")]).count == 1,
                     "a key listed twice does not stop the page")
    }

    private static func strings(_ suite: TestSuite) {
        let texts = AppLanguage.allCases.map { FeatureStrings.sensors($0).boardInputsCaption }
        suite.expect(texts.allSatisfy { !$0.isEmpty }
                        && AppLanguage.allCases.allSatisfy {
                            $0 == .enUS || FeatureStrings.sensors($0).boardInputsCaption != FeatureStrings.sensors(.enUS).boardInputsCaption
                        },
                     "the note under the board's inputs is in every language")
    }

    private static func textDump(_ suite: TestSuite) {
        let inputs = BoardTemperature.parse(nuvoton) ?? []
        let lines = inputs.map(SensorDump.boardTemperatureLine)
        suite.expect(lines.first == "board SYSTIN              34 °C  [motherboard]"
                        && lines.count == 7 && lines[2] == "board AUXTIN0              — ",
                     "--sensors lists every input, those without a reading too (\(lines.first ?? ""))")
    }

    private static func modules(_ suite: TestSuite) {
        func record(_ slot: UInt32, _ kind: UInt32, _ milli: Int32, _ age: UInt32) -> [UInt8] {
            [slot, kind, UInt32(bitPattern: milli), age].flatMap { word in
                (0..<4).map { UInt8(truncatingIfNeeded: word >> (8 * $0)) }
            }
        }
        let two = MemoryModuleTemperature.parse(record(1, 4, 41_500, 900) + record(3, 5, 47_250, 0)) ?? []
        suite.expect(two.map(\.id) == [1, 3] && two.map(\.celsius) == [41.5, 47.25] && two.map(\.address) == ["0x51", "0x53"],
                     "selector 116: slot, degrees and address of each module")
        suite.expect(MemoryModuleTemperature.parse([]) == [], "no module yet is an answer, and worth asking again")
        suite.expect(MemoryModuleTemperature.parse(Array(record(1, 4, 41_500, 0).dropLast())) == nil
                        && MemoryModuleTemperature.parse(record(8, 4, 41_500, 0)) == nil
                        && MemoryModuleTemperature.parse(record(1, 3, 41_500, 0)) == nil
                        && MemoryModuleTemperature.parse(record(1, 4, 41_500, 0) + record(1, 4, 42_000, 0)) == nil,
                     "a cut answer, a ninth module, another kind or one module twice is not that answer")
        let none = [record(0, 4, 0, .max), record(0, 4, 41_500, 15_001), record(0, 4, -5_000, 0), record(0, 4, 125_000, 0)]
        suite.expect(none.allSatisfy { MemoryModuleTemperature.parse($0)?.first?.celsius == 0 },
                     "no reading, an old one and one that no module has are none")
    }

    /// The kext cannot run here: its layout and the app's are read side by side.
    private static func kextSource(_ suite: TestSuite) {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = (try? String(contentsOf: root.appendingPathComponent(
            "SMCAMDProcessor_Source/AMDRyzenCPUPowerManagement/AMDRyzenCPUPMUserClient.cpp"), encoding: .utf8)) ?? ""
        let start = source.range(of: "        case 107: {")?.upperBound ?? source.endIndex
        let body = source[start...].prefix(2_500)
        suite.expect(body.contains("char name[16];") && body.contains("uint32_t celsius;") && body.contains("uint32_t role;"),
                     "the kext packs 24 bytes for each input: name, degrees, role")
        suite.expect(AMDKextSelector.memoryModuleRead.rawValue == 116 && source.contains("        case 116: {")
                        && !(112...115).contains { source.contains("        case \($0): {") },
                     "the memory modules are 116, and the numbers a test version used stay free")
    }
}
