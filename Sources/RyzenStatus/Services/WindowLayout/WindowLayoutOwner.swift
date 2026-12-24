// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// Whose window a window is, for moving and resizing it. Some apps, Steam
/// among them, show their main window from a helper process with no Dock icon.
/// The helper is the one that answers for the window; the app is the one the
/// person switched to.
enum WindowLayoutOwner {
    /// The app a process shows windows for, or nil when none of its windows
    /// are a person's to arrange.
    static func app(of pid: pid_t, policy: NSApplication.ActivationPolicy,
                    regularOwner: (pid_t) -> pid_t? = { ResponsibleProcess.regularAppOwnerPid(of: $0) }) -> pid_t? {
        switch policy {
        case .regular: return pid
        case .accessory: return regularOwner(pid)
        default: return nil
        }
    }

    static func app(of process: NSRunningApplication) -> pid_t? {
        app(of: process.processIdentifier, policy: process.activationPolicy)
    }

    /// The helpers with a window on screen, by the app they work for, front
    /// window first.
    static func helpers(in windows: [[String: Any]],
                        policy: (pid_t) -> NSApplication.ActivationPolicy? = {
                            NSRunningApplication(processIdentifier: $0)?.activationPolicy
                        },
                        regularOwner: (pid_t) -> pid_t? = {
                            ResponsibleProcess.regularAppOwnerPid(of: $0)
                        }) -> [pid_t: [pid_t]] {
        var result: [pid_t: [pid_t]] = [:]
        var seen = Set<pid_t>()
        for window in windows {
            guard (window[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let pid = (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  seen.insert(pid).inserted,
                  policy(pid) == .accessory,
                  let owner = app(of: pid, policy: .accessory, regularOwner: regularOwner) else { continue }
            result[owner, default: []].append(pid)
        }
        return result
    }
}
