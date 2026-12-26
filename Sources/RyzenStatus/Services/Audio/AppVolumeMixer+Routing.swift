// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Accelerate
import AppKit
import AudioToolbox
import CoreAudio
import Darwin

/// Which output an app, the system and its sounds use.
extension AppVolumeMixer {
    func setOutputDeviceUID(_ uid: String?, for app: MixerApp) {
        guard !app.isBypassed else { return }
        if uid == MixerRoutingSupport.airPlaySpeakerChoiceID {
            chooseAirPlaySpeaker(for: app)
            return
        }
        engineRecovery.clear(app.id)
        let sanitized = Defaults.sanitizedAppOutputDeviceUID(uid)
        persistOutputDeviceUID(sanitized, for: app)
        refresh.discardInFlight()
        if let sanitized, MixerRoutingSupport.isAirPlaySentinel(sanitized), !AirPlayRouteManager.shared.isConnected {
            // After the menu that asked for it closes, so the list opens at the pointer.
            DispatchQueue.main.async { AirPlayRouteManager.shared.presentPicker() }
        }
        if let index = apps.firstIndex(where: { $0.id == app.id }) {
            apps[index].selectedOutputDeviceUID = sanitized
            applyOutputRoute(to: &apps[index],
                             savedOutputs: savedOutputDeviceUIDs(),
                             availableUIDs: MixerRoutingSupport.routableOutputUIDs(
                                outputDevices.map(\.uid),
                                airPlayConnected: AirPlayRouteManager.isSpeakerConnected),
                             defaultUID: currentOutputDeviceUID)
            // The running tap is left alone here: applyRouting builds the one
            // for the new device first and only then stops this one, so the
            // sound never falls back to the old output in between.
            applyRouting(for: apps[index], keepingUnityTap: false)
        }
        refreshApps()
    }

    /// Choosing a speaker from an app's menu sends that app to AirPlay too,
    /// and opens the speaker list even while one is already picked.
    private func chooseAirPlaySpeaker(for app: MixerApp) {
        let routed = app.selectedOutputDeviceUID.map(MixerRoutingSupport.isAirPlaySentinel) == true
        let connected = AirPlayRouteManager.shared.isConnected
        // Without a speaker, routing the app opens the list on its own.
        if !routed { setOutputDeviceUID(AirPlayRouteManager.airPlaySentinelUID, for: app) }
        if routed || connected {
            DispatchQueue.main.async { AirPlayRouteManager.shared.presentPicker() }
        }
    }

    @discardableResult
    func setUniversalOutputDeviceUID(_ uid: String) -> Bool {
        setDefaultOutputDeviceUID(uid)
    }

    /// Priority changes only the normal system default. Unlike the manual
    /// universal picker, this must not erase explicit per-app routes or
    /// block the main thread while a device is being reconfigured.
    func setPriorityOutputDeviceUID(_ uid: String) {
        guard let sanitized = Defaults.sanitizedAppOutputDeviceUID(uid),
              let device = outputDevices.first(where: {
                  $0.uid == sanitized && $0.canBeDefaultOutput
              }) else {
            outputSwitchError = L10n.shared.s.mixerOutputUnavailable
            refreshApps()
            return
        }

        halQueue.async { [weak self] in
            let status = Self.setDefaultDevice(
                device.audioObjectID,
                selector: kAudioHardwarePropertyDefaultOutputDevice)
            DispatchQueue.main.async {
                guard let self, self.listenerInstalled else { return }
                if status == noErr {
                    if self.outputSwitchError != nil { self.outputSwitchError = nil }
                } else {
                    let message = "OSStatus \(status)"
                    if self.outputSwitchError != message { self.outputSwitchError = message }
                }
                // Let the HAL snapshot publish the actual default. Some
                // devices apply a successful write after a short delay, so an
                // immediate read-back would report a false picker error.
                self.refresh.discardInFlight()
                self.refreshApps()
            }
        }
    }

    @discardableResult
    private func setDefaultOutputDeviceUID(_ uid: String) -> Bool {
        guard let sanitized = Defaults.sanitizedAppOutputDeviceUID(uid),
              let device = outputDevices.first(where: { $0.uid == sanitized && $0.canBeDefaultOutput }) else {
            outputSwitchError = L10n.shared.s.mixerOutputUnavailable
            refreshApps()
            return false
        }

        let status = Self.setDefaultDevice(device.audioObjectID,
                                           selector: kAudioHardwarePropertyDefaultOutputDevice)
        guard status == noErr else {
            outputSwitchError = "OSStatus \(status)"
            refreshApps()
            return false
        }

        outputSwitchError = nil
        // The default app output just changed by this app's own hand, so a refresh
        // still reading the previous devices is thrown away; the one at the end
        // of this method replaces it.
        refresh.discardInFlight()
        let savedOutputUIDs = savedOutputDeviceUIDs()
        let preferences = MixerRoutingSupport.preferencesAfterUniversalOutputSwitch(
            outputDeviceUIDs: savedOutputUIDs,
            volumes: savedVolumes(),
            switchSucceeded: true)
        persistOutputDeviceUIDs(preferences.outputDeviceUIDs)
        sessionRoutes.removeAll()
        // A second shortcut press can precede the HAL snapshot. Cycle from
        // the successful choice, while the per-app routes await that read.
        currentOutputDeviceUID = device.uid

        // Builds started for the previous device can no longer be installed;
        // the engines themselves stay live until reconciliation has their
        // replacement running on the new device.
        builds.invalidateAll()

        // Publish app routes and reconcile from the next HAL snapshot, which
        // knows which apps actually followed the change. Dropping their old taps
        // before that read can return a Wine game to the speakers at 100%.
        refreshApps()
        return true
    }

    @discardableResult
    func setSystemSoundOutputDeviceUID(_ uid: String) -> Bool {
        guard let sanitized = Defaults.sanitizedAppOutputDeviceUID(uid),
              let device = outputDevices.first(where: {
                  $0.uid == sanitized && $0.canBeDefaultSystemOutput
              }) else {
            outputSwitchError = L10n.shared.s.mixerOutputUnavailable
            refreshApps()
            return false
        }

        let status = Self.setDefaultDevice(
            device.audioObjectID,
            selector: kAudioHardwarePropertyDefaultSystemOutputDevice)
        guard status == noErr else {
            outputSwitchError = "OSStatus \(status)"
            refreshApps()
            return false
        }

        outputSwitchError = nil
        refresh.discardInFlight()
        currentSystemSoundOutputDeviceUID = device.uid
        refreshApps()
        return true
    }

    @discardableResult
    func switchToNextSoundOutput(in selectedUIDs: [String]) -> Bool {
        let availableUIDs = Set(outputDevices.filter(\.canBeDefaultOutput).map(\.uid))
        guard let nextUID = MixerRoutingSupport.nextSelectedOutputDeviceUID(
            currentUID: currentOutputDeviceUID,
            selectedUIDs: selectedUIDs,
            availableUIDs: availableUIDs) else {
            // With an available selection, no next output means the only one is already playing.
            return selectedUIDs.contains { rawUID in
                MixerRoutingSupport.sanitizedDeviceUID(rawUID).map { availableUIDs.contains($0) } ?? false
            }
        }
        return setUniversalOutputDeviceUID(nextUID)
    }
}
