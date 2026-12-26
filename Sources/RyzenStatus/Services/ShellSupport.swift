// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import CoreServices
import Darwin

enum Shell {
    /// A command that stops answering must not keep a thread forever. Ten
    /// seconds: callers here (`ps`, `nettop`, `pmset`) were tuned against
    /// that bound and pass no timeout of their own.
    static let defaultTimeout: TimeInterval = 10

    @discardableResult
    static func run(_ path: String,
                    _ args: [String],
                    timeout: TimeInterval = defaultTimeout,
                    maxOutputBytes: Int = 4 * 1024 * 1024)
        -> (status: Int32, output: String) {
        let result = BoundedProcessRunner.run(path, args,
                                              timeout: timeout,
                                              maxOutputBytes: maxOutputBytes,
                                              environment: parsingEnvironment)
        return (result.status, String(decoding: result.output, as: UTF8.self))
    }

    /// The app's environment in the C locale. Every caller parses what the
    /// tool prints, and under a Spanish or German locale `ps` writes "98,7"
    /// for 98.7, which reads as zero: every process at 0% in pid order.
    static var parsingEnvironment: [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment["LC_ALL"] = "C"
        return environment
    }
}

/// Runs a command with administrator privileges (system password prompt).
enum AdminShell {
    // RyzenStatus is a menu-bar agent (LSUIElement), so it is rarely the active
    // app. SecurityAgent attaches its password dialog to the requesting process;
    // when that process is an inactive agent the dialog can open behind the
    // frontmost app and read as "no prompt appeared". Bringing the app forward
    // first — exactly what onboarding and the Dock Preview intro already do for
    // their own windows — makes the dialog surface in focus.
    //
    // `prompting` serializes the request: a second one while a dialog is already
    // up returns false instead of stacking another SecurityAgent dialog (what a
    // frustrated retry used to do, and what was linked to the instability in
    // issue #63). Every caller already treats false as "permission not granted".
    private static let promptLock = NSLock()
    private static var prompting = false

    private enum RequestOrigin {
        case systemScript
        case signedApp
    }

    static func runSync(_ command: String, prompt: String) -> Bool {
        runSync(command, prompt: prompt, origin: .systemScript)
    }

    private static func runSync(_ command: String, prompt: String, origin: RequestOrigin) -> Bool {
        promptLock.lock()
        if prompting {
            promptLock.unlock()
            return false
        }
        prompting = true
        promptLock.unlock()
        defer {
            promptLock.lock()
            prompting = false
            promptLock.unlock()
        }

        bringAppToFront()
        let source = appleScriptSource(command: command, prompt: prompt)
        switch origin {
        case .systemScript:
            // A person typing a password is not a stuck command. Keep the
            // established bound without rushing a prompt that is being read.
            return Shell.run("/usr/bin/osascript", ["-e", source], timeout: 600).status == 0
        case .signedApp:
            // NSAppleScript is main-thread-only. The updater's elevated shell
            // detaches immediately after approval, so this wait covers only the
            // system authorization interaction.
            return DispatchQueue.main.sync {
                AppleScriptRunner.run(source).ok
            }
        }
    }

    static func run(_ command: String, prompt: String, completion: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            completion(runSync(command, prompt: prompt))
        }
    }

    /// Runs the administrator request inside this signed process so system
    /// policy can identify the app that initiated it. Reserved for the updater;
    /// other administrative tools retain their bounded subprocess behavior.
    static func runInProcess(_ command: String, prompt: String, completion: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            completion(runSync(command, prompt: prompt, origin: .signedApp))
        }
    }

    /// Brings the app forward so the administrator dialog opens in focus. Safe
    /// from any thread: hops to the main thread when it is not already on it.
    private static func bringAppToFront() {
        if Thread.isMainThread {
            NSApp.activate(ignoringOtherApps: true)
        } else {
            DispatchQueue.main.sync {
                NSApp.activate(ignoringOtherApps: true)
            }
        }
        Thread.sleep(forTimeInterval: 0.12)
    }

    static func appleScriptSource(command: String, prompt: String) -> String {
        "do shell script \(appleScriptString(command)) with administrator privileges with prompt \(appleScriptString(prompt))"
    }

    private static func appleScriptString(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
}

/// NOPASSWD rule restricted to `pmset disablesleep 0/1`, so closed-lid mode can
/// toggle without asking for the administrator password every time.
/// The password is asked once, when installing (or removing) the rule.
enum Sudoers {
    static let rulePath = "/etc/sudoers.d/ryzenstatus-clamshell"
    // Rule files written under earlier names; removed whenever the rule is
    // (re)installed or removed, so the closed-lid permission migrates without an
    // extra password prompt.
    // The current rule path must NOT appear here — the duplicate
    // made ruleFilesPresent()/rm list the same file twice.
    private static let legacyRulePaths = [
        "/etc/sudoers.d/ryzenstatus-utils-clamshell",
    ]

    /// Serializes native writes and read/reapply probes. Authorization runs
    /// separately with probes suspended, so a probe cannot resurrect a stale
    /// "1" after a restore cleared it and leave lid sleep off without a marker.
    private static let sleepStateQueue = DispatchQueue(label: "com.ryzenstatus.utils.pmset-state")
    // Authorization runs outside this queue so quitting never waits for a
    // password prompt. Probes must not reapply a stale state during that off.
    private static var sleepStateProbeSuspensions = 0

    /// Proves the passwordless path by running it: re-applying the current
    /// SleepDisabled state through `sudo -n` changes nothing on the system and
    /// exercises the exact call the feature makes. Listing checks (`sudo -l`)
    /// reported the rule as ready on Macs where the real call still asked for
    /// a password, which put every toggle behind a prompt.
    static func isConfigured() -> Bool { status().configured }

    /// The same check with the state it read on the way: whether the Mac's
    /// sleep is switched off right now, nil when `pmset` did not answer.
    static func status() -> (configured: Bool, sleepDisabled: Bool?) {
        sleepStateQueue.sync {
            guard sleepStateProbeSuspensions == 0 else { return (false, nil) }
            let report = Shell.run("/usr/bin/pmset", ["-g"])
            guard report.status == 0 else { return (false, nil) }
            let disabled = SudoersSupport.sleepDisabled(inPmsetOutput: report.output)
            return (pmsetDisableSleepOnQueue(disabled), disabled)
        }
    }

    /// Whether any rule file (current or legacy name) is visible on disk.
    /// Uninstall offers the removal prompt from this instead of `isConfigured`,
    /// so a rule that stopped working still gets cleaned up.
    static var ruleFilesPresent: Bool {
        ([rulePath] + legacyRulePaths).contains { FileManager.default.fileExists(atPath: $0) }
    }

    static func install(completion: @escaping (Bool) -> Void) {
        // Granted by uid, not username: a short name is free-form text on
        // SSO-enrolled Macs (name@company.com) and the old validation rejected
        // it before the password prompt could even appear.
        let rule = SudoersSupport.clamshellRule(uid: getuid())
        // Clear any earlier-named rule first, then write and validate the new one
        // (a failed check rolls back). Same password prompt either way.
        let command = SudoersSupport.installCommand(rule: rule, rulePath: rulePath, legacyPaths: legacyRulePaths)
        AdminShell.run(command, prompt: L10n.shared.s.adminPromptSudoersInstall) { ok in
            completion(ok && isConfigured())
        }
    }

    static func remove(completion: @escaping (Bool) -> Void) {
        // Also removes the rules left behind by earlier app names.
        let all = ([rulePath] + legacyRulePaths).joined(separator: " ")
        AdminShell.run("rm -f \(all)",
                       prompt: L10n.shared.s.adminPromptSudoersRemove) { ok in
            completion(ok)
        }
    }

    /// Toggles sleep through the password-free path. Fails silently
    /// (returns false) when the rule is not installed.
    @discardableResult
    static func pmsetDisableSleep(_ on: Bool) -> Bool {
        sleepStateQueue.sync { pmsetDisableSleepOnQueue(on) }
    }

    /// Queues asynchronous writes directly in request order. Completions
    /// must not wait for the main thread or for administrator authorization.
    static func pmsetDisableSleep(_ on: Bool, completion: @escaping (Bool) -> Void) {
        sleepStateQueue.async {
            completion(pmsetDisableSleepOnQueue(on))
        }
    }

    /// Completes earlier probes before authorization can restore sleep and
    /// suspends later probes until it finishes. The queue remains free for a
    /// silent restore during quit; the main-thread guard cancels stale prompts.
    static func restoreSleepWithAuthorization(prompt: String,
                                              shouldProceed: @escaping () -> Bool,
                                              completion: @escaping (Bool) -> Void) {
        sleepStateQueue.async {
            sleepStateProbeSuspensions += 1
            let finish: (Bool) -> Void = { ok in
                sleepStateQueue.async {
                    sleepStateProbeSuspensions -= 1
                    completion(ok)
                }
            }
            // A failed enable may never have set the override. Once probes
            // are suspended, a confirmed off needs no further authorization.
            let report = Shell.run("/usr/bin/pmset", ["-g"])
            if report.status == 0, !SudoersSupport.sleepDisabled(inPmsetOutput: report.output) {
                finish(true)
                return
            }
            DispatchQueue.main.async {
                guard shouldProceed() else {
                    finish(false)
                    return
                }
                AdminShell.run("pmset disablesleep 0", prompt: prompt, completion: finish)
            }
        }
    }

    private static func pmsetDisableSleepOnQueue(_ on: Bool) -> Bool {
        Shell.run("/usr/bin/sudo", ["-n", "/usr/bin/pmset", "disablesleep", on ? "1" : "0"]).status == 0
    }
}

/// Sends Apple Events to another app IN-PROCESS (via NSAppleScript) instead of
/// spawning `osascript`. The Automation consent is then attributed to THIS app —
/// so it stays granted across updates, is re-requested if it was lost, and the
/// first-run consent prompt is never killed by a watchdog. It is the same
/// per-target Automation permission the features already required; nothing new is
/// requested. Call these OFF the main thread, so a slow target never blocks the
/// UI or the event taps (the calls block their thread until the target replies).
enum AppleScriptRunner {
    /// NSAppleScript may not run on two threads at once: every script of the
    /// app runs on this queue, one after another.
    private static let queue: DispatchQueue = {
        let queue = DispatchQueue(label: "com.ryzenstatus.utils.applescript", qos: .userInitiated)
        queue.setSpecific(key: onQueue, value: ())
        return queue
    }()
    private static let onQueue = DispatchSpecificKey<Void>()

    /// Runs `script` on the shared queue and waits for its answer. A failed
    /// script answers an empty descriptor, with the reason in `error`.
    @discardableResult
    static func execute(_ script: NSAppleScript, error: inout NSDictionary?) -> NSAppleEventDescriptor {
        // executeAndReturnError returns nil on failure, and its header has no
        // nullability: keep the result optional so it is never force-unwrapped.
        if DispatchQueue.getSpecific(key: onQueue) != nil {
            let result: NSAppleEventDescriptor? = script.executeAndReturnError(&error)
            return result ?? NSAppleEventDescriptor()
        }
        var failure: NSDictionary?
        let result = queue.sync { () -> NSAppleEventDescriptor? in script.executeAndReturnError(&failure) }
        error = failure
        return result ?? NSAppleEventDescriptor()
    }

    /// True when this app may script `bundleID`. Undetermined → shows the system
    /// prompt (attributed to this app); granted → returns at once; denied →
    /// false without nagging.
    @discardableResult
    static func consentToAutomate(bundleID: String, asking: Bool = true) -> Bool {
        var target = AEAddressDesc()
        let created = bundleID.withCString { ptr in
            AECreateDesc(typeApplicationBundleID, ptr, bundleID.utf8.count, &target)
        }
        guard created == noErr else { return false }
        defer { AEDisposeDesc(&target) }
        return AEDeterminePermissionToAutomateTarget(&target, typeWildCard, typeWildCard, asking) == noErr
    }

    /// Runs the AppleScript in this process. Returns whether it succeeded and the
    /// result string (or the error message on failure). Sending the event in
    /// process itself triggers the Automation prompt when consent is undetermined.
    @discardableResult
    static func run(_ source: String) -> (ok: Bool, output: String) {
        let result = runDetailed(source)
        return (result.ok, result.ok ? result.output : result.message)
    }

    /// Same as `run`, keeping the AppleScript error number so callers can tell
    /// a declined Automation consent (-1743/-1744) apart from a real failure.
    @discardableResult
    static func runDetailed(_ source: String) -> (ok: Bool, errorNumber: Int?, message: String, output: String) {
        guard let script = NSAppleScript(source: source) else { return (false, nil, "", "") }
        var error: NSDictionary?
        let result = execute(script, error: &error)
        if let error {
            return (false,
                    error[NSAppleScript.errorNumber] as? Int,
                    (error[NSAppleScript.errorMessage] as? String) ?? "",
                    "")
        }
        return (true, nil, "", result.stringValue ?? "")
    }

    /// Escapes a value for embedding inside an AppleScript double-quoted string.
    static func literal(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
}
