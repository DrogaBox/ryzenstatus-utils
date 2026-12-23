// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import ApplicationServices
import Carbon.HIToolbox
import Foundation

/// The decisions behind a side button. Nothing here asks the app in front for
/// anything, presses a menu item or posts an event.
enum MouseNavigationPressTests {
    private typealias Support = MouseNavigationSupport
    private typealias Panel = MouseNavigationSupport.FilePanel
    private typealias Focus = MouseNavigationSupport.Focus<NSObject>

    static func run(_ suite: TestSuite) {
        testDialogs(suite)
        testFocusAcrossTheSearch(suite)
        testLateClicks(suite)
        testGestures(suite)
        testMenuMatches(suite)
        testReturnedClick(suite)
        testCommandKeys(suite)
        testUnansweredFocus(suite)
        testWhereAppsAreAsked(suite)
    }

    private static func testDialogs(_ suite: TestSuite) {
        suite.expect(Support.isFilePanel(identifier: "open-panel") && Support.isFilePanel(identifier: "save-panel"),
                     "open and save dialogs take the side buttons as their own Back and Forward")
        for other in [nil, "", "Open-Panel", "DocumentWindow?UUID=1"] {
            suite.expect(!Support.isFilePanel(identifier: other), "\(other ?? "nothing") is an ordinary window")
        }
        let sheet = NSObject()
        guard let open = Panel(pid: 11, windowID: 20, identifier: "open-panel", element: sheet),
              let save = Panel(pid: 11, windowID: 20, identifier: "save-panel", element: sheet),
              let reopened = Panel(pid: 11, windowID: 20, identifier: "open-panel", element: NSObject())
        else { return suite.expect(false, "both dialogs can be told apart") }
        suite.expect(Panel(pid: 11, windowID: nil, identifier: "open-panel", element: sheet) == nil
                     && Panel(pid: 0, windowID: 20, identifier: "open-panel", element: sheet) == nil
                     && Panel(pid: 11, windowID: 20, identifier: nil, element: sheet) == nil,
                     "a dialog needs a known window and process")
        suite.expect(open != save && open != reopened,
                     "a dialog that was closed and opened again, or another one, does not inherit a click")
        suite.expect(open.takes(frontPID: 11, receiver: 20, owner: 11), "a click on the dialog is the dialog's")
        suite.expect(!open.takes(frontPID: 11, receiver: 21, owner: 11)
                     && !open.takes(frontPID: 11, receiver: nil, owner: 11)
                     && !open.takes(frontPID: 12, receiver: 20, owner: 11)
                     && !open.takes(frontPID: 11, receiver: 20, owner: 12)
                     && !open.takes(frontPID: 11, receiver: 20, owner: nil),
                     "a click beside it, or on another app's window, is not")
    }

    private static func testFocusAcrossTheSearch(_ suite: TestSuite) {
        let element = NSObject()
        let window = Focus(element: element, windowID: 20, panel: nil)
        let dialog = Focus(element: element, windowID: 20,
                           panel: Panel(pid: 11, windowID: 20, identifier: "save-panel", element: element))
        suite.expect(Focus.menuStillFits(from: window, to: window), "the same window still gets its command")
        suite.expect(!Focus.menuStillFits(from: window, to: Focus(element: NSObject(), windowID: 20, panel: nil))
                     && !Focus.menuStillFits(from: window, to: Focus(element: element, windowID: 21, panel: nil))
                     && !Focus.menuStillFits(from: window, to: nil),
                     "another document or sheet that came up during the search does not")
        suite.expect(!Focus.menuStillFits(from: window, to: dialog) && !Focus.menuStillFits(from: nil, to: dialog),
                     "nor does a dialog")
        suite.expect(Focus.menuStillFits(from: nil, to: nil) && Focus.menuStillFits(from: nil, to: window),
                     "an app that does not say what has its focus navigates as before")
    }

    private static func testLateClicks(_ suite: TestSuite) {
        typealias Life = Support.PressLife
        suite.expect(Life.isCurrent(age: 0.7, searched: 0) && !Life.isCurrent(age: 0.8, searched: 0),
                     "a click that waited through a stall is not done late")
        suite.expect(Life.isCurrent(age: 1.6, searched: 1.5) && !Life.isCurrent(age: 2.4, searched: 1.5)
                     && !Life.isCurrent(age: 2, searched: 2) && !Life.isCurrent(age: 0.8, searched: -5),
                     "a slow look through large menus still runs the command, within a limit")
    }

    private static func testGestures(_ suite: TestSuite) {
        for (taken, raw) in [(Int64(3), Int64(4)), (4, 3)] {
            var gestures = Support.Gestures()
            gestures.begin(taken, taken: true)
            gestures.begin(raw, taken: false)
            suite.expect(gestures.consumes(taken, released: false) && !gestures.consumes(raw, released: false)
                         && !gestures.consumes(raw, released: true) && gestures.consumes(taken, released: true)
                         && !gestures.consumes(taken, released: true),
                         "each drag and release follows its own press with both buttons held")
            gestures.begin(taken, taken: true)
            gestures.begin(taken, taken: false)
            suite.expect(!gestures.consumes(taken, released: true),
                         "a release that never came does not take the next one")
        }
    }

    private static func testMenuMatches(_ suite: TestSuite) {
        var matches = Support.MenuMatches<String>()
        func selection(full: Bool) -> (item: String, shortcut: Int, readEnabled: Bool)? {
            Support.itemToPress(enabled: [matches.enabled], disabled: [matches.unconfirmed], searchedInFull: full)
        }
        matches.record("Unknown", enabled: nil)
        suite.expect(selection(full: false) == nil && selection(full: true)?.readEnabled == false,
                     "an item that did not say it is enabled never has its shortcut typed")
        matches.record("Back", enabled: true)
        matches.record("Later", enabled: true)
        suite.expect(selection(full: false)?.item == "Back" && selection(full: false)?.readEnabled == true,
                     "the first enabled item wins")
    }

    private static func testReturnedClick(_ suite: TestSuite) {
        func returns(_ miss: MouseNavigationMenuMiss = .absent, front: Bool = true,
                     over: Bool = true, same: Bool = true) -> Bool {
            Support.returnsClick(miss: miss, appStillInFront: front, pressedOverApp: over, pointerOverSameWindow: same)
        }
        suite.expect(returns(), "an app without either command gets its click back")
        suite.expect(!returns(.disabled) && !returns(.unanswered) && !returns(front: false)
                     && !returns(over: false) && !returns(same: false),
                     "never on a guess, and never on another window")
    }

    private static func testCommandKeys(_ suite: TestSuite) {
        guard let commandMap = FinderCutPasteTests.layoutData(for: "com.apple.keylayout.DVORAK-QWERTYCMD"),
              let german = FinderCutPasteTests.layoutData(for: "com.apple.keylayout.German")
        else { return suite.expect(false, "the keyboard layouts are available") }
        func code(_ character: String, _ data: Data, modifiers: UInt32 = 0) -> CGKeyCode? {
            MouseNavigationKeys.commandStroke(for: .init(character: character, menuModifiers: modifiers),
                                              layout: data)?.keyCode
        }
        suite.expect(code("[", commandMap) == CGKeyCode(kVK_ANSI_LeftBracket)
                     && code("]", commandMap) == CGKeyCode(kVK_ANSI_RightBracket),
                     "both directions use the keys of Command where they differ from typing")
        suite.expect(code("ö", german) == CGKeyCode(kVK_ANSI_Semicolon) && code("ö", german, modifiers: 8) == nil,
                     "a moved command uses its real key and never loses a modifier")
    }

    /// A process that never answers Accessibility: this one, with the thread
    /// that would answer held by the test.
    private static func testUnansweredFocus(_ suite: TestSuite) {
        let done = DispatchSemaphore(value: 0)
        var focus: MouseNavigationFocusReader.Focus?
        var took = Duration.seconds(10)
        DispatchQueue.global().async {
            took = ContinuousClock().measure {
                focus = MouseNavigationFocusReader.read(ProcessInfo.processInfo.processIdentifier,
                                                        within: .init(question: 0.03, total: 0.06))
            }
            done.signal()
        }
        suite.expect(done.wait(timeout: .now() + 5) == .success && focus == nil, "no answer is no dialog")
        suite.expect(took < .seconds(1), "and the click is not held for it (\(took))")
    }

    /// The menus of the app in front are read on a queue of their own, and the
    /// dialog of a browser with the short limits.
    private static func testWhereAppsAreAsked(_ suite: TestSuite) {
        let path = "Sources/RyzenStatus/Services/MouseNavigation/MouseNavigationService.swift"
        guard let source = try? String(contentsOfFile: path, encoding: .utf8) else {
            return suite.expect(false, "the side-button service can be read")
        }
        let held = MouseNavigationFocusReader.Limits.holdingClick
        suite.expect(held.total <= 0.06 && held.question <= 0.03, "a held click waits a moment at most")
        suite.expect(source.components(separatedBy: "within: .holdingClick").count == 2
                     && !source.contains("AXObserver"),
                     "one question is asked while a click waits, and none between clicks")
        guard let main = source.range(of: "    private func perform("),
              let queue = source.range(of: "menuQueue.async", range: main.upperBound..<source.endIndex)
        else { return suite.expect(false, "the press goes on to its queue") }
        let onMain = source[main.upperBound..<queue.lowerBound]
        suite.expect(!onMain.contains("AXUIElement") && !onMain.contains("FocusReader")
                     && !onMain.contains("lookupMenuItem"),
                     "the main thread asks the app in front nothing")
    }
}
