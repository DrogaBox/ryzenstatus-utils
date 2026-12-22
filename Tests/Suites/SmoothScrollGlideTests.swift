// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import CoreGraphics
import Foundation

/// The glide away from the main thread: every tick's distance arrives, in the
/// same frames as before, whatever the main thread or the window server is
/// doing, and nothing arrives once it is closed.
enum SmoothScrollGlideTests {
    private typealias Support = SmoothScrollSupport

    static func run(_ suite: TestSuite) {
        guard let template = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2,
                                     wheel1: 1, wheel2: 0, wheel3: 0) else {
            suite.expect(false, "a wheel event can be built")
            return
        }
        framesMatchTheEngine(suite, template)
        tailIsDropped(suite, template)
        clockCannotStallTheGlide(suite, template)
        framesIgnoreTheMainThread(suite, template)
        tapNeverWaitsForAFrame(suite, template)
        nothingAfterClose(suite, template)
        beatKeepsOnlyTheNewest(suite)
        displayClockKeepsGoing(suite)
        wheelThreadIsNotThePointerOne(suite)
    }

    private static func tick(_ template: CGEvent, vertical: Double = 0, horizontal: Double = 0,
                             at point: CGPoint = CGPoint(x: 100, y: 100), window: Int = 7,
                             flags: CGEventFlags = [], redirected: Bool = false,
                             isContinuous: Bool = false, coast: Int = 0) -> Support.Glide.Tick {
        .init(vertical: vertical, horizontal: horizontal,
              target: .init(point: point, processID: 42, windowNumber: window),
              template: template, flags: flags, redirected: redirected, isContinuous: isContinuous,
              response: Support.defaultResponse, coast: coast)
    }

    private static func time(_ timestamp: Double, restarted: Bool = false,
                             period: Double = 1.0 / 144.0) -> Support.FrameTime {
        .init(timestamp: timestamp, period: period, restarted: restarted)
    }

    // MARK: - The value

    private static func framesMatchTheEngine(_ suite: TestSuite, _ template: CGEvent) {
        for (distance, coast) in [(40.0, 0), (-87.3, 0), (300.5, 100)] {
            let period = 1.0 / 144.0
            var engine = Support.Engine()
            engine.add(vertical: distance, horizontal: 0)
            var expected: [Double] = []
            var carry = 0.0
            var finished = false
            while !finished, expected.count < 5_000 {
                let frame = engine.advance(elapsed: period, response: Support.defaultResponse, coast: coast)
                finished = frame.finished
                if finished {
                    expected.append(Support.finalPixels(frame.vertical, carry: carry))
                } else {
                    let whole = Support.wholePixels(frame.vertical, carry: carry)
                    carry = whole.carry
                    expected.append(whole.pixels)
                }
            }

            var glide = Support.Glide()
            suite.expect(!glide.isActive && glide.point == nil, "a glide starts with nothing to do")
            glide.add(tick(template, vertical: distance, coast: coast))
            suite.expect(glide.point == CGPoint(x: 100, y: 100), "a glide reports where the wheel turned")
            var moved: [Double] = []
            // The first frame has none before it and spends one period; an
            // exact clock then gives the same elapsed time to every other one.
            var now = 0.0
            while glide.isActive, moved.count < 5_000 {
                moved.append(glide.advance(to: time(now, restarted: moved.isEmpty))?.vertical ?? 0)
                now += period
            }
            suite.expect(moved.count == expected.count && zip(moved, expected).allSatisfy { abs($0 - $1) <= 1 },
                         "a \(distance) px glide keeps the engine's frames (\(moved.count) for \(expected.count))")
            suite.expect(moved.reduce(0, +) == distance.rounded(.toNearestOrAwayFromZero),
                         "a \(distance) px glide lands on its distance, got \(moved.reduce(0, +))")
        }
    }

    private static func tailIsDropped(_ suite: TestSuite, _ template: CGEvent) {
        func total(after second: Support.Glide.Tick) -> (vertical: Double, horizontal: Double) {
            var glide = Support.Glide()
            glide.add(tick(template, vertical: 400))
            _ = glide.advance(to: time(0, restarted: true))
            glide.add(second)
            var sum = (vertical: 0.0, horizontal: 0.0)
            var now = 0.0
            while glide.isActive, now < 60 {
                now += 1.0 / 144.0
                guard let output = glide.advance(to: time(now)) else { continue }
                sum.vertical += output.vertical
                sum.horizontal += output.horizontal
            }
            return sum
        }
        suite.expect(total(after: tick(template, vertical: 40)).vertical > 300,
                     "a second tick in the same place extends the glide")
        suite.expect(total(after: tick(template, vertical: 40, window: 8)).vertical == 40,
                     "a tick over another window starts over")
        suite.expect(total(after: tick(template, horizontal: 40, flags: .maskShift)) == (0, 40),
                     "pressing Shift drops the vertical tail")
        suite.expect(total(after: tick(template, vertical: 40, redirected: true)).vertical == 40,
                     "a redirected tick drops the tail")
        suite.expect(total(after: tick(template, vertical: 40, isContinuous: true)).vertical == 40,
                     "a continuous wheel does not inherit a discrete one's tail")
        suite.expect(total(after: tick(template, vertical: -40)).vertical == -40,
                     "turning the wheel back answers at once")

        var glide = Support.Glide()
        glide.add(tick(template, vertical: 40, flags: .maskAlternate))
        let output = glide.advance(to: time(0, restarted: true))
        suite.expect(output?.flags == .maskAlternate && output?.target.processID == 42
                         && output?.target.windowNumber == 7,
                     "a frame carries its tick's modifiers and target")
        glide.reset()
        suite.expect(!glide.isActive && glide.advance(to: time(1)) == nil, "a cancelled glide sends nothing")
    }

    private static func clockCannotStallTheGlide(_ suite: TestSuite, _ template: CGEvent) {
        var glide = Support.Glide()
        glide.add(tick(template, vertical: 200))
        var frames = 0
        // A clock that repeats itself, then one that runs backwards.
        while glide.isActive, frames < 5_000 {
            _ = glide.advance(to: time(frames < 10 ? 5 : 5 - Double(frames)))
            frames += 1
        }
        suite.expect(!glide.isActive, "a clock that stands still or steps back still lets the glide end")
    }

    // MARK: - The thread

    /// Frames as fast as the thread asks for them, stamped 120 a second.
    private final class StepClock: SmoothScrollFrameClock {
        private let lock = NSLock()
        private var points: [CGPoint] = []
        private var changes = 0
        private var pauses = 0
        private var timestamp = 0.0
        private var restarted = true

        var followed: [CGPoint] { lock.withLock { points } }
        var displayChanges: Int { lock.withLock { changes } }
        var pauseCount: Int { lock.withLock { pauses } }

        func follow(_ point: CGPoint, displaysChanged: Bool) {
            lock.withLock {
                if points.last != point { points.append(point) }
                if displaysChanged { changes += 1 }
            }
        }

        func next() -> SmoothScrollSupport.FrameTime {
            usleep(500)
            defer { restarted = false }
            timestamp += 1.0 / 120.0
            return .init(timestamp: timestamp, period: 1.0 / 120.0, restarted: restarted)
        }

        func pause() {
            restarted = true
            lock.withLock { pauses += 1 }
        }
    }

    /// What the glide sent, and from where.
    private final class Sent {
        private let lock = NSLock()
        private var distance = 0.0
        private var frames = 0
        private var onMain = false

        func note(_ output: SmoothScrollSupport.Glide.Output) {
            lock.withLock {
                distance += output.vertical
                frames += 1
                if Thread.isMainThread { onMain = true }
            }
        }

        var total: Double { lock.withLock { distance } }
        var count: Int { lock.withLock { frames } }
        var usedMain: Bool { lock.withLock { onMain } }
    }

    /// Waits with the main thread asleep, not turning its run loop: anything
    /// that needed it would never happen.
    private static func eventually(within seconds: Double = 5, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            usleep(1_000)
        }
        return condition()
    }

    private static func framesIgnoreTheMainThread(_ suite: TestSuite, _ template: CGEvent) {
        let sent = Sent()
        let clock = StepClock()
        let glide = SmoothScrollGlide(clock: clock, post: sent.note)
        glide.start()
        suite.expect(glide.add(tick(template, vertical: 240)), "an open glide takes a tick")
        suite.expect(eventually { sent.total == 240 },
                     "the whole glide arrives with the main thread blocked, got \(sent.total)")
        suite.expect(!sent.usedMain, "no frame comes from the main thread")
        suite.expect(eventually { clock.pauseCount == 1 }, "the clock pauses when the glide lands")

        glide.displaysDidChange()
        suite.expect(glide.add(tick(template, vertical: -40, at: CGPoint(x: 2_500, y: 100))),
                     "a landed glide takes the next tick")
        suite.expect(eventually { sent.total == 200 }, "the thread wakes for the next tick, got \(sent.total)")
        suite.expect(clock.followed == [CGPoint(x: 100, y: 100), CGPoint(x: 2_500, y: 100)],
                     "the clock follows the pointer to where the wheel turned, got \(clock.followed)")
        suite.expect(clock.displayChanges == 1, "the clock hears once that the displays changed")
        glide.close()
    }

    private static func tapNeverWaitsForAFrame(_ suite: TestSuite, _ template: CGEvent) {
        let sent = Sent()
        let stuck = DispatchSemaphore(value: 0)
        let entered = DispatchSemaphore(value: 0)
        let glide = SmoothScrollGlide(clock: StepClock()) { output in
            entered.signal()
            stuck.wait()
            sent.note(output)
        }
        glide.start()
        _ = glide.add(tick(template, vertical: 400))
        guard entered.wait(timeout: .now() + 5) == .success else {
            suite.expect(false, "the first frame is sent")
            return
        }
        // The first frame is now stuck on its way to the window server.
        let asked = ProcessInfo.processInfo.systemUptime
        let taken = glide.add(tick(template, vertical: 40))
        glide.cancel()
        let waited = ProcessInfo.processInfo.systemUptime - asked
        suite.expect(taken && waited < 0.1, "the tap never waits for a frame being sent (took \(waited)s)")

        let closing = ProcessInfo.processInfo.systemUptime
        glide.close()
        let closed = ProcessInfo.processInfo.systemUptime - closing
        suite.expect(closed < 2, "closing gives up on a frame that never gets out (took \(closed)s)")
        for _ in 0..<50 { stuck.signal() }
        suite.expect(eventually { sent.count == 1 }, "the stuck frame gets out in the end")
        usleep(30_000)
        suite.expect(sent.count == 1, "and it is the last one, got \(sent.count)")
    }

    private static func nothingAfterClose(_ suite: TestSuite, _ template: CGEvent) {
        var late = 0
        for _ in 0..<40 {
            let sent = Sent()
            let glide = SmoothScrollGlide(clock: StepClock(), post: sent.note)
            glide.start()
            _ = glide.add(tick(template, vertical: 100_000))
            guard eventually({ sent.count > 0 }) else {
                suite.expect(false, "a long glide starts")
                return
            }
            glide.close()
            let atClose = sent.count
            usleep(3_000)
            late += sent.count - atClose
            suite.expect(!glide.add(tick(template, vertical: 40)), "a closed glide leaves the tick to its app")
        }
        suite.expect(late == 0, "no frame is sent after close returns, got \(late)")

        // The thread keeps the glide alive, so its end is what frees it.
        weak var released: SmoothScrollGlide?
        do {
            let glide = SmoothScrollGlide(clock: StepClock()) { _ in }
            released = glide
            glide.start()
            glide.close()
        }
        suite.expect(eventually { released == nil }, "a closed glide ends its thread")
    }

    // MARK: - The clock and the taps' threads

    private static func beatKeepsOnlyTheNewest(_ suite: TestSuite) {
        let beat = SmoothScrollDisplayClock.Beat()
        suite.expect(beat.take(within: 0) == nil, "no frame time before the display gives one")
        beat.mark(1)
        beat.mark(2)
        beat.mark(3)
        suite.expect(beat.take(within: 1) == 3, "a late glide takes the newest frame time")
        suite.expect(beat.take(within: 0.01) == nil, "and the missed ones do not come as a burst")
        beat.mark(4)
        beat.clear()
        suite.expect(beat.take(within: 0) == nil, "a restarted clock forgets the old frame time")
        beat.mark(5)
        suite.expect(beat.take(within: 1) == 5, "and still hears the next one")
    }

    /// With or without a display that answers: the timer stands in for one.
    private static func displayClockKeepsGoing(_ suite: TestSuite) {
        for point in [CGPoint(x: 10, y: 10), CGPoint(x: -1_000_000, y: -1_000_000)] {
            let clock = SmoothScrollDisplayClock()
            let started = ProcessInfo.processInfo.systemUptime
            var frames: [SmoothScrollSupport.FrameTime] = []
            for _ in 0..<6 {
                clock.follow(point, displaysChanged: false)
                frames.append(clock.next())
            }
            clock.pause()
            let took = ProcessInfo.processInfo.systemUptime - started
            suite.expect(frames.first?.restarted == true, "the first frame has no time before it")
            suite.expect(frames.allSatisfy { $0.period > 0 && $0.period < 0.1 && $0.timestamp > 0 },
                         "every frame has a usable time and period")
            suite.expect(took < 2, "six frames come in time (took \(took)s)")
        }
    }

    /// A pointer tap may have to ask the main thread about a press. The wheel
    /// must go on meanwhile.
    private static func wheelThreadIsNotThePointerOne(_ suite: TestSuite) {
        final class Probe {
            let entered = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
        }
        func port(_ probe: Probe) -> CFMachPort? {
            var context = CFMachPortContext()
            context.info = Unmanaged.passUnretained(probe).toOpaque()
            return CFMachPortCreate(kCFAllocatorDefault, { _, _, _, info in
                guard let info else { return }
                let probe = Unmanaged<Probe>.fromOpaque(info).takeUnretainedValue()
                probe.entered.signal()
                probe.release.wait()
            }, &context, nil)
        }
        func send(to port: CFMachPort) {
            var message = mach_msg_header_t()
            message.msgh_bits = mach_msg_bits_t(MACH_MSG_TYPE_MAKE_SEND)
            message.msgh_size = mach_msg_size_t(MemoryLayout<mach_msg_header_t>.size)
            message.msgh_remote_port = CFMachPortGetPort(port)
            _ = mach_msg(&message, MACH_SEND_MSG, message.msgh_size, 0, 0, 0, 0)
        }
        let pointer = Probe(), wheel = Probe(), key = Probe()
        guard let pointerPort = port(pointer), let wheelPort = port(wheel), let keyPort = port(key),
              let keySource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, keyPort, 0),
              let pointerSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, pointerPort, 0),
              let wheelSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, wheelPort, 0) else {
            suite.expect(false, "the probe ports can be built")
            return
        }
        // A volume key waiting for the main thread must not hold the clicks.
        MediaKeyTapRunLoop.add(keySource)
        send(to: keyPort)
        suite.expect(key.entered.wait(timeout: .now() + 5) == .success, "the media key thread serves its tap")
        PointerTapRunLoop.add(pointerSource)
        WheelTapRunLoop.add(wheelSource)
        send(to: pointerPort)
        suite.expect(pointer.entered.wait(timeout: .now() + 5) == .success, "clicks are served while a media key waits for an answer")
        // The pointer thread now waits, as it does for an answer from main.
        wheel.release.signal()
        send(to: wheelPort)
        suite.expect(wheel.entered.wait(timeout: .now() + 5) == .success,
                     "the wheel is served while a pointer tap waits for an answer")
        WheelTapRunLoop.remove(wheelSource, invalidating: wheelPort)
        suite.expect(eventually { !CFMachPortIsValid(wheelPort) }, "the wheel thread gives a removed tap back")
        pointer.release.signal()
        PointerTapRunLoop.remove(pointerSource, invalidating: pointerPort)
        suite.expect(eventually { !CFMachPortIsValid(pointerPort) }, "the pointer thread gives a removed tap back")
        key.release.signal()
        MediaKeyTapRunLoop.remove(keySource, invalidating: keyPort)
        suite.expect(eventually { !CFMachPortIsValid(keyPort) }, "the media key thread gives a removed tap back")
        withExtendedLifetime((pointer, wheel, key)) {}
    }
}
