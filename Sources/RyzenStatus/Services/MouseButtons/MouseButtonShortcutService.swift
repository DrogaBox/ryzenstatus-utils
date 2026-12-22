// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import ApplicationServices
import Combine
import CoreGraphics

/// Types a keyboard shortcut when an extra mouse button is pressed. The
/// mapped button's click is the shortcut's alone: the whole gesture is
/// consumed, so the app under the pointer never sees the press it used to
/// get (the Settings caption promises exactly that). Nothing is installed
/// while the feature is off or while no button is mapped. Requires
/// Accessibility for the modifying event tap and the posted keys.
///
/// One button may instead hold and drag for Spaces and Mission Control.
/// That press is only held back, not taken: it becomes the
/// app's ordinary click again the moment the release arrives without the
/// pointer having gone anywhere. Same tap, because the drags it measures are
/// events this one already receives.
final class MouseButtonShortcutService: ObservableObject {
    static let shared = MouseButtonShortcutService()
    /// Marks the press this service hands back to the system, so the tap it
    /// re-enters does not take it straight back. The window gesture tags its
    /// own replayed presses the same way.
    private static let replayedPressMarker: Int64 = 0x52595253
    /// Read by Smooth Scroll before it touches any side-wheel fields. False
    /// while this feature is off, unavailable, untrusted or has no wheel map.
    /// Scroll taps ask from the pointer thread, so it answers under a lock.
    private(set) static var hasActiveSideWheelInterest: Bool {
        get { sharedFlagsLock.withLock { sideWheelInterest } }
        set { sharedFlagsLock.withLock { sideWheelInterest = newValue } }
    }
    private static let sharedFlagsLock = NSLock()
    private static var sideWheelInterest = false
    private static var captureActive = false

    /// True while the tap is up and the mapped buttons actually fire.
    @Published private(set) var isRunning = false
    /// The last extra button or side-wheel direction that arrived while
    /// Settings was asking for one. Nil means nothing has arrived yet.
    @Published private(set) var lastInputSeen: Int64?

    /// True while the Settings capture row is listening for a press. The
    /// other button-owning taps (navigation at the HID level, the radial
    /// menu's summoner) read this and let every extra button through, so the
    /// press being captured reaches this service instead of navigating or
    /// opening the wheel. Written on the main thread, readable from any tap.
    private(set) static var isCaptureActive: Bool {
        get { sharedFlagsLock.withLock { captureActive } }
        set { sharedFlagsLock.withLock { captureActive = newValue } }
    }

    // The state below belongs to the main thread. What the tap needs to let an
    // event go by itself is copied into `route` on every change.
    private var mappings: [Int64: GlobalShortcut] = [:] { didSet { publishRoute() } }
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var tapIncludesSideWheel = false
    /// Set only while the Settings capture row is on screen. The tap stays up
    /// during capture even with no mappings yet, so the row can see the press.
    private var isCapturing = false { didSet { publishRoute() } }
    private var isCapturingSpacesGesture = false
    /// Buttons whose current press was consumed. The Up and Drag of a gesture
    /// must follow its Down: a mapping removed mid-press must not let half a
    /// gesture leak to the app underneath.
    private var consumedButtons: Set<Int64> = [] { didSet { publishRoute() } }
    /// True while the tap only exists to swallow the pending Up of a button
    /// whose Down it consumed; no new press is claimed in this state.
    private var isDraining = false
    /// A tap whose event mask changed is rebuilt after its already-consumed
    /// buttons release. Rebuilding before then would leak unmatched Up events.
    private var restartAfterDrain = false
    /// Timestamp (ns, event clock) of the last touch gesture phase. This keeps
    /// side-wheel capture from claiming a trackpad's phaseless tail. Kept by
    /// the tap on the pointer thread, cleared by the main one: under `routeLock`.
    private var lastGesturePhaseTimestamp: UInt64?
    private var wantsSideWheelEvents = false
    private var sideWheelGesture = MouseButtonShortcutSupport.SideWheelGestureGate()
    /// The button the Spaces and Mission Control drag is bound to, or nil.
    private var spacesButton: Int64? { didSet { publishRoute() } }
    /// The held press being watched for such a drag.
    private var spacesGesture: SpacesGesturePress? { didSet { publishRoute() } }
    /// What the pointer thread knows about the buttons, under `routeLock`.
    private var route = MouseButtonShortcutSupport.TapRoute()
    private let routeLock = NSLock()

    /// A press on the bound button while it may still turn out to be a drag.
    /// The copy is what goes back to the app when it never does.
    private struct SpacesGesturePress {
        let button: Int64
        let down: CGEvent
        /// Read once, at the press: a direction flipped halfway through a drag
        /// would send the hand back over Spaces it just left.
        let followsDrag: Bool
        var tracker: MouseSpacesGestureSupport.Tracker
    }

    private init() {
        // A switched-away session cannot keep a filter tap alive just to drain
        // a button: WindowServer would make the session on screen wait for it.
        // Tear down immediately on resign and rebuild from preferences on return.
        SessionActivity.shared.onChange { [weak self] active in
            guard let self else { return }
            if active {
                self.syncWithPreferences()
            } else {
                self.tearDownTap(replayPendingSpacesPress: false)
            }
        }
    }

    func syncWithPreferences() {
        let defaults = UserDefaults.standard
        let enabled = AppFeature.mouseButtonShortcuts.isAvailable
            && defaults.bool(forKey: DefaultsKey.mouseButtonShortcutsEnabled)
        mappings = MouseButtonShortcutSupport.decode(
            defaults.dictionary(forKey: DefaultsKey.mouseButtonShortcuts) as? [String: String])
        wantsSideWheelEvents = enabled && (isCapturing
            || mappings[MouseButtonShortcutSupport.sideWheelLeftInput] != nil
            || mappings[MouseButtonShortcutSupport.sideWheelRightInput] != nil)
        spacesButton = MouseButtonShortcutSupport.spacesGestureButton()
        let canOwnTap = SessionActivitySupport.tapShouldRun(
            featureWanted: true,
            accessibilityGranted: AXIsProcessTrusted(),
            sessionIsActive: SessionActivity.shared.isActive
        )
        guard canOwnTap else {
            // Neither a switched-away nor an untrusted session may wait for a
            // future Up. Clear custody and hand the event chain back now.
            tearDownTap(replayPendingSpacesPress: false)
            return
        }
        // A press held for a button that just stopped being the gesture's is
        // owed back to the app, whatever happens to the tap next.
        if let spacesGesture, spacesGesture.button != spacesButton {
            flushSpacesPress()
        }
        // Capture holds the tap up by itself: the press being asked for may
        // be the drag's, and the drag's switch is not the shortcut switch.
        // Either capture row only exists while its own switch is on.
        let wanted = (enabled && !mappings.isEmpty) || isCapturing || spacesButton != nil
        guard wanted else {
            stop()
            return
        }
        // A tap the system disabled (Accessibility revoked and regranted)
        // never revives on its own; rebuild it instead of keeping the corpse.
        // Torn down directly, not through stop(): a dead tap can no longer
        // deliver the pending Up of a held button, so draining for it would
        // only keep the corpse and leave every mapped button silent.
        if let tap, !CGEvent.tapIsEnabled(tap: tap) {
            tearDownTap(replayPendingSpacesPress: false)
        }
        if isDraining, tap != nil {
            // The feature was turned back on before the old consumed press
            // released. Finish that pair first, then rebuild with current prefs.
            restartAfterDrain = true
            return
        }
        start()
    }

    /// Force-stops the tap regardless of preferences. Unlike a normal toggle
    /// off, an app/session teardown cannot wait indefinitely for a future Up.
    func suspend() {
        let mayReplayPendingPress = SessionActivity.shared.isActive && AXIsProcessTrusted()
        tearDownTap(replayPendingSpacesPress: mayReplayPendingPress)
    }

    /// Starts and stops reporting which extra button arrives, for the
    /// Settings capture row. Syncs on both edges: the way in may need to
    /// raise the tap before the first mapping exists, and the way out drops
    /// it again when nothing is mapped.
    func setCapturing(_ capturing: Bool, forSpacesGesture: Bool = false) {
        let capturesSpaces = capturing && forSpacesGesture
        guard isCapturing != capturing || isCapturingSpacesGesture != capturesSpaces else { return }
        isCapturing = capturing
        isCapturingSpacesGesture = capturesSpaces
        Self.isCaptureActive = capturing
        lastInputSeen = nil
        syncWithPreferences()
    }

    private func start() {
        if tap != nil, tapIncludesSideWheel != wantsSideWheelEvents {
            if !consumedButtons.isEmpty {
                Self.hasActiveSideWheelInterest = false
                MouseAppExceptions.shared.setSourceTracking(false, for: .buttonShortcuts)
                isDraining = true
                restartAfterDrain = true
                isRunning = false
                return
            }
            tearDownTap()
        }
        guard tap == nil else {
            Self.hasActiveSideWheelInterest = wantsSideWheelEvents
            MouseAppExceptions.shared.setSourceTracking(wantsSideWheelEvents, for: .buttonShortcuts)
            isRunning = true
            return
        }
        guard AXIsProcessTrusted() else {
            Self.hasActiveSideWheelInterest = false
            MouseAppExceptions.shared.setSourceTracking(false, for: .buttonShortcuts)
            isRunning = false
            return
        }
        // The callback asks it about wheel events, so it is built here, on the
        // main thread and before a tap exists to hold an event for it.
        if wantsSideWheelEvents { _ = AppSwitcher.shared }
        // The session tap runs after the HID-level navigation tap, which
        // already lets a button this feature claims pass through whole.
        var mask = (CGEventMask(1) << CGEventType.otherMouseDown.rawValue)
            | (CGEventMask(1) << CGEventType.otherMouseUp.rawValue)
            | (CGEventMask(1) << CGEventType.otherMouseDragged.rawValue)
        if wantsSideWheelEvents {
            mask |= CGEventMask(1) << CGEventType.scrollWheel.rawValue
        }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { proxy, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let service = Unmanaged<MouseButtonShortcutService>.fromOpaque(userInfo).takeUnretainedValue()
                return service.receive(proxy: proxy, type: type, event: event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            tapIncludesSideWheel = false
            Self.hasActiveSideWheelInterest = false
            MouseAppExceptions.shared.setSourceTracking(false, for: .buttonShortcuts)
            isRunning = false
            return
        }
        self.tap = tap
        tapIncludesSideWheel = wantsSideWheelEvents
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        runLoopSource = source
        if let source { PointerTapRunLoop.add(source) }
        CGEvent.tapEnable(tap: tap, enable: true)
        Self.hasActiveSideWheelInterest = wantsSideWheelEvents
        MouseAppExceptions.shared.setSourceTracking(wantsSideWheelEvents, for: .buttonShortcuts)
        isRunning = true
    }

    private func stop() {
        Self.hasActiveSideWheelInterest = false
        MouseAppExceptions.shared.setSourceTracking(false, for: .buttonShortcuts)
        restartAfterDrain = false
        // A button whose Down this tap consumed must have its Up consumed by
        // the same tap, or the app under the pointer receives half a click.
        // With a claimed button still physically held, the tap stays alive
        // in drain mode until the release arrives (handle() finishes the
        // teardown), instead of dying between the halves. This also covers
        // ending a capture right after the first press.
        if !consumedButtons.isEmpty, tap != nil {
            isDraining = true
            isRunning = false
            return
        }
        tearDownTap()
    }

    private func tearDownTap(replayPendingSpacesPress: Bool = true) {
        Self.hasActiveSideWheelInterest = false
        MouseAppExceptions.shared.setSourceTracking(false, for: .buttonShortcuts)
        // A press still held back has to go back to the app before the tap
        // holding it disappears, or that click is simply lost.
        if replayPendingSpacesPress {
            flushSpacesPress()
        } else {
            spacesGesture = nil
        }
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let runLoopSource {
            PointerTapRunLoop.remove(runLoopSource, invalidating: tap)
        } else if let tap {
            CFMachPortInvalidate(tap)
        }
        tap = nil
        runLoopSource = nil
        tapIncludesSideWheel = false
        consumedButtons.removeAll()
        routeLock.withLock { lastGesturePhaseTimestamp = nil }
        sideWheelGesture.reset()
        isDraining = false
        restartAfterDrain = false
        isRunning = false
    }

    private func publishRoute() {
        let updated = MouseButtonShortcutSupport.TapRoute(
            mappedButtons: Set(mappings.keys),
            spacesButton: spacesButton,
            heldSpacesButton: spacesGesture?.button,
            consumedButtons: consumedButtons,
            isCapturing: isCapturing)
        routeLock.withLock { route = updated }
    }

    /// Runs on the pointer thread. Ordinary wheel ticks and buttons nobody
    /// mapped are let go here; only the ones this feature may own are put to
    /// the main thread, which keeps every mapping, capture and held press.
    private func receive(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            PointerTapQuestion.tell { [weak self] in self?.recoverDisabledTap() }
            return Unmanaged.passUnretained(event)
        }
        if type == .scrollWheel {
            guard mayBeSideWheel(event) else { return Unmanaged.passUnretained(event) }
            let taken = PointerTapQuestion.ask(within: PointerTapQuestion.pressLimit) {
                self.takesSideWheel(event)
            } ?? false
            return taken ? nil : Unmanaged.passUnretained(event)
        }
        // The press this service gave back to the system. Looking at it again
        // would take it right back and never let go.
        if event.getIntegerValueField(.eventSourceUserData) == Self.replayedPressMarker {
            return Unmanaged.passUnretained(event)
        }
        let button = event.getIntegerValueField(.mouseEventButtonNumber)
        let step = routeLock.withLock {
            route.step(for: button, isDown: type == .otherMouseDown, isDrag: type == .otherMouseDragged)
        }
        let answer: ButtonAnswer?
        switch step {
        case .pass: return Unmanaged.passUnretained(event)
        case .consume: return nil
        case .askWithinLimit:
            answer = PointerTapQuestion.ask(within: PointerTapQuestion.pressLimit) {
                self.handleButton(button, type: type, event: event)
            }
        case .ask:
            answer = PointerTapQuestion.ask { self.handleButton(button, type: type, event: event) }
        }
        guard let answer else { return Unmanaged.passUnretained(event) }
        // Posted through the tap it is leaving, which places it ahead of the
        // event this callback is about to return.
        answer.replay?.tapPostEvent(proxy)
        return answer.isConsumed ? nil : Unmanaged.passUnretained(event)
    }

    private func recoverDisabledTap() {
        // Our own teardown is reported like a disable by the system. A tap
        // already let go of has nothing to recover.
        guard let tap else { return }
        sideWheelGesture.reset()
        // While the tap was off the rest of that press went straight to
        // the app. Keep custody only for buttons that are still physically
        // held; a released button's Up has already bypassed this tap.
        flushSpacesPress()
        consumedButtons = consumedButtons.filter {
            MouseButtonShortcutSupport.isPressed(
                $0, pressedButtons: NSEvent.pressedMouseButtons)
        }

        let enabled = AppFeature.mouseButtonShortcuts.isAvailable
            && UserDefaults.standard.bool(forKey: DefaultsKey.mouseButtonShortcutsEnabled)
        let wanted = (enabled && !mappings.isEmpty) || isCapturing || spacesButton != nil
        let shouldRun = SessionActivitySupport.tapShouldRun(
            featureWanted: wanted || !consumedButtons.isEmpty,
            accessibilityGranted: AXIsProcessTrusted(),
            sessionIsActive: SessionActivity.shared.isActive
        )
        if shouldRun, !restartAfterDrain || !consumedButtons.isEmpty {
            if !wanted || restartAfterDrain {
                isDraining = true
                isRunning = false
            }
            CGEvent.tapEnable(tap: tap, enable: true)
        } else {
            tearDownTap(replayPendingSpacesPress: false)
            syncWithPreferences()
        }
    }

    /// What the main thread decided about one button event.
    private struct ButtonAnswer {
        let isConsumed: Bool
        /// A held press owed to the app, to go out ahead of this event.
        var replay: CGEvent?

        static let consumed = ButtonAnswer(isConsumed: true)
        static let passed = ButtonAnswer(isConsumed: false)
    }

    private func handleButton(_ button: Int64, type: CGEventType, event: CGEvent) -> ButtonAnswer {
        // The tap may have been torn down while this event was on its way.
        guard tap != nil else { return .passed }
        if type == .otherMouseDown {
            if isDraining {
                return .passed
            }
            if isCapturing {
                // The capture row reports every extra button, even one it
                // will refuse, so it can explain instead of leaving the user
                // guessing. The press itself belongs to the capture: letting
                // it through would navigate, open a system overlay bound to
                // that button, or fire its old mapping while the user is
                // rearranging buttons. The middle button is captured only
                // for the Spaces drag; shortcut capture leaves it alone.
                let consumesPress = isCapturingSpacesGesture
                    ? MouseSpacesGestureSupport.canBind(button)
                    : MouseButtonShortcutSupport.canMap(button)
                // Publishing can finish capture synchronously. Take custody
                // first so stopping capture still drains this press's release.
                if consumesPress { consumedButtons.insert(button) }
                lastInputSeen = button
                return consumesPress ? .consumed : .passed
            }
            // An app on the exception list keeps its buttons: the press goes
            // through whole and no shortcut is sent. Capture is
            // above on purpose, so a button can still be added from Settings
            // while such an app is in front.
            guard !MouseAppExceptions.shared.excludesActionTarget(.buttonShortcuts, at: event.location) else {
                return .passed
            }
            if button == spacesButton {
                return armSpacesGesture(event, button: button)
            }
            guard let shortcut = MouseButtonShortcutSupport.firesShortcut(
                for: button,
                isAvailable: AppFeature.mouseButtonShortcuts.isAvailable,
                isEnabled: UserDefaults.standard.bool(forKey: DefaultsKey.mouseButtonShortcutsEnabled),
                mappings: mappings,
                claimedByWheel: RadialMenuSupport.claimsMouseButton)
            else { return .passed }
            consumedButtons.insert(button)
            post(shortcut)
            return .consumed
        }

        if let gesture = spacesGesture, gesture.button == button {
            switch type {
            case .otherMouseDragged:
                advanceSpacesGesture(to: event.location)
                return .consumed
            case .otherMouseUp:
                spacesGesture = nil
                guard gesture.tracker.didFire else {
                    // The pointer never went far enough to mean anything, so
                    // the press was only a click: hand it back first and let
                    // this release close the pair. Below the thresholds this
                    // feature costs the app nothing at all.
                    return ButtonAnswer(isConsumed: false,
                                        replay: spacesReplay(of: gesture.down, at: event.location))
                }
                // A press that did fire is already held in consumedButtons,
                // and the release below belongs to it.
            default:
                return .consumed
            }
        }

        // Up and Drag follow their Down's decision, so a mapping edited
        // mid-press can never split a gesture in half.
        guard consumedButtons.contains(button) else {
            return .passed
        }
        if type == .otherMouseUp {
            consumedButtons.remove(button)
            // The drain existed only for this release; finishing outside the
            // callback keeps the mach port teardown off the tap's own stack.
            if isDraining, consumedButtons.isEmpty {
                let shouldRestart = restartAfterDrain
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isDraining, self.consumedButtons.isEmpty else { return }
                    self.tearDownTap()
                    if shouldRestart {
                        self.syncWithPreferences()
                    }
                }
            }
        }
        return .consumed
    }

    // MARK: - Spaces and Mission Control drag

    /// Holds the bound button's press back while it may still become a drag.
    /// Without a copy there is nothing to give back, and keeping a press that
    /// can never be returned is worse than not holding it at all. A press
    /// arriving while one is still held means that release never came, so the
    /// stale copy is dropped rather than replayed at a spot the pointer left.
    private func armSpacesGesture(_ event: CGEvent, button: Int64) -> ButtonAnswer {
        guard let down = event.copy() else { return .passed }
        spacesGesture = SpacesGesturePress(
            button: button,
            down: down,
            followsDrag: UserDefaults.standard.bool(forKey: DefaultsKey.mouseSpacesGestureFollowsDrag),
            tracker: .init(origin: event.location))
        return .consumed
    }

    private func advanceSpacesGesture(to point: CGPoint) {
        guard var gesture = spacesGesture else { return }
        let action = gesture.tracker.advance(to: point,
                                             now: ProcessInfo.processInfo.systemUptime)
        spacesGesture = gesture
        guard let action else { return }
        // The press has done something, so its release belongs here too and
        // the app never receives half a click.
        consumedButtons.insert(gesture.button)
        perform(MouseSpacesGestureSupport.resolved(action, followsDrag: gesture.followsDrag))
    }

    /// Spaces and the overviews are asked for the way the keyboard asks for
    /// them. The window server refuses software-simulated touch gestures, and
    /// the combination it registered for that command is the one thing it
    /// still accepts. A command whose shortcut the user switched
    /// off in System Settings reads as nil, and the gesture stays silent
    /// rather than pressing something else.
    private func perform(_ action: MouseSpacesGestureSupport.Action) {
        let shortcut: SpaceWindowBridge.SpaceShortcut?
        switch action {
        case .spaceLeft: shortcut = SpaceWindowBridge.spaceShortcut(.left)
        case .spaceRight: shortcut = SpaceWindowBridge.spaceShortcut(.right)
        case .missionControl: shortcut = SpaceWindowBridge.overviewShortcut(.missionControl)
        case .appExpose: shortcut = SpaceWindowBridge.overviewShortcut(.appExpose)
        }
        guard let shortcut else { return }
        SpaceWindowBridge.pressSpaceShortcut(shortcut)
    }

    /// Gives up a held press outside the release that would normally close it.
    private func flushSpacesPress() {
        guard let gesture = spacesGesture else { return }
        spacesGesture = nil
        // Handing the press back only closes into a whole click while a
        // release is still coming. With the button already up, that release
        // reached the app on its own, and the press would be left down with
        // nothing to lift it. A press that already fired owes nothing back.
        guard !gesture.tracker.didFire,
              MouseButtonShortcutSupport.isPressed(
                  gesture.button, pressedButtons: NSEvent.pressedMouseButtons
              ) else { return }
        spacesReplay(of: gesture.down, at: nil).post(tap: .cgSessionEventTap)
    }

    /// A held press made ready to go back into the stream. It carries the
    /// release point and the current time, so the app reads the pair as one
    /// short click on one element however long the button was held.
    private func spacesReplay(of down: CGEvent, at point: CGPoint?) -> CGEvent {
        if let point { down.location = point }
        down.timestamp = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        down.setIntegerValueField(.eventSourceUserData, value: Self.replayedPressMarker)
        return down
    }

    /// Whether a wheel event is a side-wheel tick of a mouse, on the pointer
    /// thread. Every wheel event passes here while a direction is mapped, and
    /// the ordinary vertical ones must cost nothing but this.
    private func mayBeSideWheel(_ event: CGEvent) -> Bool {
        guard !AppSwitcher.shared.scrollNavigationActive,
              Self.hasActiveSideWheelInterest,
              event.getIntegerValueField(.eventSourceUserData) != ScrollWheelSupport.syntheticTag,
              event.getIntegerValueField(.eventSourceUserData) != ScrollWheelSupport.horizontalRedirectTag
        else { return false }
        let traits = Self.wheelTraits(of: event)
        let timestamp = UInt64(event.timestamp)
        let secondsSinceGesturePhase = routeLock.withLock { () -> Double? in
            let elapsed = lastGesturePhaseTimestamp.map { Double(timestamp &- $0) / 1_000_000_000.0 }
            if traits.momentumPhase != 0 || traits.scrollPhase != 0 {
                lastGesturePhaseTimestamp = timestamp
            }
            return elapsed
        }
        // Turning the wheel for Scroll Direction only changes signs, so the
        // axis that wins is already known before it.
        return ScrollWheelSupport.isMouseWheel(traits, secondsSinceLastGesturePhase: secondsSinceGesturePhase)
            && Self.sideWheelInput(of: event, isContinuous: traits.isContinuous) != nil
    }

    /// Smooth scrolling, Scroll Direction and linear scrolling all run at the
    /// annotated stage, after this session tap, so a tick taken here never
    /// reaches them.
    private func takesSideWheel(_ event: CGEvent) -> Bool {
        // Scroll Direction's tap used to turn the wheel at the HID stage,
        // ahead of this one, so the directions Settings recorded, and the
        // ones that fired, are the turned ones. Reading the same here keeps
        // every saved shortcut on the direction it had.
        guard tap != nil, Self.hasActiveSideWheelInterest, !isDraining,
              let input = Self.sideWheelInput(of: ScrollInverter.directionApplied(to: event),
                                              isContinuous: Self.wheelTraits(of: event).isContinuous)
        else { return false }
        let timestamp = UInt64(event.timestamp)
        if isCapturing {
            guard sideWheelGesture.shouldFire(input, at: timestamp) else { return true }
            // Report after the tap callback returns so Settings can stop and
            // tear down this tap without invalidating its current stack.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isCapturing else { return }
                self.lastInputSeen = input
            }
            return true
        }
        guard let shortcut = mappings[input] else { return false }
        let sourceProcessID = event.getIntegerValueField(.eventSourceUnixProcessID)
        if MouseAppExceptions.shared.excludesActionTarget(
            .buttonShortcuts, at: event.location, sourceProcessID: sourceProcessID) {
            return false
        }
        guard sideWheelGesture.shouldFire(input, at: timestamp) else { return true }
        post(shortcut)
        return true
    }

    private static func wheelTraits(of event: CGEvent) -> ScrollWheelEventTraits {
        ScrollWheelEventTraits(
            isContinuous: event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0,
            momentumPhase: event.getIntegerValueField(.scrollWheelEventMomentumPhase),
            scrollPhase: event.getIntegerValueField(.scrollWheelEventScrollPhase),
            scrollCount: event.getIntegerValueField(.scrollWheelEventScrollCount)
        )
    }

    private static func sideWheelInput(of wheel: CGEvent, isContinuous: Bool) -> Int64? {
        MouseButtonShortcutSupport.sideWheelInput(
            isContinuous: isContinuous,
            vertical: (
                line: Double(wheel.getIntegerValueField(.scrollWheelEventDeltaAxis1)),
                fixedPoint: wheel.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1),
                point: Double(wheel.getIntegerValueField(.scrollWheelEventPointDeltaAxis1))
            ),
            horizontal: (
                line: Double(wheel.getIntegerValueField(.scrollWheelEventDeltaAxis2)),
                fixedPoint: wheel.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2),
                point: Double(wheel.getIntegerValueField(.scrollWheelEventPointDeltaAxis2))
            )
        )
    }

    /// The shortcut goes out as a virtual key plus the flags a real press of
    /// it carries, nothing more. No keyboardSetUnicodeString: a forced
    /// character string on a shortcut event breaks menu key equivalent
    /// dispatch in the target app, so the combination would arrive and still
    /// do nothing.
    ///
    /// It enters where the keyboard's own presses enter, so every listener on
    /// the way sees the same press a finger would have made. Sent further
    /// along, it would still reach the app in front but stay invisible to
    /// anything watching the keyboard, which is why a shortcut belonging to
    /// the system or to another app did nothing at all.
    private func post(_ shortcut: GlobalShortcut) {
        guard shortcut.hasUsableKeyCode else { return }
        let source = CGEventSource(stateID: .hidSystemState)
        guard let down = CGEvent(keyboardEventSource: source,
                                 virtualKey: CGKeyCode(shortcut.keyCode),
                                 keyDown: true),
              let up = CGEvent(keyboardEventSource: source,
                               virtualKey: CGKeyCode(shortcut.keyCode),
                               keyDown: false) else { return }
        let flags = shortcut.syntheticEventFlags
        down.flags = flags
        up.flags = flags
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }
}
