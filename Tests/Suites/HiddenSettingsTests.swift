// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// The hidden macOS settings: nothing is written before how it was is saved,
/// everything goes back with its type, and a change nobody keeps undoes
/// itself, also when the app closes in the middle.
///
/// Everything here runs on a made-up Mac. Nothing reads or writes the
/// preferences of the Dock or the Finder of the one running the tests, and
/// nothing restarts them.
enum HiddenSettingsTests {
    static func run(_ suite: TestSuite) {
        catalog(suite)
        values(suite)
        absentBefore(suite)
        otherTypes(suite)
        changedOutside(suite)
        backToWhatItHad(suite)
        damaged(suite)
        failures(suite)
        otherCopy(suite)
        restarts(suite)
        keeping(suite)
        countdown(suite)
        closedAtEachStep(suite)
        powerCut(suite)
        savedInAFile(suite)
        managed(suite)
        versions(suite)
        inEitherOrder(suite)
        everythingBack(suite)
        removal(suite)
        uninstallScript(suite)
        page(suite)
        service(suite)
        realPreferences(suite)
        finderRestart(suite)
        finderReopener(suite)
        texts(suite)
    }

    // MARK: A made-up Mac

    private final class Mac {
        /// What is left if the app dies: what is on disk and what runs.
        struct Moment {
            let journal: Any?
            let stored: [HiddenSetting: Any]
            let running: [SystemUIProcess: pid_t]
            let runs: [SystemUIProcess: [HiddenSetting: Any]]
        }

        let defaults: UserDefaults
        private let file: URL
        var diskIsFull = false
        var stored: [HiddenSetting: Any] = [:]
        var managed: [HiddenSetting: Any] = [:]
        var unreadable: Set<HiddenSetting> = []
        var version = HiddenSettingsSupport.testedVersions[0]
        /// Long gone, so the real clock the page uses is past any deadline.
        var clock = Date(timeIntervalSince1970: 1_000_000)
        var running: [SystemUIProcess: pid_t] = [.dock: 100, .finder: 200]
        /// The preferences each process found when it started.
        var runs: [SystemUIProcess: [HiddenSetting: Any]] = [:]

        /// Answers that it wrote and stores this instead; nil writes nothing.
        var storesInstead: ((Any?) -> Any?)?
        var refusesToWrite = false
        var refusesToRestart = false
        /// How many looks it takes for a process to be back, nil for never.
        var comesBackAfter: Int? = 3
        /// Runs once, right before the next write lands.
        var beforeWriting: (() -> Void)?

        var writes = 0
        var restarted: [SystemUIProcess] = []
        var moments: [Moment] = []
        private var comingBack: [SystemUIProcess: Int] = [:]
        private var nextProcess: pid_t = 1_000

        init(_ name: String = "hidden-settings", stored: [HiddenSetting: Any] = [:]) {
            defaults = ScratchDefaults.make(name)
            file = URL(fileURLWithPath: ScratchDefaults.domain(name + "-files"), isDirectory: true)
                .appendingPathComponent(HiddenSettingsStore.fileName)
            defaults.set(true, forKey: AppFeature.hiddenSettings.availabilityKey)
            self.stored = stored
            for process in SystemUIProcess.allCases { runs[process] = stored }
            journal = nil
        }

        /// The Mac as it was at `moment`, with the app opened again. macOS
        /// starts a Dock that is missing by itself, and not a Finder.
        convenience init(_ name: String, after moment: Moment) {
            self.init(name, stored: moment.stored)
            journal = moment.journal
            running = moment.running
            runs = moment.runs
            if running[.dock] == nil { start(.dock) }
        }

        var journal: Any? {
            get { HiddenSettingsStore(url: file).load() }
            set {
                guard let newValue else {
                    try? FileManager.default.removeItem(at: file)
                    return
                }
                do {
                    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                            withIntermediateDirectories: true)
                    let data = try newValue as? Data ?? PropertyListSerialization.data(
                        fromPropertyList: newValue, format: .binary, options: 0)
                    try data.write(to: file)
                } catch {
                    fatalError("no saved values for the test: \(error)")
                }
            }
        }

        /// The real file, without waiting for the drive each time.
        var store: HiddenSettingsStore {
            HiddenSettingsStore(url: file) { [self] data, file in
                recorded { !diskIsFull && PrivateFileStore.write(data, to: file) }
            }
        }

        private var later: [() -> Void] = []

        /// Half a minute goes by.
        func reachesTheDisk() {
            let work = later
            later = []
            work.forEach { $0() }
        }

        var savesNothing: Bool {
            reachesTheDisk()
            return journal == nil
        }

        var saved: HiddenSettingsJournal { HiddenSettingsJournal(encoded: journal) }

        var engine: HiddenSettingsEngine { HiddenSettingsEngine(defaults: defaults, store: store, system: system) }

        func owed(_ setting: HiddenSetting) -> HiddenSettingRow.Owed? { engine.rows()[setting]?.owed }

        private func start(_ process: SystemUIProcess) {
            nextProcess += 1
            running[process] = nextProcess
            runs[process] = stored
            comingBack[process] = nil
        }

        func wait(_ seconds: TimeInterval) {
            clock += seconds
            for (process, looks) in comingBack {
                if looks <= 1 { start(process) } else { comingBack[process] = looks - 1 }
            }
        }

        private func recorded<T>(_ work: () -> T) -> T {
            moments.append(moment)
            defer { moments.append(moment) }
            return work()
        }

        private var moment: Moment { Moment(journal: journal, stored: stored, running: running, runs: runs) }

        var system: HiddenSettingsSystem {
            HiddenSettingsSystem(
                read: { [self] setting in
                    recorded {
                        if unreadable.contains(setting) { return .unreadable }
                        if let value = managed[setting] { return .managed(value) }
                        return .value(stored[setting])
                    }
                },
                write: { [self] setting, value in
                    recorded {
                        beforeWriting.map { hook in
                            beforeWriting = nil
                            hook()
                        }
                        writes += 1
                        if refusesToWrite { return false }
                        if let storesInstead {
                            if let other = storesInstead(value) { stored[setting] = other }
                        } else {
                            stored[setting] = value
                        }
                        return true
                    }
                },
                restart: { [self] process in
                    recorded {
                        if refusesToRestart { return false }
                        // There is no Dock to end, and macOS starts it.
                        if process == .dock, running[process] == nil {
                            comingBack[process] = comingBack[process] ?? comesBackAfter
                            return false
                        }
                        restarted.append(process)
                        running[process] = nil
                        comingBack[process] = comesBackAfter
                        return true
                    }
                },
                processID: { [self] process in recorded { running[process] } },
                macOS: { [self] in version },
                now: { [self] in clock },
                pause: { [self] seconds in wait(seconds) },
                onceOnDisk: { [self] work in later.append(work) }
            )
        }
    }

    private static func same(_ one: Any?, _ other: Any?) -> Bool { HiddenSettingsSupport.isExactly(one, other) }

    private static func same(_ one: [HiddenSetting: Any]?, _ other: [HiddenSetting: Any]) -> Bool {
        HiddenSetting.allCases.allSatisfy { same(one?[$0], other[$0]) }
    }

    private static func isTrying(_ outcome: HiddenSettingsEngine.Outcome) -> Bool {
        if case .trying = outcome { return true }
        return false
    }

    /// Changes one option and keeps it.
    private static func change(_ mac: Mac, _ setting: HiddenSetting, to value: HiddenSettingValue,
                               replacing: Bool = false) -> Bool {
        switch mac.engine.apply(value, to: setting, replacing: replacing) {
        case .done: return setting.restarts == nil
        case .trying: return setting.restarts != nil && mac.engine.keep() == .done
        default: return false
        }
    }

    /// A value for each option that is not what macOS does without the key.
    private static func newValue(_ setting: HiddenSetting) -> HiddenSettingValue {
        if case .number = setting.preference.kind { return .number(0.5) }
        return .on
    }

    /// Time for what was restarted to be back.
    private static func settle(_ mac: Mac) { (0..<5).forEach { _ in mac.wait(0.1) } }

    // MARK: The list

    private static func catalog(_ suite: TestSuite) {
        suite.expect(HiddenSetting.allCases.map(\.rawValue) == [
            "dockDelay", "dockSpeed", "dockSizeLocked", "switcherAllDisplays", "spaceDragDelay",
            "finderFullPath", "finderQuit", "noNetworkStores", "screenshotsWithoutDate",
        ], "option names are stable (they are saved with what each one was)")
        let keys = HiddenSetting.allCases.map { "\($0.preference.domain) \($0.preference.key)" }
        suite.expect(keys == [
            "com.apple.dock autohide-delay", "com.apple.dock autohide-time-modifier", "com.apple.dock size-immutable",
            "com.apple.dock appswitcher-all-displays", "com.apple.dock workspaces-edge-delay",
            "com.apple.finder _FXShowPosixPathInTitle", "com.apple.finder QuitMenuItem",
            "com.apple.desktopservices DSDontWriteNetworkStores", "com.apple.screencapture include-date",
        ], "each option writes the key it is meant to (\(keys))")
        suite.expect(HiddenSetting.allCases.allSatisfy {
            switch $0.preference.domain {
            case SystemUIProcess.dock.rawValue: return $0.restarts == .dock
            case SystemUIProcess.finder.rawValue: return $0.restarts == .finder
            default: return $0.restarts == nil
            }
        }, "the Dock and the Finder restart for their own options only")
        suite.expect(AppFeature.hiddenSettings.group == .tools && AppFeature.hiddenSettings.enabledKeys.isEmpty
                        && AppFeature.hiddenSettings.settingsPage == .hiddenSettings
                        && AppFeature.optInFeatures.contains(.hiddenSettings)
                        && AppFeature.availabilityDefaults[AppFeature.hiddenSettings.availabilityKey] as? Bool == false,
                     "the feature is off until it is asked for, and has its own page")
        let mac = Mac("hidden-settings-backup")
        suite.expect(change(mac, .dockDelay, to: .number(0.5)) && isTrying(mac.engine.apply(.on, to: .finderQuit))
                        && mac.defaults.persistentDomain(forName: ScratchDefaults.domain("hidden-settings-backup")).map { Array($0.keys) }
                            == [AppFeature.hiddenSettings.availabilityKey],
                     "what was saved belongs to this Mac: it is not among the settings, so no copy of them takes it along")
    }

    private static func values(_ suite: TestSuite) {
        func stored(_ value: HiddenSettingValue, _ setting: HiddenSetting) -> NSNumber? {
            HiddenSettingsSupport.stored(value, for: setting)
        }
        suite.expect(same(stored(.on, .finderQuit), kCFBooleanTrue) && same(stored(.off, .finderQuit), kCFBooleanFalse),
                     "a switch writes a Boolean")
        suite.expect(same(stored(.on, .screenshotsWithoutDate), kCFBooleanFalse),
                     "taking the date out writes that there is no date")
        suite.expect(stored(.number(1), .dockDelay).map { CFNumberIsFloatType($0) } == true, "a slider writes a real number")
        for (setting, low, high) in [(HiddenSetting.dockDelay, 0.0, 2.0), (.dockSpeed, 0, 1), (.spaceDragDelay, 0.2, 2)] {
            suite.expect(stored(.number(low), setting) != nil && stored(.number(high), setting) != nil
                            && [low - 0.05, high + 0.05, 1_000, -1, .nan, .infinity].allSatisfy { stored(.number($0), setting) == nil },
                         "\(setting) takes its own limits and nothing outside them")
        }
        suite.expect(stored(.on, .dockDelay) == nil && stored(.number(1), .finderQuit) == nil,
                     "a value of another kind is never written")
        let stops = (0...40).map { HiddenSettingsSupport.snapped(Double($0) * 0.05 + 0.01, to: 0.05) }
        suite.expect(stops == (0...40).map { Double($0 * 5) / 100 }, "a slider stops at round values")

        func shown(_ raw: Any?, _ setting: HiddenSetting) -> HiddenSettingsSupport.Shown {
            HiddenSettingsSupport.shown(raw, for: setting)
        }
        suite.expect(shown(nil, .dockDelay) == .macOSDefault && shown(0.4, .dockDelay) == .value(.number(0.4))
                        && shown(1_000, .dockDelay) == .value(.number(1_000)) && shown("0.4", .dockDelay) == .value(.number(0.4)),
                     "a row shows the number macOS has, also one outside the limits")
        suite.expect(shown(true, .finderQuit) == .value(.on) && shown(1, .finderQuit) == .value(.on)
                        && shown("YES", .finderQuit) == .value(.on) && shown("0", .finderQuit) == .value(.off)
                        && shown(false, .screenshotsWithoutDate) == .value(.on),
                     "and the Boolean, however it was written")
        suite.expect([shown("fast", .dockDelay), shown([1], .dockDelay), shown(Double.nan, .dockDelay),
                      shown("maybe", .finderQuit), shown(Data(), .finderQuit)].allSatisfy { $0 == .notUnderstood },
                     "anything else is said to be unknown")

        let one = NSNumber(value: 1)
        suite.expect(same(one, NSNumber(value: 1)) && !same(one, NSNumber(value: 1.0)) && !same(one, kCFBooleanTrue)
                        && !same(one, "1") && !same(one, nil) && same(nil, nil),
                     "1, 1.0, true and \"1\" are four different things to put back")
    }

    // MARK: One change

    private static func absentBefore(_ suite: TestSuite) {
        for setting in HiddenSetting.allCases {
            let mac = Mac()
            let value = newValue(setting)
            suite.expect(change(mac, setting, to: value)
                            && same(mac.stored[setting], HiddenSettingsSupport.stored(value, for: setting))
                            && mac.owed(setting) == .undo && mac.saved.savedTrial == nil,
                         "\(setting) is written and can be undone")
            suite.expect(mac.restarted == (setting.restarts.map { [$0] } ?? []), "\(setting) restarts only what reads it, once")
            suite.expect(mac.engine.undo(setting) == .done && mac.stored.isEmpty && mac.savesNothing,
                         "undoing \(setting) removes a key that was not there, and nothing stays saved")
            suite.expect(mac.runs[setting.restarts ?? .dock]?.isEmpty == true, "and what reads it runs without it")
        }
        let mac = Mac()
        suite.expect(mac.engine.apply(.off, to: .finderQuit) == .done && mac.writes == 0 && mac.savesNothing,
                     "turning off what is off writes nothing")
        suite.expect(mac.engine.undo(.finderQuit) == .done && mac.writes == 0, "undoing what was never changed neither")
        suite.expect(mac.engine.giveUpTrial() == .done && mac.engine.keep() == .done && mac.writes == 0 && mac.restarted.isEmpty,
                     "a launch without a change waiting touches nothing")
        suite.expect(change(mac, .dockDelay, to: .number(0.5)) && change(mac, .dockDelay, to: .number(1))
                        && mac.engine.undo(.dockDelay) == .done && mac.stored.isEmpty,
                     "after two changes in a row, undoing goes back to before the first one")
    }

    private static func otherTypes(_ suite: TestSuite) {
        let befores: [(HiddenSetting, Any, HiddenSettingValue)] = [
            (.dockDelay, 1, .number(0.5)), (.dockDelay, "0.7", .number(0.5)), (.dockDelay, 1_000.0, .number(0.5)),
            (.dockSizeLocked, 0, .on), (.dockSizeLocked, "NO", .on), (.dockSizeLocked, true, .off),
            (.finderFullPath, NSNumber(value: 1), .off), (.screenshotsWithoutDate, "yes", .on),
        ]
        for (setting, before, value) in befores {
            let mac = Mac(stored: [setting: before])
            suite.expect(change(mac, setting, to: value)
                            && same(mac.stored[setting], HiddenSettingsSupport.stored(value, for: setting))
                            && mac.engine.undo(setting) == .done && same(mac.stored[setting], before) && mac.savesNothing,
                         "\(before) comes back to \(setting) with the type it had")
        }
        let odd = Mac(stored: [.dockDelay: "fast", .finderQuit: [1, 2]])
        suite.expect(odd.engine.apply(.number(0.5), to: .dockDelay) == .leftAlone
                        && odd.engine.apply(.on, to: .finderQuit) == .leftAlone && odd.writes == 0 && odd.savesNothing,
                     "a value nobody understands is left alone")
    }

    private static func changedOutside(_ suite: TestSuite) {
        for setting in [HiddenSetting.dockDelay, .noNetworkStores] {
            let outside: Any = setting == .dockDelay ? 0.9 : false
            let another: HiddenSettingValue = setting == .dockDelay ? .number(1.5) : .on
            let mac = Mac()
            suite.expect(change(mac, setting, to: newValue(setting)), "\(setting) changes")
            mac.stored[setting] = outside
            let writes = mac.writes
            suite.expect(mac.owed(setting) == .changedOutside && mac.engine.undo(setting) == .changedOutside
                            && mac.engine.apply(another, to: setting) == .changedOutside && mac.writes == writes,
                         "\(setting) changed by something else is not written over without asking")
            suite.expect(mac.engine.undoAll().leftAlone == [setting] && same(mac.stored[setting], outside)
                            && mac.owed(setting) == .changedOutside,
                         "putting everything back leaves it, and still offers to undo it")
            suite.expect(change(mac, setting, to: another, replacing: true) && mac.engine.undo(setting) == .done
                            && same(mac.stored[setting], outside),
                         "written over on purpose, undoing goes back to what was there")
            suite.expect(change(mac, setting, to: another), "\(setting) changes again")
            mac.stored[setting] = nil
            suite.expect(mac.owed(setting) == .changedOutside
                            && mac.engine.undo(setting, replacing: true) == .done && same(mac.stored[setting], outside),
                         "a key removed by something else counts as changed too")
        }
        let mac = Mac(stored: [.dockDelay: 1])
        suite.expect(change(mac, .dockDelay, to: .number(0.5)), "the delay changes")
        mac.stored[.dockDelay] = "0.5"
        suite.expect(mac.owed(.dockDelay) == .undo && mac.engine.undo(.dockDelay) == .done && same(mac.stored[.dockDelay], 1),
                     "the same value written with another type is still what was written")
        suite.expect(change(mac, .dockDelay, to: .number(0.5)), "the delay changes again")
        mac.stored[.dockDelay] = 1
        let writes = mac.writes
        suite.expect(mac.owed(.dockDelay) == .nothing && mac.engine.undo(.dockDelay) == .done && mac.writes == writes
                        && mac.savesNothing, "put back by hand, there is nothing to undo")
        let locked = Mac(stored: [.dockSizeLocked: true])
        suite.expect(change(locked, .dockSizeLocked, to: .off), "the lock goes off")
        locked.stored[.dockSizeLocked] = 1
        suite.expect(locked.owed(.dockSizeLocked) == .nothing && locked.engine.undoAll().leftAlone.isEmpty && locked.savesNothing,
                     "also when it was put back with another type")
    }

    private static func backToWhatItHad(_ suite: TestSuite) {
        let mac = Mac(stored: [.dockSizeLocked: 1])
        suite.expect(change(mac, .dockSizeLocked, to: .off), "the lock goes off")
        suite.expect(mac.engine.apply(.on, to: .dockSizeLocked) == .done && same(mac.stored[.dockSizeLocked], 1)
                        && mac.savesNothing && mac.restarted == [.dock, .dock],
                     "turning a switch back is undoing it, type and all, and leaves nothing waiting")
    }

    // MARK: Things that go wrong

    private static func damaged(_ suite: TestSuite) {
        let wrote = HiddenSettingRecord(before: nil, wrote: true).encoded
        func without(_ key: String) -> [String: Any] { wrote.filter { $0.key != key } }
        let broken: [Any] = [
            "text", [1, 2], ["records": 3], ["records": ["finderQuit": "text"]],
            ["records": ["finderQuit": without("existed")]], ["records": ["finderQuit": without("wrote")]],
            // Without its value, a key that was there must not read as one that was not.
            ["records": ["finderQuit": wrote.merging(["existed": true]) { $1 }]],
            ["records": ["finderQuit": wrote.merging(["wrote": "maybe"]) { $1 }]],
        ]
        for journal in broken {
            let mac = Mac(stored: [.finderQuit: true])
            mac.journal = journal
            suite.expect(mac.owed(.finderQuit) == .lost && mac.engine.undo(.finderQuit) == .leftAlone
                            && mac.engine.apply(.off, to: .finderQuit) == .leftAlone
                            && mac.engine.undoAll().leftAlone.contains(.finderQuit) && mac.writes == 0,
                         "nothing is written from a saved value that cannot be read (\(journal))")
            suite.expect(mac.engine.undo(.finderQuit, replacing: true) == .done && mac.stored.isEmpty
                            && mac.owed(.finderQuit) == .nothing,
                         "asked for, the option is taken out")
        }
        let mac = Mac(stored: [.dockDelay: 0.5])
        for trial in ["text", ["setting": "dockDelay"], ["setting": "unknown", "change": wrote]] as [Any] {
            mac.journal = ["records": ["dockDelay": HiddenSettingRecord(before: 1, wrote: 0.5).encoded], "trial": trial]
            suite.expect(HiddenSettingsEngine.hasTrial(in: mac.store) && mac.engine.giveUpTrial() == .done
                            && mac.writes == 0 && mac.saved.savedTrial == nil && mac.owed(.dockDelay) == .undo,
                         "a waiting change that cannot be read writes nothing, and the option can still be undone")
        }
        mac.journal = ["records": ["later": ["before": 3], "dockDelay": HiddenSettingRecord(before: 1, wrote: 0.5).encoded]]
        suite.expect(mac.engine.undo(.dockDelay) == .done && !mac.savesNothing
                        && ((mac.journal as? [String: Any])?["records"] as? [String: Any])?.keys.sorted() == ["later"],
                     "an option from a newer version stays saved")
    }

    private static func failures(_ suite: TestSuite) {
        for setting in [HiddenSetting.dockDelay, .noNetworkStores] {
            let value = newValue(setting)
            let full = Mac()
            full.diskIsFull = true
            suite.expect(full.engine.apply(value, to: setting) == .notSaved && full.writes == 0 && full.restarted.isEmpty,
                         "\(setting) is not written when how it was cannot be saved")

            let refusing = Mac(stored: [setting: 1])
            refusing.refusesToWrite = true
            suite.expect(refusing.engine.apply(setting == .dockDelay ? value : .off, to: setting) == .notWritten
                            && same(refusing.stored[setting], 1) && refusing.restarted.isEmpty && refusing.savesNothing,
                         "a write that fails leaves \(setting) as it was, and nothing saved")

            for (name, instead) in [("nothing", { _ in nil }), ("another type", { ($0 as? NSNumber).map { "\($0)" } })]
                as [(String, (Any?) -> Any?)] {
                let mac = Mac()
                mac.storesInstead = instead
                let outcome = mac.engine.apply(value, to: setting)
                // Going back from another type takes a write that lands.
                suite.expect(outcome == (name == "nothing" ? .notWritten : .stuck) && mac.restarted.isEmpty,
                             "\(setting) is read back after writing (\(name): \(outcome))")
                suite.expect(name == "nothing" ? mac.savesNothing : mac.journal != nil,
                             "what is owed stays saved only while it is owed (\(name))")
                mac.storesInstead = nil
                mac.stored[setting] = HiddenSettingsSupport.stored(value, for: setting)
                if name != "nothing" {
                    suite.expect(mac.engine.undoAll().failed.isEmpty && mac.stored.isEmpty && mac.savesNothing,
                                 "and is put back once writing works")
                }
            }

            var writes = 0
            let once = Mac(stored: [setting: 1])
            once.storesInstead = { value in
                writes += 1
                return writes == 1 ? 1.5 : value
            }
            suite.expect(once.engine.apply(setting == .dockDelay ? value : .off, to: setting) == .notWritten
                            && same(once.stored[setting], 1) && once.savesNothing && once.restarted.isEmpty,
                         "\(setting) goes back when what was stored is not what was written")
        }

        let mac = Mac()
        suite.expect(change(mac, .noNetworkStores, to: .on), "the option changes")
        mac.refusesToWrite = true
        suite.expect(mac.engine.undo(.noNetworkStores) == .stuck && mac.owed(.noNetworkStores) == .undo
                        && mac.engine.undoAll().failed == [.noNetworkStores] && mac.owed(.noNetworkStores) == .undo,
                     "an undo that fails is said, and stays owed")
        mac.refusesToWrite = false
        mac.unreadable = [.noNetworkStores]
        suite.expect(mac.engine.undo(.noNetworkStores) == .leftAlone && mac.engine.undoAll().failed == [.noNetworkStores]
                        && mac.engine.rows()[.noNetworkStores]?.state == .unreadable,
                     "what cannot be read is not written, and stays owed")
        mac.unreadable = []
        mac.diskIsFull = true
        suite.expect(mac.engine.undo(.noNetworkStores) == .done && mac.stored.isEmpty && mac.owed(.noNetworkStores) == .nothing,
                     "a full disk does not stop an undo")
    }

    /// `--restore-hidden-settings` may run while the app is in the middle.
    private static func otherCopy(_ suite: TestSuite) {
        for setting in [HiddenSetting.dockDelay, .noNetworkStores] {
            let mac = Mac(stored: [setting: 1])
            mac.beforeWriting = { [unowned mac] in
                _ = mac.engine.undoAll(removing: true)
                mac.engine.tidy()
            }
            suite.expect(mac.engine.apply(setting == .dockDelay ? .number(0.5) : .off, to: setting) == .notWritten
                            && same(mac.stored[setting], 1) && mac.savesNothing,
                         "\(setting) is not left changed when another copy took away what was saved")

            let more = Mac()
            suite.expect(change(more, .finderFullPath, to: .on) && change(more, setting, to: newValue(setting)), "two change")
            let kept = more.stored[setting]
            more.beforeWriting = { [unowned more] in
                _ = more.engine.undoAll()
                more.engine.tidy()
            }
            suite.expect(more.engine.apply(setting == .dockDelay ? .number(1.5) : .off, to: setting)
                            == (setting == .dockDelay ? .notWritten : .done)
                            && more.stored[.finderFullPath] == nil && more.saved.entry(for: .finderFullPath) == nil,
                         "nor is anything saved again for what the other copy put back")
            suite.expect(setting == .dockDelay
                            ? same(more.stored[setting], kept) && more.owed(setting) == .undo && more.engine.undo(setting) == .done
                            : more.stored.isEmpty && more.savesNothing,
                         "and what is left of \(setting) can be undone")
        }
        let mac = Mac()
        suite.expect(isTrying(mac.engine.apply(.on, to: .finderQuit)) && mac.engine.undoAll().restored == [.finderQuit]
                        && mac.engine.keep() == .done && mac.stored.isEmpty && mac.savesNothing,
                     "keeping a change another copy has undone keeps nothing")
    }

    private static func restarts(_ suite: TestSuite) {
        for setting in [HiddenSetting.dockSpeed, .finderFullPath] {
            let value = newValue(setting)
            let process = setting.restarts ?? .dock
            let gone = Mac(stored: [setting: 1])
            gone.comesBackAfter = nil
            let began = gone.clock
            suite.expect(gone.engine.apply(setting == .dockSpeed ? value : .off, to: setting) == .notRestarted
                            && same(gone.stored[setting], 1) && gone.savesNothing,
                         "\(process.rawValue) does not come back: \(setting) is undone")
            suite.expect(gone.clock.timeIntervalSince(began) < HiddenSettingsSupport.restartLimit + 1,
                         "after a wait that ends (\(gone.clock.timeIntervalSince(began)) s)")

            let busy = Mac(stored: [setting: 1])
            busy.refusesToRestart = true
            suite.expect(busy.engine.apply(setting == .dockSpeed ? value : .off, to: setting) == .notRestarted
                            && same(busy.stored[setting], 1) && busy.savesNothing && busy.restarted.isEmpty,
                         "\(process.rawValue) refuses to restart: \(setting) is undone")

            let mac = Mac()
            suite.expect(change(mac, setting, to: value), "\(setting) changes")
            mac.refusesToRestart = true
            let before = mac.clock
            suite.expect(mac.engine.undo(setting) == .restartOwed && mac.stored.isEmpty && mac.savesNothing
                            && mac.clock == before,
                         "\(setting) goes back, says that \(process.rawValue) has to restart, and does not wait for it")
            let missing = Mac()
            missing.running[process] = nil
            suite.expect(isTrying(missing.engine.apply(value, to: setting)) && missing.running[process] != nil,
                         "\(process.rawValue) that was closed is waited for")
        }
        // The first one goes back and the Dock is still on its way.
        let twice = Mac()
        suite.expect(isTrying(twice.engine.apply(.on, to: .dockSizeLocked))
                        && isTrying(twice.engine.apply(.number(0.5), to: .dockDelay))
                        && twice.stored[.dockSizeLocked] == nil && same(twice.runs[.dock]?[.dockDelay], 0.5),
                     "a second change while the Dock comes back from the first waits for it")
    }

    // MARK: Keeping it

    private static func keeping(_ suite: TestSuite) {
        let mac = Mac(stored: [.dockDelay: 1])
        let outcome = mac.engine.apply(.number(0.5), to: .dockDelay)
        suite.expect(outcome == .trying(.dockDelay, deadline: mac.clock + 20) && HiddenSettingsEngine.hasTrial(in: mac.store)
                        && same(mac.runs[.dock]?[.dockDelay], 0.5),
                     "the twenty seconds start when the Dock is back")
        suite.expect(mac.engine.keep() == .done && !HiddenSettingsEngine.hasTrial(in: mac.store)
                        && HiddenSettingsEngine.owesAnything(in: mac.store) && same(mac.stored[.dockDelay], 0.5),
                     "kept, it stays and can still be undone")
        let writes = mac.writes, restarted = mac.restarted
        suite.expect(mac.engine.giveUpTrial() == .done && mac.writes == writes && mac.restarted == restarted,
                     "and the next launch does nothing")

        suite.expect(isTrying(mac.engine.apply(.number(1.5), to: .dockDelay)) && mac.engine.giveUpTrial() == .done
                        && same(mac.stored[.dockDelay], 0.5) && mac.owed(.dockDelay) == .undo,
                     "not kept, it goes back to what was kept before")
        settle(mac)
        suite.expect(mac.running[.dock] != nil && same(mac.runs[.dock]?[.dockDelay], 0.5), "and the Dock reads that")
        suite.expect(mac.engine.undo(.dockDelay) == .done && same(mac.stored[.dockDelay], 1), "which can still be undone")

        suite.expect(isTrying(mac.engine.apply(.on, to: .dockSizeLocked)) && isTrying(mac.engine.apply(.on, to: .finderQuit))
                        && mac.stored[.dockSizeLocked] == nil && same(mac.stored[.finderQuit], true),
                     "a change that nobody kept goes back before the next one")
        suite.expect(mac.engine.giveUpTrial(restarting: false) == .done && mac.stored[.finderQuit] == nil
                        && mac.restarted.last == .finder && mac.restarted.filter { $0 == .finder }.count == 1,
                     "at logout it goes back without restarting anything")

        let full = Mac()
        suite.expect(isTrying(full.engine.apply(.on, to: .dockSizeLocked)), "the lock is tried")
        full.diskIsFull = true
        suite.expect(full.engine.keep() == .notSaved && full.stored.isEmpty,
                     "a change that cannot be kept goes back in sight, not at the next launch")
        full.diskIsFull = false
        suite.expect(full.engine.giveUpTrial() == .done && full.stored.isEmpty && full.savesNothing,
                     "and leaves nothing behind")

        let outside = Mac(stored: [.dockDelay: 1])
        suite.expect(isTrying(outside.engine.apply(.number(0.5), to: .dockDelay)), "the delay is tried")
        outside.stored[.dockDelay] = 1.75
        suite.expect(outside.engine.giveUpTrial() == .done && same(outside.stored[.dockDelay], 1.75)
                        && outside.owed(.dockDelay) == .changedOutside,
                     "changed by something else while it waited, it is left alone")
        suite.expect(outside.engine.undo(.dockDelay, replacing: true) == .done && same(outside.stored[.dockDelay], 1),
                     "and can still go back to the first one")
    }

    private static func countdown(_ suite: TestSuite) {
        let start = Date(timeIntervalSince1970: 1_000)
        func watch(mayBeQuit: Bool = false) -> HiddenSettingWatch {
            HiddenSettingWatch(deadline: start + 20, processID: 5, mayBeQuit: mayBeQuit)
        }
        var quiet = watch()
        let verdicts = (1...20).map { quiet.tick(now: start + Double($0), processID: 5) }
        suite.expect(verdicts.first == .waiting(seconds: 19) && verdicts[18] == .waiting(seconds: 1) && verdicts[19] == .ranOut,
                     "twenty seconds, and then it goes back")
        var stopped = watch()
        let still = (1...20).map { _ in stopped.tick(now: start - 3_600, processID: 5) }
        suite.expect(still[18] == .waiting(seconds: 1) && still[19] == .ranOut, "a clock set back does not make it longer")
        var slept = watch()
        suite.expect(slept.tick(now: start + 4_000, processID: 5) == .ranOut, "nor does sleep")

        var closes = watch()
        suite.expect(closes.tick(now: start + 1, processID: 6) == .waiting(seconds: 19)
                        && closes.tick(now: start + 2, processID: nil) == .waiting(seconds: 18)
                        && closes.tick(now: start + 3, processID: 7) == .keepsClosing,
                     "a Dock that closes again and again is noticed")
        for mayBeQuit in [false, true] {
            var missing = watch(mayBeQuit: mayBeQuit)
            let gone = (1...6).map { missing.tick(now: start + Double($0), processID: nil) }
            suite.expect(gone[4] == .waiting(seconds: 15) && gone[5] == (mayBeQuit ? .waiting(seconds: 14) : .keepsClosing),
                         mayBeQuit ? "quitting the Finder to try the option is not a failure" : "so is one that stays closed")
        }
    }

    /// The app is killed around every call it makes. Opened again, it must
    /// leave each option as it was, and the Dock or the Finder running it.
    private static func closedAtEachStep(_ suite: TestSuite) {
        // `reread`: what runs has to have read the value that went back. An
        // undo cut between its write and its restart leaves that for the next
        // time the Dock or the Finder starts.
        func crashes(_ what: String, from first: Mac, original: [HiddenSetting: Any], reread: Bool = false,
                     during work: (HiddenSettingsEngine) -> Void) {
            first.moments = []
            work(first.engine)
            let moments = first.moments
            var launch: [Int] = [], command: [Int] = []
            for (index, moment) in moments.enumerated() {
                let opened = Mac("hidden-settings-crash", after: moment)
                opened.engine.recover()
                // What was not a trial is undone from the page.
                let undone = opened.engine.undoAll()
                settle(opened)
                let runs = !reread || SystemUIProcess.allCases.allSatisfy {
                    opened.running[$0] != nil && same(opened.runs[$0], original)
                }
                if !(runs && same(opened.stored, original) && opened.savesNothing
                        && undone.failed.isEmpty && undone.leftAlone.isEmpty) { launch.append(index) }
                let terminal = Mac("hidden-settings-crash", after: moment)
                _ = terminal.engine.undoAll()
                if !(same(terminal.stored, original) && terminal.savesNothing) { command.append(index) }
            }
            suite.expect(moments.count > 4 && launch.isEmpty, "\(what), closed at any of \(moments.count) moments: undone (\(launch))")
            suite.expect(command.isEmpty, "\(what): also from the command line (\(command))")
        }
        for (setting, before) in [(HiddenSetting.dockDelay, nil), (.dockDelay, 1), (.finderQuit, "NO"), (.noNetworkStores, 0)]
            as [(HiddenSetting, Any?)] {
            var original: [HiddenSetting: Any] = [:]
            original[setting] = before
            let value = newValue(setting)
            crashes("changing \(setting)", from: Mac(stored: original), original: original, reread: setting.restarts != nil) {
                _ = $0.apply(value, to: setting)
            }
            let kept = Mac(stored: original)
            suite.expect(change(kept, setting, to: value), "\(setting) changes")
            crashes("undoing \(setting)", from: kept, original: original) { _ = $0.undo(setting) }
        }
        let trying = Mac(stored: [.dockSpeed: 1])
        suite.expect(isTrying(trying.engine.apply(.number(0.5), to: .dockSpeed)), "the speed is tried")
        crashes("giving up", from: trying, original: [.dockSpeed: 1]) { $0.giveUpTrial() }
        let gone = Mac(stored: [.dockSpeed: 1])
        gone.comesBackAfter = 60
        crashes("a slow Dock", from: gone, original: [.dockSpeed: 1], reread: true) { _ = $0.apply(.number(0.5), to: .dockSpeed) }
        let several = Mac(stored: [.dockSpeed: 1, .finderFullPath: false])
        suite.expect(change(several, .dockSpeed, to: .number(0.5)) && change(several, .finderFullPath, to: .on)
                        && change(several, .noNetworkStores, to: .on), "three options change")
        crashes("putting everything back", from: several, original: [.dockSpeed: 1, .finderFullPath: false]) { _ = $0.undoAll() }

        let first = Mac()
        suite.expect(change(first, .dockDelay, to: .number(0.5)), "the delay changes")
        first.moments = []
        _ = first.engine.apply(.number(1.5), to: .dockDelay)
        let lost = first.moments.filter { moment in
            let opened = Mac("hidden-settings-crash", after: moment)
            opened.engine.giveUpTrial()
            return !(same(opened.stored[.dockDelay], 0.5) && opened.owed(.dockDelay) == .undo)
        }
        suite.expect(lost.isEmpty, "closed during a second change, the first one is still there and can be undone (\(lost.count))")
    }

    /// The power goes after an option went back and before the disk has it:
    /// it is found changed again, and what to put back is still there.
    private static func powerCut(_ suite: TestSuite) {
        let ways: [(String, (Mac) -> Void)] = [
            ("undone", { _ = $0.engine.undo(.finderQuit) }), ("all undone", { _ = $0.engine.undoAll() }),
            ("turned back", { _ = $0.engine.apply(.off, to: .finderQuit) }),
            ("taken out", {
                $0.defaults.set(false, forKey: AppFeature.hiddenSettings.availabilityKey)
                $0.engine.recover()
            }),
        ]
        for (name, goBack) in ways {
            let mac = Mac(stored: [.finderQuit: "NO"])
            suite.expect(change(mac, .finderQuit, to: .on), "the option changes")
            let onDisk = mac.stored
            goBack(mac)
            suite.expect(same(mac.stored[.finderQuit], "NO") && mac.owed(.finderQuit) == .nothing, "\(name), it is as it was")
            let cut = Mac("hidden-settings-cut", stored: onDisk)
            cut.journal = mac.journal
            suite.expect(cut.owed(.finderQuit) == .undo && cut.engine.undoAll().restored == [.finderQuit]
                            && same(cut.stored[.finderQuit], "NO") && cut.savesNothing,
                         "\(name), and without power before the disk has it, it can still go back")
            suite.expect(mac.savesNothing, "\(name), with nothing saved once it has")
        }
        let trying = Mac()
        suite.expect(isTrying(trying.engine.apply(.on, to: .finderQuit)), "the option is tried")
        let onDisk = trying.stored
        trying.engine.giveUpTrial()
        let cut = Mac("hidden-settings-cut", stored: onDisk)
        cut.journal = trying.journal
        suite.expect(trying.stored.isEmpty && !HiddenSettingsEngine.hasTrial(in: trying.store)
                        && cut.engine.undo(.finderQuit) == .done && cut.stored.isEmpty,
                     "so can one that nobody kept")
        // Tried again right away, it is still one that was never there.
        suite.expect(isTrying(trying.engine.apply(.on, to: .finderQuit)) && trying.engine.undoAll().restored == [.finderQuit]
                        && trying.stored.isEmpty, "tried twice in a row, it goes back too")
        // The app closes before the disk has it. The next launch tidies.
        trying.engine.recover()
        suite.expect(trying.journal == nil, "a launch lets go of what is as it was")
    }

    /// What was there before is on the disk, or nothing is changed.
    private static func savedInAFile(_ suite: TestSuite) {
        let folder = URL(fileURLWithPath: ScratchDefaults.domain("hidden-settings-store"), isDirectory: true)
        let file = folder.appendingPathComponent(HiddenSettingsStore.fileName)
        let store = HiddenSettingsStore(url: file)
        let fields: [String: Any] = ["records": ["dockDelay": HiddenSettingRecord(before: 1, wrote: 0.35).encoded]]
        func lock(_ locked: Bool) { try? FileManager.default.setAttributes([.immutable: locked], ofItemAtPath: folder.path) }

        suite.expect(store.load() == nil && !HiddenSettingsEngine.owesAnything(in: store) && store.save(nil)
                        && !FileManager.default.fileExists(atPath: folder.path),
                     "without a file nothing is owed, and none is made")
        suite.expect(store.save(fields) && same(store.load(), fields) && HiddenSettingsEngine.owesAnything(in: store)
                        && (try? FileManager.default.attributesOfItem(atPath: file.path))?[.posixPermissions] as? Int == 0o600,
                     "what was saved comes back from the file, which only this user reads")
        lock(true)
        suite.expect(!store.save(["records": ["finderQuit": [String: Any]()]]) && same(store.load(), fields),
                     "a folder that takes nothing says so, and keeps what it had")
        suite.expect(!store.save(nil) && same(store.load(), fields), "also when there is nothing left to save")
        let mac = Mac(stored: [.noNetworkStores: 1])
        let blocked = HiddenSettingsEngine(defaults: mac.defaults, store: store, system: mac.system)
        suite.expect(blocked.apply(.off, to: .noNetworkStores) == .notSaved && mac.writes == 0,
                     "so nothing of macOS is changed")
        lock(false)
        suite.expect(store.save(nil) && store.load() == nil && !FileManager.default.fileExists(atPath: file.path),
                     "with nothing left to put back the file goes away")
        suite.expect(!HiddenSettingsStore(url: nil).save(fields), "nor is anything saved without a place for it")

        guard store.save(fields), let whole = try? Data(contentsOf: file) else { return suite.expect(false, "the file is there") }
        for (name, bytes) in [("cut short", whole.prefix(whole.count / 2)), ("empty", Data()), ("something else", Data("text".utf8))] {
            try? bytes.write(to: file)
            let cut = Mac(stored: [.dockDelay: 0.35])
            let engine = HiddenSettingsEngine(defaults: cut.defaults, store: store, system: cut.system)
            suite.expect(HiddenSettingsEngine.owesAnything(in: store) && engine.rows()[.dockDelay]?.owed == .lost
                            && engine.apply(.number(1), to: .dockDelay) == .leftAlone && cut.writes == 0,
                         "a file that is \(name) is not taken for one that owes nothing")
        }
    }

    // MARK: What is not ours to write

    private static func managed(_ suite: TestSuite) {
        let mac = Mac()
        suite.expect(change(mac, .dockSizeLocked, to: .on) && change(mac, .noNetworkStores, to: .on), "two options change")
        mac.managed = [.dockSizeLocked: false, .dockDelay: 0.3]
        let writes = mac.writes
        let row = mac.engine.rows()[.dockDelay]
        suite.expect(row?.state == .managed && row?.shown == .value(.number(0.3)) && row?.canBeSet(tested: true, offered: true) == false,
                     "a value from a profile is shown and cannot be changed")
        suite.expect(mac.engine.apply(.number(1), to: .dockDelay) == .leftAlone && mac.engine.undo(.dockSizeLocked) == .leftAlone
                        && mac.writes == writes, "nor written")
        let report = mac.engine.undoAll()
        suite.expect(report.leftAlone == [.dockSizeLocked] && report.restored == [.noNetworkStores] && report.failed.isEmpty,
                     "putting everything back leaves it alone")
        mac.managed = [:]
        suite.expect(mac.owed(.dockSizeLocked) == .undo && mac.engine.undo(.dockSizeLocked) == .done && mac.stored.isEmpty,
                     "and without the profile it can be undone")
        suite.expect(isTrying(mac.engine.apply(.on, to: .dockSizeLocked)), "the lock is tried")
        mac.managed = [.dockSizeLocked: false]
        suite.expect(mac.engine.giveUpTrial() == .done && mac.saved.savedTrial == nil, "a profile that comes in the middle ends the wait")
        mac.managed = [:]
        suite.expect(mac.owed(.dockSizeLocked) == .undo, "and what was written is still owed")
    }

    private static func versions(_ suite: TestSuite) {
        suite.expect(HiddenSettingsSupport.testedVersions == [.init(major: 26, minor: 7)]
                        && HiddenSettingsSupport.isTested(.init(OperatingSystemVersion(majorVersion: 26, minorVersion: 7, patchVersion: 4))),
                     "the options were tried on macOS 26.7, whatever the last number")
        let mac = Mac(stored: [.dockDelay: 1])
        suite.expect(change(mac, .dockDelay, to: .number(0.5)) && isTrying(mac.engine.apply(.on, to: .finderQuit)), "two options change")
        for version in [(26, 6), (26, 8), (27, 0), (15, 7)] {
            mac.version = .init(major: version.0, minor: version.1)
            let writes = mac.writes
            suite.expect(HiddenSetting.allCases.allSatisfy { mac.engine.apply(newValue($0), to: $0) == .leftAlone } && mac.writes == writes,
                         "nothing new can be set on macOS \(mac.version.text)")
        }
        suite.expect(mac.engine.giveUpTrial() == .done && mac.stored[.finderQuit] == nil,
                     "a change that waited while macOS was updated still goes back")
        suite.expect(mac.engine.undo(.dockDelay) == .done && same(mac.stored[.dockDelay], 1),
                     "and everything can be undone on a version nobody tried")
        mac.defaults.set(false, forKey: AppFeature.hiddenSettings.availabilityKey)
        mac.version = HiddenSettingsSupport.testedVersions[0]
        suite.expect(mac.engine.apply(.on, to: .finderQuit) == .leftAlone && mac.stored[.finderQuit] == nil,
                     "nothing is written once the feature is taken out")
    }

    // MARK: Several

    private static func inEitherOrder(_ suite: TestSuite) {
        let original: [HiddenSetting: Any] = [.dockDelay: "0.3", .finderFullPath: 0]
        let all: [HiddenSetting] = [.dockDelay, .dockSpeed, .finderFullPath, .noNetworkStores]
        for first in all {
            for second in all where second != first {
                for order in [[first, second], [second, first]] {
                    let mac = Mac(stored: original)
                    let changed = change(mac, first, to: newValue(first)) && change(mac, second, to: newValue(second))
                    let half = mac.engine.undo(order[0]) == .done && mac.owed(order[0]) == .nothing && mac.owed(order[1]) == .undo
                    let whole = mac.engine.undo(order[1]) == .done
                    suite.expect(changed && half && whole && same(mac.stored, original) && mac.savesNothing,
                                 "\(first) then \(second), undone starting with \(order[0])")
                }
            }
        }
    }

    private static func everythingBack(_ suite: TestSuite) {
        let original: [HiddenSetting: Any] = [.dockDelay: 1, .dockSizeLocked: "YES", .finderFullPath: false, .screenshotsWithoutDate: true]
        let mac = Mac(stored: original)
        suite.expect(HiddenSetting.allCases.allSatisfy {
            change(mac, $0, to: $0 == .dockSizeLocked ? .off : newValue($0))
        }, "all nine change")
        mac.restarted = []
        let report = mac.engine.undoAll()
        suite.expect(report == .init(restored: HiddenSetting.allCases) && same(mac.stored, original) && mac.savesNothing,
                     "everything goes back, types included (\(report))")
        suite.expect(mac.restarted == [.dock, .finder], "with one restart of each (\(mac.restarted))")
        suite.expect(mac.engine.undoAll() == .init() && mac.restarted.count == 2, "a second time there is nothing to do")

        suite.expect(change(mac, .noNetworkStores, to: .on) && isTrying(mac.engine.apply(.on, to: .finderQuit)), "one kept and one tried")
        mac.restarted = []
        suite.expect(mac.engine.undoAll().restored.sorted { $0.rawValue < $1.rawValue } == [.finderQuit, .noNetworkStores]
                        && same(mac.stored, original) && mac.restarted == [.finder],
                     "the one that waits goes back too")

        suite.expect(change(mac, .dockSpeed, to: .number(0.5)) && change(mac, .finderQuit, to: .on), "two change")
        mac.refusesToRestart = true
        suite.expect(mac.engine.undoAll().restartOwed == [.dock, .finder] && same(mac.stored, original),
                     "what could not restart is said")
        let lines = HiddenSettingsCommand.lines(.init(restored: [.dockDelay], leftAlone: [.finderQuit], failed: [.noNetworkStores],
                                                      restartOwed: [.dock]))
        suite.expect(lines.count == 4 && lines[0].hasPrefix("com.apple.dock autohide-delay") && lines[2].contains("could not be put back"),
                     "the command names each option as macOS does (\(lines))")
        suite.expect(HiddenSettingsCommand.lines(.init()) == ["nothing to put back"], "and says when there is none")
    }

    private static func removal(_ suite: TestSuite) {
        let mac = Mac()
        suite.expect(change(mac, .dockDelay, to: .number(0.5)) && change(mac, .noNetworkStores, to: .on)
                        && change(mac, .screenshotsWithoutDate, to: .on), "three options change")
        mac.stored[.dockDelay] = 0.9
        mac.managed = [.screenshotsWithoutDate: true]
        // The feature is already out when its things are put back.
        mac.defaults.set(false, forKey: AppFeature.hiddenSettings.availabilityKey)
        let report = mac.engine.undoAll(removing: true)
        suite.expect(report.failed.isEmpty && report.restored == [.noNetworkStores] && report.leftAlone == [.dockDelay, .screenshotsWithoutDate]
                        && same(mac.stored[.dockDelay], 0.9) && mac.savesNothing,
                     "taking the feature out puts back its own changes and lets go of the others (\(report))")
        suite.expect(!HiddenSettingsEngine.owesAnything(in: mac.store), "so nothing keeps the app from being removed")

        let stuck = Mac()
        suite.expect(change(stuck, .noNetworkStores, to: .on), "the option changes")
        stuck.refusesToWrite = true
        suite.expect(stuck.engine.undoAll(removing: true).failed == [.noNetworkStores] && stuck.owed(.noNetworkStores) == .undo,
                     "one that could not be put back is still saved")
        stuck.refusesToWrite = false
        stuck.engine.recover()
        suite.expect(same(stuck.stored[.noNetworkStores], true), "a launch with the feature leaves a kept change alone")
        stuck.defaults.set(false, forKey: AppFeature.hiddenSettings.availabilityKey)
        stuck.refusesToWrite = true
        stuck.engine.recover()
        suite.expect(stuck.owed(.noNetworkStores) == .undo, "without it, one that still cannot be put back stays saved")
        stuck.refusesToWrite = false
        stuck.engine.recover()
        suite.expect(stuck.stored.isEmpty && stuck.savesNothing, "and goes back at the next launch that can")
        let writes = stuck.writes
        stuck.engine.recover()
        suite.expect(stuck.writes == writes, "which is the last one that does anything")
    }

    /// Only the part that decides whether to go on is run, on a home folder
    /// of its own: the rest would remove the app of this Mac.
    private static func uninstallScript(_ suite: TestSuite) {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Tools/uninstall.sh")
        let lines = ((try? String(contentsOf: script, encoding: .utf8)) ?? "").components(separatedBy: "\n")
        guard let detach = lines.firstIndex(where: { $0.contains("--uninstall") }),
              let start = lines.firstIndex(where: { $0.hasPrefix("OWED=") }),
              let end = lines[start...].firstIndex(of: "fi"),
              let removes = lines.firstIndex(where: { $0.hasPrefix("rm ") || $0.hasPrefix("tccutil ") }) else {
            return suite.expect(false, "the uninstall script looks for what is still owed")
        }
        suite.expect(detach < start && end < removes, "after the app had its chance and before anything is removed")
        let home = URL(fileURLWithPath: ScratchDefaults.domain("hidden-settings-home"), isDirectory: true)
        let store = HiddenSettingsStore(url: home.appendingPathComponent("Library/Application Support/app/\(HiddenSettingsStore.fileName)"))
        let code = "HOME=\"$1\" BUNDLE=app\n" + lines[start...end].joined(separator: "\n") + "\necho removed"
        func goesOn() -> Bool {
            let result = Shell.run("/bin/zsh", ["-f", "-c", code, "uninstall", home.path])
            return result.status == 0 && result.output == "removed\n"
        }
        suite.expect(goesOn(), "with nothing owed the app is removed")
        suite.expect(store.save(["records": ["noNetworkStores": HiddenSettingRecord(before: nil, wrote: true).encoded]]) && !goesOn(),
                     "with something owed the app stays, and so does how it was")
        suite.expect(store.save(nil) && goesOn(), "and it goes once that is back")
    }

    // MARK: The page

    private static func page(_ suite: TestSuite) {
        let mac = Mac(stored: [.dockDelay: "fast"])
        mac.journal = ["records": ["finderQuit": "text"]]
        mac.stored[.finderQuit] = true
        let rows = mac.engine.rows()
        suite.expect(rows.count == HiddenSetting.allCases.count, "there is a row for each option")
        suite.expect(rows[.dockDelay]?.canBeSet(tested: true, offered: true) == false
                        && rows[.finderQuit]?.canBeSet(tested: true, offered: true) == false,
                     "one with an unknown or a lost value cannot be set")
        let row = rows[.dockSpeed]
        suite.expect(row?.canBeSet(tested: true, offered: true) == true && row?.canBeSet(tested: false, offered: true) == false
                        && row?.canBeSet(tested: true, offered: false) == false,
                     "nor one on another macOS, or of no use on this Mac")
        for (displays, replaced, offered) in [(1, false, false), (2, false, true), (2, true, false), (0, false, false)] {
            suite.expect(HiddenSettingsSupport.offers(.switcherAllDisplays, displays: displays, replacesCommandTab: replaced) == offered,
                         "the macOS switcher on \(displays) displays, replaced: \(replaced)")
        }
        suite.expect(HiddenSettingsSupport.offers(.dockDelay, displays: 1, replacesCommandTab: true), "the others are always there")
        suite.expect(!HiddenSettingsSupport.has(.macOSDefault, .number(0.2)) && HiddenSettingsSupport.has(.macOSDefault, .off)
                        && !HiddenSettingsSupport.has(.macOSDefault, .on),
                     "without the key a switch is off and a slider has no value of its own")
    }

    /// The page's service, on the made-up Mac.
    private static func service(_ suite: TestSuite) {
        func wait(_ condition: () -> Bool) -> Bool {
            let limit = Date() + 5
            while !condition(), Date() < limit { RunLoop.main.run(mode: .default, before: Date() + 0.02) }
            return condition()
        }
        let mac = Mac("hidden-settings-service")
        let service = HiddenSettingsService(engine: mac.engine)
        suite.expect(service.rows.isEmpty && mac.moments.isEmpty, "the page reads nothing until it opens")
        service.refresh()
        suite.expect(wait { service.rows.count == HiddenSetting.allCases.count } && mac.writes == 0, "opening it only reads")

        service.apply(.on, to: .noNetworkStores, replacing: false)
        suite.expect(service.isWorking && service.changing == .noNetworkStores, "the row shows that it is working")
        service.apply(.on, to: .screenshotsWithoutDate, replacing: false)
        suite.expect(wait { !service.isWorking } && service.rows[.noNetworkStores]?.shown == .value(.on) && service.question == nil
                        && service.changing == nil && mac.stored[.screenshotsWithoutDate] == nil,
                     "one change at a time, and one that restarts nothing asks nothing")

        service.apply(.on, to: .dockSizeLocked, replacing: false)
        suite.expect(wait { service.question != nil } && service.question?.setting == .dockSizeLocked
                        && service.question?.seconds == 20, "one that restarts the Dock asks to be kept")
        service.undoAll()
        suite.expect(!service.isWorking, "nothing else starts while it asks")
        service.answer(keep: true)
        suite.expect(wait { !service.isWorking } && service.question == nil && mac.saved.savedTrial == nil
                        && same(mac.stored[.dockSizeLocked], true) && service.owesAnything, "kept, it stays")

        // The clock of the made-up Mac is long past, so the first tick is the last.
        service.apply(.on, to: .finderQuit, replacing: false)
        suite.expect(wait { service.question != nil } && wait { service.notice != nil }
                        && service.notice == .init(setting: .finderQuit, message: .ranOut) && mac.stored[.finderQuit] == nil
                        && service.question == nil && mac.journal != nil, "without an answer it goes back by itself")

        service.undoAll()
        suite.expect(wait { service.notice?.message == .allBack } && mac.stored.isEmpty && !service.owesAnything && mac.savesNothing,
                     "and everything goes back from the page")

        service.apply(.on, to: .dockSpeed, replacing: false)
        suite.expect(wait { !service.isWorking } && mac.stored.isEmpty, "a value of another kind is refused")
        service.apply(.on, to: .noNetworkStores, replacing: false)
        suite.expect(wait { !service.isWorking } && same(mac.stored[.noNetworkStores], true), "the option changes")
        mac.stored[.noNetworkStores] = false
        service.undoAll()
        suite.expect(wait { service.notice?.message == .someLeft } && same(mac.stored[.noNetworkStores], false),
                     "what something else changed is left, and said")
        service.undo(.noNetworkStores, replacing: true)
        suite.expect(wait { !service.isWorking } && mac.stored.isEmpty, "asked for, it goes back")

        mac.refusesToWrite = true
        service.apply(.on, to: .noNetworkStores, replacing: false)
        suite.expect(wait { service.notice == .init(setting: .noNetworkStores, message: .outcome(.notWritten)) },
                     "what went wrong is said in its row")
    }

    /// The real calls, on a file in the temporary folder.
    private static func realPreferences(_ suite: TestSuite) {
        let domain = ScratchDefaults.domain("hidden-settings-real")
        func stored(_ key: String) -> Any? {
            guard case .value(let value) = SystemPreference.read(key, in: domain) else { return "not a value" }
            return value
        }
        suite.expect(stored("key") == nil, "a key that is not there reads as such")
        for value in [true, false, 1, 0, 1.0, 0.35, "1", "text", Date(timeIntervalSince1970: 5), [1, 2], ["a": true]] as [Any] {
            suite.expect(SystemPreference.write(value, for: "key", in: domain) && same(stored("key"), value),
                         "\(value) reads back as it was written, type included")
        }
        suite.expect(SystemPreference.write(nil, for: "key", in: domain) && stored("key") == nil, "and nil removes the key")

        for value in [true, 2, 0.35, "text ñ"] as [Any] {
            suite.expect(SystemPreference.writeConfirmed(value, for: "key", in: domain) && same(stored("key"), value),
                         "another process finds \(value) too")
        }
        // Locked, the file stays as it was while this process reads back what
        // it wrote.
        let file = domain + ".plist"
        func lock(_ locked: Bool) { try? FileManager.default.setAttributes([.immutable: locked], ofItemAtPath: file) }
        lock(true)
        suite.expect(!SystemPreference.writeConfirmed(7, for: "key", in: domain), "a locked file is noticed")
        suite.expect(!SystemPreference.writeConfirmed(nil, for: "key", in: domain), "also when a key has to go")
        lock(false)
        suite.expect(same(stored("key"), "text ñ"), "and what is read is what the others have (\(stored("key") ?? "nothing"))")
        suite.expect(SystemPreference.writeConfirmed(nil, for: "key", in: domain) && stored("key") == nil, "unlocked, it is written")
    }

    // MARK: The Finder

    /// A Finder that leaves after some time, or not at all.
    private static func finderRestart(_ suite: TestSuite) {
        final class Finder {
            var steps: [String] = []
            var leaves: Double?
            var clock = 0.0
            var pid: pid_t? = 300
            var agrees = true
            var canReopen = true

            var restart: FinderRestart {
                FinderRestart(processID: { [self] in pid },
                              askToQuit: { [self] in
                                  steps.append("ask")
                                  return agrees
                              },
                              isRunning: { [self] _ in leaves.map { clock < $0 } ?? true },
                              reopen: { [self] pid in
                                  steps.append("reopen \(pid ?? 0)")
                                  return canReopen ? { [self] in steps.append("call off") } : nil
                              },
                              pause: { [self] in clock += $0 })
            }
        }
        let quick = Finder()
        quick.leaves = 0.4
        suite.expect(quick.restart.run() && quick.steps == ["reopen 300", "ask"] && quick.clock < 1,
                     "what opens the Finder again is there before it is asked to quit (\(quick.steps))")
        let late = Finder()
        late.leaves = 90
        suite.expect(!late.restart.run() && late.steps == ["reopen 300", "ask"] && late.clock < 6,
                     "one that leaves late is not waited for, and still finds who opens it (\(late.steps))")
        let refuses = Finder()
        refuses.agrees = false
        suite.expect(!refuses.restart.run() && refuses.steps == ["reopen 300", "ask", "call off"],
                     "one that cannot be asked has nobody waiting for it (\(refuses.steps))")
        let alone = Finder()
        alone.agrees = false
        alone.leaves = 0
        suite.expect(alone.restart.run() && alone.steps == ["reopen 300", "ask"], "one that left by itself meanwhile is opened")
        let closed = Finder()
        closed.pid = nil
        suite.expect(closed.restart.run() && closed.steps == ["reopen 0"], "one that was closed is opened")
        let unable = Finder()
        unable.canReopen = false
        suite.expect(!unable.restart.run() && unable.steps == ["reopen 300"],
                     "and one that nothing would open again is never asked to quit (\(unable.steps))")
    }

    /// The process that opens it, with a `sleep` in place of the Finder.
    private static func finderReopener(_ suite: TestSuite) {
        let folder = URL(fileURLWithPath: ScratchDefaults.domain("hidden-settings-reopener"), isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let opened = folder.appendingPathComponent("opened")
        // Named after nothing that runs, then as something that does.
        func reopener(after pid: pid_t?, for seconds: Int = 60, name: String = "no such process") -> Process? {
            try? FileManager.default.removeItem(at: opened)
            return FinderRestart.reopener(after: pid, for: seconds, name: name,
                                          command: ["/bin/sh", "-c", "echo \"${LC_ALL-}${HOME-}\" >> \"$1\"", "sh", opened.path])
        }
        func isOpened(within seconds: TimeInterval) -> Bool {
            let limit = Date() + seconds
            while Date() < limit, !FileManager.default.fileExists(atPath: opened.path) { Thread.sleep(forTimeInterval: 0.05) }
            return FileManager.default.fileExists(atPath: opened.path)
        }
        func finder(for seconds: String) -> Process? {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sleep")
            process.arguments = [seconds]
            return (try? process.run()).map { process }
        }
        guard let leaving = finder(for: "0.6"), let helper = reopener(after: leaving.processIdentifier) else {
            return suite.expect(false, "the helper starts")
        }
        suite.expect(!isOpened(within: 0.3), "nothing is opened while it runs")
        suite.expect(isOpened(within: 5), "it is opened when it leaves")
        Thread.sleep(forTimeInterval: 0.3)
        suite.expect((try? String(contentsOf: opened, encoding: .utf8)) == "\n", "without the environment of the app")
        helper.terminate()

        guard let running = finder(for: "30"), let second = reopener(after: running.processIdentifier, for: 1) else {
            return suite.expect(false, "the helper starts again")
        }
        second.waitUntilExit()
        suite.expect(second.terminationStatus == 0 && !isOpened(within: 0), "one that never leaves is waited for so long")
        guard let third = reopener(after: nil, name: "sleep") else { return suite.expect(false, "the helper starts once more") }
        third.waitUntilExit()
        suite.expect(third.terminationStatus == 0 && !isOpened(within: 0), "one that is already back is not opened twice")
        running.terminate()
    }

    private static func texts(_ suite: TestSuite) {
        func fields(_ strings: HiddenSettingsStrings) -> [(name: String, text: String)] {
            Mirror(reflecting: strings).children.compactMap { child in
                child.label.flatMap { name in (child.value as? String).map { (name, $0) } }
            }
        }
        func marks(_ text: String) -> [String] { ["%@", "%d", "%"].map { "\($0)\(text.components(separatedBy: $0).count - 1)" } }
        let english = fields(FeatureStrings.hiddenSettings(.enUS))
        suite.expect(english.count > 50, "the page has its texts (\(english.count))")
        // The names that are the same everywhere, or by chance in some languages.
        let shared: Set<String> = ["sectionDock", "sectionFinder", "secondsFormat", "usualSpeed"]
        for language in AppLanguage.allCases {
            let texts = fields(FeatureStrings.hiddenSettings(language))
            let wrong = zip(english, texts).filter { source, text in
                text.text.trimmingCharacters(in: .whitespaces).isEmpty || text.text.contains("—") || marks(source.text) != marks(text.text)
                    || (language != .enUS && !shared.contains(text.name) && source.text == text.text)
            }.map(\.1.name)
            suite.expect(texts.count == english.count && wrong.isEmpty, "\(language.rawValue) has every text of the page (\(wrong))")
        }
        let names = HiddenSetting.allCases.map(FeatureStrings.hiddenSettings(.enUS).name(of:))
        suite.expect(Set(names).count == names.count, "each option has its own name")
    }
}
