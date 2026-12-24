// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// A wait for the main thread that always ends, for the threads that answer
/// the keyboard.
///
/// A thread answering the window server holds the event it was given until it
/// answers. Work that has to happen on the main thread therefore cannot be
/// waited for without a limit: a main thread that is busy drawing, asking
/// Accessibility or coming back from display sleep would stop typing in every
/// app for as long as it takes.
///
/// The gate hands the work to the main thread and waits for two things, each
/// with its own limit: for the work to start, and then for it to finish. Work
/// that did not start in time is withdrawn and never runs. While the main
/// thread is known to be behind, later requests are refused at once instead
/// of each paying the wait again, until the main thread reaches the marker the
/// gate left for it.
///
/// Clicks have their own way there, `PointerTapQuestion`: a press that a
/// feature already took has to be waited for whatever it takes, or the app
/// underneath gets half a click.
final class MainThreadGate {
    enum Outcome<Value> {
        /// The work ran and this is what it returned.
        case completed(Value)
        /// The work did not start in time and never will.
        case skipped
        /// The work started and did not finish in time. It keeps running, and
        /// nobody reads what it returns.
        case overran
    }

    struct Limits {
        /// How long the main thread has to start the work. Kept under the
        /// second the window server is said to give a tap, so an event is
        /// let go here before the tap would be switched off over it.
        var start: TimeInterval = 0.75
        /// The same, for a while after it fell behind: a main thread that
        /// stalls in bursts should not cost a full wait every time.
        var startAfterStall: TimeInterval = 0.25
        /// How long the work has to finish once it started.
        var run: TimeInterval = 1.0
        /// How long `startAfterStall` applies after the main thread caught up.
        var caution: TimeInterval = 10
        /// How long a stall may go on before another marker is queued for the
        /// main thread. A marker waits with what was queued around it when
        /// something ahead of it runs a loop of its own, while a marker
        /// queued later is served inside that loop.
        var markerRetry: TimeInterval = 5
    }

    /// Queues a block for the main thread. Never runs it inline.
    typealias Scheduler = (@escaping () -> Void) -> Void

    /// Served by the main run loop's own block list, which also turns inside a
    /// menu, a modal alert or another main-queue block, where the main queue
    /// stands still.
    static let main = MainThreadGate(schedule: { block in
        let main = CFRunLoopGetMain()
        CFRunLoopPerformBlock(main, CFRunLoopMode.commonModes.rawValue, block)
        CFRunLoopWakeUp(main)
    })

    /// Served in order with everything else on the main queue, for the work
    /// that must not overtake what the same thread queued there before it.
    static let mainQueue = MainThreadGate(schedule: { block in
        DispatchQueue.main.async(execute: block)
    })

    private enum State {
        case pending, running, finished, abandoned, expired
    }

    private final class Ticket {
        var state = State.pending
        /// When a decision still being made stops counting.
        var deadline = DispatchTime.distantFuture
        var decision: Bool?
        /// Signalled when the work starts and again when it finishes in time.
        let progress = DispatchSemaphore(value: 0)
    }

    private final class Box<Value> {
        var value: Value?
    }

    private let schedule: Scheduler
    private let limits: Limits
    private let clock: () -> TimeInterval
    private let lock = NSLock()
    private var stalled = false
    private var markerQueuedAt: TimeInterval = 0
    private var cautiousUntil: TimeInterval = 0

    init(schedule: @escaping Scheduler,
         limits: Limits = Limits(),
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.schedule = schedule
        self.limits = limits
        self.clock = clock
    }

    /// Whether the main thread is known to be behind right now.
    var isStalled: Bool { lock.withLock { stalled } }

    /// How long the main thread has to start work asked for now.
    var startLimit: TimeInterval { lock.withLock { startLimitLocked() } }

    private func startLimitLocked() -> TimeInterval {
        clock() < cautiousUntil ? limits.startAfterStall : limits.start
    }

    /// Runs `work` on the main thread and waits for it within the limits.
    /// Never call this on the main thread, nor holding a lock it takes.
    func run<Value>(_ work: @escaping () -> Value) -> Outcome<Value> {
        run(ticket: Ticket(), work)
    }

    /// Asks the main thread whether a key is ours, and answers true only when
    /// it is to be swallowed.
    ///
    /// The work calls `commit` with the verdict immediately before acting on
    /// it. A false return forbids the action: the key was already let go, and
    /// doing its work now would do it late and a second time. A verdict that
    /// was accepted stands even if the action that follows outlasts the wait.
    /// `pending` only saves asking for more once the key is gone; it never
    /// authorizes anything. A key nobody claimed passes.
    func runDeciding(_ work: @escaping (_ pending: () -> Bool,
                                        _ commit: (_ consume: Bool) -> Bool) -> Void) -> Bool {
        let ticket = Ticket()
        let _: Outcome<Void> = run(ticket: ticket, deciding: true) { [self] in
            func pendingLocked() -> Bool {
                ticket.state == .running && ticket.decision == nil && DispatchTime.now() < ticket.deadline
            }
            work({ lock.withLock { pendingLocked() } }) { consume in
                lock.withLock {
                    guard pendingLocked() else { return false }
                    ticket.decision = consume
                    return true
                }
            }
        }
        // Expiring and committing take the same lock: a decision that is not
        // here by now can no longer be made.
        return lock.withLock { ticket.decision ?? false }
    }

    private func run<Value>(ticket: Ticket, deciding: Bool = false,
                            _ work: @escaping () -> Value) -> Outcome<Value> {
        lock.lock()
        if stalled {
            let now = clock()
            let retryMarker = now - markerQueuedAt >= limits.markerRetry
            if retryMarker { markerQueuedAt = now }
            lock.unlock()
            if retryMarker { scheduleRecovery() }
            return .skipped
        }
        let startDeadline = DispatchTime.now() + startLimitLocked()
        lock.unlock()

        let box = Box<Value>()
        schedule { [self] in
            lock.lock()
            // A decision that starts past its deadline must not start at all,
            // even if the waiting thread has not noticed the time yet.
            guard ticket.state == .pending, !deciding || DispatchTime.now() < startDeadline else {
                lock.unlock()
                return
            }
            ticket.state = .running
            ticket.deadline = .now() + limits.run
            lock.unlock()
            ticket.progress.signal()

            let value = work()

            lock.lock()
            let awaited = ticket.state == .running
            if awaited {
                box.value = value
                ticket.state = .finished
            }
            lock.unlock()
            if awaited { ticket.progress.signal() }
        }

        if ticket.progress.wait(timeout: startDeadline) == .timedOut {
            lock.lock()
            if ticket.state == .pending {
                ticket.state = .abandoned
                let needsMarker = noteStallLocked()
                lock.unlock()
                if needsMarker { scheduleRecovery() }
                return .skipped
            }
            lock.unlock()
        }

        // The work started. Each wake is checked against the state, since the
        // start signal may still be waiting to be taken here.
        let deadline = lock.withLock { ticket.deadline }
        while true {
            let timedOut = ticket.progress.wait(timeout: deadline) == .timedOut
            lock.lock()
            if ticket.state == .finished, let value = box.value {
                lock.unlock()
                return .completed(value)
            }
            guard timedOut else {
                lock.unlock()
                continue
            }
            ticket.state = .expired
            let needsMarker = noteStallLocked()
            lock.unlock()
            if needsMarker { scheduleRecovery() }
            return .overran
        }
    }

    /// Returns whether this call began the stall, which is when the marker
    /// for the main thread has to be queued.
    private func noteStallLocked() -> Bool {
        guard !stalled else { return false }
        stalled = true
        markerQueuedAt = clock()
        return true
    }

    /// Queued behind everything the main thread still has to get through, so
    /// reaching it means the main thread is answering again.
    private func scheduleRecovery() {
        schedule { [self] in
            lock.withLock {
                stalled = false
                cautiousUntil = clock() + limits.caution
            }
        }
    }
}
