// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import CoreGraphics
import Foundation

/// What Cleaning Mode does with each key and click, decided on the thread that
/// serves its tap.
///
/// The keyboard is locked while this answers, so none of it may depend on the
/// main thread: with that one stuck, five presses of Escape still give the
/// keyboard back. The main thread asks about clicks when it wants to take the
/// overlay down, and is told what changed through `Outcome`.
final class CleaningInputLock {
    /// What a key or a click leaves for the main thread to do.
    struct Outcome: Equatable {
        /// Whether the event goes on to its app.
        var passes: Bool
        /// The new unlock progress, when it changed.
        var progress: Int?
        /// The unlock gesture is complete. Told once.
        var unlocked = false
        /// The last tracked click ended while the overlay waited for it.
        var clicksEnded = false
    }

    private let lock = NSLock()
    private var unlock: CleaningUnlockCounter
    // Mouse events still pass through Cleaning Mode. We only remember the
    // down/up lifecycle so teardown never cuts a click in half.
    private var clicks = CleaningMouseReleaseGate()
    /// The gesture is complete: the keyboard is back even if the main thread
    /// is still on its way to take the overlay and the tap down.
    private var released = false

    init(unlock: CleaningUnlockCounter) {
        self.unlock = unlock
    }

    /// A key, a scroll or a trackpad gesture. `keyDown` is nil for the ones
    /// that say nothing about the unlock gesture, such as a release.
    func receiveKey(_ keyDown: (code: Int64, isRepeat: Bool)?, at time: TimeInterval) -> Outcome {
        lock.withLock {
            guard !released else { return Outcome(passes: true) }
            guard let keyDown else { return Outcome(passes: false) }
            let before = unlock.progress
            released = unlock.registerKeyDown(code: keyDown.code, time: time, isRepeat: keyDown.isRepeat)
            return Outcome(passes: false,
                           progress: unlock.progress == before ? nil : unlock.progress,
                           unlocked: released)
        }
    }

    /// Mouse clicks are never locked. Only their boundaries are noted, so a
    /// teardown the user asked for can wait for a matching real release.
    func receiveClick(_ button: Int64, isDown: Bool) -> Outcome {
        lock.withLock {
            if isDown {
                clicks.buttonDown(button)
                return Outcome(passes: true)
            }
            return Outcome(passes: true, clicksEnded: clicks.buttonUp(button))
        }
    }

    /// The tap was off for a moment. Any tracked mouseDown may already have
    /// received its real mouseUp while it was, so that incomplete sequence is
    /// dropped and no later unlock waits forever for a release that already
    /// happened, and keys pressed meanwhile were not counted, so neither are
    /// the ones before them. `clicksEnded` says the user had already asked for
    /// the overlay to go.
    func missedEvents() -> Outcome {
        lock.withLock {
            let waited = clicks.deactivationPending
            let before = unlock.progress
            clicks.invalidateTrackedPresses()
            unlock.reset()
            return Outcome(passes: false, progress: before == 0 ? nil : 0, clicksEnded: waited)
        }
    }

    /// Returns true when teardown may be scheduled immediately.
    func requestDeactivation() -> Bool { lock.withLock { clicks.requestDeactivation() } }

    func releaseWaitExpired() -> Bool { lock.withLock { clicks.releaseWaitExpired() } }

    /// The overlay was asked to go and no click is under way.
    var isReadyToDeactivate: Bool {
        lock.withLock { clicks.deactivationPending && clicks.pressedButtons.isEmpty }
    }

    func reset() {
        lock.withLock {
            unlock.reset()
            clicks.reset()
            released = false
        }
    }
}
