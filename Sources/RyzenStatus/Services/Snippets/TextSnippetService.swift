// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import AudioToolbox
import Carbon.HIToolbox
import CoreGraphics

/// Text snippets: typing a trigger replaces it with its expansion, with
/// {{date}}, {{time}}, {{datetime}} and {{clipboard}} filled in. The key tap,
/// the observers and the snippet cache only exist while the feature is on;
/// off means nothing lives. Requires Accessibility (the tap).
final class TextSnippetService {
    static let shared = TextSnippetService()

    /// Marks our own synthetic events so the tap never re-processes them.
    /// Same value as `OwnKeyEvent.textSnippetMarker`.
    private static let syntheticMarker: Int64 = 0x52595253

    // The tap callback and its mutable text state live off the main thread so
    // demanding foreground apps cannot turn a main-thread stall into queued
    // keyboard input for the whole session.
    private let tapLifecycleLock = NSLock()
    private var tap: CFMachPort?
    private var tapRunLoop: CFRunLoop?
    private var tapThread: Thread?
    private var shouldStopTapThread = false
    private var pendingTapRestart = false
    private var activationObserver: NSObjectProtocol?
    private let inputLock = NSLock()
    private var buffer = ""
    /// Counts the keys and clicks of the user that this tap saw. A trigger
    /// whose replacement had to wait can tell whether it is still the last
    /// thing typed, and so whether the backspaces would still land on it.
    private var inputCount = 0
    /// True while the snippet library panel is up; typing inside the library's
    /// own search field must not feed the expansion buffer.
    private var libraryVisible = false
    /// True while the command bar is up: what is typed there is a query, not
    /// a trigger, and expanding it would paste a snippet behind the bar.
    private var commandBarVisible = false
    /// Registered once when the preferences change, so no expansion pays
    /// for the file read. nil means no sound plays.
    private var expansionSound: AlertSound?
    /// Split by expansion mode at load time; the tap callback only scans.
    private var immediateSnippets: [TextSnippet] = []
    private var delimiterSnippets: [TextSnippet] = []

    private init() {
        SessionActivity.shared.onChange { [weak self] _ in self?.syncWithPreferences() }
    }

    var isRunning: Bool { tapLifecycleLock.withLock { tap != nil } }

    func syncWithPreferences() {
        let enabled = AppFeature.textSnippets.isAvailable
            && UserDefaults.standard.bool(forKey: DefaultsKey.textSnippetsEnabled)
        reloadSnippets()
        let hasWork = inputLock.withLock {
            !(immediateSnippets.isEmpty && delimiterSnippets.isEmpty)
        }
        syncExpansionSound(featureEnabled: enabled)
        if SessionActivitySupport.tapShouldRun(featureWanted: enabled && hasWork,
                                               accessibilityGranted: AXIsProcessTrusted(),
                                               sessionIsActive: SessionActivity.shared.isActive) {
            let libraryIsVisible = SnippetLibraryService.shared.isVisible
            let commandBarIsVisible = AppFeature.commandBar.isAvailable
                && CommandBarService.shared.isVisible
            inputLock.withLock {
                libraryVisible = libraryIsVisible
                commandBarVisible = commandBarIsVisible
            }
            start()
        } else {
            stop()
        }
    }

    /// Plays the sound an expansion would play, for the picker's preview.
    /// Plays the retained one, so the preview cannot demonstrate a sound
    /// other than the one that will fire; it resolves for itself only
    /// when nothing is retained, which is when the feature is off.
    func previewExpansionSound() {
        let retained = inputLock.withLock { expansionSound }
        (retained ?? Self.preferredExpansionSound())?.play()
    }

    /// The sound the stored preference resolves to. Both the preview and
    /// the armed sound come through here, so they cannot disagree about
    /// which name wins when the stored one is not available.
    private static func preferredExpansionSound() -> AlertSound? {
        TextSnippetSupport.resolvedSoundName(
            stored: UserDefaults.standard.string(forKey: DefaultsKey.snippetSoundName))
            .flatMap { AlertSound(name: $0) }
    }

    /// Picks up a change to the sound preferences on their own. The picker
    /// fires on every arrow-key move through the list, and going through
    /// syncWithPreferences would reload every snippet and tear down and
    /// rebuild the event tap each time.
    ///
    /// `featureEnabled` is whether text snippets are on at all. Passed in
    /// by syncWithPreferences, which has already worked it out, so the two
    /// cannot answer that question differently.
    func syncExpansionSound(featureEnabled: Bool? = nil) {
        let featureOn = featureEnabled ?? (AppFeature.textSnippets.isAvailable
            && UserDefaults.standard.bool(forKey: DefaultsKey.textSnippetsEnabled))
        let soundEnabled = featureOn
            && UserDefaults.standard.bool(forKey: DefaultsKey.snippetSoundEnabled)
        let sound = soundEnabled ? Self.preferredExpansionSound() : nil
        inputLock.withLock { expansionSound = sound }
    }

    func suspend() { stop() }

    func setLibraryVisible(_ visible: Bool) {
        inputLock.withLock {
            libraryVisible = visible
            if visible { buffer = "" }
        }
    }

    func setCommandBarVisible(_ visible: Bool) {
        inputLock.withLock {
            commandBarVisible = visible
            if visible { buffer = "" }
        }
    }

    /// Reloads the stored snippets; called by the settings page after edits.
    private func reloadSnippets() {
        let all = TextSnippetSupport.decode(
            UserDefaults.standard.data(forKey: DefaultsKey.textSnippets))
        inputLock.withLock {
            immediateSnippets = all.filter { $0.enabled && $0.expansion == .immediate }
            delimiterSnippets = all.filter { $0.enabled && $0.expansion == .afterDelimiter }
        }
    }

    private func start() {
        let thread = tapLifecycleLock.withLock { () -> Thread? in
            if tapThread != nil {
                if shouldStopTapThread { pendingTapRestart = true }
                return nil
            }
            shouldStopTapThread = false
            pendingTapRestart = false
            let thread = Thread { [weak self] in self?.runEventTap() }
            thread.name = "RyzenStatus Text Expansion"
            thread.qualityOfService = .userInteractive
            tapThread = thread
            return thread
        }
        thread?.start()
    }

    private func stop() {
        let snapshot = tapLifecycleLock.withLock {
            () -> (runLoop: CFRunLoop?, tap: CFMachPort?, threadExists: Bool) in
            shouldStopTapThread = true
            pendingTapRestart = false
            return (tapRunLoop, tap, tapThread != nil)
        }
        if let tap = snapshot.tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let runLoop = snapshot.runLoop {
            CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) {
                CFRunLoopStop(runLoop)
            }
            CFRunLoopWakeUp(runLoop)
        } else if !snapshot.threadExists {
            tapLifecycleLock.withLock {
                shouldStopTapThread = false
                tapThread = nil
            }
        }
        if let activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activationObserver)
            self.activationObserver = nil
        }
        resetBuffer()
    }

    private func runEventTap() {
        autoreleasepool {
            let runLoop = CFRunLoopGetCurrent()
            tapLifecycleLock.withLock { tapRunLoop = runLoop }
            guard !tapLifecycleLock.withLock({ shouldStopTapThread }) else {
                if clearEventTapThread() { startOnMain() }
                return
            }

            let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue)
                | (1 << CGEventType.leftMouseDown.rawValue)
                | (1 << CGEventType.rightMouseDown.rawValue)
            guard let tap = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: { _, type, event, userInfo in
                    guard let userInfo else { return Unmanaged.passUnretained(event) }
                    let service = Unmanaged<TextSnippetService>.fromOpaque(userInfo)
                        .takeUnretainedValue()
                    return service.handle(type: type, event: event)
                },
                userInfo: Unmanaged.passUnretained(self).toOpaque()
            ) else {
                _ = clearEventTapThread()
                return
            }

            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            tapLifecycleLock.withLock { self.tap = tap }
            CFRunLoopAddSource(runLoop, source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            DispatchQueue.main.async { [weak self] in self?.tapDidStart(tap) }

            if tapLifecycleLock.withLock({ shouldStopTapThread }) {
                CGEvent.tapEnable(tap: tap, enable: false)
            } else {
                CFRunLoopRun()
            }

            CGEvent.tapEnable(tap: tap, enable: false)
            CFRunLoopRemoveSource(runLoop, source, .commonModes)
            CFMachPortInvalidate(tap)
            if clearEventTapThread() { startOnMain() }
        }
    }

    private func clearEventTapThread() -> Bool {
        tapLifecycleLock.withLock {
            let shouldRestart = pendingTapRestart
            tap = nil
            tapRunLoop = nil
            tapThread = nil
            shouldStopTapThread = false
            pendingTapRestart = false
            return shouldRestart
        }
    }

    private func startOnMain() {
        DispatchQueue.main.async { [weak self] in self?.start() }
    }

    private func tapDidStart(_ startedTap: CFMachPort) {
        let active = tapLifecycleLock.withLock {
            tap === startedTap && !shouldStopTapThread
        }
        guard active, activationObserver == nil else { return }
        // Switching apps invalidates whatever was half-typed there.
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            // Not when the Accessibility Keyboard itself comes forward: pressing
            // one of its keys is typing into the app you were already in, so the
            // buffer has to survive it. Otherwise this clears what the mouse-down
            // branch above just took care to keep.
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
               app.bundleIdentifier == AssistiveKeyboard.bundleID {
                return
            }
            self?.resetBuffer()
        }
    }

    private func resetBuffer() {
        inputLock.withLock { buffer = "" }
    }

    // MARK: - Tap

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            // stop() switches the tap off itself, and that is reported here
            // like a disable by the system. A stop under way has nothing to
            // recover: syncing would start the tap again under a suspend().
            let currentTap = tapLifecycleLock.withLock { shouldStopTapThread ? nil : tap }
            if SessionActivity.shared.isActive, AXIsProcessTrusted(), let currentTap {
                CGEvent.tapEnable(tap: currentTap, enable: true)
            } else if currentTap != nil {
                DispatchQueue.main.async { [weak self] in self?.syncWithPreferences() }
            }
            return Unmanaged.passUnretained(event)
        }
        // Clicks move the caret somewhere unknown; the half-typed trigger is
        // no longer where the deletes would land. A click on the Accessibility
        // Keyboard is the exception: there the mouse is how a key is pressed,
        // so the click types a character and leaves the caret alone. Window
        // enumeration is skipped when the keyboard is not running.
        if type == .leftMouseDown || type == .rightMouseDown {
            inputLock.withLock { inputCount &+= 1 }
            if !AssistiveKeyboard.ownsPoint(event.location) { resetBuffer() }
            return Unmanaged.passUnretained(event)
        }
        guard type == .keyDown else { return Unmanaged.passUnretained(event) }
        // Never react to our own synthetic typing.
        guard event.getIntegerValueField(.eventSourceUserData) != Self.syntheticMarker else {
            return Unmanaged.passUnretained(event)
        }
        // Password fields: the system enables secure input; typing there must
        // stay exactly as typed, and the buffer must not remember any of it.
        guard !IsSecureEventInputEnabled() else {
            resetBuffer()
            return Unmanaged.passUnretained(event)
        }
        // Visibility is mirrored behind the same lock as the buffer, so this
        // callback never has to ask AppKit or wait for the main thread.
        let ownFieldIsOpen = inputLock.withLock { () -> Bool in
            inputCount &+= 1
            return libraryVisible || commandBarVisible
        }
        guard !ownFieldIsOpen else {
            resetBuffer()
            return Unmanaged.passUnretained(event)
        }
        // Shortcuts are commands, not text.
        if !event.flags.intersection([.maskCommand, .maskControl]).isEmpty {
            resetBuffer()
            return Unmanaged.passUnretained(event)
        }

        let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
        switch keyCode {
        case kVK_Delete:
            inputLock.withLock {
                if !buffer.isEmpty { buffer.removeLast() }
            }
            return Unmanaged.passUnretained(event)
        case kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow, kVK_Escape,
             kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown, kVK_ForwardDelete:
            resetBuffer()
            return Unmanaged.passUnretained(event)
        default:
            break
        }

        var length = 0
        var characters = [UniChar](repeating: 0, count: 4)
        event.keyboardGetUnicodeString(maxStringLength: 4, actualStringLength: &length, unicodeString: &characters)
        guard length > 0 else { return Unmanaged.passUnretained(event) }
        let typed = String(utf16CodeUnits: characters, count: length)

        if let first = typed.first, TextSnippetSupport.delimiters.contains(first) {
            // A delimiter can complete an afterDelimiter trigger. The typed
            // delimiter is swallowed and kept after the replacement, either
            // in the same paste or as the original key after typed injection.
            let matched = inputLock.withLock { () -> (snippet: TextSnippet, deleteCount: Int, typedTrigger: String)? in
                let match = TextSnippetSupport.expansionMatch(buffer: buffer,
                                                              expansion: .afterDelimiter,
                                                              snippets: delimiterSnippets,
                                                              swallowed: "")
                buffer = ""
                return match
            }
            if let matched {
                return expand(matched.snippet,
                              deleteCount: matched.deleteCount,
                              typedTrigger: matched.typedTrigger,
                              trailingKeyCode: CGKeyCode(keyCode),
                              trailingFlags: event.flags,
                              trailingText: typed,
                              failureKeyCode: CGKeyCode(keyCode))
                    ? nil
                    : Unmanaged.passUnretained(event)
            }
            return Unmanaged.passUnretained(event)
        }

        let matched = inputLock.withLock { () -> (snippet: TextSnippet, deleteCount: Int, typedTrigger: String)? in
            buffer = TextSnippetSupport.bufferAppending(buffer, typed: typed)
            let match = TextSnippetSupport.expansionMatch(buffer: buffer,
                                                          expansion: .immediate,
                                                          snippets: immediateSnippets,
                                                          swallowed: typed)
            if match != nil { buffer = "" }
            return match
        }
        if let matched {
            // Suppress the final trigger event once the replacement path has
            // accepted it. A busy transient paste fails open to normal typing.
            return expand(matched.snippet,
                          deleteCount: matched.deleteCount,
                          typedTrigger: matched.typedTrigger,
                          trailingKeyCode: nil,
                          trailingFlags: [],
                          trailingText: "",
                          failureKeyCode: CGKeyCode(keyCode),
                          failureFlags: event.flags)
                ? nil
                : Unmanaged.passUnretained(event)
        }
        return Unmanaged.passUnretained(event)
    }

    // MARK: - Expansion

    @discardableResult
    private func expand(_ snippet: TextSnippet,
                        deleteCount: Int,
                        typedTrigger: String,
                        trailingKeyCode: CGKeyCode?,
                        trailingFlags: CGEventFlags,
                        trailingText: String,
                        failureKeyCode: CGKeyCode?,
                        failureFlags: CGEventFlags = []) -> Bool {
        let didExpand = expansionSoundCue()
        func post(clipboard: String?, destination: @escaping Destination,
                  pending: () -> Bool = { true }, commit: () -> Bool = { true }) -> Bool {
            let text = TextSnippetSupport.expand(
                snippet.replacement,
                date: Date(),
                clipboard: clipboard
            )
            return Self.postExpansion(deleteCount: deleteCount,
                                      typedTrigger: typedTrigger,
                                      text: text,
                                      trailingKeyCode: trailingKeyCode,
                                      trailingFlags: trailingFlags,
                                      trailingText: trailingText,
                                      failureKeyCode: failureKeyCode,
                                      failureFlags: failureFlags,
                                      destination: destination,
                                      pending: pending,
                                      commit: commit,
                                      didExpand: didExpand)
        }
        // The main thread gets a limited time to make the replacement. The key
        // is taken right before the first thing is typed: one that was not
        // taken in time stays with the app and nothing is typed late, and one
        // that was taken is not let go because the typing took long.
        //
        // Guard, in place of a synchronous read: the
        // {{clipboard}} substitution never reads the pasteboard where
        // anything waits on it. A pasteboard owner wedged behind a password
        // prompt would otherwise hold the main thread, and with it this
        // callback and every key behind it. needsClipboard() gates the read
        // (no {{clipboard}} means no cost) and the read rides the shared
        // pasteboard lane; the expansion posts from the completion instead of
        // waiting.
        guard TextSnippetSupport.needsClipboard(snippet.replacement) else {
            if Thread.isMainThread { return destination().map { post(clipboard: nil, destination: $0) } ?? false }
            return MainThreadGate.main.runDeciding { pending, commit in
                guard pending(), let destination = self.destination() else { return }
                _ = post(clipboard: nil, destination: destination, pending: pending, commit: { commit(true) })
            }
        }
        let typedWith = inputLock.withLock { inputCount }
        func readThenPost(commit: () -> Bool) -> Bool {
            // Where the trigger was typed is settled before the read, and the
            // key is taken for it.
            guard let destination = destination() else { return false }
            let label = trailingKeyCode == nil ? Self.typedLabel(of: failureKeyCode, flags: failureFlags) : nil
            guard commit() else { return false }
            GeneralPasteboardAccess.shared.async({
                NSPasteboard.general.string(forType: .string)
            }, then: { clipboard in
                // Something typed or clicked since then sits where the
                // backspaces would go. The trigger stays as it is.
                guard self.inputLock.withLock({ self.inputCount }) == typedWith else { return }
                // The key was already swallowed, so a paste refused here
                // (another one still in flight) has to give it back itself
                // rather than fail open by passing it.
                guard !post(clipboard: clipboard, destination: destination), let failureKeyCode else { return }
                Self.postKey(failureKeyCode, flags: failureFlags) {
                    destination().valid && (trailingKeyCode != nil
                        || Self.typedLabel(of: failureKeyCode, flags: failureFlags) == label)
                }
            })
            return true
        }
        if Thread.isMainThread { return readThenPost(commit: { true }) }
        return MainThreadGate.main.runDeciding { pending, commit in
            guard pending() else { return }
            _ = readThenPost(commit: { commit(true) })
        }
    }

    /// Whether what is typed now still reaches the place the trigger was typed
    /// in, and the app to ask about its selection when that is not a panel of
    /// ours. Asked on the main thread.
    typealias Destination = () -> (valid: Bool, pid: pid_t?)

    /// Remembers where the keys go right now. Nil when nothing can be typed
    /// there. Main thread only.
    private func destination() -> Destination? {
        // A nonactivating panel takes the keys while the app behind it stays
        // in front.
        func keyWindow() -> ObjectIdentifier? {
            MainActor.assumeIsolated { NSApp?.keyWindow.map(ObjectIdentifier.init) }
        }
        let window = keyWindow()
        let app = window == nil ? NSWorkspace.shared.frontmostApplication : nil
        guard window != nil || (app?.processIdentifier ?? 0) > 0,
              let started = tapLifecycleLock.withLock({ shouldStopTapThread ? nil : tap }) else { return nil }
        return { [weak self] in
            guard let self, self.tapLifecycleLock.withLock({ self.tap === started && !self.shouldStopTapThread }),
                  SessionActivity.shared.isActive, !IsSecureEventInputEnabled(),
                  keyWindow() == window else { return (false, nil) }
            if window != nil { return (true, nil) }
            let current = NSWorkspace.shared.frontmostApplication
            return (current == app, current?.processIdentifier)
        }
    }

    /// Where every synthetic event goes out. Replaced in tests, which must
    /// never type into the app in front.
    static var send: (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) }

    /// One key press through the synthetic source, so the tap lets it pass.
    /// `allowed` is asked right before the first half goes out.
    private static func postKey(_ keyCode: CGKeyCode, flags: CGEventFlags = [],
                                allowed: () -> Bool = { true }) {
        let source = CGEventSource(stateID: .hidSystemState)
        source?.userData = syntheticMarker
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: down) else { return }
            event.flags = flags
            if down, !allowed() { return }
            send(event)
        }
    }

    /// What a key types on the current keyboard. A letter is only given back
    /// while its key still types that letter.
    private static func typedLabel(of keyCode: CGKeyCode?, flags: CGEventFlags) -> String? {
        guard let keyCode else { return nil }
        return GlobalShortcut.layoutKeyLabel(for: Int64(keyCode), usesCommand: false,
                                             usesShift: flags.contains(.maskShift),
                                             capsLockOn: flags.contains(.maskAlphaShift))
    }

    /// Hung off the replacement going out rather than off `postExpansion`'s
    /// return value: a transient paste reports success as soon as it reaches
    /// the pasteboard lane, so its return cannot tell a paste that went out
    /// from one that failed open to typing. It also keeps the sound behind
    /// the paste instead of ahead of it, since the shortcut waits for the
    /// modifiers to come up.
    ///
    /// Nil when no sound is retained, which is when the feature is off.
    private func expansionSoundCue() -> (() -> Void)? {
        guard let sound = inputLock.withLock({ expansionSound }) else { return nil }
        return {
            // Async because the typed path calls this while the tap callback
            // may still be blocked on the main queue, and asking the sound
            // server to play is a round trip that must not sit inside the
            // window macOS disables the tap for.
            DispatchQueue.main.async { sound.play() }
        }
    }

    /// Whether one of this app's windows takes the keys. A panel that never
    /// activates the app, like the island's scratchpad, is key while the app
    /// behind it stays frontmost, and that app's field is not where the
    /// backspaces land. AppKit is read on the main thread, where both
    /// expansion paths post their backspaces; anywhere else counts as ours,
    /// so no other app is asked.
    private static var ownWindowIsKey: Bool {
        guard Thread.isMainThread else { return true }
        return MainActor.assumeIsolated { NSApp.keyWindow != nil }
    }

    /// Also the snippet library's insertion path (deleteCount 0): one typing
    /// routine, one synthetic marker, one set of quirks. `typedTrigger` is
    /// the text the `deleteCount` backspaces clear.
    @discardableResult
    static func postExpansion(deleteCount: Int,
                              typedTrigger: String,
                              text: String,
                              trailingKeyCode: CGKeyCode?,
                              trailingFlags: CGEventFlags,
                              trailingText: String = "",
                              failureKeyCode: CGKeyCode? = nil,
                              failureFlags: CGEventFlags = [],
                              destination: Destination? = nil,
                              pending: () -> Bool = { true },
                              commit: () -> Bool = { true },
                              didExpand: (() -> Void)? = nil) -> Bool {
        let source = CGEventSource(stateID: .hidSystemState)
        source?.userData = syntheticMarker

        // A paste takes the trigger before it waits. If the first backspace
        // cannot be made, the original key stays with the app instead.
        let delete = CGKeyCode(kVK_Delete)
        var firstDelete: (down: CGEvent, up: CGEvent)?
        if deleteCount > 0 {
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: delete, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: delete, keyDown: false),
                  pending() else { return false }
            down.flags = []
            up.flags = []
            firstDelete = (down, up)
        }

        // Asked right before the backspaces go out, so the count covers a
        // completion the field shows by then. Typing waits while the field
        // answers, so every question, up to five for a selection that looks
        // like a completion, shares one short time limit. Runs on the main
        // thread on the typed and the pasted path alike.
        //
        // `commit` takes the key, once, right before the first backspace. The
        // questions before it can all together outlast the wait for the key.
        @discardableResult
        func postDeletes(commit: () -> Bool = { true }) -> Bool {
            // Only the app just checked is asked. It is not checked again after
            // measuring the selection: a suggestion that went away by then
            // changes the count.
            let target = destination?()
            guard target?.valid != false else { return false }
            guard let firstDelete else { return true }
            let pid = target == nil && !ownWindowIsKey
                ? NSWorkspace.shared.frontmostApplication?.processIdentifier : target?.pid
            let selection = pid.flatMap {
                SelectedTextReader.focusedTextSelection(processID: $0, timeout: 0.15)
            }
            let count = TextSnippetSupport.triggerDeleteCount(
                deleteCount, typed: typedTrigger,
                focusedSelection: selection.map { (range: $0.range, textLength: $0.textLength) }
            ) { selection?.text(in: $0) }
            guard commit() else { return false }
            send(firstDelete.down)
            send(firstDelete.up)
            for _ in 1..<max(count, 1) { postKey(delete) }
            return true
        }

        if TextSnippetSupport.requiresPaste(text) {
            let payload = TextSnippetSupport.pastePayload(text: text, trailingText: trailingText)
            let label = trailingKeyCode == nil ? typedLabel(of: failureKeyCode, flags: failureFlags) : nil
            guard destination?().valid != false else { return false }
            // Plain-text paste on Command-V would take this paste for a press
            // of its own shortcut, with the trigger already erased.
            var releasedPlainPaste = false
            return TransientPaste.shared.paste(
                payload,
                admit: commit,
                prepareShortcut: {
                    // Made when the trigger was typed and sent now.
                    if let firstDelete {
                        firstDelete.down.timestamp = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                        firstDelete.up.timestamp = firstDelete.down.timestamp
                    }
                    return postDeletes()
                },
                willPostShortcut: {
                    releasedPlainPaste = PastePlainService.shared.releaseForStandardPaste()
                },
                didPostShortcut: {
                    if releasedPlainPaste { PastePlainService.shared.syncWithPreferences() }
                    didExpand?()
                },
                didFail: {
                    guard let failureKeyCode else { return }
                    postKey(failureKeyCode, flags: failureFlags) {
                        destination?().valid != false && (trailingKeyCode != nil
                            || typedLabel(of: failureKeyCode, flags: failureFlags) == label)
                    }
                }
            )
        }

        if deleteCount > 0 {
            guard postDeletes(commit: commit) else { return false }
        } else if text.isEmpty {
            guard destination?().valid != false, commit() else { return false }
        }

        // Typed injection instead of pasting: the clipboard stays untouched.
        // Keystroke events carry at most ~20 UTF-16 units reliably.
        // Guard, stricter than a surrogate-only check: chunk on Character
        // boundaries. A fixed 20-unit split that only protects surrogate
        // pairs still cuts a combining sequence (or a ZWJ emoji) in half
        // and types a replacement character (\u{FFFD}) for it.
        var index = text.startIndex
        while index < text.endIndex {
            var chunkEnd = index
            var units = 0
            while chunkEnd < text.endIndex {
                let next = text.index(after: chunkEnd)
                let graphemeUnits = text[chunkEnd..<next].utf16.count
                if units > 0, units + graphemeUnits > 20 { break }
                chunkEnd = next
                units += graphemeUnits
            }
            let chunk = Array(String(text[index..<chunkEnd]).utf16)
            for down in [true, false] {
                let first = deleteCount == 0 && index == text.startIndex && down
                guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else {
                    if first { return false }
                    continue
                }
                event.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                // A trigger of a single key has no backspace to take it with.
                if first, destination?().valid == false || !commit() { return false }
                send(event)
            }
            index = chunkEnd
        }

        if let trailingKeyCode {
            postKey(trailingKeyCode, flags: trailingFlags)
        }
        didExpand?()
        return true
    }
}

/// One alert sound file registered with the system sound server, so it
/// plays the way the Mac's own alert sounds do: through the sound effects
/// output device, at the alert volume, with the screen flash Accessibility
/// can ask for in place of a sound. NSSound would play it on the default
/// output device at the main volume, ignoring all three.
private final class AlertSound {
    private let soundID: SystemSoundID

    init?(name: String) {
        var soundID: SystemSoundID = 0
        let url = TextSnippetSupport.soundFileURL(for: name) as CFURL
        guard AudioServicesCreateSystemSoundID(url, &soundID) == noErr else { return nil }
        self.soundID = soundID
    }

    deinit {
        AudioServicesDisposeSystemSoundID(soundID)
    }

    func play() {
        // The completion holds this instance until playback ends, so a
        // preview that resolved its own sound is not disposed mid-note.
        AudioServicesPlayAlertSoundWithCompletion(soundID) { withExtendedLifetime(self) {} }
    }
}
