// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// The room the menu bar leaves, and the menu bar items that end up under the island.
extension NotchService {
    private func stopMenuSpaceTimer() {
        menuSpaceTimer?.invalidate()
        menuSpaceTimer = nil
        menuSpaceGeneration += 1
    }

    func stopStatusItemOverlapMonitoring() {
        statusItemOverlapTimer?.invalidate()
        statusItemOverlapTimer = nil
        // Monitoring can stop while the island is aside for an item — entering
        // full screen, for example. The flag has to stop with it, or a hover
        // opening stays refused with no timer left to clear it.
        resetStatusItemOverlap()
        syncStatusItemPointerMonitoring()
    }

    func stopMenuSpaceMonitoring() {
        stopMenuSpaceTimer()
        stopStatusItemOverlapMonitoring()
    }

    /// Displays that share Spaces show the menu bar on the main one only.
    private var displayHasMenuBar: Bool {
        NSScreen.screensHaveSeparateSpaces || NSScreen.withMenuBar?.frame == geometry.screen
    }

    func syncMenuSpaceMonitoring() {
        syncHostedStatusMonitoring()
        guard running, !suspended, !hiddenInFullscreen else { stopMenuSpaceMonitoring(); return }
        // An island floating below the bar never meets its menus, so it is
        // treated like a display without a menu bar.
        let hasBar = displayHasMenuBar && !geometry.floatsBelowMenuBar
        if hasBar, restingMenuSpaceFrame != nil, !hiddenUntilHover, inside || statusItemOverlap {
            startStatusItemOverlapMonitoring()
        } else if !hasBar || restingMenuSpaceFrame == nil || hiddenUntilHover {
            clearStatusItemOverlap()
            stopStatusItemOverlapMonitoring()
        }
        // The cover preference leaves an idle simulated island visible even
        // when AX is slow or unavailable. Only an actual status item under
        // the pointer moves it aside.
        if NotchSupport.coversMenus() || !hasBar {
            stopMenuSpaceTimer()
            applyMenuSpace(NotchMenuBarLayout.sideRoom(screen: geometry.screen, cameraWidth: geometry.cameraWidth,
                                                       barHeight: geometry.menuBarHeight, occupied: []))
            return
        }
        let wanted = (!hiddenUntilHover || NotchSupport.hiddenShowsActivity()) && !expanded && captureControls == nil
            && (idleContent != .none || compactActivity != nil || !geometry.isNotched || mascotWantsRoom)
        guard wanted else { stopMenuSpaceTimer(); return }
        guard AXIsProcessTrusted() else {
            stopMenuSpaceTimer()
            applyMenuSpace(nil)
            return
        }
        guard menuSpaceTimer == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.readMenuSpace() }
        timer.tolerance = 0.2
        menuSpaceTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        readMenuSpace()
    }

    func invalidateMenuSpace() {
        menuSpaceGeneration += 1
        // Keep a settled layout during a brief remeasurement; a slow read withdraws the old clearance.
        readMenuSpace()
    }

    func screenParametersDidChange() {
        screenEdgePress = nil
        guard running, !suspended else { return }
        screenRefreshWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.screenRefreshWork = nil
            guard self.running, !self.suspended else { return }
            self.invalidateMenuSpace()
            self.syncWithPreferences()
        }
        screenRefreshWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
    }

    func readMenuSpace() {
        // The displayed menus belong to the menu bar's owner, which is not the
        // frontmost application while an accessory app such as a launcher has
        // focus; that app's own menu geometry was never laid out. When our own
        // Settings has focus, the menu owner can briefly be nil.
        guard menuSpaceTimer != nil, !menuSpaceReading else { return }
        guard let pid = NSWorkspace.shared.menuBarOwningApplication?.processIdentifier
            ?? (NSApp.isActive ? getpid() : nil) else { applyMenuSpace(nil); return }
        menuSpaceReading = true
        let generation = menuSpaceGeneration
        let geometry = geometry
        let primaryTop = NSScreen.screens.first?.frame.maxY ?? geometry.screen.maxY
        let window = panel?.windowNumber ?? -1
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.menuSpaceTimer != nil, self.menuSpaceReading, self.menuSpaceGeneration == generation else { return }
            self.applyMenuSpace(nil)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.30, execute: timeout)
        menuSpaceQueue.async { [weak self] in
            let room = NotchMenuBarSpace.measure(pid: pid, geometry: geometry,
                                                primaryTop: primaryTop, ownWindow: window)
            DispatchQueue.main.async {
                timeout.cancel()
                guard let self else { return }
                self.menuSpaceReading = false
                guard self.menuSpaceTimer != nil else { return }
                guard self.menuSpaceGeneration == generation,
                      (NSWorkspace.shared.menuBarOwningApplication?.processIdentifier
                        ?? (NSApp.isActive ? getpid() : nil)) == pid else {
                    self.readMenuSpace(); return
                }
                self.applyMenuSpace(room)
            }
        }
    }

    func applyMenuSpace(_ room: CGFloat?) {
        menuSpaceRoom = room
        applyEffectiveMenuSpace(statusItemOverlap ? nil : room)
    }

    private func applyEffectiveMenuSpace(_ room: CGFloat?) {
        guard geometry.compactSideRoom != room else { return }
        let previousSize = surfaceSize
        let grows = (room ?? 0) > (geometry.compactSideRoom ?? 0)
        geometry.compactSideRoom = room
        // Losing a safe center must also hide an unchanged bare cutout.
        if previousSize != surfaceSize || panel?.isVisible != true || room == nil {
            refreshPresentation(animated: grows)
        } else { syncScreenEdgeClicks() }
    }


    /// The island's clickable footprint while it rests, or nil when it is
    /// open, peeking, or showing something that must not be yanked away.
    var restingMenuSpaceFrame: CGRect? {
        guard !expanded, !peeking, !showsCompactActivityPicker, notice == nil,
              captureControls == nil, !dragPlaceholder, !fullscreenCompact,
              compactActivity == nil else { return nil }
        // Measure the surface the island is presenting, not the window that
        // carries it: during a transition the window still spans the size it
        // is leaving, and latching that frame would keep the footprint marked
        // as covered long after the item has gone.
        let size = surfaceSize
        guard size.width > 0, size.height > 0 else { return nil }
        return geometry.frame(for: size)
    }

    /// Modern macOS hosts status items behind one menu-bar window. Sampling
    /// just that AX host also gives every passive copy its display's slots.
    func syncHostedStatusMonitoring() {
        guard #available(macOS 27, *), running, !suspended, AXIsProcessTrusted(), compactActivity == nil,
              (restingMenuSpaceFrame != nil && !hiddenInFullscreen && !hiddenUntilHover && displayHasMenuBar)
                || showsOnAllDisplays && !NotchSupport.hidesUntilHover() else {
            let hadFrames = !hostedStatusFrames.isEmpty
            stopHostedStatusMonitoring()
            if hadFrames {
                updateStatusItemOverlap()
                syncRestingMousePolicy()
                syncMirrors()
            }
            return
        }
        // The same slots can cover a different footprint after closing a
        // notice, restoring wings or moving the live island to a mirror.
        if !hostedStatusFrames.isEmpty { updateStatusItemOverlap() }
        guard hostedStatusTimer == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.readHostedStatusItems() }
        timer.tolerance = 0.25
        hostedStatusTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        readHostedStatusItems()
    }

    func stopHostedStatusMonitoring() {
        if let timer = hostedStatusTimer {
            timer.invalidate()
            hostedStatusTimer = nil
            hostedStatusGeneration += 1
        }
        lastHostedStatusRead = -.infinity
        hostedStatusFrames.removeAll()
    }

    private var hostedMenuBars: [CGDirectDisplayID: CGRect] {
        var bars: [CGDirectDisplayID: CGRect] = [:]
        for screen in NSScreen.screens where screen.notchDisplayID == displayID || showsOnAllDisplays {
            guard NSScreen.screensHaveSeparateSpaces || NSScreen.withMenuBar == screen else { continue }
            let frame = screen.frame
            let height = menuBarMeasurements.height(displayID: screen.notchDisplayID, frame: frame,
                visibleTop: screen.visibleFrame.maxY, scale: screen.backingScaleFactor, statusBarThickness: NSStatusBar.system.thickness)
            bars[screen.notchDisplayID] = CGRect(x: frame.minX, y: frame.maxY - height, width: frame.width, height: height)
        }
        return bars
    }

    private func readHostedStatusItems() {
        guard hostedStatusTimer != nil, !readingHostedStatusItems else { return }
        guard AXIsProcessTrusted() else { syncHostedStatusMonitoring(); return }
        let bars = hostedMenuBars
        guard !bars.isEmpty, let primaryTop = NSScreen.screens.first?.frame.maxY else { applyHostedStatusItems([:]); return }
        // The pointer approaching any menu bar, including a copy's display,
        // can need a fresh slot now. Away from the menus, keep the host quiet.
        let nearMenus = bars.values.contains { $0.insetBy(dx: 0, dy: -8).contains(NSEvent.mouseLocation) }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastHostedStatusRead >= (nearMenus ? 0.25 : 5) else { return }
        lastHostedStatusRead = now
        let generation = hostedStatusGeneration
        readingHostedStatusItems = true
        menuSpaceQueue.async { [weak self] in
            let frames = NotchMenuBarSpace.hostedStatusItems(bars: bars, primaryTop: primaryTop)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.readingHostedStatusItems = false
                guard self.hostedStatusTimer != nil, self.hostedStatusGeneration == generation,
                      self.hostedMenuBars == bars else { return }
                self.applyHostedStatusItems(frames)
            }
        }
    }

    private func applyHostedStatusItems(_ frames: [CGDirectDisplayID: [CGRect]]) {
        guard hostedStatusFrames != frames else { return }
        hostedStatusFrames = frames
        updateStatusItemOverlap()
        syncRestingMousePolicy()
        syncMirrors()
    }

    func hostedStatusItemOverlaps(_ frame: CGRect, geometry: NotchGeometry, displayID: CGDirectDisplayID) -> Bool {
        NotchMenuBarLayout.statusItemOverlaps(frame, statusItems: hostedStatusFrames[displayID] ?? [],
                                              cutout: geometry.restingCutout)
    }

    func restingStatusItemCovers(_ point: CGPoint, on displayID: CGDirectDisplayID) -> Bool {
        guard hostedStatusFrames[displayID]?.contains(where: { $0.contains(point) }) == true,
              let screen = NSScreen.screens.first(where: { $0.notchDisplayID == displayID }) else { return false }
        return baseGeometry(for: screen).physicalCamera?.contains(point) != true
    }

    func startStatusItemOverlapMonitoring() {
        // The pointer has reached the island: from here its moves decide
        // whether an item under the island needs its place.
        defer { syncStatusItemPointerMonitoring() }
        // Only a resting island has a footprint to protect. While it is open,
        // peeking, or showing a notice there is nothing to compare, and a
        // timer started there would never see a frame to clear itself with.
        guard statusItemOverlapTimer == nil, let frame = restingMenuSpaceFrame,
              checkedStatusItemFrame != frame else { return }
        checkedStatusItemFrame = frame
        readHostedStatusItems()
        // Sample once on arrival. Only a confirmed CG item needs further
        // checks, to follow it while the menu manager moves it about.
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.readStatusItemOverlap()
        }
        timer.tolerance = 0.1
        statusItemOverlapTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        readStatusItemOverlap()
    }

    private func readStatusItemOverlap() {
        guard statusItemOverlapTimer != nil else { return }
        guard let live = restingMenuSpaceFrame, displayHasMenuBar, !hiddenUntilHover, !hiddenInFullscreen else {
            clearStatusItemOverlap()
            stopStatusItemOverlapMonitoring()
            return
        }
        if let screen = statusItemOverlapScreen, screen != geometry.screen { resetStatusItemOverlap() }
        cgStatusItems = NotchMenuBarSpace.coveringStatusItems(
            statusItemOverlapHold ?? live, screen: geometry.screen, barHeight: geometry.menuBarHeight,
            primaryTop: NSScreen.screens.first?.frame.maxY ?? geometry.screen.maxY,
            ownWindow: panel?.windowNumber ?? -1, physicalCamera: geometry.physicalCamera,
            cutout: geometry.restingCutout) ?? []
        updateStatusItemOverlap()
        // With the pointer away an item under the island changes nothing, and
        // a bar that stays full would keep this timer running for good.
        if !inside, !statusItemOverlap {
            stopStatusItemOverlapMonitoring()
        } else if cgStatusItems.isEmpty {
            statusItemOverlapTimer?.invalidate()
            statusItemOverlapTimer = nil
        }
    }

    /// The status items lying under `frame`, the island's resting footprint:
    /// the host's slots on modern systems, and the windows the CG check found.
    func statusItemsCovering(_ frame: CGRect) -> [CGRect] {
        let hosted = displayID.flatMap { hostedStatusFrames[$0] } ?? []
        return NotchMenuBarLayout.coveringStatusItems(frame, statusItems: hosted + cgStatusItems,
                                                      cutout: geometry.restingCutout)
    }

    func updateStatusItemOverlap() {
        defer { syncStatusItemPointerMonitoring() }
        guard let live = restingMenuSpaceFrame, displayHasMenuBar, !hiddenInFullscreen, !hiddenUntilHover else {
            clearStatusItemOverlap()
            return
        }
        let frame = statusItemOverlapHold ?? live
        // An item under the island takes its place only while the pointer is
        // on it. With the pointer elsewhere the island rests as it is set to,
        // over the menus or in the room they leave.
        let overlapping = NotchMenuBarLayout.yieldsToStatusItem(
            pointer: NSEvent.mouseLocation, footprint: frame, covering: statusItemsCovering(frame),
            cutout: geometry.restingCutout, yielding: statusItemOverlap, pressed: NSEvent.pressedMouseButtons != 0,
            screenTop: geometry.screen.maxY)
        if overlapping, statusItemOverlapHold == nil {
            statusItemOverlapHold = frame
            statusItemOverlapScreen = geometry.screen
        } else if !overlapping {
            statusItemOverlapHold = nil
            statusItemOverlapScreen = nil
        }
        setStatusItemOverlap(overlapping)
    }

    private func syncStatusItemPointerMonitoring() {
        // The flags first: a hidden island hears every move on screen, and
        // its footprint is not worth working out for each one.
        let followingItem = statusItemOverlap || awaitingStatusItemMove
        guard running, !suspended, followingItem || inside,
              let frame = statusItemOverlapHold ?? restingMenuSpaceFrame,
              followingItem || !statusItemsCovering(frame).isEmpty else {
            removeStatusItemPointerMonitors()
            return
        }
        guard statusItemPointerMonitors.isEmpty else { return }
        // A drag can end without another move or any change to the host's slots.
        let events: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .leftMouseUp, .rightMouseUp, .otherMouseUp]
        let handle: (NSEvent) -> Void = { [weak self] event in
            guard let self else { return }
            if event.type == .mouseMoved || event.type == .leftMouseDragged {
                self.statusItemPointerMoved()
            } else if self.statusItemOverlap {
                // A release can finish an exit, but it isn't a new hover.
                let pendingHover = self.hoverWork
                self.updateStatusItemOverlap()
                guard !self.statusItemOverlap, !self.watchesHiddenHover else { return }
                if self.windowHost?.containsHover(NSEvent.mouseLocation) != true {
                    if self.inside { self.hover(false) }
                } else if self.displayHasMenuBar, self.restingMenuSpaceFrame != nil {
                    // A quick drag can end on a returning wing before the
                    // opening scheduled on entry has reached its deadline.
                    if let pendingHover, self.hoverWork === pendingHover {
                        pendingHover.cancel()
                        self.hoverWork = nil
                    }
                    // An exit during the drag may already have stopped both monitors.
                    self.awaitingStatusItemMove = true
                    self.syncStatusItemPointerMonitoring()
                }
            }
        }
        if let token = NSEvent.addGlobalMonitorForEvents(matching: events, handler: handle) {
            statusItemPointerMonitors.append(token)
        }
        if let token = NSEvent.addLocalMonitorForEvents(matching: events, handler: { event in
            handle(event)
            return event
        }) { statusItemPointerMonitors.append(token) }
    }

    func removeStatusItemPointerMonitors() {
        awaitingStatusItemMove = false
        statusItemPointerMonitors.forEach(NSEvent.removeMonitor)
        statusItemPointerMonitors.removeAll()
    }

    private func statusItemPointerMoved() {
        let returnedOnRelease = awaitingStatusItemMove
        // A second drag can start before the growing wing takes clicks.
        // Keep checking items, but wait for an unpressed move or an exit.
        awaitingStatusItemMove = returnedOnRelease && NSEvent.pressedMouseButtons != 0
            && windowHost?.containsHover(NSEvent.mouseLocation) == true
        let wasAside = statusItemOverlap
        updateStatusItemOverlap()
        guard !awaitingStatusItemMove, !statusItemOverlap, !watchesHiddenHover else { return }
        // A window ordered out, or back in under the pointer, reports neither
        // an exit nor an entry. Where the pointer is now decides both, so the
        // island that returned opens on hover and these moves stop being read.
        let over = windowHost?.containsHover(NSEvent.mouseLocation) == true
        if over != inside || (over && (wasAside || returnedOnRelease)) { hover(over) }
    }

    func syncRestingMousePolicy() {
        guard captureControls == nil, let host = windowHost else { return }
        guard restingMenuSpaceFrame != nil, let displayID else {
            host.setMouseEventsIgnored(false)
            return
        }
        // Before macOS 27 each item has a window of its own above the island.
        guard hostedStatusFrames[displayID]?.isEmpty == false else {
            host.setMouseEventsIgnored(false)
            return
        }
        // A hosted item shares the menu bar's background window. Once the
        // island steps aside for the one under the pointer, give it the native
        // click even if a bare physical cutout stays visible. In motion the
        // window still spans the bounds it started from; closing, those of
        // the open island. A pointer already off the island's resting place
        // reaches the items under that frame as well.
        // The refresh that started a motion over an item synced the clicks
        // at the screen edge while the window passed its own on, which ends
        // them. The settled island takes both back.
        let passesClicks = statusItemOverlap || host.isAnimating && !host.containsHover(NSEvent.mouseLocation)
        host.yieldToHostedStatusItems(overlaps: {
            passesClicks && hostedStatusItemOverlaps($0, geometry: geometry, displayID: displayID)
        }, recheck: { [weak self] in
            self?.syncRestingMousePolicy()
            self?.syncScreenEdgeClicks()
        })
    }

    /// The global screen-edge monitor also hears native clicks on other
    /// windows. A resting island leaves such an item and its gesture alone.
    func restingMenuItemOwnsPoint(_ point: CGPoint) -> Bool {
        guard restingMenuSpaceFrame != nil, let displayID else { return false }
        // At the top screen row, test just inside the bar's half-open frame.
        let barPoint = CGPoint(x: point.x, y: min(point.y, geometry.screen.maxY - 0.5))
        if restingStatusItemCovers(barPoint, on: displayID) { return true }
        return NotchMenuBarSpace.statusItem(at: barPoint, screen: geometry.screen,
            barHeight: geometry.menuBarHeight,
            primaryTop: NSScreen.screens.first?.frame.maxY ?? geometry.screen.maxY,
            ownWindow: panel?.windowNumber ?? -1, physicalCamera: geometry.physicalCamera) != nil
    }

    private func setStatusItemOverlap(_ overlapping: Bool) {
        guard statusItemOverlap != overlapping else { return }
        statusItemOverlap = overlapping
        // The window hands its clicks over only while the island is aside,
        // and not every change of room below refreshes it.
        defer { syncRestingMousePolicy() }
        if overlapping {
            if geometry.compactSideRoom == nil { refreshPresentation(animated: false) }
            else { applyEffectiveMenuSpace(nil) }
            return
        }
        // The pointer left the item, or the item is gone. Keep watching
        // while the pointer still rests on the island: an item can arrive
        // under it before the next menu measurement, and the next click would
        // open the island again. The check can stop once the pointer rests
        // elsewhere too.
        if !inside || restingMenuSpaceFrame == nil {
            stopStatusItemOverlapMonitoring()
        }
        if geometry.compactSideRoom == menuSpaceRoom { refreshPresentation(animated: false) }
        else { applyEffectiveMenuSpace(menuSpaceRoom) }
        // The measurement that ran while the island was aside may describe
        // a bar with no room left. Refresh it now that the island is back.
        readMenuSpace()
    }

    func resetStatusItemOverlap() {
        let wasAside = statusItemOverlap
        awaitingStatusItemMove = false
        checkedStatusItemFrame = nil
        cgStatusItems = []
        statusItemOverlap = false
        statusItemOverlapHold = nil
        statusItemOverlapScreen = nil
        // The window stops handing its clicks over with the yield, even on a
        // path that brings no refresh after it.
        if wasAside { syncRestingMousePolicy() }
    }

    private func clearStatusItemOverlap() {
        guard statusItemOverlap else { return }
        stopStatusItemOverlapMonitoring()
        applyEffectiveMenuSpace(menuSpaceRoom)
        syncRestingMousePolicy()
    }
}
