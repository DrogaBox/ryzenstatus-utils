// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import ApplicationServices
import Combine
import CoreGraphics
import SwiftUI

/// Cut and paste for files in Finder: ⌘X marks the current selection, ⌘V moves
/// it into the folder you're viewing. A global event tap claims those two
/// shortcuts only while Finder is frontmost and no text field is being edited,
/// so renaming and text editing keep working untouched.
///
/// The decision to swallow a keystroke is made synchronously: the tap thread
/// settles every key that is not for Finder's files, with a fast Accessibility
/// role check as its last question, and the main thread adds the marks and the
/// pasteboard change count. The slow parts (reading the Finder selection,
/// moving files) run off both.
/// Requires Accessibility, and Automation consent for Finder on first use.
final class FinderCutPaste: ObservableObject {
    static let shared = FinderCutPaste()

    struct MarkedItem: Identifiable, Equatable {
        let id = UUID()
        let url: URL
        let icon: NSImage
        var name: String { url.lastPathComponent }

        // NSImage isn't Equatable; identity + path is enough to diff the list.
        static func == (lhs: MarkedItem, rhs: MarkedItem) -> Bool {
            lhs.id == rhs.id && lhs.url == rhs.url
        }
    }

    struct MoveResult: Equatable {
        let moved: Int
        let failed: Int
    }

    /// Live state of a move that left its volume (a real copy, not a rename),
    /// so the HUD can show a progress bar for large transfers.
    /// `fraction` is nil when the batch's byte total is unknown (directories
    /// in the mix), which the HUD renders as an indeterminate bar.
    struct MoveProgress: Equatable {
        let completed: Int
        let total: Int
        let currentName: String
        let fraction: Double?
    }

    /// Files cut and waiting for their ⌘V.
    @Published private(set) var marked: [MarkedItem] = [] { didSet { noteCuts() } }
    /// What earlier pastes are still moving.
    @Published private(set) var moves = CutPasteMoves() { didSet { noteCuts() } }
    /// Set briefly after a paste so the HUD can confirm the move.
    @Published private(set) var lastResult: MoveResult?
    /// The files the feedback HUD shows: a new cut before those on their way.
    var shownItems: [MarkedItem] { marked.isEmpty ? moves.items : marked }
    /// Nil for instant moves, and while a new cut has the HUD.
    var moveProgress: MoveProgress? { marked.isEmpty ? moves.progress : nil }

    /// Files on their way, which a quit waits for.
    static let underWay = FileMovesUnderWay()
    /// How long. A bigger file is left where it was, with the part already
    /// copied at the other side.
    static let quitWait = ScreenRecorderService.videoQuitWait

    /// Pasteboard change count captured when the cut was made. A ⌘V only turns
    /// into a move while this still matches — if anything else wrote to the
    /// pasteboard since, ⌘V is left as a normal paste.
    private var markedChangeCount = 0

    // An active keyboard tap makes the window server wait for its callback
    // before delivering the key. Keep that callback on a user-interactive
    // run loop so unrelated typing never queues behind the app's main thread.
    private let tapLifecycleLock = NSLock()
    private var tap: CFMachPort?
    private var tapRunLoop: CFRunLoop?
    private var tapThread: Thread?
    private var shouldStopTapThread = false
    private var pendingTapRestart = false
    private var panel: NSPanel?
    private var resultDismiss: DispatchWorkItem?
    /// The last ⌘X, so that a slow answer about an earlier one is dropped.
    private var cutGeneration = 0
    private var cutPasteEnabled = false {
        didSet { tapLifecycleLock.withLock { tapCutsFiles = cutPasteEnabled } }
    }
    private var showHUD = true
    private var pasteImageAsFileEnabled = false {
        didSet {
            tapLifecycleLock.withLock {
                tapPastesImages = pasteImageAsFileEnabled
                // Cut may keep the same tap alive across an off/on cycle.
                if !pasteImageAsFileEnabled { pasteGeneration &+= 1 }
            }
        }
    }
    // What the tap thread needs to let a key go by itself, and the number of
    // the last key typed, which a paste handed back to Finder must still be.
    // Under `tapLifecycleLock`.
    private var tapCutsFiles = false
    private var tapHasCut = false
    private var tapPastesImages = false
    private var pasteGeneration = 0
    private var imagePasteInProgress = false
    private var appObserver: NSObjectProtocol?

    private static let finderBundleID = "com.apple.finder"
    private static let syntheticPasteMarker: Int64 = 0x52595249
    private static let maxRawImageBytes = 64 * 1024 * 1024

    private init() {
        SessionActivity.shared.onChange { [weak self] _ in self?.syncWithPreferences() }
    }

    var isRunning: Bool { tapLifecycleLock.withLock { tap != nil } }

    private var isFinderFrontmost: Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Self.finderBundleID
    }

    /// Applies the persisted preference; safe to call repeatedly.
    func syncWithPreferences() {
        let available = AppFeature.finderCutPaste.isAvailable
        cutPasteEnabled = available
            && UserDefaults.standard.bool(forKey: DefaultsKey.finderCutPasteEnabled)
        showHUD = UserDefaults.standard.object(forKey: DefaultsKey.finderCutPasteShowHUD) as? Bool ?? true
        pasteImageAsFileEnabled = available
            && UserDefaults.standard.bool(forKey: DefaultsKey.finderPasteImageAsFile)
        if SessionActivitySupport.tapShouldRun(featureWanted: cutPasteEnabled || pasteImageAsFileEnabled,
                                               accessibilityGranted: AXIsProcessTrusted(),
                                               sessionIsActive: SessionActivity.shared.isActive) {
            installTap()
        } else {
            removeTap()
        }
        if cutPasteEnabled {
            installAppObserver()
        } else {
            removeAppObserver()
            moves.giveUpPending()
            clearMarks()
        }
        refreshPanel()
    }

    /// Force-stops the tap regardless of the preference. Used before the app
    /// resets its own permissions, so a revoked Accessibility grant can never
    /// leave a live tap behind.
    func suspend() {
        removeTap()
        removeAppObserver()
        moves.giveUpPending()
        clearMarks()
    }

    private func installAppObserver() {
        guard appObserver == nil else { return }
        appObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleApplicationActivation()
        }
    }

    private func removeAppObserver() {
        if let observer = appObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            appObserver = nil
        }
    }

    private func handleApplicationActivation() {
        guard cutPasteEnabled else { return }
        refreshPanel()
    }

    /// A copy or a paste is this service's business while files wait or move.
    private func noteCuts() {
        let hasCut = !marked.isEmpty || !moves.isEmpty
        tapLifecycleLock.withLock { tapHasCut = hasCut }
    }

    // MARK: - Event tap

    private func installTap() {
        let thread = tapLifecycleLock.withLock { () -> Thread? in
            if tapThread != nil {
                if shouldStopTapThread { pendingTapRestart = true }
                return nil
            }
            shouldStopTapThread = false
            pendingTapRestart = false
            let thread = Thread { [weak self] in self?.runEventTap() }
            thread.name = "RyzenStatus File Shortcuts"
            thread.qualityOfService = .userInteractive
            tapThread = thread
            return thread
        }
        thread?.start()
    }

    private func removeTap() {
        let snapshot = tapLifecycleLock.withLock {
            () -> (runLoop: CFRunLoop?, tap: CFMachPort?, threadExists: Bool) in
            shouldStopTapThread = true
            pasteGeneration &+= 1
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
    }

    private func runEventTap() {
        autoreleasepool {
            let runLoop = CFRunLoopGetCurrent()
            tapLifecycleLock.withLock { tapRunLoop = runLoop }
            guard !tapLifecycleLock.withLock({ shouldStopTapThread }) else {
                if clearEventTapThread() { installTap() }
                return
            }

            let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
            guard let tap = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: { _, type, event, userInfo in
                    guard let userInfo else { return Unmanaged.passUnretained(event) }
                    let service = Unmanaged<FinderCutPaste>.fromOpaque(userInfo).takeUnretainedValue()
                    return service.route(type: type, event: event)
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

            if tapLifecycleLock.withLock({ shouldStopTapThread }) {
                CGEvent.tapEnable(tap: tap, enable: false)
            } else {
                CFRunLoopRun()
            }

            CGEvent.tapEnable(tap: tap, enable: false)
            CFRunLoopRemoveSource(runLoop, source, .commonModes)
            CFMachPortInvalidate(tap)
            if clearEventTapThread() { installTap() }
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

    /// Runs on the tap thread. Every key except plain Command-X/C/V returns
    /// after reading only the event itself, and those do too unless Finder is
    /// in front and there is something for this service to do. The rare one
    /// left is put to the main thread, where its UI and pasteboard state live.
    private func route(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            // removeTap() switches the tap off itself, and that is reported
            // here like a disable by the system. A stop under way has nothing
            // to recover: syncing would start the tap again under a suspend().
            let currentTap = tapLifecycleLock.withLock { shouldStopTapThread ? nil : tap }
            if SessionActivity.shared.isActive, AXIsProcessTrusted(), let currentTap {
                CGEvent.tapEnable(tap: currentTap, enable: true)
            } else if currentTap != nil {
                DispatchQueue.main.async { [weak self] in self?.syncWithPreferences() }
            }
            return Unmanaged.passUnretained(event)
        }
        guard type == .keyDown,
              event.getIntegerValueField(.eventSourceUserData) != Self.syntheticPasteMarker
        else { return Unmanaged.passUnretained(event) }

        // A later key can start a rename, go somewhere else or repeat the
        // paste before the pasteboard has answered for the first one.
        let interest = tapLifecycleLock.withLock { () -> (cutsFiles: Bool, hasCut: Bool, pastesImages: Bool) in
            pasteGeneration &+= 1
            return (tapCutsFiles, tapHasCut, tapPastesImages)
        }
        guard let command = FinderCutPasteKeySupport.command(
                  forKeyCode: event.getIntegerValueField(.keyboardEventKeycode), flags: event.flags),
              FinderCutPasteKeySupport.mayTake(command, cutsFiles: interest.cutsFiles, hasCut: interest.hasCut,
                                               pastesImages: interest.pastesImages),
              let finder = NSWorkspace.shared.frontmostApplication,
              finder.bundleIdentifier == Self.finderBundleID,
              // Accessibility gone (e.g. reset): the focus check below would
              // hang inside the tap and freeze the keyboard.
              AXIsProcessTrusted(),
              Self.focusIsOnFiles()
        else { return Unmanaged.passUnretained(event) }

        // The main thread gets a limited time to decide. A keystroke it does
        // not answer for goes on to Finder as typed, and what it would have
        // done is not done later either.
        let consumed = MainThreadGate.main.runDeciding { pending, commit in
            self.handle(command: command, finder: finder, pending: pending, commit: commit)
        }
        return consumed ? nil : Unmanaged.passUnretained(event)
    }

    /// Runs on the main thread, so reading `marked` and the pasteboard here is
    /// race-free. Nothing is done before `commit` accepts the verdict.
    private func handle(command: FinderCutPasteKeySupport.Command, finder: NSRunningApplication,
                        pending: () -> Bool, commit: (Bool) -> Bool) {
        guard pending() else { return }
        func confirm(consume: Bool) -> Bool {
            NSWorkspace.shared.frontmostApplication?.processIdentifier == finder.processIdentifier
                && SessionActivity.shared.isActive
                && tapLifecycleLock.withLock { tap != nil && !shouldStopTapThread }
                && commit(consume)
        }

        let count = NSPasteboard.general.changeCount
        let step = FinderCutPasteKeySupport.step(
            command, cutsFiles: cutPasteEnabled, hasCut: !marked.isEmpty,
            clipboardIsTheCut: count == markedChangeCount,
            clipboardIsMoving: moves.owns(clipboard: count),
            pastesImages: pasteImageAsFileEnabled && !imagePasteInProgress)
        switch step {
        case .leave:
            break
        case .ignore:
            _ = confirm(consume: true)
        case .cut:
            // Finder has no native cut for files, so swallowing ⌘X is safe.
            if confirm(consume: true) { cutAsync(clipboard: count) }
        case .move:
            if confirm(consume: true) { pasteAsync() }
        case .forgetCut:
            if confirm(consume: false) { clearMarks() }
        case .saveImage:
            guard confirm(consume: true) else { return }
            pasteImageAsync(finder: finder, expectedChangeCount: count)
            // Something else wrote to the pasteboard since the cut, if there
            // was one. The image reader has that new content's count by now.
            if !marked.isEmpty { clearMarks() }
        }
    }

    // MARK: - Paste image as file

    /// A paste with no picture in it, on its way back to Finder.
    private struct NormalPaste {
        let finder: NSRunningApplication
        let delivery: FinderPasteImageSupport.PasteDelivery
        /// The key press it stands for; any key typed since replaces it.
        let generation: Int
    }

    /// The event tap only queues the work. Pasteboard decoding, Finder IPC and
    /// disk writes stay off the main run loop; non-image content is handed
    /// back to Finder as the same standard paste shortcut.
    private func pasteImageAsync(finder: NSRunningApplication, expectedChangeCount: Int) {
        imagePasteInProgress = true
        let normalPaste = NormalPaste(finder: finder,
                                      delivery: .init(changeCount: expectedChangeCount),
                                      generation: tapLifecycleLock.withLock { pasteGeneration })
        GeneralPasteboardAccess.shared.async { [weak self] in
            let pasteboard = NSPasteboard.general
            let content = FinderPasteImageSupport.read(
                expectedChangeCount: expectedChangeCount,
                changeCount: { pasteboard.changeCount },
                types: { (pasteboard.types ?? []).map(\.rawValue) },
                data: { pasteboard.data(forType: NSPasteboard.PasteboardType($0)) })
            guard let content else {
                // Something else was copied meanwhile. That was not what the
                // key was pressed for, so nothing is pasted.
                DispatchQueue.main.async { self?.finishImagePaste() }
                return
            }
            guard case .image(let identifier, let bytes) = content else {
                DispatchQueue.main.async { self?.postNormalPaste(normalPaste) }
                return
            }
            guard let source = bytes,
                  source.count <= Self.maxRawImageBytes,
                  let bitmap = NSBitmapImageRep(data: source),
                  let png = identifier == NSPasteboard.PasteboardType.png.rawValue
                    ? source
                    : bitmap.representation(using: .png, properties: [:]),
                  png.count <= Self.maxRawImageBytes
            else {
                DispatchQueue.main.async { self?.finishImagePaste(failed: true) }
                return
            }

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let path = FinderBridge.insertionLocationPath() else {
                    DispatchQueue.main.async { self?.finishImagePaste(failed: true) }
                    return
                }
                let directory = URL(fileURLWithPath: path, isDirectory: true)
                let name = FinderPasteImageSupport.fileName(for: Date())
                let destination = Self.underWay.reserveDestination(for: name, in: directory)
                defer { Self.underWay.release(destination) }
                do {
                    try png.write(to: destination, options: .atomic)
                    DispatchQueue.main.async { self?.finishImagePaste() }
                } catch {
                    DispatchQueue.main.async { self?.finishImagePaste(failed: true) }
                }
            }
        }
    }

    private func finishImagePaste(failed: Bool = false) {
        imagePasteInProgress = false
        if failed { NSSound.beep() }
    }

    private func postNormalPaste(_ request: NormalPaste) {
        finishImagePaste()
        let pid = request.finder.processIdentifier
        // The key that is ⌘V on this layout: on Dvorak the QWERTY V key is ⌘K.
        let paste = CGKeyCode(FinderCutPasteKeySupport.keyCode(for: .paste))
        guard pid > 0, pasteImageAsFileEnabled,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let source = CGEventSource(stateID: .hidSystemState) else { return }
        source.userData = Self.syntheticPasteMarker
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: paste, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: paste, keyDown: false)
        else { return }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        // The pasteboard is read last. Only the clock and what this service
        // knows by itself follow that read.
        GeneralPasteboardAccess.shared.async { [weak self] in
            guard let self, request.finder.isActive, !request.finder.isTerminated,
                  let session = CGSessionCopyCurrentDictionary() as? [String: Any],
                  SessionActivitySupport.isOnConsole(session),
                  !KeepAwakeAutomationSupport.isScreenLocked(sessionDictionary: session),
                  FinderCutPasteKeySupport.keyCode(for: .paste) == Int64(paste),
                  request.delivery.accepts(changeCount: NSPasteboard.general.changeCount),
                  self.tapLifecycleLock.withLock({
                      self.tap != nil && !self.shouldStopTapThread && self.pasteGeneration == request.generation
                  }) else { return }
            // Straight to Finder and together, so neither another key nor a
            // busy main thread comes between them.
            keyDown.postToPid(pid)
            keyUp.postToPid(pid)
        }
    }

    /// The longest the focused element may take to say what it is.
    private static let tapAXTimeout: Float = 0.05

    /// Where Finder is asked about its focus. The first of the two questions
    /// has no limit of its own: it goes through the system-wide element, and a
    /// limit there would be the default for everything this process asks. So
    /// the key waits a moment for the answer and not for Finder, and neither
    /// does the main thread.
    private static let focusGate: MainThreadGate = {
        let queue = DispatchQueue(label: "RyzenStatus.Finder.focus", qos: .userInteractive)
        return MainThreadGate(schedule: { queue.async(execute: $0) },
                              limits: .init(start: 0.25, startAfterStall: 0.25, run: 0.25))
    }()

    /// False while a text field is being edited (e.g. renaming a file, or
    /// typing in Spotlight over Finder), so cut/copy/paste are left to the
    /// system, and while Finder does not answer.
    private static func focusIsOnFiles() -> Bool {
        guard case .completed(let editing) = focusGate.run({ isEditingText() }) else { return false }
        return !editing
    }

    private static func isEditingText() -> Bool {
        let system = AXUIElementCreateSystemWide()
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, "AXFocusedUIElement" as CFString, &focused) == .success,
              let focusedRef = focused,
              // Type-check before casting: an unexpected CF type must degrade
              // gracefully, never crash.
              CFGetTypeID(focusedRef) == AXUIElementGetTypeID() else { return false }
        let element = focusedRef as! AXUIElement
        // A slow Finder must not hold the answer for the process-wide default.
        AXUIElementSetMessagingTimeout(element, tapAXTimeout)
        var role: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, "AXRole" as CFString, &role) == .success,
              let role = role as? String else { return false }
        // Stable public AX role strings; literals dodge CFString/String import quirks.
        return ["AXTextField", "AXTextArea", "AXComboBox", "AXSecureTextField"].contains(role)
    }

    // MARK: - Cut

    /// `clipboard` is the pasteboard's change count when ⌘X was pressed.
    private func cutAsync(clipboard: Int) {
        cutGeneration += 1
        let generation = cutGeneration
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let urls = FinderBridge.selectionURLs()
            DispatchQueue.main.async {
                // Finder can take its time to answer. Something copied
                // meanwhile is newer than this cut and stays.
                guard let self, generation == self.cutGeneration,
                      NSPasteboard.general.changeCount == clipboard else { return }
                self.applyCut(urls)
            }
        }
    }

    private func applyCut(_ urls: [URL]) {
        guard !urls.isEmpty else { clearMarks(); return }
        marked = urls.map { MarkedItem(url: $0, icon: NSWorkspace.shared.icon(forFile: $0.path)) }
        // Also place the files on the pasteboard so a normal ⌘V elsewhere still
        // works as a copy, and so the move guard has a change count to anchor to.
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects(urls as [NSURL])
        markedChangeCount = pb.changeCount
        lastResult = nil
        refreshPanel()
    }

    // MARK: - Paste (move)

    private func pasteAsync() {
        cutGeneration += 1
        let clipboard = markedChangeCount
        let id = moves.add(marked, clipboard: clipboard)
        marked = []
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let destination = FinderBridge.insertionLocationPath()
            DispatchQueue.main.async {
                // Finder can take its time to say where. A cut that was given
                // up or replaced by another copy meanwhile no longer moves.
                guard let self else { return }
                guard let urls = self.moves.start(id, clipboard: NSPasteboard.general.changeCount) else {
                    self.refreshPanel()
                    return
                }
                guard let destination else {
                    self.finishPaste(id, .init(failed: urls.count))
                    return
                }
                self.move(urls, into: URL(fileURLWithPath: destination, isDirectory: true), id: id)
            }
        }
    }

    struct MovedFile: Equatable {
        let from: String
        let to: String
    }

    struct MoveTally: Equatable {
        var moved = 0
        var failed = 0
        /// Files the person kept back at Finder's password dialog.
        var stillCut: [URL] = []
        /// Where each file moved here went. Finder does not say where it put its own.
        var files: [MovedFile] = []
    }

    private func move(_ urls: [URL], into dir: URL, id: Int) {
        let underWay = Self.underWay
        underWay.begin()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let fm = FileManager.default
            let plan = Self.progressPlan(urls: urls, dir: dir)
            var tally = MoveTally()
            var refused: [URL] = []
            var finishedBytes: Int64 = 0
            for (index, src) in urls.enumerated() {
                if underWay.isStopping { break }
                if plan.showsProgress {
                    self?.publishProgress(id: id,
                                          completed: index, total: urls.count,
                                          name: src.lastPathComponent,
                                          fraction: CutPasteProgressSupport.fraction(
                                              finishedBytes: finishedBytes,
                                              currentBytes: 0,
                                              totalBytes: plan.totalBytes))
                }
                var poller: DispatchSourceTimer?
                let outcome = Self.move(src, into: dir, names: underWay, fm: fm) { dest in
                    guard plan.showsProgress, plan.totalBytes > 0 else { return }
                    poller = self?.makeBytePoller(destination: dest,
                                                  id: id,
                                                  completed: index, total: urls.count,
                                                  name: src.lastPathComponent,
                                                  finishedBytes: finishedBytes,
                                                  totalBytes: plan.totalBytes)
                }
                poller?.cancel()
                finishedBytes += plan.sizes[index] ?? 0
                switch outcome {
                case .moved(let dest):
                    tally.moved += 1
                    tally.files.append(.init(from: src.standardizedFileURL.path, to: dest.standardizedFileURL.path))
                case .failed: tally.failed += 1
                case .needsPrivileges:
                    refused.append(src)
                }
            }
            // From here on it is Finder that moves, and it goes on without us:
            // a quit does not wait for its password dialog.
            let asksFinder = !refused.isEmpty && !underWay.isStopping
            underWay.end()
            if asksFinder {
                let canceled = FinderBridge.move(refused, into: dir).canceled
                let result = CutPastePrivilegeSupport.reconcile(
                    refused, into: dir, canceled: canceled, fm: fm)
                tally.moved += result.moved
                tally.failed += result.failed
                tally.stillCut = result.stillCut
            }
            DispatchQueue.main.async { self?.finishPaste(id, tally) }
        }
    }

    /// Sizes up a batch before moving it. Progress only shows when at least
    /// one item leaves its volume — everything else is a rename and finishes
    /// before a bar could even appear. Byte totals only count regular files;
    /// a directory in the batch makes the total unknowable cheaply, so the
    /// bar falls back to indeterminate while the item counter keeps moving.
    private static func progressPlan(urls: [URL],
                                     dir: URL) -> (showsProgress: Bool, totalBytes: Int64, sizes: [Int64?]) {
        let destVolume = volumeIdentity(of: dir)
        var anyCross = false
        var allRegular = true
        var sizes: [Int64?] = []
        var total: Int64 = 0
        for src in urls {
            if CutPasteProgressSupport.isCrossVolume(source: volumeIdentity(of: src),
                                                     destination: destVolume) {
                anyCross = true
            }
            let values = try? src.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            if values?.isRegularFile == true, let size = values?.fileSize {
                sizes.append(Int64(size))
                total += Int64(size)
            } else {
                sizes.append(nil)
                allRegular = false
            }
        }
        return (anyCross, allRegular ? total : 0, sizes)
    }

    private static func volumeIdentity(of url: URL) -> NSObject? {
        (try? url.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject
    }

    /// Samples the growing destination file while `FileManager` copies it, so
    /// the bar advances within a single large file. Reading the size is one
    /// stat call and can never disturb the move itself.
    private func makeBytePoller(destination: URL,
                                id: Int,
                                completed: Int, total: Int,
                                name: String,
                                finishedBytes: Int64,
                                totalBytes: Int64) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + CutPasteProgressSupport.pollInterval,
                       repeating: CutPasteProgressSupport.pollInterval)
        timer.setEventHandler { [weak self] in
            let attributes = try? FileManager.default.attributesOfItem(atPath: destination.path)
            let current = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
            self?.publishProgress(id: id,
                                  completed: completed, total: total,
                                  name: name,
                                  fraction: CutPasteProgressSupport.fraction(
                                      finishedBytes: finishedBytes,
                                      currentBytes: current,
                                      totalBytes: totalBytes))
        }
        timer.resume()
        return timer
    }

    private func publishProgress(id: Int,
                                 completed: Int, total: Int,
                                 name: String,
                                 fraction: Double?) {
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.moves.report(MoveProgress(completed: completed, total: total,
                                                 currentName: name, fraction: fraction), for: id)
            else { return }
            self.refreshPanel()
        }
    }

    private func finishPaste(_ id: Int, _ tally: MoveTally) {
        // Asking for the shared history loads it, so only when it is in use.
        if !tally.files.isEmpty, AppFeature.clipboardHistory.isAvailable {
            ClipboardHistoryService.shared.noteMovedFiles(tally.files.map { ($0.from, $0.to) })
        }
        guard let move = moves.end(id) else { return }
        // Files kept back are cut again, unless another cut or copy came since.
        if !tally.stillCut.isEmpty, marked.isEmpty,
           NSPasteboard.general.changeCount == move.clipboard {
            marked = move.items.filter { tally.stillCut.contains($0.url) }
            markedChangeCount = move.clipboard
        }
        guard tally.moved > 0 || tally.failed > 0 else {
            refreshPanel()
            return
        }
        lastResult = CutPasteMoves.result(lastResult, moved: tally.moved, failed: tally.failed)
        refreshPanel()
        scheduleResultDismiss()
    }

    enum MoveOutcome: Equatable {
        /// Where the file is now.
        case moved(URL)
        case failed
        case needsPrivileges
    }

    /// `willCopy` fires with the final destination just before the actual
    /// move, and only when one happens (not for no-op moves into the same
    /// folder), so the caller can watch the destination grow.
    static func move(_ src: URL, into dir: URL, names: FileMovesUnderWay, fm: FileManager = .default,
                     willCopy: (URL) -> Void = { _ in }) -> MoveOutcome {
        // A no-op move (already in the destination) counts as success.
        if src.deletingLastPathComponent().standardizedFileURL.path == dir.standardizedFileURL.path {
            return .moved(src)
        }
        guard fm.fileExists(atPath: src.path) else { return .failed }
        let dest = names.reserveDestination(for: src.lastPathComponent, in: dir, fm: fm)
        defer { names.release(dest) }
        willCopy(dest)
        do {
            try CutPasteTransfer.move(src, to: dest, fm: fm)
            return .moved(dest)
        } catch {
            return CutPastePrivilegeSupport.needsPrivileges(error) ? .needsPrivileges : .failed
        }
    }

    // MARK: - Marks / panel

    func clearMarks() {
        guard !marked.isEmpty || lastResult != nil else { return }
        resetCutState(clearOwnedPasteboard: false)
    }

    func cancelPendingCut() {
        guard !marked.isEmpty || !moves.isEmpty || lastResult != nil else { return }
        resetCutState(clearOwnedPasteboard: true)
    }

    private func resetCutState(clearOwnedPasteboard: Bool) {
        resultDismiss?.cancel()
        resultDismiss = nil
        var shouldClearPasteboard = false
        if clearOwnedPasteboard {
            let count = NSPasteboard.general.changeCount
            shouldClearPasteboard = marked.isEmpty
                ? moves.all.contains { !$0.isUnderWay && $0.clipboard == count }
                : count == markedChangeCount
            if marked.isEmpty { moves.giveUpPending() }
        }
        cutGeneration += 1
        marked = []
        markedChangeCount = 0
        lastResult = nil
        if shouldClearPasteboard {
            NSPasteboard.general.clearContents()
        }
        refreshPanel()
    }

    private func scheduleResultDismiss() {
        resultDismiss?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.lastResult = nil
            self?.refreshPanel()
        }
        resultDismiss = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8, execute: work)
    }

    private func refreshPanel() {
        guard showHUD else {
            panel?.orderOut(nil)
            return
        }
        if shownItems.isEmpty, lastResult == nil, moveProgress == nil {
            panel?.orderOut(nil)
        } else if !isFinderFrontmost && lastResult == nil && moveProgress == nil {
            panel?.orderOut(nil)
        } else {
            showPanel()
        }
    }

    private func showPanel() {
        guard showHUD else {
            panel?.orderOut(nil)
            return
        }
        guard isFinderFrontmost || lastResult != nil || moveProgress != nil else {
            panel?.orderOut(nil)
            return
        }
        let panel = ensurePanel()
        let view = panel.contentViewController!.view
        view.layoutSubtreeIfNeeded()
        let size = view.fittingSize
        let screen = NSScreen.pointerVisibleFrame
        let frame = NSRect(x: screen.midX - size.width / 2,
                           y: screen.maxY - size.height - 14,
                           width: size.width, height: size.height)
        panel.setFrame(frame, display: true)
        panel.orderFrontRegardless()
    }

    private func ensurePanel() -> NSPanel {
        if let panel { return panel }
        let panel = OverlayPanel(contentRect: .zero,
                                 styleMask: [.borderless, .nonactivatingPanel],
                                 backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let host = NSHostingController(rootView: CutFeedbackView().environmentObject(self))
        host.sizingOptions = .preferredContentSize
        panel.contentViewController = host
        self.panel = panel
        return panel
    }
}

/// Reads the current Finder selection and the folder a paste would land in,
/// sending the Apple Events IN-PROCESS (see `AppleScriptRunner`) so the Finder
/// Automation consent is attributed to this app — stable across updates and
/// re-requested if it was lost — which is why the cut HUD had stopped appearing
/// for some users. Same Finder Automation permission as before; nothing new.
/// Callers run this off the main thread so a slow Finder never blocks the UI or
/// the event taps.
enum FinderBridge {
    private static let finderBundleID = "com.apple.finder"

    static func selectionURLs(requestPermission: Bool = true) -> [URL] {
        let allowed = requestPermission
            ? AppleScriptRunner.consentToAutomate(bundleID: finderBundleID)
            : Permissions.automationStatus(for: .finder) == .granted
        guard allowed else { return [] }
        let script = """
        tell application "Finder"
            set out to ""
            repeat with f in (get selection)
                set out to out & (POSIX path of (f as alias)) & linefeed
            end repeat
            return out
        end tell
        """
        let result = AppleScriptRunner.run(script)
        guard result.ok else { return [] }
        return result.output.split(whereSeparator: \.isNewline)
            .map { URL(fileURLWithPath: String($0)) }
    }

    static func move(_ urls: [URL], into dir: URL) -> (ok: Bool, canceled: Bool) {
        guard AppleScriptRunner.consentToAutomate(bundleID: finderBundleID) else {
            return (false, false)
        }
        let targets = urls
            .map { "set end of targets to (POSIX file \(AppleScriptRunner.literal($0.path)) as alias)" }
            .joined(separator: "\n")
        let script = """
        with timeout of 600 seconds
            tell application "Finder"
                set targets to {}
                \(targets)
                move targets to folder (POSIX file \(AppleScriptRunner.literal(dir.path)) as alias) without replacing
            end tell
        end timeout
        """
        let result = AppleScriptRunner.runDetailed(script)
        return (result.ok, result.errorNumber == -128)
    }

    static func insertionLocationPath(asking: Bool = true) -> String? {
        guard AppleScriptRunner.consentToAutomate(bundleID: finderBundleID, asking: asking) else { return nil }
        let script = """
        tell application "Finder"
            return POSIX path of (insertion location as alias)
        end tell
        """
        let result = AppleScriptRunner.run(script)
        guard result.ok else { return nil }
        let path = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : path
    }
}
