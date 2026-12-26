// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import SwiftUI

/// The island's window: when it is drawn again, how it moves, which windows count as its own.
extension NotchService {
    var panel: NotchPanel? { windowHost?.panel }

    var presentationWindow: NSPanel? { panel }
    /// User actions can open the island even when automatic full-screen feedback is hidden.
    var acceptsUserInteraction: Bool {
        running && !suspended && panel != nil
            && windowHost?.isConcealedForMissionControl != true
    }
    var acceptsSystemFeedback: Bool {
        acceptsUserInteraction && !hiddenInFullscreen
    }
    var showsSystemFeedback: Bool {
        acceptsSystemFeedback && (!hiddenUntilHover || NotchSupport.hiddenShowsActivity())
    }

    var protectedWindowIDs: Set<CGWindowID> {
        islandWindowIDs.subtracting(captureVisibleWindowIDs)
    }

    var captureVisibleWindowIDs: Set<CGWindowID> {
        ScreenshotCapturePolicy.islandCaptureWindowIDs(
            islandWindowIDs: islandWindowIDs,
            mainWindowID: panel.flatMap { $0.windowNumber > 0 ? CGWindowID($0.windowNumber) : nil },
            showsInCaptures: NotchSupport.showsInCaptures(),
            showsCaptureTool: captureControls != nil || captureID.map(isCaptureVisible(id:)) == true)
    }

    /// The island's window and its copies on other displays, as shown.
    private var islandWindowIDs: Set<CGWindowID> {
        let panels: [NotchPanel?] = [panel] + mirrors.values.map { $0.host.panel }
        return Set(panels.compactMap { panel -> CGWindowID? in
            guard let panel, panel.isVisible, panel.windowNumber > 0 else { return nil }
            return CGWindowID(panel.windowNumber)
        })
    }

    /// Every island window, whatever the "show in captures" preference says.
    /// Watch keeps them all out while it chooses and reads an area, since
    /// what it watches must never be the island itself.
    var captureChromeWindowIDs: Set<CGWindowID> {
        running ? islandWindowIDs : []
    }

    func mutatePresentation(transitionContent: NotchContentTransition = .none, _ change: () -> Void) {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction, change)
        refreshPresentation(transitionContent: transitionContent)
    }

    func finishMusicDeparture() {
        musicDepartureWork?.cancel(); musicDepartureWork = nil
        guard departingMusic != nil else { return }
        departingMusic = nil
        if windowHost?.departsContent == true { windowHost?.finishDeparture() }
    }

    private func compactMusicTransition(_ requested: NotchContentTransition, animated: Bool) -> NotchContentTransition {
        let musicVisible = compactMusicIsVisible
        let canKeepDeparting = !musicVisible && compactActivity == nil && !expanded && !peeking
            && notice == nil && !dragPlaceholder && captureControls == nil
        if departingMusic != nil {
            if canKeepDeparting && requested == .none && animated
                && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { return .none }
            musicDepartureWork?.cancel(); musicDepartureWork = nil
            departingMusic = nil
            // A new presentation must replace the departure's forward-filled mask.
            return requested == .none ? (animated ? .reveal : .replace) : requested
        }
        guard requested == .none, animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              panel?.isVisible == true, let presentedMusic, !musicVisible else { return requested }
        if canKeepDeparting {
            // A held track is the one on screen.
            departingMusic = heldMusic ?? presentedMusic
            return .depart
        }
        // Another compact activity took the same place as the disappearing track.
        return !expanded && !peeking && compactActivity != nil && notice == nil ? .replace : requested
    }

    func rememberPresentedMusic(playback: NowPlayingPlayback?, artwork: NSImage?, tint: NowPlayingArtworkTint?) {
        guard compactMusicIsVisible, panel?.isVisible == true, let playback else {
            presentedMusic = nil
            // Whatever hid the strip ends the hold; it comes back with the live song.
            if heldMusic != nil { heldMusic = nil }
            return
        }
        // A strip naming its song leaves with its name, and a held song with
        // what it showed through a reading without one.
        var shown = musicStripSnapshot(for: NotchCompactMusicSnapshot(playback: playback, artwork: artwork,
                                                                      tint: tint, geometry: compactActivityGeometry))
        shown.namedWing = namedMusicWings?.leading
        shown.namesSong = musicStripNamesSong
        presentedMusic = shown
    }

    func refreshPresentation(animated: Bool = true, transitionContent: NotchContentTransition = .none) {
        // A notice with a new reading, or the music strip naming its song,
        // fits its new width in place.
        let fitsInPlace = noticeFitsInPlace && notice != nil && !noticeExpanded
            || musicStripFitsInPlace && compactMusicIsVisible
        noticeFitsInPlace = false
        musicStripFitsInPlace = false
        // SwiftUI reports no exit from a view it removes, so whatever takes
        // the strip's place ends the part under the pointer. A name and a held
        // song stay through a notice or an opening while the pointer does, and
        // a pointer left elsewhere as the island closes never reports leaving.
        var releasedMusicStrip = false
        if !compactMusicIsVisible {
            musicNamingWork?.cancel(); musicNamingWork = nil
            if musicStripPointer != nil { musicStripPointer = nil }
            if !(inside && windowHost?.containsHover(NSEvent.mouseLocation) == true) {
                releasedMusicStrip = endMusicStripHover(leaving: true)
            }
        }
        // SwiftUI reports no exit from a Join icon it removes.
        if calendarJoinHovered, compactActivity != .calendar { calendarJoinHovered = false }
        // The menus' room follows the strip once this refresh is done, as
        // measuring it can refresh again.
        defer { if releasedMusicStrip { syncMenuSpaceMonitoring() } }
        syncMascotKeepAwake()
        syncMascotAgents()
        syncMascotPerch()
        syncMascotDesktop()
        activitySelection.reconcile(available: compactActivities)
        if fullscreenCompact {
            finishMusicDeparture()
            presentedMusic = nil
        }
        syncHiddenHoverMonitoring()
        syncHostedStatusMonitoring()
        // Closing, or a notice ending, can leave the island at rest away from
        // a pointer that has not moved since; it follows it then. The copies
        // on other displays follow what it shows closed.
        defer {
            schedulePointerFollow()
            syncMirrors()
            flushMascotReaction()
            mascotRestedInView = mascotRestsInView && !expanded && !hiddenUntilHover
            syncBlurBackdrop()
        }
        if hiddenUntilHover || (captureControls != nil && captureSelectionInProgress) {
            finishMusicDeparture()
            presentedMusic = nil
            // Hiding the strip ends a hold, as rememberPresentedMusic does, so
            // a song held as it ended never comes back over the next one.
            if heldMusic != nil { heldMusic = nil }
            if hiddenUntilHover { windowHost?.hide(animated: animated, transitionContent: transitionContent) }
            else { windowHost?.hide(animated: false) }
            removeScreenEdgeClickMonitors()
            return
        }
        // Floating below the menu bar with nothing to show, nothing is drawn
        // until the pointer reaches the strip under the bar.
        if floatingRestHidden {
            finishMusicDeparture()
            presentedMusic = nil
            if heldMusic != nil { heldMusic = nil }
            if hiddenAtRestInFullscreen { windowHost?.vanish(animated: animated) }
            else { windowHost?.hide(animated: animated, transitionContent: transitionContent) }
            removeScreenEdgeClickMonitors()
            return
        }
        // The companion alone below the bar stands on nothing.
        windowHost?.setClearSurface(floatsWithCompanionOnly)
        let open = expanded || peeking || notice != nil || dragPlaceholder || captureControls != nil
        guard open || (!hiddenAtRestInFullscreen && (geometry.isNotched || geometry.compactSideRoom != nil)) else {
            finishMusicDeparture()
            presentedMusic = nil
            if heldMusic != nil { heldMusic = nil }
            windowHost?.hide(animated: animated, transitionContent: transitionContent)
            removeScreenEdgeClickMonitors()
            return
        }
        let access = NotchQuickAccessConfiguration.current()
        let size = surfaceSize
        let contentTransition = compactMusicTransition(transitionContent, animated: animated)
        if captureControls == nil {
            // A simulated cutout yields to the menu bar when it reappears in full screen.
            let rests = restingMenuSpaceFrame != nil
            let level = NotchSupport.yieldsToMenuBar(fullscreen: hiddenInFullscreen, notched: geometry.isNotched,
                                                     coversMenus: NotchSupport.coversMenus(),
                                                     inUse: expanded || dragPlaceholder)
                ? NotchPanel.fullscreenLevel : (rests ? NotchPanel.restingLevel : NotchPanel.normalLevel)
            panel?.setPresentationLevel(level)
        }
        // Preferences can change computed dimensions without publishing a
        // service property. Update SwiftUI's layout along with the native host.
        if let windowHost, windowHost.targetSize != size { objectWillChange.send() }
        windowHost?.setOutline(enabled: !fullscreenCompact && UserDefaults.standard.bool(forKey: DefaultsKey.notchOutlineEnabled),
                               color: compactActivityIsVisible && compactActivity == .timer ? .systemOrange : .white)
        windowHost?.setRestingGlass(NotchRestingGlass.drawn(enabled: NotchRestingGlass.isEnabled(),
                                                            commandBarOpen: expanded && showingCommandBar))
        // Something else took the place the stand-in was headed for, as music
        // arriving while the island closes: it goes now rather than stand
        // over what came instead.
        if mascotBridging, !mascotBridgeTargetShows { endMascotBridgeNow(fading: true) }
        // An activity takes the companion's place at rest: it fades out ahead
        // of the strip coming in, unless it stays to react over the strip.
        if mascotRestedInView, compactActivity != nil, !mascotLingers,
           !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            NotificationCenter.default.post(name: .notchMascotRestYields, object: nil)
        }
        let belowBar = expanded || peeking || dragPlaceholder || noticeExpanded
            || (captureControls != nil && !captureControlsCollapsed) || showsCompactActivityPicker
        var presented = (expanded ? expandedGeometry : geometry).forPresentation(expanded: belowBar)
        presented.surfaceShift = surfaceShift
        windowHost?.present(size: size, geometry: presented, animated: animated,
                            transitionContent: contentTransition,
                            quickAccess: expanded && captureControls == nil && !showingCommandBar && !access.buttons.isEmpty
                                ? access : nil,
                            revealFromHidden: !hiddenInFullscreen && captureControls == nil
                                && (geometry.floatsBelowMenuBar || revealingFromAppFullscreen
                                    || UserDefaults.standard.bool(forKey: DefaultsKey.notchHideUntilHover)
                                    && UserDefaults.standard.bool(forKey: DefaultsKey.notchOpenOnHover)),
                            usesGlass: !fullscreenCompact && usesGlassSurface,
                            steady: fitsInPlace)
        syncRestingMousePolicy()
        // The selector lives in a separate full-screen panel. A floating
        // capsule may sit below the display edge, so publish the island's
        // actual bottom inset as the controls collapse or reopen.
        captureControls?.onCaptureControlsSurfaceChange?(
            geometry.screen, presented.floatingDrop + size.height)
        // Closing can shrink the island away from a pointer that has not moved,
        // with no boundary crossing to report it. Only a pointer still over the
        // island may keep its next approach from opening it.
        if windowHost?.containsHover(NSEvent.mouseLocation) != true { hoverState.update(pointerInside: false) }
        let activationRect: CGRect
        if captureControls != nil {
            activationRect = captureControlsCollapsed ? CGRect(origin: .zero, size: size) : .zero
        } else if stripNotice != nil || dragPlaceholder {
            activationRect = .zero
        } else if showsCompactActivityPicker {
            let strip = compactActivityGeometry.compactActivitySize
            activationRect = compactActivityGeometry.activationArea(
                in: strip, hasHeader: false, compactActivity: true)
                .offsetBy(dx: (size.width - strip.width) / 2, dy: 0)
        } else {
            activationRect = (expanded ? expandedGeometry : compactActivityIsVisible ? compactActivityGeometry : geometry)
                .activationArea(in: size, hasHeader: expanded || peeking, compactActivity: compactActivityIsVisible, expandedHeader: expanded)
                // Over the camera, wherever a strip reaching to one side puts it.
                .offsetBy(dx: -surfaceShift, dy: 0)
        }
        let text = FeatureStrings.notch(L10n.shared.language)
        windowHost?.setActivationArea(activationRect, title: expanded ? text.collapse : text.open,
            willPress: { [weak self] in
                guard let self else { return }
                self.hoverWork?.cancel()
                // Playing, pausing, or joining from a capsule control opens
                // nothing, so hover carries on under the activation button.
                if !(self.geometry.floats && (self.musicStripShowsControl || self.calendarStripJoinsOnActivate)) {
                    self.hoverState.close(pointerInside: true)
                }
            }, activate: { [weak self] in
                guard let self else { return }
                if self.captureControls != nil { self.expandCaptureControls() }
                // The capsule's button covers its music bars too, which play or pause there.
                else if self.geometry.floats, self.musicStripShowsControl { self.toggleMusicStripSong() }
                // Same overlay covers Join: a rest on the icon joins in place.
                else if self.geometry.floats, self.calendarStripJoinsOnActivate { self.joinCountdownMeeting() }
                else if !self.expanded, self.compactActivity == .calendar {
                    self.openCountdownEvent()
                } else { self.toggle() }
            })
        windowHost?.setCompanionGrab(grabs: { [weak self] point in self?.mascotGrabbable(at: point) ?? false },
                                     drag: { [weak self] grab in self?.mascotGrab(grab) })
        // A move between displays brings the window back on the next turn, once
        // what it shows has been drawn for the display it landed on. Ordering
        // it in here would flash the shape it had on the display it left.
        if panel?.isVisible != true, mirrorHeldForArrival == nil { panel?.orderFrontRegardless() }
        let music = NowPlayingService.shared
        rememberPresentedMusic(playback: music.playback, artwork: music.artworkImage, tint: music.artworkTint)
        if contentTransition == .depart {
            if windowHost?.departsContent == true {
                let work = DispatchWorkItem { [weak self] in self?.finishMusicDeparture() }
                musicDepartureWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + NotchMotion.departureHidden, execute: work)
            } else { finishMusicDeparture() }
        }
        syncScreenEdgeClicks()
    }

    func move(to screen: NSScreen) {
        guard let host = windowHost else { return }
        let destination = screen.notchDisplayID
        screenEdgePress = nil
        // On screen now: a copy has to be underneath before this window leaves,
        // or the display it leaves blinks empty, and the window server would
        // stretch it across to the display the pointer entered.
        let reveal = host.canRelocateOnScreen()
        relocationTicket += 1
        let ticket = relocationTicket
        let origin = displayID
        displayID = destination
        mirrorHeldForArrival = reveal ? destination : nil
        if reveal {
            // Keep the copy on the display being entered until this window is
            // drawn for it. The copy on the display being left goes underneath.
            syncMirrors()
            guard relocationTicket == ticket, windowHost === host else { return }
            // Only the copy that was covered. The one on the display being
            // entered is already drawing its wave; laying it out again flickers it.
            if let origin { holdMusicWave(on: origin) }
            _ = host.orderOutForRelocation()
        } else {
            releaseMusicWave()
        }
        guard relocationTicket == ticket, windowHost === host else { return }
        updateScreen()
        guard relocationTicket == ticket, windowHost === host else { return }
        // Preferences or a disconnected display may choose a different screen.
        if reveal { mirrorHeldForArrival = displayID }
        // The menu space measured so far belongs to the display it left.
        invalidateMenuSpace()
        syncVisibleConsumers()
        refreshPresentation(animated: false)
        guard reveal, relocationTicket == ticket, windowHost === host else { return }
        let arrival = displayID
        // SwiftUI draws the new display's shape at the end of this turn, while
        // the window is still out. It comes back on the next one, over the copy.
        let work = DispatchWorkItem { [weak self, weak host] in
            guard let self, let host, self.relocationTicket == ticket, self.windowHost === host else { return }
            guard self.running, !self.suspended else {
                self.cancelRelocation()
                host.hide(animated: false)
                host.cancelRelocation()
                self.syncMirrors()
                return
            }
            // A screen can disappear before its debounced notification runs.
            // Settle on the currently selected screen, or let teardown cancel us.
            let missing = !NSScreen.screens.contains { $0.notchDisplayID == self.displayID }
            if missing {
                self.updateScreen()
                guard self.relocationTicket == ticket, self.windowHost === host else { return }
                self.invalidateMenuSpace()
                self.syncVisibleConsumers()
            }
            if missing || self.displayID != arrival {
                self.mirrorHeldForArrival = self.displayID
                self.refreshPresentation(animated: false)
                guard self.relocationTicket == ticket, self.windowHost === host else { return }
            }
            // Take the bars already on that display, then cover them. Hiding
            // the copy while it still holds its wave keeps those bars from
            // falling to dots on the way out.
            self.matchMusicWave()
            guard self.relocationTicket == ticket, self.windowHost === host else { return }
            host.orderFrontForRelocation()
            guard self.relocationTicket == ticket, self.windowHost === host else { return }
            self.mirrorHeldForArrival = nil
            self.keepMusicWave()
            self.syncMirrors()
            guard self.relocationTicket == ticket, self.windowHost === host else { return }
            self.releaseMusicWave()
            self.syncScreenEdgeClicks()
        }
        DispatchQueue.main.async(execute: work)
    }

    func cancelRelocation() {
        relocationTicket += 1
        mirrorHeldForArrival = nil
        releaseMusicWave()
    }

    /// The shade behind the open island, while it is open on screen.
    private func syncBlurBackdrop() {
        let visible = running && !suspended && expanded && !fullscreenCompact && !hiddenUntilHover
            && panel?.isVisible == true && NotchBlurBackdrop.isEnabled()
        let bottom = expandedGeometry.forPresentation(expanded: true).floatingDrop + surfaceSize.height
        blurBackdrop.update(visible: visible, screen: geometry.screen, islandBottom: bottom, above: panel)
    }
}
