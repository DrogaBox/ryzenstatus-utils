// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import Combine
import Foundation
import os

/// What the hidden settings page shows and does. It holds nothing at rest:
/// the rows are read when the page asks, and the only clock is the one that
/// counts down while a change waits to be kept. Main thread, except the
/// engine's work.
final class HiddenSettingsService: ObservableObject {
    static let shared = HiddenSettingsService(
        engine: HiddenSettingsEngine(defaults: .standard, store: .live, system: .live))

    /// A change that restarted the Dock or the Finder, waiting to be kept.
    struct Question: Equatable {
        let setting: HiddenSetting
        var seconds: Int
    }

    enum Message: Equatable {
        case outcome(HiddenSettingsEngine.Outcome)
        /// Nobody kept the change in time.
        case ranOut
        case allBack
        case someLeft
    }

    struct Notice: Equatable {
        /// Nil for one about the whole page.
        let setting: HiddenSetting?
        let message: Message
    }

    @Published private(set) var rows: [HiddenSetting: HiddenSettingRow] = [:]
    @Published private(set) var isWorking = false
    /// The option being changed, nil while everything goes back at once.
    @Published private(set) var changing: HiddenSetting?
    @Published private(set) var question: Question?
    @Published private(set) var notice: Notice?

    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "ryzenstatus",
                                    category: "hidden-settings")
    private let engine: HiddenSettingsEngine
    private let worker = DispatchQueue(label: "com.ryzenstatus.utils.hidden-settings.page", qos: .userInitiated)
    private var watch: HiddenSettingWatch?
    private var countdown: Timer?

    init(engine: HiddenSettingsEngine) { self.engine = engine }

    deinit { countdown?.invalidate() }

    var version: HiddenSettingsSupport.MacOSVersion { engine.version }

    var owesAnything: Bool { rows.values.contains { $0.owed != .nothing } }

    // MARK: The page

    /// Reads what macOS has now.
    func refresh() {
        worker.async { [self] in
            let rows = engine.rows()
            DispatchQueue.main.async { [self] in self.rows = rows }
        }
    }

    func apply(_ value: HiddenSettingValue, to setting: HiddenSetting, replacing: Bool) {
        run(setting) { [engine] in engine.apply(value, to: setting, replacing: replacing) }
    }

    func undo(_ setting: HiddenSetting, replacing: Bool) {
        run(setting) { [engine] in engine.undo(setting, replacing: replacing) }
    }

    func undoAll() {
        guard begin() else { return }
        worker.async { [self] in
            let report = engine.undoAll()
            let rows = engine.rows()
            DispatchQueue.main.async { [self] in
                self.rows = rows
                isWorking = false
                let message: Message
                if !report.failed.isEmpty || !report.leftAlone.isEmpty {
                    message = .someLeft
                } else {
                    message = report.restartOwed.isEmpty ? .allBack : .outcome(.restartOwed)
                }
                notice = Notice(setting: nil, message: message)
            }
        }
    }

    /// The answer to the question a restart leaves open.
    func answer(keep: Bool) {
        guard let setting = question?.setting else { return }
        stopCountdown()
        run(setting) { [engine] in keep ? engine.keep() : engine.giveUpTrial() }
    }

    private func begin() -> Bool {
        guard !isWorking, question == nil else { return false }
        isWorking = true
        notice = nil
        return true
    }

    private func run(_ setting: HiddenSetting, saying message: Message? = nil,
                     _ change: @escaping () -> HiddenSettingsEngine.Outcome) {
        guard begin() else { return }
        changing = setting
        worker.async { [self] in
            let outcome = change()
            let rows = engine.rows()
            DispatchQueue.main.async { [self] in
                self.rows = rows
                isWorking = false
                changing = nil
                switch outcome {
                case .trying(let setting, let deadline): ask(about: setting, until: deadline)
                case .done: notice = message.map { Notice(setting: setting, message: $0) }
                default: notice = Notice(setting: setting, message: .outcome(outcome))
                }
            }
        }
    }

    // MARK: The countdown

    private func ask(about setting: HiddenSetting, until deadline: Date) {
        watch = HiddenSettingWatch(deadline: deadline,
                                   processID: setting.restarts.flatMap(engine.processID(of:)),
                                   mayBeQuit: setting == .finderQuit)
        question = Question(setting: setting, seconds: HiddenSettingsSupport.trialSeconds)
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        // Also while a menu is open or a window is being moved.
        RunLoop.main.add(timer, forMode: .common)
        countdown = timer
    }

    private func tick() {
        guard let setting = question?.setting, let process = setting.restarts,
              let verdict = watch?.tick(now: Date(), processID: engine.processID(of: process)) else { return }
        switch verdict {
        case .waiting(let seconds):
            question?.seconds = seconds
        case .ranOut:
            stopCountdown()
            run(setting, saying: .ranOut) { [engine] in engine.giveUpTrial() }
        case .keepsClosing:
            stopCountdown()
            run(setting, saying: .outcome(.notRestarted)) { [engine] in engine.giveUpTrial() }
        }
    }

    private func stopCountdown() {
        countdown?.invalidate()
        countdown = nil
        watch = nil
        question = nil
    }

    // MARK: Without the page

    /// Undoes a change that nobody answered before the app closed. The only
    /// thing done at launch, and only when something is saved.
    static func recoverAtLaunch() {
        guard HiddenSettingsEngine.owesAnything(in: .live) else { return }
        shared.worker.async { shared.engine.recover() }
    }

    /// The app quits while a change waits for its answer: it is undone now
    /// instead of at the next launch.
    static func finishBeforeTermination() {
        guard HiddenSettingsEngine.hasTrial(in: .live) else { return }
        // The reason is there when macOS is logging out, restarting or
        // shutting down. The next Dock and Finder read the value then.
        let reason = NSAppleEventManager.shared().currentAppleEvent?
            .attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason))
        shared.engine.giveUpTrial(restarting: reason == nil)
    }

    /// Uninstalling the feature puts everything back. Installing it, or a
    /// launch with it installed, touches nothing.
    static func syncWithAvailability() {
        guard !AppFeature.hiddenSettings.isAvailable, HiddenSettingsEngine.owesAnything(in: .live) else { return }
        shared.stopCountdown()
        shared.worker.async {
            if !shared.engine.undoAll(removing: true).failed.isEmpty { log.error("some options could not be put back") }
        }
    }

    /// Puts everything back before the app's preferences are deleted, waiting
    /// for it. False when something RyzenStatus wrote is still there.
    static func restoreForRemoval() -> Bool {
        guard HiddenSettingsEngine.owesAnything(in: .live) else { return true }
        let report = shared.engine.undoAll(removing: true)
        shared.engine.tidy()
        return report.failed.isEmpty
    }
}

/// `RyzenStatus --restore-hidden-settings`: what "Put Everything Back" does,
/// for when the app does not open. It may run beside the app.
enum HiddenSettingsCommand {
    static let argument = "--restore-hidden-settings"

    static func runIfRequestedAndExit() {
        guard CommandLine.arguments.contains(argument) else { return }
        exit(run(HiddenSettingsEngine(defaults: .standard, store: .live, system: .live), removing: false)
             ? EXIT_SUCCESS : EXIT_FAILURE)
    }

    /// Prints what happened with each option. False when something RyzenStatus
    /// wrote is still there.
    static func run(_ engine: HiddenSettingsEngine, removing: Bool) -> Bool {
        let report = engine.undoAll(removing: removing)
        if removing { engine.tidy() }
        for line in lines(report) { print("HIDDEN SETTINGS: \(line)") }
        return report.failed.isEmpty
    }

    static func lines(_ report: HiddenSettingsEngine.Report) -> [String] {
        func name(_ setting: HiddenSetting) -> String { "\(setting.preference.domain) \(setting.preference.key)" }
        let lines = report.restored.map { "\(name($0)) is as it was" }
            + report.leftAlone.map { "\(name($0)) left alone: changed by something else, or its earlier value is lost" }
            + report.failed.map { "\(name($0)) could not be put back" }
            + report.restartOwed.map { "\($0.rawValue) has to restart to read it" }
        return lines.isEmpty ? ["nothing to put back"] : lines
    }
}
