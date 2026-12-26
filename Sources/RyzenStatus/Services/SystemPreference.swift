// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import Darwin
import Foundation

/// One key of another program's preferences, in the place System Settings and
/// `defaults` use: this user, any host.
enum SystemPreference {
    enum Reading {
        /// Synchronization failed, so what is stored is not known.
        case unreadable
        /// Fixed by a management profile, with what the profile says.
        case managed(Any?)
        /// What this user has; nil without the key.
        case value(Any?)
    }

    static func read(_ key: String, in domain: String) -> Reading {
        let key = key as CFString, domain = domain as CFString
        guard CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        else { return .unreadable }
        if CFPreferencesAppValueIsForced(key, domain) { return .managed(CFPreferencesCopyAppValue(key, domain)) }
        return .value(CFPreferencesCopyValue(key, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost))
    }

    /// Writes a property list value with the type it has; nil removes the key.
    /// A false answer does not mean that nothing changed, and on a full disk
    /// the answer is true with nothing written: only reading it back tells.
    static func write(_ value: Any?, for key: String, in domain: String) -> Bool {
        let domain = domain as CFString
        CFPreferencesSetValue(key as CFString, value.map { $0 as AnyObject },
                              domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        return CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }

    /// `write`, and then asks another process what is stored. When the file
    /// cannot be written, because the person or a tool locked it, this process
    /// goes on reading what it wrote and only the others know better. It then
    /// goes back to reading what they do.
    static func writeConfirmed(_ value: Any?, for key: String, in domain: String) -> Bool {
        guard write(value, for: key, in: domain), let stored = storedForOthers(in: domain) else { return false }
        if HiddenSettingsSupport.isExactly(stored[key], value) { return true }
        _ = write(stored[key], for: key, in: domain)
        return false
    }

    private static func storedForOthers(in domain: String) -> [String: Any]? {
        let result = Shell.run("/usr/bin/defaults", ["export", domain, "-"], maxOutputBytes: 64 * 1024 * 1024)
        guard result.status == 0 else { return nil }
        return (try? PropertyListSerialization.propertyList(from: Data(result.output.utf8), format: nil))
            as? [String: Any]
    }
}

/// The system programs that read their preferences only when they start. The
/// raw value is the bundle identifier, which is their preference domain too.
enum SystemUIProcess: String, CaseIterable {
    case dock = "com.apple.dock"
    case finder = "com.apple.finder"

    /// The running process, nil when none runs. A restart replaces it.
    var processIdentifier: pid_t? { running?.processIdentifier }

    private var running: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: rawValue).first
    }

    /// Never called on the main thread except while the app quits: the Finder
    /// gets a few seconds to leave.
    func restart() -> Bool {
        switch self {
        // A terminated Dock counts as an unexpected exit, so the system
        // starts it again at once; a clean quit would leave it closed.
        case .dock: return Shell.run("/usr/bin/killall", ["Dock"]).status == 0
        case .finder: return FinderRestart.live.run()
        }
    }
}

/// The Finder copies files itself, so it is asked to quit and never killed: a
/// busy one refuses, and what it was copying is not cut short. macOS leaves a
/// Finder that quit closed, without the desktop icons, so a small process that
/// outlives the app waits for it to leave and opens it. It starts before the
/// Finder is asked: neither one that leaves late, after a question of its own,
/// nor an app that closes in the middle keeps it closed.
struct FinderRestart {
    var processID: () -> pid_t?
    var askToQuit: () -> Bool
    var isRunning: (pid_t) -> Bool
    /// Starts what opens the Finder once this process is gone, or now without
    /// one, and returns what calls it off. Nil when it could not start.
    var reopen: (pid_t?) -> (() -> Void)?
    var pause: (TimeInterval) -> Void

    /// How long it is waited for here, in seconds.
    static let limit = 5
    /// How long a request may take to be heeded, with the Finder busy or
    /// waiting for an answer. Past that, closing it is somebody else's doing.
    static let lateLimit = 600

    /// True when the Finder left, or was not there. It comes back by itself.
    func run() -> Bool {
        let running = processID()
        guard let callOff = reopen(running) else { return false }
        guard let running else { return true }
        // One that left on its own meanwhile cannot be asked either.
        guard askToQuit() || !isRunning(running) else {
            callOff()
            return false
        }
        for _ in 0..<(Self.limit * 10) {
            if !isRunning(running) { return true }
            pause(0.1)
        }
        return false
    }

    static let live = FinderRestart(
        processID: { SystemUIProcess.finder.processIdentifier },
        askToQuit: { finder?.terminate() ?? true },
        isRunning: { kill($0, 0) == 0 },
        reopen: { pid in
            // Only the last request counts.
            if let waiting, waiting.isRunning { waiting.terminate() }
            waiting = reopener(after: pid, for: lateLimit, name: "Finder",
                               command: ["/usr/bin/open", "-g", "/System/Library/CoreServices/Finder.app"])
            return waiting.map { process in { process.terminate() } }
        },
        pause: { Thread.sleep(forTimeInterval: $0) }
    )

    private static var finder: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: SystemUIProcess.finder.rawValue).first
    }

    /// Touched only while a restart runs, and those never overlap.
    private static var waiting: Process?

    /// Waits about `seconds` for `pid` to end and then runs `command`, unless
    /// macOS already started another `name`: opening one that runs would open
    /// a window. One that takes long may be leaving because the session ends,
    /// which ends this too, so it is not opened at once.
    static func reopener(after pid: pid_t?, for seconds: Int, name: String, command: [String]) -> Process? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", """
            trap '' HUP INT
            old=$1 limit=$2 name=$3 waited=0
            shift 3
            while [ -n "$old" ] && kill -0 "$old" 2>/dev/null; do
                [ "$waited" -lt "$limit" ] || exit 0
                waited=$((waited + 1))
                if [ "$waited" -le 25 ]; then /bin/sleep 0.2; else /bin/sleep 1; fi
            done
            [ "$waited" -le 25 ] || /bin/sleep 2
            for try in 1 2 3 4 5; do
                running=$(/usr/bin/pgrep -x -U "$(/usr/bin/id -u)" "$name")
                [ -z "$running" ] || [ "$running" = "$old" ] || exit 0
                "$@"
                /bin/sleep 1
            done
            """, "sh", pid.map(String.init) ?? "", String(seconds), name] + command
        // `open` hands its environment on, and the Finder is not to run with
        // the one of this app.
        process.environment = [:]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        return process
    }
}
