// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import Combine

/// The entries, and the index they are searched with.
extension CommandBarService {
    struct EmojiInputs: Equatable {
        let language: AppLanguage
        let skinTone: String
        let accessibility: Bool
    }

    func rebuildCatalog(index: Bool = true) {
        if isVisible && AppFeature.micMute.isAvailable {
            if micMuteChanges == nil {
                let mic = MicMuteService.shared
                micMuteChanges = mic.$isMuted.combineLatest(mic.$warning)
                    .dropFirst()
                    .sink { [weak self] _ in
                        guard let self else { return }
                        self.scheduleAnswerRefresh(for: self.presentationID)
                    }
            }
        } else {
            micMuteChanges = nil
        }
        catalog = CommandBarCatalog.build(automationDenied: finderAutomationDenied)
        // The emoji rows are most of the pool and depend on nothing the
        // catalog's other rebuild triggers touch, so they are kept until one
        // of their own inputs moves. Assigning them again would also drop
        // their folded copy and refold every one.
        let emojiInputs = EmojiInputs(
            language: L10n.shared.language,
            skinTone: UserDefaults.standard.string(forKey: DefaultsKey.commandBarEmojiSkinTone) ?? "",
            accessibility: Permissions.shared.accessibility)
        if emojiEntries.isEmpty || emojiInputs != builtEmojiInputs {
            emojiEntries = CommandBarCatalog.emojiEntries(bar: FeatureStrings.commandBar(L10n.shared.language))
            builtEmojiInputs = emojiInputs
        }
        builtLanguage = L10n.shared.language
        if index { indexEntries() }
    }

    /// Global shortcuts need fresh runnable closures. This deliberately never
    /// borrows the title cache, whose entries are metadata and may be stale.
    func freshFullEntry(forStableKey key: String) -> CommandBarEntry? {
        rebuildCatalog(index: false)
        rebuildRunningEntries(index: false)
        return indexableEntries.last { $0.stableKey == key }
    }

    /// The lists the pool is made of, in the order it builds them: what
    /// the Mac holds first, what is borrowed after.
    enum PoolSection: CaseIterable {
        case selection, killProcess, uninstallSelection, catalog, apps, uninstallApps, macSettings, windows, quit, menus, emoji
    }

    private func entries(in section: PoolSection) -> [CommandBarEntry] {
        switch section {
        case .selection: return selectionEntries
        case .uninstallSelection: return uninstallSelectionEntries
        case .uninstallApps: return uninstallEntries
        case .killProcess: return killProcessEntries
        case .catalog: return catalog
        case .apps: return appEntries
        case .macSettings: return macSettingsEntries
        case .windows: return windowEntries
        case .quit: return quitEntries
        case .menus: return menuEntries
        case .emoji: return emojiEntries
        }
    }

    /// Every row the bar can rank right now.
    private var indexableEntries: [CommandBarEntry] {
        PoolSection.allCases.flatMap { entries(in: $0) }
    }

    func clearIndex() {
        entriesByID = [:]
        normalizedByID = [:]
        entriesByStableKey = [:]
        // Nothing folded outlives the panel.
        foldedSections = [:]
    }

    private static func baseFold(_ entry: CommandBarEntry) -> (title: String, keywords: String) {
        (CommandBarSearch.normalized(entry.matchTitle ?? entry.title),
         CommandBarSearch.normalized(entry.keywords))
    }

    func indexEntries() {
        // Folding a thousand titles on every keystroke is the one thing that
        // could make typing feel heavy. It happens here instead, once per list
        // per rebuild: a list nobody assigned again keeps the copy it has.
        let names = aliasCache
        if foldedSections[.emoji] == nil {
            let base = emojiBaseFold ?? emojiEntries.map(Self.baseFold)
            emojiBaseFold = base
            foldedSections[.emoji] = zip(emojiEntries, base).map { entry, folded in
                let alias = names[entry.stableKey]
                    .map { " " + CommandBarSearch.normalized($0) } ?? ""
                return (folded.title, folded.keywords + alias)
            }
        }
        for section in PoolSection.allCases where foldedSections[section] == nil {
            foldedSections[section] = entries(in: section).map { entry in
                // A name the person gave is searchable text like any other, so
                // the row surfaces even when its real title shares nothing with it.
                let alias = names[entry.stableKey]
                    .map { " " + CommandBarSearch.normalized($0) } ?? ""
                return (CommandBarSearch.normalized(entry.matchTitle ?? entry.title),
                        CommandBarSearch.normalized(entry.keywords) + alias)
            }
        }
        // The three maps are built from nothing every time, so a row that left
        // its list - the menus of the app that was in front a moment ago -
        // cannot stay pressable.
        entriesByID = [:]
        normalizedByID = [:]
        entriesByStableKey = [:]
        for section in PoolSection.allCases {
            for (entry, folded) in zip(entries(in: section), foldedSections[section] ?? []) {
                entriesByID[entry.id] = entry
                entriesByStableKey[entry.stableKey] = entry
                normalizedByID[entry.id] = folded
            }
        }
    }

    /// The rows that depend on what is running right now. Cheap enough to
    /// redo on every open, which is the only way the live dot tells the truth.
    func rebuildRunningEntries(index: Bool = true, apps: Bool = true) {
        let bar = FeatureStrings.commandBar(L10n.shared.language)
        let running = Self.openApplications(NSWorkspace.shared.runningApplications)
        // Apps of the menu bar get the live dot but no row to quit them:
        // background helpers run the same way and would bury the real apps.
        quitEntries = CommandBarCatalog.quitEntries(running.filter { $0.activationPolicy == .regular }, bar: bar)
        if apps {
            let bundleIDs = Set(running.compactMap(\.bundleIdentifier))
            let paths = Set(running.compactMap { $0.bundleURL?.standardizedFileURL.path })
            appEntries = CommandBarCatalog.appEntries(cachedApps,
                                                      runningBundleIDs: bundleIDs,
                                                      runningPaths: paths,
                                                      bar: bar)
        }
        uninstallEntries = CommandBarCatalog.uninstallEntries(cachedApps,
                                                              uninstallable: uninstallableAppIDs,
                                                              bar: bar)
        if index { indexEntries() }
    }
}
