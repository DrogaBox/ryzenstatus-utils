// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// What a row does, and its shortcut.
extension CommandBarService {
    /// The number typed after the verb ("brilho 40"), read from the field at
    /// the moment it is used. Never stored: a value cached during a search
    /// pass outlives the text it came from.
    var typedNumber: Int? {
        CommandBarSearch.splitTrailingNumber(query.trimmingCharacters(in: .whitespaces)).number
    }


    /// Straight from disk, and named so. Only the helpers that change one of
    /// these lists may read them: a read-modify-write has to start from what
    /// is stored, or it would write back a copy taken before Settings edited
    /// it. Everything that only reads - the ranking, the chips, the browse
    /// list - uses the caches below, which is what keeps one keystroke from
    /// decoding the same handful of strings over and over.
    var storedAliases: [String: String] {
        CommandBarPreferences.decodeAliases(
            UserDefaults.standard.string(forKey: DefaultsKey.commandBarAliases))
    }

    var storedPins: [String] {
        CommandBarPreferences.decodePins(
            UserDefaults.standard.string(forKey: DefaultsKey.commandBarPins) ?? "")
    }

    var rowShortcuts: [String: GlobalShortcut] {
        CommandBarRowShortcuts.decode(
            UserDefaults.standard.string(forKey: DefaultsKey.commandBarRowShortcuts))
    }

    func rowShortcut(for entry: CommandBarEntry) -> GlobalShortcut? {
        shortcutCache[entry.stableKey]
    }

    /// Binds (or with nil clears) one row's own combination and registers it
    /// straight away, so the key works before the bar is even closed.
    /// A combination macOS answers is refused rather than taken over: the
    /// system answers such a key before any application hotkey sees it, and
    /// RyzenStatus has no system-shortcut take-over engine to claim it with.
    @discardableResult
    func setRowShortcut(_ shortcut: GlobalShortcut?, for entry: CommandBarEntry) -> String? {
        guard AppFeature.commandBar.isAvailable else { return nil }
        guard let shortcut else {
            storeRowShortcut(nil, forKey: entry.stableKey)
            return nil
        }
        if let message = rowShortcutIssue(shortcut, for: entry) { return message }
        storeRowShortcut(shortcut, forKey: entry.stableKey)
        return nil
    }

    private func storeRowShortcut(_ shortcut: GlobalShortcut?, forKey key: String) {
        let next = CommandBarRowShortcuts.setting(shortcut, for: key, in: rowShortcuts)
        UserDefaults.standard.set(CommandBarRowShortcuts.encode(next),
                                  forKey: DefaultsKey.commandBarRowShortcuts)
        syncRowHotkeys()
        refreshAfterPreferenceChange()
    }

    /// Every RyzenStatus-side reason to refuse a combination. Whether macOS
    /// answers it is asked afterwards, so a row can offer to take it over.
    private func rowShortcutIssue(_ shortcut: GlobalShortcut, for entry: CommandBarEntry) -> String? {
        let strings = L10n.shared.s
        let text = FeatureStrings.commandBar(L10n.shared.language)
        switch CommandBarRowShortcuts.assignmentIssue(shortcut, for: entry.stableKey, in: rowShortcuts) {
        case .invalid: return strings.shortcutInvalid
        case .occupied(let owner):
            return String(format: strings.shortcutConflictFormat,
                          entryTitle(forStableKey: owner) ?? text.namedTitle)
        case .full: return String(format: text.rowShortcutsLimitFormat, CommandBarRowShortcuts.limit)
        case nil: break
        }
        if let role = GlobalShortcutRole.conflict(for: shortcut, excluding: nil) {
            return String(format: strings.shortcutConflictFormat, role.title(strings))
        }
        if AppFeature.windowLayout.isAvailable,
           let title = WindowLayoutService.shared.shortcutConflictTitle(shortcut) {
            return String(format: strings.shortcutConflictFormat, title)
        }
        if CommandBarRowShortcuts.conflictsWithMacOS(shortcut) {
            return String(format: strings.shortcutConflictFormat, "macOS")
        }
        return nil
    }

    /// One Carbon key per binding, and not one more. Ids start well past the
    /// quick tools so the two can never collide.
    func syncRowHotkeys() {
        let wanted = AppFeature.commandBar.isAvailable ? rowShortcuts : [:]
        for hotkey in rowHotkeys.values { hotkey.unregister() }
        rowHotkeys = [:]
        var index: UInt32 = 0
        var refused: Set<String> = []
        for (key, shortcut) in wanted.sorted(by: { $0.key < $1.key })
        where CommandBarRowShortcuts.isUsable(shortcut) {
            let hotkey = QuickToolHotkey(id: 200 + index)
            hotkey.onPress = { [weak self] in self?.runRow(withStableKey: key) }
            // A combination another app already holds is refused by the system.
            // Saying so beats a row that shows a key it will never answer to.
            if !hotkey.sync(enabled: true, shortcut: shortcut,
                            storageKey: CommandBarRowShortcuts.shortcutStorageKey(for: key)) {
                refused.insert(key)
            }
            rowHotkeys[key] = hotkey
            index += 1
        }
        if refused != refusedRowShortcutKeys { refusedRowShortcutKeys = refused }
        // A shortcut can be pressed before the first panel and its field finish
        // drawing. Prepare them now so immediate typing reaches the bar.
        guard needsPreparedPanel else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.needsPreparedPanel else { return }
            let panel = self.ensurePanel()
            guard !panel.isVisible else { return }
            panel.contentViewController?.view.layoutSubtreeIfNeeded()
            panel.display()
        }
    }

    private var needsPreparedPanel: Bool {
        guard AppFeature.commandBar.isAvailable else { return false }
        let fieldKeyIsLive = hotkey.isRegistered
            && UserDefaults.standard.bool(forKey: DefaultsKey.commandBarShortcutEnabled)
        // The grid key opens the panel on the tiles, without the field. Its
        // first press still has to find a prepared panel so keys typed right
        // after it reach the search field, as the bar key's already do.
        let gridKeyIsLive = emojiHotkey.isRegistered
            && UserDefaults.standard.bool(forKey: DefaultsKey.commandBarEmojiShortcutEnabled)
        // App shortcuts launch or hide their app directly. Treat other rows
        // as possible prompts without building the catalog to find out.
        let promptRowKeyIsLive = rowHotkeys.contains {
            $0.value.isRegistered && CommandBarPreferences.source(ofRowID: $0.key) != .apps
        }
        return CommandBarPanelPreparation.needsPanel(fieldKeyIsLive: fieldKeyIsLive,
                                                     gridKeyIsLive: gridKeyIsLive,
                                                     promptRowKeyIsLive: promptRowKeyIsLive)
    }

    /// Runs a row from its own combination, with no bar involved. Runnable
    /// closures are rebuilt from current state before the shortcut uses them.
    func runRow(withStableKey key: String, refreshAppsIfMissing: Bool = true) {
        pendingAppShortcut.cancel()
        guard AppFeature.commandBar.isAvailable, rowShortcuts[key] != nil else { return }
        guard let entry = freshFullEntry(forStableKey: key) else {
            // An app shortcut also works before the bar has ever opened this
            // session. Scan on demand, then retry once without presenting it.
            if refreshAppsIfMissing, CommandBarPreferences.source(ofRowID: key) == .apps {
                pendingAppShortcut.schedule(key, in: rowShortcuts)
                loadAppsIfNeeded(for: presentationID)
                return
            }
            if CommandBarPreferences.source(ofRowID: key) == .macSettings {
                show(promptingFor: key)
                return
            }
            NSSound.beep()
            return
        }
        // A script marked to run directly does its work at once, with no
        // argument and nothing on screen. Direct execution bypasses result
        // filtering. Do nothing when the row is hidden or Links is disabled.
        if let link = CommandBarLinks.directRunScript(forStableKey: key, in: CommandBarLinks.decode(
            UserDefaults.standard.data(forKey: DefaultsKey.commandBarLinks))) {
            guard !hiddenCache.contains(key), isEnabled(.links) else { return }
            CommandBarCatalog.runScriptDirectly(link)
            return
        }
        // A row that would confirm, ask for input, or keep the field visible
        // needs a real presentation just as it does when chosen from the bar.
        // Emptying the Trash on one keypress with nothing asked is not a
        // shortcut, it is an accident with a name, unless the Finder's own
        // warning is off: then the Finder empties on one keypress as well.
        guard !entry.needsPrompt, !entry.keepsBarOpen else {
            show(promptingFor: key)
            return
        }
        // An app already in front hides on its own combination, so one key
        // brings it forward and puts it away. With the bar open, the key
        // opens the app instead: the panel never takes focus, so the app
        // underneath is still active. The result of hide() is not a verdict:
        // macOS can return false while the app goes on to hide, and opening
        // it on that answer would bring it straight back. Launcher-style apps
        // can misreport isActive, so the workspace's frontmost app is the
        // tiebreaker, as for the Dock. An app of the menu bar keeps opening.
        if !isVisible, let app = installedApp(for: entry), let running = runningApplication(for: app),
           running.activationPolicy == .regular,
           CommandBarRowShortcuts.hidesAppInFront(
               isFrontmost: running.isActive
                   || NSWorkspace.shared.frontmostApplication?.processIdentifier == running.processIdentifier,
               isHidden: running.isHidden,
               ownsFrontWindow: WindowServerSupport.frontWindowOwner(
                   in: WindowServerSupport.onScreenWindowInfo()) == running.processIdentifier) {
            running.hide()
            return
        }
        if isVisible { hide() }
        finish(entry, value: nil)
    }

    var storedHiddenKeys: Set<String> {
        CommandBarPreferences.decodeHidden(
            UserDefaults.standard.string(forKey: DefaultsKey.commandBarHidden) ?? "")
    }
}
