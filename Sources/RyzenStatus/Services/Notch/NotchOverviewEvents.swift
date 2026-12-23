// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import ApplicationServices
import Combine

/// When the island asks for the list of windows, to know that Mission Control
/// is up. The checks themselves belong to `NotchWindowHost`.
struct NotchOverviewWatch {
    /// The Dock can announce an overview before its window is on screen.
    static let settling: TimeInterval = 1
    /// How far before the island went away an announcement still belongs to
    /// that overview.
    private static let announcementReach: TimeInterval = 3

    private var lastEvent: TimeInterval = -.infinity
    private var concealedAt: TimeInterval?

    mutating func eventArrived(at now: TimeInterval) { lastEvent = now }

    private func awaitsOverview(up: Bool, now: TimeInterval) -> Bool {
        up || now < lastEvent + Self.settling
    }

    func checkInterval(overviewUp: Bool, now: TimeInterval) -> TimeInterval {
        awaitsOverview(up: overviewUp, now: now) ? 0.08 : 0.25
    }

    /// While the Dock announces overviews, a resting island has nothing to ask.
    func polls(overviewUp: Bool, dockAnnounces: Bool, now: TimeInterval) -> Bool {
        !dockAnnounces || awaitsOverview(up: overviewUp, now: now)
    }

    mutating func concealed(at now: TimeInterval) { concealedAt = now }

    /// Whether the overview that just ended came and went without a word from
    /// the Dock. Asked once the desktop is back, so an announcement that lost
    /// the race with its own window still counts.
    mutating func endedUnannounced() -> Bool {
        defer { concealedAt = nil }
        guard let concealedAt else { return false }
        return lastEvent < concealedAt - Self.announcementReach
    }
}

/// Before macOS 27 the Dock posts accessibility notifications as Mission
/// Control, App Exposé and Show Desktop open and close. While they are
/// observed, a resting island reads the window list when one arrives rather
/// than four times a second. The names are private: a Dock that does not know
/// one refuses it, and the island polls as it always did. So it does on
/// macOS 27, which draws the overview elsewhere, and without Accessibility.
///
/// Main thread only. At rest it holds one observer and one process source,
/// both silent; it has no timer unless the Dock is missing or still starting.
final class NotchOverviewEvents {
    enum Change {
        /// An overview opened or closed.
        case overview
        /// `observing` changed.
        case observation
    }

    /// What this asks of the system, replaced in tests.
    struct Dock {
        var supported: Bool
        var trusted: AnyPublisher<Bool, Never>
        var processID: () -> pid_t?
        /// Asks for the notifications away from the main thread, which a busy
        /// Dock would hold, and answers on it: nil when one was refused.
        var register: (pid_t, _ event: @escaping () -> Void, _ done: @escaping (AnyCancellable?) -> Void) -> Void
        var onExit: (pid_t, @escaping () -> Void) -> AnyCancellable
        var after: (TimeInterval, @escaping () -> Void) -> AnyCancellable
    }

    /// Ends one island's interest; the Dock is released with the last one.
    final class Subscription {
        fileprivate var cancel: (() -> Void)?
        func invalidate() { cancel?(); cancel = nil }
        deinit { cancel?() }
    }

    static let shared = NotchOverviewEvents(dock: .live)

    var observing: Bool { registration != nil }

    /// A Dock that has just started can refuse the notifications for a moment.
    /// One that keeps refusing them is left alone until it is replaced.
    static let maximumAttempts = 8
    private static let longestWait: TimeInterval = 30

    private let dock: Dock
    private var handlers: [UUID: (Change) -> Void] = [:]
    private var permission: AnyCancellable?
    private var trusted = false
    private var pid: pid_t?
    private var exit: AnyCancellable?
    private var registration: AnyCancellable?
    private var retry: AnyCancellable?
    private var attempts = 0
    /// Answers that belong to an earlier Dock, or to a stopped watch, are dropped.
    private var generation = 0

    init(dock: Dock) { self.dock = dock }

    func subscribe(_ handler: @escaping (Change) -> Void) -> Subscription {
        let id = UUID()
        handlers[id] = handler
        if handlers.count == 1, dock.supported {
            permission = dock.trusted.removeDuplicates().sink { [weak self] in self?.trustChanged($0) }
        }
        let subscription = Subscription()
        subscription.cancel = { [weak self] in
            guard let self, self.handlers.removeValue(forKey: id) != nil, self.handlers.isEmpty else { return }
            self.permission = nil
            self.trusted = false
            self.release()
        }
        return subscription
    }

    /// The Dock took the names and then kept quiet through an overview. The
    /// islands poll again until another Dock starts.
    func distrust() {
        guard observing else { return }
        registration = nil
        notify(.observation)
    }

    private func trustChanged(_ value: Bool) {
        trusted = value
        if value { attach() } else { release() }
    }

    private func attach() {
        guard trusted, !handlers.isEmpty, pid == nil else { return }
        guard let found = dock.processID() else { scheduleRetry(); return }
        pid = found
        exit = dock.onExit(found) { [weak self] in
            guard let self, self.pid == found else { return }
            let waited = self.attempts
            self.release()
            // The list of processes can still name the one that is gone.
            self.attempts = waited
            self.scheduleRetry()
        }
        // It may have gone in the meantime, and told so already.
        if pid == found { register(found) }
    }

    private func register(_ pid: pid_t) {
        let ticket = generation
        dock.register(pid, { [weak self] in
            guard let self, self.generation == ticket, self.observing else { return }
            self.notify(.overview)
        }, { [weak self] registration in
            guard let self, self.generation == ticket else { return }
            guard let registration else {
                if self.attempts < Self.maximumAttempts { self.scheduleRetry() }
                return
            }
            self.attempts = 0
            self.registration = registration
            self.notify(.observation)
        })
    }

    private func scheduleRetry() {
        let wait = min(Self.longestWait, 0.5 * pow(2, Double(attempts)))
        attempts = min(attempts + 1, Self.maximumAttempts)
        retry = dock.after(wait) { [weak self] in
            guard let self else { return }
            self.retry = nil
            if let pid = self.pid { self.register(pid) } else { self.attach() }
        }
    }

    private func release() {
        let observed = observing
        generation += 1
        attempts = 0
        pid = nil
        exit = nil
        retry = nil
        registration = nil
        if observed { notify(.observation) }
    }

    private func notify(_ change: Change) {
        for handler in handlers.values { handler(change) }
    }
}

extension NotchOverviewEvents.Dock {
    static let notifications = ["AXExposeShowAllWindows", "AXExposeShowFrontWindows",
                                "AXExposeShowDesktop", "AXExposeExit"]

    static var live: Self {
        let queue = DispatchQueue(label: "com.ryzenstatus.notch.overview-events", qos: .utility)
        let supported: Bool
        if #available(macOS 27, *) { supported = false } else { supported = true }
        return Self(
            supported: supported,
            trusted: Deferred { Permissions.shared.$accessibility }.eraseToAnyPublisher(),
            processID: {
                NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock")
                    .first { !$0.isTerminated }?.processIdentifier
            },
            register: { pid, event, done in
                queue.async {
                    let registration = NotchOverviewRegistration(pid: pid, event: event)
                    DispatchQueue.main.async {
                        registration?.start()
                        done(registration.map { held in AnyCancellable { held.stop() } })
                    }
                }
            },
            onExit: { pid, gone in
                let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
                source.setEventHandler(handler: gone)
                source.resume()
                return AnyCancellable { source.cancel() }
            },
            after: { delay, action in
                let work = DispatchWorkItem(block: action)
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
                return AnyCancellable { work.cancel() }
            })
    }
}

/// The Dock's four notifications, heard on the main run loop between `start`
/// and `stop`.
private final class NotchOverviewRegistration {
    private let observer: AXObserver
    private let event: () -> Void

    /// Nil unless the Dock takes all four.
    init?(pid: pid_t, event: @escaping () -> Void) {
        var created: AXObserver?
        let callback: AXObserverCallback = { _, _, _, context in
            guard let context else { return }
            Unmanaged<NotchOverviewRegistration>.fromOpaque(context).takeUnretainedValue().event()
        }
        guard AXObserverCreate(pid, callback, &created) == .success, let created else { return nil }
        observer = created
        self.event = event
        let dock = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(dock, 0.5)
        let context = Unmanaged.passUnretained(self).toOpaque()
        for name in NotchOverviewEvents.Dock.notifications
        where AXObserverAddNotification(created, dock, name as CFString, context) != .success { return nil }
    }

    func start() {
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }

    func stop() {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }
}
