// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import IOKit.graphics
import ObjectiveC.runtime

/// The brightness keys, on any keyboard.
extension BrightnessService {
    func syncDisplayBrightnessHotkeys() {
        let enabled = running && AppFeature.brightness.isAvailable
            && UserDefaults.standard.bool(forKey: DefaultsKey.displayBrightnessShortcutsEnabled)
        let decrease = GlobalShortcutRole.displayBrightnessDecrease.savedShortcut
        let increase = GlobalShortcutRole.displayBrightnessIncrease.savedShortcut
        let decreaseConflicts = enabled && decrease.conflictsWithSystemShortcut
            && !SystemShortcutTakeover.isTakenOver(GlobalShortcutRole.displayBrightnessDecrease.storageKey)
        let increaseConflicts = enabled && increase.conflictsWithSystemShortcut
            && !SystemShortcutTakeover.isTakenOver(GlobalShortcutRole.displayBrightnessIncrease.storageKey)
        let decreaseRegistered = displayBrightnessDecreaseHotkey.sync(
            enabled: enabled && !decreaseConflicts, shortcut: decrease,
            storageKey: GlobalShortcutRole.displayBrightnessDecrease.storageKey)
        let increaseRegistered = displayBrightnessIncreaseHotkey.sync(
            enabled: enabled && !increaseConflicts, shortcut: increase,
            storageKey: GlobalShortcutRole.displayBrightnessIncrease.storageKey)
        displayBrightnessShortcutRegistrationFailed = decreaseConflicts || increaseConflicts
            || !(decreaseRegistered && increaseRegistered)
    }

    func stepDisplayBrightness(delta: Double) {
        guard running, AppFeature.brightness.isAvailable, SessionActivity.shared.isActive,
              UserDefaults.standard.bool(forKey: DefaultsKey.displayBrightnessShortcutsEnabled)
        else { return }
        let pointer = NSEvent.mouseLocation
        let pointerDisplay = NSScreen.screens.first { NSMouseInRect(pointer, $0.frame, false) }
            .flatMap { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value }
        let eligible = Set(displays.filter { $0.isActive && $0.method != nil
            && !pendingDisplayIDs.contains($0.id) }.map(\.id))
        guard let id = BrightnessSupport.shortcutDisplay(
            followsPointer: UserDefaults.standard.bool(forKey: DefaultsKey.brightnessKeysEnabled),
            pointerDisplay: pointerDisplay, primaryDisplay: CGMainDisplayID(), eligible: eligible),
              let method = displays.first(where: { $0.id == id })?.method else { return }
        step(id, method: method, delta: keyStep.limited(delta),
             showOSD: UserDefaults.standard.bool(forKey: DefaultsKey.brightnessOSDEnabled))
    }

    /// Read at each press, like the other key options.
    private var keyStep: BrightnessSupport.KeyStep {
        .sanitized(UserDefaults.standard.string(forKey: DefaultsKey.brightnessKeyStep))
    }


    func syncKeyTap() {
        guard !tapsAreSuspended() else { return }
        let defaults = UserDefaults.standard
        let wantsKeyRouting = defaults.bool(forKey: DefaultsKey.brightnessKeysEnabled)
        // An island away in full screen, or set to stay hidden until hover
        // without showing activity, shows no notices while closed, so its
        // keys keep the system's own feedback. The plain key tap runs on its
        // own thread and keeps this sample; the island asks for a new one
        // when full screen hides it.
        let wantsBrightnessOSD = BrightnessSupport.overlayReplacesNative(
            overlayEnabled: defaults.bool(forKey: DefaultsKey.brightnessOSDEnabled),
            islandRoutes: NotchSupport.routes(.brightness),
            islandShowsNotices: NotchService.shared.acceptsSystemFeedback
                && !NotchSupport.hidesNoticesUntilHover(in: defaults)) && brightnessOSDSupported
        let wantsKeyboardLight = NotchSupport.routes(.keyboardLight) && keyboardLightBridge != nil
        if !wantsKeyboardLight || !SessionActivity.shared.isActive {
            keyboardNoticeWork?.cancel(); keyboardNoticeWork = nil
        }
        let keyStep = self.keyStep
        let wantsFinerSteps = keyStep != .standard
        let wanted = SessionActivitySupport.tapShouldRun(
            featureWanted: (running && (wantsKeyRouting || wantsBrightnessOSD || wantsFinerSteps))
                || wantsKeyboardLight,
            accessibilityGranted: AXIsProcessTrusted(),
            sessionIsActive: SessionActivity.shared.isActive)
        if wanted { installKeyTap() } else { removeKeyTap() }
        // Other keyboards send brightness as plain key presses. Their
        // keystroke tap is only earned when this app answers a brightness key
        // instead of the system: the pointer decides the target, an overlay
        // or the island stands in for the system's own, or a finer step.
        if wanted, running, BrightnessSupport.answersPlainBrightnessKeys(followsPointer: wantsKeyRouting,
                                                                          overlayReplacesNative: wantsBrightnessOSD,
                                                                          finerSteps: wantsFinerSteps) {
            let hotKeys = UserDefaults(suiteName: "com.apple.symbolichotkeys")?
                .dictionary(forKey: "AppleSymbolicHotKeys")
            let adjusts = BrightnessSupport.functionKeysAdjustBrightness(symbolicHotKeys: hotKeys)
            let overlayReplaces = wantsBrightnessOSD
            let systemTarget = systemKeyTarget?.id
            keyThreadLock.withLock {
                functionKeysAdjustBrightness = adjusts
                overlayReplacesNativeOSD = overlayReplaces
                functionKeysFollowPointer = wantsKeyRouting
                functionKeySystemTarget = systemTarget
                functionKeyStep = keyStep
            }
            installFunctionKeyTap()
        } else {
            removeFunctionKeyTap()
        }
    }

    /// The display the system's own brightness keys move: the built-in panel,
    /// or in clamshell mode a display on the same system pipeline.
    private var systemKeyTarget: BrightnessDisplay? {
        displays.first(where: { $0.isBuiltIn && $0.isActive && $0.method == .system })
            ?? displays.first(where: { $0.isActive && $0.method == .system })
    }

    private func installKeyTap() {
        guard !tapsAreSuspended(), keyTap == nil else { return }
        let systemDefined = CGEventType(rawValue: CleaningSystemKeyEvent.systemDefinedEventTypeRawValue)!
        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let service = Unmanaged<BrightnessService>.fromOpaque(userInfo).takeUnretainedValue()
            return service.receiveKeyEvent(type: type, event: event)
        }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                          place: .headInsertEventTap,
                                          options: .defaultTap,
                                          eventsOfInterest: CGEventMask(1 << systemDefined.rawValue),
                                          callback: callback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque())
        else { return }
        keyTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        keyTapSource = source
        if let source { MediaKeyTapRunLoop.add(source) }
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    func removeKeyTap() {
        guard let tap = keyTap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        if let keyTapSource {
            MediaKeyTapRunLoop.remove(keyTapSource, invalidating: tap)
        } else {
            CFMachPortInvalidate(tap)
        }
        keyTapSource = nil
        keyTap = nil
        keyOwnership = BrightnessSupport.BrightnessKeyOwnership()
        swallowedMediaKeys.removeAll()
    }


    /// Stops only the media-key and ordinary-function-key event taps before a
    /// permission reset. This intentionally leaves display routes, observers,
    /// OSD state, disabled displays and gamma curves untouched. The guard
    /// keeps session/rebuild callbacks from bringing either tap back while
    /// the reset is in progress. MUST run on the main thread.
    func suspendInputTaps() {
        keyThreadLock.withLock { inputTapsSuspended = true }
        removeKeyTap()
        removeFunctionKeyTap()
    }

    /// Ends the reset-only guard after TCC work has completed (or an
    /// uninstall aborts before TCC is touched), then lets the normal
    /// preference and permission checks decide whether to reinstall the taps.
    /// MUST run on the main thread.
    func resumeInputTaps() {
        keyThreadLock.withLock { inputTapsSuspended = false }
        syncKeyTap()
    }

    private func installFunctionKeyTap() {
        let thread = keyThreadLock.withLock { () -> Thread? in
            guard !inputTapsSuspended else { return nil }
            if functionKeyThread != nil {
                if shouldStopFunctionKeyThread { pendingFunctionKeyRestart = true }
                return nil
            }
            shouldStopFunctionKeyThread = false
            pendingFunctionKeyRestart = false
            let thread = Thread { [weak self] in self?.runFunctionKeyTap() }
            thread.name = "RyzenStatus Brightness Keys"
            thread.qualityOfService = .userInteractive
            functionKeyThread = thread
            return thread
        }
        thread?.start()
    }

    func removeFunctionKeyTap() {
        let snapshot = keyThreadLock.withLock {
            () -> (runLoop: CFRunLoop?, tap: CFMachPort?, threadExists: Bool) in
            shouldStopFunctionKeyThread = true
            pendingFunctionKeyRestart = false
            swallowedKeyCodes.removeAll()
            return (functionKeyRunLoop, functionKeyTap, functionKeyThread != nil)
        }
        if let tap = snapshot.tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let runLoop = snapshot.runLoop {
            CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) {
                CFRunLoopStop(runLoop)
            }
            CFRunLoopWakeUp(runLoop)
        } else if !snapshot.threadExists {
            keyThreadLock.withLock {
                shouldStopFunctionKeyThread = false
                functionKeyThread = nil
            }
        }
    }

    private func runFunctionKeyTap() {
        autoreleasepool {
            let runLoop = CFRunLoopGetCurrent()
            keyThreadLock.withLock { functionKeyRunLoop = runLoop }
            let stopBeforeCreating = keyThreadLock.withLock { shouldStopFunctionKeyThread }
            guard !stopBeforeCreating else {
                if clearFunctionKeyThread() { installFunctionKeyTap() }
                return
            }
            let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
                | CGEventMask(1 << CGEventType.keyUp.rawValue)
            guard let tap = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: { _, type, event, userInfo in
                    guard let userInfo else { return Unmanaged.passUnretained(event) }
                    let service = Unmanaged<BrightnessService>.fromOpaque(userInfo)
                        .takeUnretainedValue()
                    return service.routeFunctionKey(type: type, event: event)
                },
                userInfo: Unmanaged.passUnretained(self).toOpaque()
            ) else {
                _ = clearFunctionKeyThread()
                return
            }
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            keyThreadLock.withLock { functionKeyTap = tap }
            CFRunLoopAddSource(runLoop, source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            if keyThreadLock.withLock({ shouldStopFunctionKeyThread }) {
                CGEvent.tapEnable(tap: tap, enable: false)
            } else {
                CFRunLoopRun()
            }
            CGEvent.tapEnable(tap: tap, enable: false)
            CFRunLoopRemoveSource(runLoop, source, .commonModes)
            CFMachPortInvalidate(tap)
            if clearFunctionKeyThread() { installFunctionKeyTap() }
        }
    }

    private func clearFunctionKeyThread() -> Bool {
        keyThreadLock.withLock {
            let restart = pendingFunctionKeyRestart
            functionKeyTap = nil
            functionKeyRunLoop = nil
            functionKeyThread = nil
            shouldStopFunctionKeyThread = false
            pendingFunctionKeyRestart = false
            swallowedKeyCodes.removeAll()
            return restart
        }
    }

    /// Runs on the tap thread. The window server holds every keystroke in the
    /// session until this returns, so anything that is not one of the four
    /// brightness codes leaves immediately, and nothing here reads state that
    /// belongs to the main thread: the target display comes from the display
    /// server and the route from behind the state lock.
    private func routeFunctionKey(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let shouldSync = keyThreadLock.withLock { () -> Bool in
                guard SessionActivity.shared.isActive, AXIsProcessTrusted(),
                      !shouldStopFunctionKeyThread, let tap = functionKeyTap else {
                    return true
                }
                guard !inputTapsSuspended else { return false }
                // Keep the lock through the enable so a main-thread suspend
                // cannot disable the tap and then lose a race to re-enable it.
                CGEvent.tapEnable(tap: tap, enable: true)
                return false
            }
            if shouldSync {
                DispatchQueue.main.async { [weak self] in self?.syncKeyTap() }
            }
            return Unmanaged.passUnretained(event)
        }
        guard !tapsAreSuspended() else {
            return Unmanaged.passUnretained(event)
        }
        guard type == .keyDown || type == .keyUp else {
            return Unmanaged.passUnretained(event)
        }
        let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
        guard BrightnessSupport.isBrightnessKeyCode(keyCode) else {
            return Unmanaged.passUnretained(event)
        }
        // A release is consumed only when its press was, so the system never
        // receives half a key.
        guard type == .keyDown else {
            let consumed = keyThreadLock.withLock { swallowedKeyCodes.remove(keyCode) != nil }
            return consumed ? nil : Unmanaged.passUnretained(event)
        }

        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        let consumed = keyThreadLock.withLock {
            if !isRepeat { swallowedKeyCodes.remove(keyCode) }
            return swallowedKeyCodes.contains(keyCode)
        }
        // Never take over a native held key after the pointer, routes or
        // island visibility changes. Its release still belongs to macOS.
        if isRepeat, !consumed { return Unmanaged.passUnretained(event) }
        let (adjusts, keyStep) = keyThreadLock.withLock { (functionKeysAdjustBrightness, functionKeyStep) }
        let modifiers = event.flags.intersection([.maskCommand, .maskControl,
                                                  .maskAlternate, .maskShift])
        guard let press = BrightnessSupport.brightnessFunctionKeyEvent(
            keyCode: keyCode,
            isKeyDown: true,
            isRepeat: isRepeat,
            hasModifiers: !modifiers.isEmpty,
            functionKeysAdjustBrightness: adjusts)
        else { return consumed ? nil : Unmanaged.passUnretained(event) }
        // A press the system performs itself still takes a finer step, as
        // the system's own quarter steps. Modified presses never got here.
        func leaveToSystem() -> Unmanaged<CGEvent>? {
            guard let count = keyStep.systemQuarterSteps else {
                return consumed ? nil : Unmanaged.passUnretained(event)
            }
            keyThreadLock.withLock { _ = swallowedKeyCodes.insert(keyCode) }
            let increase = press.delta > 0
            DispatchQueue.main.async { Self.postSystemQuarterSteps(increase: increase, count: count) }
            return nil
        }

        let (followsPointer, systemTarget, overlayReplacesNative) = keyThreadLock.withLock {
            (functionKeysFollowPointer, functionKeySystemTarget, overlayReplacesNativeOSD)
        }
        var pointerDisplay: CGDirectDisplayID = 0
        var matched: UInt32 = 0
        let underPointer = followsPointer
            && CGGetDisplaysWithPoint(event.location, 1, &pointerDisplay, &matched) == .success && matched > 0
        guard let displayID = BrightnessSupport.plainKeyTarget(followsPointer: followsPointer,
                                                               pointerDisplay: underPointer ? pointerDisplay : nil,
                                                               systemTarget: systemTarget)
        else { return leaveToSystem() }

        stateLock.lock()
        let route = routes[displayID]
        stateLock.unlock()
        guard let route, followsPointer || route.method == .system else { return leaveToSystem() }
        if route.method == .system {
            // Same rule the media keys follow, so both kinds of keyboard
            // behave alike: the built-in panel keeps the system's own handling
            // and its animation unless the app's own overlay replaces it, and
            // every other system-routed display has to be stepped here,
            // because the system only ever moves its native target.
            guard BrightnessSupport.stepsSystemRoutedDisplay(
                followsPointer: followsPointer,
                displayIsBuiltIn: CGDisplayIsBuiltin(displayID) != 0,
                overlayReplacesNative: overlayReplacesNative
            ), BrightnessBridge.setBrightness != nil else {
                return leaveToSystem()
            }
        }
        keyThreadLock.withLock { _ = swallowedKeyCodes.insert(keyCode) }
        DispatchQueue.main.async { [weak self] in
            self?.applyKeyStep(press, to: displayID, method: route.method)
        }
        return nil
    }

    /// The actual step, always on the main thread, shared by both key paths.
    func applyKeyStep(_ press: BrightnessSupport.BrightnessKeyEvent,
                              to displayID: CGDirectDisplayID,
                              method: BrightnessDisplay.Method) {
        // The island shows the step on its own; the overlay needs its option.
        let showOSD = UserDefaults.standard.bool(forKey: DefaultsKey.brightnessOSDEnabled)
        step(displayID, method: method, delta: keyStep.limited(press.delta), showOSD: showOSD)
    }

    /// One brightness key press sent on as the system's own Option-Shift
    /// quarter steps: the system moves its display and shows its usual
    /// feedback, only in finer steps. Main thread only.
    private static func postSystemQuarterSteps(increase: Bool, count: Int) {
        for event in BrightnessSupport.systemQuarterStepEvents(increase: increase, count: count) {
            event.post(tap: .cgSessionEventTap)
        }
    }

    /// Moves a display one step from where it actually is.
    ///
    /// A step is only as good as the value it starts from, and a remembered
    /// one goes out of date on its own: the monitor has buttons of its own,
    /// and its level is read once when the routes are built, which can be a
    /// moment when the panel answers badly. Starting from a stale value and
    /// writing the result is what threw a monitor sitting at 80% down to one
    /// step above nothing. So a step that follows a pause asks
    /// the monitor where it is first, exactly as the system-routed path
    /// already did; steps in a burst keep using the running value, so holding
    /// a key stays smooth and does not put a read between every press.
    func step(_ displayID: CGDirectDisplayID,
                      method: BrightnessDisplay.Method,
                      delta: Double,
                      showOSD: Bool) {
        let display = displays.first(where: { $0.id == displayID })
        let cached = display?.brightness
        if method == .system {
            guard let current = currentSystemBrightness(for: displayID, fallback: cached) else { return }
            commitStep(from: current, delta: delta, to: displayID, method: method, showOSD: showOSD)
            return
        }
        stateLock.lock()
        let known = levelKnownAt[displayID]
        let route = routes[displayID]
        stateLock.unlock()
        // A route can change before its new slider scale reaches the main
        // thread. Wait for that publication instead of stepping the old scale.
        guard route?.method == method, display?.method == method else { return }
        // The preference changes before the queued rebuild replaces DDC.
        // Keys in that gap must not start another hardware-scale step.
        if route?.method == .ddc, let pathKey = route?.ddcPathKey,
           forcedSoftwarePaths().contains(pathKey) { return }
        let fresh = BrightnessSupport.trustsRememberedLevel(lastKnownAt: known, now: Date(),
                                                            window: Self.levelTrustWindow)
        // Gamma dimming is this app's own doing, so the remembered value is
        // the truth by construction and there is nothing to ask.
        guard method == .ddc, let route, route.ddcReadable, !fresh,
              (!route.extendedDimming || (cached ?? 1) >= BrightnessSupport.extendedDimmingRange),
              let service = route.service else {
            guard let current = cached else { return }
            commitStep(from: current, delta: delta, to: displayID, method: method, showOSD: showOSD)
            return
        }
        // A press that lands while the monitor is being read joins the step
        // that read is about to commit. Starting a second read instead would
        // begin from the same value the first press has not written yet, and
        // two taps would move the monitor a single step.
        if var pending = ddcPendingSteps[displayID] {
            pending.delta += delta
            ddcPendingSteps[displayID] = pending
            return
        }
        let request = UUID()
        ddcPendingSteps[displayID] = (request, 0)
        // Reading a monitor takes long enough to be felt, so it happens off
        // the main thread and the step follows the answer.
        workQueue.async { [weak self] in
            guard let self else { return }
            let probe = self.ddcProbe(BrightnessSupport.luminanceCode, for: displayID, service: service,
                                      chip: route.chipAddress)
            if case let .replied(value, _) = probe {
                // Writes share this queue with the read. Remember the hardware
                // answer before the step is queued, so an external adjustment
                // cannot make a necessary write look like a duplicate.
                self.stateLock.lock()
                if self.routes[displayID]?.method == route.method,
                   self.routes[displayID]?.ddcPathKey == route.ddcPathKey,
                   self.routes[displayID]?.extendedDimming == route.extendedDimming {
                    self.routes[displayID]?.lastDDCValue = value
                }
                self.stateLock.unlock()
                self.forgetWriteOnlyDDCPath(route.ddcPathKey)
            } else {
                if case .writeOnly = probe {
                    self.rememberWriteOnlyDDCPath(route.ddcPathKey)
                }
                self.stateLock.lock()
                if self.routes[displayID]?.method == route.method,
                   self.routes[displayID]?.ddcPathKey == route.ddcPathKey {
                    self.routes[displayID]?.ddcReadable = false
                    self.routes[displayID]?.lastDDCValue = nil
                }
                self.stateLock.unlock()
                Self.log.log("ddc reads stopped answering for display \(displayID); future steps will write only")
            }
            DispatchQueue.main.async {
                // A dimming choice cancels the old read even before the
                // rebuild runs. Its late reply must not consume a newer read.
                guard self.ddcPendingSteps[displayID]?.request == request,
                      let pending = self.ddcPendingSteps.removeValue(forKey: displayID) else { return }
                let queued = pending.delta
                var current = cached
                self.stateLock.lock()
                let superseded = self.levelKnownAt[displayID] != known
                let routeChanged = self.routes[displayID]?.method != route.method
                    || self.routes[displayID]?.ddcPathKey != route.ddcPathKey
                    || self.routes[displayID]?.extendedDimming != route.extendedDimming
                self.stateLock.unlock()
                guard !routeChanged else { return }
                if superseded {
                    // A level set while the monitor was being read is newer than the read.
                    current = self.displays.first(where: { $0.id == displayID })?.brightness ?? cached
                } else if case let .replied(value, maximum) = probe {
                    let hardware = BrightnessSupport.normalized(
                        current: value, maximum: BrightnessSupport.sanitizedMaximum(maximum))
                    let level = route.extendedDimming
                        ? BrightnessSupport.extendedDimmingLevel(
                            hardware: hardware, remembered: nil, pictureDimmed: false)
                        : hardware
                    Self.log.log("display \(displayID) reads \(level) before stepping")
                    current = level
                    if let index = self.displays.firstIndex(where: { $0.id == displayID }) {
                        self.displays[index].brightness = level
                    }
                }
                guard let current else { return }
                self.commitStep(from: current, delta: delta + queued, to: displayID,
                                method: method, showOSD: showOSD)
            }
        }
    }

    private func commitStep(from current: Double,
                            delta: Double,
                            to displayID: CGDirectDisplayID,
                            method: BrightnessDisplay.Method,
                            showOSD: Bool) {
        let stepped = BrightnessSupport.steppedBrightness(current, delta: delta)
        Self.log.log("key step display \(displayID) route \(String(describing: method), privacy: .public) \(current) to \(stepped)")
        setBrightness(stepped, for: displayID, showOSD: showOSD, smooth: true)
    }

    /// Runs on the media key thread. The event type this tap asks for also
    /// arrives with every mouse click, so anything but a real media key leaves
    /// here at once; a key is decided on the main thread, where the displays
    /// and the island live.
    private func receiveKeyEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            PointerTapQuestion.tell { [weak self] in self?.recoverDisabledKeyTap() }
            return Unmanaged.passUnretained(event)
        }
        guard SystemDefinedKeys.isMediaKey(event) else { return Unmanaged.passUnretained(event) }
        let passes = PointerTapQuestion.ask { self.handleKeyEvent(event) != nil } ?? true
        return passes ? Unmanaged.passUnretained(event) : nil
    }

    private func recoverDisabledKeyTap() {
        // Our own removal is reported like a disable by the system. A tap
        // already let go of has nothing to recover.
        guard !tapsAreSuspended(), let keyTap else { return }
        if SessionActivity.shared.isActive, AXIsProcessTrusted() {
            CGEvent.tapEnable(tap: keyTap, enable: true)
        } else {
            syncKeyTap()
        }
    }

    /// Routes a handled brightness key press to the pointer display when that
    /// option is on, otherwise replacing only the system target's overlay.
    /// Both halves are swallowed so the system never performs the same step.
    /// With a finer step, a press left to the system becomes its own quarter
    /// steps instead.
    private func handleKeyEvent(_ event: CGEvent) -> Unmanaged<CGEvent>? {
        guard !tapsAreSuspended(), keyTap != nil,
              let nsEvent = NSEvent(cgEvent: event) else { return Unmanaged.passUnretained(event) }
        if BrightnessSupport.isKeyboardLightPress(subtype: Int(nsEvent.subtype.rawValue), data1: nsEvent.data1) {
            let modifiers = nsEvent.modifierFlags
            if modifiers.intersection([.command, .control]).isEmpty,
               !modifiers.contains(.option) || modifiers.contains(.shift) {
                scheduleKeyboardLightNotice()
            }
            return Unmanaged.passUnretained(event)
        }
        // The quarter steps this app sends on below belong to the system.
        guard event.getIntegerValueField(.eventSourceUserData) != BrightnessSupport.systemQuarterStepMarker else {
            return Unmanaged.passUnretained(event)
        }
        guard running, let press = BrightnessSupport.brightnessKeyEvent(subtype: Int(nsEvent.subtype.rawValue),
                                                               data1: nsEvent.data1)
        else { return Unmanaged.passUnretained(event) }
        let owner = keyOwnership.owner(
            of: press,
            option: event.flags.contains(.maskAlternate),
            shift: event.flags.contains(.maskShift),
            commandOrControl: !event.flags.isDisjoint(with: [.maskCommand, .maskControl]))
        let increases = press.delta > 0
        guard press.isKeyDown else {
            return swallowedMediaKeys.remove(increases) != nil ? nil : Unmanaged.passUnretained(event)
        }
        if !press.isRepeat { swallowedMediaKeys.remove(increases) }
        let consumed = swallowedMediaKeys.contains(increases)
        if press.isRepeat, !consumed { return Unmanaged.passUnretained(event) }
        guard case .app(let ownedDelta) = owner
        else { return Unmanaged.passUnretained(event) }

        let defaults = UserDefaults.standard
        let followsPointer = defaults.bool(forKey: DefaultsKey.brightnessKeysEnabled)
        let showsOverlay = defaults.bool(forKey: DefaultsKey.brightnessOSDEnabled)
        let keyStep = self.keyStep
        let delta = keyStep.limited(ownedDelta)
        // A press left to the system still takes a finer step, as the
        // system's own quarter steps, and both of its halves are replaced.
        func leaveToSystem() -> Unmanaged<CGEvent>? {
            guard let count = BrightnessSupport.systemQuarterSteps(
                for: keyStep, command: event.flags.contains(.maskCommand),
                control: event.flags.contains(.maskControl),
                option: event.flags.contains(.maskAlternate))
            else { return consumed ? nil : Unmanaged.passUnretained(event) }
            swallowedMediaKeys.insert(increases)
            Self.postSystemQuarterSteps(increase: increases, count: count)
            return nil
        }
        // Keys are decided on the main thread, so every press asks the island
        // whether it shows notices right now.
        let wantsBrightnessOSD = BrightnessSupport.overlayReplacesNative(
            overlayEnabled: showsOverlay, islandRoutes: NotchSupport.routes(.brightness),
            islandShowsNotices: NotchService.shared.showsSystemFeedback)
        let displayID: CGDirectDisplayID
        if followsPointer {
            let pointer = NSEvent.mouseLocation
            guard let screen = NSScreen.screens.first(where: {
                NSMouseInRect(pointer, $0.frame, false)
            }), let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")]
                           as? NSNumber)?.uint32Value else {
                return leaveToSystem()
            }
            displayID = id
        } else if wantsBrightnessOSD, let systemTarget = systemKeyTarget {
            // With pointer routing off, keep the native target. In clamshell
            // mode this can be a system-managed external display.
            displayID = systemTarget.id
        } else {
            return leaveToSystem()
        }

        stateLock.lock()
        let route = routes[displayID]
        stateLock.unlock()
        guard let route else { return leaveToSystem() }
        if route.method == .system {
            // The system's own key handling only ever steps its native
            // target, never the display under the pointer, so a pointer
            // routed press on a system-routed external display (Apple
            // pipeline monitors, or any display in clamshell mode) is
            // stepped here instead of passed through.
            // The published list can lag a rebuild by a beat; resolve the
            // panel kind from the display server so a press never lands on
            // the wrong side of the built-in check.
            let isBuiltIn = displays.first(where: { $0.id == displayID })?.isBuiltIn
                ?? (CGDisplayIsBuiltin(displayID) != 0)
            guard BrightnessSupport.stepsSystemRoutedDisplay(
                followsPointer: followsPointer,
                displayIsBuiltIn: isBuiltIn,
                overlayReplacesNative: wantsBrightnessOSD && brightnessOSDSupported
            ), BrightnessBridge.setBrightness != nil else {
                // The built-in panel keeps the system's native brightness
                // handling and animation unless the overlay replaces it.
                return leaveToSystem()
            }
            swallowedMediaKeys.insert(increases)
            if let current = currentSystemBrightness(
                for: displayID,
                fallback: displays.first(where: { $0.id == displayID })?.brightness
            ) {
                let stepped = BrightnessSupport.steppedBrightness(current, delta: delta)
                Self.log.log("key step display \(displayID) route system \(current) to \(stepped)")
                setBrightness(stepped, for: displayID, showOSD: showsOverlay, smooth: true)
            }
            // Both halves are replaced so the system never draws a second OSD.
            return nil
        }
        guard followsPointer else {
            return leaveToSystem()
        }
        swallowedMediaKeys.insert(increases)
        step(displayID, method: route.method, delta: delta, showOSD: showsOverlay)
        return nil
    }

    private func currentSystemBrightness(for id: CGDirectDisplayID,
                                         fallback: Double?) -> Double? {
        stateLock.lock()
        let queued = pendingLevels[id]?.value
        let requested = systemWritesInFlight.contains(id) ? rememberedLevel(for: id) : nil
        stateLock.unlock()
        if let queued { return queued }
        if let requested { return requested }
        // Same reason as the rebuild: a sleeping panel answers a number it
        // cannot honour, so the last value known good is the better base.
        var live: Float = -1
        if CGDisplayIsAsleep(id) == 0, let read = BrightnessBridge.getBrightness,
           read(id, &live) == 0, live >= 0, live <= 1 {
            return Double(live)
        }
        return fallback
    }
}
