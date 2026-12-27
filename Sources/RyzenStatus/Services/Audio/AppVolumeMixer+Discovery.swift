// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Accelerate
import AppKit
import AudioToolbox
import CoreAudio
import Darwin

/// Which apps make sound.
extension AppVolumeMixer {
    /// The main-thread state one refresh pass needs, copied in so the HAL pass
    /// never reads a property that another thread can be writing.
    private struct RefreshRequest {
        let includeApps: Bool
        let previousDefaultUID: String?
        let previousOutputDevices: [MixerOutputDevice]
        let lowered: LoweredOutputState
        let lowerOnHeadphonesDisconnect: Bool
        let lowerToPercent: Int
        let savedVolumes: [String: Double]
        let savedOutputs: [String: String]
        let callAppVolumeEnabled: Set<String>
        let sessionVolumes: [String: Double]
        let sessionRoutes: [String: String]
        let universalOutputDeviceUID: String?
        /// The outputs this app plays at a level of their own right now.
        let softwareOutputs: Set<String>
        let previouslyRoutedObjects: [String: [AudioObjectID]]
        let showFinder: Bool
        /// Persistence ids the list must leave out: the apps the user hid,
        /// plus the Finder while its toggle is off.
        let hiddenRowIDs: Set<String>
        /// Localized label for the row of audio no regular app owns, read on
        /// the main thread because the row is built on `halQueue`.
        let otherAudioName: String
        let ownPid: pid_t
    }

    /// Everything one refresh read from the HAL, handed back for the main
    /// thread to turn into published state.
    private struct RefreshSnapshot {
        let defaultUID: String?
        let systemSoundUID: String?
        let outputDevices: [MixerOutputDevice]
        let defaultDeviceID: AudioObjectID?
        let systemOutputVolume: Double?
        let systemOutputMuted: Bool?
        let volumeStepsNeedNativeKeys: Bool
        /// Nil where process taps do not exist (before macOS 14.4): the app
        /// list stays empty and no process object is looked at.
        let apps: [MixerApp]?
        let processObjects: [AudioObjectID]
        let lowered: LoweredOutputState
        /// Which of the request's `softwareOutputs` something is playing on.
        var softwareOutputsPlaying: Set<String> = []
    }

    /// Kicks off one refresh. Reading the audio HAL happens on `halQueue`;
    /// everything published, every engine and every listener record is touched
    /// back on the main thread, where it lives.
    func refreshApps() {
        // A throttled refresh can land after stop(); watching is over.
        guard listenerInstalled else { return }
        // A pass already reading the HAL holds the slot: running a second one
        // now would read against state the first has not published yet. The
        // request is remembered and runs as soon as that one lands.
        guard let generation = refresh.begin() else { return }
        let universalUID = universalOutputDeviceUID
        let request = RefreshRequest(
            includeApps: processMonitoringEnabled,
            previousDefaultUID: currentOutputDeviceUID,
            previousOutputDevices: outputDevices,
            lowered: LoweredOutputState(lastAutomaticLoweredOutputUID: lastAutomaticLoweredOutputUID,
                                        loweredOutput: loweredOutput),
            lowerOnHeadphonesDisconnect: AppFeature.mixer.isAvailable
                && UserDefaults.standard.bool(forKey: DefaultsKey.mixerLowerVolumeOnHeadphonesDisconnect),
            lowerToPercent: Defaults.sanitizedMixerHeadphonesDisconnectVolumePercent(
                UserDefaults.standard.integer(forKey: DefaultsKey.mixerHeadphonesDisconnectVolumePercent)),
            savedVolumes: savedVolumes(),
            savedOutputs: savedOutputDeviceUIDs(),
            callAppVolumeEnabled: savedCallAppVolumeEnabled(),
            sessionVolumes: sessionVolumes,
            sessionRoutes: sessionRoutes,
            universalOutputDeviceUID: universalUID,
            softwareOutputs: softwareOutputs?.active ?? [],
            previouslyRoutedObjects: Dictionary(uniqueKeysWithValues: apps.compactMap { app in
                // A volume tap can already be muting the original output
                // when "all apps" is chosen. An empty device read must not
                // discard that established path as the gain returns to unity.
                guard universalUID != nil,
                      app.universalOutputRouteUID == universalUID
                        || engines[app.id]?.tappedObjects == app.audioObjects else { return nil }
                return (app.id, app.audioObjects)
            }),
            showFinder: UserDefaults.standard.bool(forKey: DefaultsKey.mixerShowFinder),
            hiddenRowIDs: MixerRoutingSupport.hiddenRowIDs(
                hiddenApps: savedHiddenApps(),
                showFinder: UserDefaults.standard.bool(forKey: DefaultsKey.mixerShowFinder)),
            otherAudioName: L10n.shared.s.mixerOtherAudioName,
            ownPid: ProcessInfo.processInfo.processIdentifier)

        halQueue.async { [weak self] in
            let snapshot = Self.readSnapshot(request)
            DispatchQueue.main.async {
                self?.apply(snapshot, generation: generation)
            }
        }
    }

    /// Main thread. Turns one HAL snapshot into published state, engines and
    /// listener records, in the same order the synchronous version used.
    private func apply(_ snapshot: RefreshSnapshot, generation: Int) {
        // The mixer no longer wants this pass (it stopped, or changed the
        // output itself, while the pass was reading). The one thing still
        // worth keeping is a volume the pass lowered on the HAL, so the
        // speakers can be handed back later.
        guard refresh.finish(generation) else {
            if snapshot.lowered.loweredOutput != nil {
                lastAutomaticLoweredOutputUID = snapshot.lowered.lastAutomaticLoweredOutputUID
                loweredOutput = snapshot.lowered.loweredOutput
            }
            return
        }
        let refreshAgain = refresh.takeRepeatRequest()
        guard listenerInstalled else { return }
        defer { if refreshAgain { refreshApps() } }

        lastAutomaticLoweredOutputUID = snapshot.lowered.lastAutomaticLoweredOutputUID
        loweredOutput = snapshot.lowered.loweredOutput

        if (snapshot.defaultUID != currentOutputDeviceUID
            || snapshot.systemSoundUID != currentSystemSoundOutputDeviceUID),
           outputSwitchError != nil {
            outputSwitchError = nil
        }
        let audioEnvironmentChanged = currentOutputDeviceUID != nil
            && (snapshot.defaultUID != currentOutputDeviceUID || snapshot.outputDevices != outputDevices)
        if audioEnvironmentChanged {
            // Builds aimed at the previous audio environment can no longer be
            // installed; reconciliation below replaces the live engines one by
            // one, each new tap running before its predecessor stops.
            builds.invalidateAll()
            // A silent app can resume on the new default, so its correction
            // is read again now rather than whenever the pass next allows.
            var targets: [String: String] = [:]
            for app in snapshot.apps ?? [] {
                if let target = app.effectiveOutputDeviceUID { targets[app.id] = target }
            }
            for id in MixerRoutingSupport.enginesKeepingTheirOutput(
                engineOutputs: engines.mapValues(\.outputDeviceUID), targets: targets) {
                engines[id]?.refreshLevelCompensation(immediately: true)
            }
        }
        // Assigning a @Published property signals SwiftUI even when the value is
        // identical, and refreshes run on every CoreAudio notification — publish
        // only real changes or a chatty HAL re-renders the panel continuously.
        if currentOutputDeviceUID != snapshot.defaultUID {
            currentOutputDeviceUID = snapshot.defaultUID
        }
        if currentSystemSoundOutputDeviceUID != snapshot.systemSoundUID {
            currentSystemSoundOutputDeviceUID = snapshot.systemSoundUID
        }
        if snapshot.outputDevices != outputDevices {
            engineRecovery.outputsReturned(Set(snapshot.outputDevices.map(\.uid)).subtracting(outputDevices.map(\.uid)))
            outputDevices = snapshot.outputDevices
        }
        applyOutputControlSnapshot(device: snapshot.defaultDeviceID, nativeVolumeSteps: snapshot.volumeStepsNeedNativeKeys,
                                   volume: snapshot.systemOutputVolume, muted: snapshot.systemOutputMuted)
        updateSoftwareOutputs(playing: snapshot.softwareOutputsPlaying)

        guard let readApps = snapshot.apps else {
            if !apps.isEmpty {
                apps = []
            }
            return
        }

        pruneRunningListeners(keeping: Set(snapshot.processObjects))
        for object in snapshot.processObjects {
            // Audio starting/stopping can leave the process object list
            // unchanged — subscribe to its running-state properties.
            subscribeToRunningChanges(of: object)
        }

        // The pass resolved volumes from a copy captured when it was requested,
        // and a write made while it read the HAL is newer than that copy.
        let next = applyingCurrentVolumes(to: readApps)
        guard audioEnvironmentChanged || next != apps || next.contains(where: { app in
            engines[app.id].map {
                MixerRoutingSupport.engineRunsUnwatched(isPlaying: app.isPlaying, isWaiting: $0.io.isWaiting,
                                                        silence: $0.silence)
            } ?? false
        }) else { return }
        if apps != next {
            apps = next
        }
        reconcileEngines(with: next)
        clearPermissionIfNoActiveAdjustments()
    }

    private func applyOutputControlSnapshot(device: AudioObjectID?, nativeVolumeSteps: Bool,
                                            volume: Double?, muted: Bool?) {
        if coreAudioOutputVolume != volume || coreAudioOutputMuted != muted {
            cancelUnobservedNativeKeyRead()
        }
        if outputControlDeviceID != device {
            removeOutputControlListeners()
            outputControlDeviceID = device
        }
        subscribeToOutputControls(of: device)
        volumeStepsNeedNativeKeys = nativeVolumeSteps
        applyOutputControls(volume: volume, muted: muted)
    }

    /// Runs on `halQueue`. Every CoreAudio read of a refresh happens here and
    /// nothing outside the returned snapshot is touched.
    private static func readSnapshot(_ request: RefreshRequest) -> RefreshSnapshot {
        let defaultUID = defaultOutputDeviceUID(selector: kAudioHardwarePropertyDefaultOutputDevice)
        let systemSoundUID = defaultOutputDeviceUID(
            selector: kAudioHardwarePropertyDefaultSystemOutputDevice)
        let nextOutputDevices = outputDevices(defaultUID: defaultUID)
        let defaultDevice = nextOutputDevices.first { $0.uid == defaultUID }
        let availableUIDs = MixerRoutingSupport.routableOutputUIDs(
            nextOutputDevices.map(\.uid),
            airPlayConnected: AirPlayRouteManager.isSpeakerConnected)
        let lowered = loweringOutputVolumeIfHeadphonesDisconnected(
            state: request.lowered,
            previousDefaultUID: request.previousDefaultUID,
            previousOutputDevices: request.previousOutputDevices,
            nextDefaultUID: defaultUID,
            nextOutputDevices: nextOutputDevices,
            lowerOnDisconnect: request.lowerOnHeadphonesDisconnect,
            lowerToPercent: request.lowerToPercent)
        let systemOutputVolume = defaultDevice.flatMap { device in
            hasSettableOutputVolume(for: device.audioObjectID)
                ? outputVolume(for: device.audioObjectID).map(Double.init)
                : nil
        }
        let systemOutputMuted = defaultDevice.flatMap { outputMuted(for: $0.audioObjectID) }
        let nativeVolumeSteps = request.includeApps && volumeStepsNeedNativeKeys(for: defaultDevice?.audioObjectID)

        guard request.includeApps, isSupported else {
            return RefreshSnapshot(defaultUID: defaultUID,
                                   systemSoundUID: systemSoundUID,
                                   outputDevices: nextOutputDevices,
                                   defaultDeviceID: defaultDevice?.audioObjectID,
                                   systemOutputVolume: systemOutputVolume,
                                   systemOutputMuted: systemOutputMuted,
                                   volumeStepsNeedNativeKeys: nativeVolumeSteps,
                                   apps: nil,
                                   processObjects: [],
                                   lowered: lowered)
        }

        let saved = request.savedVolumes
        let savedOutputs = request.savedOutputs
        let showFinder = request.showFinder
        let followsUniversalOutput = request.universalOutputDeviceUID != nil
            && request.universalOutputDeviceUID == defaultUID
        let defaultDevices = followsUniversalOutput ? defaultDevice.map {
            MixerRoutingSupport.outputDevices(of: $0.audioObjectID,
                                               subDeviceUIDs: subDeviceUIDs(of:),
                                               deviceForUID: deviceID(forUID:))
        } ?? [] : Set<AudioObjectID>()
        let processObjects = audioProcessObjects()
        var next = processRows(for: processObjects, request: request,
                               availableUIDs: availableUIDs, defaultUID: defaultUID)
        if MixerRoutingSupport.needsPersistentFinderRow(
            showFinder: showFinder,
            hasFinderRow: next.contains { $0.id == MixerRoutingSupport.finderBundleIdentifier }
        ), let finder = NSRunningApplication.runningApplications(
            withBundleIdentifier: MixerRoutingSupport.finderBundleIdentifier
        ).first {
            let id = MixerRoutingSupport.finderBundleIdentifier
            next.append(MixerApp(id: id,
                                 persistenceID: id,
                                 ownerPid: finder.processIdentifier,
                                 name: finder.localizedName ?? "Finder",
                                 audioObjects: [],
                                 isPlaying: false,
                                 selectedOutputDeviceUID: savedOutputs[id],
                                 effectiveOutputDeviceUID: MixerRoutingSupport.effectiveDeviceUID(
                                    selectedUID: savedOutputs[id],
                                    availableUIDs: availableUIDs,
                                    defaultUID: defaultUID),
                                 outputDeviceUnavailable: MixerRoutingSupport.selectedDeviceUnavailable(
                                    selectedUID: savedOutputs[id],
                                    availableUIDs: availableUIDs),
                                 volume: saved[id] ?? 1))
        }
        next.sort {
            MixerRoutingSupport.displayOrderedBefore(name: $0.name, id: $0.id,
                                                     otherName: $1.name, otherID: $1.id)
        }
        next = coalescingAppsWithDuplicateIDs(next)
        next = applyingUniversalOutputRoute(to: next,
                                            requestedUID: request.universalOutputDeviceUID,
                                            defaultUID: defaultUID,
                                            defaultDevices: defaultDevices,
                                            previouslyRoutedObjects: request.previouslyRoutedObjects)

        return RefreshSnapshot(defaultUID: defaultUID,
                               systemSoundUID: systemSoundUID,
                               outputDevices: nextOutputDevices,
                               defaultDeviceID: defaultDevice?.audioObjectID,
                               systemOutputVolume: systemOutputVolume,
                               systemOutputMuted: systemOutputMuted,
                               volumeStepsNeedNativeKeys: nativeVolumeSteps,
                               apps: next,
                               processObjects: processObjects,
                               lowered: lowered,
                               softwareOutputsPlaying: softwareOutputsPlaying(request.softwareOutputs))
    }

    /// Costs nothing while no output is lowered.
    private static func softwareOutputsPlaying(_ uids: Set<String>) -> Set<String> {
        guard !uids.isEmpty, #available(macOS 14.4, *) else { return [] }
        SoftwareOutputClaims.shared.setProcessors(
            SystemWideAudioProcessors.processorObjects(in: allAudioProcessObjects()))
        return SoftwareOutputEngine.playing(on: uids)
    }

    private static func processRows(for processObjects: [AudioObjectID], request: RefreshRequest,
                                    availableUIDs: Set<String>, defaultUID: String?) -> [MixerApp] {
        var groups: [pid_t: [AudioObjectID]] = [:]
        var playing: Set<pid_t> = []
        var bypassed: Set<pid_t> = []
        var bundleHints: [pid_t: String] = [:]
        var unownedAudioObjects: [AudioObjectID] = []
        var unownedIsPlaying = false
        for object in processObjects {
            var pid: pid_t = -1
            guard Self.read(object, kAudioProcessPropertyPID, &pid), pid > 0, pid != request.ownPid else { continue }

            var running: UInt32 = 0
            _ = Self.read(object, kAudioProcessPropertyIsRunningOutput, &running)

            // Show every regular app that holds an audio connection, not only
            // the ones making sound this instant, so apps are adjustable before
            // they play and stay put between sounds.
            // Keyed by the owner's real pid: the app's own processIdentifier
            // is -1 for some apps and would merge them.
            guard let owner = ResponsibleProcess.regularAppOwnerPid(of: pid),
                  let app = NSRunningApplication(processIdentifier: owner) else {
                // A helper detached from a call app or pro audio host keeps
                // its app's protection. Opting a call app in covers that
                // app's own row, never this shared one.
                if MixerRoutingSupport.bypassesProcessTap(
                    bundleIdentifier: Self.processBundleIdentifier(of: object),
                    name: ResponsibleProcess.displayName(pid: pid, fallback: ""))
                    || MixerRoutingSupport.bypassesProcessTap(
                        bundleIdentifier: NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
                        name: "") { continue }
                unownedAudioObjects.append(object)
                if running != 0 { unownedIsPlaying = true }
                continue
            }
            let name = ResponsibleProcess.displayName(pid: owner, fallback: app.localizedName ?? "pid \(owner)")
            // Bypassed apps still get a row — hiding them read
            // as a bug — but they are never tapped: volume
            // pinned at unity, no saved routing, so appNeedsEngine is always
            // false for them.
            if MixerRoutingSupport.bypassesProcessTap(bundleIdentifier: app.bundleIdentifier,
                                                      name: name,
                                                      allowCallAppVolume: request.callAppVolumeEnabled.contains(
                                                        app.bundleIdentifier?.lowercased() ?? "")) {
                bypassed.insert(owner)
            }

            if running != 0 { playing.insert(owner) }

            groups[owner, default: []].append(object)
            if bundleHints[owner] == nil {
                // The audio object knows the bundle id of its own process,
                // which is the app itself whenever it plays its own sound.
                // For a helper that plays on an app's behalf the owner found
                // above is the app, and its bundle id is the one that counts.
                bundleHints[owner] = app.bundleIdentifier
                    ?? (pid == owner ? Self.processBundleIdentifier(of: object) : nil)
            }
        }

        var next: [MixerApp] = []
        for (owner, objects) in groups {
            let fallbackName = "pid \(owner)"
            let name = ResponsibleProcess.displayName(pid: owner, fallback: fallbackName)
            // The pid fallback is not a name to save under: pids recycle.
            let identity = MixerRoutingSupport.rowIdentity(bundleIdentifier: bundleHints[owner],
                                                           ownerPid: owner,
                                                           displayName: name == fallbackName ? nil : name)
            // Hidden means no row, and with no row the engine reconciliation
            // below tears its tap down too: an app taken off the list always
            // plays untouched, never silently attenuated.
            if MixerRoutingSupport.isHiddenFromMixer(persistenceID: identity.persistenceID,
                                                     hiddenIDs: request.hiddenRowIDs) { continue }
            let isBypassed = bypassed.contains(owner)
            let route = isBypassed ? nil : storedRoute(for: identity,
                                                       saved: request.savedOutputs,
                                                       session: request.sessionRoutes)
            next.append(MixerApp(id: identity.rowID,
                                 persistenceID: identity.persistenceID,
                                 ownerPid: owner,
                                 name: name,
                                 audioObjects: objects.sorted(),
                                 isPlaying: playing.contains(owner),
                                 isBypassed: isBypassed,
                                 supportsVolumeOverride: MixerRoutingSupport.needsScreenSharingProtection(
                                    bundleIdentifier: bundleHints[owner]),
                                 selectedOutputDeviceUID: route,
                                 effectiveOutputDeviceUID: isBypassed ? nil : MixerRoutingSupport.effectiveDeviceUID(
                                    selectedUID: route,
                                    availableUIDs: availableUIDs,
                                    defaultUID: defaultUID),
                                 outputDeviceUnavailable: isBypassed ? false : MixerRoutingSupport.selectedDeviceUnavailable(
                                    selectedUID: route,
                                    availableUIDs: availableUIDs),
                                 volume: isBypassed ? 1 : (storedVolume(for: identity,
                                                                       saved: request.savedVolumes,
                                                                       session: request.sessionVolumes) ?? 1)))
        }
        // System services hold silent connections all the time, so with nothing
        // saved this row is listed only while one of them plays. A saved volume
        // or route keeps it, and the tap behind it, through silence: a short
        // sound can end before a tap built once it is heard starts. The silent
        // clients are in the row for the same reason, so one that starts next
        // to another is covered already.
        let identity = MixerRoutingSupport.otherAudioRowIdentity
        let route = storedRoute(for: identity, saved: request.savedOutputs, session: request.sessionRoutes)
        let volume = storedVolume(for: identity, saved: request.savedVolumes, session: request.sessionVolumes)
        let isAdjusted = MixerRoutingSupport.rowMayBeTapped(savedVolume: volume, savedRouteUID: route,
                                                            defaultOutputDeviceUID: defaultUID)
        // Universal routing is resolved after discovery, when the output devices
        // are known. Give it the silent clients too so an established tap survives.
        let checksUniversalRoute = request.universalOutputDeviceUID != nil && request.universalOutputDeviceUID == defaultUID
        if !unownedAudioObjects.isEmpty, unownedIsPlaying || isAdjusted || checksUniversalRoute,
           !MixerRoutingSupport.isHiddenFromMixer(persistenceID: identity.persistenceID,
                                                  hiddenIDs: request.hiddenRowIDs) {
            next.append(MixerApp(id: identity.rowID,
                                 persistenceID: identity.persistenceID,
                                 ownerPid: 0,
                                 name: request.otherAudioName,
                                 audioObjects: Array(Set(unownedAudioObjects)).sorted(),
                                 isPlaying: unownedIsPlaying,
                                 isBypassed: false,
                                 supportsVolumeOverride: false,
                                 selectedOutputDeviceUID: route,
                                 effectiveOutputDeviceUID: MixerRoutingSupport.effectiveDeviceUID(
                                    selectedUID: route,
                                    availableUIDs: availableUIDs,
                                    defaultUID: defaultUID),
                                 outputDeviceUnavailable: MixerRoutingSupport.selectedDeviceUnavailable(
                                    selectedUID: route,
                                    availableUIDs: availableUIDs),
                                 volume: volume ?? 1))
        }
        return next
    }

    /// Runs in the HAL snapshot after rows with the same identity have been
    /// combined, so all of an app's audio objects share one routing decision.
    private static func applyingUniversalOutputRoute(to apps: [MixerApp],
                                                      requestedUID: String?,
                                                      defaultUID: String?,
                                                      defaultDevices: Set<AudioObjectID>,
                                                      previouslyRoutedObjects: [String: [AudioObjectID]]) -> [MixerApp] {
        apps.compactMap { current in
            var app = current
            app.universalOutputRouteUID = nil
            guard let requestedUID, requestedUID == defaultUID,
                  !app.isBypassed, app.selectedOutputDeviceUID == nil else { return app }
            let devices = app.audioObjects.reduce(into: Set<AudioObjectID>()) { devices, object in
                devices.formUnion(objectList(object, kAudioProcessPropertyDevices,
                                             scope: kAudioObjectPropertyScopeOutput))
            }
            if MixerRoutingSupport.requiresUniversalOutputRouting(
                requestedUID: requestedUID,
                defaultUID: defaultUID,
                selectedUID: app.selectedOutputDeviceUID,
                audioObjects: app.audioObjects,
                previouslyRoutedObjects: previouslyRoutedObjects[app.id],
                processDevices: devices,
                defaultDevices: defaultDevices) {
                app.universalOutputRouteUID = defaultUID
            } else if app.id == MixerRoutingSupport.otherAudioPersistenceID, !app.isPlaying,
                      MixerRoutingSupport.isUnity(app.volume) {
                // No individual route passed the guard above. Once these clients
                // follow the default again the idle shared row has no adjustment.
                return nil
            }
            return app
        }
    }

    private static func coalescingAppsWithDuplicateIDs(_ apps: [MixerApp]) -> [MixerApp] {
        var merged: [MixerApp] = []
        var indexesByID: [String: Int] = [:]

        for app in apps {
            guard let index = indexesByID[app.id] else {
                indexesByID[app.id] = merged.count
                merged.append(app)
                continue
            }

            let existing = merged[index]
            let audioObjects = Array(Set(existing.audioObjects).union(app.audioObjects)).sorted()
            merged[index] = MixerApp(id: existing.id,
                                     persistenceID: existing.persistenceID,
                                     ownerPid: existing.ownerPid,
                                     name: existing.name,
                                     audioObjects: audioObjects,
                                     isPlaying: existing.isPlaying || app.isPlaying,
                                     isBypassed: existing.isBypassed || app.isBypassed,
                                     supportsVolumeOverride: existing.supportsVolumeOverride || app.supportsVolumeOverride,
                                     universalOutputRouteUID: existing.universalOutputRouteUID ?? app.universalOutputRouteUID,
                                     selectedOutputDeviceUID: existing.selectedOutputDeviceUID,
                                     effectiveOutputDeviceUID: existing.effectiveOutputDeviceUID,
                                     outputDeviceUnavailable: existing.outputDeviceUnavailable,
                                     volume: existing.volume)
        }

        return merged
    }

    /// What the headphone disconnect protection has done to the system volume,
    /// so it can be undone. Main-thread state; a refresh pass gets a copy and
    /// hands the new value back.
    struct LoweredOutput {
        let uid: String
        let previousVolume: Float32
        let appliedVolume: Float32
        /// The lowering also turned the output's mute on (silence was chosen),
        /// so handing the speakers back turns it off again.
        var mutedByLowering = false
    }

    private struct LoweredOutputState {
        var lastAutomaticLoweredOutputUID: String?
        var loweredOutput: LoweredOutput?
    }

    /// Runs on `halQueue` as part of a refresh: reading and writing an output
    /// device's volume are HAL calls, and this fires exactly when the audio
    /// daemon is busiest (a device just went away).
    private static func loweringOutputVolumeIfHeadphonesDisconnected(
        state: LoweredOutputState,
        previousDefaultUID: String?,
        previousOutputDevices: [MixerOutputDevice],
        nextDefaultUID: String?,
        nextOutputDevices: [MixerOutputDevice],
        lowerOnDisconnect: Bool,
        lowerToPercent: Int) -> LoweredOutputState {
        var state = state
        if let nextDefaultUID,
           nextOutputDevices.first(where: { $0.uid == nextDefaultUID })?.isHeadphones == true {
            state.lastAutomaticLoweredOutputUID = nil
            // Headphones are back: the speakers get the volume they had before
            // the disconnect lowered them.
            state.loweredOutput = restoringLoweredOutputVolume(state.loweredOutput,
                                                               in: nextOutputDevices)
            return state
        }

        guard lowerOnDisconnect,
              let previousDefaultUID,
              let previousDefault = previousOutputDevices.first(where: { $0.uid == previousDefaultUID }),
              previousDefault.isHeadphones,
              !nextOutputDevices.contains(where: { $0.uid == previousDefaultUID && $0.isHeadphones }),
              let nextDefaultUID,
              let nextDefault = nextOutputDevices.first(where: { $0.uid == nextDefaultUID }),
              !nextDefault.isHeadphones,
              state.lastAutomaticLoweredOutputUID != nextDefaultUID else {
            return state
        }

        let volume = Float32(Double(lowerToPercent) / 100)
        let previousVolume = outputVolume(for: nextDefault.audioObjectID)
        if setOutputVolume(volume, for: nextDefault.audioObjectID) {
            state.lastAutomaticLoweredOutputUID = nextDefaultUID
            let muted = MixerRoutingSupport.shouldMuteOutputLoweredForDisconnect(
                lowerToPercent: lowerToPercent,
                currentlyMuted: outputMuted(for: nextDefault.audioObjectID))
                && setOutputMuted(true, for: nextDefault.audioObjectID)
            if let previousVolume, previousVolume > volume || muted {
                state.loweredOutput = LoweredOutput(uid: nextDefaultUID,
                                                    previousVolume: previousVolume,
                                                    appliedVolume: volume,
                                                    mutedByLowering: muted)
            }
        }
        return state
    }

    /// Puts back the volume this feature lowered, and the mute it set at zero,
    /// as long as the volume is still the value the app set: anything else
    /// means it was changed since, and that choice wins. Returns what is left
    /// to restore later.
    static func restoringLoweredOutputVolume(_ lowered: LoweredOutput?,
                                                     in devices: [MixerOutputDevice]) -> LoweredOutput? {
        guard let lowered else { return nil }
        guard let device = devices.first(where: { $0.uid == lowered.uid }) else {
            // The device is not around to restore right now; it may come back.
            return lowered
        }
        guard MixerRoutingSupport.shouldRestoreOutputVolume(
            appliedVolume: Double(lowered.appliedVolume),
            currentVolume: outputVolume(for: device.audioObjectID).map(Double.init)) else { return nil }
        _ = setOutputVolume(lowered.previousVolume, for: device.audioObjectID)
        // A mute switched off since then was someone's choice, and one this
        // feature did not set was never its to undo.
        if lowered.mutedByLowering, outputMuted(for: device.audioObjectID) == true {
            setOutputMuted(false, for: device.audioObjectID)
        }
        return nil
    }

    /// Teardown path only, and deliberately synchronous: `stopAll()` runs while
    /// the app is quitting, so anything the mixer still owes the system has to
    /// be handed back before the process goes away.
    func restoreLoweredOutputVolume() {
        loweredOutput = Self.restoringLoweredOutputVolume(loweredOutput, in: outputDevices)
    }

    /// Brings the running engines in line with the current app list: drops
    /// taps for apps that stopped playing, retargets taps whose process set
    /// changed (new helper spawned), and applies saved volumes to newcomers.
    ///
    /// A tap is never torn down to be rebuilt right after: the replacement is
    /// built first (applyRouting) and the old one stops once it is running.
    /// Rows that keep changing fold into a single trailing rebuild instead of
    /// one per notification.
    func reconcileEngines(with apps: [MixerApp]) {
        let apps = Self.coalescingAppsWithDuplicateIDs(apps)
        // Only while AirPlay is offered, so this never creates the manager.
        if AirPlayRouteManager.isListed {
            AirPlayRouteManager.shared.routedAudioChanged(active: apps.contains { app in
                MixerRoutingSupport.playsOnAirPlay(isPlaying: app.isPlaying,
                                                   effectiveOutputDeviceUID: app.effectiveOutputDeviceUID)
            })
        }
        var byId: [String: MixerApp] = [:]
        for app in apps {
            byId[app.id] = app
        }

        let now = CFAbsoluteTimeGetCurrent()
        var nextPassDelay: Double?

        for (id, engine) in Array(engines) {
            let app = byId[id]
            let hasAudioObjects = !(app?.audioObjects.isEmpty ?? true)

            // The row is gone or momentarily has no audio object: an app that
            // recreates its audio unit between clips does exactly this and is
            // back a few milliseconds later. Nothing is audible in between, so
            // the tap is kept for a short window instead of being destroyed
            // and rebuilt once per notification.
            guard hasAudioObjects, let app else {
                let lostAt = objectsLostAt[id]
                if let delay = MixerRoutingSupport.engineTeardownDelay(
                    hasAudioObjects: false,
                    lastChangeAt: lostAt,
                    now: now) {
                    if lostAt == nil { objectsLostAt[id] = now }
                    nextPassDelay = min(nextPassDelay ?? delay, delay)
                } else {
                    discardEngine(for: id)
                }
                continue
            }
            // The audio came back inside the window, so the next disappearance
            // starts its own wait rather than inheriting this one.
            objectsLostAt.removeValue(forKey: id)

            // A deliberately suspended callback is not a wedged engine.
            // Rebuild even when the process and output snapshots did not
            // change: sample rate and sample representation are not in them.
            if engine.requiresRebuild {
                engineRenderProgress.removeValue(forKey: id)
                engineChangeAt[id] = now
                applyRouting(for: app)
                continue
            }

            // Waking from sleep, or a device renegotiating right after, can
            // leave the aggregate wedged: its IO proc never runs again while
            // the tap keeps muting the app, and nothing else about the engine
            // looks wrong, so it used to be kept forever and the app stayed
            // silent until quit. A render count that stops
            // moving while the app is playing is conclusive: the engine goes
            // away at once, which unmutes the app even if the rebuild below
            // cannot land yet, and a fresh tap takes its place.
            switch MixerRoutingSupport.engineRenderVerdict(previous: engineRenderProgress[id],
                                                           cycles: engine.renderCycles,
                                                           isPlaying: app.isPlaying,
                                                           now: now) {
            case .note(let observation, let recheckAfter):
                if let previous = engineRenderProgress[id],
                   observation.cycles != previous.cycles {
                    engineRecovery.clear(id)
                }
                engineRenderProgress[id] = observation
                nextPassDelay = min(nextPassDelay ?? recheckAfter, recheckAfter)
            case .stalled(let recheckAfter):
                nextPassDelay = min(nextPassDelay ?? recheckAfter, recheckAfter)
            case .wedged where engine.isMuteOnly:
                // A tap nobody reads mutes nothing. An engine on the app's
                // output takes over, and this one goes once that is running.
                engineRenderProgress.removeValue(forKey: id)
                mutedThroughOutput.insert(id)
                applyRouting(for: app)
                continue
            case .wedged:
                engines.removeValue(forKey: id)?.stop()
                engineRenderProgress.removeValue(forKey: id)
                engineChangeAt[id] = now
                let configuration = MixerEngineRecovery.Configuration(
                    objects: engine.tappedObjects,
                    outputDeviceUID: engine.outputDeviceUID)
                let shouldRetry = engineRecovery.recordFailure(id, configuration: configuration)
                if shouldRetry {
                    applyRouting(for: app)
                }
                continue
            case nil:
                engineRenderProgress.removeValue(forKey: id)
            }

            if engine.isMuteOnly {
                // It has no output, so one that changes or goes away is
                // nothing to it.
                if wantsMuteOnly(app), engine.tappedObjects == app.audioObjects {
                    if let delay = restWhileSilent(engine, for: app, now: now) {
                        nextPassDelay = min(nextPassDelay ?? delay, delay)
                    }
                } else {
                    applyRouting(for: app)
                }
                continue
            }

            // Each move to another output is announced to the engine, and
            // this pass, which repeats while the app plays, catches one that
            // was not.
            engine.refreshLevelCompensation(immediately: false)

            let listedUIDs = outputDevices.map(\.uid)
            // An AirPlay engine whose clock output went away keeps its route
            // and objects, so that clock is checked on its own. Only that:
            // an engine on a default the list hides is otherwise left alone.
            let clockIsGone = engine.clockDeviceUID.map { !listedUIDs.contains($0) } == true
            let keepsAtUnity = keepsTapAtUnity(app, engine: engine)
            if keepsAtUnity, engine.gain != 1 { engine.gain = 1 }
            guard engine.tappedObjects != app.audioObjects
                || engine.outputDeviceUID != app.effectiveOutputDeviceUID
                || !(appNeedsEngine(app) || keepsAtUnity)
                || clockIsGone else {
                if wantsMuteOnly(app) {
                    // Waits its time, or hands over to a tap without output.
                    applyRouting(for: app)
                    continue
                }
                if let delay = restWhileSilent(engine, for: app, now: now) {
                    nextPassDelay = min(nextPassDelay ?? delay, delay)
                }
                continue
            }

            engineChangeAt[id] = now
            guard appNeedsEngine(app) || (keepsAtUnity && !clockIsGone) else {
                // No remaining volume or output adjustment needs a tap.
                discardEngine(for: id)
                continue
            }
            // An engine rendering to a device that is gone (headphones just
            // unplugged) can only mute the app, so it goes right away; every
            // other rebuild keeps its tap until the replacement is running.
            if !MixerRoutingSupport.engineOutputIsPresent(engine.outputDeviceUID,
                                                          clockUID: engine.clockDeviceUID,
                                                          listedUIDs: listedUIDs,
                                                          airPlayConnected: AirPlayRouteManager.isSpeakerConnected) {
                engines.removeValue(forKey: id)?.stop()
                engineRenderProgress.removeValue(forKey: id)
            }
            applyRouting(for: app)
        }

        for app in apps where engines[app.id] == nil {
            if wantsMuteOnly(app) || appNeedsEngine(app) {
                applyRouting(for: app)
            }
        }
        forgetEngineStateOfMissingRows(byId)
        if let delay = softwareOutputs?.check() { nextPassDelay = min(nextPassDelay ?? delay, delay) }
        if let nextPassDelay {
            scheduleEngineReconcile(after: nextPassDelay)
        }
    }

    /// Lets a kept engine stop running once its app has been silent for a
    /// while. Its tap stays, so the next sound starts it again by itself.
    /// Returns when to look again, nil once there is nothing left to time.
    func restWhileSilent(_ engine: any GainEngine, for app: MixerApp, now: Double) -> Double? {
        let verdict = MixerRoutingSupport.engineSilenceVerdict(previous: engine.silence,
                                                               sounds: engine.io.sounds,
                                                               isPlaying: app.isPlaying,
                                                               isWaiting: engine.io.isWaiting,
                                                               now: now)
        engine.silence = nil
        switch verdict {
        case .wait(let silence, let recheckAfter):
            engine.silence = silence
            return recheckAfter
        case .rest:
            rest(engine, for: app.id)
            return nil
        case .atRest, nil:
            return nil
        }
    }

    func rest(_ engine: any GainEngine, for id: String) {
        engine.rest { [weak self, weak engine] in
            DispatchQueue.main.async {
                // A device that would not start again leaves a tap that can
                // never play its app; a fresh one takes its place.
                guard let self, !self.stopped, let engine, self.engines[id] === engine else { return }
                self.replaceEngine(for: id)
            }
        }
    }

    func reconcileAudioConfigurationChanges() {
        guard listenerInstalled, !stopped else { return }
        reconcileEngines(with: apps)
    }

    /// One shared trailing pass for pending rebuilds, render checks and silent
    /// apps, at the earliest time any of them asked for. Playing engines keep
    /// checking their atomic counters; once every silent app's engine is
    /// waiting and no rebuild is pending, no further pass is scheduled.
    func scheduleEngineReconcile(after delay: Double) {
        let delay = max(delay, 0.01)
        let deadline = ProcessInfo.processInfo.systemUptime + delay
        guard reconcileSchedule.request(deadline) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.reconcileSchedule.fire(deadline) else { return }
            guard !self.stopped, self.listenerInstalled else { return }
            self.reconcileEngines(with: self.apps)
        }
    }

    /// Session state of rows that are gone. Volumes chosen for rows without a
    /// bundle id are deliberately kept: an app that recreates its audio unit
    /// drops off the list for a moment, and its slider must survive that.
    private func forgetEngineStateOfMissingRows(_ byId: [String: MixerApp]) {
        for id in engineChangeAt.keys where byId[id] == nil && engines[id] == nil {
            engineChangeAt.removeValue(forKey: id)
            configurationRepairs.removeValue(forKey: id)
            objectsLostAt.removeValue(forKey: id)
            engineRecovery.clear(id)
        }
        mutedThroughOutput.formIntersection(byId.keys)
    }
}
