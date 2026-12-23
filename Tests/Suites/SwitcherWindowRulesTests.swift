// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import Foundation

/// Which windows the switcher lists, how often it reads them and how it reaches
/// one. Other apps' windows are never touched here.
enum SwitcherWindowRulesTests {
    static func run(_ suite: TestSuite) {
        testCloseTargets(suite)
        testTitleBursts(suite)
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
}
