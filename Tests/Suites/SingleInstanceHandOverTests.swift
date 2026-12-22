// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// What happens after the decision: the copy that leaves shows the other one
/// once, and the copy that starts ends up with the lock.
enum SingleInstanceHandOverTests {
    static func run(_ suite: TestSuite) {
        showsOnce(suite)
        lateLock(suite)
    }

    /// With the app replaced on disk while it runs, `open` starts the new
    /// bundle instead of finding the old copy. That launch must not show again.
    private static func showsOnce(_ suite: TestSuite) {
        suite.expect(SingleInstance.shows(launchedWith: ["RyzenStatus"]), "a second copy shows the one that runs")
        let words = SingleInstance.showCommand.components(separatedBy: " --args ")
        suite.expect(words.count == 2, "showing it opens the bundle with an argument")
        let launch = ["RyzenStatus"] + (words.last ?? "").split(separator: " ").map(String.init)
        suite.expect(!SingleInstance.shows(launchedWith: launch), "a copy started by that does not show it again")
        suite.expect(SingleInstance.applies(to: launch), "and still looks at the lock: the other one may be gone")
    }

    /// A copy that started beside one stuck while quitting runs without the
    /// lock. It has to take it once the old one is gone, or a third copy finds
    /// nobody.
    private static func lateLock(_ suite: TestSuite) {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("late-lock-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("instance.lock").path

        let stuck = SingleInstance.Lock(path: path)
        let started = SingleInstance.Lock(path: path)
        let third = SingleInstance.Lock(path: path)
        _ = stuck.claim()
        stuck.write(.quitting)
        suite.expect(!SingleInstance.settle(started) && started.holder() == .quitting,
                     "while the old copy lives, its lock and its word stay")
        stuck.release()
        suite.expect(SingleInstance.settle(started) && started.holder() == .running(getpid()),
                     "once it is gone the copy that runs takes the lock and says who it is")
        suite.expect(third.claim() == .taken, "so the next copy finds it")

        let nowhere = SingleInstance.Lock(path: folder.appendingPathComponent("missing/instance.lock").path)
        suite.expect(SingleInstance.settle(nowhere), "a lock that cannot be made is not tried again")
    }
}
