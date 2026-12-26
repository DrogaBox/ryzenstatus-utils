// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// Reads the board's embedded controller while something on screen shows it.
///
/// The kext reads the controller only while it keeps being asked, and stops by
/// itself ten seconds after. So this asks every two seconds as long as a
/// surface is watching, with the displays on and this session in front, and
/// has no timer and no observer otherwise. The question is asked on its own
/// queue; the main thread only hears about a reading that changed.
@MainActor
final class BoardControllerService: ObservableObject {
    /// Who can show these readings. Each says when it starts and when it ends;
    /// saying it twice is the same as once.
    enum Surface: Hashable { case sensorsPage, fansPage, menuBar }

    static let shared = BoardControllerService { ProcessorModel.shared.getBoardController() }

    /// The pace the kext reads at; asking more often gives nothing new.
    nonisolated static let interval: TimeInterval = 2
    /// Without the kext at launch there is a little patience, not a poll.
    nonisolated static let patience = 15

    /// nil on a board without a controller that the kext knows: nothing about
    /// it is shown then.
    @Published private(set) var reading: BoardControllerReading?

    private let questions: BoardControllerQuestions
    private let interval: TimeInterval
    private let workspace: NotificationCenter
    private let latest: BoardControllerLatest
    private let queue = DispatchQueue(label: "com.ryzenstatus.board-controller", qos: .utility)
    private var surfaces: Set<Surface> = []
    private var timer: DispatchSourceTimer?
    private var observers: [NSObjectProtocol] = []
    private var screensAsleep = false
    private var sessionAway = false
    /// Of the timer in force; an answer from an earlier one is not published.
    private var generation = 0
    private var unanswered = 0
    private var probing = false

    init(interval: TimeInterval = BoardControllerService.interval,
         workspace: NotificationCenter = NSWorkspace.shared.notificationCenter,
         latest: BoardControllerLatest = .shared,
         ask: @escaping @Sendable () -> BoardControllerAnswer) {
        self.interval = interval
        self.workspace = workspace
        self.latest = latest
        questions = BoardControllerQuestions(interval: interval, ask: ask)
    }

    /// Whether a timer runs at all, for the tests.
    var isAsking: Bool { timer != nil }

    func setWatching(_ surface: Surface, _ wanted: Bool) {
        guard surfaces.contains(surface) != wanted else { return }
        if wanted {
            surfaces.insert(surface)
            // What was final when nobody looked is asked once more: the kext
            // may be another one by now.
            unanswered = 0
            if surfaces.count == 1 { observe() }
        } else {
            surfaces.remove(surface)
            if surfaces.isEmpty { stopObserving() }
        }
        sync()
    }

    /// One question, for a place that only has to know whether this board has
    /// a controller. A surface that watches already has the answer.
    func probe() {
        guard timer == nil, !probing else { return }
        probing = true
        let questions = questions
        queue.async { [weak self] in
            let answer = questions.recentAnswer()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.probing = false
                // Nobody watches, so only the names are kept.
                if self.timer == nil { self.take(answer, keepingValues: false) }
            }
        }
    }

    private func sync() {
        let wanted = !surfaces.isEmpty && !screensAsleep && !sessionAway
        if wanted, timer == nil {
            start()
        } else if !wanted, timer != nil {
            stop()
        }
    }

    private func start() {
        generation += 1
        let generation = generation
        let questions = questions
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(Int(interval * 100)))
        // Only this queue touches it.
        nonisolated(unsafe) var last: BoardControllerAnswer?
        timer.setEventHandler { [weak self] in
            // A surface that comes right after another one gets its answer.
            let answer = last == nil ? questions.recentAnswer() : questions.answer()
            guard answer != last || answer == .unavailable else { return }
            last = answer
            DispatchQueue.main.async {
                guard let self, self.generation == generation, self.timer != nil else { return }
                self.take(answer, keepingValues: true)
                self.unanswered = answer == .unavailable ? self.unanswered + 1 : 0
                if answer.isFinal || self.unanswered >= Self.patience { self.finish() }
            }
        }
        self.timer = timer
        timer.resume()
    }

    /// No answer after this one would be different, so nobody is asked again
    /// until a surface comes back.
    private func finish() {
        timer?.cancel()
        timer = nil
    }

    private func stop() {
        finish()
        // Nobody sees them now, and by the next time they are old.
        if let reading { publish(.reading(reading), reading.withoutValues) }
    }

    private func take(_ answer: BoardControllerAnswer, keepingValues: Bool) {
        let next: BoardControllerReading?
        switch answer {
        // A missed answer takes the numbers away, not the rows.
        case .unavailable: next = reading?.withoutValues
        case .absent: next = nil
        case .reading(let reading): next = keepingValues ? reading : reading.withoutValues
        }
        publish(answer, next)
    }

    private func publish(_ answer: BoardControllerAnswer, _ next: BoardControllerReading?) {
        // First the menu bar's copy: what hears of the change reads it.
        latest.keep(answer, reading: next)
        if reading != next { reading = next }
    }

    // MARK: Displays and session

    private func observe() {
        guard observers.isEmpty else { return }
        func on(_ name: Notification.Name, _ change: @escaping @MainActor @Sendable (BoardControllerService) -> Void) {
            observers.append(workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    change(self)
                    self.sync()
                }
            })
        }
        on(NSWorkspace.screensDidSleepNotification) { $0.screensAsleep = true }
        on(NSWorkspace.screensDidWakeNotification) { $0.screensAsleep = false }
        on(NSWorkspace.sessionDidResignActiveNotification) { $0.sessionAway = true }
        on(NSWorkspace.sessionDidBecomeActiveNotification) { $0.sessionAway = false }
    }

    private func stopObserving() {
        observers.forEach(workspace.removeObserver)
        observers = []
        // What happens unobserved is not known; a surface that shows itself
        // is proof enough that there is somebody in front of it.
        screensAsleep = false
        sessionAway = false
    }
}

/// Asks the kext, and remembers its last answer for as long as another one
/// would say the same. Used on the service's queue only.
private final class BoardControllerQuestions: @unchecked Sendable {
    private let interval: TimeInterval
    private let ask: @Sendable () -> BoardControllerAnswer
    private var last: (answer: BoardControllerAnswer, at: TimeInterval)?

    init(interval: TimeInterval, ask: @escaping @Sendable () -> BoardControllerAnswer) {
        self.interval = interval
        self.ask = ask
    }

    func answer() -> BoardControllerAnswer {
        let answer = ask()
        last = (answer, ProcessInfo.processInfo.systemUptime)
        return answer
    }

    func recentAnswer() -> BoardControllerAnswer {
        if let last, last.answer != .unavailable,
           ProcessInfo.processInfo.systemUptime - last.at < interval { return last.answer }
        return answer()
    }
}

/// The last answer, for the menu bar: its list of readings and its drawing are
/// asked for from more than one thread, on each refresh.
final class BoardControllerLatest: @unchecked Sendable {
    /// Whether this board has a controller to choose readings of.
    enum Presence: Equatable { case unknown, absent, present }

    static let shared = BoardControllerLatest()

    private let lock = NSLock()
    private var known = Presence.unknown
    private var reading: BoardControllerReading?

    var presence: Presence { lock.withLock { known } }

    /// nil until there was an answer, and on a board without a controller.
    func value(of kind: BoardControllerSensor.Kind) -> BoardControllerSensor.Value? {
        lock.withLock { reading?.value(of: kind) }
    }

    /// As at launch.
    func forget() {
        lock.withLock {
            reading = nil
            known = .unknown
        }
    }

    func keep(_ answer: BoardControllerAnswer, reading: BoardControllerReading?) {
        lock.withLock {
            self.reading = reading
            switch answer {
            case .unavailable: break
            case .absent: known = .absent
            case .reading(let answered):
                // Switched off, or a BIOS without the methods: nothing to choose.
                known = answered.state == .answering || answered.state == .silent ? .present : .absent
            }
        }
    }
}
