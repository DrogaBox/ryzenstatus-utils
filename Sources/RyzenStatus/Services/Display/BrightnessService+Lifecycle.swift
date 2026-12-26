// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import IOKit.graphics
import ObjectiveC.runtime

/// Starting and stopping, the preferences, and what the panel is told.
extension BrightnessService {
    struct PendingWrite {
        let value: Double
        let showOSD: Bool
        let sequence: UInt64
        /// A key step, which a system display eases into like the system's
        /// own keys. Slider drags land at once.
        let smooth: Bool
    }

    struct PendingAudio {
        let target: BrightnessSupport.SpeakerTarget
        let change: BrightnessSupport.SpeakerChange
        let requiresKeys: Bool
        let levelRevision: UInt64?
        let sliderFeedback: SpeakerSliderFeedback.Request?
        let completion: (Bool) -> Void
    }

    /// Session memory for write-only monitors, so their slider does not jump
    /// back to a placeholder between panel openings. Each value remembers
    /// which physical monitor it belonged to: display numbers are handed out
    /// again after a reconnection, and a level saved for one monitor must
    /// never dim whatever inherits its number.
    struct RememberedLevel {
        var value: Double
        var fingerprint: String
    }

    struct GammaTable {
        var red: [CGGammaValue]
        var green: [CGGammaValue]
        var blue: [CGGammaValue]
        var count: UInt32
        /// Which monitor the curve was read from. Display numbers are handed
        /// out again after a reconnection, so this is what stops one
        /// monitor's curve from ever being written to another.
        var fingerprint: String
    }

    /// Identifies the physical monitor behind a display number.
    static func displayFingerprint(_ id: CGDirectDisplayID) -> String {
        "\(CGDisplayVendorNumber(id)):\(CGDisplayModelNumber(id)):\(CGDisplaySerialNumber(id))"
    }

    /// Nil when CoreGraphics names no monitor: zeroes for a connection with
    /// nothing identified on it, all ones for a number no display uses, and
    /// the unknown vendor ('unkn') for a monitor IOKit could not identify.
    static func restorationDisplayFingerprint(_ id: CGDirectDisplayID) -> String? {
        let fingerprint = displayFingerprint(id)
        guard fingerprint != "0:0:0", !fingerprint.contains(String(UInt32.max)),
              !fingerprint.hasPrefix("\(0x756E6B6E):") else { return nil }
        return fingerprint
    }

    /// A remembered level, only if it was saved for the monitor currently
    /// behind this display number. Callers hold the state lock.
    func rememberedLevel(for id: CGDirectDisplayID) -> Double? {
        guard let remembered = lastApplied[id],
              remembered.fingerprint == Self.displayFingerprint(id) else { return nil }
        return remembered.value
    }

    func tapsAreSuspended() -> Bool {
        keyThreadLock.withLock { inputTapsSuspended }
    }

    var keyboardLightBridge: KeyboardLightBridge? { Self.sharedKeyboardLightBridge }

    func syncWithPreferences() {
        let wanted = AppFeature.brightness.isAvailable
            && UserDefaults.standard.bool(forKey: DefaultsKey.brightnessControlEnabled)
        if wanted { start() } else if running { stop(disablingControls: true) }
        // Switching the speaker controls on has to ask the monitors about
        // them, and switching them off has to drop what was found: neither is
        // a topology change, so the scan has to be forced.
        stateLock.lock()
        let needsAudioScan = wanted && running && BrightnessSupport.needsAudioScan(
            wanted: wantsMonitorVolume, scanned: scannedAudio, queued: audioScanQueued)
        if needsAudioScan { audioScanQueued = wantsMonitorVolume }
        stateLock.unlock()
        if !wantsMonitorVolume {
            stateLock.withLock { invalidateSpeakerRoutes(disablingControls: true) }
            cancelPendingAudio()
            if displays.contains(where: { $0.audio != nil }) {
                displays = displays.map { var display = $0; display.audio = nil; return display }
            }
        }
        if needsAudioScan { refresh(force: true) }
        // Knowing which monitor carries the sound is only worth a CoreAudio
        // observer while its speakers are on: the level shown and the keys follow it.
        if running, wantsMonitorVolume { installAudioOutputObserver() } else { removeAudioOutputObserver() }
        AppVolumeMixer.shared.refreshMonitorOutput()
        syncKeyTap()
        syncKeyboardBrightnessHotkeys()
        syncDisplayBrightnessHotkeys()
        PreciseVolumeRollerService.shared.syncWithPreferences()
    }

    private func start() {
        guard !running else { return }
        running = true
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main) { [weak self] _ in
            self?.screensChanged()
        }
        screenUnlockObserver = observeScreenUnlock(in: DistributedNotificationCenter.default())
        installWakeObservers()
        refresh()
    }

    func stop(disablingControls: Bool = false) {
        stateLock.withLock {
            rebuildGeneration += 1
            invalidateSpeakerRoutes(disablingControls: disablingControls)
        }
        tearDownDisplayControls()
    }

    private func tearDownDisplayControls() {
        // Keep the reset guard intact while preferences or feature state
        // changes during the asynchronous permission teardown. The reset
        // owner releases it explicitly through resumeInputTaps().
        keyboardNoticeWork?.cancel(); keyboardNoticeWork = nil
        keyboardLevelWork?.cancel(); keyboardLevelWork = nil
        keyboardDragStart = nil
        removeKeyTap()
        displayBrightnessDecreaseHotkey.unregister()
        displayBrightnessIncreaseHotkey.unregister()
        displayBrightnessShortcutRegistrationFailed = false
        guard running else { return }
        running = false
        systemRouteRechecks = .init()
        removeFunctionKeyTap()
        removeAudioOutputObserver()
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        if let screenUnlockObserver { DistributedNotificationCenter.default().removeObserver(screenUnlockObserver) }
        screenUnlockObserver = nil
        removeWakeObservers()
        rebuildDebounce?.cancel()
        rebuildDebounce = nil
        stateLock.lock()
        rebuildingTopology = nil
        routes = [:]
        pendingLevels = [:]
        pendingContrast = [:]
        speakerLevelRevisions.removeAll()
        scannedAudio = false
        audioScanQueued = nil
        writeSequence = 0
        systemWritesInFlight = []
        lastApplied = [:]
        knownTopology = []
        knownActiveTopology = []
        knownMirrorSources = [:]
        stateLock.unlock()
        cancelPendingAudio()
        workQueue.async { [weak self] in
            self?.pendingSpeakerUnmutes = [:]
            self?.confirmedZeroUnmutes = [:]
            self?.ignoredNativeMutes = [:]
            self?.observedNativeUnmutes = [:]
        }
        ddcPendingSteps = [:]
        pendingDisplayIDs = []
        displayControlFailure = nil
        brightnessOSDSupported = false
        BrightnessOSD.teardown()
        if !displays.isEmpty { displays = [] }
        if !drawableDisplays.isEmpty { drawableDisplays = [] }
        // Queue on the work queue first so this lands AFTER any operation
        // already in flight, then hand the reconfigurations to the main
        // thread, which is the only place they may run (see
        // `configureDisplay`), and put the gamma curves back behind them.
        // Normal app termination uses the synchronous restoration below;
        // gamma also reverts with the process.
        workQueue.async { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.restoreManagedDisplays()
                self.workQueue.async { [weak self] in
                    guard let self else { return }
                    self.restoreAllGamma()
                    self.ddcCommandEnds = [:]
                    Self.log.log("brightness service stopped; displays and gamma restored")
                }
            }
        }
    }

    func publishDisplayNames(_ rows: [BrightnessDisplay], keys: [UInt32: String]) {
        let names = UserDefaults.standard.dictionary(forKey: DefaultsKey.brightnessDisplayNames) as? [String: String] ?? [:]
        let updated = rows.map { row in
            var row = row
            row.nameKey = row.isBuiltIn ? nil : keys[row.id]
            row.customName = row.nameKey.flatMap { names[$0] }
            return row
        }
        if displays != updated { displays = updated }
    }

    func renameDisplay(_ display: BrightnessDisplay, to input: String) {
        guard let key = display.nameKey,
              let index = displays.firstIndex(where: { $0.id == display.id && $0.nameKey == key }) else { return }
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        var names = UserDefaults.standard.dictionary(forKey: DefaultsKey.brightnessDisplayNames) as? [String: String] ?? [:]
        names[key] = name.isEmpty ? nil : name
        UserDefaults.standard.set(names, forKey: DefaultsKey.brightnessDisplayNames)
        displays[index].customName = names[key]
    }

    /// Re-reads every display. Called when the panel section or the Settings
    /// page appears, so the sliders match changes made elsewhere (brightness
    /// keys, System Settings, the monitor's own buttons).
    func refresh(force: Bool = false) {
        guard running, !displayPowerIsSuspended else { return }
        let topology = Self.currentTopology()
        let previousDisplays = displays
        stateLock.lock()
        guard BrightnessSupport.shouldQueueRebuild(topology: topology,
                                                   pending: rebuildingTopology,
                                                   force: force) else {
            stateLock.unlock()
            return
        }
        rebuildGeneration += 1
        let generation = rebuildGeneration
        rebuildingTopology = topology
        stateLock.unlock()
        ddcRetry?.cancel()
        ddcRetry = nil
        var screenNames = Self.localizedScreenNames()
        // A panel mirroring another display has no screen of its own, so the
        // name it had before mirroring started labels its row.
        if let id = screenNames.keys.first(where: { CGDisplayIsBuiltin($0) != 0 }) {
            builtInScreenName = screenNames[id]
        } else if let name = builtInScreenName {
            for id in topology.online where CGDisplayIsBuiltin(id) != 0 { screenNames[id] = name }
        }
        workQueue.async { [weak self] in
            self?.rebuild(generation: generation, previousDisplays: previousDisplays,
                          screenNames: screenNames)
        }
    }

    /// The display names a person sees in System Settings, which is what the
    /// sliders are labelled with. `NSScreen` is main thread only while the
    /// rebuild runs on `workQueue`, so the whole set is read here and carried
    /// into the rebuild rather than looked up from it.
    private static func localizedScreenNames() -> [CGDirectDisplayID: String] {
        var names: [CGDirectDisplayID: String] = [:]
        for screen in NSScreen.screens {
            guard let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")]
                             as? NSNumber)?.uint32Value else { continue }
            names[id] = screen.localizedName
        }
        return names
    }
}
