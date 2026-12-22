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
enum SingleInstance {
    /// What the copy that holds the lock last wrote in the file.
    enum Holder: Equatable {
        case running(pid_t)
        /// On its way out: a relaunch may open the next copy before this one
        /// has finished giving fans, pointer and displays back.
        case quitting

        var text: String {
            switch self {
            case .running(let pid): return "running \(pid)"
            case .quitting: return "quitting"
            }
        }

        init?(text: String) {
            let words = text.split(whereSeparator: \.isWhitespace)
            if words == ["quitting"] {
                self = .quitting
            } else if words.count == 2, words[0] == "running", let pid = pid_t(words[1]), pid > 0 {
                self = .running(pid)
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
    /// starts anyway: the person asked for it and the old copy is stuck.
    static let quittingWait: TimeInterval = 15
    private static let pollInterval: TimeInterval = 0.1

    /// Waits only while the other copy is quitting, or has the lock and has
    /// not written who it is yet.
    static func decide(claim: () -> Attempt, holder: () -> Holder?,
                       pause: (TimeInterval) -> Void) -> Decision {
        var waited: TimeInterval = 0
        while true {
            guard claim() == .taken else { return .start }
            if case .running(let pid)? = holder() { return .handOver(pid) }
            guard waited < quittingWait else { return .start }
            pause(pollInterval)
            waited += pollInterval
        }
    }

    /// The cleanup children, the diagnostics and the backup commands are the
    /// same executable with a `--` argument, and they run beside the app.
    static func applies(to arguments: [String]) -> Bool {
        !arguments.dropFirst().contains { $0.hasPrefix("--") }
    }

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
        switch decide(claim: lock.claim, holder: lock.holder, pause: { Thread.sleep(forTimeInterval: $0) }) {
        case .start:
            self.lock = lock
            if !settle(lock) { settleLater() }
        case .handOver(let pid):
            Logger(subsystem: Bundle.main.bundleIdentifier ?? "ryzenstatus", category: "launch")
                .notice("another copy runs (pid \(pid)): showing it and leaving")
            if shows(launchedWith: arguments) { show(pid) }
            exit(0)
        }
    }

    /// Writes this copy in the file. False while another copy still has the
    /// lock: one that never finished quitting within `quittingWait`.
    static func settle(_ lock: Lock) -> Bool {
        guard lock.claim() != .taken else { return false }
        lock.write(.running(getpid()))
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

    /// From here on a new copy waits for this one instead of leaving.
    static func noteQuitting() {
        lateClaim?.invalidate()
        lock?.write(.quitting)
    }

    /// Marks a launch that comes from `show`. macOS drops it when it finds the
    /// running copy, and passes it when it starts another one instead: that
    /// happens when the app was replaced on disk while it ran (a new version
    /// dragged over it), because the bundle at that path is no longer the one
    /// that runs. Without the mark that copy would show the running one the
    /// same way, and the next one too, twice a second without end.
    static let shownArgument = "-shownByAnotherCopy"
    static let showCommand = "sleep 0.3; exec /usr/bin/open \"$1\" --args \(shownArgument) YES"

    static func shows(launchedWith arguments: [String]) -> Bool {
        !arguments.contains(shownArgument)
    }

    /// Opening the bundle that runs is what a person does to get its panel
    /// back. After this process is gone, so that macOS finds only that one.
    private static func show(_ pid: pid_t) {
        guard let path = NSRunningApplication(processIdentifier: pid)?.bundleURL?.path else { return }
        _ = try? DetachedProcess.spawn("/bin/sh", ["-c", showCommand, "ryzenstatus-show", path])
    }
}
