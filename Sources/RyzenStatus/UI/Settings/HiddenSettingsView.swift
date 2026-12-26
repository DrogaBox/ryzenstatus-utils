// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import SwiftUI

/// Settings › Hidden macOS settings. Every row shows what macOS has now, also
/// when something else changed it, and nothing changes without a click.
struct HiddenSettingsView: View {
    @ObservedObject private var l10n = L10n.shared
    @ObservedObject private var service = HiddenSettingsService.shared
    @Environment(\.controlActiveState) private var controlActiveState

    /// Where a slider was left, until it is applied.
    @State private var drafts: [HiddenSetting: Double] = [:]
    /// What waits for the alert.
    @State private var request: Request?
    @State private var confirmingUndoAll = false
    @State private var offered = Set(HiddenSetting.allCases).subtracting([.switcherAllDisplays])

    private enum Action {
        case apply(HiddenSettingValue)
        case undo
    }

    private struct Request {
        let setting: HiddenSetting
        let action: Action
        let owed: HiddenSettingRow.Owed
    }

    private var strings: HiddenSettingsStrings { FeatureStrings.hiddenSettings(l10n.language) }
    private var isTested: Bool { HiddenSettingsSupport.isTested(service.version) }

    var body: some View {
        Form {
            Section {
                caption(strings.intro)
                if !isTested {
                    Label(String(format: strings.untestedFormat,
                                 HiddenSettingsSupport.testedVersions.map(\.text).joined(separator: ", "),
                                 service.version.text),
                          systemImage: "info.circle")
                        .font(.caption)
                }
            }

            section(strings.sectionDock, [.dockDelay, .dockSpeed, .dockSizeLocked])
            section(strings.sectionSpaces, [.switcherAllDisplays, .spaceDragDelay])
            section(strings.sectionFinder, [.finderFullPath, .finderQuit, .noNetworkStores])
            section(strings.sectionScreenshots, [.screenshotsWithoutDate])

            Section {
                Button(strings.undoAll) { confirmingUndoAll = true }
                    .disabled(!service.owesAnything || isBusy)
                caption(strings.undoAllCaption)
                if let notice = service.notice, notice.setting == nil { result(notice.message) }
            }
        }
        .formStyle(.grouped)
        .onAppear { refresh() }
        // It may have been changed from a terminal in the meantime.
        .onChange(of: controlActiveState) { _, state in
            if state == .key { refresh() }
        }
        .onChange(of: service.changing) { old, new in
            if let old, new == nil { drafts[old] = nil }
        }
        .alert(request.map(alertTitle) ?? "",
               isPresented: Binding(get: { request != nil }, set: { if !$0 { request = nil } }),
               presenting: request) { request in
            Button(l10n.s.uninstallerCancel, role: .cancel) { drafts[request.setting] = nil }
            Button(alertButton(request)) { perform(request) }
        } message: { request in
            Text(alertMessage(request))
        }
        .alert(strings.undoAll, isPresented: $confirmingUndoAll) {
            Button(l10n.s.uninstallerCancel, role: .cancel) {}
            Button(strings.undoAll) {
                drafts = [:]
                service.undoAll()
            }
        } message: {
            Text(strings.undoAllConfirm)
        }
        .sheet(isPresented: Binding(get: { service.question != nil }, set: { _ in })) { questionSheet }
    }

    private var isBusy: Bool { service.isWorking || service.question != nil }

    private func refresh() {
        let displays = NSScreen.screens.count
        let replaced = AppSwitcher.launchTakeoverIDs()
            .contains(SwitcherNativeSymbolicHotKey.commandTab.rawValue)
        offered = Set(HiddenSetting.allCases.filter {
            HiddenSettingsSupport.offers($0, displays: displays, replacesCommandTab: replaced)
        })
        service.refresh()
    }

    // MARK: Rows

    private func section(_ title: String, _ settings: [HiddenSetting]) -> some View {
        Section(title) {
            ForEach(settings) { setting in
                let row = service.rows[setting]
                // One that has no use now stays in sight while it is owed.
                if offered.contains(setting) || (row?.owed ?? .nothing) != .nothing {
                    switch setting.preference.kind {
                    case .toggle: toggle(setting, row)
                    case .number(let range, let step, let usual):
                        slider(setting, row, range: range, step: step, usual: usual)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func toggle(_ setting: HiddenSetting, _ row: HiddenSettingRow?) -> some View {
        Toggle(isOn: Binding(
            get: { row?.shown == .value(.on) },
            // Turning back what RyzenStatus did is undoing it.
            set: { ask(row?.owed == .undo ? .undo : .apply($0 ? .on : .off), setting) })) {
            VStack(alignment: .leading, spacing: 2) {
                Text(strings.name(of: setting))
                caption(strings.caption(of: setting))
            }
        }
        .disabled(isBusy || !(canBeSet(setting, row) || row?.owed == .undo))

        let canUndo = row?.owed == .changedOutside || row?.owed == .lost
        if canUndo || hasMore(setting, row) {
            HStack {
                VStack(alignment: .leading, spacing: 2) { more(setting, row) }
                Spacer()
                if service.changing == setting { ProgressView().controlSize(.small) }
                if canUndo { undoButton(setting) }
            }
        }
    }

    @ViewBuilder
    private func slider(_ setting: HiddenSetting, _ row: HiddenSettingRow?,
                        range: ClosedRange<Double>, step: Double, usual: Double) -> some View {
        let stored = storedNumber(row)
        let position = drafts[setting] ?? min(max(stored ?? usual, range.lowerBound), range.upperBound)
        Slider(value: Binding(
            get: { position },
            // No `step`, which draws a mark for each one.
            set: { drafts[setting] = HiddenSettingsSupport.snapped($0, to: step) }), in: range) {
            Text(strings.name(of: setting))
        } minimumValueLabel: {
            Text(setting == .dockSpeed ? strings.fastest : text(range.lowerBound, for: setting)).font(.caption2)
        } maximumValueLabel: {
            Text(setting == .dockSpeed ? strings.usualSpeed : text(range.upperBound, for: setting)).font(.caption2)
        }
        .accessibilityValue(valueText(setting, row))
        .disabled(isBusy || !canBeSet(setting, row))

        HStack {
            VStack(alignment: .leading, spacing: 2) {
                caption(strings.caption(of: setting))
                more(setting, row)
            }
            Spacer()
            if service.changing == setting { ProgressView().controlSize(.small) }
            Text(valueText(setting, row))
                .monospacedDigit()
                .foregroundStyle(.secondary)
            if let draft = drafts[setting], let shown = row?.shown,
               !HiddenSettingsSupport.has(shown, .number(draft)) {
                Button(strings.apply) { ask(.apply(.number(draft)), setting) }
                    .accessibilityLabel(spoken(strings.apply, setting))
                    .disabled(isBusy || !canBeSet(setting, row))
            }
            if (row?.owed ?? .nothing) != .nothing { undoButton(setting) }
        }
    }

    private func undoButton(_ setting: HiddenSetting) -> some View {
        Button(strings.undo) { ask(.undo, setting) }
            .accessibilityLabel(spoken(strings.undo, setting))
            .disabled(isBusy)
    }

    /// VoiceOver reads a button apart from its row, and several say the same.
    private func spoken(_ action: String, _ setting: HiddenSetting) -> String {
        "\(action), \(strings.name(of: setting))"
    }

    private func canBeSet(_ setting: HiddenSetting, _ row: HiddenSettingRow?) -> Bool {
        row?.canBeSet(tested: isTested, offered: offered.contains(setting)) ?? false
    }

    private func storedNumber(_ row: HiddenSettingRow?) -> Double? {
        guard case .value(.number(let number)) = row?.shown else { return nil }
        return number
    }

    /// Where the slider was left, or what macOS has, also out of the limits.
    private func valueText(_ setting: HiddenSetting, _ row: HiddenSettingRow?) -> String {
        if let number = drafts[setting] ?? storedNumber(row) { return text(number, for: setting) }
        return row?.shown == .macOSDefault ? strings.macOSDefault : ""
    }

    private func text(_ number: Double, for setting: HiddenSetting) -> String {
        let locale = Locale(identifier: l10n.language.rawValue)
        // A share of the time macOS takes, not a time.
        if setting == .dockSpeed {
            return number.formatted(.percent.precision(.fractionLength(0)).locale(locale))
        }
        return String(format: strings.secondsFormat,
                      number.formatted(.number.precision(.fractionLength(0...2)).locale(locale)))
    }

    // MARK: Under a row

    private func hasMore(_ setting: HiddenSetting, _ row: HiddenSettingRow?) -> Bool {
        note(setting, row) != nil || service.notice?.setting == setting || service.changing == setting
    }

    @ViewBuilder
    private func more(_ setting: HiddenSetting, _ row: HiddenSettingRow?) -> some View {
        if let note = note(setting, row) { caption(note) }
        if let notice = service.notice, notice.setting == setting { result(notice.message) }
    }

    /// Why a row cannot be changed, or what to know before touching it.
    private func note(_ setting: HiddenSetting, _ row: HiddenSettingRow?) -> String? {
        guard let row else { return nil }
        switch row.state {
        case .unreadable: return strings.unreadable
        case .managed: return strings.managed
        case .stored: break
        }
        switch row.owed {
        case .changedOutside: return strings.changedOutside
        case .lost: return strings.lost
        case .undo: return offered.contains(setting) ? nil : strings.onlyUndo
        case .nothing: return row.shown == .notUnderstood ? strings.notUnderstood : nil
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func result(_ message: HiddenSettingsService.Message) -> some View {
        if message == .allBack {
            caption(strings.allBack)
        } else if let text = failure(message) {
            // Orange text this small is hard to read on white.
            Label {
                Text(text).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            .font(.caption)
        }
    }

    private func failure(_ message: HiddenSettingsService.Message) -> String? {
        switch message {
        case .allBack: return nil
        case .someLeft: return strings.someLeft
        case .ranOut: return strings.ranOut
        case .outcome(.notSaved): return strings.notSaved
        case .outcome(.notWritten): return strings.notWritten
        case .outcome(.notRestarted): return strings.notRestarted
        case .outcome(.restartOwed): return strings.restartOwed
        case .outcome(.stuck): return strings.stuck
        // The note of the row says why.
        case .outcome(.leftAlone), .outcome(.changedOutside), .outcome(.done), .outcome(.trying): return nil
        }
    }

    // MARK: Asking first

    /// A change that restarts nothing and writes over nobody's choice is done
    /// at once.
    private func ask(_ action: Action, _ setting: HiddenSetting) {
        let request = Request(setting: setting, action: action, owed: service.rows[setting]?.owed ?? .nothing)
        let isPlain = request.owed == .nothing || request.owed == .undo
        if setting.restarts == nil, isPlain { perform(request) } else { self.request = request }
    }

    private func perform(_ request: Request) {
        // The alert said what is written over.
        let replacing = request.owed == .changedOutside || request.owed == .lost
        switch request.action {
        case .apply(let value): service.apply(value, to: request.setting, replacing: replacing)
        case .undo: service.undo(request.setting, replacing: replacing)
        }
    }

    private func alertTitle(_ request: Request) -> String {
        switch (request.owed, request.setting.restarts) {
        case (.changedOutside, _): return strings.replaceTitle
        case (.lost, _): return strings.lost
        case (_, .finder): return strings.restartFinderTitle
        default: return strings.restartDockTitle
        }
    }

    private func alertButton(_ request: Request) -> String {
        switch (request.owed, request.setting.restarts) {
        case (.changedOutside, _): return strings.replace
        case (.lost, _): return strings.undo
        case (_, .finder): return strings.restartFinder
        default: return strings.restartDock
        }
    }

    private func alertMessage(_ request: Request) -> String {
        var parts: [String] = []
        switch (request.owed, request.action) {
        case (.changedOutside, .apply): parts.append(strings.replaceBody)
        case (.changedOutside, .undo): parts.append(strings.replaceUndoBody)
        case (.lost, _): parts.append(strings.lostUndoBody)
        default: break
        }
        if let process = request.setting.restarts {
            var restart = process == .dock ? strings.restartDockBody : strings.restartFinderBody
            if case .apply = request.action {
                restart += "\n\n" + String(format: strings.trialNoticeFormat, HiddenSettingsSupport.trialSeconds)
            }
            parts.append(restart)
        }
        return parts.joined(separator: "\n\n")
    }

    // MARK: Keeping it

    private var questionSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(strings.keepTitle).font(.headline)
            if let question = service.question {
                Text(strings.name(of: question.setting))
                Text(strings.keepBody)
                    .fixedSize(horizontal: false, vertical: true)
                Text(String(format: strings.timeLeftFormat, question.seconds))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button(strings.undo) { service.answer(keep: false) }
                    .keyboardShortcut(.cancelAction)
                Button(strings.keep) { service.answer(keep: true) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 380)
        .interactiveDismissDisabled()
    }
}
