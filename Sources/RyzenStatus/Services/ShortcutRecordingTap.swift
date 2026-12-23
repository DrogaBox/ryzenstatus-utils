// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// While a shortcut field is listening, every key press belongs to the field.
/// This active tap swallows key events ahead of the system, other apps'
/// global shortcuts and this app's own menu, and hands them to the field.
/// Without it, typing a combination something answers to performs that action
/// instead of landing in the field: recording Command Q would quit an app,
/// and combinations the system consumes could never be recorded at all.
///
/// The tap lives only while a field records, plus the tail of a key still
/// held when recording ends, so its release and autorepeats cannot reach the
/// app as a fresh press of the recorded combination. Only one field ever
/// records at a time (the ShortcutCapture invariant), so one static tap is
/// enough. Everything here belongs to the main thread; the tap is served by
/// the key thread, which puts each key to it through `MainThreadGate`, so a
/// main thread that is stuck lets the keys go instead of holding them.
/// Without Accessibility, begin fails and the field falls back to plain view
/// events, which is how it always worked.
enum ShortcutRecordingTap {
    private static var tap: EventTap?
    private static var handler: ((Int64, GlobalShortcutModifiers, CGEventFlags) -> Void)?
    /// The key most recently pressed while recording and possibly still down.
    private static var heldKeyCode: Int64?
    /// Set when recording ends with a key still down: its autorepeats and
    /// release keep being swallowed until the release arrives.
    private static var drainingKeyCode: Int64?
    private static var drainWatchdog: DispatchWorkItem?
    /// This tap sits at the HID head, ahead of the super key's HID tail even
    /// after a restart, so the trigger key arrives bare. Reading it the same way
    /// as the super key lets a field record the combination the way it will be
    /// pressed later, instead of asking for the chosen modifiers by hand.
    private static var superState = SuperKeySupport.State()
    private static var superKeyTap: CFMachPort?
    private static var observingSession = false

    /// Starts swallowing key events and delivering each fresh press to the
    /// handler. Returns false when the tap cannot exist (no Accessibility),
    /// in which case the caller keeps its ordinary event path.
    @discardableResult
    static func begin(_ newHandler: @escaping (Int64, GlobalShortcutModifiers, CGEventFlags) -> Void) -> Bool {
        drainWatchdog?.cancel()
        drainWatchdog = nil
        drainingKeyCode = nil
        heldKeyCode = nil
        resetSuperKey()
        // Registered before the Accessibility check: ShortcutCapture.begin() has
        // already switched the global shortcuts off, and the resign must give them back.
        if !observingSession {
            observingSession = true
            // SessionActivity delivers its changes on the main queue.
            SessionActivity.shared.onChange { active in
                guard !active else { return }
                tearDown()
                MainActor.assumeIsolated { ShortcutCapture.end() }
            }
        }
        drainGeneration += 1  // a re-begin owns the drain's next generation
        // A tap the system disabled behind our back reads as dead; rebuild.
        if let tap, !tap.isEnabled {
            tearDown()
        }
        if tap == nil {
            guard AXIsProcessTrusted() else { return false }
            let mask = (CGEventMask(1) << CGEventType.keyDown.rawValue)
                | (CGEventMask(1) << CGEventType.keyUp.rawValue)
            let created = EventTap(
                location: .cghidEventTap,
                mask: mask,
                server: .keys,
                onRearmRefused: { refused in
                    guard tap === refused else { return }
                    tearDown()
                    MainActor.assumeIsolated { ShortcutCapture.end() }
                },
                handler: { type, event in receive(type: type, event: event) },
                rearm: {
                    guard SessionActivity.shared.isActive, AXIsProcessTrusted() else { return false }
                    forgetKeysAfterGap()
                    return true
                }
            )
            guard created.install() else { return false }
            tap = created
        }
        handler = newHandler
        return true
    }

    /// Safe to call twice and when begin failed. When the recorded key is
    /// still down, the tap lingers just long enough to swallow its release.
    static func end() {
        handler = nil
        guard tap != nil else { return }
        if let heldKeyCode { drainingKeyCode = heldKeyCode }
        drainGeneration += 1
        if !drainIsSettled {
            armDrainWatchdog()
        } else {
            tearDown()
        }
    }

    /// True once the recorded key's held-key drain is over.
    private static var drainIsSettled: Bool {
        drainingKeyCode == nil
    }

    /// The drain must outlive the key, not the clock: each swallowed
    /// autorepeat pushes the deadline back, so the tap dies after a second of
    /// silence instead of mid-hold, where the key's remaining repeats would
    /// reach the frontmost app as fresh presses of the recorded combination.
    /// A given battery keyboard's autorepeat pauses for up to that second
    /// when momentum restarts, so the deadline itself re-asks first: it
    /// stands the tap down only when nothing is still held, keeping the one
    /// true failure mode covered — a release or repeat lost to a switched
    /// session — without dropping a held key mid-hold.
    private static func armDrainWatchdog() {
        drainWatchdog?.cancel()
        let watchdog = DispatchWorkItem { watchdogPass() }
        drainWatchdog = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: watchdog)
    }

    /// A lost release must not leave a held key held forever, and a long
    /// pause between autorepeats must not drop it mid-hold: the deadline asks
    /// the keyboard itself. A key no longer held has a lost keyUp; a key still
    /// down keeps the tap up.
    /// `keyState` waits on a lock the main run loop itself has to service,
    /// so the read hops off main — a main-thread call here would deadlock
    /// the app, the same trap `SuperKeyService` documents — and its answer
    /// comes back to `applyKeyboardSnapshot` under the generation it was
    /// asked under.
    private static func watchdogPass() {
        guard tap != nil else { return }
        guard !drainIsSettled else { return tearDown() }
        guard let draining = drainingKeyCode else { return tearDown() }
        let generation = drainGeneration
        DispatchQueue.global(qos: .userInitiated).async {
            let keyIsDown = [draining: CGEventSource.keyState(.hidSystemState, key: CGKeyCode(draining))]
            DispatchQueue.main.async {
                ShortcutRecordingTap.applyKeyboardSnapshot(
                    keyIsDown: keyIsDown, draining: draining, generation: generation)
            }
        }
    }

    /// Generations name a snapshot: a read that took longer than the events
    /// it was asked about re-checks against the drain it returns to, so a
    /// late answer never drops a debt the drain has since changed. Every
    /// held-key event bumps the generation; an answer that lands stale
    /// re-arms the check instead of applying.
    private static var drainGeneration = 0

    /// Applies the keyboard's answer. Runs on main: the key codes it drops
    /// were checked against this exact generation of the drain, and events
    /// that arrived while the background read ran get to change the answer.
    private static func applyKeyboardSnapshot(keyIsDown: [Int64: Bool],
                                              draining: Int64,
                                              generation: Int) {
        guard tap != nil else { return }
        guard generation == drainGeneration else {
            // The answer names a drain that has since changed. The events
            // that changed it re-arm the watchdog themselves, but an answer
            // can also arrive stale across a re-begin; while anything is
            // still owed, the re-check must keep coming.
            if !drainIsSettled { armDrainWatchdog() }
            return
        }
        if keyIsDown[draining] == false, drainingKeyCode == draining {
            drainingKeyCode = nil
        }
        if drainIsSettled {
            tearDown()
        } else {
            armDrainWatchdog()
        }
    }

    private static func tearDown() {
        drainWatchdog?.cancel()
        drainWatchdog = nil
        drainingKeyCode = nil
        heldKeyCode = nil
        handler = nil
        superKeyTap = nil
        superState.reset()
        drainGeneration += 1
        tap?.stop()
        tap = nil
    }

    /// A keyboard can disappear on wake and return under the same event tap.
    static func resetSuperKey() {
        superKeyTap = nil
        superState.reset()
    }

    /// Runs on the key thread. While a field listens every key is its own, so
    /// each one is put to the main thread. One that thread does not take in
    /// time goes on to its app.
    private static func receive(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let outcome = MainThreadGate.main.run { handle(type: type, event: event) }
        if case .completed(let verdict) = outcome { return verdict }
        forgetKeysAfterGap()
        return Unmanaged.passUnretained(event)
    }

    /// Keys went by unseen, and a release may be among them. Neither the super
    /// key nor the recorded one may stay held because of it. A drain asks the
    /// keyboard itself, so it is left alone. Callable from the key thread.
    private static func forgetKeysAfterGap() {
        PointerTapQuestion.tell {
            resetSuperKey()
            heldKeyCode = nil
        }
    }

    private static func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        if let handler {
            // Holding the super key while recording means the modifiers it
            // stands for, and the key holding them is never the shortcut.
            var heldModifiers: GlobalShortcutModifiers = []
            let keyboard = SuperKeyService.shared.keyboardTapForRecording
            if keyboard !== superKeyTap {
                superState.reset()
                superKeyTap = keyboard
            }
            let superEvent: SuperKeySupport.Event
            if keyCode == SuperKeySupport.triggerKeyCode {
                let timestamp = EventTimestamp.nanoseconds(of: event)
                superEvent = type == .keyDown
                    ? .triggerDown(
                        isRepeat: isRepeat,
                        hasPrimaryModifiers: !GlobalShortcutModifiers(cgFlags: event.flags).isEmpty,
                        timestamp: timestamp
                    )
                    : .triggerUp(timestamp: timestamp)
            } else {
                superEvent = .otherKey
            }
            if superState.shouldCapture(superEvent, enabled: keyboard != nil) {
                switch superState.decide(superEvent) {
                case .swallow, .soloTap(repeated: _), .soloHold(repeated: _): return nil
                case .addModifiers: heldModifiers = SuperKeyService.shared.modifiers
                case .pass, .interceptAndRemap: break
                }
            }
            if type == .keyDown {
                heldKeyCode = keyCode
                // Autorepeats of a held key are swallowed but never re-fed:
                // the field wants the press, not a stream of it.
                if !isRepeat {
                    handler(keyCode, GlobalShortcutModifiers(cgFlags: event.flags).union(heldModifiers),
                            event.flags)
                }
            } else if keyCode == heldKeyCode {
                heldKeyCode = nil
            }
            return nil
        }
        if let drainingKeyCode, keyCode == drainingKeyCode {
            if type == .keyUp {
                // The release clears this key's drain; the tap stands down
                // only once no other key still owes its release.
                self.drainingKeyCode = nil
                drainGeneration += 1
                if drainIsSettled { tearDown() } else { armDrainWatchdog() }
            } else {
                // A re-press of the draining key re-earns its debt: a
                // snapshot already reading the keyboard as "up" must not
                // stand the drain down mid-hold.
                drainGeneration += 1
                armDrainWatchdog()
            }
            return nil
        }
        return Unmanaged.passUnretained(event)
    }
}
