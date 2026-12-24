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
        let hud = SourceText.file("UI/QuitProtection/QuitProtectionHUD.swift")
        suite.expect(hud.contains("panel.collectionBehavior = .messageOnEveryDesktop")
                     && hud.contains("panel.level = .screenSaver"),
                     "the quit confirmation shows where the brightness one does")

        suite.expect(SwitcherSupport.listsLayer(0, isOwnFloatingWindow: false)
                     && !SwitcherSupport.listsLayer(3, isOwnFloatingWindow: false),
                     "the switcher lists the normal layer")
        suite.expect(SwitcherSupport.listsLayer(3, isOwnFloatingWindow: true),
                     "and the capture editor when it floats over a full-screen app")
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.identifier = WindowEnumerator.switchableFloatingIdentifier
        suite.expect(!WindowEnumerator.isSwitchableFloating(window), "never one that is not on screen")
        let editor = SourceText.service("QuickTools/ScreenshotEditorController.swift")
        suite.expect(editor.contains("if overFullScreenSpace {\n            window.level = .floating"),
                     "the editor opens above a Split View")
        suite.expect(editor.contains("window.level = .normal\n        window.identifier = nil"),
                     "and stops floating once it is on a desktop")
    }
}
