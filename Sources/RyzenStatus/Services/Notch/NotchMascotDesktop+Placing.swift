// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// Where it stands, and its window.
extension NotchMascotDesktop {
    var figureAspect: CGFloat { look.style.sprite?.aspect ?? 1 }

    /// The body's box on screen.
    var figureFrame: CGRect {
        let width = size * figureAspect
        return CGRect(x: body.position.x - width / 2, y: body.position.y, width: width, height: size)
    }

    var figureCenter: CGPoint { CGPoint(x: body.position.x, y: body.position.y + size / 2) }
    /// The part of the body that shows: above the window's edge while it
    /// hides behind one.
    var shownFigureFrame: CGRect {
        var frame = figureFrame
        guard peekDepth > 0 else { return frame }
        frame.origin.y += peekDepth
        frame.size.height = max(0, frame.height - peekDepth)
        return frame
    }

    /// Whether a point in this window falls within the companion's interactive figure.
    func containsFigure(atWindowPoint point: CGPoint) -> Bool {
        guard isOut, !isHoming, !fusedAway, let panel else { return false }
        let screenPoint = panel.convertPoint(toScreen: point)
        let figure = shownFigureFrame.insetBy(dx: -4, dy: -4)
        return figure.contains(screenPoint)
    }

    func place() {
        placeFigure(center: figureCenter, scale: 1)
        applyClip()
    }
    /// Hiding behind a window, only what is above its edge is drawn.
    private func applyClip() {
        guard let stage, let panel, peekDepth > 0 || clipped else { return }
        let window = NotchMascotRoam.windowSize(for: size)
        let center = CGPoint(x: window.width / 2, y: window.height - NotchMascotRoam.footInset(for: size) - size / 2)
        guard peekDepth > 0 else {
            clipped = false
            stage.host.place(at: center, visible: nil)
            return
        }
        // The edge's height in the window, counted down from its top as the
        // companion's view counts.
        let cut = window.height - (body.position.y + peekDepth - panel.frame.minY)
        stage.host.place(at: center, visible: [CGRect(x: -window.width, y: -window.height,
                                                      width: window.width * 3, height: window.height + cut)])
        clipped = true
    }

    /// Moves the window so the figure's centre is at `center` while it is
    /// drawn `scale` times its size about the window's middle.
    func placeFigure(center: CGPoint, scale: CGFloat) {
        guard let panel else { return }
        let window = NotchMascotRoam.windowSize(for: size)
        // The figure's centre above the window's middle, unscaled.
        let rise = NotchMascotRoam.footInset(for: size) + size / 2 - window.height / 2
        let origin = CGPoint(x: (center.x - window.width / 2).rounded(),
                             y: (center.y - window.height / 2 - rise * scale).rounded())
        if panel.frame.origin != origin { panel.setFrameOrigin(origin) }
    }

    /// The screen under `point`, else the nearest one; nil only while a
    /// display change leaves none.
    func screen(for point: CGPoint) -> NSScreen? {
        let screens = NSScreen.screens
        return NotchMascotRoam.screenIndex(for: point, in: screens.map(\.frame)).map { screens[$0] }
    }

    /// Where it may be on the screen under `point`: above the Dock and below
    /// the menu bar. With no screen for a moment, where it last was.
    func area(for point: CGPoint) -> CGRect {
        guard let area = screen(for: point)?.visibleFrame else { return lastArea }
        lastArea = area
        return area
    }

    /// `point` moved onto the screen nearest it, the whole body on it.
    func keptOnScreen(_ point: CGPoint) -> CGPoint {
        let area = self.area(for: point)
        let half = size * figureAspect / 2
        return CGPoint(x: min(max(area.minX + half, area.maxX - half), max(area.minX + half, point.x)),
                       y: min(max(area.minY, area.maxY - size), max(area.minY, point.y)))
    }

    /// Held, it may go anywhere on a screen.
    func clampedToScreens(_ point: CGPoint) -> CGPoint {
        guard !NSScreen.screens.contains(where: { $0.frame.contains(point) }) else { return point }
        let frame = screen(for: point)?.frame ?? area(for: point)
        return CGPoint(x: min(frame.maxX, max(frame.minX, point.x)), y: min(frame.maxY - size, max(frame.minY, point.y)))
    }


    func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = NotchPanel.overlayCollectionBehavior
        panel.acceptsMouseMovedEvents = true
        panel.setAccessibilityElement(false)
        self.panel = panel
        return panel
    }

    func makeStage(in panel: NSPanel) -> NotchMascotDesktopView {
        let stage = NotchMascotDesktopView(frame: CGRect(origin: .zero, size: NotchMascotRoam.windowSize(for: size)))
        stage.controller = self
        stage.host.followsAutomation = true
        stage.host.followsPointer = true
        // Out of the island, a figure that is only a head walks on a body.
        stage.host.mascot.growsBody = true
        stage.acceptDrops()
        panel.contentView = stage
        self.stage = stage
        return stage
    }
}
