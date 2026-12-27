// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import Carbon.HIToolbox

/// The second list of a row: what can be done with it, its shortcut and its other name.
extension CommandBarService {
    /// The actions offered for the selected row, built fresh so pin reads
    /// "unpin" the moment it is pinned.
    var actionRows: [RowAction] {
        guard case .actions(let entryID) = mode, let entry = entry(withID: entryID) else { return [] }
        return actions(for: entry)
    }

    /// Whether the selected row has anything to offer here. A clipboard item
    /// is a passing thing with no lasting id, so it is not in the index and
    /// there is nothing to pin, name or hide about it: the bar says so by not
    /// offering the panel at all instead of opening an empty one.
    var canOpenActions: Bool {
        guard case .search = mode, let entry = selectedEntry, !entry.isAnswer,
              entriesByID[entry.id] != nil else { return false }
        return !actions(for: entry).isEmpty
    }

    private func actions(for entry: CommandBarEntry) -> [RowAction] {
        let bar = FeatureStrings.commandBar(L10n.shared.language)
        var actions: [RowAction] = []
        if let app = installedApp(for: entry) {
            if let running = runningApplication(for: app) {
                actions.append(RowAction(id: "quitApp",
                                         title: String(format: bar.quitFormat, app.name),
                                         symbolName: "xmark.circle") { [weak self] in
                    self?.quit(running)
                })
                actions.append(RowAction(id: "restartApp",
                                         title: String(format: bar.restartAppFormat, app.name),
                                         symbolName: "arrow.clockwise") { [weak self] in
                    self?.restart(running, at: app.url)
                })
                actions.append(RowAction(id: "forceQuitApp",
                                         title: String(format: bar.forceQuitAppFormat, app.name),
                                         symbolName: "exclamationmark.octagon",
                                         isDestructive: true) { [weak self] in
                    self?.confirmForceQuit(running, name: app.name)
                })
            }
            if AppFeature.uninstaller.isAvailable, UninstallerSupport.selection(for: app.url) != nil {
                actions.append(RowAction(id: "uninstallApp",
                                         title: String(format: bar.uninstallAppFormat, app.name),
                                         symbolName: "trash") { [weak self] in
                    self?.openUninstaller(for: app.url)
                })
            }
        }
        if entry.canRevealInFinder {
            actions.append(RowAction(id: "reveal",
                                     title: bar.actionRevealInFinder,
                                     symbolName: "folder") { [weak self] in
                self?.revealInFinder(entry)
            })
        }
        if let process = killProcessEntry(for: entry), !process.isProtected {
            let killStrings = FeatureStrings.killProcess(L10n.shared.language)
            actions.append(RowAction(id: "forceKillProcess",
                                     title: killStrings.forceKillButton,
                                     symbolName: "exclamationmark.octagon",
                                     isDestructive: true) { [weak self] in
                self?.confirmForceKillProcess(process)
            })
            actions.append(RowAction(id: "killAllProcess",
                                     title: String(format: killStrings.killAllFormat, process.name),
                                     symbolName: "xmark.octagon",
                                     isDestructive: true) { [weak self] in
                self?.confirmKillAllProcesses(process)
            })
            actions.append(RowAction(id: "killProcessTree",
                                     title: killStrings.killTreeButton,
                                     symbolName: "xmark.octagon",
                                     isDestructive: true) { [weak self] in
                self?.confirmKillProcessTree(process)
            })
            if KillProcessService.shared.canRestart(process) {
                actions.append(RowAction(id: "restartProcess",
                                         title: killStrings.restartButton,
                                         symbolName: "arrow.clockwise") { [weak self] in
                    self?.hide()
                    KillProcessService.shared.restart(process)
                })
            }
        }
        actions.append(contentsOf: skinToneActions(for: entry))
        if CommandBarPreferences.acceptsPin(rowID: entry.id) {
            actions.append(RowAction(id: "pin",
                                     title: isPinned(entry) ? bar.actionUnpin : bar.actionPin,
                                     symbolName: isPinned(entry) ? "pin.slash" : "pin") { [weak self] in
                self?.togglePin(entry)
                self?.leaveActions()
            })
        }
        if CommandBarPreferences.acceptsAlias(rowID: entry.id) {
            let named = alias(for: entry) != nil
            actions.append(RowAction(id: "name",
                                     title: named ? bar.actionRename : bar.actionName,
                                     symbolName: "character.cursor.ibeam") { [weak self] in
                self?.beginNaming(entry)
            })
        }
        if CommandBarPreferences.acceptsAlias(rowID: entry.id) {
            let bound = rowShortcut(for: entry) != nil
            actions.append(RowAction(id: "shortcut",
                                     title: bound ? bar.actionShortcutChange : bar.actionShortcut,
                                     symbolName: "keyboard") { [weak self] in
                self?.beginCapturingShortcut(entry)
            })
            if bound {
                actions.append(RowAction(id: "shortcutClear",
                                         title: bar.actionShortcutRemove,
                                         symbolName: "keyboard.badge.ellipsis") { [weak self] in
                    self?.setRowShortcut(nil, for: entry)
                    self?.leaveActions()
                })
            }
        }
        actions.append(RowAction(id: "hide", title: bar.actionHide, symbolName: "eye.slash") { [weak self] in
            self?.toggleHidden(entry)
            self?.leaveActions()
        })
        if entry.countsUsage {
            actions.append(RowAction(id: "forget",
                                     title: bar.actionForget,
                                     symbolName: "arrow.counterclockwise") { [weak self] in
                self?.resetRanking(entry)
                self?.leaveActions()
            })
        }
        return actions
    }

    /// The other tones of the selected emoji, for the person whose default is
    /// not the one this message wants. Usage still belongs to the same emoji;
    /// the chosen tone applies only to this insertion, not the preference.
    private func skinToneActions(for entry: CommandBarEntry) -> [RowAction] {
        // The id carries the emoji itself, untoned, so the base needs no lookup.
        guard let base = CommandBarPreferences.emojiIdentity(fromRowID: entry.id),
              CommandBarEmoji.acceptsSkinTone(base) else { return [] }
        let current = CommandBarPreferences.skinTone(
            from: UserDefaults.standard.string(forKey: DefaultsKey.commandBarEmojiSkinTone) ?? "")
        return CommandBarEmoji.SkinTone.allCases.filter { $0 != current }.map { tone in
            let character = CommandBarEmoji.applying(tone, to: base)
            return RowAction(id: "emojiSkinTone.\(tone.rawValue)",
                             title: character,
                             symbolName: "hand.raised") { [weak self] in
                guard let self else { return }
                self.recordUsage(of: entry)
                self.hide()
                CommandBarCatalog.typeAtCursor(character)
            }
        }
    }

    /// Shows a row where it lives instead of running it. An app that was
    /// moved or deleted since the scan says so rather than opening a Finder
    /// window on nothing, the same answer a saved folder already gives.
    func revealInFinder(_ entry: CommandBarEntry) {
        guard let path = entry.revealPath else {
            NSSound.beep()
            return
        }
        guard FileManager.default.fileExists(atPath: path) else {
            hide()
            QuickToolHUD.show(icon: "folder.badge.questionmark", message: entry.title)
            return
        }
        hide()
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    func installedApp(for entry: CommandBarEntry) -> InstalledApps.InstalledApp? {
        guard entry.id.hasPrefix("app.") else { return nil }
        return cachedApps.first { "app.\($0.id)" == entry.id }
    }

    func openActions() {
        guard canOpenActions, let entry = selectedEntry else { return }
        savedQuery = query
        mode = .actions(entryID: entry.id)
        actionIndex = 0
        refreshPanelLayout()
    }

    func leaveActions() {
        if case .capturingShortcut = mode { endCapturingShortcut() }
        mode = .search
        query = savedQuery
        refreshResults()
    }

    /// While the bar listens for a combination, every global key the app holds
    /// steps aside: otherwise a combination already taken would fire its own
    /// feature instead of reaching the bar. This is the same pair the shortcut
    /// fields in Settings use, and it gives every key back, not only ours.
    /// The bar is not main-actor isolated, but its panel and keys drive it
    /// on main, so the pair says so here.
    private func beginCapturingShortcut(_ entry: CommandBarEntry) {
        MainActor.assumeIsolated { ShortcutCapture.begin() }
        // The tap sits ahead of the app's own menu. Without it, Command Q
        // never reaches the local monitor. It quits RyzenStatus instead of
        // landing on the card. When Accessibility cannot
        // create the tap, the monitor below still records as before.
        // With the tap, the held-key drain lives there; without it, the
        // panel's monitors own the drain through `fallbackRouter`.
        recordingTapAvailable = ShortcutRecordingTap.begin { [weak self] keyCode, modifiers, _ in
            self?.handleCaptureKey(keyCode: keyCode, modifiers: modifiers)
        }
        // With the tap the held-key drain lives there; without it the panel's
        // monitors keep the captured key's repeats and release paired. A tap
        // switch is the only reset: monitor-side debts are dead the moment the
        // tap owns the drain.
        if recordingTapAvailable { fallbackRouter.reset() }
        mode = .capturingShortcut(entryID: entry.id)
        aliasWarning = nil
        refreshPanelLayout()
    }

    func endCapturingShortcut() {
        ShortcutRecordingTap.end()
        MainActor.assumeIsolated { ShortcutCapture.end() }
    }
    /// One press while the capture card is up. Shared by the recording tap
    /// and the local monitor fallback.
    func handleCaptureKey(keyCode: Int64, modifiers: GlobalShortcutModifiers) {
        guard case .capturingShortcut(let entryID) = mode else { return }
        switch Int(keyCode) {
        case kVK_Escape:
            stepBack()
        case kVK_Delete, kVK_ForwardDelete:
            if let entry = entry(withID: entryID) {
                setRowShortcut(nil, for: entry)
            }
            stepBack()
        default:
            let shortcut = GlobalShortcut(keyCode: keyCode, modifiers: modifiers)
            // A bare letter would take that letter away from every app
            // on the Mac, so the bar waits for a real combination.
            guard CommandBarRowShortcuts.isUsable(shortcut) else {
                NSSound.beep()
                return
            }
            guard let entry = entry(withID: entryID) else {
                stepBack()
                return
            }
            if let message = setRowShortcut(shortcut, for: entry) {
                aliasWarning = message
                return
            }
            stepBack()
        }
    }

    private func beginNaming(_ entry: CommandBarEntry) {
        mode = .naming(entryID: entry.id)
        query = alias(for: entry) ?? ""
        aliasWarning = nil
        refreshPanelLayout()
    }

    func moveActionSelection(_ delta: Int) {
        let count = actionRows.count
        guard count > 0 else { return }
        let next = (actionIndex + delta) % count
        actionIndex = next < 0 ? next + count : next
    }

    func runSelectedAction() {
        let actions = actionRows
        guard actions.indices.contains(actionIndex) else { return }
        actions[actionIndex].run()
    }

    func runAction(_ action: RowAction) {
        action.run()
    }

    func commitName() {
        guard case .naming(let entryID) = mode, let entry = entry(withID: entryID) else { return }
        let typed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty, let owner = rowAlreadyNamed(typed, excluding: entry) {
            aliasWarning = String(format: FeatureStrings.commandBar(L10n.shared.language)
                                    .aliasTakenFormat, owner)
            return
        }
        setAlias(typed, for: entry)
        aliasWarning = nil
        leaveActions()
    }
}
