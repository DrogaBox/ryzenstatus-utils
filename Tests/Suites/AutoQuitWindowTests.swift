// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import ApplicationServices
import Foundation

/// Whether an app still has a window, decided on made-up lists. No app is
/// watched, asked or closed here.
enum AutoQuitWindowTests {
    private typealias Support = AutoQuitSupport
    private typealias Evidence = AutoQuitSupport.WindowEvidence
    private static let appPID: pid_t = 11, helperPID: pid_t = 12

    static func run(_ suite: TestSuite) {
        testAnswers(suite)
        testEveryWindowIsVisited(suite)
        testMinimizedWindows(suite)
        testMissedRestore(suite)
        testHiddenSurfaces(suite)
        testStandardWindows(suite)
    }

    private static func window(owner: pid_t = appPID, id: CGWindowID? = 7, isOnScreen: Bool = false,
                               layer: Int = 0) -> [String: Any] {
        var row: [String: Any] = [kCGWindowOwnerPID as String: owner, kCGWindowLayer as String: layer,
                                  kCGWindowAlpha as String: 1.0, kCGWindowIsOnscreen as String: isOnScreen,
                                  kCGWindowBounds as String: ["Width": 400.0, "Height": 300.0]]
        if let id { row[kCGWindowNumber as String] = id }
        return row
    }

    /// Desktops 3 and 4 are showing.
    private static func serverHasWindow(_ windows: [[String: Any]], minimized: Bool? = false,
                                        spaces: [UInt64]? = [3], beforeQuit: Bool = true) -> Bool {
        Support.windowListHasUserWindow(windows, pid: appPID, countsEverythingShown: beforeQuit,
                                        processDrawsForApp: { _ in false }, windowIsMinimized: { _ in minimized },
                                        visibleSpaces: { [3, 4] }, windowSpaces: { _ in spaces })
    }

    private static func testAnswers(_ suite: TestSuite) {
        var asked = 0
        for evidence in [Evidence(status: .cannotComplete, decodedList: false), Evidence(status: .apiDisabled, decodedList: false),
                         Evidence(status: .invalidUIElement, decodedList: false), Evidence(status: .success, decodedList: false),
                         .present] {
            suite.expect(evidence.keepsAppAlive { _ in asked += 1; return false } && asked == 0,
                         "an app that did not answer, or still has a window, is not closed")
        }
        let empty = Evidence(status: .success, decodedList: true)
        suite.expect(!empty.keepsAppAlive { _ in false }, "an app with no window left is closed")
        suite.expect(empty.keepsAppAlive { _ in true } && empty.keepsAppAlive { _ in nil },
                     "unless macOS still shows a window or could not say")
        for status in [AXError.noValue, .attributeUnsupported, .notImplemented] {
            let evidence = Evidence(status: status, decodedList: false)
            var needsTag: Bool?
            suite.expect(!evidence.keepsAppAlive { needsTag = $0; return false } && needsTag == true,
                         "an app that keeps no list is closed on macOS's word, with proof that nothing is minimized")
            suite.expect(evidence.keepsAppAlive { _ in serverHasWindow([window()], minimized: nil) },
                         "and stays while macOS has a surface it cannot explain")
        }
    }

    private static func testEveryWindowIsVisited(_ suite: TestSuite) {
        // The first window settles this check, but the one behind it is
        // minimized and the next list can leave it out.
        for first in [Evidence.present, .uncertain] {
            var seen: [Int] = []
            let evidence = Evidence.scan(status: .success, listed: [1, 2], fallback: { _, _ in nil }) { window, evidence in
                seen.append(window)
                if window == 1 { evidence = first }
            }
            suite.expect(seen == [1, 2] && evidence.keepsAppAlive { _ in false }, "a window that is still there does not hide the next one")
        }
        var fallbacks: [Int] = []
        let failed = Evidence.scan(status: .cannotComplete, listed: [Int]?.none, fallback: { attribute, _ in
            attribute == kAXMainWindowAttribute as String ? 1 : 2
        }) { window, _ in fallbacks.append(window) }
        suite.expect(fallbacks == [1, 2] && failed.keepsAppAlive { _ in false },
                     "a list that failed is not taken as no windows")
        let halfway = Evidence.scan(status: .success, listed: [Int](), fallback: { _, failed in failed(); return nil }) { _, _ in }
        suite.expect(halfway.keepsAppAlive { _ in false }, "nor is an empty one when the main window did not answer")
    }

    private static func testMinimizedWindows(_ suite: TestSuite) {
        let older = NSObject(), newer = NSObject()
        for id: CGWindowID? in [nil, 7] {
            var tracked = Support.MinimizedWindows<NSObject>()
            let added = tracked.record(older, id: id)
            tracked.record(newer, id: id)
            suite.expect(added && !tracked.record(newer, id: 8), "a window is remembered once")
            tracked.remove(older)
            tracked.remove(older)
            suite.expect(tracked.contains(newer) && !tracked.contains(older),
                         "closing one minimized window does not forget another with the same or no number")
            tracked.remove(newer)
            suite.expect(tracked.entries.isEmpty, "and each one can be forgotten")
        }
    }

    private static func testMissedRestore(_ suite: TestSuite) {
        func confirms(_ row: [String: Any], tag: Bool? = false) -> Bool {
            Support.confirmsRestore(windowID: 7, pid: appPID, windows: [row], minimized: tag)
        }
        suite.expect(confirms(window(isOnScreen: true)), "a window back in sight is no longer minimized")
        suite.expect(!confirms(window(isOnScreen: true), tag: nil) && !confirms(window(isOnScreen: true), tag: true)
                     && !confirms(window()) && !confirms(window(owner: helperPID, isOnScreen: true))
                     && !confirms(window(id: 8, isOnScreen: true)),
                     "any doubt keeps it, and its app open")
    }

    private static func testHiddenSurfaces(_ suite: TestSuite) {
        suite.expect(!serverHasWindow([window()]), "a window the app only hid on closing lets it quit")
        suite.expect(!serverHasWindow([window()], spaces: []), "so does a leftover on no desktop")
        suite.expect(serverHasWindow([window()], minimized: true) && serverHasWindow([window()], minimized: nil),
                     "a minimized one, or one that may be, does not")
        suite.expect(serverHasWindow([window()], spaces: [5]) && serverHasWindow([window()], spaces: nil),
                     "nor does one on another desktop or on an unknown one")
        for id: CGWindowID? in [nil, kCGNullWindowID] {
            suite.expect(serverHasWindow([window(id: id)]) && !serverHasWindow([window(id: id)], beforeQuit: false),
                         "a surface without a number keeps an app open, but does not prove that it had a window")
        }
        // Before macOS 26 there is no minimized mark, and no answer kept every
        // app that hides its window open.
        if #unavailable(macOS 26.0) {
            suite.expect(SpaceWindowBridge.isMinimized(.max - 1) == false, "macOS 14 and 15 leave the decision to the app's own list")
        }
        suite.expect(SpaceWindowBridge.minimizedState(of: .max - 1) == nil, "a window nobody knows has no known state")
    }

    private static func testStandardWindows(_ suite: TestSuite) {
        func standard(role: String? = "AXLayoutArea", subrole: String? = "AXDialog", minimized: Bool? = true,
                      owner: pid_t? = appPID, app: String? = "com.adobe.PremierePro.26") -> Bool? {
            Support.isStandardWindow(minimized: minimized, role: role, subrole: subrole, ownerPID: owner,
                                     appPID: appPID, bundleIdentifier: app)
        }
        suite.expect(standard(role: "AXWindow", subrole: "AXStandardWindow", minimized: false) == true
                     && standard(role: "AXWindow", subrole: nil, minimized: false) == true
                     && standard(role: "AXWindow", app: nil) == true, "ordinary and minimized windows count")
        suite.expect(standard() == true, "so does a video editor's minimized project")
        suite.expect(standard(app: "com.example.Editor") == false && standard(owner: helperPID) == false
                     && standard(role: "AXGroup") == false && standard(minimized: false) == false,
                     "dialogs, helpers and other apps' panels do not")
        suite.expect(standard(role: nil) == nil && standard(minimized: nil) == nil && standard(subrole: nil, minimized: false) == nil
                     && standard(owner: nil) == nil && standard(app: nil) == nil,
                     "what could not be read is not a closed window")
    }
}
