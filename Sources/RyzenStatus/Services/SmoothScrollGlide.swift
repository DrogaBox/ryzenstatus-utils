// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import CoreGraphics
import CoreVideo
import Foundation

/// Tells the glide when its next frame is due. Every call comes from the
/// glide's own thread.
protocol SmoothScrollFrameClock: AnyObject {
    /// Runs the clock for the display at `point`, starting it if it is paused.
    /// `displaysChanged` drops what it knew about the displays before.
    func follow(_ point: CGPoint, displaysChanged: Bool)
    /// Waits for the next frame.
    func next() -> SmoothScrollSupport.FrameTime
    func pause()
}

/// The glide and the thread that replays it.
///
/// The wheel tap leaves distance here and goes back to answering the window
/// server; a thread of its own turns that distance into frames. The main
/// thread is in neither path, so an app busy drawing delays no frame, and the
/// tap never waits for a frame to be sent. One instance lives as long as the
/// tap it belongs to: once closed it takes no more ticks, sends no more frames
/// and its thread ends.
final class SmoothScrollGlide {
    /// Guards the four below. Held only to read or change them, never while a
    /// frame is on its way to the window server or the clock is waiting.
    private let condition = NSCondition()
    private var glide = SmoothScrollSupport.Glide()
    private var displaysChanged = false
    private var started = false
    private var closed = false

    /// Held from taking a frame until it has been sent, so `close` can tell
    /// when the last one is out. The tap never takes it: a post is a message
    /// to the window server, and the first one of a process takes tens of
    /// milliseconds.
    private let postLock = NSLock()
    private let clock: SmoothScrollFrameClock
    private let post: (SmoothScrollSupport.Glide.Output) -> Void

    init(clock: SmoothScrollFrameClock = SmoothScrollDisplayClock(),
         post: @escaping (SmoothScrollSupport.Glide.Output) -> Void) {
        self.clock = clock
        self.post = post
    }

    /// Starts the thread, which sleeps until the first tick. It keeps this
    /// object alive until `close`.
    func start() {
        let first = condition.withLock { () -> Bool in
            guard !started, !closed else { return false }
            started = true
            return true
        }
        guard first else { return }
        let thread = Thread { [self] in run() }
        thread.name = "RyzenStatus Scroll Glide"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// Adds a wheel tick's distance. False once closed, when nothing will
    /// replay it and the tick has to go on to its app instead.
    func add(_ tick: SmoothScrollSupport.Glide.Tick) -> Bool {
        condition.withLock {
            guard !closed else { return false }
            glide.add(tick)
            condition.signal()
            return true
        }
    }

    /// Drops whatever distance is left. The thread goes back to sleep at its
    /// next frame.
    func cancel() {
        condition.withLock { glide.reset() }
    }

    /// The displays were rearranged, so the clock looks its display up again.
    func displaysDidChange() {
        condition.withLock { displaysChanged = true }
    }

    /// Ends the glide for good. No frame is sent once it returns: one already
    /// on its way out is waited for, with a limit so the main thread can never
    /// hang on a window server that stopped answering.
    func close() {
        condition.withLock {
            closed = true
            glide.reset()
            condition.signal()
        }
        if postLock.lock(before: Date(timeIntervalSinceNow: 0.25)) {
            postLock.unlock()
        }
    }

    // MARK: - The glide thread

    private func run() {
        while waitForDistance() {
            while let place = nextPlace() {
                clock.follow(place.point, displaysChanged: place.displaysChanged)
                emit(clock.next())
            }
            clock.pause()
        }
    }

    private func waitForDistance() -> Bool {
        condition.withLock {
            while !closed, !glide.isActive { condition.wait() }
            return !closed
        }
    }

    /// Where the glide is going, or nil once it has nothing left to do.
    private func nextPlace() -> (point: CGPoint, displaysChanged: Bool)? {
        condition.withLock {
            guard !closed, let point = glide.point else { return nil }
            defer { displaysChanged = false }
            return (point, displaysChanged)
        }
    }

    private func emit(_ time: SmoothScrollSupport.FrameTime) {
        postLock.withLock {
            let output = condition.withLock { closed ? nil : glide.advance(to: time) }
            guard let output else { return }
            autoreleasepool { post(output) }
        }
    }
}

/// Frame times from the display under the pointer, so the glide moves once per
/// frame that display shows: 144 times a second on one screen and 60 on the
/// next.
///
/// A `CVDisplayLink` calls from a thread of its own and is made from a display
/// id, where a `CADisplayLink` has to come from an `NSScreen` on the main
/// thread. Its callback only leaves the time behind: stopping a link waits for
/// a callback in progress, so one that took the glide's lock could hang it.
final class SmoothScrollDisplayClock: SmoothScrollFrameClock {
    /// A link that stays quiet this long belongs to a display that went to
    /// sleep or away. Even at 24 Hz a frame comes sooner.
    private static let silence: TimeInterval = 0.1
    /// How long the timer stands in before a glide tries that display's link
    /// again. The wheel can be what wakes a display, and nothing announces
    /// that its link works from then on.
    private static let retryInterval: TimeInterval = 10

    private let beat = Beat()
    /// Nil while the display has no working link and the timer stands in.
    private var link: CVDisplayLink?
    private var linkRetryAt: TimeInterval = 0
    private var displayID = kCGNullDirectDisplay
    private var resolvedPoint: CGPoint?
    private var period = SmoothScrollSupport.frameInterval
    private var isRunning = false
    private var restarted = true

    deinit { pause() }

    func follow(_ point: CGPoint, displaysChanged: Bool) {
        if displaysChanged { forgetDisplay() }
        if point != resolvedPoint {
            let current = Self.display(at: point)
            if current != displayID {
                forgetDisplay()
                displayID = current
            }
            resolvedPoint = point
        }
        guard !isRunning else { return }
        isRunning = true
        restarted = true
        beat.clear()
        if link == nil, ProcessInfo.processInfo.systemUptime >= linkRetryAt {
            link = makeLink(for: displayID)
            if link == nil { giveUpOnLink() }
        }
        if let link, CVDisplayLinkStart(link) != kCVReturnSuccess { giveUpOnLink() }
    }

    func next() -> SmoothScrollSupport.FrameTime {
        defer { restarted = false }
        if let link {
            if let timestamp = beat.take(within: Self.silence) {
                return .init(timestamp: timestamp, period: period, restarted: restarted)
            }
            CVDisplayLinkStop(link)
            giveUpOnLink()
            restarted = true
        }
        // No link: the timer keeps the glide moving, its first frame at once.
        if !restarted { Thread.sleep(forTimeInterval: SmoothScrollSupport.frameInterval) }
        return .init(timestamp: ProcessInfo.processInfo.systemUptime,
                     period: SmoothScrollSupport.frameInterval, restarted: restarted)
    }

    func pause() {
        guard isRunning else { return }
        isRunning = false
        if let link { CVDisplayLinkStop(link) }
    }

    private func forgetDisplay() {
        pause()
        link = nil
        linkRetryAt = 0
        displayID = kCGNullDirectDisplay
        resolvedPoint = nil
    }

    private func giveUpOnLink() {
        link = nil
        linkRetryAt = ProcessInfo.processInfo.systemUptime + Self.retryInterval
    }

    /// The point is in the global coordinates events use, origin top-left.
    /// Asked of CoreGraphics because `NSScreen` belongs to the main thread.
    private static func display(at point: CGPoint) -> CGDirectDisplayID {
        var found: CGDirectDisplayID = 0
        var count: UInt32 = 0
        guard CGGetDisplaysWithPoint(point, 1, &found, &count) == .success, count > 0 else {
            return CGMainDisplayID()
        }
        return found
    }

    private func makeLink(for displayID: CGDirectDisplayID) -> CVDisplayLink? {
        var created: CVDisplayLink?
        guard displayID != kCGNullDirectDisplay,
              CVDisplayLinkCreateWithCGDisplay(displayID, &created) == kCVReturnSuccess,
              let created else { return nil }
        let nominal = CVDisplayLinkGetNominalOutputVideoRefreshPeriod(created)
        period = nominal.timeValue > 0 && nominal.timeScale > 0
            ? Double(nominal.timeValue) / Double(nominal.timeScale)
            : SmoothScrollSupport.frameInterval
        // The link owns the block and the block owns the beat, so a late
        // callback never finds either gone.
        let frequency = CVGetHostClockFrequency()
        CVDisplayLinkSetOutputHandler(created) { [beat] _, _, output, _, _ in
            beat.mark(Double(output.pointee.hostTime) / frequency)
            return kCVReturnSuccess
        }
        return created
    }

    /// The newest frame time a link left, handed from its thread to the
    /// glide's. Frames nobody waited for are not queued: a thread that comes
    /// back late takes one frame for all the time that went by, not a burst.
    final class Beat {
        private let lock = NSLock()
        /// Signalled once per value waiting to be taken.
        private let ready = DispatchSemaphore(value: 0)
        private var latest: TimeInterval?

        func mark(_ timestamp: TimeInterval) {
            let wasEmpty = lock.withLock { () -> Bool in
                defer { latest = timestamp }
                return latest == nil
            }
            if wasEmpty { ready.signal() }
        }

        func take(within limit: TimeInterval) -> TimeInterval? {
            guard ready.wait(timeout: .now() + limit) == .success else { return nil }
            return lock.withLock {
                defer { latest = nil }
                return latest
            }
        }

        func clear() { _ = take(within: 0) }
    }
}
