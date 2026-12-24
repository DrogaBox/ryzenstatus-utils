// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import CoreGraphics
import Foundation

/// Snapping a Quick Look window, which floats over the others.
enum QuickLookSnapTests {
    static func run(_ suite: TestSuite) {
        let frame = CGRect(x: 100, y: 100, width: 600, height: 400)
        func window(_ pid: pid_t, _ number: CGWindowID, layer: Int) -> [String: Any] {
            [kCGWindowBounds as String: frame.dictionaryRepresentation, kCGWindowLayer as String: NSNumber(value: layer),
             kCGWindowOwnerPID as String: NSNumber(value: pid), kCGWindowNumber as String: NSNumber(value: number)]
        }
        func hit(_ windows: [[String: Any]]) -> WindowServerWindowCandidate? {
            WindowServerSupport.windowCandidate(in: windows, at: CGPoint(x: 200, y: 110), ownProcessID: 1,
                                                pidIsEligible: { _ in true })
        }
        let floating = Int(CGWindowLevelForKey(.floatingWindow))
        let behind = window(20, 2, layer: 0)
        suite.expect(hit([window(30, 3, layer: 25), window(10, 1, layer: floating), behind])
                     == WindowServerWindowCandidate(pid: 10, windowID: 1, frame: frame, isFloating: true),
                     "a floating window is the one under the pointer, not the window behind it")
        suite.expect(hit([behind]) == WindowServerWindowCandidate(pid: 20, windowID: 2, frame: frame, isFloating: false),
                     "a normal window is found as before")
        suite.expect(hit([window(30, 3, layer: 25)]) == nil, "menus and overlays are never placed")

        let service = SourceText.service("WindowLayout/WindowLayoutService.swift")
        suite.expect(service.contains("guard !pressCandidate.isFloating\n                || (app.bundleIdentifier == \"com.apple.finder\""),
                     "of the floating windows only Quick Look's is placed")
    }
}
