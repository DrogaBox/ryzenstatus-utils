// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import Combine
import Foundation

/// What the island asks of the system while nobody uses it, and the rules
/// that let it stop asking.
enum IslandCostTests {
    static func run(_ suite: TestSuite) {
        fileDropHold(suite)
        overviewWatch(suite)
        overviewEvents(suite)
        overviewUnavailable(suite)
        dockRestarts(suite)
        overviewReopened(suite)
        clicksHandedOver(suite)
        fullMenuBar(suite)
        itemsBesideTheCamera(suite)
        fullMenuBarAtRest(suite)
        fileDrag(suite)
        dragOverlay(suite)
        quickTogglesPanel(suite)
        fullScreenCheck(suite)
    }

    static func source(_ path: String) -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return (try? String(contentsOf: root.appendingPathComponent("Sources/RyzenStatus/" + path), encoding: .utf8)) ?? ""
    }

    /// Pushing a dragged file against the top of the screen opens Mission
    /// Control; the island it is being dropped on stays under it.
    private static func fileDropHold(_ suite: TestSuite) {
        var hold = NotchFileDropHold()
        suite.expect(!hold.holds(pressedButtons: 1, now: 100), "a pressed button holds nothing without an accepted file")
        hold.setAccepted(false, now: 100)
        suite.expect(!hold.holds(pressedButtons: 1, now: 100), "a drag the island refused holds nothing")
        hold.setAccepted(true, now: 100)
        suite.expect(hold.holds(pressedButtons: 1, now: 160), "an accepted file holds the island for as long as it is in the hand")
        suite.expect(!hold.holds(pressedButtons: 2, now: 160) && !hold.holds(pressedButtons: 0, now: 160),
                     "a drag whose end was never reported does not hold it")
        hold.setAccepted(false, now: 200)
        suite.expect(hold.holds(pressedButtons: 0, now: 200.4) && !hold.holds(pressedButtons: 0, now: 200.6),
                     "the hold lasts half a second past the drop")
        hold.setAccepted(false, now: 300)
        suite.expect(!hold.holds(pressedButtons: 0, now: 300.1), "a second end starts no new hold")

        let host = source("Services/Notch/NotchWindowHost.swift")
        suite.expect(host.contains("guard concealedForMissionControl || !canvas.holdsFileDrop else {"),
                     "Mission Control asks for the hold before it takes the island away")
        suite.expect(host.contains("override func draggingEnded("), "a drag that ends without an exit still ends the hold")
    }

    // MARK: Mission Control by the Dock's word

    private static func overviewWatch(_ suite: TestSuite) {
        var watch = NotchOverviewWatch()
        suite.expect(!watch.polls(overviewUp: false, dockAnnounces: true, now: 100),
                     "with the Dock's announcements a resting island keeps no timer")
        suite.expect(watch.polls(overviewUp: false, dockAnnounces: false, now: 100)
                        && watch.checkInterval(overviewUp: false, now: 100) == 0.25,
                     "without them it polls four times a second, as before")
        suite.expect(watch.polls(overviewUp: true, dockAnnounces: true, now: 100)
                        && watch.checkInterval(overviewUp: true, now: 100) == 0.08,
                     "an overview on screen is followed quickly until it is gone")
        watch.eventArrived(at: 200)
        suite.expect(watch.polls(overviewUp: false, dockAnnounces: true, now: 200.9)
                        && watch.checkInterval(overviewUp: false, now: 200.9) == 0.08,
                     "an announcement that comes before its window keeps the quick checks for a second")
        suite.expect(!watch.polls(overviewUp: false, dockAnnounces: true, now: 201),
                     "an announcement with no overview behind it stops them after that second")

        suite.expect(!watch.endedUnannounced(), "a desktop that was never covered says nothing about the Dock")
        watch.concealed(at: 201.5)
        suite.expect(!watch.endedUnannounced(), "an announced overview keeps the trust in the Dock")
        watch.concealed(at: 300)
        watch.eventArrived(at: 300.1)
        suite.expect(!watch.endedUnannounced(), "an announcement that loses the race with its window still counts")
        watch.concealed(at: 400)
        suite.expect(watch.endedUnannounced(), "an overview that came and went without a word does not")
        suite.expect(!watch.endedUnannounced(), "and it is reported once")
    }

    /// A Dock that answers when the test says so.
    private final class FakeDock {
        var pid: pid_t? = 50
        var accepts = true
        /// Answers wait here while set, as with a busy Dock.
        var holdsAnswers = false
        var held: [() -> Void] = []
        let trusted = CurrentValueSubject<Bool, Never>(true)
        var registrations: [pid_t] = []
        var live = 0, exitWatches = 0
        var event: (() -> Void)?
        var exits: [pid_t: () -> Void] = [:]
        var waits: [(delay: TimeInterval, action: () -> Void)] = []

        func system(supported: Bool = true) -> NotchOverviewEvents.Dock {
            NotchOverviewEvents.Dock(
                supported: supported, trusted: trusted.eraseToAnyPublisher(), processID: { self.pid },
                register: { pid, event, done in
                    self.registrations.append(pid)
                    let accepts = self.accepts
                    let answer = {
                        guard accepts else { done(nil); return }
                        self.live += 1
                        self.event = event
                        done(AnyCancellable { self.live -= 1 })
                    }
                    if self.holdsAnswers { self.held.append(answer) } else { answer() }
                },
                onExit: { pid, gone in
                    self.exitWatches += 1
                    self.exits[pid] = gone
                    return AnyCancellable { self.exitWatches -= 1 }
                },
                after: { delay, action in
                    var cancelled = false
                    self.waits.append((delay, { if !cancelled { action() } }))
                    return AnyCancellable { cancelled = true }
                })
        }

        func passTime() {
            let due = waits
            waits = []
            due.forEach { $0.action() }
        }
    }

    private static func overviewEvents(_ suite: TestSuite) {
        let dock = FakeDock()
        let events = NotchOverviewEvents(dock: dock.system())
        suite.expect(dock.registrations.isEmpty && dock.exitWatches == 0, "with no island the Dock is not asked for anything")
        var heard: [NotchOverviewEvents.Change] = []
        var other = 0
        var first: NotchOverviewEvents.Subscription? = events.subscribe { heard.append($0) }
        let second = events.subscribe { _ in other += 1 }
        suite.expect(events.observing && dock.registrations == [50] && dock.waits.isEmpty,
                     "several islands share one observer, with no timer")
        suite.expect(heard == [.observation], "the island learns that it can stop polling")
        dock.event?()
        suite.expect(heard == [.observation, .overview] && other == 1, "each overview reaches every island")

        dock.trusted.send(false)
        suite.expect(!events.observing && dock.live == 0 && dock.exitWatches == 0 && heard.last == .observation,
                     "losing Accessibility returns the islands to polling")
        dock.trusted.send(true)
        suite.expect(events.observing && dock.live == 1, "getting it back observes again")

        first = nil
        suite.expect(first == nil && events.observing, "one island less keeps the observer for the other")
        second.invalidate()
        suite.expect(!events.observing && dock.live == 0 && dock.exitWatches == 0 && dock.waits.isEmpty,
                     "with the last island gone nothing is left behind")
        dock.trusted.send(false)
        dock.trusted.send(true)
        suite.expect(dock.registrations.count == 2, "nor does a permission change wake it")
    }

    private static func overviewUnavailable(_ suite: TestSuite) {
        let modern = FakeDock()
        let unsupported = NotchOverviewEvents(dock: modern.system(supported: false))
        let one = unsupported.subscribe { _ in }
        suite.expect(!unsupported.observing && modern.registrations.isEmpty && modern.waits.isEmpty,
                     "where the Dock does not draw the overview the island polls as before")
        one.invalidate()

        let refusing = FakeDock()
        refusing.accepts = false
        let refused = NotchOverviewEvents(dock: refusing.system())
        let two = refused.subscribe { _ in }
        for _ in 0..<50 { refusing.passTime() }
        suite.expect(!refused.observing && refusing.registrations.count == NotchOverviewEvents.maximumAttempts + 1
                        && refusing.waits.isEmpty,
                     "a Dock that keeps refusing is left alone (\(refusing.registrations.count) attempts)")
        two.invalidate()

        let quiet = FakeDock()
        let doubted = NotchOverviewEvents(dock: quiet.system())
        var changes: [NotchOverviewEvents.Change] = []
        let three = doubted.subscribe { changes.append($0) }
        doubted.distrust()
        quiet.passTime()
        suite.expect(!doubted.observing && quiet.live == 0 && changes == [.observation, .observation]
                        && quiet.registrations.count == 1,
                     "a Dock that kept quiet through an overview is not relied on again")
        quiet.pid = 51
        quiet.exits[50]?()
        quiet.passTime()
        suite.expect(doubted.observing && quiet.registrations == [50, 51], "until another Dock takes its place")
        three.invalidate()
    }

    private static func dockRestarts(_ suite: TestSuite) {
        let dock = FakeDock()
        let events = NotchOverviewEvents(dock: dock.system())
        var changes = 0
        let island = events.subscribe { if $0 == .observation { changes += 1 } }
        dock.pid = nil
        dock.exits[50]?()
        suite.expect(!events.observing && dock.live == 0 && changes == 2 && dock.waits.count == 1,
                     "a Dock that quits returns the island to polling at once")
        var delays: [TimeInterval] = []
        for _ in 0..<12 { delays += dock.waits.map(\.delay); dock.passTime() }
        suite.expect(delays.first == 0.5 && delays.last == 30 && delays == delays.sorted(),
                     "a missing Dock is looked for less and less often (\(delays))")
        dock.pid = 60
        dock.passTime()
        suite.expect(events.observing && dock.registrations == [50, 60] && dock.waits.isEmpty,
                     "the new one is observed and the looking stops")

        // An answer that comes back after its Dock has gone.
        dock.holdsAnswers = true
        dock.pid = 70
        dock.exits[60]?()
        dock.passTime()
        dock.pid = nil
        dock.exits[70]?()
        dock.held.forEach { $0() }
        suite.expect(!events.observing && dock.live == 0, "an answer from a Dock that is gone is dropped")
        island.invalidate()
        suite.expect(dock.exitWatches == 0, "no process stays watched")
    }

    /// One method of the window host, as written.
    private static func hostMethod(_ start: String) -> String {
        let host = source("Services/Notch/NotchWindowHost.swift")
        guard let from = host.range(of: start),
              let end = host.range(of: "\n    }\n", range: from.upperBound..<host.endIndex) else { return "" }
        return String(host[from.lowerBound..<end.upperBound])
    }

    /// Giving up on a quiet Dock makes every island look for an overview at
    /// once, inside the call. One that is up again by then conceals the island
    /// and keeps its clicks and opacity for later, so both have to be its own
    /// again first: half way back they are those of a concealed island, which
    /// would stay transparent and deaf after Mission Control.
    private static func overviewReopened(_ suite: TestSuite) {
        let dock = FakeDock()
        let events = NotchOverviewEvents(dock: dock.system())
        var insideTheCall = false, asked = false
        let island = events.subscribe { _ in if insideTheCall { asked = true } }
        insideTheCall = true
        events.distrust()
        insideTheCall = false
        suite.expect(asked, "a Dock no longer trusted is told to the islands before the call returns")
        island.invalidate()

        let restore = hostMethod("private func restoreFromMissionControl()")
        func position(_ text: String) -> String.Index? { restore.range(of: text)?.lowerBound }
        let distrust = position("NotchOverviewEvents.shared.distrust()")
        let last = [position("panel.ignoresMouseEvents = "), position("fadeMissionControl(to: missionControlAlpha)"),
                    position("panel.alphaValue = missionControlAlpha"), position("missionControlDidRestore?()")]
        suite.expect(distrust != nil && last.allSatisfy { $0 != nil && $0! < distrust! },
                     "so the island takes its clicks and opacity back before it gives the Dock up")
    }

    /// The end of a motion asks again only where an item was given clicks.
    /// Without that, every copy of the island on another display was brought
    /// up to date a second time after each motion, on every macOS.
    private static func clicksHandedOver(_ suite: TestSuite) {
        suite.expect(hostMethod("func yieldToHostedStatusItems(")
                        .contains("if overlapping, isAnimating, !hidesWhenSettled { whenSettled(recheck) }"),
                     "a motion with no menu bar item under it ends with nothing to redo")
    }

    // MARK: A menu bar that is always full

    private static let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
    private static let pill = CGRect(x: 620, y: 876, width: 200, height: 24)

    private static func yields(_ pointer: CGPoint, to items: [CGRect], yielding: Bool = false, pressed: Bool = false,
                               cutout: CGRect? = nil) -> Bool {
        NotchMenuBarLayout.yieldsToStatusItem(
            pointer: pointer, footprint: pill,
            covering: NotchMenuBarLayout.coveringStatusItems(pill, statusItems: items, cutout: cutout),
            cutout: cutout, yielding: yielding, pressed: pressed, screenTop: screen.maxY)
    }

    /// The island steps aside for the item under the pointer, not for one
    /// that only lies below it: a full bar would keep it away for good.
    private static func fullMenuBar(_ suite: TestSuite) {
        let items = stride(from: CGFloat(500), to: 940, by: 30).map { CGRect(x: $0, y: 876, width: 30, height: 24) }
        suite.expect(!yields(CGPoint(x: 720, y: 400), to: items), "a full menu bar leaves the island in place with the pointer away")
        suite.expect(!yields(CGPoint(x: 520, y: 888), to: items), "nor does an item beside it move it, with the pointer there")
        suite.expect(yields(CGPoint(x: 720, y: 888), to: items), "the item under the pointer gets its place")
        suite.expect(yields(CGPoint(x: 720, y: 900), to: items), "up to the top row of the screen")
        suite.expect(!yields(CGPoint(x: 720, y: 912), to: items), "a pointer on the display above is not on this bar")
        suite.expect(!yields(CGPoint(x: 720, y: 888), to: []), "with nothing below the island stays under the pointer")

        let one = [CGRect(x: 800, y: 876, width: 50, height: 24)]
        suite.expect(!yields(CGPoint(x: 797, y: 888), to: one) && yields(CGPoint(x: 797, y: 888), to: one, yielding: true),
                     "once aside it waits for the pointer to clear the item's edge")
        suite.expect(yields(CGPoint(x: 845, y: 888), to: one, yielding: true)
                        && !yields(CGPoint(x: 860, y: 888), to: one, yielding: true),
                     "it stays aside along the whole item and comes back past it")
        suite.expect(yields(CGPoint(x: 720, y: 300), to: one, yielding: true, pressed: true)
                        && !yields(CGPoint(x: 720, y: 300), to: one, yielding: true),
                     "a menu or a drag that began there keeps it aside until the button is up")
        suite.expect(!yields(CGPoint(x: 720, y: 300), to: one, pressed: true), "a press elsewhere moves nothing")
    }

    private static func itemsBesideTheCamera(_ suite: TestSuite) {
        let cutout = CGRect(x: 660, y: 870, width: 120, height: 30)
        func covering(_ item: CGRect) -> Bool {
            !NotchMenuBarLayout.coveringStatusItems(pill, statusItems: [item], cutout: cutout).isEmpty
        }
        suite.expect(!covering(CGRect(x: 700, y: 876, width: 30, height: 24)), "an item behind the camera has nothing to click")
        suite.expect(!covering(CGRect(x: 751, y: 876, width: 30, height: 24)), "nor has a point of one showing beside it")
        suite.expect(covering(CGRect(x: 770, y: 876, width: 30, height: 24)), "an item under a wing has")
        suite.expect(yields(CGPoint(x: 790, y: 888), to: [CGRect(x: 770, y: 876, width: 30, height: 24)], cutout: cutout)
                        && !yields(CGPoint(x: 775, y: 888), to: [CGRect(x: 770, y: 876, width: 30, height: 24)], cutout: cutout),
                     "and gets its place where the wing covers it, not where the camera does")
        let simulated = NotchGeometry(screen: screen, safeAreaTop: 0, cameraWidth: 0)
        suite.expect(simulated.restingCutout == nil, "without a camera the whole island can step aside")
    }

    /// The check of what lies below the island, and the pointer it follows,
    /// end with the pointer gone, whatever the bar still holds.
    private static func fullMenuBarAtRest(_ suite: TestSuite) {
        let service = SourceText.type("Services/Notch/NotchService.swift")
        func body(_ start: String) -> String {
            guard let from = service.range(of: start),
                  let end = service.range(of: "\n    }\n", range: from.upperBound..<service.endIndex) else { return "" }
            return String(service[from.lowerBound..<end.upperBound])
        }
        suite.expect(body("func updateStatusItemOverlap()").contains("NotchMenuBarLayout.yieldsToStatusItem("),
                     "where the pointer is decides whether the island steps aside")
        suite.expect(body("func readStatusItemOverlap()")
                        .contains("if !inside, !statusItemOverlap {\n            stopStatusItemOverlapMonitoring()"),
                     "a full bar does not keep the window list timer running with the pointer away")
        let space = SourceText.service("Notch/NotchMenuBarSpace.swift")
        suite.expect(space.contains("[.optionOnScreenOnly, .excludeDesktopElements]")
                     && !space.contains("CGWindowListCopyWindowInfo(.optionOnScreenOnly"),
                     "the reads of the menu bar leave wallpapers and desktop icons out")
        suite.expect(body("func stopStatusItemOverlapMonitoring()").contains("syncStatusItemPointerMonitoring()"),
                     "nor the pointer followed")
        let following = body("func syncStatusItemPointerMonitoring()")
        suite.expect(following.contains("guard running, !suspended, followingItem || inside,"),
                     "the pointer is followed only while it is on the island or on the item it left to")
        suite.expect([".leftMouseUp", ".rightMouseUp", ".otherMouseUp"].allSatisfy(following.contains),
                     "the end of a drag brings the island back without waiting for a move")
    }

    // MARK: A file dragged over the island

    private static func fileDrag(_ suite: TestSuite) {
        var shown = false, peeking = true, layouts = 0
        func report(_ active: Bool) {
            guard NotchSupport.dragHintChanges(shown: shown, peeking: peeking, active: active) else { return }
            shown = active
            if active { peeking = false }
            layouts += 1
        }
        for _ in 0..<200 { report(true) }
        suite.expect(shown && !peeking && layouts == 1, "200 moves of a dragged file lay the island out once (\(layouts))")
        for _ in 0..<3 { report(false) }
        suite.expect(!shown && layouts == 2, "the end of the drag, once more (\(layouts))")
        for _ in 0..<50 { report(false) }
        suite.expect(layouts == 2, "a click anywhere else, never (\(layouts))")
        let service = SourceText.type("Services/Notch/NotchService.swift")
        suite.expect(service.components(separatedBy: "if NotchSupport.dragHintChanges(").count == 3,
                     "both reports of a drag ask first")
    }

    /// While something is dragged macOS lays an overlay of the drag's own app
    /// over the whole display.
    private static func dragOverlay(_ suite: TestSuite) {
        func covered(layer: Int) -> Bool {
            let window = NotchAppFullscreen.WindowInfo(number: 1, ownerPID: 400, layer: layer, alpha: 1, bounds: screen)
            return NotchAppFullscreen.coveredDisplays(windows: [window], frontmostPID: 400, ownPID: 500, displays: [1: screen],
                                                      menuBarHidden: false, confirmed: []).displays == [1]
        }
        func raises(layer: Int) -> Bool {
            let window = NotchAppFullscreen.WindowInfo(number: 1, ownerPID: 400, layer: layer, alpha: 1, bounds: screen)
            return SwitcherSupport.frontmostAppRaisesFullscreen(windows: [window], frontmostPID: 400, ownPID: 500,
                                                                displays: [screen]) == true
        }
        let dragging = Int(CGWindowLevelForKey(.draggingWindow)), shielding = Int(CGShieldingWindowLevel())
        suite.expect(!covered(layer: dragging) && covered(layer: 25) && covered(layer: shielding),
                     "a drag's overlay is not full screen for the island; a game's window still is")
        suite.expect(!raises(layer: dragging) && raises(layer: 25) && raises(layer: shielding),
                     "nor does it take the window switcher's keys away")
    }

    // MARK: The panel with the quick toggles on show

    private static func quickTogglesPanel(_ suite: TestSuite) {
        suite.expect(!PanelInteractionSupport.closesWhenAppLeavesFront(blocked: false, viewStartsOtherApps: true),
                     "an app a quick toggle starts does not close the panel")
        suite.expect(PanelInteractionSupport.closesWhenAppLeavesFront(blocked: false, viewStartsOtherApps: false)
                        && !PanelInteractionSupport.closesWhenAppLeavesFront(blocked: true, viewStartsOtherApps: false),
                     "everywhere else leaving the app closes it, unless something holds it")
        let section = source("UI/MenuPanel/QuickTogglesSection.swift")
        suite.expect(section.contains("viewStartsOtherApps = true") && !section.contains("viewKeepsPopoverOpen"),
                     "the quick toggles never hold the panel against a click away")
        suite.expect(source("App/AppDelegate.swift").contains("closesWhenAppLeavesFront(blocked: interaction.preventsPopoverDismissal"),
                     "leaving the app asks that rule")
        let toggles = source("Services/QuickTools/QuickTogglesService.swift")
        let hold = toggles.range(of: "interaction.isPresentingPopoverModal = true")?.lowerBound
        let ask = toggles.range(of: "guard NotchIslandAlert.run(alert")?.lowerBound
        suite.expect(hold != nil && ask != nil && hold! < ask! && toggles.contains("defer { interaction.isPresentingPopoverModal = heldBefore }"),
                     "the question about the Trash holds the panel while it is asked")
    }

    // MARK: Full screen, looked for once a second

    private static func fullScreenCheck(_ suite: TestSuite) {
        var listedOnMain: [Bool] = [], answers: [Set<CGDirectDisplayID>] = []
        let answered = { answers.append($0) }
        let listed = DispatchSemaphore(value: 0), go = DispatchSemaphore(value: 0)
        func check(_ answer: CGDirectDisplayID) {
            NotchAppFullscreen.checkCoveredDisplays(list: {
                let main = Thread.isMainThread
                go.wait()
                DispatchQueue.main.async { listedOnMain.append(main) }
                listed.signal()
                return []
            }, decide: { $0 == nil ? [] : [answer] }, then: answered)
        }
        func settle() { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05)) }
        check(1)
        check(2)
        settle()
        suite.expect(answers.isEmpty && listedOnMain.isEmpty, "the main thread does not wait for the window server")
        go.signal()
        listed.wait()
        settle()
        suite.expect(listedOnMain == [false] && answers == [[1]],
                     "one list at a time, read off the main thread (\(listedOnMain), \(answers))")
        go.signal()
        check(3)
        listed.wait()
        settle()
        suite.expect(answers == [[1], [3]], "and the next check reads again (\(answers))")
        let service = SourceText.type("Services/Notch/NotchService.swift")
        suite.expect(service.contains("func readAppFullscreen() {\n        NotchAppFullscreen.checkCoveredDisplays {"),
                     "the check that repeats is the one off the main thread")
    }
}
