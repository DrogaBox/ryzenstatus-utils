// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import SwiftUI

/// Settings > Sensors: the motherboard's voltages from its Super I/O chip
/// (kext 3.44.0). Built like the page's other groups: a header row that
/// opens and closes it, label and value rows, then the board picker and a
/// caption. A reading the chip does not have shows a dash, never 0 V.
struct BoardVoltagesSection: View {
    let reading: SuperIOVoltageReading
    let strings: BoardVoltageStrings
    /// The page's own sensor count wording, for the header.
    let sensorCount: (Int) -> String
    @Binding var choice: String
    @Binding var isExpanded: Bool

    private var identity: ProcessorModel.IdentityCache { ProcessorModel.shared.identityCache }

    var body: some View {
        let automatic = BoardVoltageProfile.automatic(manufacturer: identity.boardVendor,
                                                      board: identity.boardName, reading: reading)
        let board = BoardVoltageChoice.board(choice: choice, reading: reading,
                                             manufacturer: identity.boardVendor, boardName: identity.boardName)
        let rows = BoardVoltageRow.rows(reading, board: board)
        let candidates = BoardVoltageProfile.candidates(for: reading)

        Section {
            HeaderDisclosureGroup(isExpanded: $isExpanded) {
                ForEach(rows) { row in
                    HStack {
                        Image(systemName: "bolt.horizontal")
                            .frame(width: 24)
                            .foregroundColor(.secondary)
                        Text(row.name)
                        if let detail = row.detail {
                            Text(detail)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Text(row.volts.map { MetricFormat.fixed($0, decimals: 3, unit: "V") } ?? "—")
                            .font(.system(.body, design: .monospaced))
                    }
                    .accessibilityElement(children: .combine)
                }

                if !candidates.isEmpty {
                    Picker(strings.motherboard, selection: $choice) {
                        Text(automatic.map { String(format: strings.automaticFormat, $0.title) } ?? strings.automatic)
                            .tag(BoardVoltageChoice.automatic)
                        Text(strings.chipInputs).tag(BoardVoltageChoice.raw)
                        Divider()
                        ForEach(candidates) { profile in
                            Text(profile.title).tag(profile.id)
                        }
                    }
                    .pickerStyle(.menu)
                }

                Text(footer(board: board))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } label: {
                HStack {
                    Image(systemName: "bolt.horizontal")
                        .foregroundColor(.yellow)
                    Text(strings.title)
                        .font(.headline)
                    Spacer()
                    Text(sensorCount(rows.count))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        }
    }

    private func footer(board: BoardVoltageProfile?) -> String {
        let chip = SuperIOVoltageFamily.chipName(reading.chipID)
            .map { String(format: strings.chipFormat, $0) }
        guard let board else {
            return [chip, strings.rawFooter].compactMap { $0 }.joined(separator: " ")
        }
        let source = board.isFromLmSensors ? "lm-sensors" : "LibreHardwareMonitor"
        return [chip, String(format: strings.boardFooterFormat, source)].compactMap { $0 }.joined(separator: " ")
    }
}
