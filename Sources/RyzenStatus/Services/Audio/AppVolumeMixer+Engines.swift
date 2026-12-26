// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Accelerate
import AppKit
import Darwin

/// The tap of each app: building it, replacing it, repairing it.
extension AppVolumeMixer {
    /// Main-thread only. Engine creation happens off-main (CoreAudio object
    /// setup takes tens of milliseconds) and lands back here exactly once.
    ///
    /// A tap mutes the app on the real output and replays it through the
    /// aggregate, so an engine that goes away for even a moment hands the app
    /// straight back to the speakers at full volume. Replacements are built
    /// first and the old engine is stopped only once the new one is running.
    func applyRouting(for app: MixerApp, keepingUnityTap: Bool = true) {
        guard !stopped else { return }
        guard !app.isBypassed else {
            discardEngine(for: app.id)
            return
        }
        let targetOutputDeviceUID = app.effectiveOutputDeviceUID
        let wantsMuteOnly = self.wantsMuteOnly(app)
        if !wantsMuteOnly { engines[app.id]?.mutedAt = nil }
        if wantsMuteOnly, let engine = engines[app.id], engine.tappedObjects == app.audioObjects {
            if engine.isMuteOnly {
                // Nothing being built for another volume is wanted any more.
                builds.invalidate(app.id)
                return
            }
            engine.gain = 0
            let now = CFAbsoluteTimeGetCurrent()
            let mutedAt = engine.mutedAt ?? now
            engine.mutedAt = mutedAt
            // A slider that only passes through 0, or a mute that is taken
            // back, finds its engine still there and is heard at once.
            if engine.outputDeviceUID == targetOutputDeviceUID, !engine.requiresRebuild,
               let delay = MixerRoutingSupport.muteOnlyDelay(mutedAt: mutedAt, now: now) {
                scheduleEngineReconcile(after: delay)
                return
            }
        }
        guard wantsMuteOnly || (targetOutputDeviceUID != nil && appNeedsEngine(app)) else {
            if keepingUnityTap, let engine = engines[app.id], keepsTapAtUnity(app, engine: engine) {
                engine.gain = 1
                return
            }
            // No volume or routing adjustment remains.
            discardEngine(for: app.id)
            clearPermissionIfNoActiveAdjustments()
            return
        }
        if !wantsMuteOnly, let engine = engines[app.id], !engine.isMuteOnly,
           engine.tappedObjects == app.audioObjects,
           engine.outputDeviceUID == targetOutputDeviceUID,
           !engine.requiresRebuild {
            engine.gain = MixerRoutingSupport.gain(forVolume: app.volume)
            engine.pan = Float(app.pan)
            return
        }
        if let delay = configurationRepairDelay(for: app.id) {
            scheduleEngineReconcile(after: delay)
            return
        }
        // A tap needs a volume, per-app output or universal output request.
        if !wantsMuteOnly {
            guard rowMayBeTapped(app) else {
                discardEngine(for: app.id)
                clearPermissionIfNoActiveAdjustments()
                return
            }
        }
        let configuration = MixerEngineRecovery.Configuration(
            objects: app.audioObjects,
            outputDeviceUID: targetOutputDeviceUID ?? "")
        guard wantsMuteOnly || engineRecovery.allowsBuild(app.id, configuration: configuration) else { return }
        guard #available(macOS 14.4, *), let token = builds.begin(app.id) else { return }

        if let targetOutputDeviceUID, MixerRoutingSupport.isAirPlaySentinel(targetOutputDeviceUID) {
            // Without a listed Mac output to clock it, the engine would count
            // as gone on every pass. A device list without one is a passing
            // state, and the next refresh builds again.
            guard let clockUID = clockDeviceUIDForAirPlayTap() else {
                builds.finish(app.id, token: token)
                return
            }
            buildQueue.async { [weak self] in
                // No renderer, no stream: the app stays on its current path
                // instead of being tapped into silence, and this is not a
                // missing permission, so the permission hint stays hidden.
                guard AirPlayRouteManager.shared.prepareToStream() else {
                    DispatchQueue.main.async {
                        self?.finishUnavailableAirPlayBuild(for: app.id, token: token)
                    }
                    return
                }
                let engine = AirPlayGainEngine(appID: app.id,
                                               objects: app.audioObjects,
                                               gain: MixerRoutingSupport.gain(forVolume: app.volume),
                                               clockDeviceUID: clockUID)
                if engine == nil {
                    AirPlayRouteManager.shared.stopIfIdle()
                }
                DispatchQueue.main.async {
                    guard let self else {
                        engine?.stop()
                        return
                    }
                    self.install(engine, for: app.id, token: token)
                }
            }
            return
        }

        buildQueue.async { [weak self] in
            let engine = TapGainEngine(objects: app.audioObjects,
                                       gain: MixerRoutingSupport.gain(forVolume: app.volume),
                                       outputDeviceUID: targetOutputDeviceUID ?? "",
                                       muteOnly: wantsMuteOnly)
            // Before the first block is heard, not once the build has landed.
            engine?.pan = Float(app.pan)
            DispatchQueue.main.async {
                guard let self else {
                    engine?.stop()
                    return
                }
                self.install(engine, for: app.id, token: token, muteOnly: wantsMuteOnly)
            }
        }
    }

    /// Whether a row at volume 0 is kept silent by a tap that plays nowhere,
    /// so the output it would play to can rest.
    func wantsMuteOnly(_ app: MixerApp) -> Bool {
        !mutedThroughOutput.contains(app.id) && MixerRoutingSupport.muteOnlyEligible(
            volume: app.volume, isBypassed: app.isBypassed,
            hasAudioObjects: !app.audioObjects.isEmpty,
            targetOutputDeviceUID: app.effectiveOutputDeviceUID)
    }

    /// An AirPlay build that could not get a renderer ends here, not in
    /// `install`: whatever already plays the app keeps playing it, and the
    /// permission hint (which `install` shows for a failed tap) stays hidden.
    private func finishUnavailableAirPlayBuild(for id: String, token: Int) {
        builds.finish(id, token: token)
        if engines[id]?.isMuteOnly == true, apps.contains(where: { $0.id == id && $0.volume > 0 }) {
            discardEngine(for: id)
        }
        // Shown as unavailable from now on, and not retried on every pass.
        AirPlayRouteManager.shared.reportStreamingFailure()
    }

    /// A listed Mac output, the current one when it is listed: an engine
    /// counts as gone once its clock is no longer listed.
    private func clockDeviceUIDForAirPlayTap() -> String? {
        let hardware = outputDevices.map(\.uid).filter { !MixerRoutingSupport.isAirPlaySentinel($0) }
        if let current = currentOutputDeviceUID, hardware.contains(current) { return current }
        return hardware.first
    }

    /// Lands one finished build on the main thread.
    func install(_ engine: (any GainEngine)?, for id: String, token: Int, muteOnly: Bool = false) {
        let isCurrentBuild = builds.isCurrent(id, token: token)
        builds.finish(id, token: token)
        // A build that started before the mixer moved on (feature switched
        // off, output device changed, a newer build for the same row) would
        // add a second live tap to the app and render its sound twice.
        guard isCurrentBuild, !stopped else {
            engine?.stop()
            return
        }
        guard let engine else {
            if muteOnly {
                // Muted the long way instead: an engine on its output, at 0.
                mutedThroughOutput.insert(id)
                if let app = apps.first(where: { $0.id == id }) { applyRouting(for: app) }
                return
            }
            // Raised from 0 with no engine to play it: silence is no longer
            // what was asked for.
            if engines[id]?.isMuteOnly == true { discardEngine(for: id) }
            if retryInvalidatedEngine(for: id) { return }
            // The tap could not be created: keeping the engine that is already
            // running beats leaving the app with none, unless it renders to a
            // device that is gone, in which case it can only mute the app.
            if let running = engines[id],
               !MixerRoutingSupport.engineOutputIsPresent(running.outputDeviceUID,
                                                          clockUID: running.clockDeviceUID,
                                                          listedUIDs: outputDevices.map(\.uid),
                                                          airPlayConnected: AirPlayRouteManager.isSpeakerConnected) {
                discardEngine(for: id)
            }
            // A row that still has a tap running is plainly not being refused
            // for lack of consent, so the permission hint stays out of it.
            if engines[id] == nil, !needsPermission {
                needsPermission = true
            }
            // The engine kept in its place skipped the read on the change
            // that called for this build, so its app's level is read now.
            engines[id]?.refreshLevelCompensation(immediately: true)
            return
        }
        if needsPermission {
            needsPermission = false
            mutedThroughOutput.removeAll()
        }
        // The slider may have moved (or returned to 100%) while the engine was
        // being built, or the app's audio objects may have changed. Honor the
        // latest state, never an old tap target.
        guard let latestApp = apps.first(where: { $0.id == id }) else {
            engine.stop()
            return
        }
        guard latestApp.audioObjects == engine.tappedObjects,
              MixerRoutingSupport.acceptsEngine(isMuteOnly: engine.isMuteOnly,
                                                wantsMuteOnly: wantsMuteOnly(latestApp),
                                                replacesMuteOnly: engines[id]?.isMuteOnly == true),
              engine.isMuteOnly || (latestApp.effectiveOutputDeviceUID == engine.outputDeviceUID
                                    && appNeedsEngine(latestApp)) else {
            engine.stop()
            applyRouting(for: latestApp)
            return
        }
        engine.gain = MixerRoutingSupport.gain(forVolume: latestApp.volume)
        engine.pan = Float(latestApp.pan)
        configurationRepairs.removeValue(forKey: id)
        let previous = engines.updateValue(engine, forKey: id)
        engineChangeAt[id] = CFAbsoluteTimeGetCurrent()
        // The fresh engine starts its render count over.
        engineRenderProgress.removeValue(forKey: id)
        previous?.stop()
        MixerEffects.shared.engineInstalled(for: latestApp, inserts: engine.inserts,
                                            sampleRate: engine.renderSampleRate)
        // A tap mutes immediately. Arm the render check here instead of
        // waiting for another HAL event, or a dead first aggregate can leave
        // the app silent until the mixer quits.
        reconcileEngines(with: apps)
    }

    /// Stops and forgets a row's engine when its adjustment no longer applies
    /// or the row went away, never for a rebuild.
    func discardEngine(for id: String) {
        engines.removeValue(forKey: id)?.stop()
        configurationRepairs.removeValue(forKey: id)
        engineChangeAt.removeValue(forKey: id)
        objectsLostAt.removeValue(forKey: id)
        engineRenderProgress.removeValue(forKey: id)
        engineRecovery.clear(id)
    }

    /// A format change can briefly refuse a replacement while the device
    /// renegotiates. Unmute the original audio and retry once after it settles;
    /// a second failure stays untapped, without suggesting a permission issue.
    private func retryInvalidatedEngine(for id: String) -> Bool {
        guard configurationRepairs[id] != nil || engines[id]?.requiresRebuild == true else { return false }
        replaceEngine(for: id)
        return true
    }

    /// Hands the app its own sound back, and builds it one more engine once the
    /// device has had a moment.
    func replaceEngine(for id: String) {
        engines.removeValue(forKey: id)?.stop()
        engineRenderProgress.removeValue(forKey: id)
        guard let app = apps.first(where: { $0.id == id }), appNeedsEngine(app),
              let outputDeviceUID = app.effectiveOutputDeviceUID else {
            configurationRepairs.removeValue(forKey: id)
            return
        }
        let configuration = MixerEngineRecovery.Configuration(objects: app.audioObjects,
                                                              outputDeviceUID: outputDeviceUID)
        if engineRecovery.recordFailure(id, configuration: configuration) {
            configurationRepairs[id] = CFAbsoluteTimeGetCurrent() + 0.5
            scheduleEngineReconcile(after: 0.5)
        } else {
            configurationRepairs.removeValue(forKey: id)
        }
    }

    /// An unrelated HAL event or an already queued reconcile must not spend
    /// the retry while the device is still inside its settling interval.
    private func configurationRepairDelay(for id: String, now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) -> Double? {
        guard let deadline = configurationRepairs[id], deadline > now else { return nil }
        return deadline - now
    }

    private func rowMayBeTapped(_ app: MixerApp) -> Bool {
        guard !app.isBypassed else { return false }
        if app.pan != 0 || app.hasEffects { return true }
        return MixerRoutingSupport.rowMayBeTapped(
            savedVolume: storedVolume(for: app.identity, saved: savedVolumes()),
            savedRouteUID: storedRoute(for: app.identity, saved: savedOutputDeviceUIDs()),
            defaultOutputDeviceUID: app.effectiveOutputDeviceUID,
            universalOutputRouteUID: app.universalOutputRouteUID)
    }

    /// A playing app's tap survives its slider passing through 100%; see
    /// `MixerRoutingSupport.keepsTapAtUnity`.
    func keepsTapAtUnity(_ app: MixerApp, engine: any GainEngine) -> Bool {
        guard !app.isBypassed, !app.audioObjects.isEmpty,
              let target = app.effectiveOutputDeviceUID else { return false }
        return MixerRoutingSupport.keepsTapAtUnity(
            volume: app.volume,
            isPlaying: app.isPlaying,
            hasHeardSound: engine.hasHeardSound,
            engineMatchesRoute: engine.capturesOnlyTargetOutput
                && engine.tappedObjects == app.audioObjects
                && engine.outputDeviceUID == target
                && !engine.requiresRebuild)
    }

    func appNeedsEngine(_ app: MixerApp) -> Bool {
        guard !app.isBypassed else { return false }
        // A universal route and its effective output come from one snapshot.
        // The picker may already show the next successful choice, but that
        // must not dismantle this route before its replacement is ready.
        // A pan or effects are adjustments like a volume: only an engine can play them.
        if app.pan != 0 || app.hasEffects, !app.audioObjects.isEmpty,
           app.effectiveOutputDeviceUID != nil { return true }
        return MixerRoutingSupport.requiresEngine(hasAudioObjects: !app.audioObjects.isEmpty,
                                           volume: app.volume,
                                           selectedOutputDeviceUID: app.selectedOutputDeviceUID,
                                           targetOutputDeviceUID: app.effectiveOutputDeviceUID,
                                           defaultOutputDeviceUID: app.effectiveOutputDeviceUID,
                                           universalOutputRouteUID: app.universalOutputRouteUID)
    }

    func applyOutputRoute(to app: inout MixerApp,
                                  savedOutputs: [String: String],
                                  availableUIDs: Set<String>,
                                  defaultUID: String?) {
        let selectedUID = storedRoute(for: app.identity, saved: savedOutputs)
        app.selectedOutputDeviceUID = selectedUID
        app.effectiveOutputDeviceUID = MixerRoutingSupport.effectiveDeviceUID(
            selectedUID: selectedUID,
            availableUIDs: availableUIDs,
            defaultUID: defaultUID)
        app.outputDeviceUnavailable = MixerRoutingSupport.selectedDeviceUnavailable(
            selectedUID: selectedUID,
            availableUIDs: availableUIDs)
    }
}
