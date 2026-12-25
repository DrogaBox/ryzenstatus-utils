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

    func restart() -> Bool {
        switch self {
        // A terminated Dock counts as an unexpected exit, so the system
        // starts it again at once; a clean quit would leave it closed.
        case .dock: return Shell.run("/usr/bin/killall", ["Dock"]).status == 0
        case .finder: return Self.restartFinder()
        }
    }

    /// The Finder copies files itself, so it is asked to quit and never
    /// killed: a busy one refuses, and what it was copying is not cut short.
    /// One that quit stays closed, so it is opened again, in the background.
    /// Blocks for a few seconds at most; never called on the main thread
    /// except while the app quits.
    private static func restartFinder() -> Bool {
        if let running = SystemUIProcess.finder.running {
            let pid = running.processIdentifier
            guard running.terminate() else { return false }
            let limit = ProcessInfo.processInfo.systemUptime + 5
            while kill(pid, 0) == 0 {
                guard ProcessInfo.processInfo.systemUptime < limit else { return false }
                usleep(100_000)
            }
        }
        // Launch Services may still list the one that just left.
        for _ in 0..<3 {
            if Shell.run("/usr/bin/open", ["-g", "/System/Library/CoreServices/Finder.app"]).status == 0 { return true }
            usleep(300_000)
        }
        return false
    }
}
