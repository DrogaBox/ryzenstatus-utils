// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// The menu of a Dock preview card, with a notification center of its own: no
/// menu, panel or Dock is touched.
enum DockPreviewMenuTests {
    static func run(_ suite: TestSuite) {
        let center = NotificationCenter()
        let card = NSMenu(), other = NSMenu(), sub = NSMenu()
        card.addItem(withTitle: "More", action: nil, keyEquivalent: "").submenu = sub
        var opened = 0, closed = 0
        let watch = DockPreviewMenuWatch(center: center, ownsMenu: { $0 !== other },
                                         onBegin: { opened += 1 }, onEnd: { closed += 1 })
        func begin(_ menu: NSMenu) { center.post(name: NSMenu.didBeginTrackingNotification, object: menu) }
        func end(_ menu: NSMenu) { center.post(name: NSMenu.didEndTrackingNotification, object: menu) }

        begin(card)
        suite.expect(!watch.isTracking && opened == 0, "with no preview up nothing listens for menus")
        watch.start()
        watch.start()
        begin(other)
        begin(sub)
        suite.expect(!watch.isTracking && opened == 0, "another window's menu and a submenu do not hold the preview")
        begin(card)
        suite.expect(watch.isTracking && opened == 1, "the card's menu holds the preview, once")
        begin(sub)
        end(sub)
        end(other)
        suite.expect(watch.isTracking && closed == 0, "a submenu or another menu closing does not let go")
        end(card)
        suite.expect(!watch.isTracking && closed == 1, "closing the menu lets the preview go")

        begin(card)
        suite.expect(watch.stop() && !watch.isTracking && !watch.isWatching,
                     "a preview that ends under its menu says so and forgets it")
        end(card)
        begin(card)
        suite.expect(opened == 2 && closed == 1 && !watch.stop(), "and it hears nothing afterwards")

        let opens = DockPreviewMenuWatch.opensFromPanel
        suite.expect(opens(true, false, false, false), "a click in the panel opens the panel's menu")
        suite.expect(!opens(false, true, true, false), "a click in another window opens that window's menu")
        suite.expect(opens(nil, true, false, false) && opens(nil, false, true, false),
                     "with no event window the panel's own context click or menu decides")
        suite.expect(!opens(nil, false, false, false), "a missing event alone claims nothing")
        suite.expect(!opens(true, true, true, true), "a stale click cannot claim the main menu or another window's")

        wired(suite)
    }

    /// The service holds private windows and a tap, so what it does with the
    /// answer is read from its source.
    private static func wired(_ suite: TestSuite) {
        let source = SourceText.service("DockPreview/DockPreviewService.swift")
        suite.expect(source.contains("guard isRunning, !menuWatch.isTracking else { return }\n        switch type {"),
                     "pointer moves and clicks do not dismiss the preview under its menu")
        suite.expect(source.contains("if menuWatch.isTracking { return true }"),
                     "a menu click over a Dock icon is not a Dock click")
        suite.expect(source.contains("private func tearDownVisuals() {\n        stopMenuWatch()"),
                     "the listeners go with the preview")
    }
}
