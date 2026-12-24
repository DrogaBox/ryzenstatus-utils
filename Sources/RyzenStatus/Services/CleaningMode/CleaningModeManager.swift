// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import ApplicationServices
import Combine
import CoreGraphics
import SwiftUI

/// "Cleaning mode" temporarily locks the keyboard so the user can wipe it down
/// without typing gibberish, then restores it on a deliberate gesture. The lock
/// is a HID-level event tap that swallows key events before the system handles
/// them, including keyboard system keys such as brightness, media and volume.
/// The very same tap watches for the unlock gesture, so there is always a way
/// back. It is served by the key thread and `CleaningInputLock` answers there,
/// so the way back works even while the main thread is stuck.
///
/// Two deliberate escapes guarantee no one is ever stranded:
///   1. press Escape five times in a row,
///   2. click Unlock on the overlay (pointer movement and clicks stay available).
///
/// Requires Accessibility, like the app's other event taps. If it is missing the
/// tap can't be created, so we never lock the keyboard with no way to unlock it.
final class CleaningModeManager: ObservableObject {
    static let shared = CleaningModeManager()

    private static let systemDefinedEventType = CGEventType(rawValue: CleaningSystemKeyEvent.systemDefinedEventTypeRawValue)!
    private static let gestureEventType = CGEventType(rawValue: UInt32(NSEvent.EventType.gesture.rawValue))!
    private static let escapeKeyCode: Int64 = 53
    private static let eventMask: CGEventMask = [
        CGEventType.keyDown,
        .keyUp,
        .flagsChanged,
        .scrollWheel,
        .leftMouseDown,
        .leftMouseUp,
        .rightMouseDown,
        .rightMouseUp,
        .otherMouseDown,
        .otherMouseUp,
        systemDefinedEventType,
        gestureEventType,
    ].reduce(CGEventMask(0)) { mask, type in
        mask | (CGEventMask(1) << type.rawValue)
    }

    @Published private(set) var isActive = false
    /// Consecutive Escape presses so far (0...unlockThreshold). The
    /// overlay shows this as progress.
    @Published private(set) var unlockProgress = 0
    /// True when macOS refused this feature's global shortcut (the
    /// combination belongs to another app), so its settings can say so.
    @Published private(set) var shortcutRegistrationFailed = false

    /// Deliberate Escape presses needed to unlock. Other keys reset the count so
    /// wiping the keyboard cannot complete the gesture accidentally.
    let unlockThreshold = 5

    private var eventTap: EventTap?
    private var overlays: [NSPanel] = []
    private var screenObserver: NSObjectProtocol?
    private var shouldRestoreSuspendedFeaturesOnSessionReturn = false
    /// Ends a user unlock's wait for a release this tap never sees.
    private var releaseDeadline: DispatchWorkItem?
    /// The global shortcut that turns Cleaning mode on. While the lock is up
    /// this tap swallows every key before the system matches hotkeys, so the
    /// same combination cannot also be the way out — the unlock gesture and
    /// the overlay button stay the two escapes, on purpose.
    private let hotkey = QuickToolHotkey(id: 82)

    /// The unlock-gesture state machine (pure, unit-tested separately).
    /// The 6s press window forgives hesitant, deliberate presses — at 2s a user
    /// pressing Escape slower than once per two seconds could never unlock
    /// (progress restarted at 1 on every press). The window's one remaining job
    /// is rejecting five isolated Esc-only contacts spread across a long wipe:
    /// every other key resets the count — modifiers included, they reach the
    /// counter as flags-changed events — and auto-repeat never counts, but a
    /// cloth can strike Escape alone. Widening to 6s weakens that guard on
    /// purpose — a gesture a deliberate user cannot complete protects nothing.
    private let inputLock: CleaningInputLock

    private init() {
        inputLock = CleaningInputLock(unlock: CleaningUnlockCounter(requiredKeyCode: Self.escapeKeyCode,
                                                                    threshold: unlockThreshold,
                                                                    pressWindow: 6.0))
        hotkey.onPress = { [weak self] in self?.toggle() }
        // A switched-away login session cannot keep a filter tap in the input
        // chain. Cleaning is a temporary local state, so leaving the session
        // ends it; suspended features resume only after this session returns.
        SessionActivity.shared.onChange { [weak self] active in
            guard let self else { return }
            if active {
                guard self.shouldRestoreSuspendedFeaturesOnSessionReturn else { return }
                self.shouldRestoreSuspendedFeaturesOnSessionReturn = false
                self.resumeSuspendedFeatures()
            } else if self.isActive {
                self.deactivate(restoreSuspendedFeatures: false)
            }
        }
    }

    func toggle() { isActive ? deactivate() : activate() }

    /// Applies the shortcut preference. Follows the quick tools' pattern: the
    /// registration needs no Accessibility, only the lock itself does.
    func syncWithPreferences() {
        let enabled = AppFeature.cleaningMode.isAvailable
            && UserDefaults.standard.bool(forKey: DefaultsKey.cleaningModeShortcutEnabled)
        let shortcut = GlobalShortcut.saved(for: DefaultsKey.cleaningModeShortcut,
                                            fallback: .cleaningModeDefault)
        shortcutRegistrationFailed = !hotkey.sync(enabled: enabled, shortcut: shortcut,
                                                  storageKey: DefaultsKey.cleaningModeShortcut)
    }

    /// Releases the global shortcut, the way the other quick tools step aside
    /// while a shortcut field is listening.
    func suspend() {
        hotkey.unregister()
    }

    /// Starts the lock. No-op (and guides the user) when Accessibility is missing,
    /// because without the tap there would be no way to unlock the keyboard.
    func activate() {
        guard !isActive else { return }
        // Check Accessibility explicitly (same gate the other event taps use) so a
        // missing grant is reported clearly, rather than inferred from a nil tap.
        guard Permissions.shared.accessibility else {
            promptForAccessibility()
            return
        }
        inputLock.reset()
        guard installTap() else { return }
        // Debounce must not filter while the lock is up: its tap can run ahead
        // of ours (head-insert order depends on creation order) and would eat
        // the repeated same-key presses the unlock gesture counts on.
        KeyboardDebounceService.shared.suspend()
        MouseClickDebounceService.shared.suspend()
        // Wiping the trackpad is nothing but stray three-finger contacts;
        // middle-click emulation must not fire from them.
        MiddleClickService.shared.suspend()
        MouseNavigationService.shared.suspend()
        unlockProgress = 0
        isActive = true
        installScreenObserver()
        showOverlays()
    }

    func deactivate() {
        guard isActive else { return }
        // If a click began while the overlay was up, keep the overlay and tap
        // alive until its real mouse-up passes through. Never manufacture a
        // release: the physical event is the only event that completes the click.
        armReleaseDeadline()
        guard inputLock.requestDeactivation() else { return }
        scheduleUserDeactivation()
    }

    /// Every unlock path waits on the gate, and the overlay can cover the menu
    /// bar, so the wait is bounded. Nothing is posted; it only stops waiting.
    private func armReleaseDeadline() {
        guard releaseDeadline == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.releaseDeadline = nil
            guard self.isActive, self.inputLock.releaseWaitExpired() else { return }
            self.scheduleUserDeactivation()
        }
        releaseDeadline = work
        DispatchQueue.main.asyncAfter(deadline: .now() + CleaningMouseReleaseGate.releaseWaitLimit, execute: work)
    }

    /// Permission teardown must remove the tap before Accessibility is reset.
    func deactivateForSystemTeardown() {
        deactivate(restoreSuspendedFeatures: true)
    }

    private func deactivate(restoreSuspendedFeatures: Bool) {
        guard isActive else { return }
        // Session/tap failure paths cannot wait for another input event. They
        // retain the existing fail-open behaviour and tear down immediately.
        finishDeactivation(restoreSuspendedFeatures: restoreSuspendedFeatures)
    }

    private func scheduleUserDeactivation() {
        // Even when no button is currently held, leave the AppKit control action
        // before unmapping its non-activating panel. A new press may arrive before
        // this block runs, so keep the request pending until teardown completes.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isActive, self.inputLock.isReadyToDeactivate else { return }
            self.finishDeactivation(restoreSuspendedFeatures: true)
        }
    }

    private func finishDeactivation(restoreSuspendedFeatures: Bool) {
        guard isActive else { return }
        releaseDeadline?.cancel()
        releaseDeadline = nil
        eventTap?.stop()
        eventTap = nil
        inputLock.reset()
        removeScreenObserver()
        hideOverlays()
        unlockProgress = 0
        isActive = false
        guard restoreSuspendedFeatures else {
            shouldRestoreSuspendedFeaturesOnSessionReturn = true
            return
        }
        shouldRestoreSuspendedFeaturesOnSessionReturn = false
        resumeSuspendedFeatures()
    }

    /// What `activate` stands down and `resumeSuspendedFeatures` brings back.
    static let suspendedFeatures: Set<AppFeature> = [
        .keyboardDebounce, .mouseClickDebounce, .middleClick, .mouseNavigation,
    ]

    /// The features a change of permission may start now. The ones stood down
    /// wait for the lock to end; an active tap of theirs could eat the unlock.
    static func featuresToSync(_ features: [AppFeature], whileCleaning: Bool) -> [AppFeature] {
        whileCleaning ? features.filter { !suspendedFeatures.contains($0) } : features
    }

    static func featuresToSync(_ features: [AppFeature]) -> [AppFeature] {
        featuresToSync(features, whileCleaning: AppFeature.cleaningMode.isAvailable && shared.isActive)
    }

    private func resumeSuspendedFeatures() {
        // Each owner reads its current availability, preference and permission,
        // so a feature changed while Cleaning Mode was active stays changed.
        KeyboardDebounceService.shared.syncWithPreferences()
        MouseClickDebounceService.shared.syncWithPreferences()
        MiddleClickService.shared.syncWithPreferences()
        MouseNavigationService.shared.syncWithPreferences()
    }

    // MARK: - Event tap

    private func installTap() -> Bool {
        let tap = EventTap(
            location: .cghidEventTap,
            mask: Self.eventMask,
            server: .keys,
            onRearmRefused: { [weak self] in self?.tapWasRefused($0) },
            handler: { [weak self] type, event in
                guard let self else { return Unmanaged.passUnretained(event) }
                return self.receive(type: type, event: event)
            },
            rearm: { [weak self] in
                // The system disables taps that stall or when the session
                // locks; re-arm so the keyboard stays locked instead of
                // silently coming back.
                guard let self, SessionActivity.shared.isActive, AXIsProcessTrusted() else { return false }
                self.follow(self.inputLock.missedEvents())
                return true
            }
        )
        guard tap.install() else { return false }
        eventTap = tap
        return true
    }

    /// The tap may no longer run. Without it there is no lock to keep, so the
    /// overlay goes with it.
    private func tapWasRefused(_ tap: EventTap) {
        guard eventTap === tap else { return }
        deactivate(restoreSuspendedFeatures: SessionActivity.shared.isActive)
    }

    /// The tap callback. Runs on the key thread and never waits for the main
    /// one: the answer comes from `inputLock`, and the main thread is told.
    private func receive(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let outcome: CleaningInputLock.Outcome
        if let click = mouseClick(type: type, event: event) {
            outcome = inputLock.receiveClick(click.button, isDown: click.isDown)
        } else {
            // Swallow keys, scrolling and trackpad gestures while the lock is
            // on. Pointer movement and clicks remain available for the Unlock
            // button.
            outcome = inputLock.receiveKey(unlockKeyDown(type: type, event: event),
                                           at: ProcessInfo.processInfo.systemUptime)
        }
        follow(outcome)
        return outcome.passes ? Unmanaged.passUnretained(event) : nil
    }

    /// Hands the main thread what an event left for it, if anything.
    private func follow(_ outcome: CleaningInputLock.Outcome) {
        guard outcome.progress != nil || outcome.unlocked || outcome.clicksEnded else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isActive else { return }
            if let progress = outcome.progress { self.unlockProgress = progress }
            if outcome.unlocked { self.deactivate() }
            if outcome.clicksEnded { self.scheduleUserDeactivation() }
        }
    }

    private func mouseClick(type: CGEventType, event: CGEvent) -> (button: Int64, isDown: Bool)? {
        switch type {
        case .leftMouseDown: return (0, true)
        case .leftMouseUp: return (0, false)
        case .rightMouseDown: return (1, true)
        case .rightMouseUp: return (1, false)
        case .otherMouseDown: return (event.getIntegerValueField(.mouseEventButtonNumber), true)
        case .otherMouseUp: return (event.getIntegerValueField(.mouseEventButtonNumber), false)
        default: return nil
        }
    }

    /// The key-down an event stands for in the unlock gesture. Auto-repeat
    /// (holding a key) is ignored there, so only distinct, deliberate taps of
    /// the same key count.
    private func unlockKeyDown(type: CGEventType, event: CGEvent) -> (code: Int64, isRepeat: Bool)? {
        switch type {
        case .keyDown:
            return (event.getIntegerValueField(.keyboardEventKeycode),
                    event.getIntegerValueField(.keyboardEventAutorepeat) != 0)
        case .flagsChanged:
            // Shift, control, option, command, fn and caps lock arrive here rather
            // than as key-downs, and they are the keys nearest Escape — a cloth
            // resting on them must reset the count like any other key. Both the
            // press and the release report the same key code and neither is
            // Escape, so each one resets and the pair is idempotent. Modifiers
            // never auto-repeat.
            return (event.getIntegerValueField(.keyboardEventKeycode), false)
        case Self.systemDefinedEventType:
            guard let nsEvent = NSEvent(cgEvent: event),
                  let key = CleaningSystemKeyEvent.decode(subtype: Int(nsEvent.subtype.rawValue),
                                                          data1: nsEvent.data1),
                  key.isKeyDown else { return nil }
            return (key.code, key.isRepeat)
        default:
            return nil
        }
    }

    // MARK: - Overlay

    private func showOverlays() {
        let frames = NSScreen.screens.map(\.frame)
        let targetFrames = frames.isEmpty
            ? [NSRect(x: 0, y: 0, width: 800, height: 600)]
            : frames
        // Screen notifications can arrive in bursts even when the frames stay
        // unchanged. Reuse those panels so the overlay never flashes or drops a click.
        var reusable = overlays
        overlays = targetFrames.map { frame in
            if let index = reusable.firstIndex(where: { $0.frame == frame }) {
                return reusable.remove(at: index)
            }
            return makeOverlay(frame: frame)
        }
        reusable.forEach { $0.orderOut(nil) }
    }

    private func makeOverlay(frame: NSRect) -> NSPanel {
        let panel = OverlayPanel(contentRect: frame,
                                 styleMask: [.borderless, .nonactivatingPanel],
                                 backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        // Above the menu bar and full-screen apps — the shielding level macOS uses
        // for its own lock-style windows.
        panel.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        // acceptsFirstMouse so the Unlock button fires on the very first click even
        // though the panel never becomes key or activates the app — otherwise that
        // click would just be absorbed as the window-activating click.
        let host = OverlayHostingView(rootView: CleaningOverlayView())
        host.frame = NSRect(origin: .zero, size: frame.size)
        host.autoresizingMask = [.width, .height]
        panel.contentView = host
        panel.orderFrontRegardless()
        return panel
    }

    private func hideOverlays() {
        overlays.forEach { $0.orderOut(nil) }
        overlays = []
    }

    private func installScreenObserver() {
        guard screenObserver == nil else { return }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard self?.isActive == true else { return }
            self?.showOverlays()
        }
    }

    private func removeScreenObserver() {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
        screenObserver = nil
    }

    /// Hosting view that accepts the first click into the (non-key, non-activating)
    /// overlay panel, so the Unlock button works without a throwaway activating click.
    private final class OverlayHostingView: NSHostingView<CleaningOverlayView> {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    private func promptForAccessibility() {
        let strings = L10n.shared.s
        let alert = NSAlert()
        alert.messageText = strings.cleaningNeedsAxTitle
        alert.informativeText = strings.cleaningNeedsAxBody
        alert.addButton(withTitle: strings.permissionOpenSettings)
        alert.addButton(withTitle: strings.uninstallerCancel)
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            Permissions.shared.requestAccessibility()
            Permissions.shared.openAccessibilitySettings()
        }
    }
}
