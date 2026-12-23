// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import CoreGraphics
import Foundation

/// A main thread that only runs what it is given when the check says so, so a
/// stall lasts exactly as long as the check needs it to.
final class HeldMainThread {
    private let lock = NSLock()
    private var queue: [() -> Void] = []

    var schedule: MainThreadGate.Scheduler {
        { [self] block in lock.withLock { queue.append(block) } }
    }

    var pending: Int { lock.withLock { queue.count } }

    /// Runs everything queued, in order, on the calling thread.
    func drain() {
        while let next: () -> Void = (lock.withLock { queue.isEmpty ? nil : queue.removeFirst() }) { next() }
    }

    /// Runs only what was queued last, the way a loop started by something
    /// queued earlier serves what arrives while it runs.
    func runNewest() {
        let newest: (() -> Void)? = lock.withLock { queue.isEmpty ? nil : queue.removeLast() }
        newest?()
    }

    func waitForPending(_ count: Int) -> Bool {
        let deadline = Date().addingTimeInterval(10)
        while pending < count {
            guard Date() < deadline else { return false }
            usleep(500)
        }
        return true
    }
}

/// What a thread answering the keyboard may rely on when it needs the main
/// thread: the wait always ends, work that was given up on never runs late,
/// and a main thread that is behind is not waited for again until it is back.
enum MainThreadGateTests {
    static func run(_ suite: TestSuite) {
        answered(suite)
        stalled(suite)
        overrun(suite)
        decisions(suite)
        nestedDecisions(suite)
        caution(suite)
        markerRetry(suite)
        realMainThread(suite)
        noTapWaitsForever(suite)
        exceptionsNeverWait(suite)
        aPressIsJudgedForItsOwnWindow(suite)
    }

    /// Limits no healthy check comes near.
    private static let patient = MainThreadGate.Limits(start: 30, startAfterStall: 30, run: 30, caution: 10)

    private static func describe<Value>(_ outcome: MainThreadGate.Outcome<Value>) -> String {
        switch outcome {
        case .completed(let value): return "completed(\(value))"
        case .skipped: return "skipped"
        case .overran: return "overran"
        }
    }

    /// Asks the gate from another thread, as a tap thread would.
    private static func ask<Value>(_ gate: MainThreadGate, _ work: @escaping () -> Value,
                                   then report: @escaping (String) -> Void) {
        Thread.detachNewThread { report(describe(gate.run(work))) }
    }

    private static func finished(_ done: DispatchSemaphore) -> Bool { done.wait(timeout: .now() + 10) == .success }

    private static func answered(_ suite: TestSuite) {
        let main = HeldMainThread()
        let gate = MainThreadGate(schedule: main.schedule, limits: patient)
        let done = DispatchSemaphore(value: 0)
        var outcome = "none"
        ask(gate, { 42 }) { outcome = $0; done.signal() }
        guard main.waitForPending(1) else { return suite.expect(false, "the work never reached the main thread") }
        main.drain()
        suite.expect(finished(done) && outcome == "completed(42)", "work taken in time is answered, got \(outcome)")
        suite.expect(!gate.isStalled && main.pending == 0, "and leaves no stall and no marker behind")
    }

    private static func stalled(_ suite: TestSuite) {
        let main = HeldMainThread()
        let gate = MainThreadGate(schedule: main.schedule, limits: .init(start: 0.02, startAfterStall: 30, run: 30),
                                  clock: { 100 })
        let done = DispatchSemaphore(value: 0)
        var outcome = "none"
        var ran = 0
        ask(gate, { ran += 1 }) { outcome = $0; done.signal() }
        suite.expect(finished(done) && outcome == "skipped", "a held main thread is given up on, got \(outcome)")
        suite.expect(gate.isStalled && main.pending == 2, "the withdrawn work and one marker stay queued")

        let started = ProcessInfo.processInfo.systemUptime
        let later = describe(gate.run { ran += 1 })
        let waited = ProcessInfo.processInfo.systemUptime - started
        suite.expect(later == "skipped" && main.pending == 2 && waited < 0.02,
                     "the next key does not wait at all while it is held, took \(waited) s")

        main.drain()
        suite.expect(ran == 0 && !gate.isStalled, "nothing withdrawn runs once the main thread is back")
        ask(gate, { ran += 1 }) { outcome = $0; done.signal() }
        guard main.waitForPending(1) else { return suite.expect(false, "no work after the stall") }
        main.drain()
        suite.expect(finished(done) && ran == 1, "and it is asked again from then on")
    }

    private static func overrun(_ suite: TestSuite) {
        let main = HeldMainThread()
        let gate = MainThreadGate(schedule: main.schedule, limits: .init(start: 30, startAfterStall: 30, run: 0.02))
        let release = DispatchSemaphore(value: 0)
        var outcome = "none"
        ask(gate, { _ = finished(release) }) { outcome = $0; release.signal() }
        guard main.waitForPending(1) else { return suite.expect(false, "the work never reached the main thread") }
        main.drain()
        suite.expect(outcome == "overran", "work that started and drags on is not waited for either, got \(outcome)")
        suite.expect(!gate.isStalled, "the stall ends when the main thread gets past it")
    }

    private static func decide(_ gate: MainThreadGate, _ work: @escaping (() -> Bool, (Bool) -> Bool) -> Void,
                               then report: @escaping (Bool) -> Void) {
        Thread.detachNewThread { report(gate.runDeciding(work)) }
    }

    private static func decisions(_ suite: TestSuite) {
        let main = HeldMainThread()
        let gate = MainThreadGate(schedule: main.schedule, limits: .init(start: 30, startAfterStall: 30, run: 0.05))
        for commitsFirst in [false, true] {
            let done = DispatchSemaphore(value: 0)
            var consumed = false
            var actions = 0
            var stillPending = true
            decide(gate, { pending, commit in
                // Holds either the last read or the first effect until the
                // tap has already answered the key.
                if !commitsFirst { _ = finished(done) }
                if commit(true) { actions += 1 }
                if commit(true) { actions += 1 }
                if commitsFirst { _ = finished(done) }
                stillPending = pending()
            }, then: { consumed = $0; done.signal() })
            guard main.waitForPending(1) else { return suite.expect(false, "the key never reached the main thread") }
            main.drain()
            suite.expect(consumed == commitsFirst && actions == (commitsFirst ? 1 : 0) && !stillPending,
                         commitsFirst ? "a key claimed in time is ours even if the action drags on"
                             : "a key already let go can no longer be acted on")
        }
    }

    /// A menu or an alert turns the main loop inside a decision, and the key
    /// that arrives then must not take the verdict of the one outside.
    private static func nestedDecisions(_ suite: TestSuite) {
        let main = HeldMainThread()
        let gate = MainThreadGate(schedule: main.schedule, limits: patient)
        let outerDone = DispatchSemaphore(value: 0), innerDone = DispatchSemaphore(value: 0)
        var outer = false, inner = true
        decide(gate, { _, commit in
            main.runNewest()
            _ = commit(true)
        }, then: { outer = $0; outerDone.signal() })
        guard main.waitForPending(1) else { return suite.expect(false, "missing outer key") }
        decide(gate, { _, commit in _ = commit(false) }, then: { inner = $0; innerDone.signal() })
        guard main.waitForPending(2) else { return suite.expect(false, "missing inner key") }
        main.drain()
        suite.expect(finished(outerDone) && finished(innerDone) && outer && !inner,
                     "each key keeps its own verdict inside a nested loop")
    }

    private static func caution(_ suite: TestSuite) {
        let main = HeldMainThread()
        var now: TimeInterval = 100
        let gate = MainThreadGate(schedule: main.schedule,
                                  limits: .init(start: 0.02, startAfterStall: 0.005, run: 30, caution: 10),
                                  clock: { now })
        _ = gate.run {}
        suite.expect(gate.isStalled && gate.startLimit == 0.02, "the stall under test was produced")
        now = 250
        main.drain()
        suite.expect(gate.startLimit == 0.005, "after a stall the main thread is waited for more briefly")
        now = 260
        suite.expect(gate.startLimit == 0.02, "and for the full time again once that is over")
    }

    private static func markerRetry(_ suite: TestSuite) {
        let main = HeldMainThread()
        var now: TimeInterval = 100
        let gate = MainThreadGate(schedule: main.schedule, limits: .init(start: 0.02, markerRetry: 5), clock: { now })
        _ = gate.run {}
        now = 104.9
        _ = gate.run {}
        suite.expect(main.pending == 2, "a stall that just began has one marker")
        now = 105
        _ = gate.run {}
        suite.expect(main.pending == 3, "one that goes on is given another")
        main.runNewest()
        suite.expect(!gate.isStalled, "reaching any of them ends the stall")
        main.drain()
        suite.expect(!gate.isStalled, "and the one held up changes nothing")
    }

    /// The two gates the taps use, against the real main thread, which is this
    /// one: it takes work only while the check turns its run loop.
    private static func realMainThread(_ suite: TestSuite) {
        for (name, gate) in [("run loop", MainThreadGate.main), ("queue", MainThreadGate.mainQueue)] {
            let done = DispatchSemaphore(value: 0)
            var outcome = "none"
            var onMain = false
            ask(gate, { onMain = Thread.isMainThread }) { outcome = $0; done.signal() }
            suite.expect(turnMainLoop(until: done) && onMain && outcome == "completed(())",
                         "the main \(name) answers, got \(outcome)")
            var ran = false
            let started = ProcessInfo.processInfo.systemUptime
            ask(gate, { ran = true }) { outcome = $0; done.signal() }
            _ = finished(done)
            let waited = ProcessInfo.processInfo.systemUptime - started
            suite.expect(outcome == "skipped" && waited < 1,
                         "a held main \(name) is left alone inside the second a tap has, took \(waited) s")
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            suite.expect(!ran && !gate.isStalled, "the main \(name) recovers without running the old key")
        }
        // An alert opened from a main-queue block keeps that queue shut.
        let finishedInside = DispatchSemaphore(value: 0)
        var inside = "none"
        DispatchQueue.main.async {
            let answered = DispatchSemaphore(value: 0)
            ask(MainThreadGate.main, { true }) { inside = $0; answered.signal() }
            _ = turnMainLoop(until: answered)
            finishedInside.signal()
        }
        suite.expect(turnMainLoop(until: finishedInside) && inside == "completed(true)",
                     "keys are still answered while an alert is open, got \(inside)")
    }

    static func turnMainLoop(until done: DispatchSemaphore, limit: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(limit)
        while Date() < deadline {
            if done.wait(timeout: .now()) == .success { return true }
            CFRunLoopRunInMode(.defaultMode, 0.01, true)
        }
        return false
    }

    /// Every file that creates an event tap: none may go back to waiting for
    /// the main queue with no limit, which stops typing in every app.
    private static func noTapWaitsForever(_ suite: TestSuite) {
        let root = URL(fileURLWithPath: "Sources/RyzenStatus/Services", isDirectory: true)
        let files = (FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
            .filter { $0.pathExtension == "swift" }
        var taps = 0
        for file in files {
            guard let source = try? String(contentsOf: file, encoding: .utf8),
                  source.contains("tapCreate(") || source.contains("EventTap(") else { continue }
            taps += 1
            suite.expect(!source.contains("DispatchQueue.main.sync"),
                         "\(file.lastPathComponent) waits for the main queue only through a limit")
        }
        suite.expect(taps > 15, "the taps were found (\(taps))")
    }

    /// The button taps ask about the app in front from the pointer thread.
    private static func exceptionsNeverWait(_ suite: TestSuite) {
        let key = MouseExceptionScope.navigation.defaultsKey
        let before = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(["com.example.listed"], forKey: key)
        defer { UserDefaults.standard.set(before, forKey: key) }
        let point = CGPoint(x: 50, y: 50)
        let window = MouseAppExceptionSupport.Window(frame: CGRect(x: 0, y: 0, width: 100, height: 100),
                                                     layer: 0, processID: 4242)
        let exceptions = MouseAppExceptions(uptime: { 1 }, onScreenWindows: { [window] }, receivingWindow: { _ in nil },
                                            identitiesForProcess: { _ in ["com.example.other"] })
        suite.expect(!exceptions.excludesActionTarget(.navigation, at: point), "an app off the list is not excluded")
        let done = DispatchSemaphore(value: 0)
        var excluded = true
        Thread.detachNewThread {
            excluded = exceptions.excludesActionTarget(.navigation, at: point)
            done.signal()
        }
        // This thread is held here, as a busy main thread would be.
        let answered = done.wait(timeout: .now() + 1) == .success
        suite.expect(answered && !excluded, "a side click is judged without the main thread")
        if !answered { _ = turnMainLoop(until: done) }
    }

    /// Presses are far apart: no earlier one left the answer for this one, and
    /// the answer to an old one may name another app in the same place.
    private static func aPressIsJudgedForItsOwnWindow(_ suite: TestSuite) {
        let key = MouseExceptionScope.navigation.defaultsKey
        let before = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(["com.example.listed"], forKey: key)
        defer { UserDefaults.standard.set(before, forKey: key) }
        let point = CGPoint(x: 50, y: 50)
        let window = MouseAppExceptionSupport.Window(frame: CGRect(x: 0, y: 0, width: 100, height: 100),
                                                     layer: 0, processID: 4242)
        var now: TimeInterval = 1
        var app = "com.example.other"
        let exceptions = MouseAppExceptions(uptime: { now }, onScreenWindows: { [window] }, receivingWindow: { _ in nil },
                                            identitiesForProcess: { _ in [app] })
        func press(holdingMain: Bool = false) -> Bool? {
            let done = DispatchSemaphore(value: 0)
            var excluded: Bool?
            Thread.detachNewThread {
                excluded = exceptions.excludesActionTarget(.navigation, at: point)
                done.signal()
            }
            if holdingMain { return done.wait(timeout: .now() + 2) == .success ? excluded : nil }
            return turnMainLoop(until: done) ? excluded : nil
        }
        suite.expect(press() == false, "the first side click over a window works, with other apps on the list")
        now += 60
        app = "com.example.listed"
        suite.expect(press() == true, "a listed app keeps its click where another app was a minute ago")
        now += 60
        app = "com.example.other"
        suite.expect(press() == false, "and the app that comes back gets its command at once")
        now += 60
        let clock = ContinuousClock()
        var excluded: Bool?
        let took = clock.measure { excluded = press(holdingMain: true) }
        suite.expect(excluded == true && took < .seconds(1),
                     "with the main thread stuck the click goes on to its app, untouched (\(took))")
    }
}
