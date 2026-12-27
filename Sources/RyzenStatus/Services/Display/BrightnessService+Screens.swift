// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import IOKit.graphics
import ObjectiveC.runtime

/// Displays that come, go or change.
extension BrightnessService {
    func observeScreenUnlock(in center: NotificationCenter) -> NSObjectProtocol {
        center.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"),
                           object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            let hasDisabledPanel = self.stateLock.withLock {
                self.managedDisabledDisplays.values.contains(where: \.isBuiltIn)
            }
            // Unlock can leave the display list unchanged. Retry the saved
            // choice through the same checks as a screen change.
            if hasDisabledPanel { self.screensChanged() }
        }
    }

    /// EDR ramps fire this notification in storms with no topology change
    /// (over a hundred times in two seconds, measured). Use one fixed settle
    /// window from the first event: resetting it for every notification made
    /// a newly connected display wait behind the whole storm.
    func screensChanged() {
        guard running, !displayPowerIsSuspended, rebuildDebounce == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.rebuildDebounce = nil
            guard self.running, !self.displayPowerIsSuspended else { return }
            // Discovery may already have cached an active monitor before
            // this notification settles. Enforce the choice independently
            // of whether the cached topology still looks different.
            let reapplied = self.reapplyManagedDisplayDisables()
            let topology = Self.currentTopology()
            self.stateLock.lock()
            let changed = topology.online != self.knownTopology
                || topology.active != self.knownActiveTopology
                || topology.mirrorSources != self.knownMirrorSources
            self.stateLock.unlock()
            if changed || reapplied {
                Self.log.log("topology changed to \(topology.online.sorted().map(String.init).joined(separator: ","), privacy: .public); rebuilding")
                let drawable = Self.drawableDisplayIDs(online: topology.online,
                                                       active: topology.active)
                // Closing the lid is allowed to leave no drawable displays.
                // It is not a request to bring an intentionally disabled
                // external monitor back onto this Mac's input.
                if Self.lidClosed() == true
                    || !self.restoreManagedDisplayIfHeadless(drawableDisplayIDs: drawable) {
                    self.refresh()
                }
            }
        }
        rebuildDebounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    /// A user can intentionally turn off the built-in panel while an external
    /// display remains. If that last active display is then unplugged, there
    /// is no UI left to reverse the choice, so restore one display that this
    /// process disabled and leave every unrelated display configuration alone.
    func restoreManagedDisplayIfHeadless(drawableDisplayIDs: Set<CGDirectDisplayID>) -> Bool {
        guard running, !displayPowerIsSuspended, Self.lidClosed() != true else { return false }
        stateLock.lock()
        let candidates = BrightnessSupport.headlessRecoveryCandidates(
            drawableDisplayIDs: drawableDisplayIDs,
            managedDisabledIDs: managedDisabledIDs,
            builtInDisabledIDs: Set(managedDisabledDisplays.values
                .filter(\.isBuiltIn).map(\.id)))
        stateLock.unlock()
        guard !candidates.isEmpty else { return false }

        pendingDisplayIDs.formUnion(candidates)
        // Already on the main thread, which is where the reconfiguration has
        // to run (see `configureDisplay`); the hop only lets the pending state
        // reach the panel before the transaction blocks it.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard self.running, !self.displayPowerIsSuspended, Self.lidClosed() != true else {
                self.pendingDisplayIDs.subtract(candidates)
                return
            }
            let topology = Self.currentTopology()
            guard Self.drawableDisplayIDs(online: topology.online, active: topology.active).isEmpty else {
                self.pendingDisplayIDs.subtract(candidates)
                self.refresh(force: true)
                return
            }
            self.stateLock.lock()
            let stillDisabled = candidates.filter { self.managedDisabledIDs.contains($0) }
            self.stateLock.unlock()
            defer { self.pendingDisplayIDs.subtract(candidates) }
            guard !stillDisabled.isEmpty else { return }
            self.performHeadlessDisplayRestoration(candidates: stillDisabled)
        }
        return true
    }

    /// Main-thread transactions after the automatic recovery policy has
    /// checked the current power state and topology. Explicit restoration
    /// still shares the closed-lid/deferred bookkeeping with this path.
    private func performHeadlessDisplayRestoration(candidates: [CGDirectDisplayID]) {
        defer { pendingDisplayIDs.subtract(candidates) }
        var restored: CGDirectDisplayID?
        var failure: DisplayControlFailure = .closedLid
        for id in candidates {
            stateLock.lock()
            let stillDisabled = managedDisabledIDs.contains(id)
            stateLock.unlock()
            guard stillDisabled else { continue }
            if discardReplacedDisplay(id) {
                failure = .failed
                continue
            }
            let result: BrightnessSupport.DisplayConfigurationResult = canRestoreDisplay(id)
                ? Self.configureDisplay(id, enabled: true) : .failed
            deferredRestoration.recordHeadless(id, result: result)
            syncLidObserver()
            if result == .success { displayControlFailure = nil }
            if result == .success {
                restored = id
                break
            }
            if result == .failed { failure = .failed }
        }
        if let restored {
            deferredRestoration.cancelHeadless()
            syncLidObserver()
            stateLock.lock()
            managedDisabledIDs.remove(restored)
            managedDisabledDisplays.removeValue(forKey: restored)
            stateLock.unlock()
            Self.forgetDisplaySwitchedOff(restored)
            Self.log.log("restored display \(restored) after the active display set became empty")
        } else {
            Self.log.error("could not restore a display after the active display set became empty")
        }
        displayControlFailure = restored == nil ? failure : nil
        refresh(force: true)
    }
}
