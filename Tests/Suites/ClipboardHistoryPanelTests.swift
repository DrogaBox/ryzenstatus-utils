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
        let gate = opening.range(of: "AppFeature.clipboardHistory.isAvailable")
        suite.expect(gate != nil && read != nil && gate!.upperBound < read!.lowerBound,
                     "and leaves the history alone while the feature is off")
        level(suite)
        reopening(suite)
        beat(suite)
    }

    /// History and the link cleaner look at the pasteboard together, however
    /// far apart they were switched on.
    private static func beat(_ suite: TestSuite) {
        let interval = GeneralPasteboardAccess.pollInterval
        func apart(_ one: Timer, _ other: Timer) -> TimeInterval {
            let apart = abs(one.fireDate.timeIntervalSince(other.fireDate)).truncatingRemainder(dividingBy: interval)
            return min(apart, interval - apart)
        }
        let first = GeneralPasteboardAccess.pollTimer {}
        let waits = first.fireDate.timeIntervalSinceNow
        suite.expect(waits > 0.5 && waits <= interval, "the first look comes an interval later (\(waits) s)")
        suite.expect(first.timeInterval == 0.8 && first.tolerance == 0.25, "as often as before")
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
        let second = GeneralPasteboardAccess.pollTimer {}
        suite.expect(apart(first, second) < 0.01, "a second one falls in with it (\(apart(first, second)) s apart)")
        // What a sleep does: the timers keep their pace, the clock does not.
        for timer in [first, second] { timer.fireDate = timer.fireDate.addingTimeInterval(0.37) }
        second.invalidate()
        let third = GeneralPasteboardAccess.pollTimer {}
        suite.expect(apart(first, third) < 0.01, "after a sleep too (\(apart(first, third)) s apart)")
        first.invalidate()
        let fourth = GeneralPasteboardAccess.pollTimer {}
        suite.expect(apart(third, fourth) < 0.01, "whichever of them was switched off")
        third.invalidate()
        fourth.invalidate()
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
