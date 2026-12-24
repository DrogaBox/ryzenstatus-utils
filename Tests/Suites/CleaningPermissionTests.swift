// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// A permission that changes while the keyboard is locked for cleaning.
enum CleaningPermissionTests {
    static func run(_ suite: TestSuite) {
        let all: [AppFeature] = [.switcher, .keyboardDebounce, .mouseClickDebounce, .middleClick, .mouseNavigation, .notch]
        suite.expect(CleaningModeManager.featuresToSync(all, whileCleaning: true) == [.switcher, .notch],
                     "what cleaning stood down stays down until it ends")
        suite.expect(CleaningModeManager.featuresToSync(all, whileCleaning: false) == all,
                     "and everything starts as usual the rest of the time")
        let manager = SourceText.service("CleaningMode/CleaningModeManager.swift")
        for (feature, service) in [(AppFeature.keyboardDebounce, "KeyboardDebounceService"),
                                   (.mouseClickDebounce, "MouseClickDebounceService"),
                                   (.middleClick, "MiddleClickService"), (.mouseNavigation, "MouseNavigationService")] {
            suite.expect(CleaningModeManager.suspendedFeatures.contains(feature)
                         && manager.contains("\(service).shared.suspend()")
                         && manager.contains("\(service).shared.syncWithPreferences()"),
                         "\(service) is stood down and brought back")
        }
        suite.expect(manager.components(separatedBy: "Service.shared.suspend()").count - 1
                     == CleaningModeManager.suspendedFeatures.count, "and no other is left out of the list")
        suite.expect(SourceText.file("App/AppDelegate.swift")
            .contains("FeatureRuntime.shared.sync(CleaningModeManager.featuresToSync(["),
                     "a change of the Accessibility permission goes through it")
    }
}
