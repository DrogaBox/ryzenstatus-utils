// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import Darwin
import os

/// Lets one copy of the app run per user.
///
/// macOS only brings the running copy forward when the same bundle is opened
/// again. A second copy at another path (the one still on the disk image, or
/// in Downloads) starts beside the first, and then both write the same fans,
/// power limits, pointer settings and menu bar order. Each believes it is
/// alone, so they undo each other's writes.
///
/// The running copy holds a lock on a file for as long as its process lives.
/// The kernel gives it back on any exit, a crash included, so nothing has to
/// be cleaned up and a stale file never blocks a launch. A copy that finds
/// the lock taken shows the running one and leaves before it touches anything.
///
/// One case goes the other way: a new version put over the app while it runs.
/// The copy that runs is no longer the one on disk, so the new one asks it to
/// quit, as the in-app updater does, and starts once the lock is free.
enum SingleInstance {
    /// What the copy that holds the lock last wrote in the file.
    enum Holder: Equatable {
        /// `build` is nil when the copy is older than this field.
        case running(pid_t, build: String? = nil)
        /// On its way out: a relaunch may open the next copy before this one
        /// has finished giving fans, pointer and displays back.
        case quitting
        /// On its way out too, but closing a recording first. It takes longer.
        case saving

        var text: String {
            switch self {
            case .running(let pid, let build): return "running \(pid)" + (build.map { " " + $0 } ?? "")
            case .quitting: return "quitting"
            case .saving: return "saving"
            }
        }

        init?(text: String) {
            let words = text.split(whereSeparator: \.isWhitespace)
            if words == ["quitting"] {
                self = .quitting
            } else if words == ["saving"] {
                self = .saving
            } else if (2...3).contains(words.count), words[0] == "running", let pid = pid_t(words[1]), pid > 0 {
                self = .running(pid, build: words.count == 3 ? String(words[2]) : nil)
            } else {
                return nil
            }
        }
    }

    enum Decision: Equatable {
        case start
        /// Another copy runs: show it and leave.
        case handOver(pid_t)
    }

    enum Attempt: Equatable {
        case claimed
        case taken
        /// The file cannot be made or this volume has no locks. The app has
        /// to start anyway: a missing guard is better than a missing app.
        case unavailable
    }

    final class Lock {
        private let path: String
        private var descriptor: Int32 = -1

        init(path: String) { self.path = path }

        deinit { release() }

        func claim() -> Attempt {
            if descriptor >= 0 { return .claimed }
            // Close-on-exec: a child that outlives the app must not keep the
            // lock for it.
            let file = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard file >= 0 else { return .unavailable }
            guard flock(file, LOCK_EX | LOCK_NB) == 0 else {
                let reason = errno
                Darwin.close(file)
                return reason == EWOULDBLOCK ? .taken : .unavailable
            }
            descriptor = file
            return .claimed
        }

        /// Only the copy that holds the lock writes in the file.
        func write(_ holder: Holder) {
            guard descriptor >= 0 else { return }
            let bytes = Array(holder.text.utf8)
            ftruncate(descriptor, 0)
            _ = pwrite(descriptor, bytes, bytes.count, 0)
        }

        func holder() -> Holder? {
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
            return Holder(text: text)
        }

        func release() {
            guard descriptor >= 0 else { return }
            Darwin.close(descriptor)
            descriptor = -1
        }
    }

    /// How long a new copy waits for one that is quitting. Past it the app
    /// starts anyway: the person asked for it and the old copy is stuck. A
    /// copy asked to quit has as long to begin.
    static let quittingWait: TimeInterval = 15
    /// How long it has to finish once it began, and how long a copy that is
    /// closing a recording has: both are saved before the app goes.
    static let takeoverWait: TimeInterval = 60
    private static let pollInterval: TimeInterval = 0.1

    /// Waits only while the other copy is quitting, or has the lock and has
    /// not written who it is yet. A copy this one `replaces` is asked to quit,
    /// once, and nothing more: if it stays, this one leaves.
    static func decide(claim: () -> Attempt, holder: () -> Holder?,
                       replaces: (pid_t, String?) -> Bool = { _, _ in false },
                       askToQuit: (pid_t) -> Bool = { _ in false },
                       pause: (TimeInterval) -> Void) -> Decision {
        var waited: TimeInterval = 0
        var asked: pid_t?
        var wasSaving = false
        while true {
            guard claim() == .taken else { return .start }
            let other = holder()
            if case .running(let pid, let build)? = other, pid != asked {
                guard asked == nil, replaces(pid, build), askToQuit(pid) else { return .handOver(pid) }
                asked = pid
                waited = 0
            }
            // With the recording closed, the rest of the exit has its own time.
            if wasSaving, other == .quitting { waited = 0 }
            wasSaving = other == .saving
            let limit = other == .saving || (asked != nil && other == .quitting) ? takeoverWait : quittingWait
            guard waited < limit else { return asked.map(Decision.handOver) ?? .start }
            pause(pollInterval)
            waited += pollInterval
        }
    }

    /// Whether the copy at `path` is a new build put over the one that runs.
    /// Another path (the disk image, Downloads) never replaces anything, and
    /// neither does a copy that another one started to show the running one.
    static func replaces(runningPath: String?, runningBuild: String?, path: String, build: String,
                         launchedWith arguments: [String]) -> Bool {
        runningPath == path && runningBuild != build && !arguments.contains(shownArgument)
    }

    /// The cleanup children, the diagnostics and the backup commands are the
    /// same executable with an argument of theirs, and they run beside the
    /// app. An option nobody knows, a mistyped one, is a plain launch: it must
    /// not start a second app on the same fans.
    static func applies(to arguments: [String]) -> Bool {
        let options = Set(arguments.dropFirst())
        guard options.isDisjoint(with: commands) else { return false }
#if DEBUG
        if NotchPresentationProbe.isRequested(by: arguments) { return false }
#endif
        return true
    }

    static let commands = Set(DiagnosticCommand.allCases.map(\.rawValue)
        + [SettingsBackupSupport.exportFlag, SettingsBackupSupport.importFlag,
           SuperKeyMappingGuard.cleanupArgument, MouseAccelerationGuard.cleanupArgument,
           Uninstaller.argument, HiddenSettingsCommand.argument])

    // MARK: - The app's own lock

    /// Written on the main thread only: at launch, before the app exists, and
    /// when it quits.
    nonisolated(unsafe) private static var lock: Lock?
    nonisolated(unsafe) private static var lateClaim: Timer?

    /// First thing a plain launch does. Returns only when this copy may run.
    static func claimOrExit(arguments: [String] = CommandLine.arguments) {
        guard applies(to: arguments), let folder = PrivateFileStore.containerURL,
              PrivateFileStore.createDirectory(at: folder) else { return }
        let lock = Lock(path: folder.appendingPathComponent("instance.lock").path)
        let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "ryzenstatus", category: "launch")
        let decision = decide(
            claim: lock.claim, holder: lock.holder,
            replaces: { pid, runningBuild in
                replaces(runningPath: bundlePath(of: pid), runningBuild: runningBuild,
                         path: ownPath, build: build, launchedWith: arguments)
            },
            askToQuit: { pid in
                log.notice("another build runs from this path (pid \(pid)): asking it to quit")
                // The same quit as the menu's: fans, pointer and displays are
                // given back and a recording is saved. Never a forced one.
                return NSRunningApplication(processIdentifier: pid)?.terminate() ?? false
            },
            pause: { Thread.sleep(forTimeInterval: $0) })
        switch decision {
        case .start:
            self.lock = lock
            if !settle(lock) { settleLater() }
        case .handOver(let pid):
            log.notice("another copy runs (pid \(pid)): showing it and leaving")
            show(pid, launchedWith: arguments)
            exit(0)
        }
    }

    /// Writes this copy in the file. False while another copy still has the
    /// lock: one that never finished quitting within `quittingWait`.
    static func settle(_ lock: Lock) -> Bool {
        guard lock.claim() != .taken else { return false }
        lock.write(.running(getpid(), build: build))
        return true
    }

    /// Started beside an old copy that is stuck while quitting: until that one
    /// is gone this one has no lock, and past it a third copy would find
    /// nobody. Takes the lock when it comes free.
    private static func settleLater() {
        let timer = Timer(timeInterval: 5, repeats: true) { timer in
            if lock.map(settle) ?? true { timer.invalidate() }
        }
        RunLoop.main.add(timer, forMode: .common)
        lateClaim = timer
    }

    /// From here on a new copy waits for this one instead of leaving, and
    /// longer while this one is `saving` a recording.
    static func noteQuitting(saving: Bool = false) {
        lateClaim?.invalidate()
        lock?.write(saving ? .saving : .quitting)
    }

    // MARK: - Which copy this is

    /// The version and the code of this process, in one word: two builds of
    /// one version differ in the second, two versions of the same code in the
    /// first. Read from memory, so a bundle replaced later does not change it.
    static let build: String = {
        let info = Bundle.main.infoDictionary
        let words = [info?["CFBundleShortVersionString"] as? String, info?["CFBundleVersion"] as? String,
                     executableUUID()?.uuidString]
        return words.map { ($0 ?? "?").filter { !$0.isWhitespace } }.joined(separator: "/")
    }()

    /// The identifier the linker gave this executable, from its header.
    static func executableUUID() -> UUID? {
        let start = UnsafeRawPointer(#dsohandle)
        var command = start + MemoryLayout<mach_header_64>.size
        for _ in 0..<start.load(as: mach_header_64.self).ncmds {
            let header = command.load(as: load_command.self)
            if header.cmd == UInt32(LC_UUID) { return UUID(uuid: command.load(as: uuid_command.self).uuid) }
            command += Int(header.cmdsize)
        }
        return nil
    }

    private static var ownPath: String { Bundle.main.bundleURL.resolvingSymlinksInPath().path }

    /// The path a copy was opened from, even if another bundle is there now.
    private static func bundlePath(of pid: pid_t) -> String? {
        NSRunningApplication(processIdentifier: pid)?.bundleURL?.resolvingSymlinksInPath().path
    }

    // MARK: - Showing the copy that runs

    /// Marks a launch that comes from `show`. macOS drops it when it finds the
    /// running copy, and passes it when it starts another one instead: that
    /// happens when the app was replaced on disk while it ran, because the
    /// bundle at that path is no longer the one that runs. Without the mark
    /// that copy would open the same path, and the next one too, twice a
    /// second without end.
    static let shownArgument = "-shownByAnotherCopy"
    static let showCommand = "sleep 0.3; exec /usr/bin/open \"$1\" --args \(shownArgument) YES"

    /// Whether opening the running copy's bundle can reach it. Not from the
    /// same path: macOS just started this copy instead of finding that one.
    static func opensBundle(runningPath: String, path: String, launchedWith arguments: [String]) -> Bool {
        runningPath != path && !arguments.contains(shownArgument)
    }

    /// Opening the bundle that runs is what a person does to get its panel
    /// back. After this process is gone, so that macOS finds only that one.
    private static func show(_ pid: pid_t, launchedWith arguments: [String]) {
        guard let path = bundlePath(of: pid),
              opensBundle(runningPath: path, path: ownPath, launchedWith: arguments) else {
            DistributedNotificationCenter.default().postNotificationName(
                showRequest, object: String(pid), userInfo: nil, deliverImmediately: true)
            return
        }
        _ = try? DetachedProcess.spawn("/bin/sh", ["-c", showCommand, "ryzenstatus-show", path])
    }

    /// Asks the running copy itself, where opening its bundle cannot. The
    /// event macOS sends for that would need the person's permission here.
    private static let showRequest = Notification.Name(
        (Bundle.main.bundleIdentifier ?? "ryzenstatus") + ".showRunningCopy")

    /// Calls `show` when a copy that leaves asks this one to come forward.
    static func onShowRequest(_ show: @escaping @MainActor () -> Void) {
        DistributedNotificationCenter.default().addObserver(
            forName: showRequest, object: String(getpid()), queue: .main) { _ in
            MainActor.assumeIsolated { show() }
        }
    }
}
