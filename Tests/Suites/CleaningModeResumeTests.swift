// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// While Cleaning Mode locks the keyboard, a permission that changes must not
/// start again the features that would take the unlock keys.
enum CleaningModeResumeTests {
    static func run(_ suite: TestSuite) {
        let asked: [AppFeature] = [.scrollInverter, .keyboardDebounce, .switcher, .mouseClickDebounce,
                                   .middleClick, .mouseNavigation, .notch]
        suite.expect(CleaningModeManager.featuresToSync(asked, whileLocked: true) == [.scrollInverter, .switcher, .notch],
                     "locked, the features that stepped aside stay aside")
        suite.expect(CleaningModeManager.featuresToSync(asked, whileLocked: false) == asked,
                     "unlocked, every feature follows the permission")
        let delegate = PasteTargetTests.source("App/AppDelegate.swift")
        suite.expect(delegate.contains("CleaningModeManager.featuresToSync("),
                     "the change of permission goes through that filter")
    }
}
