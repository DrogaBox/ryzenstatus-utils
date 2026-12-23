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
}
