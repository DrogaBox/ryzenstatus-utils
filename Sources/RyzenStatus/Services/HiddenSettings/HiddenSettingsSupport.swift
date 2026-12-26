// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// The macOS options without a switch in System Settings that the page
/// offers. Raw values are saved with what each one was before, so cases can
/// be added but never renamed.
enum HiddenSetting: String, CaseIterable, Identifiable {
    case dockDelay, dockSpeed, dockSizeLocked
    case switcherAllDisplays, spaceDragDelay
    case finderFullPath, finderQuit, noNetworkStores
    case screenshotsWithoutDate

    var id: String { rawValue }

    /// What macOS reads under the key.
    enum Kind: Equatable {
        /// A Boolean. `on` is the one the switch of the row writes when it is
        /// turned on, false for an option that takes something away.
        case toggle(on: Bool)
        /// A number inside `range`. `usual` is what macOS is said to use
        /// without the key. It only places the slider and is never written.
        case number(range: ClosedRange<Double>, step: Double, usual: Double)
    }

    struct Preference {
        let domain: String
        let key: String
        let kind: Kind
        /// The program that has to restart to read a change.
        var restarts: SystemUIProcess?
    }

    var preference: Preference {
        switch self {
        case .dockDelay:
            return Preference(domain: SystemUIProcess.dock.rawValue, key: "autohide-delay",
                              kind: .number(range: 0...2, step: 0.05, usual: 0.2), restarts: .dock)
        case .dockSpeed:
            return Preference(domain: SystemUIProcess.dock.rawValue, key: "autohide-time-modifier",
                              kind: .number(range: 0...1, step: 0.05, usual: 1), restarts: .dock)
        case .dockSizeLocked:
            return Preference(domain: SystemUIProcess.dock.rawValue, key: "size-immutable",
                              kind: .toggle(on: true), restarts: .dock)
        case .switcherAllDisplays:
            return Preference(domain: SystemUIProcess.dock.rawValue, key: "appswitcher-all-displays",
                              kind: .toggle(on: true), restarts: .dock)
        case .spaceDragDelay:
            // Never 0: a window that touches the edge would leave the Space.
            return Preference(domain: SystemUIProcess.dock.rawValue, key: "workspaces-edge-delay",
                              kind: .number(range: 0.2...2, step: 0.05, usual: 0.75), restarts: .dock)
        case .finderFullPath:
            return Preference(domain: SystemUIProcess.finder.rawValue, key: "_FXShowPosixPathInTitle",
                              kind: .toggle(on: true), restarts: .finder)
        case .finderQuit:
            return Preference(domain: SystemUIProcess.finder.rawValue, key: "QuitMenuItem",
                              kind: .toggle(on: true), restarts: .finder)
        case .noNetworkStores:
            return Preference(domain: "com.apple.desktopservices", key: "DSDontWriteNetworkStores",
                              kind: .toggle(on: true))
        case .screenshotsWithoutDate:
            return Preference(domain: "com.apple.screencapture", key: "include-date",
                              kind: .toggle(on: false))
        }
    }

    /// The program that has to restart to read a change.
    var restarts: SystemUIProcess? { preference.restarts }

    /// Whether the Finder has its Quit item, whoever turned it on.
    static var finderQuits: Bool {
        let preference = HiddenSetting.finderQuit.preference
        switch SystemPreference.read(preference.key, in: preference.domain) {
        case .unreadable: return false
        case .managed(let raw), .value(let raw):
            return HiddenSettingsSupport.shown(raw, for: .finderQuit) == .value(.on)
        }
    }
}

/// What a row can be set to.
enum HiddenSettingValue: Equatable {
    case on, off
    case number(Double)
}

/// The decisions behind the page, apart from the system calls, so every case
/// can be walked without touching the Dock or the Finder.
enum HiddenSettingsSupport {
    /// The macOS versions where the whole list was tried. This is the only
    /// place that says so: on any other one nothing new can be set, and what
    /// was set can always be undone.
    static let testedVersions = [MacOSVersion(major: 26, minor: 7)]

    struct MacOSVersion: Equatable {
        let major: Int
        let minor: Int

        init(major: Int, minor: Int) {
            self.major = major
            self.minor = minor
        }

        init(_ version: OperatingSystemVersion) {
            self.init(major: version.majorVersion, minor: version.minorVersion)
        }

        var text: String { "\(major).\(minor)" }
    }

    static func isTested(_ version: MacOSVersion) -> Bool { testedVersions.contains(version) }

    /// macOS draws its switcher on every display only when there are several,
    /// and never when the app's own one answers ⌘Tab.
    static func offers(_ setting: HiddenSetting, displays: Int, replacesCommandTab: Bool) -> Bool {
        setting != .switcherAllDisplays || (displays > 1 && !replacesCommandTab)
    }

    /// How long a change waits to be kept before it goes back.
    static let trialSeconds = 20
    /// How long the Dock or the Finder gets to come back.
    static let restartLimit: TimeInterval = 10

    /// What a stored value means to macOS.
    enum Shown: Equatable {
        /// Without the key, macOS uses its own value.
        case macOSDefault
        case value(HiddenSettingValue)
        /// Something this page does not know how to read. It is left alone.
        case notUnderstood
    }

    static func shown(_ raw: Any?, for setting: HiddenSetting) -> Shown {
        guard let raw else { return .macOSDefault }
        switch setting.preference.kind {
        case .toggle(let on):
            guard let stored = boolean(raw) else { return .notUnderstood }
            return .value(stored == on ? .on : .off)
        case .number:
            guard let stored = number(raw), stored.isFinite else { return .notUnderstood }
            return .value(.number(stored))
        }
    }

    /// `defaults write` without a type stores text, which macOS takes too.
    private static func boolean(_ raw: Any) -> Bool? {
        if let number = raw as? NSNumber { return number.boolValue }
        switch (raw as? String)?.lowercased() {
        case "1", "true", "yes": return true
        case "0", "false", "no": return false
        default: return nil
        }
    }

    private static func number(_ raw: Any) -> Double? {
        if let number = raw as? NSNumber { return number.doubleValue }
        return (raw as? String).flatMap(Double.init)
    }

    /// What is written for a row's value, with the type the key has. Nil for
    /// one that does not belong to the row or is out of its limits.
    static func stored(_ value: HiddenSettingValue, for setting: HiddenSetting) -> NSNumber? {
        switch (setting.preference.kind, value) {
        case (.toggle(let on), .on): return NSNumber(value: on)
        case (.toggle(let on), .off): return NSNumber(value: !on)
        case (.number(let range, _, _), .number(let number)):
            return range.contains(number) ? NSNumber(value: number) : nil
        default: return nil
        }
    }

    /// Where a slider stops. Steps of 0.05 add up to 0.30000000000000004, so
    /// the hundredths are rounded too.
    static func snapped(_ number: Double, to step: Double) -> Double {
        ((number / step).rounded() * step * 100).rounded() / 100
    }

    /// Whether a row that shows `shown` already has `value`. A switch without
    /// its key is off.
    static func has(_ shown: Shown, _ value: HiddenSettingValue) -> Bool {
        switch shown {
        case .macOSDefault: return value == .off
        case .value(let current): return current == value
        case .notUnderstood: return false
        }
    }

    /// The same value with the same type: 1, 1.0 and true are three things.
    static func isExactly(_ first: Any?, _ second: Any?) -> Bool {
        guard let first, let second else { return first == nil && second == nil }
        let one = first as AnyObject, other = second as AnyObject
        guard CFGetTypeID(one) == CFGetTypeID(other), CFEqual(one, other) else { return false }
        guard CFGetTypeID(one) == CFNumberGetTypeID() else { return true }
        return CFNumberIsFloatType((one as! CFNumber)) == CFNumberIsFloatType((other as! CFNumber))
    }

    /// The same value for macOS, whatever its type.
    static func means(_ first: Any?, sameAs second: Any?, for setting: HiddenSetting) -> Bool {
        let one = shown(first, for: setting)
        return one == .notUnderstood ? isExactly(first, second) : one == shown(second, for: setting)
    }
}

/// How one option was before RyzenStatus wrote it, and what it wrote.
struct HiddenSettingRecord {
    /// Nil when the key was not there.
    var before: Any?
    var wrote: Any

    var encoded: [String: Any] {
        var fields: [String: Any] = ["existed": before != nil, "wrote": wrote]
        fields["before"] = before
        return fields
    }

    init(before: Any?, wrote: Any) {
        self.before = before
        self.wrote = wrote
    }

    /// Nil for anything this did not write itself. A lost value must not read
    /// as a key that was not there, or undoing would remove it.
    init?(encoded: Any?, for setting: HiddenSetting) {
        guard let fields = encoded as? [String: Any],
              let existed = fields["existed"] as? Bool, existed == (fields["before"] != nil),
              let wrote = fields["wrote"],
              case .value = HiddenSettingsSupport.shown(wrote, for: setting)
        else { return nil }
        self.init(before: fields["before"], wrote: wrote)
    }
}

/// A change waiting for the person to say that it went well. Saved before it
/// is applied, so an app that dies in the middle undoes it when it opens.
struct HiddenSettingTrial {
    let setting: HiddenSetting
    /// What to go back to, and what is being tried.
    let change: HiddenSettingRecord
    /// The record the option had, which goes back with the value.
    let earlier: [String: Any]?
    /// The Dock or Finder that has not read the change yet, 0 without one.
    let processID: pid_t
    var deadline: Date

    var encoded: [String: Any] {
        var fields: [String: Any] = ["setting": setting.rawValue, "change": change.encoded,
                                     "process": Int(processID), "deadline": deadline]
        fields["earlier"] = earlier
        return fields
    }

    init(setting: HiddenSetting, change: HiddenSettingRecord, earlier: [String: Any]?,
         processID: pid_t, deadline: Date) {
        self.setting = setting
        self.change = change
        self.earlier = earlier
        self.processID = processID
        self.deadline = deadline
    }

    init?(encoded: Any?) {
        guard let fields = encoded as? [String: Any],
              let setting = (fields["setting"] as? String).flatMap(HiddenSetting.init(rawValue:)),
              let change = HiddenSettingRecord(encoded: fields["change"], for: setting),
              let process = (fields["process"] as? Int).flatMap(pid_t.init(exactly:)),
              let deadline = fields["deadline"] as? Date
        else { return nil }
        self.init(setting: setting, change: change, earlier: fields["earlier"] as? [String: Any],
                  processID: process, deadline: deadline)
    }
}

/// Everything saved, in one piece, so a change and its trial are written
/// together or not at all.
struct HiddenSettingsJournal {
    /// Nothing changed, as opposed to nothing that can be read.
    static let empty: [String: Any] = ["records": [String: Any]()]

    enum Saved {
        case nothing
        case record(HiddenSettingRecord)
        /// Something is saved and it cannot be read.
        case damaged
    }

    /// By raw value. One this version does not know is kept as it is.
    private var records: [String: Any] = [:]
    private(set) var savedTrial: Any?

    var trial: HiddenSettingTrial? {
        get { HiddenSettingTrial(encoded: savedTrial) }
        set { savedTrial = newValue?.encoded }
    }

    init(encoded: Any?) {
        guard let encoded else { return }
        let fields = encoded as? [String: Any]
        savedTrial = fields?["trial"]
        // Without the records nobody knows any more which options were
        // changed. An entry that cannot be read says so for each one.
        records = fields?["records"] as? [String: Any]
            ?? Dictionary(uniqueKeysWithValues: HiddenSetting.allCases.map { ($0.rawValue, false) })
    }

    /// Nil when nothing is owed, which takes the file away.
    var encoded: [String: Any]? {
        guard !records.isEmpty || savedTrial != nil else { return nil }
        var fields: [String: Any] = ["records": records]
        fields["trial"] = savedTrial
        return fields
    }

    subscript(setting: HiddenSetting) -> Saved {
        guard let entry = records[setting.rawValue] else { return .nothing }
        return HiddenSettingRecord(encoded: entry, for: setting).map(Saved.record) ?? .damaged
    }

    /// The entry as it is saved, to put it back untouched.
    func entry(for setting: HiddenSetting) -> [String: Any]? { records[setting.rawValue] as? [String: Any] }

    mutating func set(_ entry: [String: Any]?, for setting: HiddenSetting) { records[setting.rawValue] = entry }
}

/// What a row shows.
struct HiddenSettingRow: Equatable {
    enum State: Equatable {
        case unreadable
        /// Fixed by a management profile.
        case managed
        case stored
    }

    enum Owed: Equatable {
        case nothing
        /// It has what RyzenStatus wrote, so undoing puts back what was there.
        case undo
        /// Something else changed it after RyzenStatus did.
        case changedOutside
        /// How it was before cannot be read.
        case lost
    }

    var shown: HiddenSettingsSupport.Shown = .macOSDefault
    var state: State = .unreadable
    var owed: Owed = .nothing

    init(reading: SystemPreference.Reading, saved: HiddenSettingsJournal.Saved, for setting: HiddenSetting) {
        switch reading {
        case .unreadable: return
        case .managed(let raw):
            state = .managed
            shown = HiddenSettingsSupport.shown(raw, for: setting)
        case .value(let raw):
            state = .stored
            shown = HiddenSettingsSupport.shown(raw, for: setting)
            owed = Self.owed(raw, saved, for: setting)
        }
    }

    /// Whether something new can be set in it. Undoing does not ask this.
    func canBeSet(tested: Bool, offered: Bool) -> Bool {
        tested && offered && state == .stored && shown != .notUnderstood && owed != .lost
    }

    static func owed(_ current: Any?, _ saved: HiddenSettingsJournal.Saved, for setting: HiddenSetting) -> Owed {
        switch saved {
        case .nothing: return .nothing
        // Without the key there is nothing left to take out.
        case .damaged: return current == nil ? .nothing : .lost
        case .record(let record):
            // Saved and never written, or put back by hand. Whatever its type:
            // macOS does not write 1 over true, so it could not be made exact.
            if HiddenSettingsSupport.means(current, sameAs: record.before, for: setting) { return .nothing }
            return HiddenSettingsSupport.means(current, sameAs: record.wrote, for: setting) ? .undo : .changedOutside
        }
    }
}

/// Follows a change while it waits to be kept: the time that is left, and a
/// Dock or Finder that closes again.
struct HiddenSettingWatch {
    enum Verdict: Equatable { case waiting(seconds: Int), ranOut, keepsClosing }

    let deadline: Date
    /// Quitting the Finder is what one of the options is for, so trying it out
    /// is not a failure.
    let mayBeQuit: Bool
    private var processID: pid_t?
    private var restarts = 0
    private var missing = 0
    private var ticks = 0

    init(deadline: Date, processID: pid_t?, mayBeQuit: Bool) {
        self.deadline = deadline
        self.processID = processID
        self.mayBeQuit = mayBeQuit
    }

    /// Once a second. The seconds are counted too, so a clock set back does
    /// not make the wait longer.
    mutating func tick(now: Date, processID current: pid_t?) -> Verdict {
        ticks += 1
        if let current {
            missing = 0
            if let processID, processID != current { restarts += 1 }
            processID = current
        } else {
            missing += 1
        }
        if restarts > 1 || (missing > 5 && !mayBeQuit) { return .keepsClosing }
        let left = min(deadline.timeIntervalSince(now), Double(HiddenSettingsSupport.trialSeconds - ticks))
        return left > 0 ? .waiting(seconds: Int(left.rounded(.up))) : .ranOut
    }
}
