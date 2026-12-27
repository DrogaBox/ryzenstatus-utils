// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// The mouse and the keyboard outside the island's own views, and the edge of the screen.
extension NotchService {
    private var screenEdgeClickArea: CGRect? {
        // A notice takes these clicks as well, but a held preview has its own controls.
        guard running, !suspended, !expanded, captureControls == nil, !noticeExpanded,
              !dragPlaceholder, !heldDrag, let panel, panel.isVisible, !panel.ignoresMouseEvents else { return nil }
        let geometry = compactActivityIsVisible ? compactActivityGeometry : self.geometry
        // A notice can be visible even when a menu occupies the simulated cutout.
        guard geometry.isNotched || geometry.compactSideRoom != nil else { return nil }
        var size = surfaceSize
        if geometry.floats { size.width = min(size.width, NotchCapsuleLayout.availableWidth(geometry)) }
        // The menu bar still gets these clicks, so beside a camera a notice
        // leaves the items under its wings alone, as an activity's strip does.
        let area = geometry.activationArea(in: size, hasHeader: peeking,
                                           compactActivity: compactActivityIsVisible || stripNotice != nil)
        guard !area.isEmpty else { return nil }
        let frame = geometry.frame(for: size)
        return CGRect(x: frame.minX + area.minX, y: frame.maxY - area.maxY, width: area.width, height: area.height)
    }

    func syncScreenEdgeClicks() {
        guard screenEdgeClickArea != nil else { removeScreenEdgeClickMonitors(); return }
        if let original = screenEdgePress?.notice, let shown = stripNotice, original.clickTarget != shown.clickTarget {
            screenEdgePress = nil
        }
        guard screenEdgeClickMonitors.isEmpty else { return }
        // The menu bar owns the first screen row even above its window level.
        // Observe only mouse clicks, with no event tap or Accessibility requirement.
        let events: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseUp, .leftMouseDragged]
        if let token = NSEvent.addGlobalMonitorForEvents(matching: events, handler: { [weak self] event in
            self?.handleScreenEdgeEvent(event)
        }) { screenEdgeClickMonitors.append(token) }
        if let token = NSEvent.addLocalMonitorForEvents(matching: events, handler: { [weak self] event in
            self?.handleScreenEdgeEvent(event)
            return event
        }) { screenEdgeClickMonitors.append(token) }
    }

    private func handleScreenEdgeEvent(_ event: NSEvent) {
        guard event.type == .leftMouseDown || screenEdgePress != nil else { return }
        guard event.modifierFlags.intersection([.shift, .control, .option, .command, .function]).isEmpty,
              event.clickCount <= 1 else { screenEdgePress = nil; return }
        guard let location = event.cgEvent?.location, let primary = NSScreen.withMenuBar else {
            screenEdgePress = nil
            return
        }
        handleScreenEdgeClick(event.type, at: CGPoint(x: location.x, y: primary.frame.maxY - location.y),
                              isNotchWindow: event.window === panel)
    }

    private func handleScreenEdgeClick(_ type: NSEvent.EventType, at point: CGPoint, isNotchWindow: Bool) {
        guard let area = screenEdgeClickArea else { screenEdgePress = nil; return }
        let local = CGPoint(x: point.x - area.minX, y: area.maxY - point.y)
        switch type {
        case .leftMouseDown:
            screenEdgePress = nil
            // The menu bar a capsule leaves above itself takes its clicks too.
            guard !isNotchWindow, !keepsWorkingSurface,
                  CGRect(x: 0, y: 0, width: area.width, height: 1 + (geometry.floatingGap ?? 0)).contains(local),
                  windowHost?.containsDestination(point) == true,
                  !restingMenuItemOwnsPoint(point) else { return }
            screenEdgePress = (area, point, stripNotice)
            hoverWork?.cancel(); hoverWork = nil
            hoverState.close(pointerInside: true)
        case .leftMouseUp:
            let press = screenEdgePress
            screenEdgePress = nil
            // Keep the original action through expiry. A notice arriving under a
            // resting press still leaves its wings to the menu bar.
            guard let press, !keepsWorkingSurface,
                  !restingMenuItemOwnsPoint(press.point), !restingMenuItemOwnsPoint(point) else { return }
            // A new banner changes even the generic opening to its inbox.
            guard press.notice != nil || stripNotice?.notificationID == nil else { return }
            if geometry.floats, press.notice != nil, notice == nil, point == press.point {
                // The capsule may have shrunk away from a stationary click.
                // The original point was hit-tested and must still be clear of menus.
                let free = CGSize(width: NotchCapsuleLayout.availableWidth(geometry), height: geometry.stripHeight)
                guard geometry.contains(point, in: free) else { return }
            } else {
                guard NotchSupport.screenEdgeArea(area, contains: point)
                        || (stripNotice == nil && NotchSupport.screenEdgeArea(press.area, contains: point)),
                      windowHost?.containsDestination(point) == true else { return }
            }
            if let original = press.notice { activateNotice(original, fromEdgePress: true) }
            else if compactActivity == .calendar { openCountdownEvent() } else { open() }
        case .leftMouseDragged:
            // A press at the screen's edge reports a drag at once, often without
            // moving. Only a drag that leaves the island cancels the click.
            guard !NotchSupport.screenEdgeArea(area, contains: point),
                  !(screenEdgePress.map { NotchSupport.screenEdgeArea($0.area, contains: point) } ?? false) else { return }
            screenEdgePress = nil
        default:
            break
        }
    }

    func removeScreenEdgeClickMonitors() {
        screenEdgeClickMonitors.forEach(NSEvent.removeMonitor)
        screenEdgeClickMonitors.removeAll()
        screenEdgePress = nil
    }

    /// Event monitors call back on the main thread, where the app delegate
    /// lives, so reading the status item from them is safe.
    private static func pointIsOverStatusItem(_ point: NSPoint) -> Bool {
        MainActor.assumeIsolated {
            (NSApp.delegate as? AppDelegate)?.isOverStatusItem(point) == true
        }
    }

    func installEventMonitors() {
        guard eventMonitors.isEmpty else { return }
        clickedSinceOpening = false
        typedSinceOpening = false
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let token = NSEvent.addGlobalMonitorForEvents(matching: clicks, handler: { [weak self] _ in
            self?.clickedElsewhere()
        }) { eventMonitors.append(token) }
        if let token = NSEvent.addLocalMonitorForEvents(matching: clicks.union(.keyDown), handler: { [weak self] event in
            guard let self else { return event }
            // Escape steps back or closes; any other key into a field is typing.
            if event.type == .keyDown, event.window === self.panel, event.keyCode != 53, self.editingText {
                self.typedSinceOpening = true
            }
            // Opening by pointer may assign a control focus automatically.
            // Restore its visible indicator before handling any keyboard input.
            if event.type == .keyDown, event.window === self.panel, !self.showsKeyboardFocus {
                self.showsKeyboardFocus = true
            }
            // While an input method is composing, Esc belongs to it and
            // drops the candidate; the island takes the next one.
            if event.type == .keyDown, event.window === self.panel, event.keyCode == 53,
               (self.panel?.firstResponder as? NSTextView)?.hasMarkedText() == true { return event }
            // The Command Bar inside the island reads its own keys, Escape included.
            if event.type == .keyDown, event.window === self.panel, self.showingCommandBar { return event }
            if event.type == .keyDown, event.window === self.panel, self.captureControls == nil {
                let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
                if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "k" {
                    self.toggleSections()
                    return nil
                }
                if modifiers == [.command, .option],
                   let module = NotchSupport.moduleShortcut(event.charactersIgnoringModifiers ?? "", modules: self.modules) {
                    self.select(module)
                    return nil
                }
                if event.keyCode == 48, modifiers == .control || modifiers == [.control, .shift],
                   let module = NotchSupport.adjacentModule(to: self.selected, modules: self.modules,
                                                           backwards: modifiers.contains(.shift)) {
                    self.select(module)
                    return nil
                }
                if event.keyCode == 53, self.showingSections {
                    self.toggleSections()
                    return nil
                }
                if self.handleSectionKey(event) { return nil }
                if self.handleScratchpadKey(event) { return nil }
                if self.handleClipboardPasteKey(event) { return nil }
            }
            if event.type == .keyDown, event.window === self.panel, self.selected == .tools, !self.showingAppPanel, !self.showingSections {
                let launcher = QuickLauncherService.shared
                // The rail reads across its rows until it scrolls, in the
                // rows the open page leaves it below its header; the editing
                // grid keeps its own rows.
                let flow: QuickToolsSupport.GridFlow = launcher.isEditing
                    ? .rows(columns: NotchSupport.toolColumns)
                    : self.expandedGeometry.toolFlow(count: launcher.visibleItems.count)
                return launcher.handlePanelKey(event, flow: flow)
            }
            if event.type == .keyDown, event.window === self.panel, event.keyCode == 53 {
                // A level or timer duration being typed cancels on Escape by
                // itself, and the scratchpad's find bar closes on it; the
                // next one steps back.
                if let editor = self.panel?.firstResponder as? NSTextView, editor.isFieldEditor,
                   ((editor.delegate as AnyObject?) is MixerPercentNativeTextField
                    || (editor.delegate as AnyObject?) is NotchTimerNumberNativeField) { return event }
                if PlainTextEditor.findBarHasKeyboard(in: self.panel) { return event }
                self.stepBack()
                return nil
            }
            let click = clicks.contains(NSEvent.EventTypeMask(rawValue: 1 << event.type.rawValue))
            let islandWindow = self.ownsWindow(event.window)
            if click, islandWindow { self.clickedSinceOpening = true }
            if click, !islandWindow { self.clickedElsewhere() }
            return event
        }) { eventMonitors.append(token) }
    }

    /// The island stayed open for AirDrop's window; once it has sent or was
    /// cancelled, the island closes with it.
    func airDropDidFinish() {
        guard expanded, !showingSections, selected == .files, !ShelfSharePresenter.isSending else { return }
        collapse()
    }

    /// A screenshot preview closes through its controller, which keeps it
    /// while a share link is still being made.
    private func clickedElsewhere() {
        guard !keepsSurfaceOnClick,
              windowHost?.contains(NSEvent.mouseLocation) != true,
              !mirrors.values.contains(where: { $0.model.shown && $0.host.contains(NSEvent.mouseLocation) }),
              !Self.pointIsOverStatusItem(NSEvent.mouseLocation),
              !AssistiveKeyboard.ownsCocoaPoint(NSEvent.mouseLocation) else { return }
        if showsCapturePreview { captureDismiss?() } else { collapse() }
    }

    /// The panel and what hangs from it: a SwiftUI popover opened in the
    /// island is a child window, so a click in it is not a click away.
    private func ownsWindow(_ window: NSWindow?) -> Bool {
        guard let window, let panel else { return false }
        return sequence(first: window, next: { $0.parent }).contains { $0 === panel }
    }

    func pointerOverChildWindow(_ point: CGPoint) -> Bool {
        panel?.childWindows?.contains { $0.isVisible && $0.frame.contains(point) } == true
    }

    func removeEventMonitors() {
        eventMonitors.forEach(NSEvent.removeMonitor)
        eventMonitors.removeAll()
    }
}
