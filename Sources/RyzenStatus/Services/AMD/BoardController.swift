// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// One sensor of the motherboard's embedded controller, as the kext passes it
/// on (selector 108, kext 3.48.0).
struct BoardControllerSensor: Identifiable, Equatable, Sendable {
    /// The sensors this app has a name of its own for. The kext sends the
    /// firmware's names; another one is shown as it comes.
    enum Kind: String, CaseIterable, Sendable {
        case pump = "AIO Pump"
        case cpuCurrent = "CPU Current"
        case vrm = "VRM"
        case chipset = "Chipset"
        case tSensor = "T_Sensor"
        case waterIn = "Water In"
        case waterOut = "Water Out"
        case waterFlow = "Water Flow"
    }

    enum Value: Equatable, Sendable {
        case celsius(Double)
        case rpm(Int)
        case ampere(Int)
        /// The firmware does not say in which unit.
        case flow(Int)
        case noReading
        /// Reads 0 and has not turned since the Mac started: most likely
        /// nothing is connected. Not a speed of 0.
        case zeroSinceStart
    }

    let id: Int
    let name: String
    let value: Value

    var kind: Kind? { Kind(rawValue: name) }
}

/// What the board's controller has to say, when the board has one that the
/// kext knows.
struct BoardControllerReading: Equatable, Sendable {
    /// The kext's own states. Only `answering` comes with numbers.
    enum State: UInt64, Sendable {
        case answering = 1
        /// The boot argument -amdnoec.
        case switchedOff = 2
        /// The BIOS does not have the methods the kext looks for.
        case notFound = 3
        /// It stopped answering; the kext leaves it alone until a restart.
        case silent = 4
    }

    let state: State
    let sensors: [BoardControllerSensor]

    func value(of kind: BoardControllerSensor.Kind) -> BoardControllerSensor.Value? {
        sensors.first { $0.kind == kind }?.value
    }

    /// The same sensors with nothing to say: what stays when nobody is
    /// looking, so that an old number is never shown as a present one.
    var withoutValues: BoardControllerReading {
        BoardControllerReading(state: state, sensors: sensors.map {
            BoardControllerSensor(id: $0.id, name: $0.name, value: .noReading)
        })
    }
}

/// The answer to one question to the kext.
enum BoardControllerAnswer: Equatable, Sendable {
    /// The kext is not there yet, or did not answer. Worth asking again.
    case unavailable
    /// Not a board that the kext knows, or a kext from before 3.48.0.
    case absent
    case reading(BoardControllerReading)

    /// Nothing that this answer says can change before a restart.
    var isFinal: Bool {
        switch self {
        case .unavailable: return false
        case .absent: return true
        case .reading(let reading): return reading.state != .answering
        }
    }

    /// 32 bytes for each sensor: name (16, ends in zero), value (int32), unit
    /// (uint32: 1 °C, 2 rpm, 3 A, 4 flow), status (uint32: 0 no reading,
    /// 1 valid, 2 zero since boot) and age in ms (uint32, all ones = never).
    static let recordSize = 32
    /// A reading older than this is none, as in the kext.
    static let staleMilliseconds: UInt32 = 15_000
    /// More than any board has; the rest of a longer answer is left out.
    static let maxSensors = 32

    /// Reads the kext's answer. Whatever does not make sense in it is a sensor
    /// without a reading, never a number.
    static func parse(state: UInt64?, bytes: [UInt8]) -> BoardControllerAnswer {
        guard let state = state.flatMap(BoardControllerReading.State.init(rawValue:)) else { return .unavailable }
        let count = min(bytes.count / recordSize, maxSensors)
        let sensors = (0..<count).compactMap { index -> BoardControllerSensor? in
            let start = index * recordSize
            let name = String(decoding: bytes[start..<start + 16].prefix { $0 != 0 }, as: UTF8.self)
                .filter { $0 != "\u{FFFD}" && !$0.isNewline && $0.unicodeScalars.allSatisfy { $0.value >= 0x20 } }
                .trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { return nil }
            func word(_ offset: Int) -> UInt32 {
                (0..<4).reduce(0) { $0 | UInt32(bytes[start + offset + $1]) << (8 * UInt32($1)) }
            }
            let value = value(Int32(bitPattern: word(16)), unit: word(20), status: word(24), age: word(28))
            return BoardControllerSensor(id: index, name: name, value: state == .answering ? value : .noReading)
        }
        // An answering controller without a single sensor is no answer.
        if state == .answering, sensors.isEmpty { return .unavailable }
        return .reading(BoardControllerReading(state: state, sensors: sensors))
    }

    private static func value(_ raw: Int32, unit: UInt32, status: UInt32, age: UInt32) -> BoardControllerSensor.Value {
        guard age <= staleMilliseconds else { return .noReading }
        switch (status, unit) {
        case (1, 1) where (1...150).contains(raw): return .celsius(Double(raw))
        case (1, 2) where (0...20_000).contains(raw): return .rpm(Int(raw))
        case (1, 3) where (0...1_000).contains(raw): return .ampere(Int(raw))
        case (1, 4) where (0...0xFFFE).contains(raw): return .flow(Int(raw))
        case (2, 2), (2, 4): return .zeroSinceStart
        default: return .noReading
        }
    }
}
