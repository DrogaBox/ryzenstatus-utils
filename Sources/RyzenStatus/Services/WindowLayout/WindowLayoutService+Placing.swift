// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import ApplicationServices
import CoreGraphics

/// Putting a window in its place, and making sure it stayed there.
extension WindowLayoutService {
    @discardableResult
    func apply(_ action: WindowLayoutAction) -> WindowLayoutResult {
        guard AXIsProcessTrusted() else {
            return finish(.failure(.missingAccessibility))
        }
        guard let target = focusedTarget(for: action) else {
            return finish(.failure(.noWindow))
        }
        pruneWindowState(keeping: target.key)

        if action == .restore {
            guard let previous = frameHistory.popPrevious(for: target.key,
                                                          current: target.frame) else {
                return finish(.failure(.noRestore))
            }
            if setFrame(previous, on: target.window, windowKey: target.key) {
                lastActions.removeValue(forKey: target.key)
                restoreFrames.removeValue(forKey: target.key)
                return finish(.success(restored: true))
            }
            frameHistory.record(previous, for: target.key)
            return finish(.failure(.failed))
        }

        if action == .fullScreen {
            // A placement still settling must never write its old frame over
            // the native full-screen transition that replaces it.
            cancelSettle(for: target.windowID)
            assistiveModeSuspensions.removeValue(forKey: target.windowID)?.resume()
            // The native full screen the green button gives, toggled through
            // the same attribute the button writes. The system owns the frame
            // from here, so nothing is remembered for restore.
            var raw: CFTypeRef?
            AXUIElementCopyAttributeValue(target.window, "AXFullScreen" as CFString, &raw)
            let isFullScreen = (raw as? NSNumber)?.boolValue ?? false
            let flipped = (isFullScreen ? kCFBooleanFalse : kCFBooleanTrue) as CFTypeRef
            let applied = AXUIElementSetAttributeValue(target.window,
                                                       "AXFullScreen" as CFString,
                                                       flipped) == .success
            // Remembered like any other placement, or the "same half twice
            // means maximize" rule would still be looking at whatever the
            // window did before it went full screen.
            if applied {
                if isFullScreen {
                    lastActions.removeValue(forKey: target.key)
                } else {
                    lastActions[target.key] = .fullScreen
                }
            }
            return applied ? finish(.success(restored: false)) : finish(.failure(.failed))
        }

        if action == .minimize {
            // Same as full screen: a placement still settling must not write
            // its frame onto a window on its way to the Dock. The frame stays
            // as it was, so nothing is remembered for restore.
            cancelSettle(for: target.windowID)
            assistiveModeSuspensions.removeValue(forKey: target.windowID)?.resume()
            guard minimize(target: target) else { return finish(.failure(.failed)) }
            lastActions.removeValue(forKey: target.key)
            return finish(.success(restored: false))
        }
        let screens = NSScreen.screens
        guard let screen = bestScreen(for: target.frame, screens: screens) else {
            return finish(.failure(.failed))
        }
        let currentRect = appKitFrame(fromAX: target.frame)
        if action == .previousDisplay || action == .nextDisplay {
            guard let destination = adjacentScreen(to: screen,
                                                   screens: screens,
                                                   movingForward: action == .nextDisplay) else {
                return finish(.failure(.failed))
            }
            let rect = WindowLayoutGeometry.rectForDisplay(current: currentRect,
                                                           sourceVisibleFrame: screen.windowLayoutVisibleFrame,
                                                           destinationVisibleFrame: destination.windowLayoutVisibleFrame)
            frameHistory.record(target.frame, for: target.key)
            if setFrame(axFrame(fromAppKit: rect),
                        targetRect: rect,
                        screenVisibleFrame: destination.windowLayoutVisibleFrame,
                        action: action,
                        on: target.window,
                        windowKey: target.key) {
                lastActions[target.key] = action
                return finish(.success(restored: false))
            }
            frameHistory.discardLatest(for: target.key)
            return finish(.failure(.failed))
        }
        let sideRepeatCyclesThirds = WindowLayoutSideRepeat.cyclesThirds
        if let crossing = WindowLayoutGeometry.displayCrossing(for: action,
                                                               previousAction: lastActions[target.key],
                                                               sideRepeatCyclesThirds: sideRepeatCyclesThirds),
           accepted(actual: target.frame,
                    targetRect: placement(for: action,
                                          current: target.frame,
                                          visibleFrame: screen.windowLayoutVisibleFrame).rect,
                    action: action),
           let destination = neighbourScreen(to: screen,
                                             screens: screens,
                                             direction: crossing.direction) {
            // The window is already parked on that half, so the same shortcut
            // keeps pushing in the same direction. Without a display there,
            // the placement below keeps its normal repeated-action behavior.
            return applyPlacement(crossing.action,
                                  to: target,
                                  visibleFrame: destination.windowLayoutVisibleFrame,
                                  cyclesRepeatedAction: false)
        }
        return applyPlacement(action,
                              to: target,
                              visibleFrame: screen.windowLayoutVisibleFrame,
                              sideRepeatCyclesThirds: sideRepeatCyclesThirds)
    }

    /// Applies a pointer-selected snap target to one exact external window.
    /// Dock Preview resolves the target from the drop location; the frame still
    /// goes through the same settling and recovery path as every Window Layout
    /// placement instead of maintaining a second AX mutation algorithm.
    @discardableResult
    func finish(_ result: WindowLayoutResult) -> WindowLayoutResult {
        resultGeneration += 1
        lastResult = result
        return result
    }

    func applyPlacement(_ action: WindowLayoutAction,
                                to target: WindowLayoutTarget,
                                visibleFrame: NSRect,
                                historyFrame: WindowLayoutFrame? = nil,
                                cyclesRepeatedAction: Bool = true,
                                sideRepeatCyclesThirds: Bool = false) -> WindowLayoutResult {
        let currentRect = appKitFrame(fromAX: target.frame)
        let previousAction = cyclesRepeatedAction ? lastActions[target.key] : nil
        let cyclePress = WindowLayoutGeometry.sideCyclePress(for: action,
                                                             cyclesThirds: sideRepeatCyclesThirds)
        // The size cycle only advances when the previous placement came from
        // the same side key and the window still sits where that step left
        // it: another shortcut, or a window dragged or resized by hand in
        // between, starts over at the half.
        let cyclesSides = cyclePress != nil
            && previousAction != nil
            && WindowLayoutGeometry.sideCycleResumes(pressing: action,
                                                     settled: settledFrames[target.key])
            && WindowLayoutGeometry.sideCycleContinues(current: target.frame,
                                                       settled: settledFrames[target.key],
                                                       tolerance: frameTolerance)
        let effectiveAction = WindowLayoutGeometry.effectiveAction(for: action,
                                                                   current: currentRect,
                                                                   visibleFrame: visibleFrame,
                                                                   previousAction: previousAction,
                                                                   sideRepeatCyclesThirds: cyclesSides)
        let placement = placement(for: effectiveAction,
                                  current: target.frame,
                                  visibleFrame: visibleFrame)
        if placement.frame == target.frame {
            lastActions[target.key] = effectiveAction
            if cyclePress != nil || UserDefaults.standard.bool(forKey: DefaultsKey.windowEdgeSnapRestoreOnDrag) {
                settledFrames[target.key] = WindowLayoutSettledFrame(requested: target.frame,
                                                                     actual: target.frame,
                                                                     pressedAction: cyclePress)
            } else {
                settledFrames.removeValue(forKey: target.key)
            }
            return finish(.success(restored: false))
        }
        frameHistory.record(historyFrame ?? target.frame, for: target.key)
        // A placement from a window that is not sitting in a snapped place
        // starts a new run, so its size is the one a drag away gives back.
        let previousRestoreFrame = restoreFrames[target.key]
        let beforeDrag = WindowLayoutTarget(window: target.window, key: target.key,
                                            frame: historyFrame ?? target.frame)
        let startsRun = previousRestoreFrame == nil || !isSnapped(beforeDrag)
        if setFrame(placement.frame,
                    targetRect: placement.rect,
                    screenVisibleFrame: visibleFrame,
                    action: effectiveAction,
                    on: target.window,
                    windowKey: target.key,
                    cyclePress: cyclePress) {
            if startsRun { restoreFrames[target.key] = historyFrame ?? target.frame }
            lastActions[target.key] = effectiveAction
            return finish(.success(restored: false))
        }
        frameHistory.discardLatest(for: target.key)
        restoreFrames[target.key] = previousRestoreFrame
        return finish(.failure(.failed))
    }

    /// Whether the window still sits where its last placement put it. A window
    /// moved or resized by hand since then is no longer snapped.
    func isSnapped(_ target: WindowLayoutTarget) -> Bool {
        guard let action = lastActions[target.key],
              action != .fullScreen,
              let settled = settledFrames[target.key] else { return false }
        return target.frame.isClose(to: settled.actual, tolerance: frameTolerance)
            || target.frame.isClose(to: settled.requested, tolerance: frameTolerance)
    }

    func focusedTarget(for action: WindowLayoutAction) -> WindowLayoutTarget? {
        let ownBundleID = Bundle.main.bundleIdentifier
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownKeyWindow = NSApp.keyWindow
        let hasFocusedResizableOwnWindow = NSApp.isActive
            && ownKeyWindow?.styleMask.contains(.resizable) == true
            && !(ownKeyWindow is NSPanel)
        let frontmost = hasFocusedResizableOwnWindow
            ? ownPID
            : NSWorkspace.shared.frontmostApplication?.processIdentifier
        let pids = ([frontmost].compactMap { $0 } + WindowUseTracker.shared.apps).reduce(into: [pid_t]()) { result, pid in
            if !result.contains(pid) { result.append(pid) }
        }

        let windows = WindowServerSupport.onScreenWindowInfo()
        guard let onScreenWindowIDs = onScreenWindowIDs(in: windows) else { return nil }

        // Asked only when the app itself has no usable window.
        lazy var helpers = WindowLayoutOwner.helpers(in: windows)
        var pending = Array(pids.reversed())
        while let pid = pending.popLast() {
            let isFocusedOwnApp = pid == ownPID && hasFocusedResizableOwnWindow
            // One lookup by pid, not a fresh bridge of every running app on
            // each turn of a list that can hold dozens of them. The edge-snap
            // drag in this same file already resolves its app this way.
            // isTerminated is explicit because runningApplications drops a dead
            // pid on its own and NSRunningApplication(processIdentifier:) does
            // not: it answers with a terminated instance.
            guard let app = NSRunningApplication(processIdentifier: pid),
                  !app.isTerminated,
                  isFocusedOwnApp
                    || (WindowLayoutOwner.app(of: app) != nil && !app.isHidden
                        && app.bundleIdentifier != ownBundleID)
            else { continue }
            let axApp = AXUIElementCreateApplication(pid)
            // Bounded AX: a hung app in the MRU list must not stall the main
            // thread (and every event tap) for the default timeout.
            AXUIElementSetMessagingTimeout(axApp, 0.35)
            for attribute in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
                if let window = windowAttribute(axApp, attribute as String),
                   let target = target(from: window,
                                       app: app,
                                       onScreenWindowIDs: onScreenWindowIDs,
                                       capability: action.targetCapability) {
                    return target
                }
            }
            if let windows = windowsAttribute(axApp),
               let first = windows.compactMap({ target(from: $0,
                                                        app: app,
                                                        onScreenWindowIDs: onScreenWindowIDs,
                                                        capability: action.targetCapability) }).first {
                return first
            }
            if app.activationPolicy == .regular, let children = helpers[pid] {
                pending.append(contentsOf: children.reversed())
            }
        }
        return nil
    }

    func target(from window: AXUIElement,
                        app: NSRunningApplication,
                        onScreenWindowIDs: Set<CGWindowID>,
                        capability: WindowLayoutTargetCapability) -> WindowLayoutTarget? {
        // The app named this element as its focused, main or listed window.
        guard SwitcherSupport.describesWindow(role: role(of: window), bundleIdentifier: app.bundleIdentifier),
              !boolAttribute(window, kAXMinimizedAttribute as String),
              stringAttribute(window, kAXSubroleAttribute as String) != "AXFloatingWindow",
              let windowID = AXWindowResolver.windowID(for: window),
              onScreenWindowIDs.contains(windowID),
              let frame = frame(of: window),
              frame.size.width > 80,
              frame.size.height > 80
        else { return nil }
        let isFullScreen = boolAttribute(window, "AXFullScreen")
        guard capability == .fullScreen || !isFullScreen else { return nil }
        let hasRequiredCapability: Bool
        switch capability {
        case .position:
            hasRequiredCapability = canSetPosition(on: window)
        case .frame:
            hasRequiredCapability = canSetFrame(on: window)
        case .fullScreen:
            hasRequiredCapability = canSetFullScreen(on: window)
        case .minimize:
            hasRequiredCapability = canSetMinimized(on: window)
        }
        guard hasRequiredCapability else { return nil }
        let key = WindowLayoutWindowKey(
            processID: app.processIdentifier,
            processLaunchTime: WindowLayoutProcessStartTime(of: app.processIdentifier),
            windowID: windowID,
            application: app,
            element: window
        )
        return WindowLayoutTarget(window: window, key: key, frame: frame)
    }

    func onScreenWindowIDs(in windows: [[String: Any]] = WindowServerSupport.onScreenWindowInfo())
        -> Set<CGWindowID>? {
        guard !windows.isEmpty else { return nil }
        return Set(windows.compactMap {
            ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value
        })
    }

    /// Removes histories whose process or window no longer exists. This runs
    /// only for an explicit layout action, never from a timer or input tap.
    func pruneWindowState(keeping current: WindowLayoutWindowKey) {
        // A fresh session has nothing to prune, and the window-server and
        // launch-time lookups below cost more than the placement itself.
        guard !frameHistory.isEmpty || !lastActions.isEmpty
                || !settledFrames.isEmpty || !restoreFrames.isEmpty else { return }
        guard var activeWindows = activeWindows() else { return }
        activeWindows.insert(current)
        frameHistory.removeStaleWindows(keeping: activeWindows)
        lastActions = lastActions.filter { activeWindows.contains($0.key) }
        settledFrames = settledFrames.filter { activeWindows.contains($0.key) }
        restoreFrames = restoreFrames.filter { activeWindows.contains($0.key) }
    }

    private func activeWindows() -> WindowLayoutActiveWindows? {
        guard let windows = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements],
                                                       kCGNullWindowID) as? [[String: Any]]
        else { return nil }
        var launchTimes: [pid_t: TimeInterval] = [:]
        var unidentified: Set<pid_t> = []
        var active = WindowLayoutActiveWindows()
        for window in windows {
            guard let layer = (window[kCGWindowLayer as String] as? NSNumber)?.intValue,
                  WindowServerSupport.isSnapEligibleWindowLayer(layer),
                  let pid = (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let windowID = (window[kCGWindowNumber as String] as? NSNumber)?.uint32Value
            else { continue }
            if launchTimes[pid] == nil, !unidentified.contains(pid) {
                if let startTime = WindowLayoutProcessStartTime(of: pid) {
                    launchTimes[pid] = startTime
                } else {
                    unidentified.insert(pid)
                }
            }
            active.insert(processID: pid,
                          windowID: windowID,
                          processLaunchTime: launchTimes[pid])
        }
        return active.isEmpty ? nil : active
    }

    func placement(for action: WindowLayoutAction,
                           current: WindowLayoutFrame,
                           visibleFrame: NSRect) -> WindowLayoutPlacement {
        let rect = WindowLayoutGeometry.rect(for: action,
                                             current: appKitFrame(fromAX: current),
                                             visibleFrame: visibleFrame,
                                             windowGap: WindowLayoutGaps.windowGap,
                                             screenGap: WindowLayoutGaps.screenGap,
                                             marginPercent: WindowLayoutMargin.percent)
        let integral = rect.integral
        return WindowLayoutPlacement(frame: axFrame(fromAppKit: integral), rect: integral)
    }

    private func setFrame(_ frame: WindowLayoutFrame,
                          on window: AXUIElement,
                          windowKey: WindowLayoutWindowKey) -> Bool {
        setFrame(frame,
                 targetRect: appKitFrame(fromAX: frame),
                 screenVisibleFrame: bestScreen(for: frame)?.visibleFrame ?? appKitFrame(fromAX: frame),
                 action: .restore,
                 on: window,
                 windowKey: windowKey)
    }

    private func setFrame(_ frame: WindowLayoutFrame,
                          targetRect: NSRect,
                          screenVisibleFrame: NSRect,
                          action: WindowLayoutAction,
                          on window: AXUIElement,
                          windowKey: WindowLayoutWindowKey,
                          cyclePress: WindowLayoutAction? = nil) -> Bool {
        let windowID = windowKey.windowID
        cancelSettle(for: windowID)
        assistiveModeSuspensions.removeValue(forKey: windowID)?.resume()
        assistiveModeSuspensions[windowID] = EnhancedUserInterfaceSuspension.suspend(forAppOf: window)

        let original = self.frame(of: window)
        settledFrames.removeValue(forKey: windowKey)
        if attempt(frame, targetRect: targetRect, visibleFrame: screenVisibleFrame, action: action, on: window) {
            assistiveModeSuspensions.removeValue(forKey: windowID)?.resume()
            // Read-back is needed only by the side cycle or opt-in drag restore.
            if cyclePress != nil || UserDefaults.standard.bool(forKey: DefaultsKey.windowEdgeSnapRestoreOnDrag) {
                let actual = self.frame(of: window) ?? frame
                settledFrames[windowKey] = WindowLayoutSettledFrame(requested: frame,
                                                                    actual: actual,
                                                                    pressedAction: cyclePress)
                if !actual.isClose(to: frame, tolerance: frameTolerance) {
                    // The lenient acceptance may have read a frame the app has
                    // not committed yet; look again once it has,
                    // so a late, clamped resize still counts as the settled frame.
                    scheduleSettledFrameRefresh(for: window,
                                                windowKey: windowKey,
                                                targetRect: targetRect,
                                                action: action)
                }
            }
            return true
        }

        // Some apps commit Accessibility size changes with a short delay, so
        // the reads above can still see the old frame. Judging failure now and
        // restoring the original is what used to leave windows moved but never
        // resized: let the window settle before deciding.
        if UserDefaults.standard.bool(forKey: DefaultsKey.windowEdgeSnapRestoreOnDrag) {
            settledFrames[windowKey] = WindowLayoutSettledFrame(requested: frame,
                                                                actual: original ?? frame,
                                                                pressedAction: cyclePress)
        }
        scheduleSettle(SettleContext(window: window,
                                     windowID: windowID,
                                     frame: frame,
                                     targetRect: targetRect,
                                     screenVisibleFrame: screenVisibleFrame,
                                     action: action,
                                     original: original,
                                     previousAction: lastActions[windowKey],
                                     previousRestoreFrame: restoreFrames[windowKey],
                                     cyclePress: cyclePress,
                                     windowKey: windowKey,
                                     resultGeneration: resultGeneration + 1),
                       attempt: 0)
        return true
    }

    /// Observation only: re-reads the frame once the app has had time to
    /// commit a late resize and records it as the settled frame. Nothing is
    /// re-applied or restored, unlike the settle path, and the next placement
    /// cancels it through cancelSettle like any settle timer.
    private func scheduleSettledFrameRefresh(for window: AXUIElement,
                                             windowKey: WindowLayoutWindowKey,
                                             targetRect: NSRect,
                                             action: WindowLayoutAction) {
        let windowID = windowKey.windowID
        let timer = Timer(timeInterval: 0.3, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.settleTimers[windowID] = nil
            // The user may have resized or dragged the window by hand in
            // the meantime; the lenient acceptance alone would record that
            // as settled and let the next side action cycle from it. Only a
            // frame that moved toward the request counts as the late commit.
            guard let settled = self.settledFrames[windowKey],
                  let actual = self.frame(of: window),
                  WindowLayoutGeometry.settledFrameRefreshAccepts(actual: actual,
                                                                  settled: settled,
                                                                  tolerance: self.frameTolerance),
                  actual.isClose(to: settled.requested, tolerance: self.frameTolerance)
                    || self.accepted(actual: actual, targetRect: targetRect, action: action)
            else { return }
            self.settledFrames[windowKey] = WindowLayoutSettledFrame(requested: settled.requested,
                                                                     actual: actual,
                                                                     pressedAction: settled.pressedAction)
        }
        settleTimers[windowID] = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func scheduleSettle(_ context: SettleContext, attempt: Int) {
        let timer = Timer(timeInterval: 0.15, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.settleTimers[context.windowID] = nil
            self.continueSettle(context, attempt: attempt)
        }
        settleTimers[context.windowID] = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func continueSettle(_ context: SettleContext, attempt: Int) {
        if verified(context) {
            concludeSettle(context, success: true)
            return
        }
        if self.attempt(context.frame,
                        targetRect: context.targetRect,
                        visibleFrame: context.screenVisibleFrame,
                        action: context.action,
                        on: context.window) {
            concludeSettle(context, success: true)
            return
        }
        if attempt == 0 {
            scheduleSettle(context, attempt: 1)
            return
        }
        if let original = context.original, shouldUseMaximizeFallback(for: context.action) {
            // An ungapped scratch frame that coaxes a stubborn window into
            // resizing; the gapped target is re-applied right after.
            let currentRect = appKitFrame(fromAX: original)
            let maxFrame = axFrame(fromAppKit: WindowLayoutGeometry.rect(for: .maximize,
                                                                         current: currentRect,
                                                                         visibleFrame: context.screenVisibleFrame))
            applyFrame(maxFrame, on: context.window)
            if self.attempt(context.frame,
                            targetRect: context.targetRect,
                            visibleFrame: context.screenVisibleFrame,
                            action: context.action,
                            on: context.window) {
                concludeSettle(context, success: true)
                return
            }
        }
        concludeSettle(context, success: false)
    }

    private func verified(_ context: SettleContext) -> Bool {
        guard let actual = frame(of: context.window) else { return false }
        return actual.isClose(to: context.frame, tolerance: frameTolerance)
            || accepted(actual: actual, targetRect: context.targetRect, action: context.action)
    }

    // The action already reported success while the window was settling, so a
    // refusal this late restores the window, undoes the bookkeeping and
    // republishes the result the panel feedback listens to.
    private func concludeSettle(_ context: SettleContext, success: Bool) {
        assistiveModeSuspensions.removeValue(forKey: context.windowID)?.resume()
        if success {
            if context.cyclePress != nil || UserDefaults.standard.bool(forKey: DefaultsKey.windowEdgeSnapRestoreOnDrag) {
                settledFrames[context.windowKey] = WindowLayoutSettledFrame(requested: context.frame,
                                                                            actual: frame(of: context.window) ?? context.frame,
                                                                            pressedAction: context.cyclePress)
            }
            return
        }
        settledFrames.removeValue(forKey: context.windowKey)
        restoreFrames[context.windowKey] = context.previousRestoreFrame
        if let original = context.original {
            applyFrame(original, on: context.window)
        }
        if context.action == .restore {
            frameHistory.record(context.frame, for: context.windowKey)
        } else {
            frameHistory.discardLatest(for: context.windowKey)
        }
        if let previousAction = context.previousAction {
            lastActions[context.windowKey] = previousAction
        } else {
            lastActions.removeValue(forKey: context.windowKey)
        }
        // A second action already published a fresh result; this stale
        // failure must not overwrite the feedback the person is reading.
        if context.resultGeneration == resultGeneration {
            lastResult = .failure(.failed)
        }
    }

    func cancelSettle(for windowID: CGWindowID) {
        settleTimers.removeValue(forKey: windowID)?.invalidate()
    }

    private func attempt(_ frame: WindowLayoutFrame,
                         targetRect: NSRect,
                         visibleFrame: NSRect,
                         action: WindowLayoutAction,
                         on window: AXUIElement) -> Bool {
        for _ in 0..<3 {
            applyFrame(frame,
                       targetRect: targetRect,
                       visibleFrame: visibleFrame,
                       action: action,
                       on: window)
            guard let actual = self.frame(of: window) else { continue }
            if actual.isClose(to: frame, tolerance: frameTolerance)
                || accepted(actual: actual, targetRect: targetRect, action: action) {
                return true
            }
        }
        return false
    }

    private func shouldUseMaximizeFallback(for action: WindowLayoutAction) -> Bool {
        switch action {
        case .leftHalf, .rightHalf, .topHalf, .bottomHalf, .centerHalf,
                .leftThird, .centerThird, .rightThird, .leftTwoThirds, .rightTwoThirds, .centerTwoThirds,
                .topThird, .middleThird, .bottomThird, .topTwoThirds, .bottomTwoThirds,
                .topQuarter, .upperMiddleQuarter, .lowerMiddleQuarter, .bottomQuarter,
                .leftQuarter, .leftMiddleQuarter, .rightMiddleQuarter, .rightQuarter,
                .topLeftSixth, .topCenterSixth, .topRightSixth,
                .bottomLeftSixth, .bottomCenterSixth, .bottomRightSixth,
                .topLeftEighth, .topCenterLeftEighth, .topCenterRightEighth, .topRightEighth,
                .bottomLeftEighth, .bottomCenterLeftEighth, .bottomCenterRightEighth, .bottomRightEighth,
                .topLeft, .topRight, .bottomLeft, .bottomRight, .marginMaximize:
            return true
        default:
            return false
        }
    }

    private func applyFrame(_ frame: WindowLayoutFrame, on window: AXUIElement) {
        _ = setSize(frame.size, on: window)
        _ = setPosition(frame.origin, on: window)
        _ = setSize(frame.size, on: window)
        _ = setPosition(frame.origin, on: window)
    }

    private func applyFrame(_ frame: WindowLayoutFrame,
                            targetRect: NSRect,
                            visibleFrame: NSRect,
                            action: WindowLayoutAction,
                            on window: AXUIElement) {
        let requestedRect = WindowLayoutGeometry.anchoredRect(for: action,
                                                              targetRect: targetRect,
                                                              actualSize: frame.size,
                                                              visibleFrame: visibleFrame)
        let requestedFrame = axFrame(fromAppKit: requestedRect)
        // A shrinking window takes its new size first, so the in-between frame
        // stays inside the old one. Moved first at its old, larger size, it
        // ran past the screen edge for a moment, which apps that redraw slowly
        // (Outlook) showed as a flicker.
        if let current = self.frame(of: window)?.size,
           frame.size.width < current.width || frame.size.height < current.height {
            _ = setSize(frame.size, on: window)
        }
        _ = setPosition(requestedFrame.origin, on: window)
        _ = setSize(frame.size, on: window)
        let acceptedSize = self.frame(of: window)?.size ?? frame.size
        let anchoredRect = WindowLayoutGeometry.anchoredRect(for: action,
                                                            targetRect: targetRect,
                                                            actualSize: acceptedSize,
                                                            visibleFrame: visibleFrame)
        let anchoredFrame = axFrame(fromAppKit: anchoredRect)
        _ = setPosition(anchoredFrame.origin, on: window)
        _ = setSize(frame.size, on: window)
        let finalSize = self.frame(of: window)?.size ?? acceptedSize
        let finalRect = WindowLayoutGeometry.anchoredRect(for: action,
                                                         targetRect: targetRect,
                                                         actualSize: finalSize,
                                                         visibleFrame: visibleFrame)
        _ = setPosition(axFrame(fromAppKit: finalRect).origin, on: window)
    }

    private func accepted(actual: WindowLayoutFrame,
                          targetRect: NSRect,
                          action: WindowLayoutAction) -> Bool {
        let actualRect = appKitFrame(fromAX: actual)
        return WindowLayoutGeometry.accepts(actualRect: actualRect,
                                            targetRect: targetRect,
                                            action: action,
                                            anchorTolerance: anchorTolerance)
    }
}
