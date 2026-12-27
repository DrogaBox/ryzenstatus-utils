// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import IOKit.graphics
import ObjectiveC.runtime

/// Turning a display off and on, and the ones this app switched off.
extension BrightnessService {
    var displaySwitchingAvailable: Bool { DisplayConfigurationBridge.configureEnabled != nil }

    func isDisplayPending(_ id: CGDirectDisplayID) -> Bool {
        pendingDisplayIDs.contains(id)
    }

    func canToggleDisplay(_ display: BrightnessDisplay) -> Bool {
        guard displaySwitchingAvailable, !isDisplayPending(display.id) else { return false }
        guard display.isActive else { return true }
        return BrightnessSupport.canDisableDisplay(drawableDisplayIDs: drawableDisplays,
                                                  target: display.id)
    }

    /// Enables or disables one connected display without changing the saved
    /// system arrangement. The transaction is app-only and never overwrites
    /// the user's saved display configuration.
    func toggleDisplay(_ display: BrightnessDisplay) {
        guard !isDisplayPending(display.id) else { return }
        guard displaySwitchingAvailable else {
            displayControlFailure = .unavailable
            return
        }
        let targetEnabled = !display.isActive
        if !targetEnabled {
            stateLock.lock()
            let online = knownTopology
            let active = knownActiveTopology
            stateLock.unlock()
            let drawable = Self.drawableDisplayIDs(online: online, active: active)
            guard BrightnessSupport.canDisableDisplay(drawableDisplayIDs: drawable,
                                                       target: display.id) else {
                displayControlFailure = .lastActive
                return
            }
        }

        displayControlFailure = nil
        pendingDisplayIDs.insert(display.id)
        workQueue.async { [weak self] in
            guard let self else { return }
            if !targetEnabled {
                let topology = Self.currentTopology()
                let drawable = Self.drawableDisplayIDs(online: topology.online,
                                                       active: topology.active)
                guard BrightnessSupport.canDisableDisplay(drawableDisplayIDs: drawable,
                                                           target: display.id) else {
                    self.finishDisplayToggle(id: display.id, enabled: targetEnabled,
                                             failure: .lastActive)
                    return
                }
                // A software-dimmed screen should return with its clean gamma
                // before the saved dim level is reapplied by the rebuild. The
                // number may already belong to another monitor (see `GammaTable`).
                if let baseline = self.gammaBaselines[display.id],
                   baseline.fingerprint == Self.displayFingerprint(display.id) {
                    CGSetDisplayTransferByTable(display.id, baseline.count, baseline.red,
                                                baseline.green, baseline.blue)
                }
            }

            // The gamma curve above is work-queue state; the reconfiguration
            // itself belongs to the main thread (see `configureDisplay`).
            DispatchQueue.main.async { [weak self] in
                self?.commitDisplayToggle(display, enabled: targetEnabled)
            }
        }
    }

    /// Second half of `toggleDisplay`, on the main thread: the display
    /// reconfiguration and the bookkeeping that follows it.
    private func commitDisplayToggle(_ display: BrightnessDisplay, enabled: Bool) {
        if !enabled {
            // Another monitor can disconnect after the worker's check but
            // before this main-thread transaction. Never turn off the last
            // drawable display using that earlier snapshot.
            let topology = Self.currentTopology()
            let drawable = Self.drawableDisplayIDs(online: topology.online, active: topology.active)
            guard BrightnessSupport.canDisableDisplay(drawableDisplayIDs: drawable, target: display.id) else {
                finishDisplayToggle(id: display.id, enabled: enabled, failure: .lastActive)
                return
            }
        }
        if enabled, discardReplacedDisplay(display.id) {
            finishDisplayToggle(id: display.id, enabled: enabled, failure: .failed)
            refresh(force: true)
            return
        }
        // The built-in's number never passes to another monitor, so it keeps
        // no identity that could later retire its row.
        let fingerprint = display.isBuiltIn ? nil : Self.restorationDisplayFingerprint(display.id)
        if !enabled { Self.rememberDisplaySwitchedOff(display.id, fingerprint: fingerprint) }
        let result = Self.configureDisplay(display.id, enabled: enabled)
        guard result == .success else {
            if !enabled { Self.forgetDisplaySwitchedOff(display.id) }
            let isManaged = stateLock.withLock { managedDisabledIDs.contains(display.id) }
            if BrightnessSupport.owesRefusedPowerOn(enabled: enabled, result: result,
                                                    isManaged: isManaged) {
                // The person asked for this display back, so the request stays
                // owed until it succeeds: the lid opening or the next wake
                // tries it again. Until then the saved off choice is no longer
                // theirs, and must not switch the display off again when macOS
                // returns it by itself (see `reapplyManagedDisplayDisables`).
                deferredRestoration.keep(display.id)
                deferredRestoration.record(display.id, result: result)
                syncLidObserver()
            }
            finishDisplayToggle(id: display.id, enabled: enabled,
                                failure: result == .closedLid ? .closedLid : .failed)
            return
        }

        stateLock.lock()
        if let fingerprint { knownDisplayFingerprints[display.id] = fingerprint }
        pendingLevels.removeValue(forKey: display.id)
        if enabled {
            managedDisabledIDs.remove(display.id)
            managedDisabledDisplays.removeValue(forKey: display.id)
            knownActiveTopology.insert(display.id)
        } else {
            managedDisabledIDs.insert(display.id)
            var disabled = display
            disabled.method = nil
            disabled.isActive = false
            disabled.restorationFingerprint = fingerprint
            managedDisabledDisplays[display.id] = disabled
            knownActiveTopology.remove(display.id)
        }
        stateLock.unlock()
        // The stored list is written with the lock released, like every other
        // place that touches it. A `UserDefaults` write posts
        // `didChangeNotification`, and the observers registered with
        // `queue: .main` make that post wait for the main thread; held under
        // `stateLock` it waits on a main thread that is itself waiting for the
        // same lock inside `canToggleDisplay`, called from a SwiftUI body.
        // Running here on the main thread is what keeps that from
        // happening today, and the thread this runs on is not something the
        // lock should have to depend on.
        deferredRestoration.record(display.id, result: .success)
        syncLidObserver()
        if enabled { Self.forgetDisplaySwitchedOff(display.id) }
        finishDisplayToggle(id: display.id, enabled: enabled, failure: nil)
    }

    private func finishDisplayToggle(id: CGDirectDisplayID, enabled: Bool,
                                     failure: DisplayControlFailure?) {
        let finish = { [weak self] in
            guard let self else { return }
            self.pendingDisplayIDs.remove(id)
            self.displayControlFailure = failure
            if failure == nil, let index = self.displays.firstIndex(where: { $0.id == id }) {
                self.displays[index].isActive = enabled
                if !enabled { self.displays[index].method = nil }
                // Ownership changed even if macOS briefly reports the same
                // topology. Invalidate probes started before this transaction.
                self.refresh(force: true)
            }
        }
        // Publish a main-thread transaction before queued lid recovery can
        // succeed, otherwise its old failure could overwrite that success.
        if Thread.isMainThread { finish() } else { DispatchQueue.main.async(execute: finish) }
    }

    /// The active list can include virtual devices with no picture a person
    /// can use. Those must not hide a stranded physical display.
    static func drawableDisplayIDs(online: Set<CGDirectDisplayID>,
                                           active: Set<CGDirectDisplayID>) -> Set<CGDirectDisplayID> {
        let virtual = Set(online.filter {
            displayInfoDictionary($0)?["kCGDisplayIsVirtualDevice"] as? Bool ?? false
        })
        return BrightnessSupport.drawableDisplayIDs(
            onlineDisplayIDs: online, activeDisplayIDs: active, virtualDisplayIDs: virtual)
    }

    /// Switches one display on or off inside a display reconfiguration
    /// transaction. **Main thread only.** CoreGraphics runs a
    /// reconfiguration's callbacks inline on whichever thread drives the
    /// transaction, and in this process those callbacks are AppKit's: they
    /// rebuild `NSScreen` and post the screen-parameters notification, which
    /// is main-thread work. Driven from the work queue they run off the main
    /// thread while the main thread is itself inside CoreGraphics asking for
    /// the display list, and neither side can finish, so the app freezes with
    /// nothing left that can end it. A caller on the wrong
    /// thread is refused and logged rather than allowed to hang.
    static func configureDisplay(
        _ id: CGDirectDisplayID, enabled: Bool
    ) -> BrightnessSupport.DisplayConfigurationResult {
        guard Thread.isMainThread else {
            log.error("refused to reconfigure display \(id) off the main thread")
            return .failed
        }
        guard let configure = DisplayConfigurationBridge.configureEnabled else { return .failed }
        guard BrightnessSupport.canConfigureDisplay(
            enabled: enabled, isBuiltIn: CGDisplayIsBuiltin(id) != 0,
            lidClosed: enabled ? lidClosed() : nil) else { return .closedLid }
        // Each refusal names its step and code: the panel can only say that
        // the display did not change.
        var reference: CGDisplayConfigRef?
        let began = CGBeginDisplayConfiguration(&reference)
        guard began == .success, let configuration = reference else {
            log.error("display \(id) enabled=\(enabled): transaction did not begin (\(began.rawValue))")
            return .failed
        }
        let configured = configure(configuration, id, enabled)
        guard configured == 0 else {
            CGCancelDisplayConfiguration(configuration)
            log.error("display \(id) enabled=\(enabled): change refused (\(configured))")
            return .failed
        }
        let completed = CGCompleteDisplayConfiguration(configuration, .forAppOnly)
        guard completed == .success else {
            log.error("display \(id) enabled=\(enabled): transaction did not complete (\(completed.rawValue))")
            return .failed
        }
        return .success
    }

    static func lidClosed() -> Bool? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault,
                                                  IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        return IORegistryEntryCreateCFProperty(service, "AppleClamshellState" as CFString,
                                              kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool
    }

    /// These requests outlive the brightness feature, but never the app.
    private func restoreDisplay(_ id: CGDirectDisplayID) -> BrightnessSupport.DisplayConfigurationResult {
        guard !discardReplacedDisplay(id) else { return .failed }
        let result: BrightnessSupport.DisplayConfigurationResult = canRestoreDisplay(id)
            ? Self.configureDisplay(id, enabled: true) : .failed
        deferredRestoration.record(id, result: result)
        syncLidObserver()
        if result == .success { displayControlFailure = nil }
        return result
    }

    /// Switching on is the safe direction, so automatic recovery is refused
    /// only when this number positively names another monitor. A display that
    /// is off may report no identity at all, and old records carry none.
    func canRestoreDisplay(_ id: CGDirectDisplayID) -> Bool {
        guard let current = Self.restorationDisplayFingerprint(id) else { return true }
        stateLock.lock()
        let original = managedDisabledDisplays[id]?.restorationFingerprint
        stateLock.unlock()
        return original == nil || original == current
    }

    func syncLidObserver() {
        // Failed recovery outlives the feature, like closed-lid recovery.
        // Keep wake observation only while either has work left to do.
        if running || !deferredRestoration.ids.isEmpty {
            installWakeObservers()
        } else {
            removeWakeObservers()
        }
        if deferredRestoration.ids.isEmpty {
            if lidNotification != 0 { IOObjectRelease(lidNotification) }
            lidNotification = 0
            if let lidNotificationPort { IONotificationPortDestroy(lidNotificationPort) }
            lidNotificationPort = nil
            return
        }
        guard lidNotificationPort == nil else { return }
        let root = IOServiceGetMatchingService(kIOMainPortDefault,
                                               IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return }
        defer { IOObjectRelease(root) }
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        let result = IOServiceAddInterestNotification(
            port, root, kIOGeneralInterest, { context, _, _, _ in
                guard let context else { return }
                let service = Unmanaged<BrightnessService>.fromOpaque(context).takeUnretainedValue()
                // Root-domain general interest includes clamshell changes. Read
                // the current property outside the callback before configuring.
                DispatchQueue.main.async { [weak service] in service?.restoreDeferredDisplays() }
            }, Unmanaged.passUnretained(self).toOpaque(), &lidNotification)
        guard result == KERN_SUCCESS else {
            IONotificationPortDestroy(port)
            Self.log.error("could not observe deferred display restoration: \(result)")
            return
        }
        lidNotificationPort = port
        IONotificationPortSetDispatchQueue(port, DispatchQueue.main)
        // Subscribe before rechecking: the lid may have opened since denial.
        DispatchQueue.main.async { [weak self] in self?.restoreDeferredDisplays() }
    }

    func restoreDeferredDisplays(retryFailures: Bool = false) {
        guard !displayPowerIsSuspended else { return }
        for id in deferredRestoration.candidates(lidClosed: Self.lidClosed(),
                                                 retryFailures: retryFailures) {
            guard restoreDisplay(id) == .success else { continue }
            stateLock.lock()
            managedDisabledIDs.remove(id)
            managedDisabledDisplays.removeValue(forKey: id)
            stateLock.unlock()
            Self.forgetDisplaySwitchedOff(id)
            refresh(force: true)
        }
    }

    private static func activeDisplayIDs() -> Set<CGDirectDisplayID> {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return Set(ids.prefix(Int(count)))
    }

    /// Active counts the displays mirroring an active one, which the active
    /// list leaves out (see `BrightnessSupport.participatingDisplayIDs`).
    static func topology(online: Set<CGDirectDisplayID>) -> BrightnessSupport.DisplayTopology {
        let mirrorSources = Dictionary(uniqueKeysWithValues: online.compactMap { id in
            let source = CGDisplayMirrorsDisplay(id)
            return source == kCGNullDirectDisplay ? nil : (id, source)
        })
        return BrightnessSupport.DisplayTopology(
            online: online,
            active: BrightnessSupport.participatingDisplayIDs(
                activeDisplayIDs: activeDisplayIDs(), mirrorSources: mirrorSources),
            mirrorSources: mirrorSources)
    }

    static func currentTopology() -> BrightnessSupport.DisplayTopology {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &count)
        return topology(online: Set(ids.prefix(Int(count))))
    }

    /// Callers hold the state lock. Discovery is an observation, not a
    /// completed enable: a disabled display can appear active briefly while
    /// macOS rebuilds its connections. An enable or a different physical
    /// monitor retires its saved row.
    func recordDiscoveredTopology(online: Set<CGDirectDisplayID>,
                                          active: Set<CGDirectDisplayID>,
                                          mirrorSources: [CGDirectDisplayID: CGDirectDisplayID],
                                          fingerprints: [CGDirectDisplayID: String] = [:]) {
        knownTopology = online
        knownActiveTopology = active
        knownMirrorSources = mirrorSources
        knownDisplayFingerprints = knownDisplayFingerprints.filter {
            online.contains($0.key) || managedDisabledIDs.contains($0.key)
        }
        knownDisplayFingerprints.merge(fingerprints) { _, discovered in discovered }
        let replaced = fingerprints.keys.filter { id in
            guard let original = managedDisabledDisplays[id]?.restorationFingerprint else { return false }
            return original != fingerprints[id]
        }
        if !replaced.isEmpty {
            // Preferences and restoration observers belong to main and must
            // never be changed while this caller holds the state lock.
            DispatchQueue.main.async { [weak self] in
                for id in replaced { _ = self?.discardReplacedDisplay(id) }
            }
        }
    }

    /// Main thread only, before any recovery transaction. Recheck the current
    /// owner so queued discovery cannot discard a newer explicit disable.
    func discardReplacedDisplay(_ id: CGDirectDisplayID) -> Bool {
        let fingerprint = Self.restorationDisplayFingerprint(id)
        stateLock.lock()
        if let fingerprint { knownDisplayFingerprints[id] = fingerprint }
        guard let original = managedDisabledDisplays[id]?.restorationFingerprint,
              let current = knownDisplayFingerprints[id], original != current else {
            stateLock.unlock()
            return false
        }
        managedDisabledIDs.remove(id)
        managedDisabledDisplays.removeValue(forKey: id)
        stateLock.unlock()
        deferredRestoration.record(id, result: .success)
        Self.forgetDisplaySwitchedOff(id)
        syncLidObserver()
        displays.removeAll { $0.id == id && $0.restorationFingerprint == original }
        return true
    }

    /// AppKit gives termination hooks only a brief synchronous window. Put
    /// every dimmed picture back first, queued behind any operation already in
    /// flight: leaving one behind is the difference between quitting the app
    /// and a screen that stays dark with nothing left running to explain it.
    /// The reconfigurations then run here, on the main thread AppKit calls
    /// this from, which is where they have to run anyway (see
    /// `configureDisplay`).
    ///
    /// A driver that never comes back from a message to a monitor keeps that
    /// queue for good, and everything the app still has to put back, the fans
    /// among it, comes after this. So the wait has an end: the pictures go
    /// back with the process anyway.
    func restoreDisplaysBeforeTermination() {
        if !BrightnessSupport.finish(on: workQueue, within: Self.quitWait, { self.restoreAllGamma() }) {
            Self.log.error("the display queue did not answer; quitting without it")
        }
        restoreManagedDisplays()
    }

    /// Switches every display this process disabled back on. Main thread only,
    /// like every other reconfiguration here.
    func restoreManagedDisplays() {
        stateLock.lock()
        let ids = managedDisabledIDs
        stateLock.unlock()
        for id in ids {
            deferredRestoration.keep(id)
            guard restoreDisplay(id) == .success else { continue }
            stateLock.lock()
            managedDisabledIDs.remove(id)
            managedDisabledDisplays.removeValue(forKey: id)
            stateLock.unlock()
            Self.forgetDisplaySwitchedOff(id)
        }
    }

    /// Restores only curves this app dimmed, skipping any display number that
    /// now belongs to a different monitor. Runs on the work queue.
    func restoreAllGamma() {
        for id in dimmedDisplays {
            guard let baseline = gammaBaselines[id],
                  Self.displayFingerprint(id) == baseline.fingerprint else { continue }
            CGSetDisplayTransferByTable(id, baseline.count, baseline.red,
                                        baseline.green, baseline.blue)
            Self.log.log("restored gamma baseline for display \(id)")
        }
        gammaBaselines = [:]
        dimmedDisplays = []
    }


    /// A display switched off here disappears from the system entirely, and
    /// the row offering to switch it back on lived only in memory. If the app
    /// went away without putting it back, whether by a crash or by being
    /// forced to quit, the only way left was to unplug the screen. The
    /// intention is written down instead, and honoured on the next start.
    private static func rememberDisplaySwitchedOff(_ id: CGDirectDisplayID, fingerprint: String?) {
        let defaults = UserDefaults.standard
        var fingerprints = defaults.dictionary(forKey: DefaultsKey.displaysSwitchedOffFingerprints)
            as? [String: String] ?? [:]
        fingerprints[String(id)] = fingerprint
        // Save identity first, before the display transaction can make it
        // unavailable. A crash before writing the id cannot disable a display.
        if fingerprints.isEmpty {
            defaults.removeObject(forKey: DefaultsKey.displaysSwitchedOffFingerprints)
        } else {
            defaults.set(fingerprints, forKey: DefaultsKey.displaysSwitchedOffFingerprints)
        }
        var stored = defaults.array(forKey: DefaultsKey.displaysSwitchedOff) as? [Int] ?? []
        if !stored.contains(Int(id)) { stored.append(Int(id)) }
        defaults.set(stored, forKey: DefaultsKey.displaysSwitchedOff)
    }

    static func forgetDisplaySwitchedOff(_ id: CGDirectDisplayID) {
        let defaults = UserDefaults.standard
        let stored = defaults.array(forKey: DefaultsKey.displaysSwitchedOff) as? [Int] ?? []
        let remaining = stored.filter { $0 != Int(id) }
        if remaining.isEmpty {
            defaults.removeObject(forKey: DefaultsKey.displaysSwitchedOff)
            defaults.removeObject(forKey: DefaultsKey.displaysSwitchedOffFingerprints)
        } else {
            defaults.set(remaining, forKey: DefaultsKey.displaysSwitchedOff)
            var fingerprints = defaults.dictionary(forKey: DefaultsKey.displaysSwitchedOffFingerprints)
                as? [String: String] ?? [:]
            fingerprints.removeValue(forKey: String(id))
            if fingerprints.isEmpty {
                defaults.removeObject(forKey: DefaultsKey.displaysSwitchedOffFingerprints)
            } else {
                defaults.set(fingerprints, forKey: DefaultsKey.displaysSwitchedOffFingerprints)
            }
        }
    }

    /// Recovers displays a previous run left off, using the identity saved
    /// before the connection disappeared. Called at startup on main, before
    /// display work. A display that cannot be switched back on yet keeps its
    /// power-on control and is tried again when the screens wake.
    func restoreDisplaysLeftOff() {
        let stored = UserDefaults.standard.array(forKey: DefaultsKey.displaysSwitchedOff) as? [Int] ?? []
        guard BrightnessSupport.hasDisplaysToRestore(stored: stored) else { return }
        guard DisplayConfigurationBridge.configureEnabled != nil else { return }
        let fingerprints = UserDefaults.standard.dictionary(forKey: DefaultsKey.displaysSwitchedOffFingerprints)
            as? [String: String] ?? [:]
        for id in stored {
            guard let displayID = BrightnessSupport.restorableDisplayID(id) else { continue }
            let currentFingerprint = Self.restorationDisplayFingerprint(displayID)
            let display = BrightnessDisplay(
                id: displayID,
                name: Self.displayName(displayID, info: Self.displayInfoDictionary(displayID),
                                       screenNames: [:]),
                isBuiltIn: CGDisplayIsBuiltin(displayID) != 0,
                method: nil, isActive: false, brightness: 1, readable: false,
                restorationFingerprint: fingerprints[String(displayID)])
            stateLock.lock()
            if let currentFingerprint {
                knownDisplayFingerprints[displayID] = currentFingerprint
            }
            managedDisabledIDs.insert(displayID)
            if managedDisabledDisplays[displayID] == nil {
                managedDisabledDisplays[displayID] = display
            }
            stateLock.unlock()
            deferredRestoration.keep(displayID)
            guard restoreDisplay(displayID) == .success else { continue }
            stateLock.lock()
            managedDisabledIDs.remove(displayID)
            managedDisabledDisplays.removeValue(forKey: displayID)
            stateLock.unlock()
            Self.forgetDisplaySwitchedOff(displayID)
        }
    }
}
