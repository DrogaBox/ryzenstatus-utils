// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Accelerate
import AppKit
import AudioToolbox
import CoreAudio
import Darwin

/// Starting and stopping, and what is listened to.
extension AppVolumeMixer {
    /// System device observation is shared with Audio device priority and the
    /// output switcher. The per-app portion still follows only Volume mixer.
    func syncWithPreferences() {
        let needs = MixerRoutingSupport.observationNeeds(isAvailable: { $0.isAvailable })
        guard needs.devices else {
            stop()
            return
        }

        if listenerInstalled, processMonitoringEnabled != needs.processes {
            stop()
        }
        start()
    }

    /// Starts watching audio processes. Saved volumes re-apply as soon as the
    /// matching app produces sound — no panel interaction needed.
    func start() {
        stopped = false
        processMonitoringEnabled = AppFeature.mixer.isAvailable
        if processMonitoringEnabled {
            publishHiddenApps()
            // Created here, on the main thread, before any refresh reads the
            // AirPlay snapshot from the HAL queue.
            AirPlayRouteManager.shared.activate { [weak self] in
                self?.refreshApps()
            }
            airPlayActive = true
        }
        guard !listenerInstalled else {
            refreshApps()
            return
        }
        listenerInstalled = true
        installListener(selector: kAudioHardwarePropertyDevices)
        installListener(selector: kAudioHardwarePropertyDefaultOutputDevice)
        installListener(selector: kAudioHardwarePropertyDefaultSystemOutputDevice)
        if processMonitoringEnabled, Self.isSupported {
            installListener(selector: kAudioHardwarePropertyProcessObjectList)
        }
        if wakeObserver == nil {
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                // A wake can wedge an engine while leaving the HAL snapshot
                // byte-identical, and apply() skips reconciliation when
                // nothing changed. Dropping the stored render observations
                // and reconciling directly arms the note-then-recheck
                // sequence deterministically, so a frozen engine is caught
                // even on a quiet wake.
                self.engineRenderProgress.removeAll()
                self.engineRecovery.clearAll()
                // An output that drops away during sleep can come back under
                // the same object ID without the volume and mute listeners
                // registered on it, and the level it reports then goes stale.
                // Forgetting the registration makes this refresh subscribe again.
                self.removeOutputControlListeners()
                self.softwareOutputs?.woke()
                // An engine waiting for its app's next sound may be waiting on
                // a device that did not survive the sleep.
                for (id, engine) in self.engines where engine.io.isWaiting {
                    self.rest(engine, for: id)
                }
                self.refreshApps()
                self.reconcileEngines(with: self.apps)
                self.scheduleEngineReconcile(after: 2)
            }
        }
        refreshApps()
    }

    /// Tears every tap down so all apps return to untouched system output, and
    /// hands back the one system setting the mixer changes on its own.
    func stopAll() { stopAll(fadingOutputs: false) }

    private func stopAll(fadingOutputs: Bool) {
        stopped = true
        softwareOutputs?.stop(fading: fadingOutputs)
        softwareOutputs = nil
        builds.invalidateAll()
        for engine in engines.values { engine.stop() }
        engines.removeAll()
        configurationRepairs.removeAll()
        engineChangeAt.removeAll()
        objectsLostAt.removeAll()
        mutedThroughOutput.removeAll()
        engineRenderProgress.removeAll()
        engineRecovery.clearAll()
        restoreLoweredOutputVolume()
    }

    /// Full teardown for the hub: taps, per-process listeners and the global
    /// HAL listeners all go away, and the published state empties out.
    func stop() {
        stopAll(fadingOutputs: true)
        sessionVolumes.removeAll()
        sessionRoutes.removeAll()
        // A refresh already reading the HAL must not publish into a mixer that
        // is no longer watching, nor re-register the listeners just removed.
        refresh.discardInFlight()
        pruneRunningListeners(keeping: [])
        removeGlobalListeners()
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        if airPlayActive {
            AirPlayRouteManager.shared.deactivate()
            airPlayActive = false
        }
        if !apps.isEmpty { apps = [] }
        if !hiddenApps.isEmpty { hiddenApps = [] }
        if !outputDevices.isEmpty { outputDevices = [] }
        if currentOutputDeviceUID != nil { currentOutputDeviceUID = nil }
        if currentSystemSoundOutputDeviceUID != nil { currentSystemSoundOutputDeviceUID = nil }
        if coreAudioOutputVolume != nil { coreAudioOutputVolume = nil }
        if coreAudioOutputMuted != nil { coreAudioOutputMuted = nil }
        softwareOutput = nil
        refreshMonitorOutput()
        if outputSwitchError != nil { outputSwitchError = nil }
        if needsPermission { needsPermission = false }
        processMonitoringEnabled = false
    }

    /// Identifies these registrations as ours. Unretained is safe here and
    /// only here: the mixer is a single instance that lives as long as the app.
    private var listenerClient: UnsafeMutableRawPointer {
        Unmanaged.passUnretained(self).toOpaque()
    }

    private func installListener(selector: AudioObjectPropertySelector) {
        var address = AudioObjectPropertyAddress(mSelector: selector,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectAddPropertyListener(AudioObjectID(kAudioObjectSystemObject),
                                             &address,
                                             Self.listenerCallback,
                                             listenerClient) == noErr else { return }
        globalListeners.append(selector)
    }

    private func removeGlobalListeners() {
        guard listenerInstalled else { return }
        listenerInstalled = false
        removeOutputControlListeners()
        for selector in globalListeners {
            var address = AudioObjectPropertyAddress(mSelector: selector,
                                                     mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListener(AudioObjectID(kAudioObjectSystemObject),
                                              &address,
                                              Self.listenerCallback,
                                              listenerClient)
        }
        globalListeners.removeAll()
    }

    func subscribeToOutputControls(of device: AudioObjectID?) {
        guard let device, outputControlListenerDevice == nil else { return }

        let selectors = Self.outputVolumeSelectors + [kAudioDevicePropertyMute]
        for selector in selectors {
            var address = AudioObjectPropertyAddress(mSelector: selector,
                                                     mScope: kAudioObjectPropertyScopeOutput,
                                                     mElement: kAudioObjectPropertyElementMain)
            guard AudioObjectHasProperty(device, &address) else { continue }
            if AudioObjectAddPropertyListener(device, &address,
                                              Self.outputControlListenerCallback,
                                              listenerClient) == noErr {
                outputControlListenerAddresses.append(address)
            }
        }
    }

    func removeOutputControlListeners() {
        if let device = outputControlListenerDevice {
            for var address in outputControlListenerAddresses {
                AudioObjectRemovePropertyListener(device, &address,
                                                  Self.outputControlListenerCallback,
                                                  listenerClient)
            }
        }
        outputControlDeviceID = nil
        volumeStepsNeedNativeKeys = false
        outputControlListenerAddresses.removeAll()
        outputControlRefreshGeneration &+= 1
        outputControlLock.withLock { outputControlLifetime = UUID() }
        let pending = pendingOutputAdjustment
        pendingOutputAdjustment = nil
        // Superseded keys are handled: replaying them would adjust the new output.
        pending?.completion(.superseded)
        outputStepReadInFlight = false
        settleQueuedOutputSteps(result: .superseded)
    }

    func scheduleOutputControlRefresh(for device: AudioObjectID, unobservedKey: Bool = false) {
        guard listenerInstalled, outputControlDeviceID == device else { return }
        outputControlRefreshGeneration &+= 1
        let generation = outputControlRefreshGeneration
        nativeKeyReadGeneration = unobservedKey ? generation : nil
        let baseline = unobservedKey ? (coreAudioOutputVolume, coreAudioOutputMuted) : nil
        // A drag and the volume keys can emit several properties for each
        // step. Coalesce their reads so an older callback cannot pull the slider back.
        readOutputControls(for: device, generation: generation, after: 0.03, retryIfUnchanged: baseline)
    }

    private func readOutputControls(for device: AudioObjectID, generation: Int, after delay: TimeInterval,
                                    retryIfUnchanged baseline: (volume: Double?, muted: Bool?)? = nil) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self,
                  self.listenerInstalled,
                  self.outputControlDeviceID == device,
                  self.outputControlRefreshGeneration == generation else { return }
            self.halQueue.async { [weak self] in
                guard Self.defaultOutputDeviceID() == device else { return }
                let volume = Self.hasSettableOutputVolume(for: device)
                    ? Self.outputVolume(for: device).map(Double.init)
                    : nil
                let muted = Self.outputMuted(for: device)
                DispatchQueue.main.async {
                    guard let self,
                          self.listenerInstalled,
                          self.outputControlDeviceID == device,
                          self.outputControlRefreshGeneration == generation else { return }
                    self.applyOutputControls(volume: volume, muted: muted)
                    guard self.nativeKeyReadGeneration == generation,
                          self.outputControlRefreshGeneration == generation else { return }
                    // A USB driver can accept the native press after the first
                    // read. Take one later sample while the same press is current.
                    if let baseline, baseline.volume == volume, baseline.muted == muted {
                        self.readOutputControls(for: device, generation: generation, after: 0.32)
                    } else {
                        self.nativeKeyReadGeneration = nil
                    }
                }
            }
        }
    }

    func subscribeToRunningChanges(of object: AudioObjectID) {
        for selector in Self.runningListenerSelectors
        where runningListeners[object]?.contains(selector) != true {
            var address = Self.runningAddress(selector)
            if AudioObjectAddPropertyListener(object, &address,
                                              Self.listenerCallback, listenerClient) == noErr {
                runningListeners[object, default: []].insert(selector)
            }
        }
    }

    /// Drops the listeners of process objects that no longer exist. Removal on
    /// a dead object can fail; the entry is forgotten either way. Object ids do
    /// come back (the HAL reuses them for later processes), and a returning id
    /// is simply subscribed again on the next refresh.
    func pruneRunningListeners(keeping current: Set<AudioObjectID>) {
        for object in runningListeners.keys.filter({ !current.contains($0) }) {
            guard let selectors = runningListeners.removeValue(forKey: object) else { continue }
            for selector in selectors {
                var address = Self.runningAddress(selector)
                AudioObjectRemovePropertyListener(object, &address,
                                                  Self.listenerCallback, listenerClient)
            }
        }
    }

    private static func runningAddress(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector,
                                   mScope: selector == kAudioProcessPropertyDevices
                                       ? kAudioObjectPropertyScopeOutput : kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    /// One hardware event fires several of the listeners above back-to-back
    /// (device list, default device, process list, plus one IsRunningOutput per
    /// process), and a busy audio HAL can keep that stream going for as long as
    /// the panel is open. An isolated notification still refreshes immediately
    /// (headphone unplug must react now); a burst is coalesced into one trailing
    /// refresh so the panel does not redraw once per listener.
    func scheduleListenerRefresh() {
        guard !refreshPending else { return }
        let now = CFAbsoluteTimeGetCurrent()
        let elapsed = now - lastListenerRefreshAt
        if elapsed >= Self.listenerRefreshInterval {
            lastListenerRefreshAt = now
            refreshApps()
            return
        }
        refreshPending = true
        let delay = Self.listenerRefreshInterval - elapsed
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.refreshPending = false
            self.lastListenerRefreshAt = CFAbsoluteTimeGetCurrent()
            self.refreshApps()
        }
    }
}
