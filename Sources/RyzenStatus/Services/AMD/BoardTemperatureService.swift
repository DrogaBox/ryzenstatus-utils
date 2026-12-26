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

/// The temperature of a memory module that has a sensor (selector 116).
struct MemoryModuleTemperature: Identifiable, Equatable, Sendable {
    /// Its place on the memory bus, 0 to 7.
    let id: Int
    /// 0 when there is no reading.
    let celsius: Double

    /// The module's address on the bus, as other tools show it. Which socket
    /// of the board that is, the board does not say.
    var address: String { String(format: "0x%02X", 0x50 + id) }

    /// 16 bytes for each: slot (uint32), DDR generation (uint32, 4 or 5),
    /// thousandths of a degree (int32, 0 = no reading) and age in ms (uint32).
    static let recordSize = 16
    static let maxModules = 8
    /// A reading older than this is none, as in the kext.
    static let staleMilliseconds: UInt32 = 15_000

    /// Nil when it is not that answer; empty before the kext's first pass.
    static func parse(_ bytes: [UInt8]) -> [MemoryModuleTemperature]? {
        guard bytes.count.isMultiple(of: recordSize) else { return nil }
        var modules: [MemoryModuleTemperature] = []
        for start in stride(from: 0, to: bytes.count, by: recordSize) {
            func word(_ offset: Int) -> UInt32 {
                (0..<4).reduce(0) { $0 | UInt32(bytes[start + offset + $1]) << (8 * UInt32($1)) }
            }
            let slot = Int(word(0)), milli = Int32(bitPattern: word(8))
            guard slot < maxModules, !modules.contains(where: { $0.id == slot }), [4, 5].contains(word(4)) else { return nil }
            let valid = (1_000..<125_000).contains(milli) && word(12) <= staleMilliseconds
            modules.append(MemoryModuleTemperature(id: slot, celsius: valid ? Double(milli) / 1_000 : 0))
        }
        return modules
    }
}

/// Both for Settings > Sensors, asked by the page's own timer. The kext reads
/// the chip every five seconds whether somebody asks or not, and the memory
/// modules only while it is asked.
@MainActor
final class BoardTemperatureService: ObservableObject {
    static let shared = BoardTemperatureService()

    /// Empty without a kext that lists them or a chip that has any.
    @Published private(set) var inputs: [BoardTemperature] = []
    /// Empty unless the kext was told to read them and one has a sensor.
    @Published private(set) var modules: [MemoryModuleTemperature] = []
    private var askModules = true
    private var inFlight = false

    private init() {}

    func refresh() {
        guard !inFlight else { return }
        inFlight = true
        let askModules = self.askModules
        Task.detached(priority: .utility) {
            let next = ProcessorModel.shared.getBoardTemperatures()
            let modules = askModules ? ProcessorModel.shared.getMemoryModules() : nil
            await MainActor.run {
                self.inFlight = false
                // What the kext does not read now it does not read before the
                // next start either.
                self.askModules = modules != nil
                if self.inputs != next { self.inputs = next }
                let measured = (modules ?? []).filter { $0.celsius > 0 }
                if self.modules != measured { self.modules = measured }
            }
        }
    }
}
