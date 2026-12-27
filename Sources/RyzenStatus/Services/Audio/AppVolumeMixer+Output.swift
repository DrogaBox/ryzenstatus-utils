// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Accelerate
import AppKit
import AudioToolbox
import CoreAudio
import Darwin

/// The output's own volume: the panel, the volume keys, and outputs that only take whole steps.
extension AppVolumeMixer {
    /// Mutes or unmutes the default output through the same coalesced lane as
    /// the slider, so a click never races a drag.
    func toggleCurrentOutputMute() {
        guard let muted = systemOutputMuted else { return }
        requestOutputAdjustment(muted: !muted)
    }
    /// Whether the output in use is a monitor's own speakers. The panel and the
    /// volume keys then work on the monitor's level instead of CoreAudio's.
    var outputIsMonitorSpeakers: Bool { monitorOutput != nil }

    /// Main thread. A physical key must not overtake an earlier HAL write or
    /// the native events that its completion still has to post.
    func prefersNativeOutputKey(_ key: PreciseVolumeMediaKey) -> Bool {
        guard key != .play, !outputIsMonitorSpeakers, softwareOutput == nil, outputControlDeviceID != nil,
              queuedOutputSteps.isEmpty, !outputStepReadInFlight,
              outputWriteInFlight == nil, pendingOutputAdjustment == nil else { return false }
        return (volumeStepsNeedNativeKeys && coreAudioOutputVolume != nil && key.rollerDirection != nil)
            || outputControlLock.withLock { nativeOutputKeyLifetime == outputControlLifetime }
    }

    /// Native presses pass through the tap before macOS updates the output.
    /// If this control has no listener, collect its actual level after the press.
    func refreshNativeKeyLevelIfUnobserved(_ key: PreciseVolumeMediaKey) {
        guard key != .play, let device = outputControlDeviceID else { return }
        let observed = outputControlListenerAddresses.contains { address in
            if key == .mute { return address.mSelector == kAudioDevicePropertyMute }
            if volumeStepsNeedNativeKeys {
                return address.mSelector == kAudioHardwareServiceDeviceProperty_VirtualMainVolume
            }
            return Self.outputVolumeSelectors.contains(address.mSelector)
        }
        if observed { cancelUnobservedNativeKeyRead() }
        else { scheduleOutputControlRefresh(for: device, unobservedKey: true) }
    }

    func cancelUnobservedNativeKeyRead() {
        guard nativeKeyReadGeneration == outputControlRefreshGeneration else { return }
        nativeKeyReadGeneration = nil
        outputControlRefreshGeneration &+= 1
    }

    /// Reads which monitor, if any, carries the sound. The brightness service
    /// calls this when its display list or the default output changes. Main
    /// thread only.
    func refreshMonitorOutput() {
        // A monitor that comes to have a volume of its own takes over only
        // once this app's is back at the top. Until then it would hide what
        // keeps the sound low.
        let next = softwareOutput.map(\.isUntouched) == false ? nil : BrightnessService.shared.monitorSpeakerOutput()
        if next != monitorOutput { monitorOutput = next }
    }

    /// Whether this app may give an output a volume.
    private var makesOutputVolume: Bool {
        processMonitoringEnabled && !stopped && Self.isSupported
            && UserDefaults.standard.bool(forKey: DefaultsKey.softwareOutputVolumeEnabled)
    }

    /// Main thread. Looks after the outputs this app gives a volume to, with
    /// what the last snapshot read.
    func updateSoftwareOutputs(playing: Set<String>) {
        guard makesOutputVolume else {
            softwareOutputs?.stop(fading: true)
            softwareOutputs = nil
            softwareOutput = nil
            return
        }
        let present = Set(outputDevices.filter(\.takesSoftwareVolume).map(\.uid))
        guard let outputs = softwareOutputs ?? (present.isEmpty ? nil : makeSoftwareOutputs()) else {
            softwareOutput = nil
            return
        }
        softwareOutputs = outputs
        if let delay = outputs.update(present: present, playing: playing) { scheduleEngineReconcile(after: delay) }
        refreshSoftwareOutput()
    }

    private func makeSoftwareOutputs() -> SoftwareOutputVolume {
        let outputs = SoftwareOutputVolume(environment: .init(
            build: { [buildQueue] uid, gain, done in
                buildQueue.async {
                    var path: (any SoftwareOutputPath)?
                    if #available(macOS 14.4, *) {
                        path = SoftwareOutputEngine(uid: uid, gain: gain) {
                            DispatchQueue.main.async { AppVolumeMixer.shared.reconcileAudioConfigurationChanges() }
                        }
                    }
                    DispatchQueue.main.async { done(path) }
                }
            },
            permission: AudioCapturePermission.state,
            askPermission: AudioCapturePermission.ask))
        outputs.onChange = { [weak self, weak outputs] in
            guard let self, let outputs, self.softwareOutputs === outputs else { return }
            if let delay = outputs.check() { self.scheduleEngineReconcile(after: delay) }
            self.refreshSoftwareOutput()
            // A new path has to be told whether something already plays on it.
            self.refreshApps()
        }
        return outputs
    }

    private func refreshSoftwareOutput() {
        guard let softwareOutputs else { return }
        let inUse = outputDevices.first { $0.uid == currentOutputDeviceUID && $0.takesSoftwareVolume }
        softwareOutput = inUse.map { softwareOutputs.level(of: $0.uid) }
        if softwareOutputs.lacksPermission, !needsPermission { needsPermission = true }
    }

    /// Sets the level of the output in use when this app makes it, and answers
    /// whether it does. Takes effect at once: there is no device to ask.
    @discardableResult
    func setSoftwareOutput(volume: Double? = nil, muted: Bool? = nil) -> Bool {
        guard softwareOutput != nil, !outputIsMonitorSpeakers, volume?.isFinite != false,
              let uid = currentOutputDeviceUID, let softwareOutputs else { return false }
        if let delay = softwareOutputs.set(volume: volume, muted: muted, of: uid) {
            scheduleEngineReconcile(after: delay)
        }
        refreshSoftwareOutput()
        return true
    }

    /// The option under the mixer was switched.
    func softwareOutputVolumeChanged() {
        updateSoftwareOutputs(playing: [])
        refreshApps()
    }

    /// The published pair shows the monitor's levels while it carries the sound
    /// and CoreAudio's otherwise. A monitor at zero without a recoverable
    /// mute state publishes no mute control.
    func republishSystemOutput() {
        let volume: Double?
        let muted: Bool?
        if let monitor = monitorOutput {
            volume = monitor.volume
            muted = monitor.muted
        } else if let softwareOutput {
            volume = softwareOutput.volume
            muted = softwareOutput.muted
        } else {
            volume = coreAudioOutputVolume
            muted = coreAudioOutputMuted
        }
        if systemOutputVolume != volume { systemOutputVolume = volume }
        if systemOutputMuted != muted { systemOutputMuted = muted }
        let canToggle = monitorOutput?.canToggleMute ?? (muted != nil)
        if canToggleOutputMute != canToggle { canToggleOutputMute = canToggle }
    }

    /// UI feedback is immediate; one HAL write runs at a time and a burst
    /// retains only its newest requested level. Device changes never inherit
    /// a write intended for the previous output. A monitor's speakers take the
    /// request on the brightness queue instead.
    func requestOutputAdjustment(volume: Double? = nil, muted: Bool? = nil,
                                 completion: @escaping (Bool) -> Void = { _ in }) {
        if let monitor = monitorOutput {
            guard volume?.isFinite != false else { completion(false); return }
            BrightnessService.shared.requestSpeakers(.set(volume: volume, muted: muted),
                                                     target: monitor.target, completion: completion)
            return
        }
        if setSoftwareOutput(volume: volume, muted: muted) { completion(true); return }
        enqueueOutputAdjustment(volume: volume, muted: muted) { completion($0.handled) }
    }

    private func enqueueOutputAdjustment(volume: Double? = nil, muted: Bool? = nil,
                                         step: OutputStep? = nil,
                                         completion: @escaping (OutputKeyResult) -> Void) {
        guard let device = outputControlListenerDevice,
              volume?.isFinite != false,
              volume == nil || coreAudioOutputVolume != nil,
              muted == nil || coreAudioOutputMuted != nil else { completion(.fallback); return }
        // A direct control change supersedes keys pressed before it. The HAL
        // read for those keys may still finish later, so invalidate its value.
        if step == nil {
            outputStepReadGeneration &+= 1
            outputControlLock.withLock { outputKeyGeneration &+= 1 }
            settleQueuedOutputSteps(result: .superseded)
        }
        outputControlRefreshGeneration &+= 1
        let previous = pendingOutputAdjustment
        var adjustment = previous ?? OutputAdjustment(device: device,
            lifetime: outputControlLock.withLock { outputControlLifetime },
            keyGeneration: outputControlLock.withLock { outputKeyGeneration }, completion: completion)
        adjustment.completion = completion
        adjustment.step = step
        if let volume {
            let value = min(1, max(0, volume))
            adjustment.volume = value
            if step == nil { coreAudioOutputVolume = value }
            // Many outputs still play faintly at a scalar of zero; macOS mutes
            // there, so do the same. A level the percent labels show as 0%
            // counts: a key steps from the level the output reports, so a
            // coarse step from a hair above one step lands just above zero.
            if coreAudioOutputMuted != nil, muted == nil {
                let mutes = MixerRoutingSupport.mutesOutput(atVolume: value)
                adjustment.muted = mutes
                if step == nil { coreAudioOutputMuted = mutes }
            }
        }
        if let muted {
            adjustment.muted = muted
            if step == nil { coreAudioOutputMuted = muted }
        }
        pendingOutputAdjustment = adjustment
        previous?.completion(.superseded)
        drainOutputAdjustment()
    }

    /// A key reads the output before stepping. Keys wait for the previous
    /// write and its readback, so a USB device's rounded level becomes the
    /// starting point for the next press. A muted output steps from the level
    /// it keeps and unmutes, as macOS does. A monitor's speakers have their own
    /// rule: there a raise starts from zero while muted.
    func requestOutputStep(level: @escaping (Double) -> Double, raises: Bool = false,
                           completion: @escaping (OutputKeyResult) -> Void = { _ in }) {
        if let monitor = monitorOutput {
            BrightnessService.shared.requestSpeakers(.step(levels: [level], raises: raises),
                                                     target: monitor.target, requiresKeys: true) {
                completion($0 ? .applied : .unconfirmed)
            }
            return
        }
        if let output = softwareOutput {
            let target = level(MixerRoutingSupport.outputKeyStart(volume: output.volume, muted: output.muted))
            completion(setSoftwareOutput(volume: target) ? .applied : .superseded)
            return
        }
        enqueueOutputKey(OutputStep(level: level, completion: completion),
                         isAvailable: coreAudioOutputVolume != nil)
    }

    /// The mute key rides the same read and queue as the volume keys, so it
    /// toggles the state the output reports now. A following volume key waits
    /// for that toggle and then reads the resulting audible level.
    func requestOutputMuteToggle(completion: @escaping (OutputKeyResult) -> Void = { _ in }) {
        if let monitor = monitorOutput {
            guard monitor.canToggleMute else { completion(.fallback); return }
            BrightnessService.shared.requestSpeakers(.toggleMute, target: monitor.target, requiresKeys: true) {
                completion($0 ? .applied : .unconfirmed)
            }
            return
        }
        if let output = softwareOutput {
            completion(setSoftwareOutput(muted: !output.muted) ? .applied : .superseded)
            return
        }
        enqueueOutputKey(OutputStep(level: nil, completion: completion),
                         isAvailable: coreAudioOutputMuted != nil)
    }

    func enqueueOutputKey(_ step: OutputStep, isAvailable: Bool) {
        guard outputControlListenerDevice != nil, isAvailable else {
            step.completion(.fallback)
            return
        }
        queuedOutputSteps.append(step)
        readOutputForQueuedKeys()
    }

    private func readOutputForQueuedKeys() {
        guard let device = outputControlListenerDevice, !queuedOutputSteps.isEmpty,
              !outputStepReadInFlight else { return }
        guard !hasCurrentOutputAdjustment else { return }
        outputStepReadInFlight = true
        let readGeneration = outputStepReadGeneration
        let lifetime = outputControlLock.withLock { outputControlLifetime }
        halQueue.async { [weak self] in
            let isDefault = Self.defaultOutputDeviceID() == device
            let volume = isDefault && Self.hasSettableOutputVolume(for: device)
                ? Self.outputVolume(for: device).map(Double.init)
                : nil
            let muted = isDefault ? Self.outputMuted(for: device) : nil
            DispatchQueue.main.async {
                guard let self else { return }
                let current = self.outputControlListenerDevice == device
                    && self.outputControlLock.withLock { self.outputControlLifetime == lifetime }
                // Removing the old listeners already settled that lifetime's
                // keys. Its callback must not drain the new output's queue.
                guard current else { return }
                self.outputStepReadInFlight = false
                guard isDefault else {
                    // Both mute and volume belong to the output that was
                    // selected when pressed. Never replay either on its replacement.
                    self.settleQueuedOutputSteps(result: .superseded)
                    if current { self.scheduleListenerRefresh() }
                    return
                }
                // A direct control change since the read began already set
                // the level these keys continue from, read or not. A control
                // the default output lacks leaves its keys to the system; the
                // others still apply.
                let superseded = self.outputStepReadGeneration != readGeneration
                let fresh = !superseded && !self.hasCurrentOutputAdjustment
                if fresh {
                    if self.coreAudioOutputVolume != volume { self.coreAudioOutputVolume = volume }
                    if self.coreAudioOutputMuted != muted { self.coreAudioOutputMuted = muted }
                }
                self.applyQueuedOutputSteps()
            }
        }
    }

    func settleQueuedOutputSteps(result: OutputKeyResult) {
        let steps = queuedOutputSteps
        queuedOutputSteps.removeAll()
        for step in steps { step.completion(result) }
    }

    /// Apply one key at a time. The driver's accepted level, rather than the
    /// requested scalar, is needed before the next key can choose its target.
    private func applyQueuedOutputSteps() {
        guard !hasCurrentOutputAdjustment, !queuedOutputSteps.isEmpty else { return }
        let step = queuedOutputSteps.removeFirst()
        if let level = step.level, let volume = coreAudioOutputVolume {
            let target = level(MixerRoutingSupport.outputKeyStart(volume: volume, muted: coreAudioOutputMuted))
            guard target.isFinite else {
                step.completion(.fallback)
                applyQueuedOutputSteps()
                return
            }
            enqueueOutputAdjustment(volume: target, step: step, completion: step.completion)
        } else if step.level == nil, let muted = coreAudioOutputMuted {
            enqueueOutputAdjustment(muted: !muted, step: step, completion: step.completion)
        } else {
            step.completion(.fallback)
            applyQueuedOutputSteps()
        }
    }

    func isCurrentOutputAdjustment(_ adjustment: OutputAdjustment) -> Bool {
        outputControlLock.withLock { outputControlLifetime == adjustment.lifetime }
    }

    private var hasCurrentOutputAdjustment: Bool {
        pendingOutputAdjustment != nil || outputWriteInFlight.map(isCurrentOutputAdjustment) == true
    }

    func applyOutputControls(volume: Double?, muted: Bool?) {
        guard !hasCurrentOutputAdjustment else { return }
        if coreAudioOutputVolume != volume { coreAudioOutputVolume = volume }
        if coreAudioOutputMuted != muted { coreAudioOutputMuted = muted }
    }

    func isCurrentOutputKey(_ adjustment: OutputAdjustment) -> Bool {
        outputControlLock.withLock {
            outputControlLifetime == adjustment.lifetime && outputKeyGeneration == adjustment.keyGeneration
        }
    }

    private func drainOutputAdjustment() {
        guard outputWriteInFlight == nil, let adjustment = pendingOutputAdjustment else { return }
        pendingOutputAdjustment = nil
        guard isCurrentOutputAdjustment(adjustment), outputControlListenerDevice == adjustment.device else {
            adjustment.completion(.superseded)
            return
        }
        outputWriteInFlight = adjustment
        halQueue.async { [weak self] in
            guard let self else { return }
            if adjustment.step != nil {
                self.beginOutputKeyAdjustment(adjustment)
                return
            }
            let device = adjustment.device
            guard self.isCurrentOutputAdjustment(adjustment), Self.defaultOutputDeviceID() == device else {
                self.finishOutputAdjustment(adjustment, result: .superseded)
                return
            }
            var confirmation = adjustment
            // A coarse output may round a slider too. This is only an ACK
            // target; the slider still writes exactly the level requested.
            if let volume = adjustment.volume, Self.requiresQuantizedOutputKeys(for: device),
               let current = Self.outputVolume(for: device).map(Double.init),
               Self.hasSettableScalarOutput(for: device, matching: current),
               let converted = Self.quantizedOutputVolume(volume, for: device),
               converted.isFinite, (0...1).contains(converted) {
                confirmation.volume = converted
            }
            var success = self.isCurrentOutputAdjustment(adjustment) && Self.defaultOutputDeviceID() == device
            if success, let volume = adjustment.volume { success = Self.setOutputVolume(Float(volume), for: device) }
            let volumeWritten = success && adjustment.volume != nil
            if success, let muted = adjustment.muted, self.isCurrentOutputAdjustment(adjustment),
               Self.defaultOutputDeviceID() == device {
                success = Self.setOutputMuted(muted, for: device)
            }
            if success || volumeWritten { self.confirmDirectOutputAdjustment(confirmation) }
            else { self.finishOutputAdjustment(adjustment, result: .fallback) }
        }
    }

    static func outputAdjustmentIsConfirmed(_ adjustment: OutputAdjustment,
                                                    volume: Double?, muted: Bool?) -> Bool {
        if let expected = adjustment.volume,
           volume.map({ $0.isFinite && abs($0 - expected) < 0.005 }) != true { return false }
        if let expected = adjustment.muted, muted != expected { return false }
        return true
    }

    /// Keep keys behind a slider until all requested properties are observed.
    /// Unlike a mute key, even a silent slider must wait for its volume ACK.
    func confirmDirectOutputAdjustment(_ adjustment: OutputAdjustment, remainingReads: Int = 3) {
        guard isCurrentOutputAdjustment(adjustment), Self.defaultOutputDeviceID() == adjustment.device else {
            finishOutputAdjustment(adjustment, result: .superseded)
            return
        }
        let volume = Self.outputVolume(for: adjustment.device).map(Double.init)
        let muted = Self.outputMuted(for: adjustment.device)
        if Self.outputAdjustmentIsConfirmed(adjustment, volume: volume, muted: muted) {
            finishOutputAdjustment(adjustment, result: .applied)
        } else if remainingReads > 0 {
            halQueue.asyncAfter(deadline: .now() + 0.02) { [weak self] in
                self?.confirmDirectOutputAdjustment(adjustment, remainingReads: remainingReads - 1)
            }
        } else {
            finishOutputAdjustment(adjustment, result: .unconfirmed)
        }
    }

    func finishOutputAdjustment(_ adjustment: OutputAdjustment, result: OutputKeyResult,
                                        volume: Double? = nil, muted: Bool? = nil) {
        // This method runs on the HAL queue. A listener may not have reached
        // main yet when the default changes during a read or a failed write.
        let result = Self.defaultOutputDeviceID() == adjustment.device ? result : .superseded
        if result == .unconfirmed || (adjustment.step != nil && result == .fallback) {
            // Unconfirmed writes must not leave future keys on an ineffective
            // path. Later presses go native; never replay a key whose write
            // was accepted and may still arrive late.
            outputControlLock.withLock {
                if outputControlLifetime == adjustment.lifetime,
                   adjustment.step == nil || outputKeyGeneration == adjustment.keyGeneration {
                    nativeOutputKeyLifetime = adjustment.lifetime
                }
            }
        }
        DispatchQueue.main.async {
            self.outputWriteInFlight = nil
            let current = adjustment.step == nil ? self.isCurrentOutputAdjustment(adjustment)
                : self.isCurrentOutputKey(adjustment)
            let result = current ? result : .superseded
            if adjustment.step == nil, result == .unconfirmed, self.pendingOutputAdjustment == nil {
                // These keys arrived while the slider was awaiting an ACK.
                // Consume them before its callback can enqueue a new press.
                // New presses use the native path, without an indefinite
                // barrier that depends on matching an old slider target.
                self.settleQueuedOutputSteps(result: .unconfirmed)
            }
            if result == .applied, adjustment.step != nil, self.pendingOutputAdjustment == nil {
                self.applyOutputControls(volume: volume, muted: muted)
            }
            adjustment.completion(result)
            if self.pendingOutputAdjustment != nil {
                self.drainOutputAdjustment()
            } else if current, result != .superseded {
                self.readOutputForQueuedKeys()
                self.scheduleOutputControlRefresh(for: adjustment.device)
            } else {
                // The default changed before its listener arrived. These
                // queued keys still belong to the same, superseded output.
                if current { self.settleQueuedOutputSteps(result: .superseded) }
                self.scheduleListenerRefresh()
            }
        }
    }

    /// Choose the device's next representable level before writing anything.
    /// A successful HAL write may finish asynchronously, so an unchanged
    /// immediate readback must never trigger a second, louder request.
    func beginOutputKeyAdjustment(_ adjustment: OutputAdjustment) {
        let device = adjustment.device
        guard isCurrentOutputKey(adjustment), Self.defaultOutputDeviceID() == device else {
            finishOutputAdjustment(adjustment, result: .superseded)
            return
        }
        if outputControlLock.withLock({ nativeOutputKeyLifetime == adjustment.lifetime }) {
            finishOutputAdjustment(adjustment, result: .fallback)
            return
        }
        let muted = Self.outputMuted(for: device)
        let volume = Self.outputVolume(for: device).map(Double.init)
        guard let step = adjustment.step else { return }
        if let level = step.level {
            guard let volume, volume.isFinite else {
                finishOutputAdjustment(adjustment, result: .fallback)
                return
            }
            guard let target = Self.outputKeyVolumeTarget(for: device, from: volume, muted: muted, level: level) else {
                finishOutputAdjustment(adjustment, result: .fallback)
                return
            }
            guard isCurrentOutputKey(adjustment), Self.defaultOutputDeviceID() == device else {
                finishOutputAdjustment(adjustment, result: .superseded)
                return
            }
            let changesVolume = abs(target.volume - volume) >= 0.0001
            if changesVolume {
                let success = target.usesScalar ? Self.setOutputScalarVolume(target.volume, for: device)
                    : Self.setOutputVolume(Float(target.volume), for: device, permitsFallback: false)
                guard success else {
                    finishOutputAdjustment(adjustment, result: .fallback)
                    return
                }
            }
            confirmOutputKeyAdjustment(OutputKeyWrite(adjustment: adjustment, expectedVolume: target.volume,
                                                       volumeTolerance: target.usesScalar ? 0.0001 : 0.005,
                                                       muted: target.muted, volumeWritten: changesVolume))
        } else if let muted {
            confirmOutputKeyAdjustment(OutputKeyWrite(adjustment: adjustment, expectedVolume: nil,
                                                       muted: !muted, volumeWritten: false))
        } else {
            finishOutputAdjustment(adjustment, result: .fallback)
        }
    }

    /// Hold this key's place in the queue while the HAL applies its write.
    /// Retries only read. A timeout after an accepted write consumes the key
    /// without replay or confirmation, since that write can still arrive late.
    func confirmOutputKeyAdjustment(_ pending: OutputKeyWrite, remainingReads: Int = 3) {
        var write = pending
        let adjustment = write.adjustment
        let device = adjustment.device
        guard isCurrentOutputKey(adjustment), Self.defaultOutputDeviceID() == device else {
            finishOutputAdjustment(adjustment, result: .superseded)
            return
        }
        let actual = Self.outputVolume(for: device).map(Double.init)
        // A regular output may report whole percentages. Accept that
        // rounding, but never unmute an unchanged high scalar or a level the
        // UI still considers silence. An explicit mute needs no scalar ACK.
        if let expected = write.expectedVolume, write.muted != true,
           actual.map({ $0.isFinite && abs($0 - expected) < write.volumeTolerance
               && (write.muted != false || !MixerRoutingSupport.mutesOutput(atVolume: $0)) }) != true {
            scheduleOutputKeyConfirmation(write, remainingReads: remainingReads)
            return
        }
        var actualMuted = Self.outputMuted(for: device)
        if let muted = write.muted, actualMuted != muted {
            if !write.muteWritten {
                // In particular, never unmute a stale, higher stored volume
                // before the requested low volume has been read back.
                guard isCurrentOutputKey(adjustment), Self.defaultOutputDeviceID() == device else {
                    finishOutputAdjustment(adjustment, result: .superseded)
                    return
                }
                guard Self.setOutputMuted(muted, for: device) else {
                    finishOutputAdjustment(adjustment, result: write.volumeWritten ? .unconfirmed : .fallback)
                    return
                }
                write.muteWritten = true
                actualMuted = Self.outputMuted(for: device)
            }
            guard actualMuted == muted else {
                scheduleOutputKeyConfirmation(write, remainingReads: remainingReads)
                return
            }
        }
        guard isCurrentOutputKey(adjustment), Self.defaultOutputDeviceID() == device else {
            finishOutputAdjustment(adjustment, result: .superseded)
            return
        }
        finishOutputAdjustment(adjustment, result: .applied, volume: actual, muted: actualMuted)
    }

    func scheduleOutputKeyConfirmation(_ write: OutputKeyWrite, remainingReads: Int) {
        guard remainingReads > 0 else {
            finishOutputAdjustment(write.adjustment, result: .unconfirmed)
            return
        }
        halQueue.asyncAfter(deadline: .now() + 0.02) { [weak self] in
            self?.confirmOutputKeyAdjustment(write, remainingReads: remainingReads - 1)
        }
    }

    /// Some USB drivers expose plateaus through scalar/dB conversion. Use
    /// those only as a target hint, with mandatory readback after the write.
    /// Continuous or missing USB conversions go native before any write;
    /// regular outputs keep their ordinary scalar request and balance.
    private static func outputKeyVolumeTarget(for device: AudioObjectID, from volume: Double,
                                              muted: Bool?, level: (Double) -> Double)
        -> (volume: Double, muted: Bool?, usesScalar: Bool)? {
        guard volume.isFinite, (0...1).contains(volume) else { return nil }
        let from = MixerRoutingSupport.outputKeyStart(volume: volume, muted: muted)
        let requested = level(from)
        guard requested.isFinite else { return nil }
        let first = min(1, max(0, requested))
        if first == from {
            return (volume, muted == nil ? nil : MixerRoutingSupport.mutesOutput(atVolume: first), false)
        }
        guard requiresQuantizedOutputKeys(for: device) else {
            return (first, muted == nil ? nil : MixerRoutingSupport.mutesOutput(atVolume: first), false)
        }
        guard hasSettableScalarOutput(for: device, matching: volume) else { return nil }
        let direction = first > from ? 1.0 : -1.0
        var targets = [first]
        // Production keys advance by 1/16 or 1/64. No HAL calls in this loop.
        while targets.count < 64, let last = targets.last, last > 0, last < 1 {
            let next = level(last)
            guard next.isFinite else { return nil }
            let clamped = min(1, max(0, next))
            guard (clamped - last) * direction > 0 else { return nil }
            targets.append(clamped)
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 0.05
        var queries = 0
        func converted(_ target: Double) -> Double? {
            guard queries < 11, ProcessInfo.processInfo.systemUptime <= deadline else { return nil }
            queries += 1
            guard let value = quantizedOutputVolume(target, for: device), value.isFinite,
                  (0...1).contains(value), ProcessInfo.processInfo.systemUptime <= deadline else { return nil }
            return value
        }
        guard let baseline = converted(volume), abs(baseline - volume) < 0.0001 else { return nil }
        // Equivalence alone does not promise a hardware step. Require an
        // observed plateau, not just a successful continuous round trip.
        let probe = volume >= 1.0 / 1024 ? volume - 1.0 / 1024 : volume + 1.0 / 1024
        guard let nearby = converted(probe), abs(nearby - baseline) < 0.0001,
              let initial = converted(first), (initial - from) * direction >= -0.0001 else { return nil }
        func advances(_ value: Double, at index: Int) -> Bool {
            if muted != nil, MixerRoutingSupport.mutesOutput(atVolume: targets[index]) { return true }
            return (value - from) * direction >= 0.0001
                && (direction < 0 || !MixerRoutingSupport.mutesOutput(atVolume: value))
        }
        var chosen = initial
        var index = 0
        if !advances(initial, at: 0) {
            var low = 0
            var high = targets.count - 1
            guard high > low, let end = converted(targets[high]), advances(end, at: high),
                  (end - initial) * direction >= 0 else { return nil }
            var lowValue = initial
            var highValue = end
            while high - low > 1 {
                let middle = (low + high) / 2
                guard let value = converted(targets[middle]),
                      (value - lowValue) * direction >= -0.0001,
                      (highValue - value) * direction >= -0.0001 else { return nil }
                if advances(value, at: middle) { high = middle; highValue = value }
                else { low = middle; lowValue = value }
            }
            index = high
            chosen = highValue
        }
        guard let canonical = converted(chosen), abs(canonical - chosen) < 0.0001 else { return nil }
        let mutes = MixerRoutingSupport.mutesOutput(atVolume: targets[index])
            || MixerRoutingSupport.mutesOutput(atVolume: chosen)
        return (chosen, muted == nil ? nil : mutes, true)
    }

    private static func requiresQuantizedOutputKeys(for device: AudioObjectID, ifTransportUnknown: Bool = true) -> Bool {
        var transport: UInt32 = 0
        guard read(device, kAudioDevicePropertyTransportType, &transport) else { return ifTransportUnknown }
        return transport == kAudioDeviceTransportTypeUSB
    }

    static func volumeStepsNeedNativeKeys(for device: AudioObjectID?) -> Bool {
        guard let device else { return false }
        return requiresQuantizedOutputKeys(for: device, ifTransportUnknown: false)
            && !hasSettableMainOutputScalar(for: device)
    }

    private static func hasSettableMainOutputScalar(for device: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar,
                                                 mScope: kAudioObjectPropertyScopeOutput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var settable = DarwinBoolean(false)
        return AudioObjectHasProperty(device, &address)
            && AudioObjectIsPropertySettable(device, &address, &settable) == noErr && settable.boolValue
    }

    /// Virtual main volume can aggregate channels while preserving balance.
    /// Its curve must not be inferred from one channel's conversion. Only a
    /// matching, settable main scalar is eligible for the single-write path.
    private static func hasSettableScalarOutput(for device: AudioObjectID, matching volume: Double) -> Bool {
        var actual: Float32 = 0
        return hasSettableMainOutputScalar(for: device)
            && read(device, kAudioDevicePropertyVolumeScalar, &actual, scope: kAudioObjectPropertyScopeOutput)
            && actual.isFinite && abs(Double(actual) - volume) < 0.0001
    }

    private static func quantizedOutputVolume(_ volume: Double, for device: AudioObjectID) -> Double? {
        var value = Float32(volume)
        for selector in [kAudioDevicePropertyVolumeScalarToDecibels, kAudioDevicePropertyVolumeDecibelsToScalar] {
            var address = AudioObjectPropertyAddress(mSelector: selector,
                                                     mScope: kAudioObjectPropertyScopeOutput,
                                                     mElement: kAudioObjectPropertyElementMain)
            var size = UInt32(MemoryLayout<Float32>.size)
            guard AudioObjectHasProperty(device, &address),
                  AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr,
                  size == UInt32(MemoryLayout<Float32>.size), value.isFinite else { return nil }
        }
        return Double(value)
    }

    private static func setOutputScalarVolume(_ volume: Double, for device: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar,
                                                 mScope: kAudioObjectPropertyScopeOutput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value = Float32(volume)
        return AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &value) == noErr
    }
}
