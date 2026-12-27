// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import CoreAudio
import IOKit.graphics
import ObjectiveC.runtime

/// The monitor's speakers, and which monitor the sound leaves through.
extension BrightnessService {
    /// Whether the speakers built into monitors are wanted at all. Read on the
    /// work queue during a scan, so it stays a plain defaults lookup.
    var wantsMonitorVolume: Bool {
        UserDefaults.standard.bool(forKey: DefaultsKey.displayVolumeEnabled)
    }

    /// Whether the volume keys may reach a monitor's speakers. The volume tap
    /// asks this to decide whether it listens at all.
    var wantsMonitorVolumeKeys: Bool {
        running && wantsMonitorVolume
            && UserDefaults.standard.bool(forKey: DefaultsKey.displayVolumeKeysEnabled)
    }

    var monitorVolumeKeySettings: MonitorVolumeKeySettings { MonitorVolumeKeySettings(in: .standard) }

    func requestSpeakers(_ change: BrightnessSupport.SpeakerChange,
                         target: BrightnessSupport.SpeakerTarget, requiresKeys: Bool = false,
                         sliderFeedback: SpeakerSliderFeedback.Request? = nil,
                         completion: @escaping (Bool) -> Void = { _ in }) {
        guard acceptsSpeakerTarget(target, requiresKeys: requiresKeys) else { completion(false); return }
        switch change {
        case .set(_, .some), .toggleMute:
            guard displays.first(where: { $0.id == target.displayID })?.audio?.canToggleMute == true else {
                completion(false)
                return
            }
        default: break
        }
        // A newer absolute setting also cancels the unmute of an older write
        // that is already waiting for its readback.
        let revision: UInt64? = stateLock.withLock {
            if let sliderFeedback, let previous = speakerSliderIntents[target.path],
               sliderFeedback.previous === previous {
                sliderFeedback.writes = previous.writes
            }
            speakerSliderIntents[target.path] = sliderFeedback
            switch change {
            case .set(.some, nil):
                speakerLevelRevisions[target.path, default: 0] &+= 1
            case .step:
                break
            default:
                return nil
            }
            return speakerLevelRevisions[target.path, default: 0]
        }
        var next = change
        var superseded: PendingAudio?
        if let previous = pendingAudio.last, previous.target == target,
           previous.requiresKeys == requiresKeys, let combined = change.replacing(previous.change) {
            superseded = pendingAudio.removeLast()
            next = combined
        }
        pendingAudio.append(PendingAudio(target: target, change: next, requiresKeys: requiresKeys,
                                         levelRevision: revision, sliderFeedback: sliderFeedback, completion: completion))
        superseded?.completion(false)
        drainPendingAudio()
    }

    func acceptsSpeakerTarget(_ target: BrightnessSupport.SpeakerTarget, requiresKeys: Bool) -> Bool {
        guard running, !displayPowerIsSuspended, wantsMonitorVolume,
              !requiresKeys || wantsMonitorVolumeKeys,
              stateLock.withLock({ audioLifetime == target.connectionGeneration }),
              displays.contains(where: { $0.id == target.displayID && $0.isActive && $0.audio?.target.path == target.path })
        else { return false }
        return target.deviceID == nil || monitorSpeakerOutput()?.target == target
    }

    /// A confirmed drag can still be held when the monitor disconnects or another control moves it.
    func confirmSliderWrite(_ request: SpeakerSliderFeedback.Request, target: BrightnessSupport.SpeakerTarget,
                                    requiresKeys: Bool, confirmation: SpeakerSliderFeedback.Confirmation) {
        request.confirmed { [weak self] in
            guard let self, let output = request.output, PreciseVolumeRollerService.volumeFeedbackEnabled else { return }
            self.confirmOutputUID(output.uid, for: output.id, requiresDefault: false) { uid in
                let id = target.displayID
                guard let uid, request.isCurrent, self.acceptsSpeakerTarget(target, requiresKeys: requiresKeys),
                      let route = self.stateLock.withLock({
                          self.speakerSliderIntents[target.path] === request ? self.audioRoutes[id] : nil
                      }), route.path == target.path,
                      confirmation.endpoint.matches(route.sliderEndpoint, confirmedOwnWrite: confirmation.wrote),
                      Self.restorationDisplayFingerprint(id) == route.fingerprint,
                      CGDisplayIsActive(id) != 0, CGDisplayIsAsleep(id) == 0 else { return }
                if let entryID = route.sliderEndpoint.registryEntryID ?? confirmation.endpoint.registryEntryID,
                   !Self.speakerEndpointIsConnected(entryID) { return }
                PreciseVolumeRollerService.playVolumeFeedback(on: uid)
            }
        }
    }

    /// Called under stateLock. Only turning the controls off can leave an
    /// accepted unmute to verify. A physical invalidation or an explicit stop revokes it.
    func invalidateSpeakerRoutes(disablingControls: Bool = false) {
        if disablingControls && audioRoutes.isEmpty { return }
        disabledSpeakerLifetime = disablingControls ? audioLifetime : nil
        audioLifetime &+= 1
        audioRoutes.removeAll()
        speakerSliderIntents.removeAll()
    }

    func suspendSpeakerRoutes() {
        stateLock.withLock { invalidateSpeakerRoutes() }
        cancelPendingAudio()
        AppVolumeMixer.shared.refreshMonitorOutput()
    }

    func cancelPendingAudio() {
        let cancelled = pendingAudio
        pendingAudio.removeAll()
        for change in cancelled { change.completion(false) }
    }

    private func drainPendingAudio() {
        guard !audioWriteInFlight, !pendingAudio.isEmpty else { return }
        let pending = pendingAudio.removeFirst()
        audioWriteInFlight = true
        workQueue.async {
            let result = self.writeSpeakers(pending)
            DispatchQueue.main.async {
                let current = self.isCurrentSpeakerChange(pending)
                    && self.acceptsSpeakerTarget(pending.target, requiresKeys: pending.requiresKeys)
                if current, let index = self.displays.firstIndex(where: { $0.id == pending.target.displayID }) {
                    if self.displays[index].audio != result?.audio { self.displays[index].audio = result?.audio }
                    if result == nil { self.refresh(force: true) }
                }
                if current, let confirmation = result?.sliderConfirmation, let feedback = pending.sliderFeedback {
                    self.confirmSliderWrite(feedback, target: pending.target, requiresKeys: pending.requiresKeys,
                                            confirmation: confirmation)
                }
                pending.completion(current && result?.accepted == true)
                self.audioWriteInFlight = false
                self.drainPendingAudio()
            }
        }
    }

    func isCurrentSpeakerChange(_ pending: PendingAudio) -> Bool {
        let target = pending.target
        return stateLock.withLock {
            audioLifetime == target.connectionGeneration && audioRoutes[target.displayID]?.path == target.path
                && (target.deviceID == nil || target.outputGeneration == audioOutputGeneration)
                && (pending.levelRevision == nil || pending.levelRevision == speakerLevelRevisions[target.path, default: 0])
        }
    }

    /// Capture the physical service for the whole transaction. A route
    /// change while the paced read/write is waiting must not transfer it.
    func writeSpeakers(_ pending: PendingAudio)
        -> (audio: BrightnessDisplay.Audio, accepted: Bool, sliderConfirmation: SpeakerSliderFeedback.Confirmation?)? {
        let target = pending.target
        let id = target.displayID
        guard let route = stateLock.withLock({ audioRoutes[id] }), route.path == target.path else { return nil }
        let sliderWrites = pending.sliderFeedback?.writes
        var wrote = false
        var volumeMaximum: UInt16 = 0
        var sentUnmute = false
        let knownZeroUnmute = confirmsZeroUnmute(path: target.path, registryEntryID: route.registryEntryID,
                                                 chip: route.chipAddress)
        let knownIgnoredMute = ignoresNativeMute(path: target.path, registryEntryID: route.registryEntryID,
                                                 chip: route.chipAddress)
        let knownWorkingMute = observesNativeUnmute(path: target.path, registryEntryID: route.registryEntryID,
                                                    chip: route.chipAddress)
        let hasNativeMute = route.hasNativeMute && !knownIgnoredMute
        var nativeMuteIgnored = false
        func endpointIsConnected() -> Bool { Self.speakerEndpointIsConnected(route.registryEntryID) }
        func originalMonitorIsConnected() -> Bool {
            let identifiedScalar = BrightnessSupport.usesScalarMute(mccsVersion: route.muteVersion)
                && (route.registryEntryID ?? 0) != 0
            if (sentUnmute || knownZeroUnmute || identifiedScalar) && !endpointIsConnected() { return false }
            let connected = stateLock.withLock {
                guard let live = audioRoutes[id] else {
                    return sentUnmute && disabledSpeakerLifetime == target.connectionGeneration
                }
                return audioLifetime == target.connectionGeneration && live.path == route.path
                    && live.fingerprint == route.fingerprint && live.service === route.service
                    && live.registryEntryID == route.registryEntryID && live.chipAddress == route.chipAddress
            }
            return connected && Self.restorationDisplayFingerprint(id) == route.fingerprint
                && CGDisplayIsActive(id) != 0 && CGDisplayIsAsleep(id) == 0
        }
        func current() -> Bool {
            guard wantsMonitorVolume,
                  !pending.requiresKeys || UserDefaults.standard.bool(forKey: DefaultsKey.displayVolumeKeysEnabled),
                  isCurrentSpeakerChange(pending), originalMonitorIsConnected() else { return false }
            guard let device = target.deviceID else { return true }
            guard let output = Self.defaultOutputDevice(), output.id == device,
                  let name = output.monitorName else { return false }
            return stateLock.withLock {
                BrightnessSupport.displayForAudioOutput(deviceName: name, candidates: audioDisplayNames) == id
            }
        }
        guard current() else { return nil }
        if route.blind, let blind = writeBlindMute(pending, route: route, current: current) { return blind }
        sliderWrites?.begin(on: route.sliderEndpoint)
        var needsUnmute = pendingSpeakerUnmutes[target.path] == target.connectionGeneration
        var confirmedZeroUnmute = knownZeroUnmute
        let keySettings = pending.requiresKeys ? monitorVolumeKeySettings : MonitorVolumeKeySettings()
        func unmuteCeiling(_ maximum: UInt16) -> UInt16 {
            let original = keySettings.ceiling(for: maximum)
            guard pending.requiresKeys else { return original }
            return min(original, monitorVolumeKeySettings.ceiling(for: maximum))
        }
        let result = BrightnessSupport.applySpeakerChange(pending.change, hasNativeMute: hasNativeMute,
            unmutesLeavingZero: route.unmutesLeavingZero, muteVersion: route.muteVersion,
            hasEndpointID: (route.registryEntryID ?? 0) != 0,
            keySettings: keySettings, unmuteCeiling: unmuteCeiling,
            canVerifyUnmute: endpointIsConnected, needsUnmute: &needsUnmute,
            confirmedZeroUnmute: &confirmedZeroUnmute,
            onIgnoredNativeMute: knownWorkingMute ? nil : { nativeMuteIgnored = true }, read: { code in
                guard sentUnmute || current() else { return nil }
                if route.blind { return code == BrightnessSupport.audioVolumeCode ? self.blindReading(route.path) : nil }
                let reply = self.ddcProbe(code, for: id, service: route.service, chip: route.chipAddress,
                                          whileCurrent: originalMonitorIsConnected)
                guard case let .replied(value, maximum) = reply else { return nil }
                if code == BrightnessSupport.audioVolumeCode { volumeMaximum = maximum }
                return (value, maximum)
            }, write: { code, value in
                let unmutes = code == BrightnessSupport.audioMuteCode && value == BrightnessSupport.audioUnmutedValue
                let mutes = code == BrightnessSupport.audioMuteCode && value == BrightnessSupport.audioMutedValue
                let canLatchAtZero = code == BrightnessSupport.audioVolumeCode && value == 0
                    && (hasNativeMute || route.unmutesLeavingZero)
                let recoversVolume = sentUnmute && code == BrightnessSupport.audioVolumeCode
                var sentValue = value
                func packetAtSend() -> [UInt8]? {
                    // DDC pacing and endpoint validation can outlast a change to the key ceiling.
                    if recoversVolume {
                        sentValue = min(value, unmuteCeiling(volumeMaximum))
                        guard sentValue > 0 else { return nil }
                    }
                    return BrightnessSupport.writePacket(code: code, value: sentValue)
                }
                let accepted = self.ddcSend(to: id, service: route.service, chip: route.chipAddress,
                                            packet: packetAtSend(), acceptPartialWrite: unmutes || sliderWrites != nil,
                                            once: recoversVolume) {
                    // Once the monitor has accepted unmute, finish protecting that
                    // connection even if the keys now belong to another output.
                    if sentUnmute && (mutes || recoversVolume) {
                        return originalMonitorIsConnected()
                    }
                    // Both directions need a verifiable endpoint. A zero volume
                    // write can also latch mute until a separate unmute command.
                    if (mutes || unmutes || canLatchAtZero) && !endpointIsConnected() { return false }
                    return current() && (!pending.requiresKeys || mutes || self.monitorVolumeKeySettings == keySettings)
                }
                guard accepted else { return nil }
                wrote = true
                if code == BrightnessSupport.audioVolumeCode {
                    sliderWrites?.volume = BrightnessSupport.SpeakerLevel((sentValue, volumeMaximum))
                    if route.blind { self.rememberBlindLevel(sentValue, path: route.path) }
                } else if code == BrightnessSupport.audioMuteCode {
                    sliderWrites?.muted = mutes
                }
                if unmutes { sentUnmute = true }
                return sentValue
            })
        pendingSpeakerUnmutes[target.path] = needsUnmute ? target.connectionGeneration : nil
        if !knownZeroUnmute, confirmedZeroUnmute, let entryID = route.registryEntryID, entryID != 0 {
            confirmedZeroUnmutes[target.path] = (entryID, route.chipAddress)
        }
        if !knownIgnoredMute, nativeMuteIgnored, let entryID = route.registryEntryID, entryID != 0 {
            ignoredNativeMutes[target.path] = (entryID, route.chipAddress)
            rememberPath(target.path, key: DefaultsKey.displayAudioIgnoredMutePaths, remembered: true)
        }
        if hasNativeMute, !nativeMuteIgnored, !knownWorkingMute, result?.muted == false,
           let entryID = route.registryEntryID, entryID != 0 {
            observedNativeUnmutes[target.path] = (entryID, route.chipAddress)
        }
        // Only a newer slider request can finish confirming an interrupted write.
        // A failed transaction or its safety mute cannot authorize a later click.
        if let sliderWrites, result?.accepted != true, sentUnmute || isCurrentSpeakerChange(pending) {
            sliderWrites.volume = nil
            sliderWrites.muted = nil
        }
        guard let result, current() else { return nil }
        let panel = BrightnessSupport.SpeakerTarget(displayID: id, path: target.path,
                                                   connectionGeneration: target.connectionGeneration)
        let confirmed = sliderWrites?.volume == result.level
            || (sliderWrites?.muted != nil && sliderWrites?.muted == result.muted)
        return (BrightnessDisplay.Audio(target: panel, volume: result.level.volume, muted: result.muted,
                                        canToggleMute: result.muted != nil && endpointIsConnected()), result.accepted,
                confirmed ? (route.sliderEndpoint, wrote) : nil)
    }

    func rescanForUnclaimedVolumeKey() {
        guard wantsMonitorVolumeKeys, !displayPowerIsSuspended else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard BrightnessSupport.rescansForVolumeKey(
            hasTarget: monitorSpeakerOutput() != nil, displayOwnsOutput: selectedAudioOutput?.monitorName != nil,
            now: now, lastRescan: lastVolumeKeyRescan) else { return }
        lastVolumeKeyRescan = now
        workQueue.async { [weak self] in self?.recheckedWriteOnlyPaths = [] }
        refresh(force: true)
    }

    /// Sample once at the start of a panel edit. The default can change before
    /// its notification arrives or before a queued read gets to run.
    var sliderFeedbackOutput: SpeakerSliderFeedback.Output? {
        guard let device = AppVolumeMixer.defaultOutputDeviceID(),
              let uid = AppVolumeMixer.outputDeviceUID(for: device), !uid.isEmpty else { return nil }
        return (device, uid)
    }

    /// Main-thread snapshot used to route volume keys without querying HAL.
    func monitorSpeakerOutput() -> BrightnessSupport.MonitorSpeakerOutput? {
        guard running, !displayPowerIsSuspended, wantsMonitorVolume,
              let output = selectedAudioOutput, let name = output.monitorName else { return nil }
        guard let id = stateLock.withLock({ BrightnessSupport.displayForAudioOutput(
            deviceName: name, candidates: audioDisplayNames) }),
              var audio = displays.first(where: { $0.id == id && $0.isActive })?.audio else { return nil }
        audio.target.deviceID = output.id
        audio.target.outputGeneration = audioOutputGeneration
        return audio
    }

    /// The fields of a display that decide where the volume keys go and what
    /// the monitor's levels read. Brightness is left out on purpose, so a
    /// brightness drag does not ask CoreAudio again.
    struct SpeakerRoute: Equatable {
        let id: CGDirectDisplayID
        let name: String
        let isActive: Bool
        let audio: BrightnessDisplay.Audio?

        init(_ display: BrightnessDisplay) {
            id = display.id
            name = display.name
            isActive = display.isActive
            audio = display.audio
        }
    }

    /// Watches which device the Mac plays through, so the volume keys know
    /// whether they are aimed at a monitor before one is pressed.
    func installAudioOutputObserver() {
        guard audioOutputListener == nil else { return }
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.readSelectedAudioOutput() }
        var address = Self.defaultOutputAddress
        guard AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address,
                                                  DispatchQueue.main, listener) == noErr else { return }
        audioOutputListener = listener
        readSelectedAudioOutput()
    }

    func removeAudioOutputObserver() {
        guard let listener = audioOutputListener else { return }
        var address = Self.defaultOutputAddress
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address,
                                               DispatchQueue.main, listener)
        audioOutputListener = nil
        invalidateSelectedAudioOutput()
    }

    private func invalidateSelectedAudioOutput() {
        stateLock.withLock { audioOutputGeneration &+= 1 }
        selectedAudioOutput = nil
        AppVolumeMixer.shared.refreshMonitorOutput()
    }

    func readSelectedAudioOutput() {
        guard audioOutputListener != nil else { return }
        invalidateSelectedAudioOutput()
        let generation = audioOutputGeneration
        audioOutputQueue.async {
            let selected = Self.defaultOutputDevice().map { output in
                (id: output.id, monitorName: output.monitorName, uid: AppVolumeMixer.outputDeviceUID(for: output.id))
            }
            DispatchQueue.main.async {
                guard self.audioOutputListener != nil, self.audioOutputGeneration == generation else { return }
                self.selectedAudioOutput = selected
                AppVolumeMixer.shared.refreshMonitorOutput()
            }
        }
    }

    /// A key release can precede the default-output notification on the main queue.
    func confirmDefaultOutputUID(for device: AudioObjectID, completion: @escaping (String?) -> Void) {
        guard let selected = selectedAudioOutput, selected.monitorName != nil, selected.id == device,
              let expectedUID = selected.uid, !expectedUID.isEmpty else { completion(nil); return }
        confirmOutputUID(expectedUID, for: device, requiresDefault: true, completion: completion)
    }

    /// Keys follow the default. A panel drag keeps its original playback device while it is available.
    private func confirmOutputUID(_ expectedUID: String, for device: AudioObjectID, requiresDefault: Bool,
                                  completion: @escaping (String?) -> Void) {
        audioOutputQueue.async {
            let uid = AppVolumeMixer.outputDeviceUID(for: device)
            let available = requiresDefault ? AppVolumeMixer.defaultOutputDeviceID() == device
                                            : AppVolumeMixer.isOutputDeviceAlive(device)
            let confirmedUID = available && uid == expectedUID ? uid : nil
            DispatchQueue.main.async { completion(confirmedUID) }
        }
    }

    /// Only a display output controlled through DDC needs a name. An empty
    /// name keeps it eligible for a rescan without identifying a monitor.
    private static func defaultOutputDevice() -> (id: AudioObjectID, monitorName: String?)? {
        guard let deviceID = AppVolumeMixer.defaultOutputDeviceID() else { return nil }
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transport) == noErr,
              BrightnessSupport.isDisplayAudioTransport(transport),
              !AppVolumeMixer.hasSettableOutputVolume(for: deviceID) else {
            return (deviceID, nil)
        }
        // CoreAudio hands the name over already retained, so it is taken as
        // such rather than read into a bridged CFString and leaked.
        var name: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        address.mSelector = kAudioObjectPropertyName
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &name) == noErr,
              let name else { return (deviceID, "") }
        return (deviceID, name.takeRetainedValue() as String)
    }


    private func confirmsZeroUnmute(path: String, registryEntryID: UInt64?, chip: UInt32) -> Bool {
        guard let known = confirmedZeroUnmutes[path] else { return false }
        return known.entryID == registryEntryID && known.chip == chip
    }

    private func ignoresNativeMute(path: String, registryEntryID: UInt64?, chip: UInt32) -> Bool {
        guard let known = ignoredNativeMutes[path] else { return false }
        return known.entryID == registryEntryID && known.chip == chip
    }

    private func observesNativeUnmute(path: String, registryEntryID: UInt64?, chip: UInt32) -> Bool {
        guard let known = observedNativeUnmutes[path] else { return false }
        return known.entryID == registryEntryID && known.chip == chip
    }

    func probeAudio(for id: CGDirectDisplayID, service: CFTypeRef, chip: UInt32, path: String,
                            registryEntryID: UInt64? = nil, names: [(id: UInt32, name: String)])
        -> (hasNativeMute: Bool, unmutesLeavingZero: Bool, blind: Bool, muteVersion: UInt16?,
            state: BrightnessDisplay.Audio)? {
        let knownZeroUnmute = confirmsZeroUnmute(path: path, registryEntryID: registryEntryID, chip: chip)
        if !knownZeroUnmute { confirmedZeroUnmutes[path] = nil }
        let knownIgnoredMute = ignoresNativeMute(path: path, registryEntryID: registryEntryID, chip: chip)
        if !knownIgnoredMute { ignoredNativeMutes[path] = nil }
        if !observesNativeUnmute(path: path, registryEntryID: registryEntryID, chip: chip) {
            observedNativeUnmutes[path] = nil
        }
        guard wantsMonitorVolume, BrightnessSupport.shouldProbe(
            pathKey: path, rememberedPaths: rememberedPaths(DefaultsKey.displayAudioSilentPaths)) else { return nil }
        let volume = ddcProbe(BrightnessSupport.audioVolumeCode, for: id, service: service, chip: chip)
        if case .writeOnly = volume { return blindAudio(for: id, path: path, names: names) }
        guard case let .replied(current, maximum) = volume else { return nil }
        guard let level = BrightnessSupport.SpeakerLevel((current, maximum)) else {
            if current == 0 && maximum == 0 {
                rememberPath(path, key: DefaultsKey.displayAudioSilentPaths, remembered: true)
            }
            return nil
        }
        var nativeMute: Bool?
        var unmutesLeavingZero = false
        var muteVersion: UInt16? = stateLock.withLock {
            guard let prior = audioRoutes[id], prior.path == path, prior.chipAddress == chip,
                  prior.registryEntryID == registryEntryID,
                  (registryEntryID ?? 0) != 0 || prior.service === service else { return nil }
            return prior.muteVersion
        }
        func versionEndpointIsCurrent() -> Bool {
            wantsMonitorVolume && ((registryEntryID ?? 0) == 0 || Self.speakerEndpointIsConnected(registryEntryID))
        }
        let persistedIgnoredMute = rememberedPaths(DefaultsKey.displayAudioIgnoredMutePaths).contains(path)
        if !knownIgnoredMute, case let .replied(value, range) = ddcProbe(BrightnessSupport.audioMuteCode, for: id, service: service, chip: chip) {
            // Ask the version only when the two interpretations disagree. A
            // failed optional read leaves ordinary volume available.
            let ambiguous = BrightnessSupport.muteReply(current: value, maximum: range) == nil
                && (value == BrightnessSupport.audioMutedValue || value == BrightnessSupport.audioUnmutedValue)
            if ambiguous, muteVersion == nil,
               case let .replied(version, _) = ddcProbe(BrightnessSupport.mccsVersionCode, for: id, service: service,
                                                       chip: chip, attempts: 1, whileCurrent: versionEndpointIsCurrent) {
                muteVersion = version
            }
            if (ambiguous || muteVersion != nil) && !versionEndpointIsCurrent() { return nil }
            nativeMute = BrightnessSupport.muteReply(current: value, maximum: range, mccsVersion: muteVersion)
            unmutesLeavingZero = BrightnessSupport.unmutesLeavingZero(muteReply: value, maximum: range, mccsVersion: muteVersion)
            if unmutesLeavingZero && knownZeroUnmute && Self.speakerEndpointIsConnected(registryEntryID) {
                nativeMute = false
            }
            if persistedIgnoredMute {
                if nativeMute == true {
                    nativeMute = nil
                    if let entryID = registryEntryID, entryID != 0 {
                        ignoredNativeMutes[path] = (entryID, chip)
                    }
                } else if nativeMute == false {
                    rememberPath(path, key: DefaultsKey.displayAudioIgnoredMutePaths, remembered: false)
                }
            }
        }
        guard wantsMonitorVolume else { return nil }
        if nativeMute == false, let entryID = registryEntryID, entryID != 0 {
            observedNativeUnmutes[path] = (entryID, chip)
        }
        let target = BrightnessSupport.SpeakerTarget(displayID: id, path: path,
                                                     connectionGeneration: stateLock.withLock { audioLifetime })
        let canToggleMute = nativeMute != nil && Self.speakerEndpointIsConnected(registryEntryID)
        return (nativeMute != nil, unmutesLeavingZero, false, muteVersion,
                BrightnessDisplay.Audio(target: target, volume: level.volume, muted: nativeMute, canToggleMute: canToggleMute))
    }

    /// A monitor that accepts writes but never answers a reading cannot say
    /// whether it has speakers. The sound the Mac plays through it can: when
    /// the default output is this monitor's own audio and macOS cannot set
    /// its volume, the speakers exist and the volume keys have nothing else
    /// to drive. Any other monitor of that kind is left alone.
    private func blindAudio(for id: CGDirectDisplayID, path: String,
                            names: [(id: UInt32, name: String)])
        -> (hasNativeMute: Bool, unmutesLeavingZero: Bool, blind: Bool, muteVersion: UInt16?,
            state: BrightnessDisplay.Audio)? {
        // A monitor name comes back only for display audio whose volume macOS
        // cannot set itself.
        guard let output = Self.defaultOutputDevice(), let monitorName = output.monitorName,
              BrightnessSupport.displayForAudioOutput(deviceName: monitorName, candidates: names) == id,
              wantsMonitorVolume else { return nil }
        let level = BrightnessSupport.SpeakerLevel(blindReading(path))
        guard let level else { return nil }
        let target = BrightnessSupport.SpeakerTarget(displayID: id, path: path,
                                                     connectionGeneration: stateLock.withLock { audioLifetime })
        // Muting zeroes the volume and keeps the level (see writeBlindMute),
        // so a zero level is this monitor's mute.
        return (false, false, true, nil, BrightnessDisplay.Audio(target: target, volume: level.volume,
                                                                 muted: level.raw == 0, canToggleMute: true))
    }

    /// A mute request for a monitor that cannot be read and has no mute
    /// control: its volume goes to zero and back. Nil when the change is not a
    /// mute request, so the ordinary volume path takes it.
    func writeBlindMute(_ pending: PendingAudio, route: AudioRoute, current: () -> Bool)
        -> (audio: BrightnessDisplay.Audio, accepted: Bool, sliderConfirmation: SpeakerSliderFeedback.Confirmation?)? {
        let requested: Bool?
        switch pending.change {
        case .toggleMute: requested = nil
        case let .set(volume, muted) where volume == nil && muted != nil: requested = muted
        default: return nil
        }
        let target = pending.target
        let reading = blindReading(route.path)
        var level = reading.current
        if let plan = BrightnessSupport.blindMutePlan(level: level, savedLevel: blindMuteLevels[route.path],
                                                      mute: requested) {
            let packet = BrightnessSupport.writePacket(code: BrightnessSupport.audioVolumeCode, value: plan.target)
            guard ddcSend(to: target.displayID, service: route.service, chip: route.chipAddress,
                          packet: packet, whileCurrent: current) else { return nil }
            rememberBlindLevel(plan.target, path: route.path)
            blindMuteLevels[route.path] = plan.saved
            level = plan.target
        }
        let panel = BrightnessSupport.SpeakerTarget(displayID: target.displayID, path: target.path,
                                                   connectionGeneration: target.connectionGeneration)
        let volume = Double(level) / Double(max(reading.maximum, 1))
        return (BrightnessDisplay.Audio(target: panel, volume: volume, muted: level == 0, canToggleMute: true),
                true, nil)
    }

    /// The level last written to a monitor that cannot be read.
    private func blindReading(_ path: String) -> BrightnessSupport.VCPReading {
        let stored = UserDefaults.standard.dictionary(forKey: DefaultsKey.displayAudioBlindLevels)?[path] as? Int
        return BrightnessSupport.blindSpeakerReading(remembered: stored)
    }

    private func rememberBlindLevel(_ raw: UInt16, path: String) {
        var stored = UserDefaults.standard.dictionary(forKey: DefaultsKey.displayAudioBlindLevels) ?? [:]
        stored[path] = Int(raw)
        UserDefaults.standard.set(stored, forKey: DefaultsKey.displayAudioBlindLevels)
    }
}
