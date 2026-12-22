// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

enum BoardVoltageTests {
    static func run(_ suite: TestSuite) {
        decoding(suite)
        chipScale(suite)
        formulas(suite)
        families(suite)
        candidates(suite)
        automatic(suite)
        choice(suite)
        rows(suite)
        table(suite)
        strings(suite)
        kextSource(suite)
    }

    private static let sampled: UInt64 = 1 << 16
    private static let present: UInt64 = 1 << 17
    private static let doubled: UInt64 = 1 << 18

    /// A reading where every listed input is sampled and present.
    private static func reading(chip: UInt16, step: UInt16,
                                _ inputs: [(code: UInt16, doubled: Bool)]) -> SuperIOVoltageReading {
        SuperIOVoltageReading(chipID: chip, step10uV: step, inputs: inputs.enumerated().map { index, input in
            SuperIOVoltageInput(index: index,
                                raw: UInt64(input.code) | sampled | present | (input.doubled ? doubled : 0),
                                pin: "P\(index)")
        })
    }

    private static func decoding(_ suite: TestSuite) {
        let all = SuperIOVoltageInput(index: 3, raw: 0x1_2345 | sampled | present | doubled, pin: "3VCC")
        suite.expect(all.code == 0x2345 && all.sampled && all.present && all.doubled && all.pin == "3VCC"
                         && all.id == 3,
                     "selector 105: code in bits 15:0, flags in bits 16-18")
        let none = SuperIOVoltageInput(index: 0, raw: 0xFF, pin: "")
        suite.expect(none.code == 0xFF && !none.sampled && !none.present && !none.doubled,
                     "selector 105: no flag bits means not read, not present, not doubled")
        let presentOnly = SuperIOVoltageInput(index: 0, raw: 0x10 | present, pin: "")
        suite.expect(presentOnly.present && !presentOnly.sampled && !presentOnly.doubled,
                     "selector 105: present without a read")
        let high = SuperIOVoltageInput(index: 0, raw: UInt64.max, pin: "")
        suite.expect(high.code == 0xFFFF && high.sampled && high.present && high.doubled,
                     "selector 105: bits above 18 are ignored")
    }

    private static func chipScale(_ suite: TestSuite) {
        // Nuvoton: 8 mV. Code 140 = 1.120 V; doubled 3VCC code 206 = 3.296 V.
        let nct = reading(chip: 0xD802, step: 800, [(140, false), (206, true)])
        suite.expectClose(nct.step, 0.008, "the Nuvoton step is 8 mV")
        suite.expectClose(nct.chipVolts(0) ?? -1, 1.120, "Nuvoton Vcore at the chip")
        suite.expectClose(nct.chipVolts(1) ?? -1, 3.296, "a doubled Nuvoton input counts twice at the chip")
        suite.expectClose(nct.flatVolts(1) ?? -1, 1.648, "the flat value leaves the internal divider out")
        // ITE: 10.9 mV on IT8665E, 12 mV on the others.
        let it65 = reading(chip: 0x8665, step: 1090, [(100, false)])
        suite.expectClose(it65.chipVolts(0) ?? -1, 1.090, "IT8665E step 10.9 mV")
        let it86 = reading(chip: 0x8686, step: 1200, [(100, false), (0, false), (0, false), (0, false),
                                                      (0, false), (0, false), (0, false), (140, true)])
        suite.expectClose(it86.chipVolts(0) ?? -1, 1.200, "IT8686E step 12 mV")
        suite.expectClose(it86.chipVolts(7) ?? -1, 3.360, "IT8686E 3VSB is doubled inside")
        // NCT668X: 16 mV.
        let n668 = reading(chip: 0xC732, step: 1600, [(75, false)])
        suite.expectClose(n668.chipVolts(0) ?? -1, 1.200, "NCT668X step 16 mV")

        // No reading: 0, absent, not present, not read, no step.
        suite.expect(it86.chipVolts(1) == nil && it86.flatVolts(1) == nil, "a code of 0 shows no value")
        suite.expect(nct.chipVolts(5) == nil && nct.chipVolts(-1) == nil, "an input past the end shows no value")
        let disabled = SuperIOVoltageReading(chipID: 0xD802, step10uV: 800, inputs: [
            SuperIOVoltageInput(index: 0, raw: 150 | sampled, pin: ""),
            SuperIOVoltageInput(index: 1, raw: 150 | present, pin: ""),
        ])
        suite.expect(disabled.chipVolts(0) == nil && disabled.flatVolts(0) == nil,
                     "an input the chip has disabled shows no value")
        suite.expect(disabled.chipVolts(1) == nil, "an input not read yet shows no value")
        let noStep = reading(chip: 0xD802, step: 0, [(150, false)])
        suite.expect(noStep.chipVolts(0) == nil && noStep.flatVolts(0) == nil, "a step of 0 shows no value")
    }

    private static func formulas(_ suite: TestSuite) {
        // LibreHardwareMonitor: V = v + (v - vf) * ri / rf, on the flat value.
        let r = reading(chip: 0xD802, step: 800, [(150, false), (128, true), (100, false)])
        suite.expectClose(BoardVoltageRail.lhm("Vcore", input: 0).volts(in: r) ?? -1, 1.200,
                          "no divider: the flat value as is")
        // 12 V on a 56k/10k divider: 128 * 8 mV = 1.024 V; 1.024 * 6.6 = 6.7584.
        suite.expectClose(BoardVoltageRail.lhm("+12V", input: 1, ri: 56, rf: 10).volts(in: r) ?? -1, 6.7584,
                          "LHM divider applies to the flat value, not the doubled one")
        suite.expectClose(BoardVoltageRail.lhm("x", input: 2, ri: 10, rf: 10, vf: 0.2).volts(in: r) ?? -1,
                          0.8 + (0.8 - 0.2), "LHM offset voltage")
        suite.expect(BoardVoltageRail.lhm("bad", input: 0, ri: 1, rf: 0).volts(in: r) == nil,
                     "an rf of 0 gives no value rather than infinity")
        // lm-sensors: factor times the Linux value (internal divider in).
        suite.expectClose(BoardVoltageRail.linux("+5V", input: 1, factor: 2.5).volts(in: r) ?? -1, 2.048 * 2.5,
                          "lm-sensors factor applies to the value at the chip")
        suite.expectClose(BoardVoltageRail.linux("Vcore", input: 0, factor: 1).volts(in: r) ?? -1, 1.200,
                          "lm-sensors factor 1")
        suite.expect(BoardVoltageRail.linux("x", input: 9, factor: 2).volts(in: r) == nil
                         && BoardVoltageRail.lhm("x", input: 9).volts(in: r) == nil,
                     "a rail on a missing input gives no value")
    }

    private static func families(_ suite: TestSuite) {
        suite.expect(SuperIOVoltageFamily(chipID: 0x8665) == .ite && SuperIOVoltageFamily(chipID: 0x8689) == .ite,
                     "ITE parts")
        suite.expect([0xC560, 0xD42B, 0xD802, 0xD806].allSatisfy { SuperIOVoltageFamily(chipID: $0) == .nuvoton },
                     "Nuvoton parts")
        // Every Linux nct6775 id base and arbitrary steppings inside 0xFFF8.
        let nuvotonIDs: [UInt16] = [
            0xB470, 0xB477, 0xC330, 0xC337, 0xC450, 0xC457,
            0xC560, 0xC567, 0xC800, 0xC807, 0xC910, 0xC917,
            0xD120, 0xD127, 0xD280, 0xD281, 0xD282, 0xD283, 0xD284, 0xD287,
            0xD2A0, 0xD2A7, 0xD350, 0xD357, 0xD420, 0xD427,
            0xD428, 0xD429, 0xD42A, 0xD42B, 0xD42F, 0xD450, 0xD457,
            0xD800, 0xD802, 0xD806, 0xD807, 0xC452,
        ]
        suite.expect(nuvotonIDs.allSatisfy { SuperIOVoltageFamily(chipID: $0) == .nuvoton },
                     "every Linux NCT67XX id and stepping is recognized through the 0xFFF8 mask")
        suite.expect(SuperIOVoltageFamily(chipID: 0xD418) == nil && SuperIOVoltageFamily(chipID: 0xD458) == nil
                         && SuperIOVoltageFamily(chipID: 0xB478) == nil && SuperIOVoltageFamily(chipID: 0xC338) == nil,
                     "ids outside the Linux NCT67XX ranges have no family")
        let nuvotonNames: [UInt16: String] = [
            0xB471: "Nuvoton NCT6775F", 0xC331: "Nuvoton NCT6776D/F",
            0xC451: "Nuvoton NCT6106D", 0xD281: "Nuvoton NCT6116D",
            0xD283: "Nuvoton NCT6126D", 0xD2A1: "Nuvoton NCT6122D/NCT6126D",
            0xC561: "Nuvoton NCT6779D", 0xC801: "Nuvoton NCT6791D",
            0xC912: "Nuvoton NCT6792D", 0xD122: "Nuvoton NCT6793D",
            0xD353: "Nuvoton NCT6795D", 0xD421: "Nuvoton NCT6796D",
            0xD429: "Nuvoton NCT6798D", 0xD452: "Nuvoton NCT6797D",
            0xD801: "Nuvoton NCT6799D",
        ]
        suite.expect(nuvotonNames.allSatisfy { SuperIOVoltageFamily.chipName($0.key) == $0.value },
                     "a stepping gets its Linux class name")
        suite.expect(SuperIOVoltageFamily(chipID: 0xB27F) == .nct668x && SuperIOVoltageFamily(chipID: 0xC732) == .nct668x
                         && SuperIOVoltageFamily(chipID: 0xD592) == .nct668x,
                     "NCT668X parts, NCT6687D included, by their masked id")
        suite.expect(SuperIOVoltageFamily(chipID: 0x8696) == nil && SuperIOVoltageFamily(chipID: 0) == nil,
                     "chips the kext does not read have no family")
        suite.expect(SuperIOVoltageFamily.chipName(0x8665) == "ITE IT8665E"
                         && SuperIOVoltageFamily.chipName(0xD802) == "Nuvoton NCT6799D"
                         && SuperIOVoltageFamily.chipName(0xC731) == "Nuvoton NCT6683"
                         && SuperIOVoltageFamily.chipName(0xD592) == "Nuvoton NCT6687D"
                         && SuperIOVoltageFamily.chipName(0x1234) == nil,
                     "chip names")
    }

    private static func profile(_ id: String, vendor: String = "ASUS", names: [BoardVoltageProfile.NameMatch],
                                family: SuperIOVoltageFamily, chip: String = "",
                                rails: [BoardVoltageRail] = [.lhm("Vcore", input: 0)]) -> BoardVoltageProfile {
        BoardVoltageProfile(id: id, vendor: vendor, model: id, names: names, family: family, chip: chip,
                            source: "test", rails: rails)
    }

    private static var fixtureTable: [BoardVoltageProfile] {
        [
            profile("Z-NCT", names: [.equals("Z-NCT")], family: .nuvoton),
            profile("A-NCT", names: [.prefix("A-NCT")], family: .nuvoton),
            profile("IT65", names: [.equals("IT65 BOARD")], family: .ite, chip: "IT8665E"),
            profile("IT86", names: [.equals("IT86 BOARD")], family: .ite, chip: "IT8686E"),
            profile("ITANY", names: [.contains("ANY")], family: .ite),
            profile("GIGA", vendor: "Gigabyte", names: [.equals("Z-NCT")], family: .nuvoton),
        ]
    }

    private static func candidates(_ suite: TestSuite) {
        let nct = reading(chip: 0xD42B, step: 800, [(100, false)])
        let ids = BoardVoltageProfile.candidates(for: nct, in: fixtureTable).map(\.id)
        suite.expect(ids == ["A-NCT", "Z-NCT", "GIGA"], "Nuvoton candidates, sorted by vendor then model: \(ids)")
        let it86 = reading(chip: 0x8686, step: 1200, [(100, false)])
        let itIDs = BoardVoltageProfile.candidates(for: it86, in: fixtureTable).map(\.id)
        suite.expect(itIDs == ["IT86", "ITANY"], "an ITE chip takes boards of its own part or none named: \(itIDs)")
        let unknown = reading(chip: 0x8696, step: 1200, [(100, false)])
        suite.expect(BoardVoltageProfile.candidates(for: unknown, in: fixtureTable).isEmpty,
                     "a chip without a family has no candidates")
        let n668 = reading(chip: 0xC732, step: 1600, [(100, false)])
        suite.expect(BoardVoltageProfile.candidates(for: n668, in: fixtureTable).isEmpty,
                     "NCT668X has no boards in the table")
    }

    private static func automatic(_ suite: TestSuite) {
        suite.expect(BoardVoltageProfile.vendor(ofManufacturer: "ASUSTeK COMPUTER INC.") == "ASUS"
                         && BoardVoltageProfile.vendor(ofManufacturer: "ASRock") == "ASRock"
                         && BoardVoltageProfile.vendor(ofManufacturer: "Gigabyte Technology Co., Ltd.") == "Gigabyte"
                         && BoardVoltageProfile.vendor(ofManufacturer: "Micro-Star International Co., Ltd.") == "MSI"
                         && BoardVoltageProfile.vendor(ofManufacturer: " BIOSTAR Group ") == "Biostar",
                     "SMBIOS manufacturer to vendor")
        suite.expect(BoardVoltageProfile.vendor(ofManufacturer: "Acidanthera") == nil
                         && BoardVoltageProfile.vendor(ofManufacturer: "Apple Inc.") == nil,
                     "a Mac or OpenCore vendor names no board")
        let nct = reading(chip: 0xD42B, step: 800, [(100, false)])
        let table = fixtureTable
        suite.expect(BoardVoltageProfile.automatic(manufacturer: "ASUSTeK COMPUTER INC.", board: "z-nct",
                                                   reading: nct, in: table)?.id == "Z-NCT",
                     "equals matches without case")
        suite.expect(BoardVoltageProfile.automatic(manufacturer: "Gigabyte Technology Co., Ltd.", board: "Z-NCT",
                                                   reading: nct, in: table)?.id == "GIGA",
                     "the same board name under another vendor is that vendor's board")
        suite.expect(BoardVoltageProfile.automatic(manufacturer: "ASUSTeK COMPUTER INC.", board: "A-NCT (WI-FI)",
                                                   reading: nct, in: table)?.id == "A-NCT",
                     "prefix matches")
        suite.expect(BoardVoltageProfile.automatic(manufacturer: "ASUSTeK COMPUTER INC.", board: "IT86 BOARD",
                                                   reading: nct, in: table) == nil,
                     "a board of another chip family is never picked")
        suite.expect(BoardVoltageProfile.automatic(manufacturer: "Apple Inc.", board: "Mac-27AD2F918AE68F61",
                                                   reading: nct, in: table) == nil
                         && BoardVoltageProfile.automatic(manufacturer: "ASUSTeK COMPUTER INC.", board: "  ",
                                                          reading: nct, in: table) == nil,
                     "no board without a known vendor and a name")
        let it86 = reading(chip: 0x8686, step: 1200, [(100, false)])
        suite.expect(BoardVoltageProfile.automatic(manufacturer: "ASUSTeK COMPUTER INC.", board: "MY ANY BOARD",
                                                   reading: it86, in: table)?.id == "ITANY",
                     "contains matches")
        // The real table: an ASUS PRIME X370-PRO on its IT8665E.
        let x370 = reading(chip: 0x8665, step: 1090, [(100, false)])
        suite.expect(BoardVoltageProfile.automatic(manufacturer: "ASUSTeK COMPUTER INC.", board: "PRIME X370-PRO",
                                                   reading: x370)?.id == "ASUS/PRIME_X370_PRO",
                     "the PRIME X370-PRO is found in the board table")
        suite.expect(BoardVoltageProfile.automatic(manufacturer: "ASUSTeK COMPUTER INC.", board: "PRIME X370-PRO",
                                                   reading: it86) == nil,
                     "the PRIME X370-PRO is not offered for an IT8686E")
        // MSI on its NCT6687D: the SMBIOS name carries the MS- code.
        let msi = "Micro-Star International Co., Ltd."
        let n6687 = reading(chip: 0xD592, step: 1600, [(63, false)])
        suite.expect(BoardVoltageProfile.automatic(manufacturer: msi, board: "MAG B550 TOMAHAWK (MS-7C91)",
                                                   reading: n6687)?.id == "MSI/MAG B550 TOMAHAWK"
                         && BoardVoltageProfile.automatic(manufacturer: msi, board: "B550-A PRO (MS-7C56)",
                                                          reading: n6687)?.id == "MSI/B550-A PRO"
                         && BoardVoltageProfile.automatic(manufacturer: msi, board: "MPG B550 GAMING PLUS (MS-7C56)",
                                                          reading: n6687)?.id == "MSI/B550-A PRO",
                     "the MSI B550 boards are found on an NCT6687D")
        let n6683 = reading(chip: 0xC732, step: 1600, [(63, false)])
        suite.expect(BoardVoltageProfile.automatic(manufacturer: msi, board: "MAG B550 TOMAHAWK (MS-7C91)",
                                                   reading: n6683) == nil,
                     "an NCT6687D board is not offered for an NCT6683")
        if let tomahawk = BoardVoltageProfile.automatic(manufacturer: msi, board: "MAG B550 TOMAHAWK (MS-7C91)",
                                                        reading: n6687) {
            // 12 V through the board's /12: code 63 at 16 mV = 1.008 V.
            suite.expectClose(tomahawk.rails[0].volts(in: n6687) ?? -1, 12.096, "TOMAHAWK +12V = 12 x the chip value")
        }
    }

    private static func choice(_ suite: TestSuite) {
        let nct = reading(chip: 0xD42B, step: 800, [(100, false)])
        let table = fixtureTable
        let asus = "ASUSTeK COMPUTER INC."
        suite.expect(BoardVoltageChoice.board(choice: BoardVoltageChoice.automatic, reading: nct,
                                              manufacturer: asus, boardName: "Z-NCT", in: table)?.id == "Z-NCT",
                     "automatic follows the firmware's board")
        suite.expect(BoardVoltageChoice.board(choice: BoardVoltageChoice.raw, reading: nct,
                                              manufacturer: asus, boardName: "Z-NCT", in: table) == nil,
                     "chip inputs ignores the firmware's board")
        suite.expect(BoardVoltageChoice.board(choice: "A-NCT", reading: nct,
                                              manufacturer: asus, boardName: "Z-NCT", in: table)?.id == "A-NCT",
                     "a chosen board wins over the firmware's")
        suite.expect(BoardVoltageChoice.board(choice: "IT86", reading: nct,
                                              manufacturer: asus, boardName: "Z-NCT", in: table) == nil,
                     "a stored board that does not fit this chip falls back to chip inputs")
        suite.expect(BoardVoltageChoice.board(choice: "gone", reading: nct,
                                              manufacturer: asus, boardName: "", in: table) == nil,
                     "a stored board no longer in the table falls back to chip inputs")
    }

    private static func rows(_ suite: TestSuite) {
        let r = SuperIOVoltageReading(chipID: 0xD42B, step10uV: 800, inputs: [
            SuperIOVoltageInput(index: 0, raw: 150 | sampled | present, pin: "CPUVCORE"),
            SuperIOVoltageInput(index: 1, raw: 0 | sampled | present, pin: "VIN1"),
            SuperIOVoltageInput(index: 2, raw: 200 | sampled, pin: "AVSB"),
            SuperIOVoltageInput(index: 3, raw: 206 | sampled | present | doubled, pin: ""),
        ])
        let raw = BoardVoltageRow.rows(r, board: nil)
        suite.expect(raw.map(\.name) == ["IN0", "IN1", "IN3"], "chip inputs: every present input, by index")
        suite.expect(raw.map(\.detail) == ["CPUVCORE", "VIN1", nil], "chip inputs: the chip's pin name beside")
        suite.expect(raw[1].volts == nil, "an input reading 0 shows a dash")
        suite.expectClose(raw[2].volts ?? -1, 3.296, "chip inputs show the value at the chip")
        suite.expect(Set(raw.map(\.id)).count == raw.count, "row ids are unique")

        let board = profile("B", names: [.equals("B")], family: .nuvoton, rails: [
            .lhm("Vcore", input: 0),
            .lhm("AVCC", input: 2, ri: 10, rf: 10),
            .lhm("+3.3V", input: 3, ri: 10, rf: 10),
            .lhm("Missing", input: 7),
            .lhm("Vcore again", input: 0),
        ])
        let named = BoardVoltageRow.rows(r, board: board)
        suite.expect(named.map(\.name) == ["Vcore", "+3.3V", "Vcore again"],
                     "a board shows its rails whose input is present")
        suite.expect(named.map(\.detail) == ["IN0", "IN3", "IN0"], "a board row names its input")
        suite.expectClose(named[1].volts ?? -1, 3.296, "+3.3V through 10k/10k")
        suite.expect(Set(named.map(\.id)).count == named.count, "two rails on one input keep distinct ids")
    }

    private static func table(_ suite: TestSuite) {
        let table = BoardVoltageProfile.table
        suite.expect(table.count >= 100, "the board table has the LibreHardwareMonitor boards (\(table.count))")
        suite.expect(Set(table.map(\.id)).count == table.count, "board ids are unique")
        suite.expect(BoardVoltageProfile.lhmCommit.count == 40, "the table names its source commit")
        for profile in table {
            suite.expect(!profile.vendor.isEmpty && !profile.model.isEmpty && !profile.names.isEmpty
                             && !profile.source.isEmpty && !profile.rails.isEmpty,
                         "\(profile.id): filled")
            if profile.family == .nct668x {
                suite.expect(profile.chip == "NCT6687D", "\(profile.id): NCT668X boards name their part")
            }
            suite.expect(profile.source.hasPrefix("LibreHardwareMonitor ") || profile.source.hasPrefix("lm-sensors "),
                         "\(profile.id): source names LHM or lm-sensors")
            if profile.family == .ite, !profile.chip.isEmpty {
                suite.expect(["IT8665E", "IT8686E", "IT8688E", "IT8689E"].contains(profile.chip),
                             "\(profile.id): ITE part the kext reads (\(profile.chip))")
            }
            let maxInputs = switch profile.family {
            case .ite: 13
            case .nuvoton: 18
            case .nct668x: 24
            }
            for rail in profile.rails {
                suite.expect(!rail.name.isEmpty && rail.input >= 0 && rail.input < maxInputs,
                             "\(profile.id) \(rail.name): input \(rail.input) inside the chip's \(maxInputs)")
                switch rail.formula {
                case let .lhm(ri, rf, _):
                    suite.expect(rf != 0 && ri >= 0, "\(profile.id) \(rail.name): divider is finite")
                    suite.expect(!profile.isFromLmSensors, "\(profile.id): LHM rails only on LHM boards")
                case let .linux(factor):
                    suite.expect(factor > 0, "\(profile.id) \(rail.name): factor is positive")
                    suite.expect(profile.isFromLmSensors, "\(profile.id): lm-sensors rails only on lm-sensors boards")
                }
            }
        }
        suite.expect(table.contains { $0.id == "Gigabyte/X470 AORUS ULTRA GAMING" && $0.isFromLmSensors }
                         && table.contains { $0.id == "MSI/MAG B550 TOMAHAWK" && $0.isFromLmSensors }
                         && table.contains { $0.id == "MSI/B550-A PRO" && $0.isFromLmSensors },
                     "the lm-sensors boards are in the table")
        // The X670E Hero's VMISC (input 5) and CPU SOC (input 6) come from a 50-sample HWiNFO
        // comparison (issue #212), with the 9/82 divider LHM gives them on the X870E Apex: LibreHardwareMonitor hides both, and the generator names
        // them for the Hero only (NAMES). The Gene shares the Hero's LHM case and volts, and
        // has no evidence, so it must still not carry them.
        func rail(_ board: String, _ input: Int) -> BoardVoltageRail? {
            table.first { $0.id == board }?.rails.first { $0.input == input }
        }
        let hero = "ASUS/ROG_CROSSHAIR_X670E_HERO", gene = "ASUS/ROG_CROSSHAIR_X670E_GENE"
        suite.expect(rail(hero, 5) == .lhm("VMISC", input: 5, ri: 9, rf: 82), "\(hero): VMISC on input 5, 9/82 as on the X870E Apex")
        suite.expect(rail(hero, 6) == .lhm("CPU SOC", input: 6, ri: 9, rf: 82), "\(hero): CPU SOC on input 6, 9/82 as on the X870E Apex")
        suite.expect(rail(gene, 5) == nil && rail(gene, 6) == nil, "\(gene): VMISC and CPU SOC stay hidden")
        // LibreHardwareMonitor marks its own doubtful rails with "// This is wrong"; the generator
        // records how each one is accounted for (a FIXES entry, or KNOWN: left as LHM has it).
        // One with no account fails here, so a marker can never be dropped silently again.
        let wrong = BoardVoltageProfile.thisIsWrong
        suite.expect(!wrong.isEmpty,
                     "the table names the \"This is wrong\" markers it carries (empty means Tools/board-voltages.py stopped seeing them)")
        for marker in wrong {
            suite.expect(!marker.account.isEmpty,
                         "\(marker.board) input \(marker.input): its \"This is wrong\" marker is accounted for in Tools/board-voltages.py (a FIXES or a KNOWN entry)")
        }
    }

    private static func strings(_ suite: TestSuite) {
        for language in AppLanguage.allCases {
            let s = FeatureStrings.boardVoltages(language)
            let fields = [s.title, s.motherboard, s.automatic, s.automaticFormat, s.chipInputs,
                          s.chipFormat, s.rawFooter, s.boardFooterFormat]
            suite.expect(fields.allSatisfy { !$0.isEmpty } && Set(fields).count == fields.count,
                         "\(language): the voltage labels are filled and distinct")
            suite.expect([s.automaticFormat, s.chipFormat, s.boardFooterFormat].allSatisfy {
                $0.components(separatedBy: "%@").count == 2
            }, "\(language): each voltage format takes exactly one value")
            let readOnly = FeatureStrings.superIOFanReadOnly(language)
            suite.expect(!readOnly.isEmpty && !readOnly.contains("%") && readOnly.contains("BIOS"),
                         "\(language): the read-only fan chip message is filled and names the BIOS")
        }
    }

    private static func kextSource(_ suite: TestSuite) {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let dir = root.appendingPathComponent("SMCAMDProcessor_Source/AMDRyzenCPUPowerManagement")
        guard let nct = try? String(contentsOf: dir.appendingPathComponent("SuperIO/ISSuperIONCT67XXFamily.hpp"), encoding: .utf8),
              let nctModel = try? String(contentsOf: dir.appendingPathComponent("SuperIO/ISSuperIONCT67XXModel.hpp"), encoding: .utf8),
              let nctCpp = try? String(contentsOf: dir.appendingPathComponent("SuperIO/ISSuperIONCT67XXFamily.cpp"), encoding: .utf8),
              let ite = try? String(contentsOf: dir.appendingPathComponent("SuperIO/ISSuperIOIT86XXEFamily.hpp"), encoding: .utf8),
              let base = try? String(contentsOf: dir.appendingPathComponent("SuperIO/ISSuperIOSMCFamily.hpp"), encoding: .utf8),
              let uc = try? String(contentsOf: dir.appendingPathComponent("AMDRyzenCPUPMUserClient.cpp"), encoding: .utf8),
              let n668 = try? String(contentsOf: dir.appendingPathComponent("SuperIO/ISSuperIONCT668X.hpp"), encoding: .utf8),
              let n668cpp = try? String(contentsOf: dir.appendingPathComponent("SuperIO/ISSuperIONCT668X.cpp"), encoding: .utf8)
        else {
            suite.expect(false, "kext sources readable")
            return
        }
        suite.expect(nct.contains("0x480, 0x481, 0x482, 0x483, 0x484, 0x485, 0x486, 0x487,")
                         && nct.contains("0x488, 0x489, 0x48a, 0x48b, 0x48c, 0x48d, 0x48e, 0x48f,")
                         && nct.contains("0x470, 0x471 };"),
                     "Nuvoton inputs at bank 4 0x480-0x48F, then 0x470/0x471")
        suite.expect(nctModel.contains("chipIntel & 0xFFF8")
                         && ["0xC450", "0xD280", "0xD283", "0xD284", "0xD2A0", "0xB470",
                             "0xC330", "0xC560", "0xC800", "0xC910", "0xD120", "0xD350",
                             "0xD420", "0xD450", "0xD428", "0xD800"].allSatisfy { nctModel.contains($0) },
                     "the NCT67XX model lists every Linux nct6775 id with the 0xFFF8 mask")
        suite.expect(nctModel.contains("(modeReg >> 4) & 0x07") && nctModel.contains("modeReg & 0x0F")
                         && nctCpp.contains("NCT67XXModel::fanAutoMode") && nctCpp.contains("manualModeValue"),
                     "NCT fan mode is bits 7:4 on read, bits 3:0 preserved on manual write")
        suite.expect(nctModel.contains("pinMasks(Kind kind")
                         && nctModel.contains("Kind::NCT6796") && nctModel.contains("fan7")
                         && nctModel.contains("pwm7") && nctCpp.contains("NCT67XXModel::pinMasks(kind, pins)"),
                     "the pin check covers every Linux chip branch including channel 7")
        suite.expect(!nctCpp.contains("if (*chipIntel == CHIP_NCT6799D)")
                         && !nctCpp.contains("case CHIP_NCT6779D:"),
                     "probe and constructor do not use an exact-id switch")
        suite.expect(ite.contains("0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x28, 0x2f, 0x2c, 0x2d, 0x2e };")
                         && ite.contains("kVOLTAGE_DOUBLED_MASK = (1u << 7) | (1u << 8) | (1u << 9);"),
                     "ITE inputs and its doubled 3VSB, VBAT, AVCC3")
        suite.expect(base.contains("kVOLTAGE_SAMPLED = 0x01") && base.contains("kVOLTAGE_PRESENT = 0x02")
                         && base.contains("kVOLTAGE_DOUBLED = 0x04") && base.contains("kMAX_VOLTAGES = 24"),
                     "the flags the app decodes match the kext's")
        suite.expect(uc.contains("case 104:") && uc.contains("case 105:") && uc.contains("case 106:"),
                     "the user client answers selectors 104-106")
        suite.expect(n668.contains("#define CHIP_NCT6687 0xd590") && n668cpp.contains("case CHIP_NCT6687:"),
                     "the kext detects the NCT6687D by Linux's id")
        suite.expect(n668.contains("0x140, 0x142, 0x15e, 0x15c, 0x15a, 0x158, 0x156, 0x154 };"),
                     "the NCT6687D-R alternate tachometer map")
        suite.expect(n668cpp.contains("fanWritesAllowed = !is6687;")
                         && n668cpp.contains("if(fan < 0 || fan >= activeFansOnSystem || !fanWritesAllowed) return;")
                         && uc.components(separatedBy: "isFanControlReadOnly()").count == 4,
                     "NCT6687D fans are read-only: writes dropped, control selectors 95, 97, 102 refused")
        suite.expect(AMDKextSelector.superIOVoltageInfo.rawValue == 104
                         && AMDKextSelector.superIOVoltageRead.rawValue == 105
                         && AMDKextSelector.superIOVoltageName.rawValue == 106,
                     "the app's selectors match")
    }
}
