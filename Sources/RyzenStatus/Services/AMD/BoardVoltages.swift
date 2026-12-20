// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

// Board voltages from the Super I/O chip (kext 3.44.0, selectors 104-106).
//
// The kext reads the chip's analog inputs and hands over raw ADC codes. The
// chip knows its own ADC step and which inputs it divides by two inside;
// what each input is wired to on a given motherboard, and through which
// resistor divider, only a board table can say (BoardVoltageTable.swift).
// Without a board the app shows the inputs as the chip sees them, under the
// chip's own names: it never makes up a rail name.

/// The Super I/O families the kext reads.
enum SuperIOVoltageFamily: String {
    case nuvoton    // NCT6779D ... NCT6799D, NCT6701D
    case ite        // IT8665E, IT8686E, IT8688E, IT8689E
    case nct668x    // NCT6681, NCT6683, NCT6687D

    /// Linux nct6775_find() takes the Nuvoton chip id masked with 0xFFF8, so
    /// every stepping of a listed part is the same driver class. 0xD283 and
    /// 0xD284 are the NCT6126 IDs inside the 0xD280 range; 0xD2A0 is the
    /// NCT6122D/NCT6126D range.
    static func isNuvoton(_ chipID: UInt16) -> Bool {
        switch chipID & 0xFFF8 {
        case 0xB470, 0xC330, 0xC450, 0xC560, 0xC800, 0xC910, 0xD120,
             0xD280, 0xD2A0, 0xD350, 0xD420, 0xD428, 0xD450, 0xD800:
            return true
        default:
            return false
        }
    }

    init?(chipID: UInt16) {
        switch chipID {
        case 0x8665, 0x8686, 0x8688, 0x8689:
            self = .ite
        case let id where SuperIOVoltageFamily.isNuvoton(id):
            self = .nuvoton
        case let id where (id & 0xFFF0) == 0xB270 || (id & 0xFFF0) == 0xC730 || (id & 0xFFF0) == 0xD590:
            self = .nct668x
        default:
            return nil
        }
    }

    /// The chip's name for a chip id, as the kext identifies it. Known ids
    /// keep their exact names; any other stepping gets the Linux class name.
    static func chipName(_ chipID: UInt16) -> String? {
        switch chipID {
        case 0x8665: return "ITE IT8665E"
        case 0x8686: return "ITE IT8686E"
        case 0x8688: return "ITE IT8688E"
        case 0x8689: return "ITE IT8689E"
        case 0xC560: return "Nuvoton NCT6779D"
        case 0xC803: return "Nuvoton NCT6791D"
        case 0xC911, 0xC913: return "Nuvoton NCT6792D"
        case 0xD121: return "Nuvoton NCT6793D"
        case 0xD352: return "Nuvoton NCT6795D"
        case 0xD423, 0xD428: return "Nuvoton NCT6796D"
        case 0xD42A: return "Nuvoton NCT6796D-R"
        case 0xD42B: return "Nuvoton NCT6798D"
        case 0xD451: return "Nuvoton NCT6797D"
        case 0xD802: return "Nuvoton NCT6799D"
        case 0xD806: return "Nuvoton NCT6701D"
        default:
            if (chipID & 0xFFF0) == 0xB270 { return "Nuvoton NCT6681" }
            if (chipID & 0xFFF0) == 0xC730 { return "Nuvoton NCT6683" }
            if (chipID & 0xFFF0) == 0xD590 { return "Nuvoton NCT6687D" }
            switch chipID & 0xFFF8 {
            case 0xB470: return "Nuvoton NCT6775F"
            case 0xC330: return "Nuvoton NCT6776D/F"
            case 0xC450: return "Nuvoton NCT6106D"
            case 0xC560: return "Nuvoton NCT6779D"
            case 0xC800: return "Nuvoton NCT6791D"
            case 0xC910: return "Nuvoton NCT6792D"
            case 0xD120: return "Nuvoton NCT6793D"
            case 0xD280:
                if chipID == 0xD283 || chipID == 0xD284 { return "Nuvoton NCT6126D" }
                return "Nuvoton NCT6116D"
            case 0xD2A0: return "Nuvoton NCT6122D/NCT6126D"
            case 0xD350: return "Nuvoton NCT6795D"
            case 0xD420: return "Nuvoton NCT6796D"
            case 0xD428: return "Nuvoton NCT6798D"
            case 0xD450: return "Nuvoton NCT6797D"
            case 0xD800: return "Nuvoton NCT6799D"
            default: return nil
            }
        }
    }
}

/// One analog input as selector 105 reports it.
struct SuperIOVoltageInput: Equatable, Identifiable {
    let index: Int
    /// The chip's own name for the input ("3VSB", "VIN4"), or "".
    let pin: String
    let code: UInt16
    /// The code is a real read (false until the first pass after the probe).
    let sampled: Bool
    /// The chip's configuration enables the input.
    let present: Bool
    /// The chip divides the input by two inside: volts = 2 x code x step.
    let doubled: Bool

    var id: Int { index }

    /// Selector 105: bits 15:0 code, bit 16 sampled, bit 17 present,
    /// bit 18 doubled.
    init(index: Int, raw: UInt64, pin: String) {
        self.index = index
        self.pin = pin
        code = UInt16(truncatingIfNeeded: raw)
        sampled = raw & (1 << 16) != 0
        present = raw & (1 << 17) != 0
        doubled = raw & (1 << 18) != 0
    }
}

/// What the kext reports for the board's chip, one tick.
struct SuperIOVoltageReading: Equatable {
    let chipID: UInt16
    /// The chip's ADC step in units of 10 uV (800 = 8 mV).
    let step10uV: UInt16
    let inputs: [SuperIOVoltageInput]

    var family: SuperIOVoltageFamily? { SuperIOVoltageFamily(chipID: chipID) }
    var step: Double { Double(step10uV) / 100_000 }

    func input(_ index: Int) -> SuperIOVoltageInput? {
        inputs.indices.contains(index) ? inputs[index] : nil
    }

    /// The input's volts at the chip, the way the Linux drivers report it:
    /// the internal divider applied, the board's not. nil when there is no
    /// reading to show: the input is missing or disabled, not read yet, or
    /// reads 0 (an input with nothing on it reads 0, and 0 V on a supply
    /// rail would be no reading either).
    func chipVolts(_ index: Int) -> Double? {
        guard let input = input(index), input.present, input.sampled, input.code > 0, step10uV > 0 else { return nil }
        return Double(input.code) * step * (input.doubled ? 2 : 1)
    }

    /// The same code at the flat ADC step, without the internal divider:
    /// LibreHardwareMonitor's raw value, which its board dividers apply to.
    func flatVolts(_ index: Int) -> Double? {
        guard let input = input(index), input.present, input.sampled, input.code > 0, step10uV > 0 else { return nil }
        return Double(input.code) * step
    }
}

/// One rail of a board: the input it is on and how to scale it.
struct BoardVoltageRail: Equatable {
    enum Formula: Equatable {
        /// LibreHardwareMonitor: V = v + (v - Vf) x Ri / Rf, with v the
        /// flat value (`flatVolts`).
        case lhm(ri: Double, rf: Double, vf: Double)
        /// lm-sensors: V = factor x the Linux value (`chipVolts`).
        case linux(factor: Double)
    }

    let name: String
    let input: Int
    let formula: Formula

    static func lhm(_ name: String, input: Int, ri: Double = 0, rf: Double = 1, vf: Double = 0) -> BoardVoltageRail {
        BoardVoltageRail(name: name, input: input, formula: .lhm(ri: ri, rf: rf, vf: vf))
    }

    static func linux(_ name: String, input: Int, factor: Double) -> BoardVoltageRail {
        BoardVoltageRail(name: name, input: input, formula: .linux(factor: factor))
    }

    func volts(in reading: SuperIOVoltageReading) -> Double? {
        switch formula {
        case let .lhm(ri, rf, vf):
            guard let v = reading.flatVolts(input), rf != 0 else { return nil }
            return v + (v - vf) * ri / rf
        case let .linux(factor):
            guard let v = reading.chipVolts(input) else { return nil }
            return v * factor
        }
    }
}

/// A motherboard of the table: which rail is on which input.
struct BoardVoltageProfile: Identifiable, Equatable {
    /// How LibreHardwareMonitor matches the SMBIOS board name.
    enum NameMatch: Equatable {
        case equals(String)
        case prefix(String)
        case contains(String)

        func matches(_ board: String) -> Bool {
            switch self {
            case .equals(let s): return board.caseInsensitiveCompare(s) == .orderedSame
            case .prefix(let s): return board.lowercased().hasPrefix(s.lowercased())
            case .contains(let s): return board.range(of: s, options: .caseInsensitive) != nil
            }
        }
    }

    let id: String
    let vendor: String
    let model: String
    let names: [NameMatch]
    let family: SuperIOVoltageFamily
    /// The chip the source names for this board, or "".
    let chip: String
    /// Where the rails come from, for a tester.
    let source: String
    let rails: [BoardVoltageRail]

    var title: String { "\(vendor) \(model)" }
    var isFromLmSensors: Bool { source.hasPrefix("lm-sensors") }

    /// Boards the reading's chip can be on: same family, and for ITE and
    /// NCT668X the same part where the source names it (the ITE parts
    /// differ in their ADC step and inputs, the NCT668X parts in what
    /// firmware wires to them). Sorted by vendor, then model.
    static func candidates(for reading: SuperIOVoltageReading,
                           in table: [BoardVoltageProfile] = table) -> [BoardVoltageProfile] {
        guard let family = reading.family else { return [] }
        let chipName = SuperIOVoltageFamily.chipName(reading.chipID) ?? ""
        return table
            .filter { profile in
                guard profile.family == family else { return false }
                if family != .nuvoton, !profile.chip.isEmpty {
                    return chipName.hasSuffix(profile.chip)
                }
                return true
            }
            .sorted { ($0.vendor.lowercased(), $0.model.lowercased()) < ($1.vendor.lowercased(), $1.model.lowercased()) }
    }

    /// LibreHardwareMonitor's vendor names for the SMBIOS manufacturer.
    static func vendor(ofManufacturer manufacturer: String) -> String? {
        let m = manufacturer.trimmingCharacters(in: .whitespaces)
        let lower = m.lowercased()
        if lower == "asrock" { return "ASRock" }
        if lower.hasPrefix("asustek") || lower.hasPrefix("asus ") { return "ASUS" }
        if lower.hasPrefix("gigabyte") { return "Gigabyte" }
        if lower.hasPrefix("micro-star international") || lower == "msi" { return "MSI" }
        if lower.hasPrefix("biostar") { return "Biostar" }
        return nil
    }

    /// The board the firmware names, when OpenCore passes the real board
    /// through (oem-vendor / oem-board, read by the kext) and it is in the
    /// table for this chip. nil otherwise: SMBIOS on a hackintosh usually
    /// names the Mac model OpenCore reports, never a board.
    static func automatic(manufacturer: String, board: String,
                          reading: SuperIOVoltageReading,
                          in table: [BoardVoltageProfile] = table) -> BoardVoltageProfile? {
        guard let vendor = vendor(ofManufacturer: manufacturer) else { return nil }
        let board = board.trimmingCharacters(in: .whitespaces)
        guard !board.isEmpty else { return nil }
        return candidates(for: reading, in: table).first { profile in
            profile.vendor == vendor && profile.names.contains { $0.matches(board) }
        }
    }
}

/// One line of the Voltages section.
struct BoardVoltageRow: Identifiable, Equatable {
    let id: String
    let name: String
    /// The input it is on, or the chip's name for the input.
    let detail: String?
    let volts: Double?

    /// With a board: its rails whose input the chip has enabled. Without:
    /// every enabled input, as "IN<n>" at the chip's scale, with the chip's
    /// name for it beside.
    static func rows(_ reading: SuperIOVoltageReading, board: BoardVoltageProfile?) -> [BoardVoltageRow] {
        if let board {
            return board.rails.enumerated().compactMap { offset, rail in
                guard let input = reading.input(rail.input), input.present else { return nil }
                return BoardVoltageRow(id: "\(offset)-\(rail.input)", name: rail.name,
                                       detail: "IN\(rail.input)", volts: rail.volts(in: reading))
            }
        }
        return reading.inputs.filter(\.present).map { input in
            BoardVoltageRow(id: "in\(input.index)", name: "IN\(input.index)",
                            detail: input.pin.isEmpty ? nil : input.pin,
                            volts: reading.chipVolts(input.index))
        }
    }
}

/// The stored board choice (DefaultsKey.boardVoltageProfile): "" picks the
/// board automatically, "raw" shows the chip's inputs, anything else is a
/// profile id.
enum BoardVoltageChoice {
    static let automatic = ""
    static let raw = "raw"

    /// The board in use for a stored choice. A profile id that is not a
    /// candidate for this chip any more falls back to the chip's inputs.
    static func board(choice: String, reading: SuperIOVoltageReading,
                      manufacturer: String, boardName: String,
                      in table: [BoardVoltageProfile] = BoardVoltageProfile.table) -> BoardVoltageProfile? {
        switch choice {
        case automatic:
            return BoardVoltageProfile.automatic(manufacturer: manufacturer, board: boardName,
                                                 reading: reading, in: table)
        case raw:
            return nil
        default:
            return BoardVoltageProfile.candidates(for: reading, in: table).first { $0.id == choice }
        }
    }
}
