// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import IOKit.graphics
import ObjectiveC.runtime

/// After a sleep.
extension BrightnessService {
    /// Sleep takes the connection to every external monitor down with it, and
    /// the channel this app speaks to each one through is a new one once the
    /// connection returns. The channels held from before the sleep then lead
    /// nowhere: the sliders and the brightness keys go through the motions
    /// and the monitor never hears any of it, until opening the panel looks
    /// everything up again. Nothing else can catch this, because the list of
    /// displays is exactly the same on both sides of the sleep and the check
    /// above has nothing to compare. Waking is the signal.
    func installWakeObservers() {
        guard wakeObservers.isEmpty else { return }
        let workspace = NSWorkspace.shared.notificationCenter
        wakeObservers = [NSWorkspace.didWakeNotification,
                         NSWorkspace.screensDidWakeNotification].map { name in
            workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.displaysWokeUp()
            }
        }
        wakeObservers += [NSWorkspace.willSleepNotification,
                          NSWorkspace.screensDidSleepNotification].map { name in
            workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.displaysWillSleep()
            }
        }
    }

    func removeWakeObservers() {
        let workspace = NSWorkspace.shared.notificationCenter
        for observer in wakeObservers { workspace.removeObserver(observer) }
        wakeObservers = []
        wakeRebuild?.cancel()
        wakeRebuild = nil
        displayPowerIsSuspended = false
    }

    private func displaysWillSleep() {
        displayPowerIsSuspended = true
        suspendSpeakerRoutes()
        wakeRebuild?.cancel()
        wakeRebuild = nil
        rebuildDebounce?.cancel()
        rebuildDebounce = nil
        stateLock.lock()
        rebuildGeneration += 1
        rebuildingTopology = nil
        stateLock.unlock()
    }

    /// One wake arrives as both notifications, and the screens usually wake a
    /// moment before the monitors have finished negotiating, so the two fold
    /// into a single pass that waits for the connections to settle.
    private func displaysWokeUp() {
        guard running || !deferredRestoration.ids.isEmpty else { return }
        displayPowerIsSuspended = true
        suspendSpeakerRoutes()
        rebuildDebounce?.cancel()
        rebuildDebounce = nil
        wakeRebuild?.cancel()
        ddcRetry?.cancel()
        ddcRetry = nil
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.running || !self.deferredRestoration.ids.isEmpty else { return }
            self.wakeRebuild = nil
            self.displayPowerIsSuspended = false
            self.restoreDeferredDisplays(retryFailures: true)
            guard self.running else { return }
            _ = self.reapplyManagedDisplayDisables()
            Self.log.log("woke from sleep; rebuilding display routes")
            self.forgetWriteOnlyRechecks()
            self.readSelectedAudioOutput()
            let topology = Self.currentTopology()
            let drawable = Self.drawableDisplayIDs(online: topology.online, active: topology.active)
            if self.restoreManagedDisplayIfHeadless(drawableDisplayIDs: drawable) { return }
            self.refresh(force: true)
        }
        wakeRebuild = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.wakeSettleDelay, execute: work)
    }

    /// A wake can bring a monitor back able to answer, so a path remembered as
    /// write-only is read once more on the scans that follow, with a fresh
    /// retry budget.
    private func forgetWriteOnlyRechecks() {
        systemRouteRechecks.resetDeadlines()
        workQueue.async { [weak self] in
            self?.recheckedWriteOnlyPaths = []
            self?.ddcRetryAttempts = [:]
            self?.serviceDiscoveryRetries = .init()
            self?.silentMonitors = []
            self?.monitorsWithoutContrast = []
        }
    }

    /// The option was switched. Every monitor is asked anew, or let go.
    func monitorControlChanged() {
        ddcPendingSteps = [:]
        stateLock.withLock { pendingContrast = [:] }
        forgetWriteOnlyRechecks()
        refresh(force: true)
    }

    func scheduleDDCRetry(after delay: TimeInterval) {
        ddcRetry?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.refresh(force: true) }
        ddcRetry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// macOS may re-enable an app-only disabled display after sleep or a
    /// connection change. Keep the person's choice until an explicit enable
    /// or safety recovery retires it. Unknown identities are safe to enable
    /// during recovery, but must never be automatically switched off.
    func reapplyManagedDisplayDisables() -> Bool {
        guard running, !displayPowerIsSuspended else { return false }
        var reapplied = false
        stateLock.lock()
        let disabled = managedDisabledDisplays
        stateLock.unlock()
        for (id, display) in disabled.sorted(by: { $0.key < $1.key }) {
            guard !deferredRestoration.ids.contains(id), !pendingDisplayIDs.contains(id) else { continue }
            if !display.isBuiltIn {
                guard let original = display.restorationFingerprint,
                      Self.restorationDisplayFingerprint(id) == original else { continue }
            }
            // Re-read before every transaction: the previous disable or a
            // cable removal may have changed which displays remain usable.
            let topology = Self.currentTopology()
            let drawable = Self.drawableDisplayIDs(online: topology.online, active: topology.active)
            guard BrightnessSupport.canDisableDisplay(drawableDisplayIDs: drawable, target: id) else { continue }
            if display.isBuiltIn {
                // An active HDMI display may still be coming back while the
                // lock screen is on the built-in panel. Leave that panel up
                // until the user has unlocked, even on late topology changes.
                guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
                      !KeepAwakeAutomationSupport.isScreenLocked(sessionDictionary: session) else { continue }
            }
            let result = Self.configureDisplay(id, enabled: false)
            guard result == .success else {
                Self.log.error("could not reapply disabled state for display \(id); keeping the saved choice")
                continue
            }
            stateLock.lock()
            knownActiveTopology.remove(id)
            pendingLevels.removeValue(forKey: id)
            stateLock.unlock()
            reapplied = true
            Self.log.log("reapplied disabled state for display \(id) after a connection change")
        }
        return reapplied
    }
}
