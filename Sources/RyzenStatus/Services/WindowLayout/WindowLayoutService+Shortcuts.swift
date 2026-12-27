// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics

/// The shortcuts.
extension WindowLayoutService {
    func registerHotkeys() {
        // Cleared shortcuts are simply absent: their key combo stays free for
        // other apps, which is the whole point of clearing them.
        let shortcuts = Dictionary(uniqueKeysWithValues: WindowLayoutAction.shortcutActions.compactMap { action in
            action.savedShortcut.map { (action, $0) }
        })
        if !hotKeyRefs.isEmpty, shortcuts == registeredShortcuts { return }
        unregisterHotkeys()

        ensureHotKeyEventHandler()

        var failures = Set<WindowLayoutAction>()
        for action in WindowLayoutAction.shortcutActions {
            guard let shortcut = shortcuts[action] else { continue }
            let id = EventHotKeyID(signature: 0x5655_574C, id: action.shortcutID) // 'VUWL'
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(shortcut.carbonKeyCode,
                                             shortcut.carbonModifiers,
                                             id,
                                             GetEventDispatcherTarget(),
                                             0,
                                             &ref)
            if status == noErr, let ref {
                hotKeyRefs[action] = ref
                SystemShortcutTakeover.claim(action.shortcutKey, shortcut: shortcut)
            } else {
                failures.insert(action)
            }
        }
        registeredShortcuts = shortcuts
        failedShortcutActions = failures
    }

    private func ensureHotKeyEventHandler() {
        if eventHandler == nil {
            var specs = [
                EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
            ]
            InstallEventHandler(GetEventDispatcherTarget(), { _, event, userData -> OSStatus in
                guard let userData else { return OSStatus(eventNotHandledErr) }
                var id = EventHotKeyID()
                if let event {
                    GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                      EventParamType(typeEventHotKeyID), nil,
                                      MemoryLayout<EventHotKeyID>.size, nil, &id)
                }
                let service = Unmanaged<WindowLayoutService>.fromOpaque(userData).takeUnretainedValue()
                let kind = event.map(GetEventKind) ?? 0
                if id.signature == 0x5655_5744 { // 'VUWD'
                    DispatchQueue.main.async {
                        guard service.directionalHotKeyRef != nil, !ShortcutCapture.isCapturing else { return }
                        kind == UInt32(kEventHotKeyPressed)
                            ? service.beginDirectionalGesture()
                            : service.finishDirectionalGesture()
                    }
                    return noErr
                }
                guard id.signature == 0x5655_574C,
                      kind == UInt32(kEventHotKeyPressed),
                      let action = WindowLayoutAction(shortcutID: id.id) else {
                    return OSStatus(eventNotHandledErr)
                }
                DispatchQueue.main.async { service.apply(action) }
                return noErr
            }, specs.count, &specs, Unmanaged.passUnretained(self).toOpaque(), &eventHandler)
        }
    }

    /// Lets go of the layout keys while a shortcut field is listening, so the
    /// user can record a combination the layout actions already use. The
    /// gesture tap is left alone: it watches the mouse, not the keyboard. The
    /// next `syncWithPreferences` takes the keys back.
    func suspendShortcuts() {
        unregisterHotkeys()
        unregisterDirectionalHotkey()
    }

    func unregisterHotkeys() {
        for (action, ref) in hotKeyRefs {
            UnregisterEventHotKey(ref)
            SystemShortcutTakeover.release(action.shortcutKey)
        }
        hotKeyRefs.removeAll()
        registeredShortcuts.removeAll()
        failedShortcutActions.removeAll()
    }

    func registerDirectionalHotkey() {
        guard let trigger = UserDefaults.standard.string(forKey: DefaultsKey.windowDirectionalShortcut)
            .flatMap(WindowDirectionalTrigger.init(storageValue:)) else {
            unregisterDirectionalHotkey()
            directionalShortcutRegistrationFailed = true
            return
        }
        if registeredDirectionalTrigger == trigger {
            switch trigger {
            case .key where directionalHotKeyRef != nil: return
            case .modifiers where directionalModifierTap != nil: return
            default: break
            }
        }
        unregisterDirectionalHotkey()
        registeredDirectionalTrigger = trigger
        if case .modifiers(let modifiers) = trigger {
            directionalModifierButtons = .current()
            directionalModifierHold = WindowDirectionalModifierHold(
                expected: modifiers,
                initiallyHeld: GlobalShortcutModifiers(cgFlags: CGEventSource.flagsState(.combinedSessionState)))
            directionalShortcutRegistrationFailed = !startDirectionalModifierTap()
            return
        }
        guard case .key(let shortcut) = trigger else { return }
        ensureHotKeyEventHandler()
        var ref: EventHotKeyRef?
        let id = EventHotKeyID(signature: 0x5655_5744, id: 56)
        let status = RegisterEventHotKey(shortcut.carbonKeyCode, shortcut.carbonModifiers, id,
                                         GetEventDispatcherTarget(), 0, &ref)
        if status == noErr, let ref {
            directionalHotKeyRef = ref
            directionalShortcutRegistrationFailed = false
            SystemShortcutTakeover.claim(DefaultsKey.windowDirectionalShortcut, shortcut: shortcut)
        } else {
            directionalShortcutRegistrationFailed = true
        }
    }

    func unregisterDirectionalHotkey() {
        if let directionalHotKeyRef {
            UnregisterEventHotKey(directionalHotKeyRef)
            SystemShortcutTakeover.release(DefaultsKey.windowDirectionalShortcut)
        }
        directionalHotKeyRef = nil
        registeredDirectionalTrigger = nil
        directionalShortcutRegistrationFailed = false
        stopDirectionalModifierTap()
        cancelDirectionalGesture()
        directionalModifierHold = nil
    }

    func beginDirectionalGesture(
        pointerSnapshot: WindowDirectionalModifierPointerSnapshot? = nil,
        modifierOwnership: WindowDirectionalModifierOwnership? = nil
    ) {
        guard directionalSession == nil, registeredDirectionalTrigger != nil,
              !ShortcutCapture.isCapturing, SessionActivity.shared.isActive, AXIsProcessTrusted()
        else { return }
        let hasModifierTrigger = directionalModifierHold != nil
        let target: WindowLayoutTarget
        let screen: NSScreen
        if hasModifierTrigger {
            guard let modifierOwnership,
                  directionalModifierHold?.ownership == modifierOwnership else { return }
            let outcome = WindowDirectionalModifierStartupGuard.resolve(
                armedAt: pointerSnapshot,
                currentSnapshot: WindowDirectionalModifierPointerSnapshot.current,
                mouseButtonPressed: { [weak self] in self?.isAnyMouseButtonPressed() ?? true },
                startObserving: { [weak self] in self?.directionalModifierTap != nil },
                isCurrent: { [weak self] in self?.directionalModifierHold?.ownership == modifierOwnership },
                lookupTarget: { [weak self] () -> (WindowLayoutTarget, NSScreen)? in
                    guard let self,
                          let target = self.focusedTarget(for: .leftHalf),
                          let screen = self.bestScreen(for: target.frame) else { return nil }
                    return (target, screen)
                })
            // Accessibility can enter a nested run loop. Its callbacks may
            // have ended this hold or replaced its registration during lookup.
            guard directionalModifierHold?.ownership == modifierOwnership else { return }
            switch outcome {
            case .ready(let resolved):
                (target, screen) = resolved
            case .observationFailed:
                directionalShortcutRegistrationFailed = true
                cancelDirectionalGesture()
                return
            case .cancelled:
                cancelDirectionalGesture()
                return
            case .targetUnavailable:
                cancelDirectionalGesture(modifierCancellation: .preserveHold)
                return
            }
        } else {
            guard let resolvedTarget = focusedTarget(for: .leftHalf),
                  let resolvedScreen = bestScreen(for: resolvedTarget.frame) else { return }
            target = resolvedTarget
            screen = resolvedScreen
            guard startDirectionalTap() else {
                directionalShortcutRegistrationFailed = true
                return
            }
        }
        directionalShortcutRegistrationFailed = false
        if let modifierOwnership,
           directionalModifierHold?.ownership != modifierOwnership { return }
        directionalSession = WindowDirectionalSession(
            target: target,
            visibleFrame: screen.windowLayoutVisibleFrame,
            pointerOrigin: NSEvent.mouseLocation,
            action: nil,
            manualOverride: nil,
            modifierOwnership: modifierOwnership)
        showDirectionalIndicator(at: NSEvent.mouseLocation, action: nil)
        directionalTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) {
            [weak self] _ in self?.updateDirectionalGesture()
        }
    }
}
