// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// Apps in full screen.
extension NotchService {
    func updateFullscreenVisibility(displayID: CGDirectDisplayID) {
        // A game's own full screen leaves the desktop Space in place, so the
        // frontmost app's windows are read when the Space is not full screen.
        let enabled = UserDefaults.standard.bool(forKey: DefaultsKey.notchHideInFullscreen)
        let bySpace = enabled
            && SpaceWindowBridge.topology()?.isFullscreen(on: displayID, separateSpaces: NSScreen.screensHaveSeparateSpaces) == true
        let hidden = bySpace || (enabled && NotchAppFullscreen.coveredDisplays().contains(displayID))
        hiddenByFullscreenSpace = bySpace
        guard hidden != hiddenInFullscreen else { return }
        hiddenInFullscreen = hidden
        if hidden {
            hoverWork?.cancel(); hoverWork = nil
            hoverEmphasized = false
            heldDrag = false
            dragPlaceholder = false
            cancelCaptureControls()
            noticeWork?.cancel(); noticeWork = nil
            endDeparture()
            notice = nil
            noticeExpanded = false
            collapse()
        }
        // Space changes do not run a full preference sync. Restore volume
        // and brightness key routing when the island becomes eligible for
        // feedback again, and hand the keys back while it is away.
        if AppFeature.brightness.isAvailable { BrightnessService.shared.syncWithPreferences() }
    }

    func fullscreenEnvironmentDidChange() {
        // Only the opt-in option depends on Spaces and the active app.
        guard running, !suspended,
              hiddenInFullscreen || UserDefaults.standard.bool(forKey: DefaultsKey.notchHideInFullscreen)
        else { return }
        let wasHidden = hiddenInFullscreen
        let wasBySpace = hiddenByFullscreenSpace
        updateScreen()
        // Each copy follows full screen on its own display.
        updateFullscreenDisplays()
        syncMirrors()
        // An unchanged state must not cut short a transition on screen, such
        // as the island closing after a click in another app.
        guard hiddenInFullscreen != wasHidden else { return }
        syncVisibleConsumers()
        // A full-screen Space already slides the screen, so the island hides and
        // returns at once there. An app's own full screen changes nothing else
        // on screen, so the island eases away and back as it does at any hide.
        let bySpace = wasBySpace || hiddenByFullscreenSpace
        revealingFromAppFullscreen = !bySpace && !hiddenInFullscreen
        refreshPresentation(animated: !bySpace)
        revealingFromAppFullscreen = false
    }

    /// A game can enter or leave its own full screen while it stays
    /// frontmost, with no Space or app change to announce it. A light poll
    /// follows that only while the island hides in full screen.
    func syncAppFullscreenMonitoring() {
        guard running, !suspended, UserDefaults.standard.bool(forKey: DefaultsKey.notchHideInFullscreen) else {
            stopAppFullscreenMonitoring()
            return
        }
        appFullscreenDisplays = NotchAppFullscreen.coveredDisplays()
        guard appFullscreenTimer == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.readAppFullscreen() }
        timer.tolerance = 0.3
        appFullscreenTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func stopAppFullscreenMonitoring() {
        appFullscreenTimer?.invalidate()
        appFullscreenTimer = nil
        appFullscreenDisplays = []
    }

    /// Only a change reevaluates the island, so a steady game costs one
    /// window list read per second, off the main thread.
    private func readAppFullscreen() {
        NotchAppFullscreen.checkCoveredDisplays { [weak self] covered in
            guard let self, self.appFullscreenTimer != nil, covered != self.appFullscreenDisplays else { return }
            self.appFullscreenDisplays = covered
            self.fullscreenEnvironmentDidChange()
        }
    }
}
