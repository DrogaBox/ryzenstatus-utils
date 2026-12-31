// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import Foundation

/// Which windows the switcher lists, how often it reads them and how it reaches
/// one. Other apps' windows are never touched here.
enum SwitcherWindowRulesTests {
    private typealias Support = SwitcherSupport

    static func run(_ suite: TestSuite) {
        testCloseTargets(suite)
        testTitleBursts(suite)
        testProhibitedHelpers(suite)
        testStaleMinimizedClaim(suite)
        testLayoutAreaWindows(suite)
        testOverlays(suite)
        testOmittedWindows(suite)
        testFirstScan(suite)
        testHiddenWindowSearch(suite)
        testLeavingDuringTheSearch(suite)
    }

    // MARK: - Closing

    private static func item(pid: pid_t, windowID: CGWindowID, owner: pid_t? = nil) -> SwitcherItem {
        SwitcherItem.window(id: windowID, title: "Window", appName: "App", pid: pid,
                            windowOwnerPID: owner, isOnScreen: true, frame: CGRect(x: 0, y: 0, width: 400, height: 300))
    }

    private static func testCloseTargets(_ suite: TestSuite) {
        guard let app = NSWorkspace.shared.runningApplications.first(where: { !$0.isTerminated && $0.processIdentifier > 0 }) else {
            return suite.expect(false, "some app is running")
        }
        let pid = app.processIdentifier
        let first = item(pid: pid, windowID: 41)
        let targets = SwitcherCloseTarget.targets(for: [first, item(pid: .max, windowID: 42)])
        guard let target = targets[first.id] else { return suite.expect(false, "a running app can be closed") }
        suite.expect(targets.count == 1, "a window whose app is gone has nothing to close")
        suite.expect(target.matches(first)
                     && !target.matches(item(pid: pid, windowID: 42))
                     && !target.matches(item(pid: .max, windowID: 41))
                     && !target.matches(item(pid: pid, windowID: 41, owner: .max)),
                     "the close belongs to one window of one process")
        let app0 = SwitcherItem.appOnly(appName: "App", pid: pid)
        suite.expect(SwitcherCloseTarget.targets(for: [app0])[app0.id]?.isCurrent == true, "an app that still runs can be asked to quit")
        // Minimized windows and those of a hidden app are out of order.
        let listed = (CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] ?? []).compactMap { info -> (CGWindowID, pid_t, Bool)? in
            guard let id = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let owner = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value else { return nil }
            return (id, owner, (info[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue == true)
        }
        for sample in [listed.first { $0.2 }, listed.first { !$0.2 }].compactMap({ $0 }) {
            // A window can close between the two questions.
            guard let owner = WindowActivator.describedOwner(ofWindow: sample.0) else { continue }
            suite.expect(owner == sample.1, "macOS names the owner of a window that is \(sample.2 ? "" : "not ")in sight")
        }
        suite.expect(WindowActivator.describedOwner(ofWindow: .max - 1) == nil, "a closed window has no owner")
        // macOS can give the number of a closed window to another process.
        if let other = listed.first(where: { $0.1 != pid && WindowActivator.describedOwner(ofWindow: $0.0) != nil }) {
            let reused = item(pid: pid, windowID: other.0)
            suite.expect(SwitcherCloseTarget.targets(for: [reused])[reused.id]?.isCurrent == false,
                         "a window that belongs to another app now is not closed")
        }
    }

    // MARK: - Reading

    private static func testTitleBursts(_ suite: TestSuite) {
        let delay = SwitcherWindowInventory.titleReadDelay
        suite.expect(delay(0.1, 1.5) == 1.5, "a title that keeps changing is read again when its turn comes")
        suite.expect(delay(0.1, 0) == nil && delay(0.1, -3) == nil, "when the turn is due it is read at once")
        suite.expect(delay(0.5, 1.5) == nil && delay(60, 1.5) == nil, "a window that was quiet is read at once")
        suite.expect(delay(0.1, 900) == 2, "and never later than two seconds")
    }

    private static func testProhibitedHelpers(_ suite: TestSuite) {
        let helpers: [(pid_t, Bool)] = [(1, true), (2, false), (3, true), (3, false), (4, false), (4, true)]
        suite.expect(Support.pidsAlwaysProhibited(helpers) == [1],
                     "only a helper that can never show a window is not asked for its windows")
        suite.expect(Support.pidsAlwaysProhibited([(pid_t, Bool)]()).isEmpty, "no helpers, nothing to leave out")
    }

    private static func testStaleMinimizedClaim(_ suite: TestSuite) {
        func stale(onScreen: Bool = false, hidden: Bool = false, ordered: Bool? = false, tagged: Bool? = false) -> Bool {
            Support.minimizedClaimIsStale(isOnScreen: onScreen, isAppHidden: hidden,
                                          isOrderedIn: { ordered }, hasMinimizedTag: { tagged })
        }
        suite.expect(stale(), "a closed window its app still calls minimized leaves the list")
        suite.expect(!stale(tagged: true), "a window in the Dock stays")
        suite.expect(!stale(onScreen: true) && !stale(hidden: true) && !stale(ordered: true),
                     "so does a visible one, one of a hidden app and one that is still in order")
        suite.expect(!stale(ordered: nil) && !stale(tagged: nil), "and any window macOS says nothing about")
        var asked = 0
        _ = Support.minimizedClaimIsStale(isOnScreen: true, isAppHidden: false,
                                          isOrderedIn: { asked += 1; return false },
                                          hasMinimizedTag: { asked += 1; return false })
        suite.expect(asked == 0, "a window in sight costs no question")
    }

    private static func testLayoutAreaWindows(_ suite: TestSuite) {
        suite.expect(Support.describesWindow(role: "AXWindow", bundleIdentifier: nil), "a window is a window")
        suite.expect(Support.describesWindow(role: "AXLayoutArea", bundleIdentifier: "com.adobe.PremierePro.26"),
                     "the project window of a video editor is one too")
        for (role, app) in [("AXLayoutArea", "com.apple.Safari"), ("AXLayoutArea", nil),
                            ("AXGroup", "com.adobe.PremierePro.26"), (nil, "com.adobe.PremierePro.26")] as [(String?, String?)] {
            suite.expect(!Support.describesWindow(role: role, bundleIdentifier: app),
                         "\(role ?? "nothing") of \(app ?? "an unknown app") is not")
        }
    }

    private static func testOverlays(_ suite: TestSuite) {
        let windows: [(id: CGWindowID, pid: pid_t)] = [(10, 1), (11, 1), (20, 2), (30, 3)]
        suite.expect(Support.overlaysBesideAnotherWindow([11, 20], windows: windows) == [11],
                     "a watermark leaves when its app has a real window, and a lone surface stays")
        suite.expect(Support.overlaysBesideAnotherWindow([10, 11], windows: windows).isEmpty,
                     "two overlays do not count as each other's window")
    }

    /// Finder can answer that it has no window while its windows are in sight.
    private static func testOmittedWindows(_ suite: TestSuite) {
        func omitted(empty: Bool = true, named: Bool = false, onScreen: Bool,
                     tagged: Bool? = nil, child: Bool = false) -> Support.OmittedWindow {
            Support.omittedWindow(listIsEmpty: empty, appNamesAWindow: named, isOnScreen: onScreen,
                                  hasMinimizedTag: { tagged }, isChildWindow: { child })
        }
        suite.expect(omitted(named: true, onScreen: true) == .visible,
                     "an empty list beside a focused window does not hide the app's other window")
        suite.expect(omitted(onScreen: true) == .none, "with no window named the empty list is believed")
        suite.expect(omitted(onScreen: false, tagged: true) == .minimized, "a window in the Dock is a real one")
        suite.expect(omitted(named: true, onScreen: false, tagged: false) == .none
                     && omitted(named: true, onScreen: false, tagged: nil) == .none,
                     "a closed window does not come back")
        suite.expect(omitted(named: true, onScreen: true, child: true) == .none
                     && omitted(onScreen: false, tagged: true, child: true) == .none,
                     "a popover is not a window of its own")
        var asked = 0
        _ = Support.omittedWindow(listIsEmpty: false, appNamesAWindow: true, isOnScreen: false,
                                  hasMinimizedTag: { asked += 1; return true },
                                  isChildWindow: { asked += 1; return false })
        suite.expect(asked == 0 && omitted(empty: false, named: true, onScreen: true) == .none,
                     "a list that names a window is believed and costs no question")

        func keeps(_ isOmitted: Bool, excluded: Bool = false) -> Bool {
            Support.keepsUnmatchedWindow(isOnHiddenSpace: false, isConfirmedHiddenAppWindow: false,
                                         isExcludedFromWindowCycle: excluded, isOrderedIn: nil,
                                         allowsUnverifiedHiddenSpace: false, isOmittedWindow: isOmitted)
        }
        suite.expect(keeps(true) && !keeps(false) && !keeps(true, excluded: true),
                     "such a window is listed, unless macOS keeps it out of the window cycle")
        let source = SourceText.service("Switcher/WindowEnumerator.swift")
        suite.expect(source.contains("isOmittedWindow: omitted != .none")
                     && source.contains("axWindow?.isMinimized ?? (omitted == .minimized)")
                     && source.contains("answer.listIsEmpty = windowsResult == .success && axWindowList?.isEmpty == true"),
                     "the window list asks it, and only for an empty answer without an error")
    }

    private static func testFirstScan(_ suite: TestSuite) {
        suite.expect(SourceText.service("Switcher/SwitcherWindowInventory.swift")
                        .contains("accessibilityGranted: appKitSnapshot.accessibilityGranted || AXIsProcessTrusted()"),
                     "the first list does not take a permission nobody checked yet for a missing one")
    }

    // MARK: - Reaching a window on another desktop

    private static func testHiddenWindowSearch(_ suite: TestSuite) {
        let release = DispatchSemaphore(value: 0), searching = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
        var found: Int?, answeredOnMain = false, searchedOnMain = true
        HiddenWindowSearch<Int> { _ in
            searchedOnMain = Thread.isMainThread
            searching.signal()
            release.wait()
            return 42
        }.start { found = $0; answeredOnMain = Thread.isMainThread; done.signal() }
        suite.expect(searching.wait(timeout: .now() + 5) == .success && !searchedOnMain,
                     "a long search runs while the main thread is free")
        suite.expect(found == nil, "nothing is answered before it ends")
        release.signal()
        MainThreadGateTests.turnMainLoop(until: done, limit: 5)
        suite.expect(found == 42 && answeredOnMain, "the window arrives on the main thread")

        let looping = DispatchSemaphore(value: 0), stopped = DispatchSemaphore(value: 0)
        var answered = false
        let search = HiddenWindowSearch<Int> { isCancelled in
            looping.signal()
            let limit = ProcessInfo.processInfo.systemUptime + 5
            while !isCancelled(), ProcessInfo.processInfo.systemUptime < limit { usleep(200) }
            if isCancelled() { stopped.signal() }
            return 7
        }
        search.start { _ in answered = true }
        suite.expect(looping.wait(timeout: .now() + 5) == .success, "the second search started")
        search.cancel()
        suite.expect(stopped.wait(timeout: .now() + 2) == .success, "choosing another window ends the search")
        MainThreadGateTests.turnMainLoop(until: DispatchSemaphore(value: 0), limit: 0.05)
        suite.expect(!answered, "and its window does not come forward afterwards")
    }

    private static func testLeavingDuringTheSearch(_ suite: TestSuite) {
        func left(_ before: pid_t?, _ now: pid_t?) -> Bool {
            SpaceHopSupport.wentElsewhere(frontmostBefore: before, frontmostNow: now, partOfSwitch: [1, 2, 3])
        }
        suite.expect(left(1, 9), "somebody who opened a third app meanwhile stays in it")
        suite.expect(!left(1, 1) && !left(1, 2) && !left(1, nil) && !left(9, 9) && !left(nil, 3),
                     "the switch goes on when the front did not change or changed because of it")
    }
}
