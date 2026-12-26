// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import CoreGraphics
import Foundation

/// Quit protection and the one app that is not quit with Command-Q.
enum FinderQuitTests {
    static func run(_ suite: TestSuite) {
        let finder = Defaults.finderBundleIdentifier
        func protects(_ shortcut: QuitProtectionShortcut, _ bundle: String, scope: QuitProtectionScope = .all,
                      exceptions: [String] = [], finderQuits: Bool = false) -> Bool {
            QuitProtectionSupport.protects(shortcut: shortcut, scope: scope, bundleIdentifier: bundle,
                                           exceptions: exceptions, finderQuits: finderQuits)
        }
        suite.expect(!protects(.quit, finder), "Command-Q in Finder is left to macOS, which does nothing with it")
        suite.expect(protects(.close, finder), "closing a Finder window is still protected")
        suite.expect(protects(.quit, "com.example.app"), "and so is quitting every other app")
        suite.expect(!QuitProtectionSupport.usesNativeQuitRequest(for: .quit, bundleIdentifier: finder)
                     && QuitProtectionSupport.usesNativeQuitRequest(for: .quit, bundleIdentifier: "com.example.app"),
                     "Finder is never asked to quit")
        suite.expect(protects(.quit, finder, finderQuits: true) && protects(.close, finder, finderQuits: true)
                     && !protects(.quit, finder, scope: .allExceptSelected, exceptions: [finder], finderQuits: true)
                     && protects(.quit, finder, scope: .selectedOnly, exceptions: [finder], finderQuits: true)
                     && !protects(.quit, finder, scope: .selectedOnly, finderQuits: true),
                     "with its hidden Quit item, Finder is confirmed like any other app, and can be left out like one")
        suite.expect(QuickTogglesSupport.sanitizedQuitAllExceptions([]).contains(finder)
                     && QuickTogglesSupport.sanitizedQuitAllExceptions(["com.example.app"]).contains(finder),
                     "and quitting all the apps never includes it")
        keys(suite)
    }

    /// The whole way of a key with Finder in front. The presses go to `posted`
    /// and never to the Mac running this, and no Finder is named to be quit.
    private static func keys(_ suite: TestSuite) {
        let defaults = UserDefaults.standard
        let keys = [DefaultsKey.quitProtectionCloseEnabled, DefaultsKey.quitProtectionQuitEnabled,
                    DefaultsKey.quitProtectionQuitMode, DefaultsKey.quitProtectionQuitExtraModifier,
                    DefaultsKey.quitProtectionQuitShowFeedback, DefaultsKey.quitProtectionQuitScope]
        let before = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, before) { defaults.set(value, forKey: key) } }
        defaults.set(false, forKey: DefaultsKey.quitProtectionCloseEnabled)
        defaults.set(true, forKey: DefaultsKey.quitProtectionQuitEnabled)
        defaults.set(false, forKey: DefaultsKey.quitProtectionQuitShowFeedback)
        defaults.set(QuitProtectionExtraModifier.shift.rawValue, forKey: DefaultsKey.quitProtectionQuitExtraModifier)

        GlobalShortcut.refreshLayoutLabels()
        let q = CGKeyCode((Int64(0)...127).first { GlobalShortcut.layoutKeyLabel(for: $0, usesCommand: true) == "Q" } ?? 12)
        var posted: [CGEvent] = []
        /// How many times somebody asked whether Finder has its Quit item.
        var asked = 0
        /// Whether a press and its release reached the app in front.
        func passes(_ flags: CGEventFlags, mode: QuitProtectionMode, scope: QuitProtectionScope = .all,
                    app: String = Defaults.finderBundleIdentifier, finderQuits: Bool = false) -> (down: Bool?, up: Bool?) {
            defaults.set(mode.rawValue, forKey: DefaultsKey.quitProtectionQuitMode)
            defaults.set(scope.rawValue, forKey: DefaultsKey.quitProtectionQuitScope)
            let chain = FakeTapChain()
            let service = QuitProtectionService(tapCreation: chain.creation, post: { posted.append($0) },
                                                frontmostApp: { .init(bundleIdentifier: app, processIdentifier: nil) },
                                                finderQuits: { asked += 1; return finderQuits })
            service.start()
            defer { service.suspend() }
            return (chain.sendWithMainFree(.keyDown, FakeTapChain.key(q, flags: flags)),
                    chain.sendWithMainFree(.keyUp, FakeTapChain.key(q, down: false, flags: flags)))
        }
        for mode in QuitProtectionMode.allCases {
            suite.expect(passes(.maskCommand, mode: mode) == (true, true) && posted.isEmpty,
                         "Command-Q in Finder goes on to macOS (\(mode.rawValue))")
            suite.expect(passes(.maskCommand, mode: mode, app: "com.example.app").down == false && posted.isEmpty,
                         "in any other app it waits for its confirmation (\(mode.rawValue))")
        }
        suite.expect(asked == QuitProtectionMode.allCases.count, "only a press in Finder asks whether it can be quit (\(asked))")
        for mode in QuitProtectionMode.allCases {
            suite.expect(passes(.maskCommand, mode: mode, finderQuits: true).down == false && posted.isEmpty,
                         "with its hidden Quit item it waits in Finder too (\(mode.rawValue))")
            suite.expect(passes(.maskCommand, mode: mode, scope: .selectedOnly, finderQuits: true) == (true, true) && posted.isEmpty,
                         "unless Finder is not one of the apps it covers (\(mode.rawValue))")
        }
        let chord: CGEventFlags = [.maskCommand, .maskShift]
        suite.expect(passes(chord, mode: .extraModifier) == (false, false) && posted.isEmpty,
                     "Shift-Command-Q, when it is what quits an app, does not log out from Finder")
        suite.expect(passes(chord, mode: .hold) == (true, true) && passes(chord, mode: .doublePress) == (true, true),
                     "and otherwise it is the one macOS has")
        suite.expect(passes([.maskCommand, .maskControl], mode: .extraModifier) == (true, true),
                     "so is a combination with another modifier")
        suite.expect(passes(chord, mode: .extraModifier, scope: .selectedOnly) == (true, true),
                     "or with Finder out of the apps it covers")
        suite.expect(passes(chord, mode: .extraModifier, app: "com.example.app").down == false && posted.count == 2,
                     "in another app it still quits (\(posted.count))")
        suite.expect(passes(chord, mode: .extraModifier, finderQuits: true).down == false && posted.count == 4,
                     "and in a Finder that can be quit, the press goes to it (\(posted.count))")
    }
}
