// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// Quit protection and the one app that is not quit with Command-Q.
enum FinderQuitTests {
    static func run(_ suite: TestSuite) {
        let finder = Defaults.finderBundleIdentifier
        func protects(_ shortcut: QuitProtectionShortcut, _ bundle: String) -> Bool {
            QuitProtectionSupport.protects(shortcut: shortcut, scope: .all, bundleIdentifier: bundle, exceptions: [])
        }
        suite.expect(!protects(.quit, finder), "Command-Q in Finder is left to macOS, which does nothing with it")
        suite.expect(protects(.close, finder), "closing a Finder window is still protected")
        suite.expect(protects(.quit, "com.example.app"), "and so is quitting every other app")
        suite.expect(!QuitProtectionSupport.usesNativeQuitRequest(for: .quit, bundleIdentifier: finder)
                     && QuitProtectionSupport.usesNativeQuitRequest(for: .quit, bundleIdentifier: "com.example.app"),
                     "Finder is never asked to quit")
        let service = SourceText.service("QuitProtection/QuitProtectionService.swift")
        suite.expect(!service.contains("QuitProtectionSupport.scopeAllows"), "both places that ask use the same rule")
    }
}
