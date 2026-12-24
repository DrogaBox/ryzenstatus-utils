// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// What the app itself puts over other apps' full-screen Spaces.
enum FullScreenOverlayTests {
    static func run(_ suite: TestSuite) {
        let behavior = NSWindow.CollectionBehavior.messageOnEveryDesktop
        suite.expect(behavior.contains([.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary])
                     && !behavior.contains(.stationary),
                     "a message about the app in front follows it to any desktop")
        // Made and never put on screen.
        let hud = QuitProtectionHUD.makePanel()
        suite.expect(hud.collectionBehavior == behavior && hud.level == .screenSaver && !hud.isVisible
                     && hud.styleMask.contains(.nonactivatingPanel) && !hud.hidesOnDeactivate,
                     "the quit confirmation shows where the brightness one does")

        suite.expect(SwitcherSupport.listsLayer(0, isOwnFloatingWindow: false)
                     && !SwitcherSupport.listsLayer(3, isOwnFloatingWindow: false),
                     "the switcher lists the normal layer")
        suite.expect(SwitcherSupport.listsLayer(3, isOwnFloatingWindow: true),
                     "and the capture editor when it floats over a full-screen app")
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        ScreenshotEditorController.setFloating(true, window)
        suite.expect(window.level == .floating && window.identifier == WindowEnumerator.switchableFloatingIdentifier,
                     "the editor floats above a Split View and says so to the switcher")
        suite.expect(!WindowEnumerator.isSwitchableFloating(window), "which never lists one that is not on screen")
        ScreenshotEditorController.setFloating(false, window)
        suite.expect(window.level == .normal && window.identifier == nil,
                     "on a desktop it is a window like the others")
    }
}
