// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// The pointer coming and going, and what keeps the island open without it.
extension NotchService {
    /// An editable field in the island holds the keyboard.
    var editingText: Bool {
        (panel?.firstResponder as? NSTextView)?.isEditable == true
    }
    private var typingHoldsIsland: Bool {
        NotchSupport.holdsForTyping(panelIsKey: panel?.isKeyWindow == true,
                                    typedSinceOpening: typedSinceOpening, editingText: editingText)
    }

    /// A screenshot preview stays when the pointer leaves or another app
    /// activates. It leaves on its own timer or on a click elsewhere.
    var keepsWorkingSurface: Bool { keepsSurfaceOnClick || showsCapturePreview }
    var keepsSurfaceOnClick: Bool {
        pinned || trackingMenu || NSApp.modalWindow != nil || panel?.attachedSheet != nil
            || NotchLyricsImporter.shared.isImporting
            // Like the lyrics chooser, these panels stand beside the island
            // instead of hanging from it; a click in them is not a click away.
            || (expanded && MediaWorkspaceView.panelModalActive)
            || (expanded && selected == .downloads && NotchDownloadService.shared.isChoosingFolder)
            || (expanded && selected == .scratchpad && ScratchpadService.shared.modalInteractionActive)
            || (expanded && showingAppPanel && WallpaperService.shared.isChoosingSource)
            || (expanded && !showingSections && selected == .calendar && Permissions.shared.keepsCalendarPrompt)
            || (expanded && !showingSections && selected == .files && fileInteractionActive)
            // AirDrop's window is drawn by macOS, so a click in it, such as
            // choosing the device, would read as a click away.
            || (expanded && !showingSections && selected == .files && ShelfSharePresenter.isSending)
            || CameraPreviewService.shared.keepsNotchPermissionPrompt
            || (expanded && !showingSections && selected == .tools && (QuickLauncherService.shared.activeUtility != nil || QuickLauncherService.shared.isEditing))
    }
    var showsCapturePreview: Bool {
        expanded && !showingSections && selected == .captures && captureContent != nil
    }

    func hover(_ entered: Bool, afterIslandDrag: Bool = false) {
        guard running, !suspended, !hiddenAtRestInFullscreen || watchesHiddenHover else { removeHoverExitMonitors(); return }
        let point = NSEvent.mouseLocation
        let wasInside = inside
        let showedPicker = showsCompactActivityPicker
        // Below the menu bar the strip under the bar counts as the island too,
        // whether nothing is drawn there or only the companion.
        let floatingStrip = (floatsWithNothingToShow || floatsWithCompanionOnly)
            && geometry.floatingHoverStrip?.contains(point) == true
            && windowHost?.isConcealedForMissionControl == false
        inside = watchesHiddenHover ? geometry.contains(point, in: geometry.collapsed)
            && windowHost?.isConcealedForMissionControl == false
            : floatingStrip || windowHost?.containsHover(point) == true || pointerOverChildWindow(point)
        hoverState.update(pointerInside: inside)
        // Coming onto the closed island names the song again.
        if inside, !wasInside, !expanded, !peeking, notice == nil { nameCapsuleSong(again: true) }
        // The music strip names its song only while the pointer stays on the
        // island: leaving ends it, and a name left from before goes on return.
        let unnamesMusic = inside != wasInside && endMusicStripHover(leaving: !inside)
        if inside != wasInside, !inside { calendarJoinHovered = false }
        // A full hover opening goes straight from its resting size to the page.
        // The activity picker replaces that opening and keeps its hover response.
        let opensOnHover = hoverOpeningEnabled
            && UserDefaults.standard.bool(forKey: DefaultsKey.notchHoverExpands) && !showsCompactActivityPicker
        let emphasize = inside && !hiddenInFullscreen && !hiddenUntilHover && !expanded && !peeking && !dragPlaceholder
            && notice == nil && captureControls == nil && !opensOnHover
            && UserDefaults.standard.bool(forKey: DefaultsKey.notchHoverGrows)
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        // An empty floating island comes on screen as the pointer reaches its strip.
        let revealsFloating = inside != wasInside && floatsWithNothingToShow
        if hoverEmphasized != emphasize || showedPicker != showsCompactActivityPicker || unnamesMusic || revealsFloating {
            hoverEmphasized = emphasize
            // A song held on the island goes as the pointer leaves.
            if unnamesMusic { syncMenuSpaceMonitoring() }
            refreshPresentation()
        }
        defer { syncHoverExitMonitoring(entered: entered, point: point) }
        // Out of sight, hidden until hover or kept out of full screen, the
        // island hears every move on screen. A timed capture still attached
        // to it hears only the pointer reaching the island's place or leaving
        // it: each move told as an entry would hold its dismissal off for as
        // long as the island stays out of sight.
        if !watchesHiddenHover { captureHover?(entered) }
        else if inside != wasInside { captureHover?(inside) }
        if captureControls != nil {
            updateCaptureControlsHover(wasInside: wasInside)
            return
        }
        guard !pinned, !heldDrag, !keepsWorkingSurface else {
            hoverWork?.cancel(); hoverWork = nil
            // A dialog or menu keeps the island, not a banner the pointer left.
            if !inside { releaseNotification() }
            // Nothing opens from here, but an item under the closed island
            // still takes its place from the pointer that reaches it.
            if inside, !heldDrag { updateStatusItemOverlap() }
            return
        }
        // Overlapping tracking areas can report the same presence repeatedly.
        // Keep the first deadline until the pointer actually crosses the boundary.
        if inside == wasInside, let hoverWork, !hoverWork.isCancelled { return }
        let leavingPendingBanner = wasInside && !inside && hoverWork?.isCancelled == false ? notice?.notificationID : nil
        hoverWork?.cancel(); hoverWork = nil
        // The visible choices replace automatic opening while several
        // activities compete. Clicking the strip still opens its full page.
        if showsCompactActivityPicker { return }
        // A menu bar manager can move a status item into the island's
        // footprint. Check while the pointer is on the island — a hover
        // opening or a click would otherwise take the item's event — and keep
        // checking while the island is aside for it, until the pointer leaves.
        if compactActivity == nil {
            if inside {
                startStatusItemOverlapMonitoring()
            } else if !statusItemOverlap {
                stopStatusItemOverlapMonitoring()
            }
        }
        if inside {
            if holdsNotification, let id = notice?.notificationID {
                // A hold that cannot take the banner, as under a suppressed
                // hover, leaves the dismissal already scheduled untouched.
                _ = holdNotification(id)
                return
            }
            guard !hoverState.suppressed, (notice == nil || hiddenUntilHover), !expanded, !peeking, !dragPlaceholder,
                  hoverOpeningEnabled else { return }
            if !hiddenInFullscreen, compactActivity != nil, compactActivityGeometry.compactActivityWingWidth > 0,
               !UserDefaults.standard.bool(forKey: DefaultsKey.notchHoverExpands) { return }
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.hoverWork = nil
                // An opening that is no longer eligible keeps any following:
                // an emphasis or a picker may still show, and the next move
                // decides whether it is still needed.
                guard self.running, !self.suspended, self.inside, !self.hoverState.suppressed,
                      !self.expanded, !self.peeking, !self.pinned, !self.heldDrag, !self.keepsWorkingSurface,
                      !self.showsCompactActivityPicker,
                      self.captureControls == nil, (self.notice == nil || self.hiddenUntilHover), !self.dragPlaceholder,
                      self.hoverOpeningEnabled, !self.statusItemOverlap,
                      !self.restingMenuItemOwnsPoint(NSEvent.mouseLocation),
                      self.windowHost?.blocksHoverReveal() == false,
                      self.restingHoverContains(NSEvent.mouseLocation) else { return }
                // Following the closed island ends as it opens or peeks.
                self.removeHoverExitMonitors()
                if UserDefaults.standard.bool(forKey: DefaultsKey.notchHoverExpands) {
                    self.open(takeFocus: false, feedback: false)
                } else {
                    self.mutatePresentation(transitionContent: .reveal) { self.peeking = true }
                }
            }
            hoverWork = work
            let delay = NotchSupport.sanitizedHoverDelay(UserDefaults.standard.double(forKey: DefaultsKey.notchHoverDelay))
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        } else if holdsNotification
                    || NotchSupport.closesOnPointerExit(expanded: expanded, peeking: peeking, openedByHover: openedByHover,
                        closeAfterClick: (wasInside || afterIslandDrag) && closesAfterClick) {
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.hoverWork = nil
                guard self.running, !self.suspended, !self.inside,
                      self.windowHost?.containsHover(NSEvent.mouseLocation) != true,
                      !self.pointerOverChildWindow(NSEvent.mouseLocation) else { return }
                self.releaseNotification(restarting: leavingPendingBanner)
                guard !self.pinned, !self.heldDrag, !self.keepsWorkingSurface, self.captureControls == nil,
                      !AssistiveKeyboard.ownsCocoaPoint(NSEvent.mouseLocation),
                      NotchSupport.closesOnPointerExit(expanded: self.expanded, peeking: self.peeking, openedByHover: self.openedByHover,
                                                       typing: self.typingHoldsIsland,
                                                       closeAfterClick: self.closesAfterClick) else { return }
                self.collapse()
            }
            hoverWork = work
            let delay = NotchSupport.closeDelay()
            DispatchQueue.main.asyncAfter(deadline: .now() + (expanded || noticeExpanded ? delay : 0.12), execute: work)
        }
    }

    /// AppKit reports hover from the mouse moves it receives, and those can
    /// stop while the pointer crosses the transparent margin around the
    /// floating controls. One can even carry another window's coordinates.
    /// An exit can then arrive with the pointer still in that margin and be
    /// the last report. From such an exit until AppKit reports the pointer
    /// again, every move is checked here, so leaving still closes the island.
    /// The closed island's hover emphasis has the same gap, and worse: a fast
    /// pass up through the top edge to a display above can report its exit
    /// while the pointer still touches the island, or no exit at all. So while
    /// the emphasis shows or hover waits for an opening or reentry after an
    /// explicit close, moves are followed. A pointer at rest costs nothing.
    func syncHoverExitMonitoring(entered: Bool, point: CGPoint) {
        // A timed capture stays attached to the closed island until its timer
        // ends, and each followed move would tell it the pointer left, which
        // restarts its dismissal under a pointer that came back to reopen it.
        let followsClosedHover = inside && !expanded && !peeking && notice == nil
            && (hoverWork?.isCancelled == false
                || hoverState.suppressed && hoverOpeningEnabled)
        // The music strip's name, or a song paused from its button, lasts
        // until the pointer leaves, with or without an emphasis to follow.
        let keepsMusicStrip = musicStripNamed || musicStripHeldSong != nil
        let watching = ((hoverEmphasized || followsClosedHover || keepsMusicStrip) && captureHover == nil
                || !entered && NotchSupport.closesOnPointerExit(expanded: expanded, peeking: peeking, openedByHover: openedByHover,
                    closeAfterClick: closesAfterClick))
            && captureControls == nil && !pinned && !heldDrag && !hiddenUntilHover && !keepsWorkingSurface
            // Once watching, a pointer that leaves and slips back unreported is still seen.
            && (!hoverExitMonitors.isEmpty || windowHost?.containsHover(point) == true)
        guard watching else { removeHoverExitMonitors(); return }
        guard hoverExitMonitors.isEmpty else { return }
        let moves: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged]
        if let token = NSEvent.addGlobalMonitorForEvents(matching: moves, handler: { [weak self] _ in
            self?.hover(false)
        }) { hoverExitMonitors.append(token) }
        if let token = NSEvent.addLocalMonitorForEvents(matching: moves, handler: { [weak self] event in
            self?.hover(false)
            return event
        }) { hoverExitMonitors.append(token) }
    }

    func removeHoverExitMonitors() {
        hoverExitMonitors.forEach(NSEvent.removeMonitor)
        hoverExitMonitors.removeAll()
    }

    func syncHiddenHoverMonitoring() {
        if fullscreenCompact, !hoverOpeningEnabled {
            hoverWork?.cancel(); hoverWork = nil
            removeHoverExitMonitors()
        }
        // The empty floating island, the companion alone below the bar, and
        // an island hidden in full screen also answer there.
        guard running, !suspended,
              watchesHiddenHover || floatsWithNothingToShow || floatsWithCompanionOnly,
              windowHost != nil else {
            removeHiddenHoverMonitors()
            return
        }
        guard hiddenHoverMonitors.isEmpty else { return }
        // The window is ordered out, so native tracking areas cannot see entry.
        // Observe movement without intercepting the menu bar or polling at rest.
        if let token = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved, handler: { [weak self] _ in
            self?.hiddenHoverMoved()
        }) { hiddenHoverMonitors.append(token) }
        if let token = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved, handler: { [weak self] event in
            self?.hiddenHoverMoved()
            return event
        }) { hiddenHoverMonitors.append(token) }
    }

    /// This monitor hears every move on every display; a move far from the
    /// island with nothing under way skips the hover path (`NotchHiddenHover`).
    private func hiddenHoverMoved() {
        let pending = NotchHiddenHover.Pending(
            inside: inside, emphasized: hoverEmphasized, suppressed: hoverState.suppressed,
            capture: captureHover != nil, captureControls: captureControls != nil,
            hoverWork: hoverWork?.isCancelled == false, exitWatch: !hoverExitMonitors.isEmpty)
        let reach = NotchHiddenHover.reach(collapsed: geometry.frame(for: geometry.collapsed),
                                           strip: geometry.floatingHoverStrip,
                                           // A window ordered out keeps its old frame, maybe on another display.
                                           window: panel?.isVisible == true ? panel?.frame : nil,
                                           children: panel?.childWindows?.filter(\.isVisible).map(\.frame) ?? [])
        if NotchHiddenHover.skips(NSEvent.mouseLocation, reach: reach, pending: pending) { return }
        hover(true)
    }

    func removeHiddenHoverMonitors() {
        hiddenHoverMonitors.forEach(NSEvent.removeMonitor)
        hiddenHoverMonitors.removeAll()
    }
}
