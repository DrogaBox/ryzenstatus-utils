// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import Carbon.HIToolbox

/// What can be done with an app that is running.
extension CommandBarService {
    func killProcessEntry(for entry: CommandBarEntry) -> KillProcessEntry? {
        guard entry.id.hasPrefix("kill."), let pid = pid_t(entry.id.dropFirst("kill.".count)) else { return nil }
        return KillProcessService.shared.entries.first { $0.pid == pid }
    }

    func runningApplication(for app: InstalledApps.InstalledApp) -> NSRunningApplication? {
        let running = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isTerminated
        }
        let path = app.url.resolvingSymlinksInPath().standardizedFileURL.path
        if let exact = running.first(where: {
            $0.bundleURL?.resolvingSymlinksInPath().standardizedFileURL.path == path
        }) {
            return exact
        }
        guard let bundleID = app.bundleID,
              cachedApps.lazy.filter({ $0.bundleID == bundleID }).prefix(2).count == 1 else {
            return nil
        }
        return running.first { $0.bundleIdentifier == bundleID }
    }

    func quit(_ app: NSRunningApplication) {
        hide()
        let pid = app.processIdentifier
        app.activate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            guard let running = NSRunningApplication(processIdentifier: pid),
                  !running.isTerminated, running.terminate() else {
                NSSound.beep()
                return
            }
        }
    }

    func restart(_ app: NSRunningApplication, at url: URL) {
        hide()
        cancelPendingRestart()
        let pid = app.processIdentifier
        restartPID = pid
        restartURL = url
        let center = NSWorkspace.shared.notificationCenter
        restartObserver = center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification,
                                             object: nil,
                                             queue: .main) { [weak self] note in
            guard let terminated = note.userInfo?[NSWorkspace.applicationUserInfoKey]
                    as? NSRunningApplication,
                  terminated.processIdentifier == self?.restartPID else { return }
            self?.completeRestart()
        }
        app.activate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard self?.restartPID == pid,
                  let running = NSRunningApplication(processIdentifier: pid),
                  !running.isTerminated, running.terminate() else {
                self?.cancelPendingRestart()
                NSSound.beep()
                return
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
            guard self?.restartPID == pid else { return }
            self?.cancelPendingRestart()
        }
    }

    private func completeRestart() {
        guard let url = restartURL else {
            cancelPendingRestart()
            return
        }
        cancelPendingRestart()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            NSWorkspace.shared.openApplication(at: url,
                                               configuration: NSWorkspace.OpenConfiguration()) {
                _, error in
                if error != nil { DispatchQueue.main.async { NSSound.beep() } }
            }
        }
    }

    func cancelPendingRestart() {
        if let restartObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(restartObserver)
        }
        restartObserver = nil
        restartPID = nil
        restartURL = nil
    }

    func confirmForceQuit(_ app: NSRunningApplication, name: String) {
        hide()
        let bar = FeatureStrings.commandBar(L10n.shared.language)
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = String(format: bar.forceQuitAppConfirmFormat, name)
        let actionTitle = String(format: bar.forceQuitAppFormat, name)
        alert.addButton(withTitle: actionTitle.hasSuffix("…")
                        ? String(actionTitle.dropLast()) : actionTitle)
        alert.addButton(withTitle: L10n.shared.s.uninstallerCancel)
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard let running = NSRunningApplication(processIdentifier: app.processIdentifier),
              !running.isTerminated, running.forceTerminate() else {
            NSSound.beep()
            return
        }
    }

    func confirmForceKillProcess(_ process: KillProcessEntry) {
        hide()
        let killStrings = FeatureStrings.killProcess(L10n.shared.language)
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = String(format: killStrings.confirmForceKillFormat, process.name)
        alert.informativeText = process.path
        alert.addButton(withTitle: killStrings.forceKillButton)
        alert.addButton(withTitle: L10n.shared.s.uninstallerCancel)
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        KillProcessService.shared.kill(process, force: true)
    }

    func confirmKillAllProcesses(_ process: KillProcessEntry) {
        hide()
        let killStrings = FeatureStrings.killProcess(L10n.shared.language)
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = String(format: killStrings.confirmKillAllFormat, process.name)
        alert.addButton(withTitle: killStrings.killButton)
        alert.addButton(withTitle: L10n.shared.s.uninstallerCancel)
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        KillProcessService.shared.killAll(named: process.name, force: false)
    }

    func confirmKillProcessTree(_ process: KillProcessEntry) {
        hide()
        let killStrings = FeatureStrings.killProcess(L10n.shared.language)
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = String(format: killStrings.confirmKillTreeFormat, process.name)
        alert.informativeText = process.path
        alert.addButton(withTitle: killStrings.killTreeButton)
        alert.addButton(withTitle: L10n.shared.s.uninstallerCancel)
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        KillProcessService.shared.killTree(process, force: false)
    }

    /// The row is offered only for an app the shared checks accept, so the
    /// one way `select` still says no is a removal already running. The page
    /// opens on that removal instead of the bar closing on nothing.
    func openUninstaller(for url: URL) {
        hide()
        Task { @MainActor in appDelegate()?.openUninstaller(for: url) }
    }

    /// Return (or the Remove button) from the review checklist while it is
    /// still showing results. A plain app just gets trashed in place; a
    /// Homebrew-managed one needs its own confirmation first, guarded by
    /// `.uninstallHomebrewConfirm` the same way a destructive row guards
    /// itself with `.confirm`.
    func confirmUninstallReview(entryID: String) {
        let uninstaller = AppUninstaller.shared
        guard uninstaller.canRemoveSelected else { return }
        if let confirmation = uninstaller.homebrewRemovalConfirmation {
            pendingHomebrewRemoval = confirmation
            mode = .uninstallHomebrewConfirm(entryID: entryID)
            refreshPanelLayout()
            return
        }
        uninstaller.removeSelected()
    }

    /// The Homebrew confirmation itself: runs the removal and returns to the
    /// checklist, which shows its live progress the same way the menu panel
    /// already does while `AppUninstaller` waits on it.
    func confirmUninstallHomebrewRemoval(entryID: String) {
        if let confirmation = pendingHomebrewRemoval {
            AppUninstaller.shared.removeSelectedWithHomebrew(confirmation: confirmation)
        }
        pendingHomebrewRemoval = nil
        mode = .uninstallReview(entryID: entryID)
        refreshPanelLayout()
    }

    /// Return (or the Done button) once removal has finished. Nothing is left
    /// to review, so this goes all the way home with an empty field rather
    /// than reoffering whatever was typed before the review began.
    func finishUninstallReview() {
        let uninstaller = AppUninstaller.shared
        if let url = uninstaller.target?.url, UninstallerSupport.isConfirmedAbsent(at: url) {
            cachedApps.removeAll { $0.url.standardizedFileURL == url }
            uninstallSelectionEntries.removeAll { $0.uninstallAppURL?.standardizedFileURL == url }
            rebuildRunningEntries()
        }
        uninstaller.reset()
        mode = .search
        query = ""
        refreshResults()
    }

    /// Only shared preferences need a scan for another installed copy.
    /// This reads stored values because Settings may have changed them while
    /// the bar was closed, or while the feature was switched off.
    func hasStoredApplicationState(bundleID: String) -> Bool {
        let keys = CommandBarRowShortcuts.applicationStableKeys(bundleIDs: [bundleID], paths: [])
        return !keys.isDisjoint(with: rowShortcuts.keys)
            || !keys.isDisjoint(with: storedAliases.keys)
            || !keys.isDisjoint(with: storedPins)
            || !keys.isDisjoint(with: storedHiddenKeys)
    }

    /// A removed path loses its own state; the bundle-wide choices stay until
    /// the last copy the bar can list is gone.
    func removeApplicationState(bundleIDs: Set<String>, urls: [URL], remainingBundleIDs: Set<String>) {
        let paths = Set(urls.map { $0.resolvingSymlinksInPath().standardizedFileURL.path }
                        + urls.map(\.path))
        let targetKeys = CommandBarRowShortcuts.applicationStableKeys(
            bundleIDs: bundleIDs.subtracting(remainingBundleIDs), paths: paths)
        guard !targetKeys.isEmpty else { return }

        let currentShortcuts = rowShortcuts
        let nextShortcuts = CommandBarRowShortcuts.removing(keys: targetKeys, in: currentShortcuts)
        if nextShortcuts.count != currentShortcuts.count {
            UserDefaults.standard.set(CommandBarRowShortcuts.encode(nextShortcuts),
                                      forKey: DefaultsKey.commandBarRowShortcuts)
            syncRowHotkeys()
        }

        let currentAliases = storedAliases
        let nextAliases = CommandBarPreferences.removingAliases(for: targetKeys, in: currentAliases)
        if nextAliases.count != currentAliases.count {
            UserDefaults.standard.set(CommandBarPreferences.encodeAliases(nextAliases),
                                      forKey: DefaultsKey.commandBarAliases)
        }

        let currentPins = storedPins
        let nextPins = CommandBarPreferences.removingPins(for: targetKeys, in: currentPins)
        if nextPins.count != currentPins.count {
            UserDefaults.standard.set(CommandBarPreferences.encodePins(nextPins),
                                      forKey: DefaultsKey.commandBarPins)
        }

        let currentHidden = storedHiddenKeys
        let nextHidden = CommandBarPreferences.removingHidden(for: targetKeys, in: currentHidden)
        if nextHidden.count != currentHidden.count {
            UserDefaults.standard.set(CommandBarPreferences.encodeHidden(nextHidden),
                                      forKey: DefaultsKey.commandBarHidden)
        }

        var usage = CommandBarUsage.decode(
            UserDefaults.standard.string(forKey: DefaultsKey.commandBarUsage))
        let oldUsageCount = usage.count
        for key in targetKeys { usage.removeValue(forKey: key) }
        for path in paths { usage.removeValue(forKey: "app.\(path)") }
        if usage.count != oldUsageCount {
            UserDefaults.standard.set(CommandBarUsage.encode(usage),
                                      forKey: DefaultsKey.commandBarUsage)
        }

        cachedApps.removeAll { app in
            urls.contains(where: { $0.standardizedFileURL == app.url.standardizedFileURL })
        }
        uninstallSelectionEntries.removeAll { entry in
            guard let entryURL = entry.uninstallAppURL else { return false }
            return urls.contains(where: { $0.standardizedFileURL == entryURL.standardizedFileURL })
        }
        rebuildRunningEntries()
        refreshAfterPreferenceChange()
    }

    func beginUninstallReview(appURL url: URL, entryID: String) {
        let uninstaller = AppUninstaller.shared
        guard AppFeature.uninstaller.isAvailable,
              UserDefaults.standard.bool(forKey: DefaultsKey.uninstallerCommandBarEnabled),
              uninstaller.select(appURL: url) else {
            uninstallWarning = uninstaller.isRemoving
                ? L10n.shared.s.uninstallerRemoving : L10n.shared.s.uninstallerSelectionUnavailable
            refreshPanelLayout()
            return
        }
        uninstallWarning = nil
        savedQuery = query
        mode = .uninstallReview(entryID: entryID)
        refreshPanelLayout()
    }
}
