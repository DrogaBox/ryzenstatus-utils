// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import SwiftUI

/// Starting and stopping, the preferences, and the bar's own keyboard layout.
extension CommandBarService {
    func syncWithPreferences() {
        let available = AppFeature.commandBar.isAvailable
        let enabled = available
            && UserDefaults.standard.bool(forKey: DefaultsKey.commandBarShortcutEnabled)
        let shortcut = GlobalShortcut.saved(for: DefaultsKey.commandBarShortcut,
                                            fallback: .commandBarDefault)
        shortcutRegistrationFailed = !hotkey.sync(enabled: enabled, shortcut: shortcut,
                                                  storageKey: DefaultsKey.commandBarShortcut)
        menusShortcutRegistrationFailed = !menusHotkey.sync(
            enabled: available && UserDefaults.standard.bool(forKey: DefaultsKey.commandBarMenusShortcutEnabled),
            shortcut: GlobalShortcut.saved(for: DefaultsKey.commandBarMenusShortcut, fallback: .commandBarMenusDefault),
            storageKey: DefaultsKey.commandBarMenusShortcut)
        syncEmojiShortcut()
        reloadPreferenceCaches()
        syncRowHotkeys()
        if !available {
            hide()
            panel = nil
            // Uninstalled means uninstalled: the catalog, the app scan and the
            // window list all go, not just the window.
            catalog = []
            appEntries = []
            windowEntries = []
            quitEntries = []
            uninstallEntries = []
            uninstallSelectionEntries = []
            menuEntries = []
            emojiEntries = []
            macSettingsEntries = []
            macSettingsLanguage = nil
            CommandBarSystemSettings.clearCache()
            presentationLifecycle.hide()
            menuOwnerPID = nil
            menusLoadedAt = nil
            entriesByID = [:]
            normalizedByID = [:]
            entriesByStableKey = [:]
            cachedApps = []
            ApplicationWalks.commandBar.forget()
            uninstallableAppIDs = []
            pendingAppShortcut.cancel()
            windowsLoadedAt = nil
            rows = []
            cancelPendingRestart()
        }
    }

    func suspend() {
        pendingAppShortcut.cancel()
        menusHotkey.unregister()
        hotkey.unregister()
        emojiHotkey.unregister()
        for hotkey in rowHotkeys.values { hotkey.unregister() }
        rowHotkeys = [:]
        hide()
        cancelPendingRestart()
    }

    var isVisible: Bool {
        panel?.isVisible == true || presentation == .island
    }

    func toggle() {
        isVisible ? hide() : show()
    }

    /// The emoji key's own entry: never the bare field, always the grid. The
    /// same flip as `toggle`, with the category pre-armed before the results
    /// read it. A source the person switched off has no grid to open, and its
    /// key is released, so nothing here can insert an emoji behind their back.
    func toggleEmoji() {
        guard AppFeature.commandBar.isAvailable, isEnabled(.emoji) else { return }
        if isVisible, activeCategory == .emoji {
            hide()
            return
        }
        show()
        activeCategory = .emoji
        selectedID = nil
        lastRankedQuery = nil
        refreshResults()
    }

    /// The emoji grid key's registration, mirroring the field key's: an
    /// enabled shortcut claims itself, and a disable hands it back. A refusal
    /// from macOS is not swallowed: Settings names it beside the toggle. A
    /// macOS key whose take-over was never agreed is put back down here too —
    /// a restored backup or an older build's leftovers must not register
    /// beside the system picker; the toggle asks for the take-over again. The
    /// question is the same one Settings asks: keys this app holds count as
    /// macOS's, so the two paths can never disagree about arming. A source the
    /// person switched off releases the key with the rows it would insert, and
    /// the reason a sync gives up the key outlives that sync's own toggle
    /// change, which arrives as a second sync a moment later.
    func syncEmojiShortcut() {
        let available = AppFeature.commandBar.isAvailable
        let shortcut = GlobalShortcut.saved(for: DefaultsKey.commandBarEmojiShortcut,
                                            fallback: .commandBarEmojiDefault)
        let wanted = UserDefaults.standard.bool(forKey: DefaultsKey.commandBarEmojiShortcutEnabled)
        let sourceEnabled = CommandBarPreferences.isEnabled(
            .emoji,
            disabledRaw: UserDefaults.standard.string(forKey: DefaultsKey.commandBarDisabledSources) ?? "")
        var mayArm = false
        if available, sourceEnabled, wanted {
            mayArm = SystemShortcutTakeoverSupport.emojiShortcutMayArm(
                conflictsWithMacOS: SystemShortcutTakeover.conflictsWithMacOS(
                    shortcut, for: .commandBarEmoji),
                takenOver: SystemShortcutTakeover.isTakenOver(DefaultsKey.commandBarEmojiShortcut, for: shortcut))
        }
        let resolution = emojiShortcutState.resolve(wanted: wanted, sourceEnabled: sourceEnabled,
                                                    available: available, mayArm: mayArm)
        emojiShortcutSwitchedOff = emojiShortcutState.switchedOff
        if resolution == .switchedOffForTakeOver {
            UserDefaults.standard.set(false, forKey: DefaultsKey.commandBarEmojiShortcutEnabled)
        }
        // Synced on both turns of the toggle: the unregister on the way off is
        // what hands ⌃⌘Space back to the system picker.
        let registered = emojiHotkey.sync(enabled: resolution == .armed, shortcut: shortcut,
                                          storageKey: DefaultsKey.commandBarEmojiShortcut)
        emojiShortcutRegistrationFailed = resolution == .armed && !registered
    }

    /// The person changed the key or acknowledged the reason Settings showed:
    /// retire it. A sync that finds the key still unable to arm states it again.
    func acknowledgeEmojiShortcutSwitchOff() {
        emojiShortcutState.acknowledge()
        emojiShortcutSwitchedOff = false
    }

    func show() {
        show(promptingFor: nil)
    }

    func show(promptingFor stableKey: String?, category: CommandBarSource? = nil) {
        guard AppFeature.commandBar.isAvailable else { return }
        // A shortcut that opens the bar or the grid over an uninstall review
        // would strand the selected app and its checklist in the shared
        // uninstaller, the way hide() once skipped the same exit. Leaving the
        // review first is the one cleanup every opening owes it.
        exitUninstallReviewIfNeeded()
        // First, so that what was copied a moment ago is in the list the bar
        // is about to draw. The history loads its file when it is first
        // asked for, so while the feature is off nobody asks.
        if isEnabled(.clipboard), AppFeature.clipboardHistory.isAvailable {
            ClipboardHistoryService.shared.readPendingCopy()
        }
        let panel = ensurePanel()
        // The window that shows the bar takes the keyboard before anything is
        // prepared, so keys typed right after the shortcut wait in this app
        // for the field instead of reaching the app in front.
        let reopening = isVisible
        if !reopening { claimKeyboard(with: panel) }
        if AppFeature.textSnippets.isAvailable {
            TextSnippetService.shared.setCommandBarVisible(true)
        }
        let id = beginPresentation()
        activeCategory = category
        if let stableKey { deferredRowShortcut.schedule(stableKey, for: id) }
        reloadPreferenceCaches()
        query = ""
        refreshResults()
        adoptASCIIInputSource()
        present(panel, reopening: reopening)
        // Ordering the prepared panel is the keystroke path. Home is filled on
        // the next main-loop turn, when a close or newer opening can supersede it.
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.presentationLifecycle.completeHomeHydration(
                    id, isVisible: self.isVisible) else { return }
            self.prepareHomeForCurrentPresentation()
            self.refreshResults()
            self.runDeferredRowShortcutIfReady(for: id)
        }
    }

    @discardableResult
    private func beginPresentation() -> UUID {
        deferredRowShortcut.cancel()
        scriptRunner.reset()
        fileSearch.reset()
        let id = UUID()
        presentationID = id
        presentationLifecycle.beginHome(id)
        clearIndex()
        rows = []
        sectionTitles = [:]
        mode = .search
        savedQuery = ""
        queryBeforeCompletion = nil
        completedQuery = nil
        queryWhenRun = ""
        selectionWhenRun = ""
        lastPointerLocation = NSEvent.mouseLocation
        selectedID = nil
        lastRankedQuery = nil
        activeCategory = nil
        isPeekingHome = false
        farewell = .wink
        pendingKeys = []
        return id
    }

    private func prepareHomeForCurrentPresentation() {
        reloadPreferenceCaches()
        // Windows, menus and selection belong to the presentation that read
        // them. Home starts without those runnable rows and lets guarded scans
        // add fresh ones after the panel is already visible.
        windowEntries = []
        windowsLoadedAt = nil
        menuEntries = []
        menuOwnerPID = nil
        menusLoadedAt = nil
        selectionEntries = []
        selectionPreview = ""
        selectedText = ""
        killProcessEntries = []
        uninstallSelectionEntries = []
        uninstallWarning = nil
        rebuildCatalog(index: false)
        rebuildRunningEntries()
        startBackgroundLoads(for: presentationID)
    }

    private func startBackgroundLoads(for id: UUID) {
        refreshAutomationStatus(for: id)
        refreshStorageAnswer(for: id)
        refreshWiFiState(for: id)
        refreshSystemAnswers(for: id)
        loadAppsIfNeeded(for: id)
        loadMacSettingsIfNeeded(for: id)
        loadWindowsIfNeeded(for: id)
        loadMenusIfNeeded(for: id)
        loadSelection(for: id)
        loadKillProcessEntries(for: id)
        loadUninstallSelectionEntries(for: id)
    }

    /// Decides where the bar shows and gives that window the keyboard,
    /// unseen until the bar is ready in it.
    private func claimKeyboard(with panel: NSPanel) {
        CommandBarDroplet.shared.cancel()
        dropSource = nil
        let style = NotchMascotSupport.commandBarStyle()
        // `presentCommandBar` is main-actor isolated, and this path is always on
        // the main thread — the bar's own hotkey, its menu actions and the
        // notch's calls all arrive there — so the isolation is stated, not
        // hopped across, the same way the status item and the panel do it.
        if style == .island,
           let host = MainActor.assumeIsolated({ NotchService.shared.presentCommandBar() }) {
            islandHost = host
            presentation = .island
            NotchService.shared.setMascotInBar(false)
            return
        }
        dropSource = style == .droplet ? NotchService.shared.commandBarDropSource() : nil
        presentation = dropSource == nil ? .window : .droplet
        // A drop takes the bar's shape on the way back, so the window goes at
        // once instead of fading over it. Out of the island the bar is flat
        // black like the island, with no shadow to appear as the drop hands
        // over or to vanish as it folds back.
        panel.animationBehavior = dropSource == nil ? .default : .none
        panel.hasShadow = dropSource == nil
        // Only a drop takes the companion out of the island.
        if dropSource == nil { NotchService.shared.setMascotInBar(false) }
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        panel.makeKey()
    }

    private func present(_ panel: NSPanel, reopening: Bool) {
        if presentation == .island, let host = islandHost {
            installMonitors(for: host)
            // SwiftUI draws the bar into the island on its next pass, and
            // its field takes the keyboard when it appears.
            focusField(in: host)
            return
        }
        if presentation == .droplet, let island = dropSource {
            installMonitors(for: panel)
            guard !reopening else { focusField(in: panel); return }
            hang(panel, below: island)
            focusField(in: panel)
            // Still unseen: what is typed while the drop falls lands in the field.
            CommandBarDroplet.shared.drop(from: island, into: panel.frame, look: NotchMascotSupport.look()) {
                [weak self, weak panel] fade in
                guard let self, let panel, self.presentation == .droplet, panel.isVisible else { return }
                // Landed, the bar takes the drop's place as is. Typed into
                // before that, it shows at once over the drop and fades in
                // through Core Animation, which a busy main thread cannot hold
                // back the way it holds a window's own alpha steps.
                panel.alphaValue = 1
                // Seen now, it takes the keyboard again as the window bar does
                // once it shows, in case anything took it while the drop fell.
                panel.makeKey()
                self.focusField(in: panel)
                guard fade > 0, let layer = panel.contentView?.layer else { return }
                let appear = CABasicAnimation(keyPath: "opacity")
                appear.fromValue = 0
                appear.toValue = 1
                appear.duration = fade
                appear.timingFunction = CAMediaTimingFunction(name: .easeOut)
                layer.add(appear, forKey: "appear")
            }
            return
        }
        presentation = .window
        position(panel)
        installMonitors(for: panel)
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        panel.makeKey()
        focusField(in: panel)
    }

    /// Below the island, centred on it, where the drop lands.
    private func hang(_ panel: NSPanel, below island: CGRect) {
        panel.contentViewController?.view.layoutSubtreeIfNeeded()
        let size = panel.contentViewController?.view.fittingSize ?? NSSize(width: CommandBarView.width, height: 380)
        let screen = NSScreen.screens.first { $0.frame.contains(CGPoint(x: island.midX, y: island.maxY - 1)) }?
            .visibleFrame ?? NSScreen.pointerVisibleFrame
        panelScreen = screen
        let x = min(max(island.midX - size.width / 2, screen.minX + 16), screen.maxX - 16 - size.width)
        let top = island.minY - CommandBarDropletMotion.landingGap
        panel.setFrame(NSRect(x: x, y: max(screen.minY + 16, top - size.height), width: size.width, height: size.height),
                       display: true)
    }

    /// The field takes the keyboard the moment the bar is ordered in, so the
    /// first keys typed after the shortcut land in it instead of going nowhere
    /// while SwiftUI gets around to its focus.
    @discardableResult
    func focusField(in window: NSWindow) -> Bool {
        if let editor = window.firstResponder as? NSTextView, editor.isFieldEditor { return true }
        window.contentView?.layoutSubtreeIfNeeded()
        guard let field = Self.editableField(in: window.contentView) else { return false }
        return window.makeFirstResponder(field)
    }

    private static func editableField(in view: NSView?) -> NSTextField? {
        guard let view, !view.isHidden else { return nil }
        if let field = view as? NSTextField, field.isEditable, field.isEnabled { return field }
        for subview in view.subviews {
            if let field = editableField(in: subview) { return field }
        }
        return nil
    }

    /// The bar's field is on screen: it takes the keyboard and the keys
    /// typed before it was drawn.
    func barDidAppear() {
        DispatchQueue.main.async { [weak self] in self?.deliverPendingKeys() }
    }

    func deliverPendingKeys() {
        guard !pendingKeys.isEmpty || presentation == .island,
              let window = presentation == .island ? islandHost : panel, window.isVisible,
              focusField(in: window) else { return }
        let keys = pendingKeys
        pendingKeys = []
        keys.forEach(window.sendEvent)
    }

    /// The island closed around the bar on its own, from a click away or a
    /// page opened in its place.
    func islandDidClose() {
        guard presentation == .island else { return }
        hide()
    }

    /// The exit an uninstall review owes the shared uninstaller, whatever
    /// opens over it: the selected app and its scanned checklist go, while a
    /// removal - Homebrew or plain - that is still actually running in the
    /// background stays.
    private func exitUninstallReviewIfNeeded() {
        switch mode {
        case .uninstallReview, .uninstallHomebrewConfirm:
            let uninstaller = AppUninstaller.shared
            if !uninstaller.isRemoving {
                uninstaller.reset()
            }
        default:
            break
        }
    }

    func hide() {
        stopClipboardSearch()
        micMuteChanges = nil
        // Cleared first, so the island closing under the bar does not close it again.
        let presented = presentation
        presentation = .window
        let dropped = presented == .droplet ? panel?.frame : nil
        if AppFeature.textSnippets.isAvailable {
            TextSnippetService.shared.setCommandBarVisible(false)
        }
        deferredRowShortcut.cancel()
        scriptRunner.reset()
        fileSearch.reset()
        // Closing while listening for a combination must give every global key
        // back, or the whole app would go quiet until the next relaunch.
        if case .capturingShortcut = mode { endCapturingShortcut() }
        // Without the tap the monitors own the fallback debts; with the panel
        // gone they stop seeing events, so the debts would only swallow
        // fresh presses of keys the keyboard no longer holds. (A physical
        // hold survives the close in frontmost-app land — the one leak the
        // fallback path cannot cover, and the reason the tap is preferred.)
        if !recordingTapAvailable { fallbackRouter.reset() }
        // Clearing the field on the way out would otherwise rebuild the whole
        // browse list for a panel nobody can see.
        isTearingDown = true
        defer {
            isTearingDown = false
            rows = []
            sectionTitles = [:]
        }
        restoreSuspendedInputSource()
        removeMonitors()
        panel?.orderOut(nil)
        awaitsAnswers = false
        pendingKeys = []
        if let dropped {
            CommandBarDroplet.shared.retract(from: dropped, look: NotchMascotSupport.look(), mood: farewell)
        }
        if presented == .island { NotchService.shared.dismissCommandBar() }
        // Leaving mid-review through this path (global shortcut, outside
        // click) skipped the reset stepBack() does for the same mode -
        // AppUninstaller kept its selected target and scanned checklist,
        // which then showed up unprompted in Settings and the menu panel.
        exitUninstallReviewIfNeeded()
        mode = .search
        uninstallFinderRequestID = nil
        // A selection belongs to the moment the bar was opened. Keeping it
        // would offer to act on text the person may have replaced since.
        if !selectionEntries.isEmpty {
            selectionEntries = []
            selectionPreview = ""
            selectedText = ""
            indexEntries()
        }
        if !killProcessEntries.isEmpty {
            killProcessEntries = []
            indexEntries()
        }
        if !uninstallSelectionEntries.isEmpty {
            uninstallSelectionEntries = []
            indexEntries()
        }
        // What was typed is remembered for the next opening, where the first
        // keystroke replaces it. It never reaches disk: the promise is that
        // nothing typed here is saved, and memory is not saving.
        lastQuery = query
        query = ""
        presentationLifecycle.hide()
        clearIndex()
    }


    /// One-shot switch to the first enabled ASCII layout, read fresh on every
    /// open like every other preference on this path. TIS talks to the
    /// text-input server from the main thread, the way the Super key switch
    /// already does. The layout itself belongs to InputSourceBorrow, so a
    /// quit can give it back with this bar never built.
    private func adoptASCIIInputSource() {
        let apply = {
            guard UserDefaults.standard.bool(forKey: DefaultsKey.commandBarASCIILayoutEnabled) else {
                self.restoreSuspendedInputSource()
                return
            }
            InputSourceBorrow.borrow(restoreTo: InputSourceSelection.currentSourceID())
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.sync(execute: apply)
        }
    }

    private func restoreSuspendedInputSource() {
        guard let sourceID = InputSourceBorrow.restoreTo else { return }
        // The switch waits for the next turn of the main loop. A close reached
        // through a key (Esc, Return, ⌘,) runs inside that key event's own
        // dispatch, and TIS quietly ignores a source switch asked for there —
        // the same hide() restores fine from a click or the hotkey, which
        // stand outside any key event. Waiting is safe: the presentation id
        // is captured now, and beginPresentation replaces it on the next
        // open. Keep the original source until restoration actually runs:
        // reopening while ASCII is still active borrows the same source.
        let presentationID = self.presentationID
        DispatchQueue.main.async { [weak self] in
            guard let self, self.presentationID == presentationID,
                  InputSourceBorrow.restoreTo == sourceID else { return }
            InputSourceBorrow.restoreAll()
        }
    }

    /// Re-fits the panel to its content as the result list grows and
    /// shrinks, keeping the top edge and horizontal center still so the
    /// field itself never jumps under the caret.
    func refreshPanelLayout() {
        guard let panel, panel.isVisible else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let panel = self.panel, panel.isVisible else { return }
            panel.contentViewController?.view.layoutSubtreeIfNeeded()
            let size = panel.contentViewController?.view.fittingSize ?? panel.frame.size
            let screen = self.panelScreen ?? NSScreen.pointerVisibleFrame
            var frame = panel.frame
            frame.origin.x = frame.midX - size.width / 2
            frame.origin.y = frame.maxY - size.height
            frame.size = size
            // Growing downward must stop at the screen edge; the list scrolls
            // instead of hiding its own footer below the bezel.
            frame.origin.y = max(frame.origin.y, screen.minY + 16)
            panel.setFrame(frame, display: true)
        }
    }
}
