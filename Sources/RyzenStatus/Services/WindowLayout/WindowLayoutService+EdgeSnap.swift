// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import ApplicationServices
import CoreGraphics
import QuartzCore

/// A window dragged to the edge of the screen.
extension WindowLayoutService {
    func stopEdgeSnapTracking() {
        pointerTapDemand.remove(.edgeSnap)
        edgeSnapSequenceGeneration += 1
        // A resolve still in flight answers against the old generation and is
        // dropped, so the flag it holds has to be released here or the next
        // drag would never start one.
        edgeSnapResolving = false
        edgeSnapPressOrigin = nil
        edgeSnapPressCandidate = nil
        edgeSnapLastPointer = nil
        resetEdgeSnapTrail()
        pointerRouteLock.withLock { edgeSnapRoute.reset() }
        edgeSnapResolveAttempts = 0
        edgeSnapDrag = nil
        edgeSnapFollowsMoveGesture = false
        hideEdgeSnapPreview(immediately: true)
        edgeSnapPreviewPanel = nil
    }

    /// Runs on the pointer thread and never waits: the drag is followed on the
    /// main thread, in the order the events came.
    func observeEdgeSnapEvent(type: CGEventType, event: CGEvent, startsGesture: Bool) {
        let location = event.location
        let isDrag = type == .leftMouseDragged
        let drag = WindowEdgeSnapTapRoute.Drag(location: location, time: Self.seconds(of: event))
        // Only a press asks for these, and before taking the lock: they come
        // from the system's own preferences.
        let isPress = type == .leftMouseDown
        let systemTiles = isPress && WindowEdgeSnapSupport.isSystemTilingEnabled
        let systemTilesWithOption = isPress && !systemTiles
            && WindowEdgeSnapSupport.systemTilingEnabledForDrag(optionHeld: true)
        let (step, press, routed, sendsForDrag) = pointerRouteLock.withLock {
            let step = edgeSnapRoute.observe(
                type, optionHeld: event.flags.contains(.maskAlternate),
                systemTiles: systemTiles, systemTilesWithOption: systemTilesWithOption)
            // The gesture reports its own steps for the window it carries.
            if isPress, startsGesture { edgeSnapRoute.suppress(press: edgeSnapRoute.press) }
            return (step, edgeSnapRoute.press, edgeSnapRoute.location(for: location),
                    step.forwards && isDrag ? edgeSnapRoute.leave(drag) : false)
        }
        if step.cancels {
            // Stop pending lookups and any visible preview.
            DispatchQueue.main.async { [weak self] in self?.cancelEdgeSnapTracking() }
        }
        guard step.forwards else { return }

        switch type {
        case .leftMouseDown:
            let flags = event.flags
            DispatchQueue.main.async { [weak self] in
                self?.handleEdgeSnapInput(.down(location: location, flags: flags), press: press)
            }
        case .leftMouseDragged:
            if routed != location { event.location = routed }
            guard sendsForDrag else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      let latest = self.pointerRouteLock.withLock({ self.edgeSnapRoute.takeDrag(press: press) })
                else { return }
                self.handleEdgeSnapInput(.dragged(location: latest.location, time: latest.time))
            }
        case .leftMouseUp:
            DispatchQueue.main.async { [weak self] in
                self?.handleEdgeSnapInput(.up(location: location, time: drag.time))
            }
        default:
            return
        }
    }

    /// Tells the tap which top edge the drag now being followed is kept off.
    func publishEdgeSnapTopEdge() {
        let edge = edgeSnapDrag.flatMap { drag in
            drag.isMoving && drag.protectsSystemTopEdge
                ? WindowEdgeSnapTapRoute.TopEdge(screenFrames: drag.quartzScreenFrames,
                                                 enabledZones: drag.enabledZones)
                : nil
        }
        let press = edgeSnapPress
        pointerRouteLock.withLock { edgeSnapRoute.protect(edge, press: press) }
    }

    /// The rest of the press being followed no longer matters to edge snapping.
    private func suppressEdgeSnapPress() {
        let press = edgeSnapPress
        pointerRouteLock.withLock { edgeSnapRoute.suppress(press: press) }
    }

    /// Seconds of uptime, on the clock event timestamps use, so speed is read
    /// from when the pointer moved rather than when the main thread got to it.
    static func seconds(of event: CGEvent) -> TimeInterval {
        // Some software posts events with no timestamp. Read as zero, every
        // event of a drag would land on one instant: the trail would never
        // age and every reading would be fast, so the clock stands in.
        guard event.timestamp != 0 else { return uptimeSeconds }
        return TimeInterval(EventTimestamp.nanoseconds(of: event)) / 1_000_000_000
    }

    func handleEdgeSnapInput(_ input: WindowEdgeSnapPointerInput, press: UInt64? = nil) {
        switch input {
        case .down(let location, let flags):
            cancelEdgeSnapTracking()
            if let press { edgeSnapPress = press }
            // A move or resize chord uses the gesture's target. A move will
            // report it here once the pointer crosses the drag threshold.
            guard edgeSnapCanTrack,
                  !edgeSnapConflictsWithWindowGesture(flags: flags)
            else {
                suppressEdgeSnapPress()
                return
            }
            guard let candidate = WindowServerWindowHitTest.candidate(at: location, pidIsEligible: {
                guard let app = NSRunningApplication(processIdentifier: $0) else { return false }
                return !app.isTerminated && WindowLayoutOwner.app(of: app) != nil
            }),
            WindowServerSupport.mayPlace(
                candidate, bundleIdentifier: NSRunningApplication(processIdentifier: candidate.pid)?.bundleIdentifier),
            !WindowEdgeSnapSupport.startsAtResizeHandle(location, frame: candidate.frame)
            else {
                suppressEdgeSnapPress()
                return
            }
            edgeSnapPressOrigin = location
            edgeSnapPressCandidate = candidate
            edgeSnapResolveAttempts = 0
            edgeSnapLastResolveAt = 0

        case .moveGestureBegan(let pressOrigin, let initialFrame, let windowID, let processID):
            cancelEdgeSnapTracking()
            // The gesture holds the exact window and moves it from the press
            // point, so all of it comes from the gesture. The frontmost app
            // gates the pointer tap. A listed app's window carried in the background
            // is turned away here.
            guard edgeSnapCanTrack,
                  let app = NSRunningApplication(processIdentifier: processID),
                  !WindowLayoutIgnoredApps.shared.contains(bundleID: app.bundleIdentifier,
                                                           executablePath: app.executableURL?.path)
            else { return }
            edgeSnapPressOrigin = pressOrigin
            edgeSnapPressCandidate = WindowServerWindowCandidate(pid: processID,
                                                                 windowID: windowID,
                                                                 frame: initialFrame,
                                                                 isFloating: false)
            edgeSnapResolveAttempts = 0
            edgeSnapLastResolveAt = 0
            edgeSnapFollowsMoveGesture = true

        case .moveGestureDropped:
            guard edgeSnapFollowsMoveGesture else { return }
            cancelEdgeSnapTracking()

        case .dragged(let location, let time):
            guard let pressOrigin = edgeSnapPressOrigin,
                  let pressCandidate = edgeSnapPressCandidate,
                  edgeSnapFollowsMoveGesture || (activeGesture == nil && pendingGesture == nil)
            else {
                cancelEdgeSnapTracking()
                return
            }
            edgeSnapLastPointer = location
            edgeSnapTrail.append(location, at: time)
            if edgeSnapDrag == nil,
               WindowGestureSupport.exceedsDragSlop(from: pressOrigin, to: location) {
                let now = ProcessInfo.processInfo.systemUptime
                if !edgeSnapResolving, edgeSnapResolveAttempts < edgeSnapResolveAttemptLimit,
                   now - edgeSnapLastResolveAt >= 0.08 {
                    edgeSnapResolveAttempts += 1
                    edgeSnapLastResolveAt = now
                    beginEdgeSnapResolve(pointerStart: pressOrigin,
                                         pressCandidate: pressCandidate)
                }
            }
            updateEdgeSnapDrag(at: location, forceSample: false, now: time)
            scheduleEdgeSnapStillCheck()

        case .up(let location, let time):
            let pressOrigin = edgeSnapPressOrigin
            let pressCandidate = edgeSnapPressCandidate
            let followsMoveGesture = edgeSnapFollowsMoveGesture
            let velocity = edgeSnapTrail.velocity(at: time)
            // Looking the window up here waits on its app from the run loop
            // that serves the taps. It happens only over a snap zone or for
            // an opt-in restore with a saved size, after the window server
            // shows that the window followed the pointer. Content drags never
            // ask the app here. A modifier move needs no such evidence:
            // RyzenStatus moved that window itself. Its release skips a lookup that has
            // already come back empty every time it was tried.
            let lookupsExhausted = edgeSnapResolveAttempts >= edgeSnapResolveAttemptLimit && !edgeSnapResolving
            let releasedAfterDrag = pressOrigin.map {
                WindowGestureSupport.exceedsDragSlop(from: $0, to: location)
            } ?? false
            let releasedOverZone = releasedAfterDrag
                && edgeSnapTarget(atQuartzPoint: location, velocity: velocity) != nil
            let mayRestore = releasedAfterDrag && !followsMoveGesture
                && UserDefaults.standard.bool(forKey: DefaultsKey.windowEdgeSnapRestoreOnDrag)
                && pressCandidate.map { candidate in
                    restoreFrames.keys.contains {
                        $0.processID == candidate.pid && $0.windowID == candidate.windowID
                    }
                } == true
            var lookedUpAtRelease = false
            if edgeSnapDrag == nil, releasedOverZone || mayRestore,
               let pressOrigin, let pressCandidate,
               followsMoveGesture
                ? !lookupsExhausted
                : edgeSnapWindowFollowed(pressCandidate, from: pressOrigin, to: location) {
                lookedUpAtRelease = true
                edgeSnapDrag = makeEdgeSnapDrag(pointerStart: pressOrigin,
                                                pressCandidate: pressCandidate)
            }
            updateEdgeSnapDrag(at: location, forceSample: true, now: time)
            let completed = edgeSnapDrag
            edgeSnapPressOrigin = nil
            edgeSnapPressCandidate = nil
            edgeSnapLastPointer = nil
            resetEdgeSnapTrail()
            edgeSnapResolveAttempts = 0
            edgeSnapDrag = nil
            edgeSnapFollowsMoveGesture = false
            hideEdgeSnapPreview(immediately: false)
            let generation = edgeSnapSequenceGeneration
            guard let completed else {
                // A window whose lookup already came back empty at release is
                // not asked a second time, and a modifier move has nothing
                // left for the window server to show.
                guard releasedOverZone || mayRestore, !lookedUpAtRelease, !followsMoveGesture,
                      let pressOrigin, let pressCandidate
                else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak self] in
                    guard let self, generation == self.edgeSnapSequenceGeneration,
                          self.edgeSnapWindowFollowed(pressCandidate, from: pressOrigin, to: location),
                          let delayed = self.makeEdgeSnapDrag(pointerStart: pressOrigin,
                                                              pressCandidate: pressCandidate)
                    else { return }
                    self.applyDelayedEdgeSnapIfMoved(delayed, releaseLocation: location, velocity: velocity)
                }
                return
            }
            if !completed.isMoving {
                guard let pressOrigin,
                      WindowGestureSupport.exceedsDragSlop(from: pressOrigin, to: location)
                else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak self] in
                    guard let self, generation == self.edgeSnapSequenceGeneration else { return }
                    self.applyDelayedEdgeSnapIfMoved(completed, releaseLocation: location, velocity: velocity)
                }
                return
            }
            finishEdgeSnapRelease(completed, target: completed.target, pointer: location)
        }
    }

    /// The check 40 ms after a release that left the drag undecided, which
    /// covers nearly every drag inside an app. The frame comes from the window
    /// server like every sample before it, and only a window that moved goes on
    /// to a placement or an opt-in size restoration that asks its app.
    private func applyDelayedEdgeSnapIfMoved(_ drag: WindowEdgeSnapDrag,
                                             releaseLocation: CGPoint,
                                             velocity: CGVector) {
        guard let current = WindowServerSupport.frame(ofWindowID: drag.key.windowID),
              WindowEdgeSnapSupport.classify(
                initialFrame: drag.initialFrame,
                currentFrame: current,
                pointerStart: drag.pointerStart,
                pointerNow: releaseLocation
              ) == .moving
        else { return }
        var completed = drag
        restoreSnappedWindowIfNeeded(&completed, pointer: releaseLocation)
        finishEdgeSnapRelease(completed,
                              target: edgeSnapTarget(atQuartzPoint: releaseLocation, velocity: velocity),
                              pointer: releaseLocation)
    }

    /// A released drag may still be waiting for the app to commit its resize.
    /// Observe once more, without repeating the resize or touching a newer drag.
    private func finishEdgeSnapRelease(_ drag: WindowEdgeSnapDrag,
                                       target: WindowEdgeSnapTarget?,
                                       pointer: CGPoint) {
        guard drag.restorePending || target != nil else { return }
        let generation = edgeSnapSequenceGeneration
        let finish = { [weak self] in
            guard let self, generation == self.edgeSnapSequenceGeneration else { return }
            var completed = drag
            if completed.restorePending,
               (!self.edgeSnapCanTrack || !self.edgeSnapWindowIsEligible(completed)) { return }
            self.finishSnappedWindowRestore(&completed, pointer: pointer)
            if completed.restorePending,
               let actual = self.frame(of: completed.window) {
                // A refusal must not consume the original size. Keep the
                // confirmed frame for both a retry and a snap in this drag.
                completed.initialFrame = CGRect(origin: actual.origin, size: actual.size)
                if self.restoreFrames[completed.key] != nil {
                    self.settledFrames[completed.key] = WindowLayoutSettledFrame(requested: actual, actual: actual)
                }
            }
            if let target { self.applyEdgeSnap(completed, target: target) }
        }
        // The mouse-up was already forwarded. Give a pending resize one bounded
        // read-back; ordinary snapping still takes just the next main-loop turn.
        if drag.restorePending {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04, execute: finish)
        } else {
            DispatchQueue.main.async(execute: finish)
        }
    }

    /// Whether the pressed window followed the pointer, as the window server
    /// sees it right now. It decides whether the release may ask the window's
    /// app at all.
    private func edgeSnapWindowFollowed(_ candidate: WindowServerWindowCandidate,
                                        from pointerStart: CGPoint,
                                        to pointer: CGPoint) -> Bool {
        guard let current = WindowServerSupport.frame(ofWindowID: candidate.windowID) else { return false }
        return WindowEdgeSnapSupport.classify(initialFrame: candidate.frame,
                                              currentFrame: current,
                                              pointerStart: pointerStart,
                                              pointerNow: pointer) == .moving
    }

    private func edgeSnapConflictsWithWindowGesture(flags: CGEventFlags) -> Bool {
        pointerTapDemand.contains(.gesture) && Self.gestureChord(type: .leftMouseDown, flags: flags) != nil
    }

    /// Resolves the dragged window without the drag ever waiting for it.
    ///
    /// Finding the Accessibility element means asking the application for its
    /// window list and then asking each window for its identifier, and both are
    /// cross-process calls answered by that application's main thread. Measured
    /// on a real drag, that search was most of what the main thread still spent
    /// blocked, which showed up as a stall at every press.
    ///
    /// Tracking uses the window server rectangle and pure target geometry.
    /// The AX element is needed for opt-in size restoration once movement is
    /// confirmed, or for placement on release, so it is resolved in the
    /// background and adopted when it arrives. A drag ending before the answer
    /// still snaps, because the release path looks the window up itself. That lookup
    /// runs on the run loop the taps share, so it is kept for a window the
    /// window server saw follow the pointer.
    private func beginEdgeSnapResolve(pointerStart: CGPoint,
                                      pressCandidate: WindowServerWindowCandidate) {
        edgeSnapResolving = true
        let generation = edgeSnapSequenceGeneration
        // NSScreen is main-thread only, so the geometry is captured before leaving.
        let screenFrames = edgeSnapQuartzScreenFrames()
        let zones = enabledEdgeSnapZones
        let protectsTop = WindowEdgeSnapSupport.isSystemTopWindowOverviewDragEnabled
        let onScreen = onScreenWindowIDs()
        edgeSnapResolveQueue.async { [weak self] in
            let resolved = self?.resolveEdgeSnapWindow(pressCandidate: pressCandidate,
                                                       onScreenWindowIDs: onScreen)
            DispatchQueue.main.async {
                guard let self, self.edgeSnapSequenceGeneration == generation else { return }
                self.edgeSnapResolving = false
                guard let resolved, self.edgeSnapDrag == nil,
                      self.edgeSnapPressCandidate != nil else { return }
                // A modifier move is moving from the start: RyzenStatus moves that
                // window, so the window server is never asked to confirm it.
                self.edgeSnapDrag = WindowEdgeSnapDrag(window: resolved.window,
                                                       key: resolved.key,
                                                       initialFrame: pressCandidate.frame,
                                                       pointerStart: pointerStart,
                                                       protectsSystemTopEdge: protectsTop,
                                                       quartzScreenFrames: screenFrames,
                                                       enabledZones: zones,
                                                       lastSampleAt: 0,
                                                       mismatchCount: 0,
                                                       isMoving: self.edgeSnapFollowsMoveGesture,
                                                       target: nil)
                // The pointer may already rest at an edge, and no further drag
                // event would come to show the preview or to protect the top
                // edge until it moves again.
                if let pointer = self.edgeSnapLastPointer {
                    self.updateEdgeSnapDrag(at: pointer, forceSample: true, now: Self.uptimeSeconds)
                }
            }
        }
    }

    /// The Accessibility half, off the main thread. Touches no service state.
    private func resolveEdgeSnapWindow(pressCandidate: WindowServerWindowCandidate,
                                       onScreenWindowIDs: Set<CGWindowID>?)
        -> (window: AXUIElement, key: WindowLayoutWindowKey)? {
        guard let app = NSRunningApplication(processIdentifier: pressCandidate.pid),
              !app.isTerminated, WindowLayoutOwner.app(of: app) != nil else { return nil }
        let axApp = AXUIElementCreateApplication(pressCandidate.pid)
        AXUIElementSetMessagingTimeout(axApp, 0.25)
        guard let window = windowsAttribute(axApp)?.first(where: {
                  AXWindowResolver.windowID(for: $0) == pressCandidate.windowID
              }) else { return nil }
        AXUIElementSetMessagingTimeout(window, 0.25)
        // Keep the exact hit on a floating window so that rejecting it here
        // cannot start a snap on a normal window behind it.
        guard WindowServerSupport.mayPlace(pressCandidate, bundleIdentifier: app.bundleIdentifier,
                                           subrole: stringAttribute(window, kAXSubroleAttribute as String))
        else { return nil }
        guard let onScreenWindowIDs,
              let target = target(from: window,
                                  app: app,
                                  onScreenWindowIDs: onScreenWindowIDs,
                                  capability: .frame) else { return nil }
        return (target.window, target.key)
    }

    /// The same lookup as the background path, run inline. Only the release
    /// path uses it, for a window the window server saw follow the pointer,
    /// since the taps wait on this run loop while it asks the window's app.
    private func makeEdgeSnapDrag(pointerStart: CGPoint,
                                  pressCandidate: WindowServerWindowCandidate) -> WindowEdgeSnapDrag? {
        guard let resolved = resolveEdgeSnapWindow(pressCandidate: pressCandidate,
                                                   onScreenWindowIDs: onScreenWindowIDs())
        else { return nil }
        return WindowEdgeSnapDrag(window: resolved.window,
                                  key: resolved.key,
                                  initialFrame: pressCandidate.frame,
                                  pointerStart: pointerStart,
                                  protectsSystemTopEdge: WindowEdgeSnapSupport.isSystemTopWindowOverviewDragEnabled,
                                  quartzScreenFrames: edgeSnapQuartzScreenFrames(),
                                  enabledZones: enabledEdgeSnapZones,
                                  lastSampleAt: 0,
                                  mismatchCount: 0,
                                  isMoving: edgeSnapFollowsMoveGesture,
                                  target: nil)
    }

    /// `now` is the moment the reading is for: the event's own time, or the
    /// clock when no event brought it.
    private func updateEdgeSnapDrag(at location: CGPoint, forceSample: Bool, now: TimeInterval) {
        guard var drag = edgeSnapDrag else { return }
        if drag.isMoving, forceSample { finishSnappedWindowRestore(&drag, pointer: location) }
        if !drag.isMoving {
            let sampledAt = ProcessInfo.processInfo.systemUptime
            guard forceSample || sampledAt - drag.lastSampleAt >= edgeSnapSampleInterval else { return }
            drag.lastSampleAt = sampledAt
            // Sampled up to thirty times a second for the length of a drag, so
            // it must not wait on anybody. Accessibility would ask the dragged
            // application, whose main thread is the one redrawing that drag;
            // the window server already holds the rectangle and answers without
            // stalling. The press frame comes from the same source, so both
            // sides of the comparison stay in one coordinate space.
            guard let currentFrame = WindowServerSupport.frame(ofWindowID: drag.key.windowID) else {
                cancelEdgeSnapTracking()
                return
            }
            switch WindowEdgeSnapSupport.classify(initialFrame: drag.initialFrame,
                                                  currentFrame: currentFrame,
                                                  pointerStart: drag.pointerStart,
                                                  pointerNow: location) {
            case .waiting:
                edgeSnapDrag = drag
                return
            case .moving:
                drag.isMoving = true
                drag.mismatchCount = 0
                restoreSnappedWindowIfNeeded(&drag, pointer: location)
            case .resizing:
                cancelEdgeSnapTracking()
                return
            case .unrelated:
                drag.mismatchCount += 1
                if drag.mismatchCount >= 3 {
                    cancelEdgeSnapTracking()
                } else {
                    edgeSnapDrag = drag
                }
                return
            }
        }

        let target = edgeSnapTarget(atQuartzPoint: location, velocity: edgeSnapTrail.velocity(at: now))
        if target != drag.target {
            drag.target = target
            if let target {
                showEdgeSnapPreview(frame: target.frame)
            } else {
                hideEdgeSnapPreview(immediately: false)
            }
        }
        edgeSnapDrag = drag
    }

    /// The moment a drag is confirmed to carry the window: when it was sitting
    /// in a snapped place, it takes the size it had before back, with the
    /// pointer kept at the same relative spot on its title bar. Only a drag
    /// by the title bar is handled; a modifier move places the window itself.
    private func restoreSnappedWindowIfNeeded(_ drag: inout WindowEdgeSnapDrag, pointer: CGPoint) {
        guard !edgeSnapFollowsMoveGesture,
              UserDefaults.standard.bool(forKey: DefaultsKey.windowEdgeSnapRestoreOnDrag),
              let restore = restoreFrames[drag.key],
              !drag.restorePending
        else { return }
        let pressed = WindowLayoutFrame(origin: drag.initialFrame.origin, size: drag.initialFrame.size)
        let target = WindowLayoutTarget(window: drag.window, key: drag.key, frame: pressed)
        guard WindowEdgeSnapSupport.needsSizeRestore(from: pressed.size, to: restore.size),
              isSnapped(target), canRestoreSnappedWindow(drag),
              canSetFrame(on: drag.window) else { return }
        cancelSettle(for: drag.key.windowID)
        let suspension = assistiveModeSuspensions.removeValue(forKey: drag.key.windowID)
            ?? EnhancedUserInterfaceSuspension.suspend(forAppOf: drag.window)
        defer { suspension?.resume() }
        drag.restorePending = true
        // Move only after the app confirms a size. A refusal must not reposition
        // a still-large window using the width of the smaller requested frame.
        _ = setSize(restore.size, on: drag.window)
        finishSnappedWindowRestore(&drag, pointer: pointer)
    }

    private func canRestoreSnappedWindow(_ drag: WindowEdgeSnapDrag) -> Bool {
        UserDefaults.standard.bool(forKey: DefaultsKey.windowEdgeSnapRestoreOnDrag)
            && edgeSnapCanTrack
            && restoreFrames[drag.key] != nil
            && lastActions[drag.key] != .fullScreen
            && edgeSnapWindowIsEligible(drag)
    }

    private func edgeSnapWindowIsEligible(_ drag: WindowEdgeSnapDrag) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: drag.key.processID),
              !app.isTerminated,
              drag.key.application.isEqual(app),
              !WindowLayoutIgnoredApps.shared.contains(bundleID: app.bundleIdentifier,
                                                       executablePath: app.executableURL?.path)
        else { return false }
        if let saved = drag.key.processLaunchTime,
           let observed = WindowLayoutProcessStartTime(of: drag.key.processID),
           saved != observed { return false }
        return AXWindowResolver.windowID(for: drag.window) == drag.key.windowID
    }

    private func finishSnappedWindowRestore(_ drag: inout WindowEdgeSnapDrag, pointer: CGPoint) {
        guard drag.restorePending, canRestoreSnappedWindow(drag),
              let actual = frame(of: drag.window),
              WindowEdgeSnapSupport.needsSizeRestore(from: drag.initialFrame.size, to: actual.size)
        else { return }
        let rect = WindowEdgeSnapSupport.restoredFrame(snapped: drag.initialFrame,
                                                       restoreSize: actual.size,
                                                       pointerStart: drag.pointerStart,
                                                       pointerNow: pointer,
                                                       screenFrame: drag.quartzScreenFrames.first { $0.contains(pointer) })
        _ = setPosition(rect.origin, on: drag.window)
        guard let confirmed = frame(of: drag.window) else { return }
        lastActions.removeValue(forKey: drag.key)
        settledFrames.removeValue(forKey: drag.key)
        restoreFrames.removeValue(forKey: drag.key)
        drag.initialFrame = CGRect(origin: confirmed.origin, size: confirmed.size)
        drag.restorePending = false
    }

    /// `velocity` is in Quartz points per second, like the point.
    private func edgeSnapTarget(atQuartzPoint point: CGPoint, velocity: CGVector) -> WindowEdgeSnapTarget? {
        let appKitPoint = CGPoint(x: point.x, y: menuBarScreenTopY - point.y)
        let screens = NSScreen.screens.map {
            WindowEdgeSnapScreen(frame: $0.frame, visibleFrame: $0.windowLayoutVisibleFrame)
        }
        return WindowEdgeSnapSupport.target(at: appKitPoint,
                                            screens: screens,
                                            velocity: CGVector(dx: velocity.dx, dy: -velocity.dy),
                                            enabledZones: enabledEdgeSnapZones,
                                            layout: edgeSnapLayout)
    }

    /// A pointer that stops at a seam after moving fast sends no further
    /// event, so the last reading would stay fast. One look after it has been
    /// still for long enough reads it as stopped. A mouse can report a
    /// thousand times a second through any drag, text selection included, so
    /// one look waits at a time and moves itself on while events keep coming.
    private func scheduleEdgeSnapStillCheck() {
        guard !edgeSnapStillCheckPending else { return }
        edgeSnapStillCheckPending = true
        armEdgeSnapStillCheck(after: WindowEdgeSnapPointerTrail.stillAfter)
    }

    private func armEdgeSnapStillCheck(after delay: TimeInterval) {
        let check = edgeSnapStillCheckGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            // Every cancel resets the trail, which moves this generation on too.
            guard let self, check == self.edgeSnapStillCheckGeneration else { return }
            let now = Self.uptimeSeconds
            let stillAfter = WindowEdgeSnapPointerTrail.stillAfter
            if let last = self.edgeSnapTrail.lastTime, now - last < stillAfter {
                // The pointer moved since this look was set, so it waits out
                // the rest of the pause from the last event, and never longer
                // than a whole pause for an event stamped ahead of the clock.
                self.armEdgeSnapStillCheck(after: min(stillAfter - (now - last), stillAfter))
                return
            }
            self.edgeSnapStillCheckPending = false
            guard let pointer = self.edgeSnapLastPointer else { return }
            self.updateEdgeSnapDrag(at: pointer, forceSample: true, now: now)
        }
    }

    private func resetEdgeSnapTrail() {
        edgeSnapTrail.reset()
        edgeSnapStillCheckGeneration += 1
        edgeSnapStillCheckPending = false
    }

    private func edgeSnapQuartzScreenFrames() -> [CGRect] {
        let top = menuBarScreenTopY
        return NSScreen.screens.map {
            CGRect(x: $0.frame.minX,
                   y: top - $0.frame.maxY,
                   width: $0.frame.width,
                   height: $0.frame.height)
        }
    }

    private func applyEdgeSnap(_ drag: WindowEdgeSnapDrag,
                               target: WindowEdgeSnapTarget) {
        guard AppFeature.windowLayout.isAvailable,
              UserDefaults.standard.bool(forKey: DefaultsKey.windowEdgeSnapEnabled),
              enabledEdgeSnapZones.contains(target.zone),
              !WindowEdgeSnapSupport.isSystemTilingEnabled,
              AXIsProcessTrusted(),
              canSetFrame(on: drag.window),
              AXWindowResolver.windowID(for: drag.window) == drag.key.windowID,
              let currentFrame = frame(of: drag.window)
        else { return }
        var processID = pid_t(0)
        guard AXUIElementGetPid(drag.window, &processID) == .success,
              processID == drag.key.processID else { return }

        let layoutTarget = WindowLayoutTarget(window: drag.window,
                                              key: drag.key,
                                              frame: currentFrame)
        pruneWindowState(keeping: drag.key)
        let history = WindowLayoutFrame(origin: drag.initialFrame.origin,
                                        size: drag.initialFrame.size)
        _ = applyPlacement(target.action,
                           to: layoutTarget,
                           visibleFrame: target.visibleFrame,
                           historyFrame: history,
                           cyclesRepeatedAction: false)
    }

    func cancelEdgeSnapTracking() {
        edgeSnapSequenceGeneration += 1
        // A resolve still in flight answers against the old generation and is
        // dropped, so the flag it holds has to be released here or the next
        // drag would never start one.
        edgeSnapResolving = false
        edgeSnapPressOrigin = nil
        edgeSnapPressCandidate = nil
        edgeSnapLastPointer = nil
        resetEdgeSnapTrail()
        suppressEdgeSnapPress()
        edgeSnapResolveAttempts = 0
        edgeSnapDrag = nil
        edgeSnapFollowsMoveGesture = false
        hideEdgeSnapPreview(immediately: false)
    }

    /// Whether a new native drag or modifier move may be tracked toward an edge.
    var edgeSnapCanTrack: Bool {
        AppFeature.windowLayout.isAvailable
            && UserDefaults.standard.bool(forKey: DefaultsKey.windowEdgeSnapEnabled)
            && !enabledEdgeSnapZones.isEmpty
            && !WindowEdgeSnapSupport.isSystemTilingEnabled
            && AXIsProcessTrusted()
    }

    private var enabledEdgeSnapZones: Set<WindowEdgeSnapZone> {
        WindowEdgeSnapZone.enabledZones(
            from: UserDefaults.standard.string(forKey: DefaultsKey.windowEdgeSnapDisabledZones)
        )
    }

    private var edgeSnapLayout: WindowEdgeSnapLayout {
        WindowEdgeSnapLayout(
            storageValue: UserDefaults.standard.string(forKey: DefaultsKey.windowEdgeSnapZoneActions)
        )
    }

    func showEdgeSnapPreview(frame: CGRect) {
        edgeSnapPreviewGeneration += 1
        let panel: NSPanel
        if let existing = edgeSnapPreviewPanel {
            panel = existing
        } else {
            panel = makeEdgeSnapPreviewPanel()
            edgeSnapPreviewPanel = panel
        }
        panel.setFrame(frame, display: true)
        if !panel.isVisible {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.09
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }
    }

    func hideEdgeSnapPreview(immediately: Bool) {
        guard let panel = edgeSnapPreviewPanel, panel.isVisible else { return }
        edgeSnapPreviewGeneration += 1
        let generation = edgeSnapPreviewGeneration
        if immediately {
            panel.alphaValue = 0
            panel.orderOut(nil)
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.08
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self, weak panel] in
            guard let self, let panel,
                  generation == self.edgeSnapPreviewGeneration else { return }
            panel.orderOut(nil)
        }
    }

    private func makeEdgeSnapPreviewPanel() -> NSPanel {
        let panel = OverlayPanel(contentRect: .zero,
                                 styleMask: [.borderless, .nonactivatingPanel],
                                 backing: .buffered,
                                 defer: false)
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary,
                                    .transient, .ignoresCycle]
        panel.animationBehavior = .none
        panel.contentView = WindowEdgeSnapPreviewView(frame: .zero)
        return panel
    }
}
