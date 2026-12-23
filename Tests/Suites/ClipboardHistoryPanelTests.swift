// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// How the windows that list copies open.
enum ClipboardHistoryPanelTests {
    static func run(_ suite: TestSuite) {
        let bar = (try? String(contentsOfFile: "Sources/RyzenStatus/Services/CommandBar/CommandBarService.swift",
                               encoding: .utf8)) ?? ""
        let opening = bar.components(separatedBy: "private func show(promptingFor stableKey: String?")
            .dropFirst().first?.components(separatedBy: "private func beginPresentation()").first ?? ""
        let read = opening.range(of: "ClipboardHistoryService.shared.readPendingCopy()")
        let claim = opening.range(of: "claimKeyboard(with: panel)")
        suite.expect(read != nil && claim != nil && read!.lowerBound < claim!.lowerBound,
                     "the bar asks for the last copy before it takes the keyboard")
        level(suite)
        reopening(suite)
    }

    /// Never ordered in, so nothing shows on screen.
    private static func makePanel(_ frame: NSRect) -> ClipboardShelfPanel {
        let panel = ClipboardShelfPanel(contentRect: frame, styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel],
                                        backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        return panel
    }

    private static func level(_ suite: TestSuite) {
        let level = makePanel(NSRect(x: 0, y: 0, width: 300, height: 200)).level
        suite.expect(level > .floating && level > .statusBar && level > .mainMenu,
                     "the history opens above floating windows and the Dock")
        suite.expect(level < .popUpMenu, "and below its own menus")
        let service = (try? String(contentsOfFile: "Sources/RyzenStatus/Services/Clipboard/ClipboardHistoryService.swift",
                                   encoding: .utf8)) ?? "panel.level = "
        suite.expect(!service.contains("panel.level = "), "in either layout")
    }

    private static func reopening(_ suite: TestSuite) {
        func slideThenPlace(stopping: Bool) -> (placed: NSRect, ended: NSRect) {
            let panel = makePanel(NSRect(x: 100, y: 300, width: 300, height: 200))
            panel.allowsFrameBelowScreen = true
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.2
                panel.animator().setFrame(panel.frame.offsetBy(dx: 0, dy: -500), display: false)
            }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
            if stopping { panel.stopSliding() }
            let placed = NSRect(x: 200, y: 400, width: 280, height: 180)
            panel.setFrame(placed, display: false)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.4))
            return (placed, panel.frame)
        }
        // A busy Mac can finish the slide before the window is placed.
        let goesOn = (1...4).contains { _ in
            let old = slideThenPlace(stopping: false)
            return old.ended != old.placed
        }
        suite.expect(goesOn, "a slide goes on after the window is placed again")
        let new = slideThenPlace(stopping: true)
        suite.expect(new.ended == new.placed, "unless it is stopped first (got \(new.ended))")
    }
}
