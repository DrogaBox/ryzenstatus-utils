// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation
import os

/// Every system touch point, injected. No defaults on the init, so a test can
/// never reach the real Dock, the Finder or their preferences.
struct HiddenSettingsSystem {
    var read: (HiddenSetting) -> SystemPreference.Reading
    /// Writes a value with its type; nil removes the key.
    var write: (HiddenSetting, Any?) -> Bool
    var restart: (SystemUIProcess) -> Bool
    /// The running process, nil when none runs. A restart replaces it.
    var processID: (SystemUIProcess) -> pid_t?
    var macOS: () -> HiddenSettingsSupport.MacOSVersion
    var now: () -> Date
    var pause: (TimeInterval) -> Void
    /// Runs the work, once, when what was written before is on the disk.
    /// macOS says that it saved up to fifteen seconds before that.
    var onceOnDisk: (@escaping () -> Void) -> Void
}

extension HiddenSettingsSystem {
    static let live = HiddenSettingsSystem(
        read: { SystemPreference.read($0.preference.key, in: $0.preference.domain) },
        write: { SystemPreference.writeConfirmed($1, for: $0.preference.key, in: $0.preference.domain) },
        restart: { $0.restart() },
        processID: { $0.processIdentifier },
        macOS: { .init(ProcessInfo.processInfo.operatingSystemVersion) },
        now: { Date() },
        pause: { Thread.sleep(forTimeInterval: $0) },
        onceOnDisk: { DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 30, execute: $0) }
    )
}

/// Changes one hidden macOS option at a time and puts it back.
///
/// The value and its type are saved, and read back, before anything is
/// written; without that nothing is. What is written is read back too, and
/// goes back when it does not match. A change that restarts the Dock or the
/// Finder is a trial until the person keeps it. What to go back to stays
/// saved until the disk has it back, in case the power goes. Nothing is ever
/// applied again on its own: a launch only puts back, a trial that nobody
/// answered or what is left of a feature that was taken out.
final class HiddenSettingsEngine {
    enum Outcome: Equatable {
        case done
        /// Applied. It goes back unless it is kept before `deadline`.
        case trying(HiddenSetting, deadline: Date)
        /// Nothing was written: see the row for why.
        case leftAlone
        /// Something else changed it since. Nothing was written.
        case changedOutside
        /// How it was could not be saved, so nothing was written.
        case notSaved
        /// macOS did not take it. It is as it was.
        case notWritten
        /// The Dock or the Finder did not come back. It is as it was.
        case notRestarted
        /// It could not be put back.
        case stuck
        /// It is as it was, and the Dock or the Finder has not read it yet.
        case restartOwed
    }

    /// What putting everything back did with each option it found.
    struct Report: Equatable {
        var restored: [HiddenSetting] = []
        /// Changed by something else since, fixed by a profile, or with no
        /// readable value to go back to.
        var leftAlone: [HiddenSetting] = []
        var failed: [HiddenSetting] = []
        var restartOwed: [SystemUIProcess] = []
    }

    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "ryzenstatus",
                                    category: "hidden-settings")
    /// Only says whether the feature is there.
    private let defaults: UserDefaults
    private let store: HiddenSettingsStore
    private let system: HiddenSettingsSystem
    /// Serial, so a change, an undo and a removal never overlap.
    private let queue = DispatchQueue(label: "com.ryzenstatus.utils.hidden-settings")

    init(defaults: UserDefaults, store: HiddenSettingsStore, system: HiddenSettingsSystem) {
        self.defaults = defaults
        self.store = store
        self.system = system
    }

    // MARK: Looking

    /// Whether anything is saved, without making an engine.
    static func owesAnything(in store: HiddenSettingsStore) -> Bool {
        HiddenSettingsJournal(encoded: store.load()).encoded != nil
    }

    static func hasTrial(in store: HiddenSettingsStore) -> Bool {
        HiddenSettingsJournal(encoded: store.load()).savedTrial != nil
    }

    var version: HiddenSettingsSupport.MacOSVersion { system.macOS() }

    func processID(of process: SystemUIProcess) -> pid_t? { system.processID(process) }

    func rows() -> [HiddenSetting: HiddenSettingRow] {
        queue.sync {
            let journal = load()
            return Dictionary(uniqueKeysWithValues: HiddenSetting.allCases.map {
                ($0, HiddenSettingRow(reading: system.read($0), saved: journal[$0], for: $0))
            })
        }
    }

    // MARK: Changing

    /// `replacing` says that the person agreed to write over a value that
    /// something else left there. Undoing then goes back to that value.
    func apply(_ value: HiddenSettingValue, to setting: HiddenSetting, replacing: Bool = false) -> Outcome {
        queue.sync {
            // The feature may have been taken out while this waited.
            guard AppFeature.hiddenSettings.isAvailable(in: defaults),
                  HiddenSettingsSupport.isTested(system.macOS()),
                  let new = HiddenSettingsSupport.stored(value, for: setting) else { return .leftAlone }
            guard endTrial() else { return .stuck }
            var journal = load()
            let saved = journal[setting]
            guard case .value(let current) = system.read(setting) else { return .leftAlone }
            let shown = HiddenSettingsSupport.shown(current, for: setting)
            guard shown != .notUnderstood else { return .leftAlone }
            if HiddenSettingsSupport.has(shown, value) { return .done }

            var before = current
            switch HiddenSettingRow.owed(current, saved, for: setting) {
            case .nothing: journal.set(nil, for: setting)
            case .lost: return .leftAlone
            case .changedOutside: guard replacing else { return .changedOutside }
            case .undo:
                guard case .record(let record) = saved else { return .leftAlone }
                // Back to what it had: put that back, type and all.
                if HiddenSettingsSupport.has(HiddenSettingsSupport.shown(record.before, for: setting), value) {
                    return restarting(putBack(setting, to: record.before))
                }
                before = record.before
            }

            let old = journal
            journal.set(HiddenSettingRecord(before: before, wrote: new).encoded, for: setting)
            if let process = setting.restarts {
                journal.trial = HiddenSettingTrial(
                    setting: setting, change: HiddenSettingRecord(before: current, wrote: new),
                    earlier: old.entry(for: setting), processID: system.processID(process) ?? 0,
                    deadline: system.now() + HiddenSettingsSupport.restartLimit
                        + Double(HiddenSettingsSupport.trialSeconds))
            }
            guard save(journal) else {
                takeBack(setting, to: old)
                return .notSaved
            }
            // Another process, the command line, may have put everything back
            // since the save. Written now, the change would have no way back.
            guard write(new, to: setting), isStillSaved(journal) else {
                guard has(setting, current) || write(current, to: setting) else { return .stuck }
                takeBack(setting, to: old)
                return .notWritten
            }
            guard let process = setting.restarts, var trial = journal.trial else { return .done }
            guard restart(process) else { return endTrial() ? .notRestarted : .stuck }
            // The wait starts when the Dock or the Finder is there to be
            // looked at. Without this second save the first deadline stands.
            trial.deadline = system.now() + Double(HiddenSettingsSupport.trialSeconds)
            journal.trial = trial
            save(journal)
            return .trying(setting, deadline: trial.deadline)
        }
    }

    /// The person says that the change went well.
    func keep() -> Outcome {
        queue.sync {
            var journal = load()
            guard journal.savedTrial != nil else { return .done }
            journal.trial = nil
            if save(journal) { return .done }
            // The next launch would undo it: undo it now, in sight.
            return endTrial() ? .notSaved : .stuck
        }
    }

    /// Undoes the change that waits to be kept, if there is one. At logout
    /// `restarting` is false: the next Dock and Finder read the value anyway.
    @discardableResult
    func giveUpTrial(restarting: Bool = true) -> Outcome {
        queue.sync { endTrial(restarting: restarting) ? .done : .stuck }
    }

    // MARK: Undoing

    /// What a launch owes. A change nobody answered goes back. So does
    /// everything when the feature was taken out and the app closed before it
    /// was done, or a restored backup took it out: there is no page left to
    /// do it from.
    func recover() {
        if AppFeature.hiddenSettings.isAvailable(in: defaults) {
            tidy()
            giveUpTrial()
        } else if !undoAll(removing: true).failed.isEmpty {
            Self.log.error("some options could not be put back")
        }
    }

    /// Takes out what is saved for the options that are as they were: once the
    /// disk has them so, at the next launch, or when the app goes away.
    func tidy() {
        queue.sync {
            for setting in HiddenSetting.allCases {
                if case .value(let current) = system.read(setting),
                   HiddenSettingRow.owed(current, load()[setting], for: setting) == .nothing { forget(setting) }
            }
        }
    }

    /// Works on any macOS version. `replacing` says that the person agreed to
    /// write over a value something else left, or to take out one whose
    /// earlier value was lost.
    func undo(_ setting: HiddenSetting, replacing: Bool = false) -> Outcome {
        queue.sync {
            guard endTrial() else { return .stuck }
            let saved = load()[setting]
            guard case .value(let current) = system.read(setting) else { return .leftAlone }
            switch HiddenSettingRow.owed(current, saved, for: setting) {
            case .nothing:
                forget(setting)
                return .done
            case .changedOutside: guard replacing else { return .changedOutside }
            case .lost: guard replacing else { return .leftAlone }
            case .undo: break
            }
            guard case .record(let record) = saved else { return restarting(putBack(setting, to: nil)) }
            return restarting(putBack(setting, to: record.before))
        }
    }

    /// Puts back every option RyzenStatus changed, each on its own, and then
    /// restarts what has to at most once. `removing` also lets go of what it
    /// must leave alone, because the app or the feature is going away.
    func undoAll(removing: Bool = false) -> Report {
        queue.sync {
            var report = Report()
            var restarts = Set<SystemUIProcess>()
            let tried = load().trial
            switch revertTrial() {
            case .stuck(let setting): report.failed.append(setting)
            case .settled(let process):
                if let process { restarts.insert(process) }
                // Without an earlier change of its own it is already done.
                if let tried, tried.earlier == nil, has(tried.setting, tried.change.before) {
                    report.restored.append(tried.setting)
                }
            }
            for setting in HiddenSetting.allCases where !(report.failed + report.restored).contains(setting) {
                let saved = load()[setting]
                if case .nothing = saved { continue }
                switch system.read(setting) {
                case .unreadable:
                    report.failed.append(setting)
                case .managed:
                    report.leftAlone.append(setting)
                    if removing { forget(setting) }
                case .value(let current):
                    switch HiddenSettingRow.owed(current, saved, for: setting) {
                    case .nothing: tidyLater()
                    case .changedOutside, .lost:
                        report.leftAlone.append(setting)
                        if removing { forget(setting) }
                    case .undo:
                        guard case .record(let record) = saved else { continue }
                        guard case .put(let process) = putBack(setting, to: record.before) else {
                            report.failed.append(setting)
                            continue
                        }
                        report.restored.append(setting)
                        if let process { restarts.insert(process) }
                    }
                }
            }
            report.restartOwed = SystemUIProcess.allCases.filter { restarts.contains($0) && !restart($0) }
            return report
        }
    }

    // MARK: Steps, on the queue

    private enum PutBack {
        /// It is as it was. The process still has to read it.
        case put(SystemUIProcess?)
        case failed
    }

    private func putBack(_ setting: HiddenSetting, to value: Any?) -> PutBack {
        guard write(value, to: setting) else { return .failed }
        tidyLater()
        return .put(setting.restarts)
    }

    /// Without power before the disk has it, the option comes back changed,
    /// and what is saved is the only way back.
    private func tidyLater() {
        system.onceOnDisk { [self] in tidy() }
    }

    private func restarting(_ result: PutBack) -> Outcome {
        guard case .put(let process) = result else { return .stuck }
        return process.map(restart) ?? true ? .done : .restartOwed
    }

    /// Restarts what has to read a value that went back.
    private func restart(_ process: SystemUIProcess) -> Bool {
        let old = system.processID(process)
        if !system.restart(process) {
            Self.log.error("\(process.rawValue, privacy: .public) did not restart")
            // A Finder that is busy stays. A Dock that was already closed is
            // started by the system, so that one is waited for.
            if let old, system.processID(process) == old { return false }
        }
        return hasReturned(process, after: old ?? 0)
    }

    /// Waits for a process other than `old`.
    private func hasReturned(_ process: SystemUIProcess, after old: pid_t) -> Bool {
        for _ in 0..<Int(HiddenSettingsSupport.restartLimit * 10) {
            if let current = system.processID(process), current != old { return true }
            system.pause(0.1)
        }
        return false
    }

    private enum TrialEnd {
        case settled(SystemUIProcess?)
        case stuck(HiddenSetting)
    }

    private func endTrial(restarting: Bool = true) -> Bool {
        switch revertTrial() {
        case .stuck: return false
        case .settled(let process):
            // Not waited for: the value is back, and the app may be quitting.
            if restarting, let process, !system.restart(process) {
                Self.log.error("\(process.rawValue, privacy: .public) did not restart")
            }
            return true
        }
    }

    /// Puts back what a trial changed, and the record the option had before.
    private func revertTrial() -> TrialEnd {
        var journal = load()
        guard journal.savedTrial != nil else { return .settled(nil) }
        guard let trial = journal.trial else {
            // It cannot be read, so there is nothing safe to write. The record
            // of the option, if there is one, still offers to undo it.
            Self.log.error("the change waiting to be kept cannot be read")
            journal.trial = nil
            save(journal)
            return .settled(nil)
        }
        let setting = trial.setting
        var putsRecordBack = true
        switch system.read(setting) {
        case .unreadable:
            return .stuck(setting)
        case .managed:
            putsRecordBack = false
        case .value(let current):
            if HiddenSettingsSupport.isExactly(current, trial.change.before) {
                // Never written, or an earlier try got this far.
            } else if HiddenSettingsSupport.means(current, sameAs: trial.change.wrote, for: setting) {
                guard write(trial.change.before, to: setting) else { return .stuck(setting) }
            } else {
                // Something else has changed it since: that choice stays, and
                // the row still offers to go back to what was there before.
                putsRecordBack = false
            }
        }
        journal.trial = nil
        if putsRecordBack {
            journal.set(trial.earlier ?? trial.change.encoded, for: setting)
            tidyLater()
        }
        save(journal)
        // One that was there before the change was written has not read it.
        guard putsRecordBack, let process = setting.restarts,
              system.processID(process) != trial.processID else { return .settled(nil) }
        return .settled(process)
    }

    private func has(_ setting: HiddenSetting, _ value: Any?) -> Bool {
        guard case .value(let stored) = system.read(setting) else { return false }
        return HiddenSettingsSupport.isExactly(stored, value)
    }

    /// Writes and reads back, type included.
    private func write(_ value: Any?, to setting: HiddenSetting) -> Bool {
        system.write(setting, value) && has(setting, value)
    }

    // MARK: Saving

    private func load() -> HiddenSettingsJournal {
        HiddenSettingsJournal(encoded: store.load())
    }

    @discardableResult
    private func save(_ journal: HiddenSettingsJournal) -> Bool {
        let saved = store.save(journal.encoded)
        if !saved { Self.log.error("the saved values were not written") }
        return saved
    }

    private func isStillSaved(_ journal: HiddenSettingsJournal) -> Bool {
        HiddenSettingsSupport.isExactly(store.load(), journal.encoded)
    }

    /// Takes out what a change that did not happen saved. The rest is read
    /// again: another process may have put other options back since.
    private func takeBack(_ setting: HiddenSetting, to old: HiddenSettingsJournal) {
        var journal = load()
        journal.trial = nil
        journal.set(old.entry(for: setting), for: setting)
        save(journal)
    }

    private func forget(_ setting: HiddenSetting) {
        var journal = load()
        if case .nothing = journal[setting] { return }
        journal.set(nil, for: setting)
        save(journal)
    }
}
