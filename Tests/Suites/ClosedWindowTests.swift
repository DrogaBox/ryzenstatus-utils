// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import CoreGraphics

/// A window that was closed stays closed, even while it fades under the
/// pointer or its app keeps it.
enum ClosedWindowTests {
    static func run(_ suite: TestSuite) {
        var asked = 0
        func listed(_ answer: Bool) -> () -> Bool { { asked += 1; return answer } }
        suite.expect(!FocusFollowsMouseSupport.followsWindow(targetWindowID: 7, focusedWindowID: 3,
                                                             appListsTarget: listed(false)),
                     "hover does not follow a window its app already dropped")
        suite.expect(FocusFollowsMouseSupport.followsWindow(targetWindowID: 7, focusedWindowID: nil,
                                                            appListsTarget: listed(true)) && asked == 2,
                     "it follows a window its app lists")
        suite.expect(FocusFollowsMouseSupport.followsWindow(targetWindowID: 7, focusedWindowID: 7,
                                                            appListsTarget: listed(false)) && asked == 2,
                     "the app's own focused window needs no lookup")

        func closed(_ ordered: Bool?, hidden: Bool = false, withApp: Bool? = false, minimized: Bool?) -> Bool {
            SpaceHopSupport.unlistedWindowWasClosed(isOrderedIn: ordered, appIsHidden: hidden,
                                                    isHiddenWithApp: withApp, isMinimized: { minimized })
        }
        suite.expect(closed(false, minimized: false), "ordered out, not hidden, not minimized: it was closed")
        suite.expect(!closed(true, minimized: false), "a window on another desktop is not a closed one")
        suite.expect(!closed(nil, minimized: false) && !closed(false, minimized: nil),
                     "a missing answer never counts as a close")
        suite.expect(!closed(false, minimized: true), "a minimized window can still be restored")
        suite.expect(!closed(false, hidden: true, withApp: true, minimized: false)
                     && !closed(false, hidden: true, withApp: nil, minimized: false),
                     "a window hidden with its app is not a closed one")
        suite.expect(closed(false, hidden: true, withApp: false, minimized: false)
                     && closed(false, hidden: false, withApp: true, minimized: false),
                     "a leftover hidden mark does not save a closed window")

        let focus = SourceText.service("FocusFollowsMouse/FocusFollowsMouseService.swift")
        suite.expect(focus.contains("appListsTarget: { AXWindowResolver.element(for: windowID, in: application) != nil }"),
                     "the hover asks the app's own list, never the remote lookup")
        suite.expect(SourceText.service("Switcher/AXWindowResolver.swift")
                        .contains("guard !SpaceWindowBridge.unlistedWindowWasClosed(windowID, ownerPID: pid,"),
                     "a remote lookup does not hand out a closed window")
    }
}
