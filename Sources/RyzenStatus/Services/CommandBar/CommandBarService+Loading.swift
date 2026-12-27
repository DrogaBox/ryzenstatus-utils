// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// What is read in the background.
extension CommandBarService {
    /// Installed apps are enumerated off the main thread on every opening.
    /// The previous list stays visible until the fresh one lands, so a newly
    /// installed app appears promptly without a watcher living in the
    /// background or a loading pause. Icons are resolved lazily by the rows.
    func refreshApplications() {
        guard AppFeature.commandBar.isAvailable else { return }
        reloadPreferenceCaches()
        ensureCatalogIndexed()
        loadAppsIfNeeded(for: presentationID)
    }

    func loadAppsIfNeeded(for id: UUID) {
        guard AppFeature.commandBar.isAvailable, !appsLoading else { return }
        appsLoading = true
        let listsUninstallable = AppFeature.uninstaller.isAvailable
            && UserDefaults.standard.bool(forKey: DefaultsKey.uninstallerCommandBarEnabled)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let apps = SpotlightNames.enriching(InstalledApps.installedApplications(
                includeSystemApplications: true,
                includeBundledApplications: true,
                spotlightPaths: Self.spotlightApplicationPaths(maximumAge: 60),
                walks: .commandBar))
            // The uninstall browse offers only what the uninstaller will
            // take, and its check reads the disk for every app. The rule is
            // the same one the pickers run: `selection(for:)` is the gate.
            let uninstallable = listsUninstallable
                ? UninstallerSupport.acceptedApplicationIDs(apps)
                : []
            DispatchQueue.main.async {
                guard let self else { return }
                self.appsLoading = false
                guard AppFeature.commandBar.isAvailable else { return }
                // Each open rescans the disk, and the answer is nearly always
                // the list the bar is already showing. Rebuilding and ranking
                // it again lands half a second in, mid-typing, for nothing.
                let unchanged = apps == self.cachedApps
                    && uninstallable == self.uninstallableAppIDs
                self.cachedApps = apps
                self.uninstallableAppIDs = uninstallable
                if !unchanged { self.rebuildRunningEntries() }
                if let key = self.pendingAppShortcut.take(in: self.rowShortcuts,
                                                          isAvailable: AppFeature.commandBar.isAvailable) {
                    self.runRow(withStableKey: key, refreshAppsIfMissing: false)
                }
                guard !unchanged,
                      self.presentationLifecycle.acceptsSharedCacheCompletion(
                    startedBy: id, currentID: self.presentationID,
                    isVisible: self.isVisible) else { return }
                self.refreshResults()
            }
        }
    }

    /// The Mac's own Settings panes, read off the main thread the first time
    /// the bar opens and reused after: they only change when macOS does. The
    /// switch is honoured here rather than only in the ranking, so a source
    /// nobody wants costs no scan at all.
    func loadMacSettingsIfNeeded(for id: UUID) {
        let pendingShortcut = deferredRowShortcut.key(for: id)
            .map { CommandBarPreferences.source(ofRowID: $0) == .macSettings } == true
        guard (isEnabled(.macSettings) || pendingShortcut), !macSettingsLoading,
              macSettingsLanguage != L10n.shared.language
        else { return }
        macSettingsLoading = true
        let language = L10n.shared.language
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let panes = CommandBarSystemSettings.panes(language: language)
            DispatchQueue.main.async {
                guard let self else { return }
                self.macSettingsLoading = false
                self.macSettingsLanguage = language
                self.macSettingsEntries = CommandBarCatalog.macSettingsEntries(
                    panes, bar: FeatureStrings.commandBar(language))
                self.indexEntries()
                guard self.presentationLifecycle.acceptsSharedCacheCompletion(
                    startedBy: id, currentID: self.presentationID,
                    isVisible: self.isVisible) else { return }
                if !self.runDeferredRowShortcutIfReady(for: id) { self.refreshResults() }
            }
        }
    }

    /// A row whose provider loads in the background keeps its shortcut until
    /// that provider has indexed the row. Closing or opening a newer bar still
    /// cancels it through the presentation id.
    @discardableResult
    func runDeferredRowShortcutIfReady(for id: UUID) -> Bool {
        guard let key = deferredRowShortcut.key(for: id),
              let entry = entriesByStableKey[key]
        else { return false }
        _ = deferredRowShortcut.take(for: id)
        run(entry)
        return true
    }

    /// Apps Spotlight finds in the home folder, which the bar lists beside the
    /// application folders. The uninstaller asks for the same paths, so a copy
    /// the bar still lists keeps its shortcut.
    ///
    /// Each question starts a process that takes about 0.2 s, so the bar takes
    /// an answer up to `maximumAge` seconds old. Whoever lists the paths drops
    /// the ones no longer on disk. The uninstaller always asks again.
    static func spotlightApplicationPaths(maximumAge: TimeInterval = 0) -> [String] {
        spotlightPaths.paths(now: ProcessInfo.processInfo.systemUptime, maximumAge: maximumAge) {
            let result = Shell.run(
                "/usr/bin/mdfind",
                ["-onlyin", NSHomeDirectory(),
                 "kMDItemContentType == 'com.apple.application-bundle'"])
            guard result.status == 0 else { return nil }
            return result.output.split(separator: "\n").map(String.init)
        }
    }

    /// Open windows, listed away from the main thread because the walk asks
    /// Accessibility. Titles only exist with Screen Recording granted, so
    /// without it there is nothing to show and the rows stay out rather than
    /// filling the list with repeated app names.
    /// The menu bar of the app that was in front when the bar opened, walked
    /// away from the main thread and kept per app for a few seconds. Nothing
    /// is read while the bar is closed, and nothing is read for our own app.
    func loadMenusIfNeeded(for id: UUID) {
        guard Permissions.shared.accessibility,
              let front = NSWorkspace.shared.frontmostApplication,
              front.bundleIdentifier != Bundle.main.bundleIdentifier,
              front.activationPolicy == .regular else {
            if !menuEntries.isEmpty {
                menuEntries = []
                menuOwnerPID = nil
                indexEntries()
            }
            return
        }
        let pid = front.processIdentifier
        let name = front.localizedName ?? ""
        if menuOwnerPID == pid, let loadedAt = menusLoadedAt,
           Date().timeIntervalSince(loadedAt) < 8 { return }
        // Menu rows belong to the app they were read from. The moment another
        // app is in front they go, instead of staying runnable until the new
        // walk lands: pressing one would act on an app nobody is looking at.
        if menuOwnerPID != pid, !menuEntries.isEmpty {
            menuEntries = []
            indexEntries()
        }
        guard !menusLoading else { return }
        menusLoading = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let items = CommandBarMenus.items(for: pid)
            DispatchQueue.main.async {
                guard let self else { return }
                self.menusLoading = false
                // A walk that finished after the person moved on is worth
                // nothing; the current presentation asks again.
                guard self.presentationLifecycle.acceptsHomeUpdates(
                    id, isVisible: self.isVisible),
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
                else {
                    let current = self.presentationID
                    if self.presentationLifecycle.acceptsHomeUpdates(
                        current, isVisible: self.isVisible) {
                        self.loadMenusIfNeeded(for: current)
                    }
                    return
                }
                self.menuOwnerPID = pid
                self.menusLoadedAt = Date()
                let bar = FeatureStrings.commandBar(L10n.shared.language)
                self.menuEntries = CommandBarCatalog.menuEntries(items, appName: name, bar: bar)
                self.indexEntries()
                self.refreshResults()
            }
        }
    }

    /// What the person had selected when the bar opened. Read away from the
    /// main thread (it asks Accessibility) and only while the bar is open, so
    /// nothing is ever read from anyone's screen in the background.
    func loadSelection(for id: UUID) {
        guard isEnabled(.selection), Permissions.shared.accessibility else { return }
        guard !selectionLoading else { return }
        selectionLoading = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let (text, exact, typesOver) = CommandBarSelectionReader.readSelection()
            DispatchQueue.main.async {
                guard let self else { return }
                self.selectionLoading = false
                guard self.presentationLifecycle.acceptsHomeUpdates(
                    id, isVisible: self.isVisible) else {
                    let current = self.presentationID
                    if self.presentationLifecycle.acceptsHomeUpdates(
                        current, isVisible: self.isVisible) {
                        self.loadSelection(for: current)
                    }
                    return
                }
                let bar = FeatureStrings.commandBar(L10n.shared.language)
                self.selectedText = text
                self.selectionEntries = CommandBarCatalog.selectionEntries(text, exactly: exact,
                                                                           typesOver: typesOver, bar: bar) {
                    [weak self] selected in
                    // The bar stays open: the point is to convert, add up or
                    // look up what was selected without retyping it.
                    self?.query = selected
                }
                self.selectionPreview = text.isEmpty ? "" : CommandBarText.preview(text)
                self.indexEntries()
                self.refreshResults()
            }
        }
    }

    /// Every running process, so a name typed directly finds and can kill it.
    /// Reads through `KillProcessService`'s own cache - shared with the
    /// Settings page, so this never shells out to `ps` twice - and only
    /// while the bar is open, same lifetime and guard shape as
    /// `loadSelection(for:)`.
    func loadKillProcessEntries(for id: UUID) {
        guard AppFeature.killProcess.isAvailable,
              UserDefaults.standard.bool(forKey: DefaultsKey.killProcessCommandBarEnabled) else { return }
        guard !killProcessEntriesLoading else { return }
        killProcessEntriesLoading = true
        KillProcessService.shared.refresh { [weak self] in
            guard let self else { return }
            self.killProcessEntriesLoading = false
            guard self.presentationLifecycle.acceptsHomeUpdates(id, isVisible: self.isVisible) else {
                let current = self.presentationID
                if self.presentationLifecycle.acceptsHomeUpdates(current, isVisible: self.isVisible) {
                    self.loadKillProcessEntries(for: current)
                }
                return
            }
            let killStrings = FeatureStrings.killProcess(L10n.shared.language)
            self.killProcessEntries = CommandBarCatalog.killProcessEntries(
                KillProcessService.shared.sortedEntries, killStrings: killStrings)
            self.indexEntries()
            self.refreshResults()
        }
    }

    /// Whatever single app is selected in Finder's Applications folder, so an
    /// "Uninstall <App>" row can appear inline. Read away from the main
    /// thread (Apple Events over `AppleScriptRunner`) and only while the bar
    /// is open, same lifetime and guard shape as `loadSelection(for:)`.
    func uninstallFinderSelection() {
        let requestID = UUID()
        uninstallFinderRequestID = requestID
        loadUninstallSelectionEntries(for: presentationID, requestID: requestID)
    }

    func loadUninstallSelectionEntries(for id: UUID, requestID: UUID? = nil) {
        guard AppFeature.uninstaller.isAvailable,
              UserDefaults.standard.bool(forKey: DefaultsKey.uninstallerCommandBarEnabled)
        else { return }
        guard !uninstallSelectionLoading else { return }
        uninstallSelectionLoading = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let urls = FinderBridge.selectionURLs(requestPermission: requestID != nil)
            DispatchQueue.main.async {
                guard let self else { return }
                self.uninstallSelectionLoading = false
                guard self.presentationLifecycle.acceptsHomeUpdates(
                    id, isVisible: self.isVisible) else {
                    let current = self.presentationID
                    if self.presentationLifecycle.acceptsHomeUpdates(
                        current, isVisible: self.isVisible) {
                        self.loadUninstallSelectionEntries(for: current)
                    }
                    return
                }
                self.uninstallSelectionEntries = CommandBarCatalog.uninstallSelectionEntries(
                    urls: urls, automationDenied: self.finderAutomationDenied)
                self.indexEntries()
                self.refreshResults()
                if let requestID, self.uninstallFinderRequestID == requestID {
                    self.uninstallFinderRequestID = nil
                    guard case .search = self.mode else { return }
                    if let entry = self.uninstallSelectionEntries.first {
                        self.run(entry)
                    } else {
                        self.uninstallWarning = L10n.shared.s.uninstallerSelectionUnavailable
                        self.refreshPanelLayout()
                    }
                }
                if let pending = self.uninstallFinderRequestID {
                    self.loadUninstallSelectionEntries(for: id, requestID: pending)
                }
            }
        }
    }

    func loadWindowsIfNeeded(for id: UUID) {
        // Accessibility is the real requirement: the window walk reads titles
        // through AX when the window server withholds them, so asking for
        // Screen Recording here would demand the heaviest permission on the
        // Mac for nothing.
        let allowed = (AppFeature.switcher.isAvailable || AppFeature.windowLayout.isAvailable)
            && Permissions.shared.accessibility
        guard allowed else {
            // Any reason to stop offering windows clears the ones already
            // listed: a revoked permission or a feature switched off must not
            // leave rows behind that no longer work.
            if !windowEntries.isEmpty {
                windowEntries = []
                windowsLoadedAt = nil
                indexEntries()
            }
            return
        }
        // The walk asks Accessibility about every running app and the AX
        // timeout is process wide, so a hung app would make every open wait.
        // One walk per few seconds is plenty for a list of windows.
        if let loadedAt = windowsLoadedAt, Date().timeIntervalSince(loadedAt) < 4 { return }
        guard !windowsLoading else { return }
        windowsLoading = true
        // The bar shares the switcher's window walk but not its visibility
        // preferences: an app hidden from ⌘Tab stays searchable here.
        // The snapshot reads main-thread state; the walk itself runs off main.
        let enumerationSnapshot = WindowEnumerator.snapshot()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let windows = WindowEnumerator.listWindowsForCommandBar(snapshot: enumerationSnapshot)
            DispatchQueue.main.async {
                guard let self else { return }
                self.windowsLoading = false
                guard self.presentationLifecycle.acceptsHomeUpdates(
                    id, isVisible: self.isVisible) else {
                    let current = self.presentationID
                    if self.presentationLifecycle.acceptsHomeUpdates(
                        current, isVisible: self.isVisible) {
                        self.loadWindowsIfNeeded(for: current)
                    }
                    return
                }
                self.windowsLoadedAt = Date()
                let bar = FeatureStrings.commandBar(L10n.shared.language)
                self.windowEntries = CommandBarCatalog.windowEntries(windows, bar: bar)
                self.indexEntries()
                self.refreshResults()
            }
        }
    }

    /// Free space on the boot volume asks the storage daemon what is
    /// purgeable, which can take a moment on a full disk. It is read away
    /// from the main thread and the row picks it up on the next pass.
    func refreshStorageAnswer(for id: UUID) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let space = CommandBarCatalog.readBootVolumeSpace()
            DispatchQueue.main.async {
                guard let self else { return }
                // The whole sample is stored before the comparison decides
                // whether anything has to be redrawn, or the fields the guard
                // does not compare would keep a reading from an older sample.
                let changed = CommandBarCatalog.cachedBootVolumeSpace?.free != space?.free
                CommandBarCatalog.cachedBootVolumeSpace = space
                guard changed else { return }
                if self.presentationLifecycle.acceptsSharedCacheCompletion(
                    startedBy: id, currentID: self.presentationID,
                    isVisible: self.isVisible) {
                    self.scheduleAnswerRefresh(for: id)
                }
            }
        }
    }

    /// The battery and the memory pressure both cross into the kernel, and
    /// they are read together so one background pass answers both rows. Same
    /// reason as the storage and Wi-Fi passes: none of it belongs on the
    /// keystroke that opens the bar.
    func refreshSystemAnswers(for id: UUID) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let battery = SystemInfo.batterySnapshot()
            let memory = AppFeature.monitorMemory.isAvailable ? SystemInfo.memoryUsage() : nil
            DispatchQueue.main.async {
                guard let self else { return }
                // Stored first, compared after, for the reason the storage
                // pass above gives: the guard names the three fields the row
                // shows, and the rest of the sample would otherwise be left
                // behind at whatever it was when those three last moved.
                let changed = CommandBarCatalog.cachedBattery != battery
                    || CommandBarCatalog.cachedMemory?.used != memory?.used
                    || CommandBarCatalog.cachedMemory?.appUsed != memory?.appUsed
                    || CommandBarCatalog.cachedMemory?.total != memory?.total
                CommandBarCatalog.cachedBattery = battery
                CommandBarCatalog.cachedMemory = memory
                guard changed else { return }
                if self.presentationLifecycle.acceptsSharedCacheCompletion(
                    startedBy: id, currentID: self.presentationID,
                    isVisible: self.isVisible) {
                    self.scheduleAnswerRefresh(for: id)
                }
            }
        }
    }

    /// Asking CoreWLAN crosses to the Wi-Fi daemon, so the row reads a value
    /// gathered in the background instead of paying for it on the keystroke
    /// that opens the bar.
    func refreshWiFiState(for id: UUID) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let state = CommandBarExtras.readWiFiPowerState()
            DispatchQueue.main.async {
                guard let self, CommandBarExtras.cachedWiFiPower != state else { return }
                CommandBarExtras.cachedWiFiPower = state
                if self.presentationLifecycle.acceptsSharedCacheCompletion(
                    startedBy: id, currentID: self.presentationID,
                    isVisible: self.isVisible) {
                    self.scheduleAnswerRefresh(for: id)
                }
            }
        }
    }

    /// The blocking Apple Event check runs away from the main thread; the
    /// Trash row reads the cached answer.
    func refreshAutomationStatus(for id: UUID) {
        guard AppFeature.quickToggles.isAvailable else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let denied = Permissions.automationStatus(for: .finder) == .denied
            DispatchQueue.main.async {
                guard let self, self.finderAutomationDenied != denied else { return }
                self.finderAutomationDenied = denied
                if self.presentationLifecycle.acceptsSharedCacheCompletion(
                    startedBy: id, currentID: self.presentationID,
                    isVisible: self.isVisible) {
                    self.scheduleAnswerRefresh(for: id)
                }
            }
        }
    }
}
