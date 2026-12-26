// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import Combine

/// Owns the menu bar presence: Tosh's face, the optional countdown
/// title and the tooltip. Click handling is delegated back to the AppDelegate.
// E1 stage 2: main-only by construction — every Combine pipeline in here uses
// `.receive(on: DispatchQueue.main)` and every dispatch is `DispatchQueue.main`,
// with no private queue, no `.global`, no `Task` and no OperationQueue. Stating
// the isolation lets the compiler check that instead of assuming it.
@MainActor
final class StatusItemController {
    /// Set by AppDelegate after construction so services (Gaming Mode) can
    /// force-hide the icon without owning the controller.
    static weak var shared: StatusItemController?

    var onLeftClick: (() -> Void)?
    var onRightClick: ((NSStatusItem) -> Void)?
    var onMetricClick: ((MenuBarMetric, NSStatusBarButton) -> Void)?
    var onClipboardPreviewClick: (() -> Void)?

    private(set) var statusItem: NSStatusItem!
    private var metricStatusItems: [String: NSStatusItem] = [:]
    private var metricStatusItemFocus: [String: MenuBarMetric] = [:]
    /// The optional "latest copy" item: independent, opt-in and separately
    /// clickable like a metric item, but fed by ClipboardHistoryService.
    private var clipboardPreviewStatusItem: NSStatusItem?
    /// Referencing ClipboardHistoryService.shared loads the saved history and
    /// scans its image folder, so the bindings wait until the feature exists.
    private var clipboardBindingsInstalled = false
    private var cancellables = Set<AnyCancellable>()
    /// Whether the pinned Connected Devices metric holds a watch on the
    /// device list, so it is read only while the menu bar shows it.
    private var watchesConnectedDevices = false
    /// Redraws on a new reading of the board's controller; only while one of
    /// its readings is pinned.
    private var boardControllerFeed: AnyCancellable?
    private var titleTimer: Timer?
    private var defaultsObserver: NSObjectProtocol?
    /// Last combination applied by updateIconAppearance, so refresh ticks
    /// don't re-render an unchanged icon every 2 seconds.
    private var lastIconStateKey = ""
    /// Render keys of the titles last written, so an unchanged title is not
    /// written again (every write re-lays out and redraws the item). Reset
    /// whenever an item is created, because a new button starts blank.
    private var lastMainTitleKey = ""
    /// The menu bar's appearance follows the wallpaper under it (macOS 26),
    /// independently of the app's; block images are drawn for the button's
    /// appearance, so a change redraws them at once instead of on the next
    /// monitor tick.
    private var buttonAppearanceObservation: NSKeyValueObservation?
    /// The same for each separate metric item.
    private var metricAppearanceObservations: [String: NSKeyValueObservation] = [:]
    /// The render settings the width memory was learned under; any change
    /// (unit, style, spacing) resets it. Appearance is left out.
    private var widthMemorySettings: MenuBarRenderSettings?
    private var metricTitleKeys: [String: String] = [:]
    /// Token for the system theme-change observer.
    private var themeObserver: Any?
    /// Gaming Mode override: keeps the main item hidden even when the regular
    /// appearance logic would show it.
    private(set) var forceHidden = false
    /// Mirrors only the island's fullscreen presentation state. A notification
    /// avoids loading NotchService when its feature was never installed.
    private(set) var islandHiddenInFullscreen = false
    /// True while the app itself keeps the main item out of the bar, for
    /// Dynamic Island or for separate metrics, as opposed to macOS dropping
    /// it. Recovery leaves such an item alone.
    private(set) var mainItemHiddenByChoice = false
    private static let mainAutosaveName = "RyzenStatusMenuBarItem"
    private static let metricAutosavePrefix = "RyzenStatusMetric"
    private static let clipboardPreviewAutosaveName = "RyzenStatusClipboardPreview"
    private static let emptyStatusImage = NSImage()
    private static let maxPlacementGeneration = 10_000

    private struct MetricStatusGroup {
        let id: String
        let metrics: [MenuBarMetric]
        let focusMetric: MenuBarMetric
        let title: String
    }

    /// Cached so the countdown tooltip doesn't allocate a DateFormatter (expensive)
    /// on every refresh while a keep-awake session is active.
    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.timeStyle = .short
        return formatter
    }()

    var button: NSStatusBarButton? { statusItem.button }

    func containsStatusItem(at screenPoint: NSPoint) -> Bool {
        let items = [statusItem, clipboardPreviewStatusItem].compactMap { $0 } + Array(metricStatusItems.values)
        // A hidden item keeps its last frame, which another app's item may
        // occupy by now.
        let buttons = items.filter(\.isVisible).compactMap(\.button)
        let screenFrames = NSScreen.screens.map(\.frame)
        return buttons.contains { button in
            guard let frame = button.window?.frame,
                  StatusItemAnchorSupport.isTrustworthyStatusFrame(frame, screenFrames: screenFrames)
            else { return false }
            return frame.insetBy(dx: -4, dy: -8).contains(screenPoint)
        }
    }

    init() {
        installStatusItem()
        bind()

        titleTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            // Scheduled from this @MainActor init, so it lands on the main run
            // loop and fires there; assumeIsolated states that to the compiler.
            MainActor.assumeIsolated { self?.refresh() }
        }
        titleTimer?.tolerance = 5
    }

    /// Creates the status item and configures its button. The menu bar item is the
    /// app's only entry point, so an empty behavior set keeps it from being dragged
    /// off the bar (reordering still works), and forcing isVisible undoes any hidden
    /// state macOS may have persisted. If it ever goes missing, re-opening the app
    /// recovers access (see applicationShouldHandleReopen) and the "Show menu bar
    /// icon" button in Settings rebuilds it.
    private func installStatusItem() {
        // A fresh NSStatusItem starts blank; the memoized icon state belongs
        // to the previous instance and must not suppress the first apply.
        lastIconStateKey = ""
        lastMainTitleKey = ""
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        // A stable identity so macOS remembers the item's position across launches
        // and across rebuilds, instead of re-placing it at the crowded default spot.
        statusItem.autosaveName = Self.mainAutosaveName(in: .standard)
        statusItem.behavior = []
        statusItem.isVisible = true
        if let button = statusItem.button {
            button.image = BlackHoleGlyph.image(active: false)
            button.font = MenuBarRenderer.statusFont()
            button.alignment = .left
            button.cell?.lineBreakMode = .byClipping
            button.cell?.usesSingleLineMode = false
            button.target = self
            button.action = #selector(clicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            buttonAppearanceObservation = button.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
                DispatchQueue.main.async { self?.refresh() }
            }
        }
        refresh()
        syncMonitorMode()
        updateIconAppearance()
    }

    /// Tears the status item down and builds a fresh one, dropping the hidden
    /// state macOS remembered for it so the rebuilt one is not put straight
    /// back out of sight, while keeping the spot the person arranged. Only an
    /// explicit reset gives up that spot, under a brand new identity, and the
    /// item then lands wherever macOS puts a first-time item. A fixed offset
    /// used to be seeded here instead, which on many bars put the icon right
    /// under the system battery item.
    func recreateStatusItem(resetPlacement: Bool = false) {
        // The item goes away first: AppKit writes its placement and remembered
        // visibility back under its own name as it is removed, which would put
        // back whatever was cleared a moment earlier.
        buttonAppearanceObservation = nil
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
        if resetPlacement {
            Self.bumpPlacementGeneration(in: .standard)
        } else {
            let name = Self.mainAutosaveName(in: .standard)
            UserDefaults.standard.removeObject(forKey: "NSStatusItem Visible \(name)")
            UserDefaults.standard.removeObject(forKey: "NSStatusItem VisibleCC \(name)")
        }
        installStatusItem()
    }

    private static func placementGeneration(in defaults: UserDefaults) -> Int {
        min(max(defaults.integer(forKey: DefaultsKey.statusItemPlacementGeneration), 0),
            maxPlacementGeneration)
    }

    private static func mainAutosaveName(in defaults: UserDefaults) -> String {
        let generation = placementGeneration(in: defaults)
        guard generation > 0 else { return mainAutosaveName }
        return "\(mainAutosaveName).\(generation)"
    }

    private static func bumpPlacementGeneration(in defaults: UserDefaults) {
        // The abandoned autosave name would otherwise strand macOS's saved
        // placement keys forever (one pair per recovery).
        let previousName = mainAutosaveName(in: defaults)
        defaults.removeObject(forKey: "NSStatusItem Preferred Position \(previousName)")
        defaults.removeObject(forKey: "NSStatusItem Visible \(previousName)")
        // The spelling macOS actually uses for the remembered visibility.
        defaults.removeObject(forKey: "NSStatusItem VisibleCC \(previousName)")
        defaults.set((placementGeneration(in: defaults) % maxPlacementGeneration) + 1,
                     forKey: DefaultsKey.statusItemPlacementGeneration)
    }

    private func bind() {
        KeepAwakeManager.shared.$isActive
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateIconAppearance()
                self?.refresh()
            }
            .store(in: &cancellables)

        UpdateService.shared.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateIconAppearance() }
            .store(in: &cancellables)

        let micMute = MicMuteService.shared
        micMute.$isMuted.combineLatest(micMute.$warning)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)

        let awake = KeepAwakeManager.shared
        awake.$endDate.combineLatest(awake.$activeAutomationConditions, awake.$waitingForPower)
            .removeDuplicates { $0 == $1 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)

        L10n.shared.$language
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)

        SystemMonitor.shared.$snapshot
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard MenuBarMetric.anyEnabled(in: .standard) else { return }
                self?.refresh()
            }
            .store(in: &cancellables)

        ConnectedDevicesMonitor.shared.$devices
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard self?.watchesConnectedDevices == true else { return }
                self?.refresh()
            }
            .store(in: &cancellables)

        // An island that steps aside in fullscreen gives the glyph back for
        // as long as it is away, so the app stays reachable.
        NotificationCenter.default.publisher(for: NotchService.fullscreenVisibilityDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard let self, let hidden = notification.userInfo?["hidden"] as? Bool,
                      hidden != self.islandHiddenInFullscreen else { return }
                self.islandHiddenInFullscreen = hidden
                self.refresh()
            }
            .store(in: &cancellables)

        bindClipboardPreviewIfAvailable()

        defaultsObserver = DefaultsChangeObserver.observe { [weak self] in
            // Always called on the main thread.
            MainActor.assumeIsolated { self?.scheduleSettingsSync() }
        }

        // Force an immediate re-render when the user flips the system
        // theme. Nothing in the app observed this, so the menu bar item kept its
        // previously composed image until the next monitor tick — up to ~2 s
        // with metrics pinned, and up to 30 s when only the keep-awake glyph is
        // shown. AppleInterfaceThemeChangedNotification is undocumented but
        // stable since 10.14; if it ever disappears the failure is benign (we
        // simply fall back to refreshing on the next tick).
        themeObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // The notification can arrive marginally before
            // NSApp.effectiveAppearance has settled, so re-render on the next
            // main-loop turn.
            DispatchQueue.main.async { self?.refresh() }
        }
    }

    private var settingsSyncScheduled = false
    private var isRefreshing = false
    private var refreshRequestedWhileRunning = false
    // Consecutive empty renders per metric item feed the documented
    // grace window (MenuBarSpacingSupport.emptyMetricRendersBeforeRemoval).
    private var metricEmptyRenders: [String: Int] = [:]

    private func scheduleSettingsSync() {
        guard !settingsSyncScheduled else { return }
        settingsSyncScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.settingsSyncScheduled = false
            self.syncMonitorMode()
            self.updateIconAppearance()
            self.refresh()
            self.bindClipboardPreviewIfAvailable()
            self.syncClipboardPreviewItem()
        }
    }

    /// Installed the first time the clipboard feature is available, at launch
    /// or when a settings change (installing it from the hub) makes it so.
    private func bindClipboardPreviewIfAvailable() {
        guard !clipboardBindingsInstalled, AppFeature.clipboardHistory.isAvailable else { return }
        clipboardBindingsInstalled = true
        ClipboardHistoryService.shared.$latestPasteboardEntry
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.syncClipboardPreviewItem() }
            .store(in: &cancellables)
        ClipboardHistoryService.shared.$isRunning
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.syncClipboardPreviewItem() }
            .store(in: &cancellables)
    }

    deinit {
        // The controller lives for the whole process today, but tear down cleanly
        // so a future "recreate the status item" path can't leak a firing timer or
        // a block observer that outlives this instance.
        titleTimer?.invalidate()
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) }
        if let themeObserver {
            DistributedNotificationCenter.default().removeObserver(themeObserver)
        }
        // The main status item must be removed too, or a teardown
        // path leaks the idle glyph in the menu bar.
        buttonAppearanceObservation?.invalidate()
        for observation in metricAppearanceObservations.values { observation.invalidate() }
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
        if let clipboardPreviewStatusItem { NSStatusBar.system.removeStatusItem(clipboardPreviewStatusItem) }
        for item in metricStatusItems.values {
            NSStatusBar.system.removeStatusItem(item)
        }
    }

    /// Keeps the background sampler in step with the menu bar settings: it runs
    /// continuously only while at least one metric is pinned to the menu bar.
    private func syncMonitorMode() {
        let defaults = UserDefaults.standard
        let interval = Defaults.sanitizedMonitorInterval(defaults.double(forKey: DefaultsKey.monitorInterval))
        SystemMonitor.shared.setInterval(seconds: interval)
        SystemMonitor.shared.setMenuBarActive(MenuBarMetric.anyEnabled(in: defaults))
    }

    /// Reflects keep-awake state and an available update in the icon. Updates
    /// keep the blue attention glyph; an active session uses the chosen icon.
    /// With the mute indicator option on, a red slashed mic joins the glyph
    /// while Mic Mute is on, whatever the underlying state. The
    /// glyph can also hide entirely while metrics render in the title (user
    /// option); the decision reads the button's actual title, so it must run
    /// AFTER refresh() writes it — refresh() calls this at its end.
    private func updateIconAppearance() {
        guard let button = statusItem?.button else { return }
        let defaults = UserDefaults.standard
        let updateAvailable: Bool
        if case .available = UpdateService.shared.state {
            updateAvailable = true
        } else {
            updateAvailable = false
        }
        let micBadgeActive = MicMuteService.shared.isMuted
            && defaults.bool(forKey: DefaultsKey.micMuteMenuBarIndicator)
        let optionEnabled = defaults.bool(forKey: DefaultsKey.menuBarHideIconWithMetrics)
        let separateMetrics = defaults.bool(forKey: DefaultsKey.menuBarSeparateMetrics)
        let signal = updateAvailable || micBadgeActive
        let islandHides = Self.islandHidesStatusIcon(
            in: defaults, hiddenInFullscreen: islandHiddenInFullscreen) && !signal
        let hidden = islandHides || MenuBarSpacingSupport.shouldHideStatusIcon(
            optionEnabled: optionEnabled,
            separateMetrics: separateMetrics,
            metricsEnabled: MenuBarMetric.anyEnabled(in: defaults),
            renderedTitleLength: button.attributedTitle.length,
            mustShowForSignal: signal)
        // In the separate-items mode the metrics are their own clickable
        // items, so hiding means the whole main item steps aside instead of
        // just its image (which is all that item has). With Dynamic Island
        // standing in, the item goes only when it has no text of its own and
        // no metrics are on their way into it.
        // Island-Only mode / user hides menu bar: completely hide status item.
        let islandOnly = defaults.bool(forKey: DefaultsKey.hideMenuBarItem)
        let hiddenByChoice = islandOnly
            || MenuBarSpacingSupport.islandHidesMainStatusItem(
                islandHides: islandHides,
                separateMetrics: separateMetrics,
                metricsEnabled: MenuBarMetric.anyEnabled(in: defaults),
                renderedTitleLength: button.attributedTitle.length)
            || MenuBarSpacingSupport.shouldHideMainStatusItem(
                optionEnabled: optionEnabled,
                separateMetrics: separateMetrics,
                metricItemsShown: metricStatusItems.count,
                renderedTitleLength: button.attributedTitle.length,
                mustShowForSignal: signal)
        mainItemHiddenByChoice = hiddenByChoice
        // Gaming Mode forces the item off entirely and the refresh tick keeps
        // it that way.
        let mainItemHidden = forceHidden || hiddenByChoice
        let keepAwakeActive = KeepAwakeManager.shared.isActive

        // refresh() runs on every monitor tick and lands here; re-rendering
        // the same image every 2 seconds would be wasted composition, so the
        // image is only touched when some ingredient actually changed.
        // The appearance name is part of the cache key.
        //
        // Without it, the non-template composites (attentionImage, tintedImage,
        // micMutedImage) were generated once and never regenerated on a theme
        // flip, because the key did not change. A blue "update available" glyph
        // composed under Dark mode persisted unchanged into Light mode for the
        // rest of the session. NowPlayingService already keys on appearance;
        // this brings the main item in line.
        let appearanceToken = (statusItem?.button?.effectiveAppearance
                               ?? NSApp.effectiveAppearance).name.rawValue
        let stateKey = [String(hidden), String(mainItemHidden), String(updateAvailable),
                        String(keepAwakeActive), KeepAwakeIconTint.current.rawValue,
                        KeepAwakeActiveIcon.current.rawValue,
                        String(micBadgeActive), appearanceToken].joined(separator: "|")
        guard stateKey != lastIconStateKey else { return }
        lastIconStateKey = stateKey

        statusItem.isVisible = !mainItemHidden

        guard !hidden else {
            // A non-nil image lets macOS apply the inactive-display appearance
            // to the title while keeping the glyph visually absent.
            button.image = Self.emptyStatusImage
            return
        }
        let stateImage: NSImage?
        if updateAvailable {
            stateImage = BlackHoleGlyph.attentionImage()
        } else {
            stateImage = BlackHoleGlyph.image(active: keepAwakeActive)
        }
        if micBadgeActive {
            button.image = BlackHoleGlyph.micMutedImage(over: stateImage) ?? stateImage
        } else {
            button.image = stateImage
        }
    }

    /// Gaming Mode: forces the main status item off (or back on). The regular
    /// refresh tick respects `forceHidden`, so the icon stays hidden until the
    /// mode ends instead of being restored by the next appearance update.
    /// In the separate-items mode the metric items are their own status items,
    /// so they are hidden too — "hide menu bar icon" must really hide the
    /// app's whole menu bar presence.
    func setForceHidden(_ hidden: Bool) {
        forceHidden = hidden
        statusItem?.isVisible = !hidden
        for item in metricStatusItems.values {
            item.isVisible = !hidden
        }
        refresh()
    }

    /// Whether Dynamic Island takes the glyph's place (user request). The
    /// island itself opens Settings and the panel, so the glyph may go for as
    /// long as the island runs. If the island hides in fullscreen, the icon
    /// returns for access to the app. Signals also bring it back, and text
    /// the main item carries (metrics, a countdown) keeps the item.
    /// It lives here rather than in MenuBarSpacingSupport because that file
    /// is compiled into the `./build.sh --test` harness, which does not
    /// carry NotchSupport.
    static func islandHidesStatusIcon(in defaults: UserDefaults, hiddenInFullscreen: Bool = false) -> Bool {
        defaults.bool(forKey: DefaultsKey.notchHidesMenuBarIcon)
            && NotchSupport.isEnabled(in: defaults)
            && !hiddenInFullscreen
    }

    @objc private func clicked() {
        if NSApp.currentEvent?.type == .rightMouseUp {
            onRightClick?(statusItem)
        } else {
            onLeftClick?()
        }
    }

    /// Updates the countdown title and tooltip from the current session state.
    private func syncConnectedDevicesWatch(_ wanted: Bool) {
        guard wanted != watchesConnectedDevices else { return }
        watchesConnectedDevices = wanted
        if wanted {
            ConnectedDevicesMonitor.shared.beginWatching()
        } else {
            ConnectedDevicesMonitor.shared.endWatching()
        }
    }

    /// The kext is asked for the board's readings only while one is pinned and
    /// the menu bar shows it.
    private func syncBoardControllerWatch(_ sensors: [BoardControllerSensor.Kind]) {
        BoardControllerService.shared.setWatching(.menuBar, !sensors.isEmpty)
        guard sensors.isEmpty == (boardControllerFeed != nil) else { return }
        boardControllerFeed = sensors.isEmpty ? nil : BoardControllerService.shared.$reading
            // The CPU current changes at each reading and is not drawn here.
            .map { reading in MenuBarMetric.allCases.compactMap(\.boardSensor).map { reading?.value(of: $0) } }
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
    }

    func refresh() {
        guard !isRefreshing else {
            refreshRequestedWhileRunning = true
            return
        }
        isRefreshing = true
        defer {
            isRefreshing = false
            if refreshRequestedWhileRunning {
                refreshRequestedWhileRunning = false
                DispatchQueue.main.async { [weak self] in self?.refresh() }
            }
        }
        performRefresh()
    }

    private func performRefresh() {
        guard let button = statusItem?.button else { return }
        let manager = KeepAwakeManager.shared
        let strings = L10n.shared.s
        let defaults = UserDefaults.standard
        let snapshot = SystemMonitor.shared.snapshot
        let metrics = MenuBarMetric.enabled(in: defaults)
        let separateMetrics = defaults.bool(forKey: DefaultsKey.menuBarSeparateMetrics)
        syncConnectedDevicesWatch(metrics.contains(.connectedDevices))
        let barHidden = forceHidden || defaults.bool(forKey: DefaultsKey.hideMenuBarItem)
        syncBoardControllerWatch(barHidden ? [] : metrics.compactMap(\.boardSensor))

        // Compose the title from the keep-awake countdown (when shown) followed by
        // the pinned live metrics. Built attributed so the memory pressure dot can
        // carry its green/yellow/red color; all other runs stay adaptive.
        let title = NSMutableAttributedString()
        var includesCountdown = false
        if manager.isActive, defaults.bool(forKey: DefaultsKey.showCountdown) {
            let countdown: String
            if let end = manager.endDate {
                let remaining = max(0, Int(end.timeIntervalSinceNow))
                let hours = remaining / 3600
                let minutes = (remaining % 3600) / 60
                countdown = hours > 0 ? String(format: "%d:%02d", hours, minutes) : "\(max(minutes, 1)) min"
            } else {
                countdown = "∞"
            }
            title.append(NSAttributedString(string: countdown))
            includesCountdown = true
        }
        var widthSettings = MenuBarRenderSettings.current(defaults: defaults)
        widthSettings.appearanceName = ""
        if widthSettings != widthMemorySettings {
            MenuBarWidthMemory.shared.reset()
            widthMemorySettings = widthSettings
        }
        if separateMetrics {
            refreshMetricStatusItems(metrics: metrics, snapshot: snapshot, strings: strings)
        } else {
            removeMetricStatusItems(except: Set<String>())
        }
        var metricsKey = ""
        var spoken = includesCountdown ? title.string : ""
        if !separateMetrics, !metrics.isEmpty {
            let settings = MenuBarRenderSettings.current(defaults: defaults, appearance: button.effectiveAppearance)
            let rendered = MenuBarRenderer.render(for: snapshot, metrics: metrics, settings: settings)
            if rendered.string.length > 0 {
                if title.length > 0 { title.append(NSAttributedString(string: "  ")) }
                title.append(rendered.string)
                metricsKey = rendered.key
                spoken = [spoken, rendered.spoken].filter { !$0.isEmpty }.joined(separator: ", ")
            }
        }

        if statusItem.length != NSStatusItem.variableLength {
            statusItem.length = NSStatusItem.variableLength
        }

        if title.length == 0 {
            if button.attributedTitle.length != 0 {
                button.attributedTitle = NSAttributedString(string: "")
            }
            lastMainTitleKey = ""
            if button.accessibilityLabel() != nil { button.setAccessibilityLabel(nil) }
            if button.imagePosition != .imageOnly {
                button.imagePosition = .imageOnly
            }
        } else {
            // The leading space separates the glyph from the text; with the
            // glyph hidden by the metrics-only option or by Dynamic Island it
            // would be pure dead padding on the item's left edge. Same
            // decision inputs as updateIconAppearance, with a sentinel length:
            // the title is known non-empty on this branch.
            let updateAvailable: Bool
            if case .available = UpdateService.shared.state {
                updateAvailable = true
            } else {
                updateAvailable = false
            }
            let micBadgeActive = MicMuteService.shared.isMuted
                && defaults.bool(forKey: DefaultsKey.micMuteMenuBarIndicator)
            let signal = updateAvailable || micBadgeActive
            let glyphHidden = (Self.islandHidesStatusIcon(
                in: defaults, hiddenInFullscreen: islandHiddenInFullscreen) && !signal)
                || MenuBarSpacingSupport.shouldHideStatusIcon(
                    optionEnabled: defaults.bool(forKey: DefaultsKey.menuBarHideIconWithMetrics),
                    separateMetrics: separateMetrics,
                    metricsEnabled: !metrics.isEmpty,
                    renderedTitleLength: 1,
                    mustShowForSignal: signal)
            // Every write re-lays out and redraws the status window, and this
            // runs on every monitor tick and defaults change. Text attachments
            // never compare equal, so the title is compared by its render key:
            // the glyph spacing, the countdown and each block's image key.
            let titleKey = MenuBarSpacingSupport.titleKey(glyphHidden: glyphHidden,
                                                          countdown: includesCountdown ? title.string : "",
                                                          metricsKey: metricsKey)
            if MenuBarSpacingSupport.needsTitleWrite(key: titleKey,
                                                     lastWrittenKey: lastMainTitleKey,
                                                     currentTitleLength: button.attributedTitle.length) {
                let full = NSMutableAttributedString(string: glyphHidden ? "" : " ")
                full.append(title)
                let font = MenuBarRenderer.statusFont()
                full.addAttribute(.font, value: font, range: NSRange(location: 0, length: full.length))
                button.font = font
                button.attributedTitle = full
                lastMainTitleKey = titleKey
            }
            // The title is block images, which VoiceOver cannot read. Set
            // apart from the title key: a language change rewords the
            // readings without changing a pixel.
            if button.accessibilityLabel() != spoken { button.setAccessibilityLabel(spoken) }
            if button.imagePosition != .imageLeading {
                button.imagePosition = .imageLeading
            }
        }

        var toolTip: String
        if manager.isActive {
            if manager.sessionTrigger == .automation || manager.waitingForPower {
                toolTip = FeatureStrings.keepAwakeAutomation(L10n.shared.language)
                    .activeStatus(for: manager.activeAutomationConditions,
                                  waitingForPower: manager.waitingForPower)
            } else if let end = manager.endDate {
                toolTip = "\(strings.statusActiveUntil) \(Self.timeFormatter.string(from: end))"
            } else {
                toolTip = strings.statusActiveIndefinite
            }
        } else {
            toolTip = strings.statusIdleTooltip
        }
        if UserDefaults.standard.bool(forKey: DefaultsKey.micMuteMenuBarIndicator), let warning = MicMuteService.shared.warning {
            toolTip += "\n" + warning.message
        }
        if button.toolTip != toolTip {
            button.toolTip = toolTip
        }

        // The icon decision depends on the title just written (the glyph may
        // hide only while metrics actually render), so it re-runs here — the
        // one place where title and icon can never get out of step.
        updateIconAppearance()
    }

    private func refreshMetricStatusItems(metrics: [MenuBarMetric],
                                          snapshot: SystemSnapshot,
                                          strings: Strings) {
        if UserDefaults.standard.bool(forKey: DefaultsKey.hideMenuBarItem) || forceHidden {
            for item in metricStatusItems.values { item.isVisible = false }
            return
        }
        let groups = metricStatusGroups(for: metrics, strings: strings)
        let wanted = Set(groups.map(\.id))
        removeMetricStatusItems(except: wanted)

        let settings = MenuBarRenderSettings.current(appearance: statusItem?.button?.effectiveAppearance)
        for group in groups {
            var itemSettings = settings
            if let existingButton = metricStatusItems[group.id]?.button {
                itemSettings.appearanceName = existingButton.effectiveAppearance.name.rawValue
            }
            var rendered = MenuBarRenderer.render(for: snapshot, metrics: group.metrics, settings: itemSettings)
            guard rendered.string.length > 0 else {
                // Keep the item installed through short sample gaps.
                // Removing and reinstalling on every transient nil reading forces
                // a full status-bar re-layout and rewrites the placement defaults
                // once per monitor tick — exactly the churn the grace window in
                // MenuBarSpacingSupport was written to absorb.
                let emptyRenders = (metricEmptyRenders[group.id] ?? 0) + 1
                metricEmptyRenders[group.id] = emptyRenders
                if !MenuBarSpacingSupport.keepsMetricStatusItem(
                    hasRenderedTitle: false,
                    itemExists: metricStatusItems[group.id] != nil,
                    consecutiveEmptyRenders: emptyRenders) {
                    removeMetricStatusItem(for: group.id)
                }
                continue
            }
            metricEmptyRenders[group.id] = nil

            metricStatusItemFocus[group.id] = group.focusMetric
            let existing = metricStatusItems[group.id]
            let item = existing ?? installMetricStatusItem(for: group)
            item.length = NSStatusItem.variableLength
            guard let button = item.button else { continue }
            // A new item draws its first title for its own button's
            // appearance, not the main item's.
            if existing == nil {
                itemSettings.appearanceName = button.effectiveAppearance.name.rawValue
                rendered = MenuBarRenderer.render(for: snapshot, metrics: group.metrics, settings: itemSettings)
            }

            if MenuBarSpacingSupport.needsTitleWrite(key: rendered.key,
                                                     lastWrittenKey: metricTitleKeys[group.id],
                                                     currentTitleLength: button.attributedTitle.length) {
                let full = NSMutableAttributedString(attributedString: rendered.string)
                let font = MenuBarRenderer.statusFont()
                full.addAttribute(.font,
                                  value: font,
                                  range: NSRange(location: 0, length: full.length))
                button.font = font
                button.attributedTitle = full
                metricTitleKeys[group.id] = rendered.key
            }
            if button.accessibilityLabel() != rendered.spoken { button.setAccessibilityLabel(rendered.spoken) }
            // Empty rather than nil, so the title dims with the menu bar on
            // an inactive display like every other item.
            if button.image !== Self.emptyStatusImage { button.image = Self.emptyStatusImage }
            if button.imagePosition != .noImage { button.imagePosition = .noImage }
            if button.toolTip != group.title { button.toolTip = group.title }
        }
    }

    /// Usage and temperature share one item exactly when the renderer would
    /// draw them in one block (`MenuBarRenderSettings.combinesTemperature`),
    /// so the item ids, which are also their saved positions, follow one rule.
    private func metricStatusGroups(for metrics: [MenuBarMetric], strings: Strings) -> [MetricStatusGroup] {
        let settings = MenuBarRenderSettings.current(appearance: statusItem?.button?.effectiveAppearance)
        let enabled = Set(metrics)
        var emittedIDs = Set<String>()
        var groups: [MetricStatusGroup] = []

        func appendComponentGroup(id: String,
                                  primary: MenuBarMetric,
                                  temperature: MenuBarMetric,
                                  primaryTitle: String) {
            guard emittedIDs.insert(id).inserted else { return }
            var groupedMetrics: [MenuBarMetric] = []
            if enabled.contains(primary) { groupedMetrics.append(primary) }
            if enabled.contains(temperature) { groupedMetrics.append(temperature) }
            guard let focusMetric = groupedMetrics.first else { return }
            let title = groupedMetrics.count > 1 ? primaryTitle : focusMetric.title(strings)
            groups.append(MetricStatusGroup(id: id,
                                            metrics: groupedMetrics,
                                            focusMetric: focusMetric,
                                            title: title))
        }

        func appendSingle(_ metric: MenuBarMetric) {
            let id = metric.rawValue
            guard emittedIDs.insert(id).inserted else { return }
            groups.append(MetricStatusGroup(id: id, metrics: [metric], focusMetric: metric,
                                            title: metric.title(strings)))
        }

        for metric in metrics {
            switch metric {
            case .cpu, .cpuTemperature:
                guard settings.combinesTemperature(of: .cpu, enabled: enabled) else { appendSingle(metric); continue }
                // Only .cpu and .cpuTemperature combine into the paired group.
                appendComponentGroup(id: "cpu",
                                     primary: .cpu,
                                     temperature: .cpuTemperature,
                                     primaryTitle: strings.monitorShowCPU)
            case .gpu, .gpuTemperature:
                guard settings.combinesTemperature(of: .gpu, enabled: enabled) else { appendSingle(metric); continue }
                appendComponentGroup(id: "gpu",
                                     primary: .gpu,
                                     temperature: .gpuTemperature,
                                     primaryTitle: strings.monitorShowGPU)
            case .battery, .batteryTemperature:
                guard settings.combinesTemperature(of: .battery, enabled: enabled) else { appendSingle(metric); continue }
                appendComponentGroup(id: "battery",
                                     primary: .battery,
                                     temperature: .batteryTemperature,
                                     primaryTitle: strings.batteryLabel)
            case .cpuPower, .cpuFrequency, .cpuTempPower,
                 .gpuPower, .gpuTempPower,
                 .memory, .network, .diskUsage, .diskActivity, .batteryTime, .peripheralBattery, .power,
                 .connectedDevices, .boardPump, .boardVRM, .boardChipset:
                // Co-family metrics (power, frequency, temp+power)
                // must be emitted as their own individual MetricStatusGroup rather
                // than being silently swallowed by the component pairing logic.
                appendSingle(metric)
            }
        }

        return groups
    }

    private func installMetricStatusItem(for group: MetricStatusGroup) -> NSStatusItem {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.autosaveName = "\(Self.metricAutosavePrefix).\(group.id)"
        item.behavior = []
        // A metric item (re)installed while Gaming Mode forces the bar hidden
        // must not surface mid-mode; the regular refresh only touches titles.
        item.isVisible = !forceHidden
        if let button = item.button {
            button.font = MenuBarRenderer.statusFont()
            button.alignment = .left
            button.cell?.lineBreakMode = .byClipping
            button.cell?.usesSingleLineMode = true
            button.target = self
            button.action = #selector(metricClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.identifier = NSUserInterfaceItemIdentifier("\(Self.metricAutosavePrefix).\(group.id)")
            metricAppearanceObservations[group.id] = button.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
                DispatchQueue.main.async { self?.refresh() }
            }
        }
        metricStatusItems[group.id] = item
        metricStatusItemFocus[group.id] = group.focusMetric
        metricTitleKeys[group.id] = nil
        return item
    }

    @objc private func metricClicked(_ sender: NSStatusBarButton) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            if let item = metricStatusItems.values.first(where: { $0.button == sender }) {
                onRightClick?(item)
            } else {
                onRightClick?(statusItem)
            }
            return
        }
        guard let metric = focusMetric(from: sender) else {
            onLeftClick?()
            return
        }
        onMetricClick?(metric, sender)
    }

    private func focusMetric(from button: NSStatusBarButton) -> MenuBarMetric? {
        let prefix = "\(Self.metricAutosavePrefix)."
        guard let identifier = button.identifier?.rawValue,
              identifier.hasPrefix(prefix) else { return nil }
        return metricStatusItemFocus[String(identifier.dropFirst(prefix.count))]
    }

    private func removeMetricStatusItems(except wanted: Set<String>) {
        let staleMetrics = metricStatusItems.keys.filter { !wanted.contains($0) }
        for id in staleMetrics {
            removeMetricStatusItem(for: id)
        }
    }

    private func removeMetricStatusItem(for id: String) {
        metricStatusItemFocus.removeValue(forKey: id)
        metricEmptyRenders.removeValue(forKey: id)
        metricTitleKeys.removeValue(forKey: id)
        metricAppearanceObservations.removeValue(forKey: id)?.invalidate()
        guard let item = metricStatusItems.removeValue(forKey: id) else { return }
        NSStatusBar.system.removeStatusItem(item)
    }

    // MARK: - Clipboard preview

    /// Shows the latest copy as its own menu bar item. The item stays alive
    /// (hidden) while there is nothing to show, because macOS does not
    /// reliably restore a dragged position for an item recreated later.
    private func syncClipboardPreviewItem() {
        let defaults = UserDefaults.standard
        // Checked before touching ClipboardHistoryService.shared, which this
        // runs past on every settings change, clipboard related or not.
        guard AppFeature.clipboardHistory.isAvailable,
              defaults.bool(forKey: DefaultsKey.clipboardHistoryEnabled),
              defaults.bool(forKey: DefaultsKey.clipboardHistoryMenuBarPreview)
        else {
            removeClipboardPreviewStatusItem()
            return
        }
        let history = ClipboardHistoryService.shared
        guard history.isRunning else {
            removeClipboardPreviewStatusItem()
            return
        }
        // No fallback to the history: nil means the pasteboard was really
        // cleared (auto clear included) or the copy was deliberately skipped.
        let entry = history.latestPasteboardEntry
        let maxCharacters = Defaults.sanitizedClipboardMenuBarPreviewLength(
            defaults.integer(forKey: DefaultsKey.clipboardHistoryMenuBarPreviewLength))
        let text = entry?.menuBarText(maxCharacters: maxCharacters) ?? ""

        let item = clipboardPreviewStatusItem ?? installClipboardPreviewStatusItem()
        if item.length != NSStatusItem.variableLength { item.length = NSStatusItem.variableLength }
        if item.isVisible != (entry != nil) { item.isVisible = entry != nil }
        guard let button = item.button else { return }
        // A non-nil empty image so the title dims on an inactive display the
        // same way the metric items do.
        if button.image !== Self.emptyStatusImage { button.image = Self.emptyStatusImage }
        if button.imagePosition != .noImage { button.imagePosition = .noImage }
        let font = MenuBarRenderer.statusFont()
        if button.font?.isEqual(font) != true { button.font = font }
        if button.title != text { button.title = text }
        // Bounded separately: a batch of files or a page of prose must not
        // become an unbounded tooltip.
        let tooltip = entry?.menuBarText(maxCharacters: ClipboardHistoryEditing.tooltipCharacters) ?? ""
        if button.toolTip != tooltip { button.toolTip = tooltip }
    }

    private func installClipboardPreviewStatusItem() -> NSStatusItem {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.autosaveName = Self.clipboardPreviewAutosaveName
        item.behavior = []
        // Registered before it is shown: showing it writes and announces its
        // remembered position while this call is still on the stack.
        clipboardPreviewStatusItem = item
        item.isVisible = true
        if let button = item.button {
            button.font = MenuBarRenderer.statusFont()
            button.alignment = .left
            button.cell?.lineBreakMode = .byClipping
            button.cell?.usesSingleLineMode = true
            button.target = self
            button.action = #selector(clipboardPreviewClicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        return item
    }

    @objc private func clipboardPreviewClicked() {
        if NSApp.currentEvent?.type == .rightMouseUp, let item = clipboardPreviewStatusItem {
            onRightClick?(item)
            return
        }
        onClipboardPreviewClick?()
    }

    private func removeClipboardPreviewStatusItem() {
        guard let item = clipboardPreviewStatusItem else { return }
        clipboardPreviewStatusItem = nil
        NSStatusBar.system.removeStatusItem(item)
    }
}

/// Tosh's face in one ink, bundled as a template image so the idle state adapts
/// to light and dark menu bars. Active states can use real colors for attention.
enum BlackHoleGlyph {
    /// Logical size of the glyph in the menu bar, in points.
    static let pointSize = NSSize(width: 20, height: 16)

    /// The system symbols keep this height: at the face's they would look
    /// larger than the system's own icons beside them.
    private static let symbolHeight: CGFloat = 14

    /// Both scale representations go into one NSImage — loading the 1x file
    /// alone would render blurry on Retina menu bars.
    private static let base: NSImage? = {
        let image = NSImage(size: pointSize)
        for resource in ["MenuBarIcon", "MenuBarIcon@2x"] {
            guard let url = Bundle.main.url(forResource: resource, withExtension: "png"),
                  let data = try? Data(contentsOf: url),
                  let rep = NSBitmapImageRep(data: data)
            else { continue }
            rep.size = pointSize
            image.addRepresentation(rep)
        }
        guard !image.representations.isEmpty else { return nil }
        image.isTemplate = true
        return image
    }()

    static func image(active: Bool) -> NSImage? {
        let tint = KeepAwakeIconTint.current
        guard active else { return mark() ?? fallback(active: false) }
        return activeImage(style: .current, tint: tint)
    }

    static func activeImage(style: KeepAwakeActiveIcon,
                            tint: KeepAwakeIconTint = .orange) -> NSImage? {
        let source: NSImage?
        if let symbolName = style.systemSymbolName {
            source = fixedSizeSymbol(named: symbolName)
        } else {
            source = mark()
        }
        guard let source else { return fallback(active: tint != .none) }
        guard let color = color(for: tint) else {
            source.isTemplate = true
            return source
        }
        return tintedImage(source, color: color) ?? fallback(active: true)
    }

    /// The symbol named in the menu bar settings, empty for the mark.
    static var chosenSymbolName: String {
        Defaults.sanitizedMenuBarIconSymbol(
            UserDefaults.standard.string(forKey: DefaultsKey.menuBarIconSymbol))
    }

    /// What every state starts from: the chosen symbol, or the bundled mark
    /// when none is chosen or this Mac has no symbol by that name.
    static func mark(symbolName: String = BlackHoleGlyph.chosenSymbolName) -> NSImage? {
        customMark(named: symbolName) ?? base
    }

    /// A system symbol on the canvas the active symbols use, or nil when
    /// this Mac has no symbol by that name: a typo, or a name from a newer
    /// macOS that came with a settings backup.
    static func customMark(named name: String) -> NSImage? {
        guard !name.isEmpty else { return nil }
        return fixedSizeSymbol(named: name)
    }

    /// System symbols have different natural widths. Center them inside the
    /// same canvas as the app glyph so activation never shifts nearby items.
    private static func fixedSizeSymbol(named name: String) -> NSImage? {
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .semibold)),
              symbol.size.width > 0,
              symbol.size.height > 0 else { return nil }
        let available = NSSize(width: pointSize.width - 2, height: symbolHeight)
        let scale = min(available.width / symbol.size.width,
                        available.height / symbol.size.height)
        let drawSize = NSSize(width: symbol.size.width * scale,
                              height: symbol.size.height * scale)
        let image = NSImage(size: pointSize, flipped: false) { rect in
            let target = NSRect(x: rect.midX - drawSize.width / 2,
                                y: rect.midY - drawSize.height / 2,
                                width: drawSize.width,
                                height: drawSize.height)
            symbol.draw(in: target, from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
        image.isTemplate = true
        return image
    }

    /// A blue, full-strength glyph used to flag an available update. Non-template
    /// (a real color), drawn by masking blue into the glyph's shape.
    static func attentionImage() -> NSImage? {
        guard let glyph = mark() else { return fallback(active: true) }
        return tintedImage(glyph, color: .systemBlue) ?? fallback(active: true)
    }

    /// The given state image with a red slashed microphone beside it, shown
    /// while the mute indicator option is on and Mic Mute is active. The badge
    /// is a real color, so the composite can't stay a template image; the
    /// drawing handler runs against the destination appearance, which keeps a
    /// template underlying glyph legible on both light and dark menu bars.
    static func micMutedImage(over underlying: NSImage?) -> NSImage? {
        guard let underlying else { return nil }
        guard let badge = NSImage(systemSymbolName: "mic.slash.fill",
                                  accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold)) else { return nil }
        let gap: CGFloat = 2
        let badgeSize = badge.size
        let height = max(underlying.size.height, badgeSize.height)
        let size = NSSize(width: underlying.size.width + gap + badgeSize.width, height: height)
        let composed = NSImage(size: size, flipped: false) { _ in
            let glyphRect = NSRect(x: 0, y: (height - underlying.size.height) / 2,
                                   width: underlying.size.width, height: underlying.size.height)
            underlying.draw(in: glyphRect, from: .zero, operation: .sourceOver, fraction: 1)
            if underlying.isTemplate {
                // Template pixels carry no usable color of their own.
                NSColor.labelColor.setFill()
                glyphRect.fill(using: .sourceAtop)
            }
            let badgeRect = NSRect(x: underlying.size.width + gap,
                                   y: (height - badgeSize.height) / 2,
                                   width: badgeSize.width, height: badgeSize.height)
            badge.draw(in: badgeRect, from: .zero, operation: .sourceOver, fraction: 1)
            NSColor.systemRed.setFill()
            badgeRect.fill(using: .sourceAtop)
            return true
        }
        composed.isTemplate = false
        return composed
    }

    private static func tintedImage(_ source: NSImage, color: NSColor) -> NSImage? {
        let tinted = NSImage(size: source.size, flipped: false) { rect in
            source.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
            color.setFill()
            rect.fill(using: .sourceAtop)
            return true
        }
        tinted.isTemplate = false
        return tinted
    }

    private static func color(for tint: KeepAwakeIconTint) -> NSColor? {
        switch tint {
        case .orange: return .systemOrange
        case .green: return .systemGreen
        case .blue: return .systemBlue
        case .purple: return .systemPurple
        case .pink: return .systemPink
        case .none: return nil
        }
    }

    /// Keeps a recognizable presence if the bundled asset is ever missing
    /// (e.g. running the bare binary from build/).
    private static func fallback(active: Bool) -> NSImage? {
        if let symbol = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: AppInfo.name)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: active ? .bold : .regular)) {
            symbol.isTemplate = true
            return symbol
        }
        // Guaranteed last resort: draw a filled circle so the button always has a
        // visible, clickable image and can never become a zero-width, invisible item.
        let drawn = NSImage(size: NSSize(width: 14, height: 14), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 2, dy: 2)).fill()
            return true
        }
        drawn.isTemplate = true
        return drawn
    }
}
