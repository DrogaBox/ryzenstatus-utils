// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Combine
import CoreGraphics
import UniformTypeIdentifiers

/// Turns the standard Back and Forward side buttons into the matching app
/// commands. File managers and browsers expose those commands as Command-[ and
/// Command-], or wherever the current keyboard puts them (see
/// `MouseNavigationKeys`); other apps keep working when they provide the same
/// menu command.
/// Apps that handle the side buttons themselves (some browsers, virtual
/// machines, remote screens) receive the untouched events instead, except in
/// their open and save dialogs, and an app with neither command gets its click
/// back. Nothing is installed while the opt-in feature is off. Requires
/// Accessibility for the modifying event tap and menu action.
///
/// The tap is served by the pointer thread and settles every event there, so a
/// middle or side click never waits for the main thread. What an app has to
/// answer for (its focus, its menus) is asked on `menuQueue`. Everything else
/// belongs to the main thread, except what `tapLock` guards.
final class MouseNavigationService: ObservableObject {
    static let shared = MouseNavigationService()

    @Published private(set) var isRunning = false

    private let tapCreation: EventTap.Creation
    private var eventTap: EventTap?
    /// The side buttons being held whose Down was taken. Under `tapLock`.
    private var gestures = MouseNavigationSupport.Gestures()
    /// Guards what the tap callback reads on the pointer thread.
    private let tapLock = NSLock()
    /// Alive only while the tap is, like every other resource here.
    private var keyboardObserver: NSObjectProtocol?
    /// Registered web handlers that should keep their native side-button events.
    /// Resolved outside the tap callback so its hot path only reads memory.
    /// Under `tapLock`.
    private var webURLHandlers: Set<String> = []
    private var webHandlerObservers: [NSObjectProtocol] = []
    private var webHandlerRefreshWork: DispatchWorkItem?
    private var webHandlerRefreshGeneration = 0

    private init(tapCreation: EventTap.Creation = .live) {
        self.tapCreation = tapCreation
        // A filter tap owned by a switched-away login session stalls input in
        // the session on screen. Hand it back on resign and rebuild it from
        // preferences when this session becomes active again.
        SessionActivity.shared.onChange { [weak self] _ in
            self?.syncWithPreferences()
        }
    }

    func syncWithPreferences() {
        let wanted = AppFeature.mouseNavigation.isAvailable
            && UserDefaults.standard.bool(forKey: DefaultsKey.mouseNavigationEnabled)
        if SessionActivitySupport.tapShouldRun(
            featureWanted: wanted,
            accessibilityGranted: AXIsProcessTrusted(),
            sessionIsActive: SessionActivity.shared.isActive
        ) {
            start()
        } else {
            stop()
        }
    }

    func suspend() { stop() }

    private func start() {
        if let current = eventTap {
            // A live tap means the feature is installed. A tap the window
            // server refused has ended its lifetime but is not handed back
            // until its deferred teardown runs, and the session coming back is
            // exactly what makes the re-arm refused: a resync that arrives in
            // that gap has to install a fresh tap instead of finding this one
            // and reporting the feature as running.
            guard !current.isActive else {
                isRunning = true
                return
            }
            stop()
        }
        let handlers = Self.registeredWebURLHandlers()
        tapLock.withLock {
            webURLHandlers = handlers
            gestures = .init()
        }
        let mask = CGEventMask(1 << CGEventType.otherMouseDown.rawValue)
            | CGEventMask(1 << CGEventType.otherMouseUp.rawValue)
            | CGEventMask(1 << CGEventType.otherMouseDragged.rawValue)
        let tap = EventTap(
            location: .cghidEventTap,
            mask: mask,
            server: .pointer,
            creation: tapCreation,
            onRearmRefused: { [weak self] in self?.tapWasRefused($0) },
            handler: { [weak self] type, event in
                guard let self else { return Unmanaged.passUnretained(event) }
                return self.handle(type: type, event: event)
            },
            rearm: {
                let wanted = AppFeature.mouseNavigation.isAvailable
                    && UserDefaults.standard.bool(forKey: DefaultsKey.mouseNavigationEnabled)
                return SessionActivitySupport.tapShouldRun(
                    featureWanted: wanted,
                    accessibilityGranted: AXIsProcessTrusted(),
                    sessionIsActive: SessionActivity.shared.isActive
                )
            }
        )
        eventTap = tap
        guard tap.install() else {
            eventTap = nil
            tapLock.withLock { webURLHandlers.removeAll() }
            isRunning = false
            return
        }
        observeWebHandlerChanges()
        // Which keys carry Back and Forward depends on the keyboard in use.
        // The Go menu answers on every click; without it the answer is asked
        // for now and again on every keyboard change.
        MouseNavigationKeys.refresh()
        keyboardObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil,
            queue: .main
        ) { _ in MouseNavigationKeys.refresh() }
        isRunning = true
    }

    private func stop() {
        eventTap?.stop()
        eventTap = nil
        if let keyboardObserver {
            DistributedNotificationCenter.default().removeObserver(keyboardObserver)
        }
        keyboardObserver = nil
        webHandlerRefreshGeneration += 1
        webHandlerRefreshWork?.cancel()
        webHandlerRefreshWork = nil
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        for observer in webHandlerObservers { workspaceCenter.removeObserver(observer) }
        webHandlerObservers.removeAll()
        MouseNavigationKeys.reset()
        tapLock.withLock {
            webURLHandlers.removeAll()
            gestures = .init()
        }
        isRunning = false
    }

    /// The shared tap refused to re-arm and tore itself down: release it before
    /// asking again. A resync that arrived in the gap may already have replaced
    /// it, and that tap is left alone.
    private func tapWasRefused(_ tap: EventTap) {
        guard eventTap === tap else { return }
        stop()
        syncWithPreferences()
    }

    private func observeWebHandlerChanges() {
        let center = NSWorkspace.shared.notificationCenter
        let names: [Notification.Name] = [
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didMountNotification,
            NSWorkspace.didUnmountNotification,
        ]
        webHandlerObservers = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                let activatedPID = (notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                    as? NSRunningApplication)?.processIdentifier
                guard MouseNavigationSupport.shouldRefreshWebHandlers(
                    isApplicationActivation: notification.name
                        == NSWorkspace.didActivateApplicationNotification,
                    activatedPID: activatedPID,
                    ownPID: ProcessInfo.processInfo.processIdentifier
                ) else { return }
                self?.scheduleWebHandlerRefresh()
            }
        }
    }

    private func scheduleWebHandlerRefresh() {
        webHandlerRefreshGeneration += 1
        let generation = webHandlerRefreshGeneration
        webHandlerRefreshWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.eventTap?.isInstalled == true,
                  self.webHandlerRefreshGeneration == generation else { return }
            self.webHandlerRefreshWork = nil
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let handlers = MouseNavigationService.registeredWebURLHandlers()
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.eventTap?.isInstalled == true,
                          self.webHandlerRefreshGeneration == generation else { return }
                    self.tapLock.withLock { self.webURLHandlers = handlers }
                }
            }
        }
        webHandlerRefreshWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    /// Runs on the pointer thread. Only a side button going down can wait for
    /// the main one, and only for a limited time.
    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let buttonNumber = event.getIntegerValueField(.mouseEventButtonNumber)
        guard type == .otherMouseDown || type == .otherMouseUp || type == .otherMouseDragged,
              let direction = MouseNavigationSupport.direction(forButtonNumber: buttonNumber) else {
            return Unmanaged.passUnretained(event)
        }

        // The rest of a gesture follows its Down. Letting the Up or a Drag
        // through after taking the Down, or taking them after it went by,
        // leaves an app with half a click.
        if type != .otherMouseDown {
            let taken = tapLock.withLock { gestures.consumes(buttonNumber, released: type == .otherMouseUp) }
            return taken ? nil : Unmanaged.passUnretained(event)
        }

        guard let press = press(for: event, button: buttonNumber) else {
            tapLock.withLock { gestures.begin(buttonNumber, taken: false) }
            return Unmanaged.passUnretained(event)
        }
        tapLock.withLock { gestures.begin(buttonNumber, taken: true) }
        // Leave the event-tap callback immediately: finding the command in the
        // app's menus can take a while and must never let the tap time out.
        DispatchQueue.main.async { [weak self] in self?.perform(direction, press: press) }
        return nil
    }

    /// The press to act on, or nil for one that is not ours. Every answer comes
    /// from memory but two: the app under the pointer, asked only while the
    /// exception list names one, and the dialog of a browser.
    private func press(for event: CGEvent, button: Int64) -> SwallowedPress? {
        // A side button claimed as the radial menu's summoner, or carrying a
        // mouse button shortcut, belongs to that feature. This tap runs at
        // the HID level, before those session taps, so the whole gesture
        // passes through untouched for the owner to take downstream; the
        // other side button keeps navigating. While the shortcut capture row
        // is listening, every press belongs to it, including a button with no
        // mapping yet, or the capture could never see the button it is asked
        // to watch for.
        guard !RadialMenuSupport.claimsMouseButton(button),
              !MouseButtonShortcutSupport.claimsButton(button),
              !MouseButtonShortcutService.isCaptureActive,
              // Our Settings window handles raw side buttons without
              // Accessibility. Do not replace them with an AX command.
              let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              !MouseNavigationSupport.passThroughBundleIDs.contains(app.bundleIdentifier ?? ""),
              // The same goes for an app the user put on the exception list.
              !MouseAppExceptions.shared.excludesActionTarget(.navigation, at: event.location)
        else { return nil }
        // Browsers navigate with the raw button; replacing it would drop
        // navigation the user already had. Their open and save dialogs do not
        // know it. This is the one question asked while the click waits, for
        // a moment at most, and only of an app that keeps its side buttons.
        var panel: MouseNavigationSupport.FilePanel?
        let handlers = tapLock.withLock { webURLHandlers }
        if MouseNavigationSupport.shouldPassThrough(bundleIdentifier: app.bundleIdentifier,
                                                    webURLHandlers: handlers) {
            panel = MouseNavigationFocusReader.read(app.processIdentifier, within: .holdingClick)?.panel
            guard let panel else { return nil }
            // A click beside the dialog is still the browser's.
            let location = event.location
            let onPanel = PointerTapQuestion.ask(within: PointerTapQuestion.pressLimit) {
                Self.isOn(panel, at: location, frontPID: app.processIdentifier)
            }
            guard onPanel == true else { return nil }
        }
        guard let down = event.copy() else { return nil }
        return SwallowedPress(down: down, appPID: app.processIdentifier, nativePanel: panel)
    }

    /// Whether a click at `point` would reach this dialog. Main thread only.
    private static func isOn(_ panel: MouseNavigationSupport.FilePanel, at point: CGPoint, frontPID: pid_t?) -> Bool {
        let receiver = FocusFollowsMouseService.receivingWindow(at: point)
        return panel.takes(frontPID: frontPID, receiver: receiver,
                           owner: receiver.flatMap(WindowServerSupport.ownerProcessID(ofWindowID:)))
    }

    private static func registeredWebURLHandlers() -> Set<String> {
        guard let url = URL(string: "https://example.invalid") else { return [] }
        let urlHandlers = Set(NSWorkspace.shared.urlsForApplications(toOpen: url).compactMap {
            Bundle(url: $0)?.bundleIdentifier
        })
        let documentHandlers = Set(NSWorkspace.shared.urlsForApplications(toOpen: UTType.html).compactMap {
            Bundle(url: $0)?.bundleIdentifier
        })
        return MouseNavigationSupport.nativeWebHandlers(
            urlHandlers: urlHandlers, documentHandlers: documentHandlers)
    }

    /// Where the app in front is asked for its focus and its menus, and where
    /// their item is pressed: none of it is up to us how long it takes.
    private let menuQueue = DispatchQueue(label: "RyzenStatus.MouseNavigation.menu", qos: .userInitiated)

    private enum MenuLookup {
        /// The item to press, and the shortcut to type if it refuses.
        case found(AXUIElement, fallback: MouseNavigationKeys.Shortcut?)
        case missed(MouseNavigationMenuMiss)
    }

    /// A side-button Down this tap swallowed, the app in front when the
    /// button went down, the one the click is for, and the dialog of a browser
    /// it was taken for.
    private struct SwallowedPress {
        let down: CGEvent
        let appPID: pid_t
        let nativePanel: MouseNavigationSupport.FilePanel?
        /// The window the press landed on.
        var windowID: CGWindowID?
        /// How long the app in front took to answer for its menus.
        var searched: TimeInterval = 0
        private let started = ProcessInfo.processInfo.systemUptime

        init(down: CGEvent, appPID: pid_t, nativePanel: MouseNavigationSupport.FilePanel?) {
            self.down = down
            self.appPID = appPID
            self.nativePanel = nativePanel
        }

        var deadline: TimeInterval { started + MouseNavigationSupport.PressLife.limit }

        /// A click that waited through a stall is dropped, not done late, and
        /// so is one whose app is no longer in front.
        var isCurrent: Bool {
            MouseNavigationSupport.PressLife.isCurrent(age: ProcessInfo.processInfo.systemUptime - started,
                                                       searched: searched)
                && NSWorkspace.shared.frontmostApplication?.processIdentifier == appPID
        }
    }

    /// What one look through the menus has found so far, for every shortcut
    /// the command may sit on, most likely first.
    private struct MenuSearch {
        let shortcuts: [MouseNavigationKeys.Shortcut]
        let deadline: TimeInterval
        var visited = 0
        var matches: [MouseNavigationSupport.MenuMatches<AXUIElement>]
        /// False once a question timed out or the cap cut the search short.
        var answeredInFull = true

        init(shortcuts: [MouseNavigationKeys.Shortcut], deadline: TimeInterval) {
            self.shortcuts = shortcuts
            self.deadline = deadline
            matches = Array(repeating: .init(), count: shortcuts.count)
        }

        /// An enabled item under the most likely shortcut cannot be beaten.
        var isSettled: Bool {
            matches.isEmpty || matches[0].enabled != nil || ProcessInfo.processInfo.systemUptime >= deadline
        }
    }

    /// Main thread. Reads the only two things the app in front has no say in,
    /// and leaves the rest to `menuQueue`.
    private func perform(_ direction: MouseNavigationDirection, press: SwallowedPress) {
        guard let tap = eventTap, tap.isActive, press.isCurrent else { return }
        var press = press
        // The press itself goes to the window under the pointer, which can
        // belong to an app behind the one in front. One window server query
        // reads it first thing here, before the menus are searched and another
        // window can take its place; its owner is only looked up if needed.
        press.windowID = FocusFollowsMouseService.receivingWindow(at: press.down.location)
        let shortcuts = MouseNavigationKeys.candidates(for: direction)
        menuQueue.async { [weak self, press] in
            // Time spent behind another click counts against this one.
            guard press.isCurrent else { return }
            let focus = MouseNavigationFocusReader.read(press.appPID, within: .afterClick)
            if let panel = press.nativePanel ?? focus?.panel {
                // A dialog that closed or was replaced since does not get it.
                guard focus?.panel == panel, let shortcut = shortcuts.first else { return }
                self?.finish(press, tap: tap) { $0.postCommand(shortcut, for: press, to: panel) }
                return
            }
            self?.searchMenus(for: shortcuts, press: press, focus: focus, tap: tap)
        }
    }

    /// Back to the main thread, where the tap may have been taken down.
    private func finish(_ press: SwallowedPress, tap: EventTap,
                        _ work: @escaping (MouseNavigationService) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.eventTap === tap, tap.isActive, press.isCurrent else { return }
            work(self)
        }
    }

    /// On `menuQueue`. Prefer the app's actual menu item: this preserves
    /// app-specific behavior, and the shortcuts looked for are the ones this
    /// keyboard carries. One look through the menus serves all of them. The
    /// synthetic shortcut is only a fallback when an item that read enabled
    /// refuses the press.
    private func searchMenus(for shortcuts: [MouseNavigationKeys.Shortcut], press: SwallowedPress,
                             focus: MouseNavigationFocusReader.Focus?, tap: EventTap) {
        var press = press
        let start = ProcessInfo.processInfo.systemUptime
        let result = Self.lookupMenuItem(shortcuts: shortcuts, pid: press.appPID, deadline: press.deadline)
        press.searched = ProcessInfo.processInfo.systemUptime - start
        // Another document or a dialog can have come up during the search.
        guard tap.isActive, press.isCurrent,
              MouseNavigationFocusReader.Focus.menuStillFits(
                  from: focus, to: MouseNavigationFocusReader.read(press.appPID, within: .afterClick))
        else { return }
        switch result {
        case let .found(item, fallback):
            guard press.isCurrent, Self.prepare(item, deadline: press.deadline) else { return }
            let pressed = AXUIElementPerformAction(item, kAXPressAction as CFString)
            // No answer can mean that the command is already running. Never
            // send it twice.
            guard pressed != .success, pressed != .cannotComplete, let fallback else { return }
            finish(press, tap: tap) { $0.postCommand(fallback, for: press, to: nil) }
        case .missed(let miss):
            // No verified Back or Forward in this app. Posting the shortcut
            // blindly is not an option: the same keys deeper in other menus
            // are editing commands (shift code left, rearrange layers) and a
            // stray side click must never touch the document.
            guard miss == .absent else { return }
            finish(press, tap: tap) { $0.handBack(press, after: miss) }
        }
    }

    private static func lookupMenuItem(shortcuts: [MouseNavigationKeys.Shortcut],
                                       pid: pid_t, deadline: TimeInterval) -> MenuLookup {
        let application = AXUIElementCreateApplication(pid)
        var search = MenuSearch(shortcuts: shortcuts, deadline: deadline)
        if let menuBar: AXUIElement = attribute(kAXMenuBarAttribute, from: application, search: &search) {
            findMenuItems(in: menuBar, depth: 0, search: &search)
        }
        guard ProcessInfo.processInfo.systemUptime < deadline else { return .missed(.unanswered) }
        guard let target = MouseNavigationSupport.itemToPress(enabled: search.matches.map(\.enabled),
                                                              disabled: search.matches.map(\.unconfirmed),
                                                              searchedInFull: search.answeredInFull) else {
            return .missed(MouseNavigationSupport.miss(
                sawDisabledItem: search.matches.contains { !$0.unconfirmed.isEmpty },
                answeredInFull: search.answeredInFull))
        }
        // Only an item that read enabled falls back to its shortcut. One that
        // read disabled may really be off.
        return .found(target.item, fallback: target.readEnabled ? shortcuts[target.shortcut] : nil)
    }

    private static func findMenuItems(in element: AXUIElement, depth: Int, search: inout MenuSearch) {
        // Depth 3 is a direct item of a top level menu (bar, bar item, menu,
        // item). Back and Forward always live there (Go, History); the same
        // key equivalents inside submenus belong to editing commands and are
        // deliberately out of reach. This also keeps the traversal short.
        guard depth <= 3, !search.isSettled else { return }
        guard search.visited < 600 else {
            search.answeredInFull = false
            return
        }
        search.visited += 1

        let command: String? = attribute(kAXMenuItemCmdCharAttribute, from: element, search: &search)
        let modifiers: NSNumber? = attribute(kAXMenuItemCmdModifiersAttribute, from: element, search: &search)
        let enabled: NSNumber? = attribute(kAXEnabledAttribute, from: element, search: &search)
        for (index, shortcut) in search.shortcuts.enumerated()
        where MouseNavigationSupport.matchesCommand(menuCharacter: command,
                                                    menuModifiers: modifiers?.uint32Value,
                                                    character: shortcut.character,
                                                    modifiers: shortcut.menuModifiers) {
            search.matches[index].record(element, enabled: enabled?.boolValue)
        }

        // Items at the depth cap cannot host a match below them; skipping
        // the children copy saves one AX round trip per menu item.
        guard depth < 3 else { return }
        let children: [AXUIElement] = attribute(kAXChildrenAttribute, from: element, search: &search) ?? []
        for child in children {
            if search.isSettled { break }
            findMenuItems(in: child, depth: depth + 1, search: &search)
        }
    }

    /// A busy app gets a moment for each question, and never more than what
    /// is left of the click.
    private static func prepare(_ element: AXUIElement, deadline: TimeInterval) -> Bool {
        let timeout = Float(min(0.35, deadline - ProcessInfo.processInfo.systemUptime))
        return timeout > 0 && AXUIElementSetMessagingTimeout(element, timeout) == .success
    }

    private static func attribute<T>(_ name: String, from element: AXUIElement, search: inout MenuSearch) -> T? {
        guard prepare(element, deadline: search.deadline) else {
            search.answeredInFull = false
            return nil
        }
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        // Only a value, or a plain statement that there is none, answers the
        // question. A timeout, or an element the app replaced mid-search,
        // leaves it open, and the search no longer speaks for every item.
        switch error {
        case .success, .noValue, .attributeUnsupported: break
        default: search.answeredInFull = false
        }
        guard error == .success else { return nil }
        return value as? T
    }

    /// Puts a swallowed side click back for an app with no Back or Forward to
    /// press, so it gets the button it would get with this feature off. It
    /// goes back whole, the release right behind the press, and the real
    /// release that follows is swallowed with the rest of the gesture. A hold
    /// arrives as a plain click: once this tap has swallowed a press, neither
    /// the session's nor the HID system's button state reports the button as
    /// down, so a press still held cannot be told from one already over.
    /// Posted past this tap, at the current time and where the pointer was
    /// just read, so the pointer never jumps back to where the press began.
    private func handBack(_ press: SwallowedPress, after miss: MouseNavigationMenuMiss) {
        // One reading of the pointer serves both the check and the click, so
        // the click lands where the check looked.
        guard let windowID = press.windowID, let pointer = CGEvent(source: nil)?.location,
              MouseNavigationSupport.returnsClick(
                  miss: miss,
                  appStillInFront: press.isCurrent,
                  pressedOverApp: WindowServerSupport.ownerProcessID(ofWindowID: windowID) == press.appPID,
                  pointerOverSameWindow: FocusFollowsMouseService.receivingWindow(at: pointer) == windowID)
        else { return }
        let down = press.down
        down.location = pointer
        down.timestamp = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        guard let up = down.copy() else { return }
        up.type = .otherMouseUp
        down.post(tap: .cgSessionEventTap)
        up.post(tap: .cgSessionEventTap)
    }

    /// Types the command to the app the click was for, or to its dialog while
    /// the pointer is still on it.
    private func postCommand(_ shortcut: MouseNavigationKeys.Shortcut, for press: SwallowedPress,
                             to panel: MouseNavigationSupport.FilePanel?) {
        if let panel {
            guard let pointer = CGEvent(source: nil)?.location,
                  press.windowID == panel.windowID,
                  Self.isOn(panel, at: pointer, frontPID: press.appPID) else { return }
        }
        // The key that carries the command is the one this keyboard would use,
        // which is not the bracket key on keyboards that cannot type brackets
        // without Option.
        guard let stroke = MouseNavigationKeys.commandStroke(for: shortcut) else { return }
        let source = CGEventSource(stateID: .hidSystemState)
        guard let down = CGEvent(keyboardEventSource: source,
                                 virtualKey: stroke.keyCode,
                                 keyDown: true),
              let up = CGEvent(keyboardEventSource: source,
                               virtualKey: stroke.keyCode,
                               keyDown: false) else { return }
        // No keyboardSetUnicodeString: a forced character string on a
        // shortcut event breaks menu key equivalent dispatch in the target
        // app, so the command would arrive and still do nothing. The virtual
        // key plus the modifier flags are all a shortcut needs.
        let flags: CGEventFlags = stroke.needsShift ? [.maskCommand, .maskShift] : .maskCommand
        down.flags = flags
        up.flags = flags
        guard press.isCurrent else { return }
        down.postToPid(press.appPID)
        up.postToPid(press.appPID)
    }
}
