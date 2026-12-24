// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import SwiftUI

/// The USB port map, audio, sleep and restart sections of the validation page.
/// Read-only: each section reports what macOS is using and why, in
/// the page's grouped-form style (a status line, then label/value rows).
/// The checks run while the page is on screen; see `SystemChecksModel`.
struct SystemChecksSections: View {
    @ObservedObject private var l10n = L10n.shared
    @ObservedObject var model: SystemChecksModel
    /// Controllers whose port list is open; kept across refreshes.
    @State private var expanded: Set<String>

    init(model: SystemChecksModel, expanded: Set<String> = []) {
        self.model = model
        _expanded = State(initialValue: expanded)
    }

    private var s: SystemChecksStrings { l10n.systemChecks }

    var body: some View {
        usbSection
        audioSection
        sleepSection
        restartSection
    }

    // MARK: - USB

    private var usbSection: some View {
        Section {
            if let report = model.usb {
                statusRow(report.level, usbSummary(report), busy: model.readingHardware) {
                    model.refreshHardware(force: true)
                }
                ForEach(Array(usbExtraFindings(report).enumerated()), id: \.offset) { _, line in
                    findingRow(line.0, line.1)
                }
                if !report.controllers.isEmpty {
                    LabeledContent(s.usbMapLabel) {
                        Text(report.mapKexts.isEmpty
                             ? s.usbNoMapKext
                             : report.mapKexts.map { "\($0.name) \($0.version)" }.joined(separator: ", "))
                    }
                }
                ForEach(report.controllers, id: \.controller.name) { result in
                    controllerGroup(result)
                }
            } else {
                pendingRow(busy: model.readingHardware) { model.refreshHardware(force: true) }
            }
        } header: {
            Text(s.usbTitle)
        } footer: {
            Text(s.usbFooter)
                .font(.caption2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func controllerGroup(_ result: USBMapDiagnostics.ControllerResult) -> some View {
        let controller = result.controller
        return HeaderDisclosureGroup(isExpanded: expandedBinding(controller.name)) {
            LabeledContent(s.usbKeysLabel) { Text(keysText(result.keySet)) }
            LabeledContent(s.usbPowerLabel) {
                if let sleep = controller.sleepCurrentLimit, let wake = controller.wakeCurrentLimit {
                    Text("\(sleep) / \(wake) mA").monospacedDigit()
                } else {
                    Text(s.usbNotSet)
                }
            }
            ForEach(controller.ports ?? [], id: \.name) { port in
                portRow(port, devices: controller.devices.filter { $0.portName == port.name })
            }
        } label: {
            HStack(spacing: 6) {
                levelIcon(result.level)
                Text(controller.name)
                Text(controller.className)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(portsText(result))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .help(s.usbPortsLabel)
            }
        }
    }

    private func portRow(_ port: USBMapDiagnostics.Port, devices: [USBMapDiagnostics.Device]) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(port.name)
                .font(.system(.body, design: .monospaced))
                .frame(width: 48, alignment: .leading)
            Text(port.connector.map(connectorText) ?? "—")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 130, alignment: .leading)
            Spacer(minLength: 8)
            Text(devices.isEmpty ? "—" : devices.map { deviceText($0.name) }.joined(separator: ", "))
                .foregroundStyle(devices.isEmpty ? .tertiary : .primary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private func expandedBinding(_ name: String) -> Binding<Bool> {
        Binding(get: { expanded.contains(name) },
                set: { open in if open { expanded.insert(name) } else { expanded.remove(name) } })
    }

    // MARK: - Audio

    private var audioSection: some View {
        Section {
            if let report = model.audio {
                statusRow(report.level, audioSummary(report), busy: model.readingHardware) {
                    model.refreshHardware(force: true)
                }
                LabeledContent(s.audioDriverLabel) {
                    Text(report.drivers.isEmpty
                         ? s.audioNone
                         : report.drivers.map { "\($0.driver.rawValue) \($0.version)" }.joined(separator: ", "))
                }
                if !report.layout.isEmpty {
                    LabeledContent(s.audioLayoutLabel) { Text(layoutText(report.layout)).monospacedDigit() }
                }
                if let codec = report.codec {
                    LabeledContent(s.audioCodecLabel) { Text(codec) }
                }
                if !report.analogOutputs.isEmpty {
                    LabeledContent(s.audioOutputsLabel) {
                        Text(outputsText(report.analogOutputs, transport: false))
                            .multilineTextAlignment(.trailing)
                    }
                }
                if !report.external.isEmpty {
                    LabeledContent(s.audioOtherLabel) {
                        Text(outputsText(report.external, transport: true))
                            .multilineTextAlignment(.trailing)
                    }
                }
                if !report.options.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(s.audioOptionsHeader)
                            .font(.caption)
                        ForEach(report.options, id: \.self) { option in
                            Text(optionText(option))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            } else {
                pendingRow(busy: model.readingHardware) { model.refreshHardware(force: true) }
            }
        } header: {
            Text(s.audioTitle)
        }
    }

    // MARK: - Sleep

    private var sleepSection: some View {
        Section {
            if let summary = model.sleep {
                let status = SleepWakeDiagnostics.status(summary)
                statusRow(SleepWakeDiagnostics.level(status), sleepSummary(summary, status), busy: model.readingSleep) {
                    model.refreshSleep(force: true)
                }
                if status == .neverSlept {
                    Text(heldByText(summary))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if summary.sleepTimerMinutes == 0 {
                    findingRow(.info, s.sleepTimerOff)
                }
                if status != .noLog {
                    countRow(s.sleepSleepsLabel, summary.sleeps)
                    countRow(s.sleepWakesLabel, summary.fullWakes)
                    countRow(s.sleepDarkWakesLabel, summary.darkWakes)
                    if summary.shortSleeps > 0 { countRow(s.sleepShortLabel, summary.shortSleeps) }
                    if !summary.failures.isEmpty { countRow(s.sleepFailuresLabel, summary.failures.count) }
                    if let top = summary.reasons.first {
                        LabeledContent(s.sleepReasonLabel) { Text(reasonText(top.reason)) }
                    }
                    if let failure = summary.failures.last {
                        Text(failure)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else if model.readingSleep {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(s.sleepReading).foregroundStyle(.secondary)
                }
            } else {
                pendingRow(busy: false) { model.refreshSleep(force: true) }
            }
        } header: {
            Text(s.sleepTitle)
        } footer: {
            Text(s.sleepFooter)
                .font(.caption2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Restart

    private var restartSection: some View {
        Section {
            if let report = model.restart {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    levelIcon(report.level)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(s.restartText(report.cause))
                        if let note = s.restartNote(report) {
                            Text(note)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(s.restartTitle)
                .accessibilityValue([s.restartText(report.cause), s.restartNote(report)]
                    .compactMap { $0 }.joined(separator: " "))
                ForEach(report.candidates, id: \.self) { findingRow(.info, s.restartText($0)) }
                if let startedAt = report.startedAt {
                    LabeledContent(s.restartStartedLabel) {
                        Text(startedAt.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened)
                            .locale(Locale(identifier: l10n.language.rawValue))))
                    }
                }
                if let name = report.panicReport {
                    LabeledContent(s.restartReportLabel) {
                        Text(name)
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                if let chipset = report.chipset {
                    LabeledContent(s.restartRecordLabel) {
                        Text(String(format: "0x%08X", chipset))
                            .monospacedDigit()
                            .textSelection(.enabled)
                    }
                }
            } else {
                pendingRow(busy: model.readingHardware) { model.refreshHardware(force: true) }
            }
        } header: {
            Text(s.restartTitle)
        } footer: {
            Text(s.restartFooter)
                .font(.caption2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Rows

    private func statusRow(_ level: SystemCheckLevel, _ text: String, busy: Bool,
                           action: @escaping () -> Void) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            levelIcon(level)
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 12)
            if busy {
                ProgressView().controlSize(.small)
            } else {
                Button(s.checkAgain, action: action)
                    .controlSize(.small)
            }
        }
    }

    private func findingRow(_ level: SystemCheckLevel, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            levelIcon(level).font(.caption)
            Text(text)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func pendingRow(busy: Bool, action: @escaping () -> Void) -> some View {
        HStack {
            Text(s.notCheckedYet).foregroundStyle(.secondary)
            Spacer()
            if busy {
                ProgressView().controlSize(.small)
            } else {
                Button(s.checkAgain, action: action).controlSize(.small)
            }
        }
    }

    private func countRow(_ label: String, _ value: Int) -> some View {
        LabeledContent(label) { Text("\(value)").monospacedDigit() }
    }

    /// SF Symbols with their HIG colors; the shape differs per level so the
    /// state never depends on color alone.
    private func levelIcon(_ level: SystemCheckLevel) -> some View {
        let symbol: String
        let color: Color
        switch level {
        case .info: symbol = "info.circle"; color = .secondary
        case .good: symbol = "checkmark.circle.fill"; color = .green
        case .check: symbol = "exclamationmark.triangle.fill"; color = .yellow
        case .problem: symbol = "xmark.octagon.fill"; color = .red
        }
        return Image(systemName: symbol)
            .foregroundStyle(color)
            .accessibilityHidden(true)
    }

    // MARK: - Text

    private func usbSummary(_ report: USBMapDiagnostics.Report) -> String {
        switch report.summary {
        case .noControllers: return s.usbNoControllers
        case .mapNotMatching(let kexts):
            return String(format: s.usbMapNotMatchingFormat, kexts.map { "\($0.name) \($0.version)" }.joined(separator: ", "))
        case .good: return s.usbGood
        case .worst(let controller, let finding): return findingText(controller, finding)
        }
    }

    /// Every finding beyond the one in the status line, worst first.
    private func usbExtraFindings(_ report: USBMapDiagnostics.Report) -> [(SystemCheckLevel, String)] {
        var lines: [(SystemCheckLevel, String)] = []
        for result in report.controllers {
            for finding in result.findings {
                if case .worst(let name, let shown) = report.summary, name == result.controller.name, shown == finding { continue }
                if case .mapNotMatching = report.summary, finding == .noMap { continue }
                lines.append((finding.level, findingText(result.controller.name, finding)))
            }
        }
        return lines.enumerated().sorted { ($1.element.0, $0.offset) < ($0.element.0, $1.offset) }.map(\.element)
    }

    private func findingText(_ controller: String, _ finding: USBMapDiagnostics.Finding) -> String {
        switch finding {
        case .noMap: return String(format: s.usbNoMapFormat, controller)
        case .tooManyPorts(let count): return String(format: s.usbTooManyFormat, controller, count)
        case .unmappedDevice(let device, let port): return String(format: s.usbUnmappedDeviceFormat, deviceText(device), port)
        case .missingPortNumber(let ports):
            return String(format: s.usbMissingNumberFormat, controller, portList(ports))
        case .portsNotCreated(let ports):
            return String(format: s.usbPortsNotCreatedFormat, controller, portList(ports))
        case .noCurrentLimits: return String(format: s.usbNoPowerLimitsFormat, controller)
        case .legacyKeysOnly: return String(format: s.usbLegacyKeysFormat, controller)
        case .currentKeysOnly: return String(format: s.usbCurrentKeysFormat, controller)
        }
    }

    /// Up to four names, then the total: "SS01, SS02, SS03, PRT1… (12)".
    private func portList(_ ports: [String]) -> String {
        guard ports.count > 4 else { return ports.joined(separator: ", ") }
        return ports.prefix(4).joined(separator: ", ") + "… (\(ports.count))"
    }

    private func portsText(_ result: USBMapDiagnostics.ControllerResult) -> String {
        guard result.controller.ports != nil else { return "—" }
        if let total = result.controller.portCount { return "\(result.mappedCount) / \(total)" }
        return "\(result.mappedCount)"
    }

    private func keysText(_ keySet: USBMapDiagnostics.KeySet) -> String {
        switch keySet {
        case .both: return s.usbKeysBoth
        case .legacyOnly: return "UsbConnector, port"
        case .currentOnly: return "usb-port-type, usb-port-number"
        case .neither: return "—"
        }
    }

    private func connectorText(_ value: Int) -> String {
        switch USBMapDiagnostics.ConnectorKind(value) {
        case .usb2: return "USB 2"
        case .usb3: return "USB 3"
        case .typeCUSB2: return "USB-C (USB 2)"
        case .typeCSwitch: return "USB-C, \(s.usbWithSwitch)"
        case .typeCNoSwitch: return "USB-C"
        case .internalPort: return s.usbInternal
        case .other(let raw): return "\(raw)"
        }
    }

    private func deviceText(_ name: String) -> String {
        name == "IOUSBHostDevice" || name == "IOUSBDevice" ? s.usbDevice : name
    }

    private func audioSummary(_ report: AudioPathDiagnostics.Report) -> String {
        switch report.status {
        case .analogWorks(let driver): return String(format: s.audioWorksFormat, "\(driver.driver.rawValue) \(driver.version)")
        case .noAnalogOutputs(let driver): return String(format: s.audioNoOutputsFormat, "\(driver.driver.rawValue) \(driver.version)")
        case .installedNotLoaded(let driver, let version):
            return String(format: s.audioInstalledFormat, "\(driver.rawValue) \(version)")
        case .noAnalogDriver:
            guard let device = report.inUse else { return s.audioNoDriverNothing }
            return String(format: s.audioNoDriverUsingFormat, "\(device.name) (\(transportText(device.transport)))")
        }
    }

    private func layoutText(_ layout: AudioPathDiagnostics.Layout) -> String {
        if let single = layout.single { return "\(single)" }
        var parts: [String] = []
        if let value = layout.bootArg { parts.append("alcid=\(value)") }
        if let value = layout.property { parts.append("layout-id \(value)") }
        if let value = layout.alcProperty { parts.append("alc-layout-id \(value)") }
        return parts.joined(separator: " · ")
    }

    private func outputsText(_ groups: [AudioPathDiagnostics.OutputGroup], transport: Bool) -> String {
        groups.map { group in
            var text = group.name
            if group.count > 1 { text += " ×\(group.count)" }
            if transport { text += " (\(transportText(group.transport)))" }
            return text
        }
        .joined(separator: "\n")
    }

    private func transportText(_ transport: AudioPathDiagnostics.Transport) -> String {
        switch transport {
        case .usb: return "USB"
        case .displayPort: return "DisplayPort"
        case .hdmi: return "HDMI"
        case .thunderbolt: return "Thunderbolt"
        case .bluetooth: return "Bluetooth"
        case .pci: return "PCI"
        case .fireWire: return "FireWire"
        case .airPlay: return "AirPlay"
        case .avb: return "AVB"
        case .builtIn, .virtual, .aggregate, .unknown: return "—"
        }
    }

    private func optionText(_ option: AudioPathDiagnostics.Option) -> String {
        switch option {
        case .appleALC: return s.optionAppleALC
        case .appleHDARootPatch: return s.optionAppleHDA
        case .hdaUniversal: return s.optionHDAUniversal
        case .simpleHDA: return s.optionSimpleHDA
        case .usbAudio: return s.optionUSB
        case .voodooHDA: return s.optionVoodooHDA
        }
    }

    private func sleepSummary(_ summary: SleepWakeDiagnostics.Summary, _ status: SleepWakeDiagnostics.Status) -> String {
        switch status {
        case .noLog: return s.sleepNoLog
        case .neverSlept:
            if summary.coversWindow { return s.sleepNeverSlept }
            let date = (summary.coveredFrom ?? summary.windowStart)
                .formatted(Date.FormatStyle(date: .abbreviated, time: .omitted)
                    .locale(Locale(identifier: l10n.language.rawValue)))
            return String(format: s.sleepNeverSleptSinceFormat, date)
        case .failures: return s.sleepFailures
        case .wakesOften(_, let reason): return String(format: s.sleepWakesOftenFormat, reasonText(reason))
        case .normal: return s.sleepNormal
        }
    }

    private func heldByText(_ summary: SleepWakeDiagnostics.Summary) -> String {
        let holders = summary.holders.filter { $0.seconds > 0 }.prefix(3)
        guard !holders.isEmpty else { return s.sleepNoHolder }
        let names = holders.map { $0.isAudio ? "\($0.process) (\(s.sleepAudioNote))" : $0.process }
        return String(format: s.sleepHeldByFormat, names.joined(separator: ", "))
    }

    /// The raw code from the log, with a plain description when it is a known family.
    private func reasonText(_ reason: String) -> String {
        let upper = reason.uppercased()
        let description: String?
        if upper.hasPrefix("XHC") || upper.hasPrefix("EHC") || upper.hasPrefix("OHC") || upper.hasPrefix("USB") {
            description = s.reasonUSB
        } else if upper.hasPrefix("RTC") {
            description = s.reasonScheduled
        } else if upper.hasPrefix("PWRB") {
            description = s.reasonPowerButton
        } else if ["GLAN", "ARPT", "WIFIBT", "LAN", "ETH"].contains(where: upper.hasPrefix) {
            description = s.reasonNetwork
        } else if upper.hasPrefix("GPP") || upper.hasPrefix("PEG") || upper.hasPrefix("RP") {
            description = s.reasonPCIe
        } else if upper.contains("SLEEPTIMER") {
            description = s.reasonTimer
        } else {
            description = nil
        }
        return description.map { "\(reason) (\($0))" } ?? reason
    }
}

extension SystemChecksStrings {
    func restartText(_ cause: RestartDiagnostics.Cause) -> String {
        switch cause {
        case .normal: return restartNormal
        case .kernelPanic: return restartPanic
        case .powerButton: return restartPowerButton
        case .resetButton: return restartResetButton
        case .overheating: return restartOverheating
        case .watchdog: return restartWatchdog
        case .processorError: return restartProcessorError
        case .powerLoss: return restartPowerLoss
        case .unknown: return restartUnknown
        }
    }

    /// Where the answer comes from, or why there is none.
    func restartNote(_ report: RestartDiagnostics.Report) -> String? {
        switch report.cause {
        case .normal, .kernelPanic: return nil
        case .powerButton, .resetButton, .overheating, .watchdog, .processorError: return restartRecordedNote
        case .powerLoss: return restartPowerLossNote
        case .unknown:
            if report.endedInOrder == nil { return restartNoRecordNote }
            if !report.panicReportsRead { return restartNoReportsNote }
            return report.candidates.isEmpty ? restartAbruptNote : restartSeveralNote
        }
    }
}
