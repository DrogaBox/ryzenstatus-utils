// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import CoreGraphics
import Foundation

/// A stand-in for the window server: a real port served by the tap's own
/// thread, and no tap in the event chain. Nothing sent here is ever posted.
final class FakeTapChain {
    private final class Question {
        let type: CGEventType
        let event: CGEvent
        let answered = DispatchSemaphore(value: 0)
        var passes = false
        init(type: CGEventType, event: CGEvent) {
            self.type = type
            self.event = event
        }
    }

    private let lock = NSLock()
    private var callback: CGEventTapCallBack?
    private var userInfo: UnsafeMutableRawPointer?
    private var port: CFMachPort?
    private var questions: [Question] = []
    private(set) var switches: [Bool] = []
    /// Off makes installation fail the way a missing permission does.
    var grantsPort = true

    var creation: EventTap.Creation {
        EventTap.Creation(
            port: { [self] _, _, _, _, callback, userInfo in
                guard grantsPort else { return nil }
                self.callback = callback
                self.userInfo = userInfo
                var context = CFMachPortContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                                retain: nil, release: nil, copyDescription: nil)
                port = CFMachPortCreate(nil, { _, _, _, info in
                    Unmanaged<FakeTapChain>.fromOpaque(info!).takeUnretainedValue().serve()
                }, &context, nil)
                return port
            },
            source: { CFMachPortCreateRunLoopSource(nil, $0, 0) },
            setEnabled: { [self] _, on in lock.withLock { switches.append(on) } })
    }

    private func serve() {
        guard let question = (lock.withLock { questions.isEmpty ? nil : questions.removeFirst() }),
              let callback else { return }
        question.passes = callback(OpaquePointer(bitPattern: 1)!, question.type, question.event, userInfo) != nil
        question.answered.signal()
    }

    /// Sends an event down the port and waits for the tap's answer. Nil when
    /// none came. The calling thread is held meanwhile.
    func send(_ type: CGEventType, _ event: CGEvent, within limit: TimeInterval = 10) -> Bool? {
        guard let port else { return nil }
        let question = Question(type: type, event: event)
        lock.withLock { questions.append(question) }
        var header = mach_msg_header_t()
        header.msgh_bits = UInt32(MACH_MSG_TYPE_COPY_SEND)
        header.msgh_size = mach_msg_size_t(MemoryLayout<mach_msg_header_t>.size)
        header.msgh_remote_port = CFMachPortGetPort(port)
        guard mach_msg(&header, MACH_SEND_MSG, header.msgh_size, 0, 0, 0, 0) == KERN_SUCCESS else { return nil }
        return question.answered.wait(timeout: .now() + limit) == .success ? question.passes : nil
    }

    /// The same with the main thread free to answer what the tap asks it.
    func sendWithMainFree(_ type: CGEventType, _ event: CGEvent) -> Bool? {
        var passes: Bool?
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            passes = self.send(type, event)
            done.signal()
        }
        _ = MainThreadGateTests.turnMainLoop(until: done, limit: 10)
        return passes
    }

    static func key(_ code: CGKeyCode, down: Bool = true, flags: CGEventFlags = [], isRepeat: Bool = false) -> CGEvent {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)!
        event.flags = flags
        if isRepeat { event.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        return event
    }
}

/// The shared tap on its own thread, and what the features on it settle there
/// without the main one.
enum EventTapTests {
    static func run(_ suite: TestSuite) {
        servedOffMain(suite)
        stoppedInFlight(suite)
        stoppedByItsOwnAnswer(suite)
        disabledNotices(suite)
        quitProtectionSteps(suite)
        quitProtectionKeys(suite)
        cleaningLock(suite)
        directionalKeys(suite)
        noActiveTapOnMain(suite)
    }

    private static func servedOffMain(_ suite: TestSuite) {
        for (server, name) in [(EventTap.Server.keys, "RyzenStatus Key Input"),
                               (.pointer, "RyzenStatus Pointer Input")] {
            let chain = FakeTapChain()
            var thread: String?
            let tap = EventTap(mask: 0, server: server, creation: chain.creation, handler: { _, event in
                thread = Thread.current.name
                return Unmanaged.passUnretained(event)
            }, rearm: { true })
            suite.expect(tap.install() && tap.isInstalled, "the tap is installed")
            // This thread is held for the whole question, as a busy main one.
            suite.expect(chain.send(.keyDown, FakeTapChain.key(0), within: 2) == true && thread == name,
                         "an event is answered on \(name) with the main thread busy")
            tap.stop()
        }
        let refused = FakeTapChain()
        refused.grantsPort = false
        weak var gone: EventTap?
        do {
            let tap = EventTap(mask: 0, server: .keys, creation: refused.creation,
                               handler: { _, event in Unmanaged.passUnretained(event) }, rearm: { true })
            gone = tap
            suite.expect(!tap.install() && !tap.isInstalled, "without permission there is no tap")
        }
        suite.expect(gone == nil, "and nothing keeps it")
    }

    private static func waitUntil(_ limit: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(limit)
        while !condition() {
            guard Date() < deadline else { return false }
            usleep(1000)
        }
        return true
    }

    /// The owner stops the tap and forgets it while its callback is running.
    private static func stoppedInFlight(_ suite: TestSuite) {
        let chain = FakeTapChain()
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let answered = DispatchSemaphore(value: 0)
        var calls = 0
        var passes: Bool?
        var tap: EventTap? = EventTap(mask: 0, server: .keys, creation: chain.creation, handler: { _, _ in
            calls += 1
            entered.signal()
            _ = release.wait(timeout: .now() + 10)
            return nil
        }, rearm: { true })
        weak var weakTap = tap
        _ = tap?.install()
        Thread.detachNewThread {
            passes = chain.send(.keyDown, FakeTapChain.key(0))
            answered.signal()
        }
        suite.expect(entered.wait(timeout: .now() + 5) == .success, "the callback is running")
        let started = ProcessInfo.processInfo.systemUptime
        tap?.stop()
        tap?.stop()
        suite.expect(ProcessInfo.processInfo.systemUptime - started < 0.1, "stopping never waits for it")
        suite.expect(chain.switches == [true, false], "the tap is switched off at once, and once: \(chain.switches)")
        tap = nil
        suite.expect(weakTap != nil, "the running callback still has its tap")
        release.signal()
        suite.expect(answered.wait(timeout: .now() + 5) == .success && passes == false && calls == 1,
                     "and finishes its answer")
        suite.expect(waitUntil { weakTap == nil }, "then the tap goes away")
    }

    /// The main thread stops the tap inside the work its callback waits for.
    private static func stoppedByItsOwnAnswer(_ suite: TestSuite) {
        let chain = FakeTapChain()
        var tap: EventTap?
        var calls = 0
        tap = EventTap(mask: 0, server: .keys, creation: chain.creation, handler: { _, event in
            calls += 1
            _ = MainThreadGate.main.run { tap?.stop() }
            return Unmanaged.passUnretained(event)
        }, rearm: { true })
        _ = tap?.install()
        suite.expect(chain.sendWithMainFree(.keyDown, FakeTapChain.key(0)) == true && calls == 1,
                     "a tap stopped by the work it is waiting for still answers")
        tap = nil
    }

    private static func disabledNotices(_ suite: TestSuite) {
        let chain = FakeTapChain()
        var wanted = true
        var askedOnMain: Bool?
        var refusedOnMain: Bool?
        var handled = 0
        let tap = EventTap(mask: 0, server: .keys, creation: chain.creation,
                           onRearmRefused: { _ in refusedOnMain = Thread.isMainThread },
                           handler: { _, event in
                               handled += 1
                               return Unmanaged.passUnretained(event)
                           },
                           rearm: {
                               askedOnMain = Thread.isMainThread
                               return wanted
                           })
        _ = tap.install()
        let notice = FakeTapChain.key(0)
        suite.expect(chain.send(.tapDisabledByTimeout, notice, within: 2) == true && askedOnMain == false
                     && chain.switches == [true, true] && handled == 0,
                     "a tap the system switched off comes back without the main thread: \(chain.switches)")
        wanted = false
        suite.expect(chain.send(.tapDisabledByUserInput, notice, within: 2) == true && refusedOnMain == nil && !tap.isActive,
                     "one that may no longer run is left off")
        suite.expect(chain.send(.keyDown, notice, within: 2) == true && handled == 0,
                     "a key that was on its way passes without asking its owner")
        _ = MainThreadGateTests.turnMainLoop(until: DispatchSemaphore(value: 0), limit: 0.05)
        suite.expect(refusedOnMain == true && !tap.isInstalled, "and its owner hears about it on the main thread")
    }

    // MARK: Quit protection

    private static func step(_ type: CGEventType, command: Bool = true, isRepeat: Bool = false, key: Int64 = 12,
                             held: Bool = false, taken: Int64? = nil, elsewhere: Bool = false) -> QuitProtectionTapStep {
        QuitProtectionSupport.tapStep(type: type, command: command, isRepeat: isRepeat, keyCode: key,
                                      pressInFlight: held, takenKeyCode: taken, keyboardIsElsewhere: elsewhere,
                                      isProtectedKey: { key == 12 })
    }

    private static func quitProtectionSteps(_ suite: TestSuite) {
        suite.expect(step(.keyDown, command: false) == .pass && step(.keyUp, command: false) == .pass
                     && step(.flagsChanged) == .pass && step(.flagsChanged, command: false) == .pass
                     && step(.keyDown, key: 0) == .pass && step(.keyUp) == .pass,
                     "typing, modifiers and other Command keys never reach the main thread")
        suite.expect(step(.keyDown) == .ask, "a guarded press does")
        suite.expect(step(.keyDown, elsewhere: true) == .pass, "unless an app switcher has the keyboard")
        suite.expect(step(.keyDown, isRepeat: true, held: true, taken: 12) == .consume,
                     "the repeats of a press already taken are settled on the spot")
        suite.expect(step(.keyDown, isRepeat: true, held: true, taken: 13) == .ask
                     && step(.keyDown, isRepeat: true, held: true, taken: 12, elsewhere: true) == .ask
                     && step(.keyDown, command: false, key: 53, held: true) == .ask
                     && step(.keyUp, command: false, held: true, taken: 12) == .ask,
                     "everything else about a press waiting for its confirmation is asked")
        suite.expect(step(.flagsChanged, command: false, held: true) == .passEndingPress
                     && step(.flagsChanged, held: true, elsewhere: true) == .passEndingPress
                     && step(.flagsChanged, held: true) == .pass,
                     "letting go of Command ends it, another modifier does not")
    }

    /// The whole way of a key through the service. Its presses go to `posted`
    /// and never to the Mac running this.
    private static func quitProtectionKeys(_ suite: TestSuite) {
        let defaults = UserDefaults.standard
        let keys = [DefaultsKey.quitProtectionCloseEnabled, DefaultsKey.quitProtectionQuitEnabled,
                    DefaultsKey.quitProtectionCloseMode, DefaultsKey.quitProtectionCloseShowFeedback,
                    DefaultsKey.quitProtectionCloseDoubleIntervalMs, DefaultsKey.quitProtectionCloseScope]
        let before = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, before) { defaults.set(value, forKey: key) } }
        defaults.set(true, forKey: DefaultsKey.quitProtectionCloseEnabled)
        defaults.set(false, forKey: DefaultsKey.quitProtectionQuitEnabled)
        defaults.set(QuitProtectionMode.doublePress.rawValue, forKey: DefaultsKey.quitProtectionCloseMode)
        defaults.set(false, forKey: DefaultsKey.quitProtectionCloseShowFeedback)
        defaults.set(1_500.0, forKey: DefaultsKey.quitProtectionCloseDoubleIntervalMs)
        defaults.set(QuitProtectionScope.all.rawValue, forKey: DefaultsKey.quitProtectionCloseScope)

        // Whatever keyboard this Mac has, the key that types W with Command.
        GlobalShortcut.refreshLayoutLabels()
        func code(_ label: String) -> CGKeyCode {
            CGKeyCode((Int64(0)...127).first { GlobalShortcut.layoutKeyLabel(for: $0, usesCommand: true) == label }
                ?? (label == "W" ? 13 : 12))
        }
        let w = code("W"), q = code("Q")
        let chain = FakeTapChain()
        var posted: [CGEvent] = []
        let service = QuitProtectionService(tapCreation: chain.creation, post: { posted.append($0) })
        service.start()
        defer { service.suspend() }
        suite.expect(service.isRunning, "the service runs on the tap it was given")
        let started = ProcessInfo.processInfo.systemUptime
        var allPassed = true
        for _ in 0..<100 {
            allPassed = allPassed && chain.send(.keyDown, FakeTapChain.key(w), within: 2) == true
                && chain.send(.keyUp, FakeTapChain.key(w, down: false), within: 2) == true
                && chain.send(.keyDown, FakeTapChain.key(q, flags: .maskCommand), within: 2) == true
                && chain.send(.flagsChanged, FakeTapChain.key(55, flags: .maskCommand), within: 2) == true
        }
        let took = ProcessInfo.processInfo.systemUptime - started
        suite.expect(allPassed && took < 0.7 && posted.isEmpty,
                     "with the main thread held, typing and an unguarded Command-Q pass at once, took \(took) s for 400")

        // A guarded press with the main thread free, then Command let go.
        suite.expect(chain.sendWithMainFree(.keyDown, FakeTapChain.key(w, flags: .maskCommand)) == false,
                     "a guarded press waits for its confirmation")
        suite.expect(chain.send(.keyDown, FakeTapChain.key(w, flags: .maskCommand, isRepeat: true), within: 2) == false,
                     "its repeats are swallowed with the main thread held")
        suite.expect(chain.sendWithMainFree(.keyUp, FakeTapChain.key(w, down: false, flags: .maskCommand)) == false,
                     "and so is its release")
        suite.expect(chain.send(.flagsChanged, FakeTapChain.key(55), within: 2) == true, "letting go of Command never waits")
        _ = MainThreadGateTests.turnMainLoop(until: DispatchSemaphore(value: 0), limit: 0.05)
        suite.expect(chain.send(.keyUp, FakeTapChain.key(w, down: false), within: 0.2) == true && posted.isEmpty,
                     "and ends the press")

        // Pressed twice: confirmed, and replayed marked as ours.
        suite.expect(chain.sendWithMainFree(.keyDown, FakeTapChain.key(w, flags: .maskCommand)) == false
                     && chain.sendWithMainFree(.keyUp, FakeTapChain.key(w, down: false, flags: .maskCommand)) == false
                     && chain.sendWithMainFree(.keyDown, FakeTapChain.key(w, flags: .maskCommand)) == false,
                     "both presses are taken")
        suite.expect(posted.count == 2 && posted.allSatisfy {
            $0.getIntegerValueField(.eventSourceUserData) == QuitProtectionSupport.syntheticEventMarker
        }, "and one press goes on (\(posted.count))")
        suite.expect(posted.first.map { chain.send(.keyDown, $0, within: 0.2) } == true, "past this very tap")
        suite.expect(chain.sendWithMainFree(.keyUp, FakeTapChain.key(w, down: false, flags: .maskCommand)) == false,
                     "the release of the confirming press is ours too")

        // The main thread does not answer: the key goes on, and nothing of it
        // is left behind for later.
        let asked = ProcessInfo.processInfo.systemUptime
        suite.expect(chain.send(.keyDown, FakeTapChain.key(w, flags: .maskCommand), within: 5) == true,
                     "a guarded press nobody can judge goes on")
        let waited = ProcessInfo.processInfo.systemUptime - asked
        suite.expect(waited < 1 && chain.send(.keyDown, FakeTapChain.key(w, flags: .maskCommand), within: 0.2) == true,
                     "inside the second a tap has, and the next one does not wait, took \(waited) s")
        _ = MainThreadGateTests.turnMainLoop(until: DispatchSemaphore(value: 0), limit: 0.05)
        suite.expect(chain.send(.keyUp, FakeTapChain.key(w, down: false), within: 0.2) == true && posted.count == 2,
                     "no press is waiting once the main thread is back")
    }

    // MARK: Cleaning Mode and window layouts

    private static func cleaningLock(_ suite: TestSuite) {
        let lock = CleaningInputLock(unlock: .init(requiredKeyCode: 53, threshold: 5, pressWindow: 6))
        typealias Outcome = CleaningInputLock.Outcome
        suite.expect(lock.receiveKey((0, false), at: 1) == Outcome(passes: false), "a key is swallowed and says nothing")
        suite.expect(lock.receiveKey(nil, at: 1) == Outcome(passes: false), "so is a scroll or a release")
        suite.expect(lock.receiveKey((53, false), at: 2) == Outcome(passes: false, progress: 1), "Escape counts")
        suite.expect(lock.receiveKey((53, true), at: 2.1) == Outcome(passes: false), "held down it does not")
        suite.expect(lock.receiveKey((0, false), at: 2.2) == Outcome(passes: false, progress: 0), "another key starts over")
        _ = lock.receiveKey((53, false), at: 3)
        suite.expect(lock.missedEvents() == Outcome(passes: false, progress: 0),
                     "so does a moment with the tap switched off")
        suite.expect(lock.missedEvents() == Outcome(passes: false), "which is told once")

        // Nothing here asks the main thread, which this check never frees.
        var last = Outcome(passes: false)
        for press in 1...5 { last = lock.receiveKey((53, false), at: 4 + Double(press)) }
        suite.expect(last == Outcome(passes: false, progress: 5, unlocked: true), "the fifth Escape unlocks")
        suite.expect(lock.receiveKey((0, false), at: 10) == Outcome(passes: true)
                     && lock.receiveKey((53, false), at: 11) == Outcome(passes: true),
                     "and the keyboard is back at once, told only once")

        lock.reset()
        suite.expect(lock.receiveKey((0, false), at: 12) == Outcome(passes: false), "the next time it locks again")
        suite.expect(lock.receiveClick(0, isDown: true) == Outcome(passes: true), "a click always passes")
        suite.expect(!lock.requestDeactivation() && !lock.isReadyToDeactivate, "the overlay waits for its release")
        suite.expect(lock.receiveClick(1, isDown: false) == Outcome(passes: true), "not for another button's")
        suite.expect(lock.receiveClick(0, isDown: false) == Outcome(passes: true, clicksEnded: true)
                     && lock.isReadyToDeactivate, "and goes when it comes")
        lock.reset()
        _ = lock.receiveClick(0, isDown: true)
        _ = lock.requestDeactivation()
        suite.expect(lock.missedEvents().clicksEnded && lock.isReadyToDeactivate,
                     "a release that may have been missed is not waited for")
        lock.reset()
        _ = lock.receiveClick(0, isDown: true)
        suite.expect(!lock.releaseWaitExpired(), "no wait to end before the overlay was asked to go")
        _ = lock.requestDeactivation()
        suite.expect(lock.releaseWaitExpired() && lock.isReadyToDeactivate, "the wait for a release has an end")
    }

    private static func directionalKeys(_ suite: TestSuite) {
        let taken = (Int64(0)...127).filter { WindowDirectionalGestureSupport.tapMayTake(.keyDown, keyCode: $0) }
        suite.expect(Set(taken) == [36, 46, 49, 53, 125, 126], "a layout under way uses six keys: \(taken)")
        suite.expect(WindowDirectionalGestureSupport.tapMayTake(.scrollWheel, keyCode: 0)
                     && WindowDirectionalGestureSupport.tapMayTake(.leftMouseDown, keyCode: 0)
                     && WindowDirectionalGestureSupport.tapMayTake(.rightMouseDown, keyCode: 0)
                     && !WindowDirectionalGestureSupport.tapMayTake(.otherMouseDown, keyCode: 0),
                     "the wheel and two buttons, and nothing else")
    }

    /// A tap that can hold an event must never be served by the main run loop.
    private static func noActiveTapOnMain(_ suite: TestSuite) {
        let root = URL(fileURLWithPath: "Sources/RyzenStatus", isDirectory: true)
        let files = (FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
            .filter { $0.pathExtension == "swift" }
        var active = 0
        for file in files {
            guard let source = try? String(contentsOf: file, encoding: .utf8) else { continue }
            // Each piece runs from one creation to the line that switches it on.
            for piece in source.components(separatedBy: "CGEvent.tapCreate(").dropFirst() {
                let body = piece.components(separatedBy: "CGEvent.tapEnable(").first ?? piece
                guard body.contains(".defaultTap") else { continue }
                active += 1
                suite.expect(!body.contains("CFRunLoopGetMain()"),
                             "\(file.lastPathComponent) serves its tap away from the main thread")
            }
        }
        suite.expect(active > 10, "the taps were found (\(active))")
    }
}
