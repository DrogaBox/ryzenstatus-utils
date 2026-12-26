// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// Opening and closing.
extension NotchService {
    /// Opening without a page shows what the closed island is already
    /// presenting: a mirrored banner, or an activity unless the user turned
    /// that off. Otherwise the reopening preference decides.
    var reopeningDestination: (module: NotchModule, appPanel: Bool, sections: Bool) {
        if !expanded {
            let opensActivity = UserDefaults.standard.object(forKey: DefaultsKey.notchOpensActivity) as? Bool ?? true
            let activity = notice?.notificationID != nil ? NotchModule.notifications
                : opensActivity ? compactActivity?.module : nil
            if let activity, modules.contains(activity) { return (activity, false, false) }
            if UserDefaults.standard.bool(forKey: DefaultsKey.notchReturnHome) {
                let saved = UserDefaults.standard.string(forKey: DefaultsKey.notchHomeModule) ?? ""
                switch NotchReopeningDestination(rawValue: saved) {
                case .appPanel: return (modules.contains(.controls) ? .controls : modules.first ?? .controls, true, false)
                case .explore: return (selected, false, true)
                case nil:
                    let home = NotchModule(rawValue: saved) ?? .controls
                    return (modules.contains(home) ? home : modules.first ?? .controls, false, false)
                }
            }
        }
        return (selected, false, false)
    }

    var reopeningModule: NotchModule {
        reopeningDestination.module
    }

    /// A compact strip opens its activity's page, as opening the island does:
    /// unless the user turned off opening the visible activity, in which case
    /// the reopening choice decides here too.
    func openActivity(_ module: NotchModule) {
        let opensActivity = UserDefaults.standard.object(forKey: DefaultsKey.notchOpensActivity) as? Bool ?? true
        if opensActivity { open(module) } else { open() }
    }

    /// Opens the Calendar page scrolled to the countdown's event.
    func openCountdownEvent() {
        let calendar = NotchCalendarService.shared
        calendar.revealing = calendar.countdown?.event.id
        openActivity(.calendar)
        // Explore or an app panel opened in the page's place keeps no event
        // for a later visit to Calendar.
        if !expanded || selected != .calendar || showingSections || showingAppPanel { calendar.revealing = nil }
    }

    /// Opens a Teams, Zoom or Google Meet link from the countdown event.
    func joinCountdownMeeting() {
        guard let url = NotchCalendarService.shared.countdown?.event.meetingURL else { return }
        NSWorkspace.shared.open(url)
    }

    /// A floating capsule's Join icon is under the pointer, and the countdown
    /// still has a meeting link to open.
    var calendarStripJoinsOnActivate: Bool {
        calendarJoinHovered && NotchCalendarSupport.showsJoinButton(for: NotchCalendarService.shared.countdown)
    }

    /// The capsule strip reports the pointer resting on its Join icon, or leaving it.
    func hoverCalendarJoin(entered: Bool) {
        if calendarJoinHovered != entered { calendarJoinHovered = entered }
    }

    /// Passing nil for focus navigates an already open island without changing
    /// keyboard ownership or whether a pointer exit dismisses it.
    func open(_ module: NotchModule? = nil, pinned: Bool = false, takeFocus: Bool? = true,
              appPanel: Bool = false, metric: MetricDetailKind? = nil, feedback: Bool = true, sections: Bool = false) {
        guard NotchSupport.isEnabled(), !suspended else { return }
        // The capture controls cover the open page and hold collapsing off, so
        // an island opened now would wait behind them and open by itself once
        // they end. Like a click on the closed island, opening expands them.
        if captureControls != nil { expandCaptureControls(); return }
        if !running || self.panel == nil { syncWithPreferences() }
        else { refreshModules() }
        guard let panel else { return }
        let reopening = reopeningDestination
        let useReopeningSurface = module == nil && !expanded && !appPanel && !sections && metric == nil
        let destination = module.flatMap { modules.contains($0) ? $0 : nil } ?? reopening.module
        let appPanel = appPanel || (useReopeningSurface && reopening.appPanel)
        let sections = sections || (useReopeningSurface && reopening.sections)
        if useReopeningSurface && reopening.appPanel {
            Task { @MainActor in MenuPanelFocus.shared.showNormalPanel() }
        }
        if useReopeningSurface && reopening.sections {
            sectionQuery = ""
            sectionRow = 0
            highlightedSection = destination
        }
        let metric = metric.flatMap { metricIsAvailable($0) ? $0 : nil }
        let closesCommandBar = showingCommandBar
        let changesPresentation = !expanded || selected != destination || closesCommandBar
            || showingAppPanel != appPanel || selectedMetric != metric || showingSections != sections
        if changesPresentation, destination == .tools, !appPanel, !sections, metric == nil {
            QuickLauncherService.shared.prepareForPresentation()
        }
        Task { @MainActor in (NSApp.delegate as? AppDelegate)?.closePopover(preservingNotch: true) }
        if !expanded, modules.contains(.clipboard) { ClipboardHistoryService.shared.rememberPasteTarget() }
        panel.acceptsKeyFocus = true
        hoverState.open()
        hoverWork?.cancel()
        // Entering a detail decides what lies behind it; switching details or
        // passing through the gallery keeps that answer.
        if !expanded {
            detailHasPage = false
            showsKeyboardFocus = false
        }
        else if appPanel || metric != nil, !showingAppPanel, selectedMetric == nil { detailHasPage = true }
        // Following the closed island ends the moment it opens, before a page
        // or a capture preview under the pointer can be told the pointer left.
        // An open page is followed again only from an exit report.
        if !expanded { removeHoverExitMonitors() }
        let mascotFrom = mascotBridgeStart(opening: true)
        // Read before the strip gives way to the page.
        let coverStart = coverFlightStart(destination: destination, appPanel: appPanel, sections: sections, metric: metric)
        mutatePresentation(transitionContent: !changesPresentation ? .none : !expanded ? .reveal
                               : pageSlide(to: destination, appPanel: appPanel, metric: metric, sections: sections)) {
            showingCommandBar = false
            showingAppPanel = appPanel
            showingSections = sections
            if selected != destination { selected = destination }
            if pinned { self.pinned = true }
            selectedMetric = metric
            peeking = false
            if let takeFocus { openedByHover = !takeFocus }
            expanded = true
            // The open island covers a mirrored banner, and the inbox keeps
            // the message; a held one must not reappear after collapsing.
            if notice?.notificationID != nil { noticeWork?.cancel(); noticeWork = nil; notice = nil; noticeExpanded = false }
        }
        if let mascotFrom { bridgeMascot(from: mascotFrom, opening: true) }
        if let coverStart { flyCover(from: coverStart) }
        inside = windowHost?.containsHover(NSEvent.mouseLocation) == true
        installEventMonitors()
        syncVisibleConsumers()
        if takeFocus == true { panel.makeKey() }
        if feedback, changesPresentation { provideHapticFeedback() }
        if closesCommandBar { commandBarDidClose() }
        // Choosing the camera page by a click, a key or the sections is the
        // request for the mirror; opening under the pointer, or swiping to the
        // page, still waits.
        if changesPresentation, takeFocus == true, destination == .camera, !appPanel, !sections, metric == nil {
            CameraPreviewService.shared.showEmbedded()
        }
    }

    func collapse() {
        guard captureControls == nil, !heldDrag else { return }
        mascotPocketCardShown = false
        endCoverFlight()
        // Closed on purpose, by Escape or the notch: a send that never
        // reported back must not keep the next opening from closing on a click.
        ShelfSharePresenter.forgetSending()
        let closeCapture = detachCaptureIfClosingOnCollapse()
        let closesCommandBar = showingCommandBar
        hoverState.close(pointerInside: windowHost?.containsHover(NSEvent.mouseLocation) == true)
        pinned = false
        clipboardPinnedOnly = false
        hoverWork?.cancel(); hoverWork = nil
        if noticeExpanded { noticeWork?.cancel(); noticeWork = nil }
        let mascotFrom = mascotBridgeStart(opening: false)
        // The keyboard goes first: AppKit lays the window out again as it stops
        // being the key one, which cut a closing motion that had just begun.
        panel?.acceptsKeyFocus = false
        resignPanelKey()
        mutatePresentation(transitionContent: expanded || peeking || noticeExpanded ? .dismiss : .none) {
            if noticeExpanded { notice = nil; noticeExpanded = false }
            expanded = false
            openedByHover = false
            peeking = false
            selectedMetric = nil
            showingAppPanel = false
            showingSections = false
            showingCommandBar = false
            sectionQuery = ""
            highlightedSection = nil
            sectionRow = 0
        }
        if let mascotFrom { bridgeMascot(from: mascotFrom, opening: false) }
        if closesCommandBar { commandBarDidClose() }
        removeEventMonitors()
        syncVisibleConsumers()
        closeCapture?()
    }

    func toggle() { expanded ? collapse() : open() }

    /// The island stays on screen, so only a manual resign takes its keyboard.
    /// While RyzenStatus stays the active app (its Settings window is open, for
    /// example), that clears just the panel's own flag: AppKit keeps the island
    /// as its key window, typing still lands there, and a later makeKey()
    /// changes nothing, so a reopened Scratchpad gets no caret. The keyboard
    /// goes back to the app's frontmost regular window on this Space, as
    /// closing a window does.
    func resignPanelKey() {
        guard let panel else { return }
        panel.resignKey()
        guard NSApp.keyWindow === panel,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier,
              let next = NSApp.orderedWindows.first(where: {
                  $0 !== panel && $0.isVisible && $0.isOnActiveSpace && $0.canBecomeMain
              })
        else { return }
        next.makeKey()
    }

    func setMusicDetailsVisible(_ visible: Bool) {
        guard visible != musicDetailVisible else { return }
        mutatePresentation { musicDetailVisible = visible }
    }

    /// A level reading below the page takes a row of its own, and the island
    /// grows by it while the reading shows.
    func setLevelRowVisible(_ visible: Bool) {
        guard visible != levelRowVisible else { return }
        mutatePresentation { levelRowVisible = visible }
    }

    /// The Pomodoro's readouts add a row to the timer's page, so choosing a
    /// mode can change the open island's height. The new mode fades in as a
    /// new page does while the island springs to its size. Left to the
    /// preference sync, the open island jumped there a moment later.
    func selectTimerMode(_ mode: NotchTimerMode) {
        guard mode != NotchTimerSupport.savedMode() else { return }
        UserDefaults.standard.set(mode.rawValue, forKey: DefaultsKey.notchTimerMode)
        refreshPresentation(transitionContent: .replace)
    }

    @discardableResult
    func showClipboard(toggle: Bool = false) -> Bool {
        guard acceptsUserInteraction, NotchSupport.routesClipboardWindow() else { return false }
        if toggle, expanded, selected == .clipboard, !showingAppPanel, !showingSections, !showingCommandBar { collapse() }
        else { open(.clipboard) }
        return true
    }
}
