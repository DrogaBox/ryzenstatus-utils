// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// The Super I/O analog inputs for Settings > Sensors. Read only while that
/// page is on screen: the page's existing one-second timer calls refresh(),
/// and the kext reads the inputs only while it keeps being asked (selector
/// 105), in the same pass as the fans. Nothing runs when the page is closed.
@MainActor
final class BoardVoltageService: ObservableObject {
    static let shared = BoardVoltageService()

    /// nil without a kext that reads voltages (3.44.0+) or without a chip
    /// that has analog inputs.
    @Published private(set) var reading: SuperIOVoltageReading?

    private var pins: [String] = []
    private var pinsChip: UInt16?
    private var inFlight = false

    private init() {}

    func refresh() {
        guard !inFlight else { return }
        inFlight = true
        let known = pins
        Task.detached(priority: .utility) {
            let next = ProcessorModel.shared.getSuperIOVoltages(knownPins: known)
            await MainActor.run {
                self.inFlight = false
                if let next, self.pinsChip != next.chipID || self.pins.count != next.inputs.count {
                    self.pins = next.inputs.map(\.pin)
                    self.pinsChip = next.chipID
                }
                if self.reading != next { self.reading = next }
            }
        }
    }
}
