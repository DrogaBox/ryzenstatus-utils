// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// Two copies of the app write the same fans and power limits. The second one
/// must find the first through its lock, wait only for a copy that is on its
/// way out, and never keep the app from starting for any other reason.
enum SingleInstanceTests {
    static func run(_ suite: TestSuite) {
        arguments(suite)
        fileText(suite)
        decisions(suite)
        lock(suite)
        launchOrder(suite)
    }

    private static func arguments(_ suite: TestSuite) {
        suite.expect(SingleInstance.applies(to: ["RyzenStatus"]), "a plain launch takes the lock")
        suite.expect(SingleInstance.applies(to: ["RyzenStatus", "-gpuControlReal", "YES"]),
                     "a launch with preference arguments is a plain launch")
        for flag in ["--selftest", "--sensors", "--uninstall", "--export-settings", "--import-settings",
                     SuperKeyMappingGuard.cleanupArgument, MouseAccelerationGuard.cleanupArgument,
                     "--restore-hidden-settings"] {
            suite.expect(!SingleInstance.applies(to: ["RyzenStatus", flag]), "\(flag) runs beside the app")
        }
        for mistyped in ["--sensor", "--self-test", "--help"] {
            suite.expect(SingleInstance.applies(to: ["RyzenStatus", mistyped]),
                         "\(mistyped) is no command, so it never starts a second app beside the first")
        }
    }

    private static func fileText(_ suite: TestSuite) {
        for holder in [SingleInstance.Holder.running(4321), .quitting] {
            suite.expect(SingleInstance.Holder(text: holder.text) == holder, "\(holder.text) reads back")
        }
        for text in ["", "running", "running 0", "running -4", "running x", "quitting 12", "other 12"] {
            suite.expect(SingleInstance.Holder(text: text) == nil, "\"\(text)\" names no copy")
        }
    }

    /// Runs `decide` over a script of what each look finds, and counts how
    /// long it waited.
    private static func decide(_ looks: [(SingleInstance.Attempt, SingleInstance.Holder?)])
        -> (decision: SingleInstance.Decision, waited: TimeInterval) {
        var index = 0
        var waited: TimeInterval = 0
        let decision = SingleInstance.decide(
            claim: { looks[min(index, looks.count - 1)].0 },
            holder: { looks[min(index, looks.count - 1)].1 },
            pause: { waited += $0; index += 1 })
        return (decision, waited)
    }

    private static func decisions(_ suite: TestSuite) {
        let alone = decide([(.claimed, nil)])
        suite.expect(alone.decision == .start && alone.waited == 0, "the only copy starts at once")
        let broken = decide([(.unavailable, .running(7))])
        suite.expect(broken.decision == .start && broken.waited == 0, "a lock that cannot be made never blocks the app")
        let second = decide([(.taken, .running(7))])
        suite.expect(second.decision == .handOver(7) && second.waited == 0, "a second copy hands over at once")
        let relaunch = decide([(.taken, .quitting), (.taken, .quitting), (.taken, .quitting), (.claimed, .quitting)])
        suite.expect(relaunch.decision == .start && relaunch.waited > 0.2 && relaunch.waited < 0.5,
                     "a relaunch waits for the old copy to finish, then starts")
        let silent = decide([(.taken, nil), (.taken, .running(9))])
        suite.expect(silent.decision == .handOver(9), "a copy that just took the lock is given time to say who it is")
        let overtaken = decide([(.taken, .quitting), (.taken, .running(12))])
        suite.expect(overtaken.decision == .handOver(12), "another copy that took over from the old one is the one to show")
        let stuck = decide([(.taken, .quitting)])
        suite.expect(stuck.decision == .start && abs(stuck.waited - SingleInstance.quittingWait) < 0.2,
                     "an old copy stuck while quitting does not keep the app from starting")
    }

    private static func lock(_ suite: TestSuite) {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("single-instance-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("instance.lock").path

        let first = SingleInstance.Lock(path: path)
        let second = SingleInstance.Lock(path: path)
        suite.expect(first.claim() == .claimed && first.claim() == .claimed, "the first copy holds the lock")
        first.write(.running(4321))
        suite.expect(second.claim() == .taken, "the second copy finds it taken")
        suite.expect(second.holder() == .running(4321), "and reads which copy has it")
        second.write(.running(1))
        suite.expect(second.holder() == .running(4321), "a copy without the lock writes nothing")
        first.write(.quitting)
        suite.expect(second.holder() == .quitting, "a shorter text leaves nothing of the longer one")

        // A child started while the lock is held, still alive after it is let go.
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["20"]
        let started = (try? child.run()) != nil
        let detached = try? DetachedProcess.spawn("/bin/sleep", ["20"])
        first.release()
        suite.expect(started && detached != nil && second.claim() == .claimed,
                     "children of the old copy do not keep its lock")
        child.terminate()
        if let detached {
            kill(detached, SIGTERM)
            waitpid(detached, nil, 0)
        }
        suite.expect(second.holder() == .quitting, "what the old copy left is still in the file")
        second.write(.running(99))
        suite.expect(first.holder() == .running(99), "and the new copy replaces it")

        let nowhere = SingleInstance.Lock(path: folder.appendingPathComponent("missing/instance.lock").path)
        suite.expect(nowhere.claim() == .unavailable, "a folder that is not there reads as unavailable")
    }

    /// The guard only helps if it comes before everything it protects.
    private static func launchOrder(_ suite: TestSuite) {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = (try? String(contentsOf: root.appendingPathComponent("Sources/RyzenStatus/main.swift"),
                                  encoding: .utf8)) ?? ""
        func position(_ text: String) -> String.Index? { source.range(of: text)?.lowerBound }
        guard let claim = position("SingleInstance.claimOrExit()"),
              let mapping = position("SuperKeyMappingGuard.runIfRequestedAndExit()"),
              let pointerChild = position("MouseAccelerationGuard.runIfRequestedAndExit()"),
              let looking = position("DiagnosticCommand.runIfRequestedAndExit()"),
              let hiddenSettings = position("HiddenSettingsCommand.runIfRequestedAndExit()"),
              let uninstall = position("Uninstaller.runAndExit()"),
              let defaults = position("Defaults.register()"),
              let config = position("applyConfigFileAtLaunch()"),
              let pointer = position("MouseAccelerationService.recoverPendingAtLaunch()"),
              let run = position("app.run()") else {
            suite.expect(false, "main.swift has the launch steps this check names")
            return
        }
        suite.expect(mapping < claim && pointerChild < claim,
                     "the children that clean up do their work without the lock")
        // The app may be running with the pointer settings changed. A look
        // from the Terminal that got as far as the recovery took them back.
        suite.expect(looking < claim && looking < defaults && looking < config && looking < pointer,
                     "--selftest and --sensors leave before anything of the running app is written")
        suite.expect(hiddenSettings < claim && hiddenSettings < defaults && hiddenSettings < config && hiddenSettings < pointer,
                     "the hidden macOS settings go back from the Terminal without the app, or beside it")
        suite.expect(pointer < uninstall, "an uninstall gives the pointer settings back first")
        suite.expect(claim < defaults && claim < config && claim < pointer && claim < run,
                     "a second copy leaves before preferences, the pointer and the app itself")
    }
}
