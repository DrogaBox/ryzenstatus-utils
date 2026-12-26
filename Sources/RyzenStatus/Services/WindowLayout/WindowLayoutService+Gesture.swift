// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import ApplicationServices
import CoreGraphics

/// Moving and resizing with a key held.
extension WindowLayoutService {
    func stopGestureTracking() {
        // Restoring the AX state can enter a nested run loop. Stop taking new
        // presses before returning the one we already held.
        pointerTapDemand.remove(.gesture)
        flushPending()
        if let activeGesture { forwardToEdgeSnap(activeGesture, .moveGestureDropped) }
        activeGesture = nil
        pendingGesture = nil
        endGestureAssistiveMode()
    }

    private var gestureState: WindowGestureState {
        if activeGesture != nil { return .active }
        if pendingGesture != nil { return .pending }
        return .idle
    }

    private var trackedGestureButton: WindowPointerGesture.Button? {
        activeGesture?.button ?? pendingGesture?.button
    }

    /// Whether the button that started the press is still down. Only worth
    /// asking when the tap was switched off, because that is the one moment
    /// the release can reach the app without passing through here.
    private func isTrackedButtonDown() -> Bool {
        guard let button = trackedGestureButton else { return false }
        return CGEventSource.buttonState(.combinedSessionState,
                                         button: button == .primary ? .left : .right)
    }

    /// A press that carries the chord is held back, not taken: the app only
    /// loses it once the pointer moves far enough to mean a window gesture.
    /// A press that ends where it started is handed straight back, so an
    /// ordinary modifier click keeps working in every app.
    func handleGestureEvent(type: CGEventType, event: CGEvent) -> GestureAnswer {
        // The gesture may have been switched off while the event was on its way.
        guard pointerTapDemand.contains(.gesture) else { return .passed }

        var chord: (button: WindowPointerGesture.Button, wantsResize: Bool)?
        let input: WindowGestureInput
        if !AXIsProcessTrusted() {
            // Never enter Accessibility from a live tap after the grant is
            // revoked. A blocked AX call here would stall system input.
            input = .accessibilityLost
        } else {
            switch type {
            case .leftMouseDown, .rightMouseDown:
                let button: WindowPointerGesture.Button =
                    type == .leftMouseDown ? .primary : .secondary
                chord = Self.gestureChord(type: type, flags: event.flags)
                input = .buttonDown(sameButton: button == trackedGestureButton,
                                    chordMatched: chord != nil)
            case .leftMouseDragged, .rightMouseDragged:
                let button: WindowPointerGesture.Button =
                    type == .leftMouseDragged ? .primary : .secondary
                let pastSlop = pendingGesture.map {
                    WindowGestureSupport.exceedsDragSlop(from: $0.origin, to: event.location)
                } ?? false
                input = .buttonDragged(tracked: button == trackedGestureButton, pastSlop: pastSlop)
            case .leftMouseUp, .rightMouseUp:
                let button: WindowPointerGesture.Button =
                    type == .leftMouseUp ? .primary : .secondary
                input = .buttonUp(tracked: button == trackedGestureButton)
            default:
                input = .otherEvent
            }
        }

        // At most one press is ever held, so at most one goes back.
        var replay: CGEvent?
        var decision = WindowGestureSupport.decide(state: gestureState, input: input)
        switch decision {
        case .restartAsIdle:
            pendingGesture = nil
            decision = WindowGestureSupport.decide(state: .idle, input: input)
        case .flushThenRestart:
            replay = takePendingReplay(at: event.location)
            decision = WindowGestureSupport.decide(state: .idle, input: input)
        default:
            break
        }

        switch decision {
        case .passThrough, .restartAsIdle, .flushThenRestart:
            return GestureAnswer(isConsumed: false, replay: replay)

        case .hold:
            return .consumed

        case .arm:
            guard let chord else { return GestureAnswer(isConsumed: false, replay: replay) }
            var answer = arm(chord: chord, event: event)
            answer.replay = replay
            return answer

        case .promote:
            guard let pending = pendingGesture else { return .consumed }
            promote(pending, pointer: event.location)
            if let gesture = activeGesture {
                forwardToEdgeSnap(gesture, .dragged(location: event.location, time: Self.seconds(of: event)))
            }
            return .consumed

        case .applyMove:
            guard var gesture = activeGesture else { return .consumed }
            // Every step, not only the throttled writes, so the pointer's
            // speed reads the same as for a title bar drag.
            forwardToEdgeSnap(gesture, .dragged(location: event.location, time: Self.seconds(of: event)))
            let now = ProcessInfo.processInfo.systemUptime
            let updateInterval: TimeInterval
            switch gesture.kind {
            case .move:
                updateInterval = moveGestureUpdateInterval
            case .resize:
                updateInterval = resizeGestureUpdateInterval
            }
            if now - gesture.lastAppliedAt >= updateInterval {
                enqueueGestureApply(gesture, pointer: event.location)
                gesture.lastAppliedAt = now
                activeGesture = gesture
            }
            return .consumed

        case .applyFinish:
            let finished = activeGesture
            if let finished {
                enqueueGestureApply(finished, pointer: event.location)
            }
            activeGesture = nil
            endGestureAssistiveMode()
            // The last frame write has landed, so a snap cannot be undone by it.
            if let finished {
                forwardToEdgeSnap(finished, .up(location: event.location, time: Self.seconds(of: event)))
            }
            return .consumed

        case .replayThenPass, .flushThenPass:
            // The held press goes back first and this release closes the pair,
            // so the app sees one ordinary click and never half of one.
            return GestureAnswer(isConsumed: false, replay: takePendingReplay(at: event.location))

        case .dropState:
            dropGesture()
            return .passed
        }
    }

    /// While the tap was off, the rest of a held press went to the app.
    func gestureTapWasDisabled() {
        switch WindowGestureSupport.decide(state: gestureState,
                                           input: .tapDisabled(buttonStillDown: isTrackedButtonDown())) {
        case .flushThenPass:
            // A disabled tap carries no position, and it is no longer a
            // dependable way back into the stream.
            flushPending()
        case .dropState:
            dropGesture()
        default:
            break
        }
    }

    private func dropGesture() {
        if let activeGesture { forwardToEdgeSnap(activeGesture, .moveGestureDropped) }
        activeGesture = nil
        pendingGesture = nil
        endGestureAssistiveMode()
    }

    /// What the main thread decided about one event of the gesture.
    struct GestureAnswer {
        let isConsumed: Bool
        /// A held press owed to the app, to go out ahead of this event.
        var replay: CGEvent?

        static let consumed = GestureAnswer(isConsumed: true)
        static let passed = GestureAnswer(isConsumed: false)
    }

    /// A modifier move tracks the exact window whose frame the gesture writes.
    /// Only moves forward their steps to edge snapping.
    private func forwardToEdgeSnap(_ gesture: WindowPointerGesture,
                                   _ input: WindowEdgeSnapPointerInput) {
        guard gesture.snapsAtEdges, case .move = gesture.kind else { return }
        DispatchQueue.main.async { [weak self] in self?.handleEdgeSnapInput(input) }
    }

    /// Lets every queued frame write land before the caller continues.
    ///
    /// Gesture ends are the only place this is paid, never the per-event path,
    /// and at most one write per window is ever outstanding because they
    /// coalesce. It is what keeps two separate things in order: a gesture's
    /// last write going out before the flag it suspended is restored, and that
    /// whole sequence finishing before the next gesture suspends the flag
    /// again. Without it a second gesture can read the flag while the first
    /// gesture's restore is still queued, and then drive its own writes with
    /// the flag back on, which is the case the suspension exists to prevent.
    private func flushGestureApplies() {
        gestureApplyQueue.sync {}
    }

    private func endGestureAssistiveMode() {
        flushGestureApplies()
        let suspension = gestureAssistiveMode
        gestureAssistiveMode = nil
        // With the grant revoked there is no safe way to touch the app again;
        // the flag comes back when the assistive client sets it.
        guard AXIsProcessTrusted() else { return }
        suspension?.resume()
    }

    /// Read from the preferences alone, so the tap can ask it anywhere.
    static func gestureChord(type: CGEventType,
                                     flags: CGEventFlags) -> (button: WindowPointerGesture.Button,
                                                              wantsResize: Bool)? {
        // Every drag asks too; only a press needs the preferences read.
        guard type == .leftMouseDown || type == .rightMouseDown else { return nil }
        let moveModifiers = WindowGestureSupport.modifiers(
            from: UserDefaults.standard.string(forKey: DefaultsKey.windowGestureModifiers)
        )
        let resizeModifiers = WindowGestureSupport.resizeModifiers(from: moveModifiers)
        if type == .leftMouseDown,
           WindowGestureSupport.modifiersMatch(eventFlags: flags, expected: moveModifiers) {
            return (.primary, false)
        }
        if type == .leftMouseDown,
           WindowGestureSupport.modifiersMatch(eventFlags: flags, expected: resizeModifiers) {
            return (.primary, true)
        }
        if type == .rightMouseDown,
           WindowGestureSupport.modifiersMatch(eventFlags: flags, expected: moveModifiers) {
            return (.secondary, true)
        }
        return nil
    }

    /// Takes custody of a press that matches the chord over a window this
    /// service can actually move. Anything it cannot move keeps its click.
    private func arm(chord: (button: WindowPointerGesture.Button, wantsResize: Bool),
                     event: CGEvent) -> GestureAnswer {
        // Keep the press's eligibility across AX calls, even if mouse-up resets the live drag state.
        let optionClaimsAtPress = unclaimedOptionCount
        guard let target = gestureTarget(at: event.location,
                                         requiresResize: chord.wantsResize)
        else { return .passed }

        let resolvedKind: WindowPointerGesture.Kind
        if chord.wantsResize {
            let frame = CGRect(origin: target.frame.origin, size: target.frame.size)
            let edges = WindowGestureSupport.resizeEdges(at: event.location, in: frame)
            guard !edges.isEmpty else { return .passed }
            resolvedKind = .resize(edges)
        } else {
            resolvedKind = .move
        }

        // Without a copy there is nothing to give back, and keeping a press
        // that can never be returned is worse than not holding it at all.
        guard let down = event.copy() else { return .passed }
        pendingGesture = PendingWindowGesture(down: down,
                                              button: chord.button,
                                              kind: resolvedKind,
                                              window: target.window,
                                              app: target.app,
                                              originalFrame: CGRect(origin: target.frame.origin,
                                                                    size: target.frame.size),
                                              origin: event.location,
                                              optionClaimsAtPress: optionClaimsAtPress)
        return .consumed
    }

    /// The press became a gesture. Raising happens here and not at the press,
    /// so a plain modifier click never activates or reorders a window.
    private func promote(_ pending: PendingWindowGesture, pointer: CGPoint) {
        pendingGesture = nil
        // Suspended for the whole gesture, not per frame write: the writes come
        // at pointer speed and the flag only needs to move twice.
        gestureAssistiveMode?.resume()
        gestureAssistiveMode = EnhancedUserInterfaceSuspension.suspend(forAppOf: pending.window)
        if UserDefaults.standard.bool(forKey: DefaultsKey.windowGestureRaiseWindow) {
            _ = pending.app.activate(options: [])
            AXUIElementPerformAction(pending.window, kAXRaiseAction as CFString)
        }
        // Edge snapping follows this exact window. One more question beside
        // the ones above, asked only once a move that may snap has begun, so a
        // plain modifier click never pays for it.
        var snapWindowID: CGWindowID?
        if case .move = pending.kind, pointerTapDemand.contains(.edgeSnap),
           unclaimedOptionCount != nil, let claims = pending.optionClaimsAtPress,
           let windowID = AXWindowResolver.windowID(for: pending.window),
           claims == unclaimedOptionCount {
            snapWindowID = windowID
        }
        // The press point stays the anchor: measuring from where the slop was
        // crossed would leave the window trailing the pointer for good.
        var gesture = WindowPointerGesture(window: pending.window,
                                           kind: pending.kind,
                                           button: pending.button,
                                           originalFrame: pending.originalFrame,
                                           pointerStart: pending.origin,
                                           lastAppliedAt: ProcessInfo.processInfo.systemUptime,
                                           snapsAtEdges: snapWindowID != nil)
        if let windowID = snapWindowID {
            forwardToEdgeSnap(gesture, .moveGestureBegan(pressOrigin: pending.origin,
                                                         initialFrame: pending.originalFrame,
                                                         windowID: windowID,
                                                         processID: pending.app.processIdentifier))
        }
        enqueueGestureApply(gesture, pointer: pointer)
        gesture.lastAppliedAt = ProcessInfo.processInfo.systemUptime
        activeGesture = gesture
    }

    /// The held press, made ready to go back into the stream. It carries the
    /// release point and the current time so the app reads the pair as one
    /// short click on one element, however long the button was held.
    private func takePendingReplay(at point: CGPoint?) -> CGEvent? {
        guard let pending = pendingGesture else { return nil }
        pendingGesture = nil
        let down = pending.down
        down.location = point ?? pending.origin
        down.timestamp = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        down.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
        return down
    }

    /// Gives a held press back with no event of its own to go ahead of.
    private func flushPending() {
        takePendingReplay(at: nil)?.post(tap: .cgSessionEventTap)
    }

    /// The count of drags macOS has claimed, or nil while it holds this one.
    private var unclaimedOptionCount: UInt64? {
        pointerRouteLock.withLock {
            edgeSnapRoute.systemDrag == .claimed ? nil : edgeSnapRoute.optionClaims
        }
    }

    private func enqueueGestureApply(_ gesture: WindowPointerGesture, pointer: CGPoint) {
        gestureApplyLock.lock()
        pendingGestureApply = (gesture, pointer)
        let alreadyDraining = gestureApplyDraining
        gestureApplyDraining = true
        gestureApplyLock.unlock()
        guard !alreadyDraining else { return }
        gestureApplyQueue.async { [weak self] in self?.drainGestureApplies() }
    }

    private func drainGestureApplies() {
        while true {
            gestureApplyLock.lock()
            let next = pendingGestureApply
            pendingGestureApply = nil
            if next == nil { gestureApplyDraining = false }
            gestureApplyLock.unlock()
            guard let next else { return }
            apply(next.gesture, pointer: next.pointer)
        }
    }

    private func apply(_ gesture: WindowPointerGesture, pointer: CGPoint) {
        switch gesture.kind {
        case .move:
            let origin = WindowGestureSupport.movedOrigin(from: gesture.originalFrame.origin,
                                                          pointerStart: gesture.pointerStart,
                                                          pointerNow: pointer)
            _ = setPosition(origin, on: gesture.window)
        case .resize(let edges):
            let frame = WindowGestureSupport.resizedFrame(from: gesture.originalFrame,
                                                          pointerStart: gesture.pointerStart,
                                                          pointerNow: pointer,
                                                          edges: edges)
            // Size must be written first. Moving a full-size window to the
            // requested top or left origin exposes a large intermediate frame
            // before AX applies the size, which appears as a jump or blank
            // content in windows with asynchronous layout.
            guard setSize(frame.size, on: gesture.window) else { return }

            let acceptedFrame = self.frame(of: gesture.window)
            let acceptedSize = acceptedFrame?.size ?? frame.size
            // Right and bottom resizing keeps the original origin, so the
            // helper returns nil instead of adding a non-atomic position write.
            guard let anchoredOrigin = WindowGestureSupport.anchoredOriginIfNeeded(
                original: gesture.originalFrame,
                requestedOrigin: frame.origin,
                acceptedSize: acceptedSize,
                edges: edges
            ) else { return }
            if let currentOrigin = acceptedFrame?.origin {
                if abs(currentOrigin.x - anchoredOrigin.x) > 0.5
                    || abs(currentOrigin.y - anchoredOrigin.y) > 0.5 {
                    _ = setPosition(anchoredOrigin, on: gesture.window)
                }
            } else {
                _ = setPosition(anchoredOrigin, on: gesture.window)
            }
        }
    }
}
