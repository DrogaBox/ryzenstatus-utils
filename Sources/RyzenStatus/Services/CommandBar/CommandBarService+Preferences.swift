// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// What the person decided: pinned, hidden, renamed, learned.
extension CommandBarService {
    func isEnabled(_ source: CommandBarSource) -> Bool {
        source.isAlwaysOn || !disabledCache.contains(source)
    }

    func reloadPreferenceCaches() {
        pinOrderCache = storedPins
        pinCache = Set(pinOrderCache)
        aliasCache = storedAliases
        hiddenCache = storedHiddenKeys
        // Before `reloadFileSearchCaches()`, which asks whether the Files
        // source is on.
        disabledCache = CommandBarPreferences.disabledSources(
            from: UserDefaults.standard.string(forKey: DefaultsKey.commandBarDisabledSources) ?? "")
        usageCache = CommandBarUsage.decode(
            UserDefaults.standard.string(forKey: DefaultsKey.commandBarUsage))
        shortcutCache = rowShortcuts
        compactMode = UserDefaults.standard.bool(forKey: DefaultsKey.commandBarCompactMode)
        hasCustomPosition = positionOffset != .zero
        reloadFileSearchCaches()
    }

    private func reloadFileSearchCaches() {
        // A cached answer belongs to the scopes and ignores that produced it.
        // Changing either invalidates pending and completed searches together.
        let scopesRaw = UserDefaults.standard.string(forKey: DefaultsKey.commandBarFileScopes) ?? ""
        let ignoresRaw = UserDefaults.standard.string(forKey: DefaultsKey.commandBarFileIgnores) ?? ""
        let enabled = isEnabled(.files)
        let signature = "\(enabled)\0\(scopesRaw)\0\(ignoresRaw)"
        guard signature != fileSearchPreferenceSignature else { return }
        fileSearchPreferenceSignature = signature
        fileScopeLoadGeneration &+= 1
        let loadGeneration = fileScopeLoadGeneration
        fileSearch.reset()
        fileScopeCache = []
        fileIgnoreCache = enabled
            ? CommandBarFileSearchSupport.shippedIgnores
                + CommandBarFileSearchSupport.decodeList(ignoresRaw)
            : []
        let saved = CommandBarFileSearchSupport.decodeList(scopesRaw)
        guard enabled, !saved.isEmpty else { return }
        let home = NSHomeDirectory()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let children = (try? FileManager.default.contentsOfDirectory(atPath: home)) ?? []
            let scopes = CommandBarFileSearchSupport.resolvedScopes(
                saved,
                homeDirectory: home,
                homeChildren: children,
                isSearchableDirectory: CommandBarFileSearch.isSearchableDirectory)
            DispatchQueue.main.async {
                guard let self, self.fileScopeLoadGeneration == loadGeneration else { return }
                self.fileScopeCache = scopes
                if self.isVisible { self.refreshResults() }
            }
        }
    }

    func isPinned(_ entry: CommandBarEntry) -> Bool {
        pinCache.contains(entry.stableKey)
    }

    /// The readable name of whatever a stored key points at, so the Settings
    /// lists never show a bare id. Builds the catalog once if this loading
    /// presentation has not prepared it yet.
    func entryTitle(forStableKey key: String) -> String? {
        ensureCatalogIndexed()
        return entriesByStableKey[key]?.title
    }

    /// Keys the catalog can name right now. Settings uses this to drop pins
    /// of features that were uninstalled, without hiding an app pin whose
    /// app is simply not on this Mac at the moment.
    var presentStableKeys: Set<String> {
        ensureCatalogIndexed()
        return Set(entriesByStableKey.keys)
    }

    /// Rebuilds the rows after a hub install or uninstall, so Settings and
    /// an open bar stop offering a feature that is no longer there.
    func noteHubChange() {
        guard AppFeature.commandBar.isAvailable else { return }
        rebuildCatalog()
        rebuildRunningEntries()
        if isVisible { refreshResults() }
        objectWillChange.send()
    }

    /// Settings reads titles through here while SwiftUI draws the page, and a
    /// publish from inside a view update is undefined behavior. So this fills
    /// the lookup maps without assigning `appEntries`. The rows the last scan
    /// built already name the same apps, and the next opening rebuilds them.
    func ensureCatalogIndexed() {
        if entriesByStableKey.isEmpty {
            rebuildCatalog()
            rebuildRunningEntries(apps: false)
        }
    }

    func alias(for entry: CommandBarEntry) -> String? {
        aliasCache[entry.stableKey]
    }

    /// Pinning, naming, hiding and forgetting all write through here so the
    /// list refreshes the instant the person changes their mind.
    func togglePin(_ entry: CommandBarEntry) {
        let next = CommandBarPreferences.togglingPin(entry.stableKey, in: storedPins)
        UserDefaults.standard.set(CommandBarPreferences.encodePins(next), forKey: DefaultsKey.commandBarPins)
        refreshAfterPreferenceChange()
    }

    func setAlias(_ alias: String, for entry: CommandBarEntry) {
        let next = CommandBarPreferences.settingAlias(alias, for: entry.stableKey, in: storedAliases)
        UserDefaults.standard.set(CommandBarPreferences.encodeAliases(next),
                                  forKey: DefaultsKey.commandBarAliases)
        refreshAfterPreferenceChange()
    }

    /// The row that already answers to this name, so the bar can say so
    /// instead of quietly taking the name away from it.
    func rowAlreadyNamed(_ alias: String, excluding entry: CommandBarEntry) -> String? {
        guard let key = CommandBarPreferences.rowUsingAlias(alias, in: storedAliases,
                                                            excluding: entry.stableKey)
        else { return nil }
        return entryTitle(forStableKey: key) ?? FeatureStrings.commandBar(L10n.shared.language).namedTitle
    }

    func toggleHidden(_ entry: CommandBarEntry) {
        let next = CommandBarPreferences.togglingHidden(entry.stableKey, in: storedHiddenKeys)
        UserDefaults.standard.set(CommandBarPreferences.encodeHidden(next),
                                  forKey: DefaultsKey.commandBarHidden)
        refreshAfterPreferenceChange()
    }

    /// Forgets how often this one row was used, so a command run a lot last
    /// month stops crowding the top today. The whole habit can be cleared in
    /// Settings; this is the surgical version, which is what people actually
    /// ask for.
    func resetRanking(_ entry: CommandBarEntry) {
        var usage = CommandBarUsage.decode(
            UserDefaults.standard.string(forKey: DefaultsKey.commandBarUsage))
        usage.removeValue(forKey: entry.id)
        UserDefaults.standard.set(CommandBarUsage.encode(usage), forKey: DefaultsKey.commandBarUsage)
        queryMemory.forget(id: entry.id)
        queryHabitStore.remove(resultID: entry.id)
        UserDefaults.standard.set(CommandBarQueryHabits.encode(queryHabitStore.store),
                                  forKey: DefaultsKey.commandBarQueryHabits)
        refreshAfterPreferenceChange()
    }

    /// Forgets the whole habit, for the button in Settings that offers it.
    /// What one session noticed about what was typed goes with it, or clearing
    /// the ranking would leave half of it standing.
    func forgetLearnedRanking() {
        CommandBarLearning.forgetAll()
        queryMemory.clear()
        queryHabitStore.forgetAll()
        preparedHabitQuery.reset()
        refreshAfterPreferenceChange()
    }

    func refreshAfterPreferenceChange() {
        reloadPreferenceCaches()
        indexEntries()
        refreshResults()
    }

    /// Storage, battery, memory and Wi-Fi answer within a few milliseconds
    /// of each other right after the bar opens, and each used to rebuild the
    /// whole catalog and rank it again on its own. One rebuild covers them all.
    func scheduleAnswerRefresh(for id: UUID) {
        // The latest opening wins: a reopen inside the window must not be
        // dropped because a rebuild was already queued for the one before.
        let alreadyQueued = pendingAnswerRefresh != nil
        pendingAnswerRefresh = id
        guard !alreadyQueued else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
            guard let self, let id = self.pendingAnswerRefresh else { return }
            self.pendingAnswerRefresh = nil
            guard self.presentationLifecycle.acceptsSharedCacheCompletion(
                startedBy: id, currentID: self.presentationID,
                isVisible: self.isVisible) else { return }
            self.rebuildCatalog()
            self.refreshResults()
        }
    }
}
