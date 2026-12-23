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
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000.1)
        let beats = [0, 0.05, 0.3, 0.6].map { GeneralPasteboardAccess.nextBeat(after: start.addingTimeInterval($0)) }
        suite.expect(Set(beats).count == 1 && beats[0] > start.addingTimeInterval(0.6)
                        && beats[0].timeIntervalSince(start) <= GeneralPasteboardAccess.pollInterval,
                     "two looks at the pasteboard fall on the same beat")
        let first = GeneralPasteboardAccess.pollTimer {}
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
        let second = GeneralPasteboardAccess.pollTimer {}
        defer { first.invalidate(); second.invalidate() }
        let apart = abs(first.fireDate.timeIntervalSince(second.fireDate))
            .truncatingRemainder(dividingBy: GeneralPasteboardAccess.pollInterval)
        suite.expect(min(apart, GeneralPasteboardAccess.pollInterval - apart) < 0.01,
                     "and so do their timers (\(apart) s apart)")
        suite.expect(first.timeInterval == 0.8 && first.tolerance == 0.25, "as often as before")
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
