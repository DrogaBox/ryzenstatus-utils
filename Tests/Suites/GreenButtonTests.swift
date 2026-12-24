// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import CoreGraphics

/// Which press on a green button the app answers for.
enum GreenButtonTests {
    static func run(_ suite: TestSuite) {
        let drawn = WindowMaximizerSupport.greenButtonAllowsNativeFallback
        suite.expect(drawn("AXZoomButton") == true && drawn("AXFullScreenButton") == false,
                     "a green button the app draws itself is known by its subrole, and only a zoom button may be pressed for it")
        suite.expect(drawn("AXCloseButton") == nil && drawn("AXMinimizeButton") == nil && drawn(nil) == nil,
                     "the red and yellow buttons, or one with no subrole, are not taken for it")

        let leaves = WindowMaximizerSupport.leavesGreenButtonToSystem
        suite.expect(leaves([[1], [8]], [8]) && leaves([[8], []], [8, 9]),
                     "leaving full screen with the green button does not maximize the window too")
        suite.expect(!leaves([[1], [1]], [8]) && !leaves([[1, 8]], [8]) && !leaves([[], []], [8]) && !leaves([[1]], []),
                     "a window on a desktop, on every desktop or on an unknown one still maximizes")

        let source = SourceText.service("WindowMaximizer.swift")
        suite.expect(source.contains("greenButtonFrame(in: window, under: element, containing: point)")
                     && source.contains("!isOnFullscreenSpace([candidate.windowID, windowID])"),
                     "a press asks both")
    }
}
