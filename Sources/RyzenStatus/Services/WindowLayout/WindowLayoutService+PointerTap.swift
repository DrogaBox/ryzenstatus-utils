// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import ApplicationServices
import CoreGraphics
import QuartzCore

/// The one event tap that the snap and the gesture share.
extension WindowLayoutService {
    func syncPointerTap(for demand: WindowLayoutPointerDemand) {
        guard !demand.isEmpty else {
            stopPointerTap()
            return
        }
        guard registeredPointerDemand != demand else {
            pointerTapDemand = demand
            return
        }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: demand.eventMask,
            callback: { proxy, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let service = Unmanaged<WindowLayoutService>.fromOpaque(userInfo).takeUnretainedValue()
                return service.receivePointerEvent(proxy: proxy, type: type, event: event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ), let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            // Keep an existing gesture alive when its replacement cannot be installed.
            // A disabled feature stops receiving events even if its old mask is broader.
            pointerTapDemand = registeredPointerDemand.intersection(demand)
            if pointerTapDemand.isEmpty { stopPointerTap() }
            return
        }

        stopPointerTap()
        registeredPointerDemand = demand
        pointerTapDemand = demand
        pointerTap = tap
        pointerTapSource = source
        PointerTapRunLoop.add(source)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    func stopPointerTap() {
        if let pointerTap {
            CGEvent.tapEnable(tap: pointerTap, enable: false)
        }
        if let pointerTapSource {
            PointerTapRunLoop.remove(pointerTapSource, invalidating: pointerTap)
        }
        pointerTapSource = nil
        pointerTap = nil
        registeredPointerDemand = []
        pointerTapDemand = []
    }

    /// Runs on the pointer thread. Every click and drag on the Mac comes
    /// through here while either feature is on, so an ordinary one is settled
    /// from the copies behind `pointerRouteLock`. Only a press with the
    /// gesture's keys held, and the rest of a press already taken, wait for the
    /// main thread.
    private func receivePointerEvent(proxy: CGEventTapProxy,
                                     type: CGEventType,
                                     event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            PointerTapQuestion.tell { [weak self] in self?.recoverDisabledPointerTap() }
            return Unmanaged.passUnretained(event)
        }
        let (demand, holdsPress) = pointerRouteLock.withLock { (routedDemand, holdsGesturePress) }
        // The press the gesture gave back to the system, or one this app
        // posted. Looking at it again would take it right back and never let go.
        let isOwn = event.getIntegerValueField(.eventSourceUserData) == Self.syntheticEventMarker
            || event.getIntegerValueField(.eventSourceUnixProcessID) == Self.ownProcessID
        guard !isOwn else { return Unmanaged.passUnretained(event) }

        let watchesGesture = demand.contains(.gesture) && WindowLayoutPointerDemand.gesture.observes(type)
        let startsGesture = watchesGesture && Self.gestureChord(type: type, flags: event.flags) != nil
        // Edge snapping observes the press and release even when the gesture takes
        // custody. They cancel the previous drag and delimit macOS Option tiling.
        if demand.contains(.edgeSnap), WindowLayoutPointerDemand.edgeSnap.observes(type) {
            observeEdgeSnapEvent(type: type, event: event, startsGesture: startsGesture)
        }
        guard watchesGesture, holdsPress || startsGesture else { return Unmanaged.passUnretained(event) }

        // A press already held has to be settled however long that takes, or
        // the app would get half a click. A fresh one can still go to it whole.
        let limit = holdsPress ? nil : PointerTapQuestion.pressLimit
        guard let answer = PointerTapQuestion.ask(within: limit, {
            self.handleGestureEvent(type: type, event: event)
        }) else { return Unmanaged.passUnretained(event) }
        // Posted through the tap it is leaving, which places it ahead of the
        // event this callback is about to return.
        answer.replay?.tapPostEvent(proxy)
        return answer.isConsumed ? nil : Unmanaged.passUnretained(event)
    }

    private func recoverDisabledPointerTap() {
        // Our own stopPointerTap() is reported like a disable by the system. A
        // tap already let go of has nothing to recover.
        guard let pointerTap else { return }
        if pointerTapDemand.contains(.edgeSnap) { cancelEdgeSnapTracking() }
        if pointerTapDemand.contains(.gesture) { gestureTapWasDisabled() }
        if SessionActivity.shared.isActive, AXIsProcessTrusted() {
            CGEvent.tapEnable(tap: pointerTap, enable: true)
        } else {
            syncWithPreferences()
        }
    }

    func publishGestureCustody() {
        let holds = activeGesture != nil || pendingGesture != nil
        pointerRouteLock.withLock { holdsGesturePress = holds }
    }

    /// The idle observer can never delay input. It passively watches chords
    /// and their cancelling input, cannot alter them, and defers all UI and
    /// Accessibility work until after its callback has returned.
    @discardableResult
    func startDirectionalModifierTap() -> Bool {
        guard directionalModifierTap == nil else { return true }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: WindowDirectionalModifierTapSupport.options,
            eventsOfInterest: WindowDirectionalModifierTapSupport.eventMask,
            callback: { _, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let service = Unmanaged<WindowLayoutService>.fromOpaque(userInfo).takeUnretainedValue()
                return service.observeDirectionalModifierEvent(type: type, event: event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return false }

        directionalModifierTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        directionalModifierTapSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    func stopDirectionalModifierTap() {
        if let directionalModifierTapSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), directionalModifierTapSource, .commonModes)
        }
        directionalModifierTapSource = nil
        if let directionalModifierTap {
            CGEvent.tapEnable(tap: directionalModifierTap, enable: false)
            CFMachPortInvalidate(directionalModifierTap)
        }
        directionalModifierTap = nil
    }

    private func observeDirectionalModifierEvent(type: CGEventType,
                                                  event: CGEvent) -> Unmanaged<CGEvent>? {
        guard var hold = directionalModifierHold else { return Unmanaged.passUnretained(event) }
        let previousOwnership = hold.ownership
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let sessionOwnership = directionalSession?.modifierOwnership
            hold.cancel()
            _ = hold.update(GlobalShortcutModifiers(cgFlags: CGEventSource.flagsState(.combinedSessionState)))
            directionalModifierHold = hold
            WindowDirectionalModifierTapSupport.afterCallback { [weak self] in
                guard let self,
                      self.directionalModifierHold?.ownership.registrationID == previousOwnership.registrationID
                else { return }
                if let sessionOwnership, self.directionalSession?.modifierOwnership == sessionOwnership {
                    self.cancelDirectionalGesture(modifierCancellation: .preserveHold)
                }
                if SessionActivity.shared.isActive, AXIsProcessTrusted(), !ShortcutCapture.isCapturing,
                   let directionalModifierTap = self.directionalModifierTap {
                    self.directionalModifierButtons = .current()
                    _ = self.directionalModifierHold?.update(GlobalShortcutModifiers(
                        cgFlags: CGEventSource.flagsState(.combinedSessionState)))
                    CGEvent.tapEnable(tap: directionalModifierTap, enable: true)
                } else {
                    self.unregisterDirectionalHotkey()
                }
            }
            return Unmanaged.passUnretained(event)
        }

        directionalModifierButtons.observe(type,
            buttonNumber: event.getIntegerValueField(.mouseEventButtonNumber))
        if WindowDirectionalModifierInputPolicy.cancelsAndPassesThrough(type) {
            guard hold.cancelForInput() else { return Unmanaged.passUnretained(event) }
            directionalModifierHold = hold
            WindowDirectionalModifierTapSupport.afterCallback { [weak self] in
                guard let self,
                      self.directionalSession?.modifierOwnership == previousOwnership else { return }
                self.cancelDirectionalGesture(modifierCancellation: .preserveHold)
            }
            return Unmanaged.passUnretained(event)
        }

        guard type == .flagsChanged else { return Unmanaged.passUnretained(event) }
        var decision = hold.update(GlobalShortcutModifiers(cgFlags: event.flags))
        if case .begin = decision, directionalModifierButtons.isPressed {
            hold.cancel()
            decision = .cancel
        }
        let ownership = hold.ownership
        let pointerSnapshot: WindowDirectionalModifierPointerSnapshot? = decision == .begin
            ? .current() : nil
        let releaseLocation = event.location
        directionalModifierHold = hold
        if case .none = decision { return Unmanaged.passUnretained(event) }
        WindowDirectionalModifierTapSupport.afterCallback { [weak self] in
            guard let self,
                  self.directionalModifierHold?.ownership.registrationID == ownership.registrationID
            else { return }
            guard !ShortcutCapture.isCapturing, SessionActivity.shared.isActive,
                  AXIsProcessTrusted() else {
                self.unregisterDirectionalHotkey()
                return
            }
            switch decision {
            case .begin:
                guard self.directionalModifierHold?.ownership == ownership else { return }
                self.beginDirectionalGesture(pointerSnapshot: pointerSnapshot,
                                             modifierOwnership: ownership)
            case .finish:
                guard self.directionalSession?.modifierOwnership == previousOwnership else { return }
                guard self.directionalModifierHold?.ownership == ownership else {
                    self.cancelDirectionalGesture(modifierCancellation: .preserveHold)
                    return
                }
                self.updateDirectionalGesture(at: WindowDirectionalGestureSupport.appKitPoint(
                    fromQuartz: releaseLocation, menuBarScreenTopY: self.menuBarScreenTopY))
                self.finishDirectionalGesture()
            case .cancel:
                guard self.directionalSession?.modifierOwnership == previousOwnership else { return }
                self.cancelDirectionalGesture(modifierCancellation: .preserveHold)
            case .none: break
            }
        }
        return Unmanaged.passUnretained(event)
    }

    @discardableResult
    func startDirectionalTap() -> Bool {
        guard directionalTap == nil else { return true }
        let mask = CGEventMask(1 << CGEventType.scrollWheel.rawValue)
            | CGEventMask(1 << CGEventType.leftMouseDown.rawValue)
            | CGEventMask(1 << CGEventType.rightMouseDown.rawValue)
            | CGEventMask(1 << CGEventType.otherMouseDown.rawValue)
            | CGEventMask(1 << CGEventType.keyDown.rawValue)
        // Only a layout driven by its own key reads the keyboard; one held by
        // modifiers alone gives way to whatever is typed or clicked.
        let modifiersOnly = directionalModifierHold != nil
        let tap = EventTap(
            mask: mask,
            server: .keys,
            onRearmRefused: { [weak self] in self?.directionalTapWasDisabled($0) },
            handler: { [weak self] type, event in
                guard let self else { return Unmanaged.passUnretained(event) }
                return self.receiveDirectionalEvent(type: type, event: event, modifiersOnly: modifiersOnly)
            },
            // The layout under way ends with its tap; the next one makes another.
            rearm: { false }
        )
        guard tap.install() else { return false }
        directionalTap = tap
        return true
    }

    private func directionalTapWasDisabled(_ tap: EventTap) {
        guard directionalTap === tap else { return }
        cancelDirectionalGesture(modifierCancellation: directionalModifierHold == nil ? .cancelHold : .preserveHold)
        if !SessionActivity.shared.isActive || !AXIsProcessTrusted() || ShortcutCapture.isCapturing {
            unregisterDirectionalHotkey()
        }
    }

    /// Runs on the key thread while a layout is under way. Keys it has no use
    /// for go straight to their app, and so does anything the main thread does
    /// not take in time.
    private func receiveDirectionalEvent(type: CGEventType, event: CGEvent,
                                         modifiersOnly: Bool) -> Unmanaged<CGEvent>? {
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        guard modifiersOnly || WindowDirectionalGestureSupport.tapMayTake(type, keyCode: keyCode) else {
            return Unmanaged.passUnretained(event)
        }
        let outcome = MainThreadGate.main.run { self.observeDirectionalEvent(type: type, event: event) }
        guard case .completed(let verdict) = outcome else { return Unmanaged.passUnretained(event) }
        return verdict
    }

    private func observeDirectionalEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        guard !ShortcutCapture.isCapturing, SessionActivity.shared.isActive, AXIsProcessTrusted() else {
            unregisterDirectionalHotkey()
            return Unmanaged.passUnretained(event)
        }

        if directionalModifierHold != nil,
           WindowDirectionalModifierInputPolicy.cancelsAndPassesThrough(type) {
            // Modifier-only triggers prefix native clicks, scrolls and keys.
            // Let the input reach its app and abandon this layout.
            cancelDirectionalGesture()
            return Unmanaged.passUnretained(event)
        }
        guard var session = directionalSession else { return Unmanaged.passUnretained(event) }

        if type == .scrollWheel {
            // Read the wheel as Scroll Direction delivers it everywhere else.
            let wheel = ScrollInverter.directionApplied(to: event)
            let deltaY = wheel.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
            let fixedDeltaY = wheel.getIntegerValueField(.scrollWheelEventDeltaAxis1)
            let scrollY = deltaY != 0 ? deltaY : Double(fixedDeltaY)

            if scrollY > 0.5 {
                session.manualOverride = .maximize
                directionalSession = session
                updateDirectionalIndicator(action: .maximize)
                let preview = placement(for: .maximize, current: session.target.frame,
                                        visibleFrame: session.visibleFrame).rect
                showEdgeSnapPreview(frame: preview)
            } else if scrollY < -0.5 {
                session.manualOverride = .minimize
                directionalSession = session
                updateDirectionalIndicator(action: .minimize)
                hideEdgeSnapPreview(immediately: true)
            }
            return nil
        }

        if type == .leftMouseDown {
            session.manualOverride = .maximize
            directionalSession = session
            updateDirectionalIndicator(action: .maximize)
            let preview = placement(for: .maximize, current: session.target.frame,
                                    visibleFrame: session.visibleFrame).rect
            showEdgeSnapPreview(frame: preview)
            return nil
        }

        if type == .rightMouseDown {
            session.manualOverride = .minimize
            directionalSession = session
            updateDirectionalIndicator(action: .minimize)
            hideEdgeSnapPreview(immediately: true)
            return nil
        }

        if type == .keyDown {
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let isAutorepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            let allowManual = WindowDirectionalGestureSupport.shouldApplyKeyboardManualOverride(
                isAutorepeat: isAutorepeat)
            if WindowDirectionalGestureSupport.maximizeKeyCodes.contains(keyCode) {
                if allowManual {
                    session.manualOverride = .maximize
                    directionalSession = session
                    updateDirectionalIndicator(action: .maximize)
                    let preview = placement(for: .maximize, current: session.target.frame,
                                            visibleFrame: session.visibleFrame).rect
                    showEdgeSnapPreview(frame: preview)
                }
                return nil
            } else if WindowDirectionalGestureSupport.minimizeKeyCodes.contains(keyCode) {
                if allowManual {
                    session.manualOverride = .minimize
                    directionalSession = session
                    updateDirectionalIndicator(action: .minimize)
                    hideEdgeSnapPreview(immediately: true)
                }
                return nil
            } else if keyCode == WindowDirectionalGestureSupport.cancelKeyCode {
                cancelDirectionalGesture()
                return nil
            }
        }

        return Unmanaged.passUnretained(event)
    }

    func isAnyMouseButtonPressed() -> Bool {
        (0..<32).contains { index in
            guard let button = CGMouseButton(rawValue: UInt32(index)) else { return false }
            return CGEventSource.buttonState(.combinedSessionState, button: button)
        }
    }

    func updateDirectionalGesture(at pointer: CGPoint? = nil) {
        guard var session = directionalSession else { return }
        let currentMouse = pointer ?? NSEvent.mouseLocation
        let distance = hypot(currentMouse.x - session.pointerOrigin.x,
                             currentMouse.y - session.pointerOrigin.y)

        let directionalAction = WindowDirectionalGestureSupport.action(
            from: session.pointerOrigin,
            to: currentMouse
        )

        if distance >= WindowDirectionalGestureSupport.activationDistance {
            session.manualOverride = nil
        }

        let action = session.manualOverride ?? directionalAction
        guard action != session.action else { return }

        session.action = action
        directionalSession = session
        updateDirectionalIndicator(action: action)

        guard let action else {
            hideEdgeSnapPreview(immediately: false)
            return
        }

        if let layoutAction = action.layoutAction {
            let preview = placement(for: layoutAction, current: session.target.frame,
                                    visibleFrame: session.visibleFrame).rect
            showEdgeSnapPreview(frame: preview)
        } else {
            hideEdgeSnapPreview(immediately: true)
        }
    }

    func finishDirectionalGesture() {
        stopDirectionalTap()
        guard let session = directionalSession else { return }
        directionalTimer?.invalidate()
        directionalTimer = nil
        directionalSession = nil
        hideEdgeSnapPreview(immediately: true)
        hideDirectionalIndicator()

        guard let action = session.action else { return }
        if let layoutAction = action.layoutAction {
            _ = applyPlacement(layoutAction, to: session.target, visibleFrame: session.visibleFrame,
                               cyclesRepeatedAction: false)
        } else if action == .minimize {
            _ = minimize(target: session.target)
        }
    }

    func cancelDirectionalGesture(
        modifierCancellation: WindowDirectionalModifierCancellation = .cancelHold
    ) {
        if let hold = directionalModifierHold {
            directionalModifierHold = modifierCancellation.applied(to: hold)
        }
        stopDirectionalTap()
        directionalTimer?.invalidate()
        directionalTimer = nil
        directionalSession = nil
        hideEdgeSnapPreview(immediately: true)
        hideDirectionalIndicator()
    }

    func stopDirectionalTap() {
        directionalTap?.stop()
        directionalTap = nil
    }

    @discardableResult
    func minimize(target: WindowLayoutTarget) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let status = AXUIElementSetAttributeValue(target.window,
                                                  kAXMinimizedAttribute as CFString,
                                                  kCFBooleanTrue)
        return status == .success
    }

    func showDirectionalIndicator(at pointer: CGPoint, action: WindowDirectionalAction?) {
        let size = CGSize(width: 180, height: 180)
        let screenFrame = NSScreen.screens.first(where: { NSMouseInRect(pointer, $0.frame, false) })?.visibleFrame
            ?? NSScreen.main?.visibleFrame ?? .zero
        var origin = CGPoint(x: pointer.x - size.width / 2, y: pointer.y - size.height / 2)
        origin.x = min(max(origin.x, screenFrame.minX + 8), screenFrame.maxX - size.width - 8)
        origin.y = min(max(origin.y, screenFrame.minY + 8), screenFrame.maxY - size.height - 8)
        let panel: NSPanel
        if let directionalIndicatorPanel {
            panel = directionalIndicatorPanel
        } else {
            panel = OverlayPanel(contentRect: .zero,
                                 styleMask: [.borderless, .nonactivatingPanel],
                                 backing: .buffered,
                                 defer: false)
            panel.backgroundColor = .clear
            panel.isOpaque = false
            panel.hasShadow = true
            panel.ignoresMouseEvents = true
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            panel.level = .statusBar
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary,
                                        .transient, .ignoresCycle]
            panel.animationBehavior = .none
            panel.contentView = WindowDirectionalIndicatorView(frame: CGRect(origin: .zero, size: size))
            directionalIndicatorPanel = panel
        }
        panel.setFrame(CGRect(origin: origin, size: size), display: true)
        updateDirectionalIndicator(action: action)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.08
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }
    }

    private func updateDirectionalIndicator(action: WindowDirectionalAction?) {
        guard let view = directionalIndicatorPanel?.contentView as? WindowDirectionalIndicatorView else { return }
        view.action = action
    }

    private func hideDirectionalIndicator() {
        directionalIndicatorPanel?.orderOut(nil)
    }
}
