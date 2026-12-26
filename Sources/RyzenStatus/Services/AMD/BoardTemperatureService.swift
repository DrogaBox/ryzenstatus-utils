// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// One temperature input of the motherboard's Super I/O chip (selector 107,
/// kext 3.47.0).
struct BoardTemperature: Identifiable, Equatable, Sendable {
    enum Role: UInt32, Sendable { case other = 0, cpu = 1, motherboard = 2 }

    /// Its place in the chip's list.
    let id: Int
    /// The chip's name for the input: SYSTIN, CPUTIN, "Thermistor 1"…
    let name: String
    /// 0 when the input has no reading that makes sense.
    let celsius: Int
    let role: Role

    /// 24 bytes for each input: name (16, ends in zero), °C (uint32, 0 = no
    /// reading) and role (uint32).
    static let recordSize = 24
    /// More than any chip has.
    static let maxInputs = 16

    /// Nil when it is not that answer. Other kexts used 107 for something
    /// else, eight bytes for each input.
    static func parse(_ bytes: [UInt8]) -> [BoardTemperature]? {
        guard !bytes.isEmpty, bytes.count.isMultiple(of: recordSize) else { return nil }
        var inputs: [BoardTemperature] = []
        for start in stride(from: 0, to: bytes.count, by: recordSize) {
            func word(_ offset: Int) -> UInt32 {
                (0..<4).reduce(0) { $0 | UInt32(bytes[start + offset + $1]) << (8 * UInt32($1)) }
            }
            let name = bytes[start..<start + 16].prefix { $0 != 0 }
            guard (1...15).contains(name.count), name.allSatisfy({ (0x20...0x7E).contains($0) }),
                  let role = Role(rawValue: word(20)) else { return nil }
            let celsius = word(16)
            inputs.append(BoardTemperature(id: inputs.count, name: String(decoding: name, as: UTF8.self),
                                           celsius: (1...124).contains(celsius) ? Int(celsius) : 0, role: role))
        }
        return inputs
    }

    /// The inputs that are a row of their own: with a reading, and not one the
    /// page has already. The motherboard's is the key Te0D, and the TMPIN1 of
    /// an ITE chip is the processor's temperature, which the kext itself
    /// writes there for the fan curves of the BIOS.
    static func rows(_ inputs: [BoardTemperature], motherboardShown: Bool) -> [BoardTemperature] {
        inputs.filter {
            $0.celsius > 0
                && !(motherboardShown && $0.role == .motherboard)
                && !($0.role == .cpu && $0.name == "TMPIN1")
        }
    }
}

/// Those inputs for Settings > Sensors, asked by the page's own timer. The
/// kext reads the chip every five seconds whether somebody asks or not.
@MainActor
final class BoardTemperatureService: ObservableObject {
    static let shared = BoardTemperatureService()

    /// Empty without a kext that lists them or a chip that has any.
    @Published private(set) var inputs: [BoardTemperature] = []
    private var inFlight = false

    private init() {}

    func refresh() {
        guard !inFlight else { return }
        inFlight = true
        Task.detached(priority: .utility) {
            let next = ProcessorModel.shared.getBoardTemperatures()
            await MainActor.run {
                self.inFlight = false
                if self.inputs != next { self.inputs = next }
            }
        }
    }
}
