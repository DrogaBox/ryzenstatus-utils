// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// The scheduled cleaning against pages that are open, opened, closed or left
/// behind. The cleaner and the schedule are the real ones, with made-up finds
/// and a removal that only takes note: nothing is read or moved.
@MainActor
enum CleanerScheduleTests {
    /// A cleaner and a schedule of their own. The scan waits for `finishScan`.
    private final class Desk {
        let cleaner: JunkCleaner
        let scheduler: CleanerScheduler
        let defaults: UserDefaults
        private let gate = DispatchSemaphore(value: 0)
        private(set) var removed: [[String]] = []
        private(set) var escalated = false
        private(set) var posts = 0
        var available = true
        var failures = 0
        private final class Link { weak var desk: Desk? }

        init(_ name: String, finds: [(String, CleanerSupport.Category, Bool)]) {
            let link = Link(), gate = gate
            let items = finds.map {
                JunkCleaner.Item(url: URL(fileURLWithPath: "/nonexistent/cleaner-schedule/\($0.0)"),
                                 category: $0.1, size: 10, detail: "", recommended: $0.2)
            }
            cleaner = JunkCleaner(
                searches: { _ in [(.logs, { gate.wait(); return items })] },
                remove: { chosen, escalate in
                    DispatchQueue.main.sync {
                        link.desk?.removed.append(chosen.map(\.name))
                        if escalate { link.desk?.escalated = true }
                        let failed = link.desk?.failures ?? 0
                        return (Int64(chosen.count - failed) * 10, Array(chosen.prefix(failed)))
                    }
                })
            defaults = ScratchDefaults.make("cleaner-schedule-\(name)")
            defaults.set("daily", forKey: DefaultsKey.cleanerScheduleFrequency)
            defaults.set(9, forKey: DefaultsKey.cleanerScheduleHour)
            scheduler = CleanerScheduler(cleaner: cleaner, defaults: defaults,
                                         isAvailable: { link.desk?.available ?? false },
                                         post: { _, _ in link.desk?.posts += 1 })
            link.desk = self
        }

        func finishScan() { gate.signal() }
        /// The timer of the schedule is due.
        func fire() { scheduler.runAutomaticCleanup() }
        var passes: Int { removed.count }
        var isPutOff: Bool {
            guard let next = scheduler.nextFire else { return false }
            return abs(next.timeIntervalSinceNow - CleanerScheduler.busyRetryDelay) < 30
        }
        deinit { scheduler.stop() }
    }

    private static let standard: [(String, CleanerSupport.Category, Bool)] = [
        ("safe", .logs, true), ("login", .loginItems, true), ("optional", .leftovers, false),
    ]

    private static func settle(_ limit: TimeInterval = 5, until done: () -> Bool) {
        let end = Date().addingTimeInterval(limit)
        while !done(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.002)) }
        // What the last change queued on the main queue.
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }

    private static func pass(_ desk: Desk) {
        desk.fire()
        desk.finishScan()
        settle { desk.cleaner.phase == .idle }
    }

    /// A scan and a cleaning that a person starts in an open page.
    private static func cleanByHand(_ desk: Desk, page: UUID, closeBefore: Bool = false) {
        desk.cleaner.viewers.update(page, visible: true)
        desk.cleaner.scan(attended: true)
        desk.finishScan()
        settle { desk.cleaner.phase == .results }
        desk.cleaner.cleanSelected(escalate: true)
        if closeBefore { desk.cleaner.viewers.update(page, visible: false) }
        settle { if case .done = desk.cleaner.phase { return true } else { return false } }
        desk.cleaner.viewers.update(page, visible: false)
    }

    static func run(_ suite: TestSuite) {
        quiet(suite)
        openPages(suite)
        leftovers(suite)
        takenOver(suite)
        switchedOff(suite)
        panels(suite)
    }

    private static func quiet(_ suite: TestSuite) {
        let desk = Desk("quiet", finds: standard)
        pass(desk)
        suite.expect(desk.removed == [["safe"]], "a pass takes what starts checked, never login items (\(desk.removed))")
        suite.expect(!desk.escalated, "and never asks for a password")
        suite.expect(desk.cleaner.phase == .idle && desk.cleaner.items.isEmpty, "it leaves the cleaner on its start page")
        suite.expect(desk.defaults.integer(forKey: DefaultsKey.cleanerLastAutoFreed) == 10
                     && desk.defaults.double(forKey: DefaultsKey.cleanerLastAutoRun) > 0, "and records what it did")
        let none = Desk("none", finds: [("optional", .leftovers, false), ("login", .loginItems, true)])
        pass(none)
        suite.expect(none.removed.isEmpty && none.defaults.double(forKey: DefaultsKey.cleanerLastAutoRun) > 0,
                     "with nothing safe to take it takes nothing and still counts as done")
    }

    private static func openPages(_ suite: TestSuite) {
        let desk = Desk("open", finds: standard)
        let page = UUID()
        desk.cleaner.viewers.update(page, visible: true)
        pass(desk)
        suite.expect(desk.passes == 1, "a page left open on its start screen does not put the pass off")

        desk.fire()
        desk.cleaner.viewers.update(page, visible: false)
        desk.cleaner.viewers.update(page, visible: true)
        desk.finishScan()
        settle { desk.cleaner.phase == .results && desk.isPutOff }
        suite.expect(desk.passes == 1 && desk.cleaner.phase == .results && desk.cleaner.items.count == 3,
                     "somebody who opens it during the pass gets the finds to review")
        suite.expect(desk.isPutOff, "and the pass waits its ten minutes")
        desk.fire()
        suite.expect(desk.cleaner.phase == .results && desk.isPutOff, "it keeps waiting while they look")
        desk.cleaner.viewers.update(page, visible: false)
        pass(desk)
        suite.expect(desk.passes == 2, "and runs once they left without changing anything")

        desk.fire()
        desk.cleaner.viewers.update(page, visible: true)
        desk.cleaner.viewers.update(page, visible: false)
        desk.finishScan()
        settle { desk.cleaner.phase == .idle }
        suite.expect(desk.passes == 3, "a page opened and closed again during the scan does not stop it")
    }

    private static func leftovers(_ suite: TestSuite) {
        let page = UUID()
        let done = Desk("done", finds: standard)
        cleanByHand(done, page: page)
        pass(done)
        suite.expect(done.passes == 2, "a finished cleaning that nobody closed does not stop the schedule")

        let watched = Desk("watched", finds: standard)
        cleanByHand(watched, page: page)
        watched.cleaner.viewers.update(page, visible: true)
        watched.fire()
        suite.expect(watched.cleaner.phase == .done(freed: 20, failed: 0) && watched.isPutOff,
                     "a summary somebody has in front stays")

        let failed = Desk("failed", finds: standard)
        failed.failures = 1
        cleanByHand(failed, page: page, closeBefore: true)
        failed.fire()
        suite.expect(failed.cleaner.phase == .done(freed: 10, failed: 1) && failed.isPutOff,
                     "failures of a cleaning by hand wait to be seen")
        suite.expect(failed.cleaner.failedItems.map(\.name) == ["safe"], "with the name of what stayed")
        failed.cleaner.viewers.update(page, visible: true)
        failed.cleaner.viewers.update(page, visible: false)
        pass(failed)
        suite.expect(failed.passes == 2, "and once seen they do not stop the schedule for good")
        suite.expect(failed.cleaner.failedItems.isEmpty, "nor are they named after another cleaning")

        let review = Desk("review", finds: standard)
        review.cleaner.scan(attended: true)
        review.finishScan()
        settle { review.cleaner.phase == .results }
        review.fire()
        suite.expect(review.passes == 0 && review.cleaner.phase == .results && review.isPutOff,
                     "a review the person started is never taken away")
    }

    private static func takenOver(_ suite: TestSuite) {
        let desk = Desk("changed", finds: standard)
        let page = UUID()
        desk.fire()
        desk.cleaner.viewers.update(page, visible: true)
        desk.finishScan()
        settle { desk.isPutOff }
        guard let optional = desk.cleaner.items.first(where: { $0.name == "optional" }) else {
            suite.expect(false, "the finds are there")
            return
        }
        desk.cleaner.setInclude(true, for: optional.id)
        desk.cleaner.viewers.update(page, visible: false)
        desk.fire()
        suite.expect(desk.passes == 0 && desk.cleaner.phase == .results && desk.isPutOff,
                     "a changed choice stays, and no pass cleans it by itself")
    }

    private static func switchedOff(_ suite: TestSuite) {
        for finished in [false, true] {
            let desk = Desk("off-\(finished)", finds: standard)
            desk.fire()
            if finished {
                desk.finishScan()
                // The results are in, the schedule has not been told yet.
                let end = Date().addingTimeInterval(5)
                while desk.cleaner.phase != .results, desk.passes == 0, Date() < end {
                    CFRunLoopRunInMode(.defaultMode, 0.01, true)
                }
            }
            desk.available = false
            desk.scheduler.syncWithPreferences()
            settle(1) { desk.cleaner.phase == .idle }
            if !finished {
                suite.expect(desk.cleaner.phase == .idle && desk.passes == 0,
                             "turning the cleaner off during a pass drops its scan")
                desk.finishScan()
                settle(0.05) { false }
                suite.expect(desk.cleaner.items.isEmpty && desk.cleaner.phase == .idle,
                             "and what that scan still finds is not kept")
            }
            desk.available = true
            desk.scheduler.syncWithPreferences()
            settle { !desk.cleaner.phase.isRunning }
            let before = desk.passes
            pass(desk)
            suite.expect(desk.passes == before + 1, "turned on again, the next pass runs (\(finished))")
        }

        let seen = Desk("seen", finds: standard)
        let page = UUID()
        seen.fire()
        seen.cleaner.viewers.update(page, visible: true)
        seen.scheduler.stop()
        seen.finishScan()
        settle { seen.cleaner.phase == .results }
        suite.expect(seen.cleaner.phase == .results && seen.passes == 0 && seen.scheduler.nextFire == nil,
                     "the scan goes on for somebody who is watching it")

        let mine = Desk("mine", finds: standard)
        mine.cleaner.scan(attended: true)
        mine.scheduler.stop()
        settle(0.05) { false }
        suite.expect(mine.cleaner.phase == .scanning, "and the person's own scan goes on whatever the schedule does")
        mine.finishScan()
        settle { mine.cleaner.phase == .results }
    }

    private static func panels(_ suite: TestSuite) {
        let desk = Desk("panels", finds: standard)
        let mine = UUID(), other = UUID()
        desk.cleaner.scan(attended: true, host: mine)
        desk.cleaner.cancelScan(from: other)
        suite.expect(desk.cleaner.phase == .scanning, "closing a panel leaves the scan of another page alone")
        desk.cleaner.cancelScan(from: mine)
        suite.expect(desk.cleaner.phase == .idle, "and cancels the one it started")
        desk.finishScan()
        settle(0.05) { false }
        desk.fire()
        desk.cleaner.cancelScan(from: mine)
        suite.expect(desk.cleaner.phase == .scanning, "a scheduled pass goes on")
        desk.finishScan()
        settle { desk.cleaner.phase == .idle }
        suite.expect(desk.passes == 1, "to its end")
    }
}
