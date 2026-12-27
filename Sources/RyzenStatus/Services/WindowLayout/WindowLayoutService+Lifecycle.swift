// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import ApplicationServices
import CoreGraphics

/// Starting and stopping, the preferences, and shortcuts that are already taken.
extension WindowLayoutService {
    func syncWithPreferences() {
        WindowLayoutIgnoredApps.shared.reload()
        let available = AppFeature.windowLayout.isAvailable
        let trusted = SessionActivitySupport.tapShouldRun(
            featureWanted: available,
            accessibilityGranted: AXIsProcessTrusted(),
            sessionIsActive: SessionActivity.shared.isActive)
        let shortcutsEnabled = available
            && UserDefaults.standard.bool(forKey: DefaultsKey.windowLayoutShortcutsEnabled)
            && trusted
        let directionalEnabled = available
            && UserDefaults.standard.bool(forKey: DefaultsKey.windowDirectionalEnabled)
            && trusted
        let gestureEnabled = available
            && UserDefaults.standard.bool(forKey: DefaultsKey.windowGestureEnabled)
            && trusted
        let edgeSnapEnabled = edgeSnapCanTrack && trusted
        // The pointer shortcut needs no Accessibility, so it counts on its own.
        let pointerEnabled = available
            && UserDefaults.standard.bool(forKey: DefaultsKey.pointerDisplayEnabled)
        syncIgnoredAppsActivationObserver(inputsEnabled: shortcutsEnabled || directionalEnabled
                                          || gestureEnabled || edgeSnapEnabled || pointerEnabled)
        let frontmost = NSWorkspace.shared.frontmostApplication
        let inputAllowed = !WindowLayoutIgnoredApps.shared.contains(
            bundleID: frontmost?.bundleIdentifier,
            executablePath: frontmost?.executableURL?.path)
        let wantsShortcuts = shortcutsEnabled && inputAllowed && !ShortcutCapture.isCapturing
        wantsShortcuts ? registerHotkeys() : unregisterHotkeys()

        var demand: WindowLayoutPointerDemand = []
        if gestureEnabled && inputAllowed {
            demand.insert(.gesture)
        } else if pointerTapDemand.contains(.gesture) {
            stopGestureTracking()
        }
        if edgeSnapEnabled && inputAllowed {
            demand.insert(.edgeSnap)
        } else if pointerTapDemand.contains(.edgeSnap) {
            stopEdgeSnapTracking()
        }

        let previousTap = pointerTap
        syncPointerTap(for: demand)
        isGestureRunning = pointerTapDemand.contains(.gesture)

        let wantsDirectional = directionalEnabled && inputAllowed && !ShortcutCapture.isCapturing
        if wantsDirectional, pointerTap != nil, pointerTap !== previousTap {
            // A replacement goes to the head of the chain. Keep the chord observer
            // or the active keyboard layout ahead of the gesture that can consume clicks.
            if directionalModifierTap != nil {
                unregisterDirectionalHotkey()
            } else if directionalTap != nil {
                stopDirectionalTap()
                if !startDirectionalTap() {
                    cancelDirectionalGesture()
                    directionalShortcutRegistrationFailed = true
                }
            }
        }
        wantsDirectional ? registerDirectionalHotkey() : unregisterDirectionalHotkey()

        // Its key pauses for a listed app like the ones above.
        PointerDisplayService.shared.syncWithPreferences()
    }

    private func syncIgnoredAppsActivationObserver(inputsEnabled: Bool) {
        let shouldObserve = inputsEnabled && !WindowLayoutIgnoredApps.shared.apps.isEmpty
        if shouldObserve {
            guard ignoredAppsActivationObserver == nil else { return }
            ignoredAppsActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.syncWithPreferences()
            }
        } else if let ignoredAppsActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(ignoredAppsActivationObserver)
            self.ignoredAppsActivationObserver = nil
        }
    }

    /// Stops every Window Layout input hook before Accessibility is revoked or
    /// the process terminates. Idempotent so permission and feature changes can
    /// call it freely.
    func suspend() {
        unregisterHotkeys()
        unregisterDirectionalHotkey()
        stopGestureTracking()
        stopEdgeSnapTracking()
        stopPointerTap()
        isGestureRunning = false
        if let ignoredAppsActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(ignoredAppsActivationObserver)
            self.ignoredAppsActivationObserver = nil
        }
        for timer in settleTimers.values { timer.invalidate() }
        settleTimers.removeAll()
        let suspensions = assistiveModeSuspensions.values
        assistiveModeSuspensions.removeAll()
        // With the grant already revoked there is no safe way to touch the
        // apps again; the flag comes back when the assistive client sets it.
        guard AXIsProcessTrusted() else { return }
        for suspension in suspensions { suspension.resume() }
    }

    func shortcutConflictTitle(_ shortcut: GlobalShortcut) -> String? {
        shortcutConflictTitle(shortcut, excluding: nil)
    }

    func shortcutConflictTitle(_ shortcut: GlobalShortcut, excluding excluded: WindowLayoutAction?,
                               includingDirectional: Bool = true) -> String? {
        guard AppFeature.windowLayout.isAvailable else { return nil }
        let actionsEnabled = UserDefaults.standard.bool(forKey: DefaultsKey.windowLayoutShortcutsEnabled)
        let directional = includingDirectional
            && UserDefaults.standard.bool(forKey: DefaultsKey.windowDirectionalEnabled)
            ? UserDefaults.standard.string(forKey: DefaultsKey.windowDirectionalShortcut)
                .flatMap(GlobalShortcut.init(storageValue:)) : nil
        guard actionsEnabled || directional != nil else { return nil }
        switch WindowLayoutShortcutConflict.find(shortcut, directional: directional,
                                                 excluding: excluded,
                                                 actionShortcut: { actionsEnabled ? $0.savedShortcut : nil }) {
        case .directional:
            return WindowDirectionalStrings.localized(L10n.shared.language).title
        case .action(let action):
            return action.title(FeatureStrings.windowLayout(L10n.shared.language))
        case nil:
            return nil
        }
    }

    func directionalShortcutConflictTitle(_ shortcut: GlobalShortcut) -> String? {
        if let role = GlobalShortcutRole.conflict(for: shortcut, excluding: nil) {
            return role.title(L10n.shared.s)
        }
        return shortcutConflictTitle(shortcut, excluding: nil, includingDirectional: false)
    }
}
