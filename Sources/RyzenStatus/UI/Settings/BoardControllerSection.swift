// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import SwiftUI

/// A sensor of the board's controller in words: what the rows show and what
/// VoiceOver says, in one place.
struct BoardControllerRow: Identifiable, Equatable {
    let id: Int
    let name: String
    let value: String
    let icon: String
    /// A number, as opposed to words that say why there is none.
    let isNumber: Bool

    init(_ sensor: BoardControllerSensor, strings: BoardControllerStrings, unit: TemperatureUnit) {
        id = sensor.id
        name = strings.name(of: sensor)
        icon = Self.icon(of: sensor.kind)
        switch sensor.value {
        case .celsius(let degrees):
            // The controller counts whole degrees: a decimal would be made up.
            value = MetricFormat.temperature(degrees, unit: unit)
            isNumber = true
        case .rpm(let rpm):
            value = "\(rpm) RPM"
            isNumber = true
        case .ampere(let ampere):
            value = "\(ampere) A"
            isNumber = true
        case .flow(let flow):
            value = "\(flow)"
            isNumber = true
        case .noReading:
            value = strings.noReading
            isNumber = false
        case .zeroSinceStart:
            value = strings.zeroSinceStart
            isNumber = false
        }
    }

    private static func icon(of kind: BoardControllerSensor.Kind?) -> String {
        switch kind {
        case .pump, .waterFlow: return "drop"
        case .cpuCurrent: return "waveform.path.ecg"
        case .vrm, .chipset, .tSensor, .waterIn, .waterOut, nil: return "thermometer.medium"
        }
    }
}

/// One sensor, as a row of a Settings page.
struct BoardControllerRowView: View {
    let row: BoardControllerRow

    var body: some View {
        HStack {
            Image(systemName: row.icon)
                .frame(width: 24)
                .foregroundColor(.secondary)
                .accessibilityHidden(true)
            Text(row.name)
            Spacer()
            Text(row.value)
                .font(row.isNumber ? .system(.body, design: .monospaced) : .body)
                .foregroundColor(row.isNumber ? .primary : .secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.name)
        .accessibilityValue(row.value)
    }
}

/// Settings > Sensors: what the board's embedded controller measures (kext
/// 3.48.0). Built like the page's other groups. When the controller does not
/// answer, one line says why in place of the rows.
struct BoardControllerSection: View {
    let reading: BoardControllerReading
    let strings: BoardControllerStrings
    let unit: TemperatureUnit
    /// The page's own sensor count wording, for the header.
    let sensorCount: (Int) -> String
    @Binding var isExpanded: Bool

    var body: some View {
        let explanation = strings.explanation(of: reading.state)
        Section {
            HeaderDisclosureGroup(isExpanded: $isExpanded) {
                if let explanation {
                    Text(explanation)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    ForEach(reading.sensors) { sensor in
                        BoardControllerRowView(row: BoardControllerRow(sensor, strings: strings, unit: unit))
                    }
                    Text(footer)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } label: {
                HStack {
                    Image(systemName: "sensor")
                        .foregroundColor(.mint)
                        .accessibilityHidden(true)
                    Text(strings.title)
                        .font(.headline)
                    Spacer()
                    Text(explanation == nil ? sensorCount(reading.sensors.count) : strings.noReading)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        }
    }

    private var footer: String {
        if case .flow? = reading.value(of: .waterFlow) { return strings.footer + " " + strings.flowUnit }
        return strings.footer
    }
}

/// Settings > Fans: the AIO pump, which the fan chip does not list. A view of
/// its own, so a new reading redraws this row and not the page's sliders.
struct BoardPumpSection: View {
    @ObservedObject private var controller = BoardControllerService.shared
    @ObservedObject private var l10n = L10n.shared

    var body: some View {
        if let pump = controller.reading?.sensors.first(where: { $0.kind == .pump }),
           let state = controller.reading?.state {
            let strings = FeatureStrings.boardController(l10n.language)
            Section {
                VStack(alignment: .leading, spacing: 2) {
                    BoardControllerRowView(row: BoardControllerRow(pump, strings: strings, unit: .celsius))
                    Text(strings.explanation(of: state) ?? strings.pumpCaption)
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 2)
            } header: {
                Text(strings.title)
                    .font(.system(size: 11, weight: .semibold))
                    .textCase(nil)
            }
        }
    }
}
