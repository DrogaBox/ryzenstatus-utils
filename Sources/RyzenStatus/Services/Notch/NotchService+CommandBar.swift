// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// The Command Bar inside the island.
extension NotchService {
    /// Where a drop for the Command Bar leaves the closed island: its visible
    /// shape on screen, a capsule without the margins it floats in, or nil
    /// when the island cannot show one. The bar opens on the display the
    /// pointer is on, so the island must be there.
    func commandBarDropSource() -> CGRect? {
        guard acceptsSystemFeedback, !hiddenUntilHover, !fullscreenCompact, !expanded, captureControls == nil,
              panel?.isVisible == true, let frame = windowHost?.visibleFrame, !frame.isEmpty,
              // The top pixel row is the screen's too, where CGRect.contains says no.
              NSMouseInRect(NSEvent.mouseLocation, geometry.screen, false) else { return nil }
        let gap = geometry.floatingGap ?? 0
        return frame.insetBy(dx: 0, dy: min(gap, frame.height / 2 - 1))
    }

    /// Opens the island around the Command Bar and hands over its panel,
    /// which then holds the keyboard. Nil when the island cannot open here.
    @MainActor
    func presentCommandBar() -> NSPanel? {
        guard NotchSupport.isEnabled(), acceptsUserInteraction, !hiddenInFullscreen, captureControls == nil,
              !heldDrag, NSMouseInRect(NSEvent.mouseLocation, geometry.screen, false), let panel else { return nil }
        // The keyboard first, before the island changes shape, so keys typed
        // right after the shortcut wait here for the bar's field.
        panel.acceptsKeyFocus = true
        panel.makeKey()
        (NSApp.delegate as? AppDelegate)?.closePopover(preservingNotch: true)
        hoverState.open()
        hoverWork?.cancel()
        if !expanded { removeHoverExitMonitors() }
        mutatePresentation(transitionContent: expanded ? .replace : .reveal) {
            showingCommandBar = true
            showingAppPanel = false
            showingSections = false
            selectedMetric = nil
            peeking = false
            openedByHover = false
            expanded = true
            if notice?.notificationID != nil { noticeWork?.cancel(); noticeWork = nil; notice = nil; noticeExpanded = false }
        }
        inside = windowHost?.containsHover(NSEvent.mouseLocation) == true
        installEventMonitors()
        syncVisibleConsumers()
        panel.makeKey()
        return panel
    }

    /// Puts `window` just under the island's, so what grows out of its edge
    /// comes from behind it, and what rises into it goes behind it.
    func orderBelowIsland(_ window: NSWindow) {
        guard let panel, panel.isVisible else { window.orderFrontRegardless(); return }
        window.order(.below, relativeTo: panel.windowNumber)
    }

    /// The bar closed itself, and the island closes with it.
    func dismissCommandBar() {
        guard showingCommandBar else { return }
        collapse()
    }

    /// The island closed around the bar, from a click away or a page opened
    /// in its place, and the bar closes too.
    func commandBarDidClose() {
        commandBarHeight = nil
        measuredCommandBarHeight = nil
        CommandBarService.shared.islandDidClose()
    }

    func updateCommandBarHeight(_ height: CGFloat) {
        guard showingCommandBar, height.isFinite, height > 0 else { return }
        let measured = ceil(height)
        guard (measuredCommandBarHeight ?? commandBarHeight) != measured else { return }
        let waiting = measuredCommandBarHeight != nil
        measuredCommandBarHeight = measured
        guard !waiting else { return }
        // SwiftUI measures the bar while it draws the rows, and a resize asked
        // for here reaches the screen only with them, tens of milliseconds
        // later: the opening island then jumped back to where it had been.
        // On the next turn of the main loop the resize goes out at once.
        DispatchQueue.main.async { [weak self] in
            guard let self, let measured = self.measuredCommandBarHeight else { return }
            self.measuredCommandBarHeight = nil
            guard self.showingCommandBar, self.commandBarHeight != measured else { return }
            self.commandBarHeight = measured
            self.refreshPresentation()
        }
    }
}
