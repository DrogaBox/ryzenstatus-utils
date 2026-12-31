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

        func pressed(_ receiver: CGWindowID?, _ windows: [[String: Any]], own: pid_t = 1) -> CGWindowID? {
            WindowServerSupport.windowCandidate(in: windows, at: CGPoint(x: 200, y: 110), receivingWindowID: receiver,
                                                ownProcessID: own, pidIsEligible: { _ in true })?.windowID
        }
        let overlay = window(40, 4, layer: 0)
        suite.expect(pressed(2, [overlay, behind]) == 2,
                     "a drag through an overlay that lets clicks through places the window under it")
        suite.expect(pressed(4, [overlay, behind]) == 4, "an overlay that takes the click is the window pressed")
        suite.expect(pressed(nil, [overlay, behind]) == 4 && pressed(9, [overlay, behind]) == 4,
                     "with no answer, or one that is not in the list, the frontmost window is used as before")
        suite.expect(pressed(4, [overlay, behind], own: 40) == 2, "our own window is still looked through")
        suite.expect(SourceText.service("WindowServerTrafficLightHitTest.swift")
                        .contains("receivingWindowID: WindowServerSupport.receivingWindow(at: point)"),
                     "the press asks macOS which window takes it")

        func candidate(floating: Bool) -> WindowServerWindowCandidate {
            WindowServerWindowCandidate(pid: 10, windowID: 1, frame: frame, isFloating: floating)
        }
        let finder = Defaults.finderBundleIdentifier, other = "com.example.player"
        func atThePress(_ bundle: String, floating: Bool) -> Bool {
            WindowServerSupport.mayPlace(candidate(floating: floating), bundleIdentifier: bundle)
        }
        suite.expect(atThePress(other, floating: false) && atThePress(finder, floating: true),
                     "a normal window and Finder's floating ones are followed")
        suite.expect(!atThePress(other, floating: true),
                     "another app's palette is let go of at the press, before its app is asked anything")
        func byItsWindow(_ bundle: String, _ subrole: String?, floating: Bool = true) -> Bool {
            WindowServerSupport.mayPlace(candidate(floating: floating), bundleIdentifier: bundle, subrole: subrole)
        }
        suite.expect(byItsWindow(finder, "Quick Look") && byItsWindow(other, nil, floating: false),
                     "Quick Look's window is placed, and so is a normal one whatever it says")
        suite.expect(!byItsWindow(finder, "AXFloatingWindow") && !byItsWindow(finder, nil)
                     && !byItsWindow(other, "Quick Look"),
                     "no other floating window is")
    }
}
