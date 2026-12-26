// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import Combine

/// Turns coarse hardware volume wheel bursts into macOS' fine volume step.
/// Active only while enabled and Accessibility is granted.
final class PreciseVolumeRollerService: ObservableObject {
    static let shared = PreciseVolumeRollerService()

    @Published private(set) var tapFailed = false

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var gate = PreciseVolumeRollerGate()
    private var keyOwnership = PreciseVolumeKeyOwnership()
    private var notchKeyGate = NotchVolumeKeyGate()
    private var nativeOutputKeysHeld: [Int32: NativeVolumeKeyPress] = [:]
    private var drainingNativeKeys = false
    private var nativeDrainWork: DispatchWorkItem?
    /// Includes presses waiting for their main-queue dispatch or native replay.
    private var pendingNotchKeys = 0
    /// Monitor volume presses this tap claimed and has not yet seen released,
    /// so their key-ups are consumed too. Main thread only: keys are decided there.
    private var monitorVolumeKeysHeld: [BrightnessSupport.VolumeKeyAction: BrightnessSupport.SpeakerTarget] = [:]
    private var monitorFeedbackPreview: (target: BrightnessSupport.SpeakerTarget, volume: Double,
                                         muted: Bool?, revision: UInt64)?
    private var monitorFeedbackRevision: UInt64 = 0
    /// Island steps bypass the system, so its volume click plays on release here.
    /// Waits for both the release and the last step's adjustment, so a failed
    /// step forwarded to macOS never plays a second click.
    private var feedback: (key: Int32, step: Int, monitorTarget: BrightnessSupport.SpeakerTarget?,
                           applied: Bool, released: Bool)?
    private var feedbackStep = 0
    private static let volumeFeedback = NSSound(
        contentsOfFile: "/System/Library/LoginPlugins/BezelServices.loginPlugin/Contents/Resources/volume.aiff",
        byReference: true)

    private init() {
        SessionActivity.shared.onChange { [weak self] _ in self?.syncWithPreferences() }
    }

    func syncWithPreferences() {
        let wanted = (AppFeature.mixer.isAvailable
            && (UserDefaults.standard.bool(forKey: DefaultsKey.preciseVolumeRollerEnabled)
                || (NotchSupport.routes(.volume) && NotchService.shared.acceptsSystemFeedback)
                || AppVolumeMixer.shared.softwareOutput != nil))
            || (AppFeature.brightness.isAvailable && BrightnessService.shared.wantsMonitorVolumeKeys)
        let wasDraining = drainingNativeKeys
        drainingNativeKeys = !wanted && nativeOutputKeysHeld.values.contains { $0 != .unchanged }
        if drainingNativeKeys && !wasDraining {
            renewNativeKeyDrain()
        } else if !drainingNativeKeys {
            nativeDrainWork?.cancel()
            nativeDrainWork = nil
        }
        if SessionActivitySupport.tapShouldRun(featureWanted: wanted || drainingNativeKeys,
                                               accessibilityGranted: AXIsProcessTrusted(),
                                               sessionIsActive: SessionActivity.shared.isActive) {
            start()
        } else {
            stop()
        }
    }

    func suspend() {
        stop()
    }

    /// A keyboard can disappear without releasing its volume key. While the
    /// features are off, only repeats from a held key renew this deadline.
    private func renewNativeKeyDrain() {
        nativeDrainWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.drainingNativeKeys else { return }
            self.nativeOutputKeysHeld.removeAll()
            self.syncWithPreferences()
        }
        nativeDrainWork = work
        scheduleNativeDrainExpiry(work)
    }

    private func scheduleNativeDrainExpiry(_ work: DispatchWorkItem) {
        let repeatDelay = max(NSEvent.keyRepeatDelay, NSEvent.keyRepeatInterval)
        let quietInterval = min(10, max(2, repeatDelay + 1))
        DispatchQueue.main.asyncAfter(deadline: .now() + quietInterval, execute: work)
    }

    func stop() {
        removeTap()
        tapFailed = false
    }

    private func removeTap() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source {
            MediaKeyTapRunLoop.remove(source, invalidating: tap)
        } else if let tap {
            CFMachPortInvalidate(tap)
        }
        tap = nil
        source = nil
        gate.reset()
        notchKeyGate = NotchVolumeKeyGate()
        feedback = nil
        keyOwnership = PreciseVolumeKeyOwnership()
        nativeOutputKeysHeld.removeAll()
        drainingNativeKeys = false
        nativeDrainWork?.cancel()
        nativeDrainWork = nil
        monitorVolumeKeysHeld = [:]
        monitorFeedbackPreview = nil
    }

    private func start() {
        guard AXIsProcessTrusted() else {
            removeTap()
            tapFailed = false
            return
        }
        if let tap, !CGEvent.tapIsEnabled(tap: tap) {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
        guard tap == nil else { return }

        let systemDefined = CGEventType(rawValue: CleaningSystemKeyEvent.systemDefinedEventTypeRawValue)!
        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let service = Unmanaged<PreciseVolumeRollerService>
                .fromOpaque(userInfo)
                .takeUnretainedValue()
            return service.receive(type: type, event: event)
        }
        guard let created = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(1 << systemDefined.rawValue),
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            tapFailed = true
            return
        }

        tap = created
        source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, created, 0)
        if let source {
            MediaKeyTapRunLoop.add(source)
        }
        CGEvent.tapEnable(tap: created, enable: true)
        tapFailed = false
    }

    /// Runs on the media key thread. The event type this tap asks for also
    /// arrives with every mouse click, so anything but a real media key leaves
    /// here without waiting for anybody. A key keeps being decided on the main
    /// thread, where the output it moves and the presses it belongs to live.
    private func receive(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            PointerTapQuestion.tell { [weak self] in self?.recoverDisabledTap() }
            return Unmanaged.passUnretained(event)
        }
        guard SystemDefinedKeys.isMediaKey(event), !PreciseVolumeKeyEvents.isPosted(event) else {
            return Unmanaged.passUnretained(event)
        }
        let consumed = PointerTapQuestion.ask { self.consumesMediaKey(event) } ?? false
        return consumed ? nil : Unmanaged.passUnretained(event)
    }

    private func recoverDisabledTap() {
        // Our own stop() is reported like a disable by the system. A tap
        // already let go of has nothing to recover.
        guard let tap else { return }
        if drainingNativeKeys {
            // A release may have passed while the tap was disabled.
            nativeOutputKeysHeld.removeAll()
            syncWithPreferences()
        } else if SessionActivity.shared.isActive, AXIsProcessTrusted() {
            CGEvent.tapEnable(tap: tap, enable: true)
        } else {
            syncWithPreferences()
        }
    }

    private func consumesMediaKey(_ event: CGEvent) -> Bool {
        guard tap != nil, let nsEvent = NSEvent(cgEvent: event) else { return false }
        let consumed = routeVolumeKey(nsEvent, event: event)
        if drainingNativeKeys, nativeOutputKeysHeld.values.allSatisfy({ $0 == .unchanged }) {
            drainingNativeKeys = false
            DispatchQueue.main.async { [weak self] in self?.syncWithPreferences() }
        }
        return consumed
    }

    private func routeVolumeKey(_ nsEvent: NSEvent, event: CGEvent) -> Bool {
        if routeMonitorVolume(nsEvent, flags: event.flags) {
            nativeOutputKeysHeld[Int32((nsEvent.data1 >> 16) & 0xffff)] = nil
            return true
        }
        if let consumed = routeNativeOutputKey(nsEvent, event: event) { return consumed }
        guard AppFeature.mixer.isAvailable else { return false }
        if routeNotchVolume(nsEvent, event: event) { return true }
        guard UserDefaults.standard.bool(forKey: DefaultsKey.preciseVolumeRollerEnabled),
              let volumePress = Self.volumePress(fromData1: nsEvent.data1) else {
            return false
        }

        if keyOwnership.leavesToSystem(
            keyCode: volumePress.keyCode, isDown: volumePress.isDown, isRepeat: volumePress.isRepeat,
            option: event.flags.contains(.maskAlternate),
            commandOrControl: !event.flags.isDisjoint(with: [.maskCommand, .maskControl])) {
            return false
        }

        guard volumePress.isDown else { return true }
        guard gate.accepts(volumePress.direction, at: ProcessInfo.processInfo.systemUptime) else {
            return true
        }
        Self.postFineStep(volumePress.keyCode)
        return true
    }

    /// Keep the original HID press together. Only a fresh down can choose this
    /// route; repeats and releases from the island or roller return to their owner.
    private func routeNativeOutputKey(_ nsEvent: NSEvent, event: CGEvent,
                                      at time: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool? {
        let code = Int32((nsEvent.data1 >> 16) & 0xffff)
        guard let key = PreciseVolumeMediaKey(rawValue: code), key != .play else { return nil }
        let state = (nsEvent.data1 >> 8) & 0xff
        guard state == 0x0a || state == 0x0b else { return nil }
        let startsPress = state == 0x0a && nsEvent.data1 & 1 == 0
        if startsPress {
            nativeOutputKeysHeld[code] = nil
            guard AppFeature.mixer.isAvailable, pendingNotchKeys == 0 else { return nil }
            let precise = key.rollerDirection != nil
                && UserDefaults.standard.bool(forKey: DefaultsKey.preciseVolumeRollerEnabled)
            guard precise || (NotchSupport.routes(.volume) && NotchService.shared.showsSystemFeedback),
                  AppVolumeMixer.shared.prefersNativeOutputKey(key) else { return nil }
            let addsFine = precise && event.flags.isDisjoint(with: [.maskAlternate, .maskCommand, .maskControl])
            nativeOutputKeysHeld[code] = addsFine ? .fine : .unchanged
        }
        guard let press = nativeOutputKeysHeld[code] else { return nil }
        if state == 0x0b { nativeOutputKeysHeld[code] = nil }
        if drainingNativeKeys && state == 0x0a && !startsPress && press != .unchanged {
            renewNativeKeyDrain()
        }
        switch press {
        case .unchanged: break
        case .suppressed:
            guard state == 0x0a, !drainingNativeKeys, let direction = key.rollerDirection,
                  gate.accepts(direction, at: time) else { return true }
            // The original down was filtered. Give each accepted repeat a
            // complete fine step; its real release still belongs to this tap.
            event.flags.formUnion([.maskAlternate, .maskShift])
            guard Self.postFineStep(code, preserving: event.flags) else { return true }
        case .fine:
            if state == 0x0a, let direction = key.rollerDirection,
               !gate.accepts(direction, at: time) {
                if startsPress { nativeOutputKeysHeld[code] = .suppressed }
                return true
            }
            event.flags.formUnion([.maskAlternate, .maskShift])
        }
        if state == 0x0a, key != .mute || startsPress { noteNativeVolumeKey(key, flags: event.flags) }
        return press == .suppressed
    }

    private func noteNativeVolumeKey(_ key: PreciseVolumeMediaKey, flags: CGEventFlags) {
        guard AppFeature.mixer.isAvailable, flags.isDisjoint(with: [.maskCommand, .maskControl]),
              !flags.contains(.maskAlternate) || flags.contains(.maskShift) else { return }
        if NotchSupport.routes(.volume), NotchService.shared.showsSystemFeedback {
            NotchService.shared.noteNativeVolumeKey(key)
        }
        AppVolumeMixer.shared.refreshNativeKeyLevelIfUnobserved(key)
    }

    /// Routes a volume press to the monitor the sound plays through, when macOS
    /// cannot set that output's volume. Every other press keeps its path. The
    /// tap only queues the change. All device I/O happens on the DDC queue.
    private func routeMonitorVolume(_ nsEvent: NSEvent, flags: CGEventFlags) -> Bool {
        guard let press = BrightnessSupport.volumeKeyEvent(
            subtype: Int(nsEvent.subtype.rawValue), data1: nsEvent.data1) else { return false }
        let code = Int32((nsEvent.data1 >> 16) & 0xffff)
        if !press.isKeyDown {
            guard monitorVolumeKeysHeld.removeValue(forKey: press.action) != nil else { return false }
            if feedback?.key == code {
                feedback?.released = true
                playFeedbackIfReady()
            }
            return true
        }
        let held = monitorVolumeKeysHeld[press.action]
        if !press.isRepeat {
            monitorVolumeKeysHeld[press.action] = nil
            // A new gesture supersedes a pending monitor click, even when macOS owns it.
            if feedback?.monitorTarget != nil { feedback = nil }
        }
        if press.isRepeat && held == nil { return false }
        guard let fine = BrightnessSupport.volumeKeyFineness(
            option: flags.contains(.maskAlternate), shift: flags.contains(.maskShift),
            commandOrControl: !flags.isDisjoint(with: [.maskCommand, .maskControl])),
              BrightnessService.shared.wantsMonitorVolumeKeys,
              let output = AppVolumeMixer.shared.monitorOutput,
              press.action != .toggleMute || output.canToggleMute else {
            if !press.isRepeat {
                DispatchQueue.main.async { BrightnessService.shared.rescanForUnclaimedVolumeKey() }
            }
            return press.isRepeat && held != nil
        }
        if press.isRepeat, held != output.target || press.action == .toggleMute { return true }
        monitorVolumeKeysHeld[press.action] = output.target
        let action = press.action
        // The precise volume setting applies to the monitor as it does to any
        // other output: wheel bursts are thinned by the same gate and each
        // accepted click takes the fine step.
        let precise = AppFeature.mixer.isAvailable
            && UserDefaults.standard.bool(forKey: DefaultsKey.preciseVolumeRollerEnabled)
        if precise, case let .step(direction) = action,
           !gate.accepts(direction > 0 ? .up : .down, at: ProcessInfo.processInfo.systemUptime) {
            return true
        }
        let target = output.target
        // The monitor's speakers click like the system's own outputs: on
        // release, once the step landed, under the same feedback setting.
        feedbackStep &+= 1
        let step = feedbackStep
        feedback = NotchVolumeKeyGate.playsFeedback(
            setting: UserDefaults.standard.bool(forKey: "com.apple.sound.beep.feedback"),
            option: flags.contains(.maskAlternate), shift: flags.contains(.maskShift))
            ? (code, step, target, false, false) : nil
        DispatchQueue.main.async { [weak self] in
            self?.applyMonitorVolumeKey(action, target: target, fine: fine || precise, step: step)
        }
        return true
    }

    /// Applies a press that routeMonitorVolume claimed. Main thread only, where
    /// the mixer's monitor output and its request path live.
    private func applyMonitorVolumeKey(_ action: BrightnessSupport.VolumeKeyAction,
                                       target: BrightnessSupport.SpeakerTarget, fine: Bool, step: Int) {
        let mixer = AppVolumeMixer.shared
        guard let output = mixer.monitorOutput, output.target == target else {
            if feedback?.step == step { feedback = nil }
            return
        }
        // The click waits for the change to land, whatever the notice showed.
        func settleClick(_ result: AppVolumeMixer.OutputKeyResult) {
            guard feedback?.step == step else { return }
            let applied = result == .applied && mixer.monitorOutput?.target == target
            // Like macOS, the mute key clicks only when it unmutes.
            if applied, action != .toggleMute || mixer.monitorOutput?.muted == false {
                feedback?.applied = true
            } else {
                feedback = nil
            }
            playFeedbackIfReady()
        }
        if action == .toggleMute {
            mixer.requestOutputMuteToggle { result in
                if result == .applied, let confirmed = mixer.monitorOutput, confirmed.target == target {
                    Self.showMonitorFeedback(level: confirmed.volume,
                                             muted: confirmed.muted, displayID: target.displayID)
                }
                settleClick(result)
            }
            return
        }
        // The notice shows the level the key asks for at once, and is put
        // right if the monitor lands somewhere else.
        let prior = monitorFeedbackPreview?.target == target ? monitorFeedbackPreview : nil
        let volume = prior?.volume ?? output.volume
        let muted = prior?.muted ?? output.muted
        let settings = BrightnessService.shared.monitorVolumeKeySettings
        guard case let .step(direction) = action else { return }
        let start = muted == true && direction > 0 ? 0 : volume
        let requested = settings.requestedLevel(from: start, direction: direction, fine: fine)
        let level = min(Double(settings.maximumPercent) / 100,
                        max(Double(settings.minimumPercent) / 100, requested))
        let preview = (volume: level, muted: direction > 0 ? false : level == 0 ? true : muted)
        let outputUID = mixer.currentOutputDeviceUID
        monitorFeedbackRevision &+= 1
        let revision = monitorFeedbackRevision
        monitorFeedbackPreview = (target, preview.volume, preview.muted, revision)
        Self.showMonitorFeedback(level: preview.volume, muted: preview.muted, displayID: target.displayID)
        func landed(_ result: AppVolumeMixer.OutputKeyResult) {
            defer { settleClick(result) }
            guard monitorFeedbackPreview?.revision == revision else { return }
            monitorFeedbackPreview = nil
            guard let confirmed = mixer.monitorOutput, confirmed.target == target else {
                if result != .applied, outputUID != nil, mixer.currentOutputDeviceUID == outputUID {
                    Self.showMonitorFeedback(level: output.volume, muted: output.muted,
                                             displayID: target.displayID)
                }
                return
            }
            if result != .applied || confirmed.volume != preview.volume || confirmed.muted != preview.muted {
                Self.showMonitorFeedback(level: confirmed.volume, muted: confirmed.muted,
                                         displayID: target.displayID)
            }
        }
        mixer.requestOutputStep(level: {
            settings.requestedLevel(from: $0, direction: direction, fine: fine)
        }, raises: direction > 0, completion: landed)
    }

    /// Shows the monitor's level after a key moved it. The island takes the
    /// notice when it can; the brightness overlay is the fallback.
    private static func showMonitorFeedback(level: Double, muted: Bool?, displayID: CGDirectDisplayID) {
        if NotchService.shared.showVolume(level, muted: muted) { return }
        BrightnessOSD.show(displayID: displayID, level: level,
                           kind: muted == true ? .mutedVolume : .volume)
    }

    private func routeNotchVolume(_ nsEvent: NSEvent, event: CGEvent) -> Bool {
        let code = Int32((nsEvent.data1 >> 16) & 0xffff)
        let state = (nsEvent.data1 >> 8) & 0xff
        guard let key = PreciseVolumeMediaKey(rawValue: code), key != .play else { return false }
        let mixer = AppVolumeMixer.shared
        let lifetime = mixer.currentOutputControlLifetime
        // macOS has no volume to move on such an output, and nothing to show
        // for it: these keys are ours with the island or without it.
        let software = mixer.softwareOutput != nil && !mixer.outputIsMonitorSpeakers
        let action = notchKeyGate.handle(
            keyCode: code, state: state, isRepeat: nsEvent.data1 & 1 != 0, outputLifetime: lifetime,
            enabled: software || (NotchSupport.routes(.volume) && NotchService.shared.acceptsSystemFeedback),
            acceptsNewPress: software || NotchService.shared.showsSystemFeedback,
            hasVolume: mixer.systemOutputVolume != nil && !mixer.outputIsMonitorSpeakers,
            hasMute: mixer.systemOutputMuted != nil && !mixer.outputIsMonitorSpeakers,
            option: event.flags.contains(.maskAlternate), shift: event.flags.contains(.maskShift),
            commandOrControl: event.flags.contains(.maskCommand) || event.flags.contains(.maskControl))
        if action == .passThrough { return false }
        if action == .cancelFeedback {
            if feedback?.key == code, feedback?.monitorTarget == nil { feedback = nil }
            return true
        }
        if action == .consume {
            if state == 0x0b, feedback?.key == code {
                feedback?.released = true
                playFeedbackIfReady()
            }
            return true
        }
        let precise = UserDefaults.standard.bool(forKey: DefaultsKey.preciseVolumeRollerEnabled)
        if precise, let direction = key.rollerDirection,
           !gate.accepts(direction, at: ProcessInfo.processInfo.systemUptime) { return true }
        feedbackStep &+= 1
        let step = feedbackStep
        // Like macOS, the mute key clicks only when it unmutes. The toggle
        // follows the output's own reading, so its result decides that below.
        feedback = NotchVolumeKeyGate.playsFeedback(
            setting: UserDefaults.standard.bool(forKey: "com.apple.sound.beep.feedback"),
            option: event.flags.contains(.maskAlternate), shift: event.flags.contains(.maskShift))
            ? (code, step, nil, false, false) : nil
        let fine = precise || (event.flags.contains(.maskAlternate) && event.flags.contains(.maskShift))
        let fallback = event.copy()
        // CoreAudio can wait for a reconnecting device. Never hold the event
        // tap's reply while reading or writing the audio driver.
        pendingNotchKeys += 1
        DispatchQueue.main.async { [weak self] in
            guard mixer.currentOutputControlLifetime == lifetime, !mixer.outputIsMonitorSpeakers else {
                self?.pendingNotchKeys -= 1
                return
            }
            let completion: (AppVolumeMixer.OutputKeyResult) -> Void = { result in
                defer { self?.pendingNotchKeys -= 1 }
                let applied = result == .applied
                if let self, self.feedback?.step == step {
                    // The forwarded native press plays its own feedback.
                    if applied { self.feedback?.applied = true; self.playFeedbackIfReady() }
                    else { self.feedback = nil }
                }
                if result == .fallback, let fallback {
                    if precise, key.rollerDirection != nil {
                        fallback.flags.formUnion([.maskAlternate, .maskShift])
                    }
                    self?.noteNativeVolumeKey(key, flags: fallback.flags)
                    fallback.setIntegerValueField(.eventSourceUserData, value: PreciseVolumeKeyEvents.postedMarker)
                    fallback.post(tap: .cgSessionEventTap)
                    Self.postForwardedRelease(code, flags: fallback.flags)
                }
            }
            // Both keys start from the device's own reading, so the island
            // shows the result once it has been applied. A native fallback
            // publishes its state through the listeners.
            if key == .mute {
                mixer.requestOutputMuteToggle { result in
                    if result == .applied, mixer.systemOutputMuted == true, self?.feedback?.step == step {
                        self?.feedback = nil
                    }
                    completion(result)
                    if result == .applied { Self.showAppliedVolume() }
                }
            } else if mixer.systemOutputVolume != nil {
                let direction = key == .volumeUp ? 1 : -1
                mixer.requestOutputStep(level: {
                    NotchSupport.volumeLevel(current: $0, direction: direction, fine: fine)
                }, completion: { result in
                    completion(result)
                    if result == .applied { Self.showAppliedVolume() }
                })
            } else { completion(.fallback) }
        }
        return true
    }

    /// The island shows the new level. Where it does not, macOS would show its
    /// own overlay, except for an output it has no volume for: that one gets
    /// the overlay a monitor's speakers get.
    private static func showAppliedVolume() {
        guard !NotchService.shared.showCurrentVolume(), let output = AppVolumeMixer.shared.softwareOutput else { return }
        BrightnessOSD.show(displayID: CGMainDisplayID(), level: output.volume,
                           kind: output.muted ? .mutedVolume : .volume)
    }

    /// The click macOS plays after a volume change, under its "Play feedback
    /// when volume is changed" setting.
    static var volumeFeedbackEnabled: Bool {
        UserDefaults.standard.bool(forKey: "com.apple.sound.beep.feedback")
    }

    static func playVolumeFeedback(on deviceUID: String? = nil) {
        guard volumeFeedbackEnabled else { return }
        playVolumeClick(on: deviceUID)
    }

    private static func playVolumeClick(on deviceUID: String? = nil) {
        guard let sound = volumeFeedback else { return }
        sound.stop()
        sound.playbackDeviceIdentifier = deviceUID
        guard sound.playbackDeviceIdentifier == deviceUID else { return }
        sound.playAtOutputLevel()
    }

    private func playFeedbackIfReady() {
        guard let feedback, feedback.applied, feedback.released else { return }
        guard let target = feedback.monitorTarget else {
            self.feedback = nil
            Self.playVolumeClick()
            return
        }
        guard let device = target.deviceID, AppVolumeMixer.shared.monitorOutput?.target == target else {
            self.feedback = nil
            return
        }
        BrightnessService.shared.confirmDefaultOutputUID(for: device) { [weak self] uid in
            guard let self, self.feedback?.step == feedback.step else { return }
            self.feedback = nil
            guard let uid, AppVolumeMixer.shared.monitorOutput?.target == target else { return }
            // Keep playback on the confirmed device if the default changes again.
            Self.playVolumeClick(on: uid)
        }
    }

    private static func postForwardedRelease(_ code: Int32, flags: CGEventFlags) {
        let modifiers = UInt(flags.rawValue) & NSEvent.ModifierFlags.deviceIndependentFlagsMask.rawValue
        let event = NSEvent.otherEvent(with: .systemDefined, location: .zero,
                                      modifierFlags: NSEvent.ModifierFlags(rawValue: 0xB00 | modifiers),
                                      timestamp: 0, windowNumber: 0, context: nil,
                                      subtype: 8, data1: Int(code << 16) | 0xB00, data2: -1)?.cgEvent
        event?.setIntegerValueField(.eventSourceUserData, value: PreciseVolumeKeyEvents.postedMarker)
        event?.post(tap: .cgSessionEventTap)
    }

    private static func volumePress(fromData1 data1: Int) -> (keyCode: Int32,
                                                             direction: PreciseVolumeRollerDirection,
                                                             isDown: Bool,
                                                             isRepeat: Bool)? {
        let keyCode = Int32((data1 >> 16) & 0xffff)
        guard let mediaKey = PreciseVolumeMediaKey(rawValue: keyCode),
              let direction = mediaKey.rollerDirection else { return nil }
        let state = (data1 >> 8) & 0xff
        return (keyCode, direction, state == 0x0a, data1 & 1 != 0)
    }

    @discardableResult
    private static func postFineStep(_ keyCode: Int32, preserving flags: CGEventFlags = []) -> Bool {
        let pair = PreciseVolumeKeyEvents.fineStep(keyCode, preserving: flags)
        guard !pair.isEmpty else { return false }
        pair.forEach { $0.post(tap: .cghidEventTap) }
        return true
    }
}
