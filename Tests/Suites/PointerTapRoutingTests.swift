// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import CoreGraphics
import Foundation

/// The rules that let the pointer thread settle a click by itself, and the way
/// it asks the main thread about the few it cannot.
enum PointerTapRoutingTests {
    static func run(_ suite: TestSuite) {
        questionChecks(suite)
        mediaKeyChecks(suite)
        dockStripChecks(suite)
        greenButtonChecks(suite)
        greenButtonInterruptionChecks(suite)
        mouseButtonChecks(suite)
        edgeSnapChecks(suite)
    }

    // MARK: Asking the main thread

    /// Runs `body` away from the main thread and turns the main run loop until
    /// it is done.
    private static func offMain(_ body: @escaping () -> Void) -> Bool {
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread { body(); done.signal() }
        return turnMainLoop(until: done)
    }

    private static func turnMainLoop(until done: DispatchSemaphore, limit: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(limit)
        while Date() < deadline {
            if done.wait(timeout: .now()) == .success { return true }
            CFRunLoopRunInMode(.defaultMode, 0.01, true)
        }
        return false
    }

    private static func questionChecks(_ suite: TestSuite) {
        suite.expect(PointerTapQuestion.ask { 7 } == 7, "the main thread answers itself at once")

        var answer: Int?
        var askedOnMain = false
        suite.expect(offMain {
            answer = PointerTapQuestion.ask { askedOnMain = Thread.isMainThread; return 42 }
        } && answer == 42 && askedOnMain, "a question is answered on the main thread")

        // The main thread is held here, so nobody can pick the question up.
        var ran = false
        var withdrawn = false
        let gaveUp = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            withdrawn = PointerTapQuestion.ask(within: 0.02) { ran = true } == nil
            gaveUp.signal()
        }
        let returned = gaveUp.wait(timeout: .now() + 5) == .success
        CFRunLoopRunInMode(.defaultMode, 0.05, false)
        suite.expect(returned && withdrawn, "a press does not wait past its limit for a busy main thread")
        suite.expect(!ran, "a withdrawn question never runs late")

        var slow: Int?
        suite.expect(offMain {
            slow = PointerTapQuestion.ask(within: 0.5) { Thread.sleep(forTimeInterval: 0.6); return 9 }
        } && slow == 9, "an answer already under way is waited for past the limit")

        var order: [String] = []
        suite.expect(offMain {
            PointerTapQuestion.tell { order.append("release") }
            _ = PointerTapQuestion.ask { order.append("press") }
        } && order == ["release", "press"], "a press is decided after the release sent before it")

        // A modal alert opened from a main-queue block keeps that queue shut.
        let finished = DispatchSemaphore(value: 0)
        var answeredInside = false
        DispatchQueue.main.async {
            let inner = DispatchSemaphore(value: 0)
            Thread.detachNewThread { _ = PointerTapQuestion.ask { true }; inner.signal() }
            answeredInside = turnMainLoop(until: inner, limit: 2)
            finished.signal()
        }
        suite.expect(turnMainLoop(until: finished) && answeredInside,
                     "a question is answered inside a run loop nested in a main-queue block")
    }

    // MARK: Media keys among the mouse clicks

    private static func mediaKeyChecks(_ suite: TestSuite) {
        func systemDefined(_ subtype: Int16) -> CGEvent? {
            NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: [], timestamp: 0,
                               windowNumber: 0, context: nil, subtype: subtype,
                               data1: 0x000a00, data2: -1)?.cgEvent
        }
        guard let key = systemDefined(8), let click = systemDefined(7),
              let press = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown,
                                  mouseCursorPosition: .zero, mouseButton: .left) else {
            suite.expect(false, "the system builds the events the tap is given")
            return
        }
        suite.expect(SystemDefinedKeys.isMediaKey(key), "a volume key is a media key")
        suite.expect(!SystemDefinedKeys.isMediaKey(click), "the notice that follows a mouse click is not")
        suite.expect(!SystemDefinedKeys.isMediaKey(press), "nor is the click")
    }

    // MARK: Presses near the Dock

    private static func dockStripChecks(_ suite: TestSuite) {
        let frame = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let shown = [DockClickSupport.StripScreen(
            frame: frame, visibleFrame: CGRect(x: 0, y: 25, width: 1440, height: 795))]
        func gate(_ x: CGFloat, _ y: CGFloat, _ screens: [DockClickSupport.StripScreen]) -> DockClickSupport.StripGate {
            DockClickSupport.stripGate(CGPoint(x: x, y: y), screens: screens)
        }
        suite.expect(gate(700, 860, shown) == .insideStrip, "a press on the Dock is asked about")
        suite.expect(gate(700, 400, shown) == .away, "a press in the middle of the screen is nobody's")
        suite.expect(gate(20, 400, shown) == .nearDockEdge, "a press by another edge has the strips measured again")
        suite.expect(gate(700, 10, shown) == .away, "the Dock never sits at the top")
        suite.expect(gate(700, 400, []) == .nearDockEdge, "with no display known the strips are measured")

        let point = CGPoint(x: 700, y: 860)
        func mayBeAt(_ window: MouseAppExceptionSupport.Window) -> Bool {
            DockClickSupport.dockMayBeAt(point, windows: [window], dockLayer: 20, ownProcessID: 9)
        }
        let strip = CGRect(x: 300, y: 830, width: 840, height: 70)
        suite.expect(mayBeAt(.init(frame: strip, layer: 20, processID: 5)), "a Dock on screen there may own the press")
        suite.expect(!mayBeAt(.init(frame: strip, layer: 0, processID: 5)), "an ordinary window there does not")
        suite.expect(!mayBeAt(.init(frame: strip, layer: 20, alpha: 0, processID: 5)), "nor does an invisible one")
        suite.expect(!mayBeAt(.init(frame: strip, layer: 20, processID: 9)), "nor does one of this app")
        suite.expect(!mayBeAt(.init(frame: strip.offsetBy(dx: 0, dy: 100), layer: 20, processID: 5)),
                     "nor does a hidden Dock")
    }

    // MARK: Presses on a green button

    /// The tap of the green button is told that macOS switched it off. No tap
    /// is up here and nothing is pressed.
    private static func greenButtonInterruptionChecks(_ suite: TestSuite) {
        guard let release = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp,
                                    mouseCursorPosition: CGPoint(x: -4000, y: -4000), mouseButton: .left)
        else { return suite.expect(false, "a release can be made") }
        let service = WindowMaximizer.shared
        func passes(_ type: CGEventType) -> Bool { service.handle(type: type, event: release) != nil }
        service.holdsPress = true
        suite.expect(!passes(.leftMouseUp) && passes(.leftMouseUp),
                     "the release of a press on the green button is taken with it, once")
        for off in [CGEventType.tapDisabledByTimeout, .tapDisabledByUserInput] {
            service.holdsPress = true
            _ = passes(off)
            suite.expect(passes(.leftMouseUp),
                         "after an interruption the next release goes to the app that got its press")
        }
    }

    private static func greenButtonChecks(_ suite: TestSuite) {
        func window(_ frame: CGRect, pid: Int32) -> [String: Any] {
            [kCGWindowBounds as String: ["X": frame.minX, "Y": frame.minY,
                                         "Width": frame.width, "Height": frame.height],
             kCGWindowLayer as String: 0, kCGWindowAlpha as String: 1.0,
             kCGWindowOwnerPID as String: pid, kCGWindowNumber as String: 40 + pid]
        }
        func mayPress(_ x: CGFloat, _ y: CGFloat, _ windows: [[String: Any]]) -> Bool {
            WindowMaximizerSupport.mayPressGreenButton(at: CGPoint(x: x, y: y), windows: windows, ownProcessID: 9)
        }
        let frame = CGRect(x: 100, y: 100, width: 800, height: 600)
        let other = window(frame, pid: 5)
        let own = window(frame, pid: 9)
        suite.expect(mayPress(166, 114, [other]), "a press where the green button sits is looked at")
        suite.expect(!mayPress(500, 400, [other]), "a press on a window's content is not")
        suite.expect(!mayPress(500, 114, [other]), "nor one along its title bar")
        suite.expect(!mayPress(166, 114, [window(CGRect(x: 120, y: 60, width: 500, height: 400), pid: 6), other]),
                     "nor one on a window lying over the button")
        suite.expect(mayPress(880, 114, [own]), "this app's own title bars are looked at whole")
        suite.expect(!mayPress(500, 400, [own]), "but not their content")
        suite.expect(!mayPress(166, 114, []), "no window, no button")
    }

    // MARK: Extra mouse buttons

    private static func mouseButtonChecks(_ suite: TestSuite) {
        typealias Route = MouseButtonShortcutSupport.TapRoute
        func down(_ button: Int64, _ route: Route) -> Route.Step { route.step(for: button, isDown: true, isDrag: false) }
        func drag(_ button: Int64, _ route: Route) -> Route.Step { route.step(for: button, isDown: false, isDrag: true) }
        func up(_ button: Int64, _ route: Route) -> Route.Step { route.step(for: button, isDown: false, isDrag: false) }

        let idle = Route(mappedButtons: [4], spacesButton: 5)
        suite.expect(down(2, idle) == .pass && drag(2, idle) == .pass && up(2, idle) == .pass,
                     "a button nobody mapped never waits")
        suite.expect(down(4, idle) == .askWithinLimit && down(5, idle) == .askWithinLimit,
                     "a mapped button and the drag's are asked about")
        suite.expect(drag(4, idle) == .pass && up(4, idle) == .pass,
                     "a release whose press went to the app goes there too")

        let held = Route(mappedButtons: [], consumedButtons: [4])
        suite.expect(drag(4, held) == .consume, "a taken press swallows its drags without asking")
        suite.expect(up(4, held) == .ask, "its release is settled even with the mapping gone")

        let spaces = Route(spacesButton: 5, heldSpacesButton: 5, consumedButtons: [5])
        suite.expect(drag(5, spaces) == .ask && up(5, spaces) == .ask, "a Spaces drag is measured to its end")

        suite.expect(down(2, Route(isCapturing: true)) == .askWithinLimit, "capture hears every button")
    }

    // MARK: Edge snapping away from the main thread

    private static func edgeSnapChecks(_ suite: TestSuite) {
        func step(_ route: inout WindowEdgeSnapTapRoute, _ type: CGEventType, option: Bool = false,
                  tiles: Bool = false, optionTiles: Bool = false) -> WindowEdgeSnapTapRoute.Step {
            route.observe(type, optionHeld: option, systemTiles: tiles, systemTilesWithOption: optionTiles)
        }

        var plain = WindowEdgeSnapTapRoute()
        suite.expect(step(&plain, .leftMouseDown).forwards && step(&plain, .leftMouseDragged).forwards
                        && step(&plain, .leftMouseUp).forwards, "a plain drag is followed whole")
        suite.expect(!step(&plain, .flagsChanged).forwards, "a modifier alone is not part of it")

        var tiled = WindowEdgeSnapTapRoute()
        suite.expect(!step(&tiled, .leftMouseDown, tiles: true).forwards
                        && !step(&tiled, .leftMouseDragged).forwards && !step(&tiled, .leftMouseUp).forwards,
                     "macOS tiling keeps the whole drag")
        suite.expect(step(&tiled, .leftMouseDown).forwards, "and the next press starts clean")

        var claimed = WindowEdgeSnapTapRoute()
        _ = step(&claimed, .leftMouseDown, optionTiles: true)
        let claim = step(&claimed, .flagsChanged, option: true, optionTiles: true)
        suite.expect(claim.cancels && !claim.forwards && claimed.optionClaims == 1,
                     "Option hands the drag to macOS once")
        let after = step(&claimed, .leftMouseDragged)
        suite.expect(!after.cancels && !after.forwards && claimed.systemDrag == .claimed,
                     "which keeps it after Option is let go")
        suite.expect(!step(&claimed, .leftMouseUp).forwards && claimed.systemDrag == .idle,
                     "until the button lifts")

        var late = WindowEdgeSnapTapRoute()
        _ = step(&late, .leftMouseDown)
        let first = late.press
        late.suppress(press: first)
        suite.expect(!step(&late, .leftMouseDragged).forwards, "a press found uninteresting is dropped")
        _ = step(&late, .leftMouseUp)
        _ = step(&late, .leftMouseDown)
        late.suppress(press: first)
        suite.expect(step(&late, .leftMouseDragged).forwards, "a late word about the last press spares this one")

        let top = CGPoint(x: 700, y: 0)
        let edge = WindowEdgeSnapTapRoute.TopEdge(screenFrames: [CGRect(x: 0, y: 0, width: 1440, height: 900)],
                                                  enabledZones: WindowEdgeSnapZone.allEnabled)
        suite.expect(late.location(for: top) == top, "a drag that is not protected keeps its position")
        late.protect(edge, press: first)
        suite.expect(late.location(for: top) == top, "nor does the last drag's protection reach this one")
        late.protect(edge, press: late.press)
        suite.expect(late.location(for: top) == CGPoint(x: 700, y: 1), "a moving window is kept off the top edge")
        _ = step(&late, .leftMouseDown)
        suite.expect(late.location(for: top) == top, "protection ends with the press")

        let one = WindowEdgeSnapTapRoute.Drag(location: CGPoint(x: 1, y: 1), time: 1)
        let two = WindowEdgeSnapTapRoute.Drag(location: CGPoint(x: 2, y: 2), time: 2)
        suite.expect(late.leave(one) && !late.leave(two), "one trip to the main thread serves every waiting drag")
        suite.expect(late.takeDrag(press: first) == nil, "a trip sent for an older press finds nothing")
        suite.expect(late.takeDrag(press: late.press) == two && late.takeDrag(press: late.press) == nil,
                     "the newest position is the one it brings back")
    }
}
