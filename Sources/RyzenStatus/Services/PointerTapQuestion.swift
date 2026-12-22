// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import CoreGraphics
import Foundation

/// The way a tap served by `PointerTapRunLoop` reaches the main thread.
///
/// Nearly every event is settled on the pointer thread from state behind a
/// lock. The few that may belong to a feature (a press on the Dock, on a green
/// button, with the window gesture's keys held) still need AppKit or
/// Accessibility before anybody knows whether the app underneath should see
/// them, and only those come through here.
///
/// Both calls go through the main run loop's own block list rather than the
/// main queue. The run loop also turns inside a menu, a modal alert or another
/// main-queue block, where the main queue stands still, and everything sent
/// from here runs in the order it was sent.
enum PointerTapQuestion {
    /// How long a fresh press waits for a busy main thread before it goes to
    /// the app underneath untouched. The system would do the same a little
    /// later, and switch the tap off with it.
    static let pressLimit: TimeInterval = 0.25

    /// Asks `work` on `runLoop` and waits for its answer.
    ///
    /// With a `limit`, a question nobody picked up in that time is withdrawn:
    /// the answer is nil and `work` never runs. Once it has started it is
    /// always waited for, because it may already have taken custody of the
    /// press. Without a limit the wait lasts as long as the answer takes, for
    /// events whose press the feature already holds.
    ///
    /// Never call it holding a lock the main thread takes.
    static func ask<Answer>(within limit: TimeInterval? = nil,
                            on runLoop: CFRunLoop = CFRunLoopGetMain(),
                            _ work: @escaping () -> Answer) -> Answer? {
        // A run loop cannot answer the thread that is waiting on it.
        if CFEqual(runLoop, CFRunLoopGetCurrent()) { return work() }
        let ticket = PointerTapTicket<Answer>()
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) {
            guard ticket.start() else { return }
            ticket.finish(work())
        }
        CFRunLoopWakeUp(runLoop)
        return ticket.wait(within: limit)
    }

    /// Hands `work` to `runLoop` without waiting for it.
    static func tell(on runLoop: CFRunLoop = CFRunLoopGetMain(), _ work: @escaping () -> Void) {
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue, work)
        CFRunLoopWakeUp(runLoop)
    }
}

/// One question on its way: exactly one side wins between the thread that
/// starts answering and the one that gives up waiting.
private final class PointerTapTicket<Answer>: @unchecked Sendable {
    private enum State { case waiting, started, withdrawn }

    private let lock = NSLock()
    private let answered = DispatchSemaphore(value: 0)
    private var state = State.waiting
    private var answer: Answer?

    func start() -> Bool {
        lock.withLock {
            guard state == .waiting else { return false }
            state = .started
            return true
        }
    }

    func finish(_ answer: Answer) {
        lock.withLock { self.answer = answer }
        answered.signal()
    }

    func wait(within limit: TimeInterval?) -> Answer? {
        if let limit, answered.wait(timeout: .now() + limit) == .timedOut {
            let withdrawn = lock.withLock { () -> Bool in
                guard state == .waiting else { return false }
                state = .withdrawn
                return true
            }
            if withdrawn { return nil }
            answered.wait()
        } else if limit == nil {
            answered.wait()
        }
        return lock.withLock { answer }
    }
}

/// The media keys inside the `systemDefined` stream.
///
/// That one event type carries more than keys: the system also sends one of
/// them (subtype 7, `NX_SUBTYPE_AUX_MOUSE_BUTTONS`) next to every change of the
/// mouse buttons. A tap that wants volume or brightness keys is therefore in
/// the path of every click, and has to let those go before asking anybody.
enum SystemDefinedKeys {
    /// `NX_SUBTYPE_AUX_CONTROL_BUTTONS`: volume, brightness, playback.
    static let mediaKeySubtype: Int64 = 8
    /// Where the event keeps its subtype. Read straight from the event so an
    /// `NSEvent` is only ever built for a key.
    private static let subtypeField = CGEventField(rawValue: 99)!

    static func isMediaKey(_ event: CGEvent) -> Bool {
        event.type.rawValue == CleaningSystemKeyEvent.systemDefinedEventTypeRawValue
            && event.getIntegerValueField(subtypeField) == mediaKeySubtype
    }
}
