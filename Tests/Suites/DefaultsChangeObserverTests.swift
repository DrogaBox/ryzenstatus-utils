// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// A thread that saves a preference does not wait for the main thread, and
/// whoever follows the change still hears of it there.
enum DefaultsChangeObserverTests {
    private final class Record: @unchecked Sendable {
        private let lock = NSLock()
        private var onMain = 0
        private var offMain = 0

        func note() {
            lock.withLock { if Thread.isMainThread { onMain += 1 } else { offMain += 1 } }
        }
        var counts: (onMain: Int, offMain: Int) { lock.withLock { (onMain, offMain) } }
    }

    static func run(_ suite: TestSuite) {
        let defaults = ScratchDefaults.make("defaults-change-observer")
        let record = Record()
        let token = DefaultsChangeObserver.observe { record.note() }
        defer { NotificationCenter.default.removeObserver(token) }

        defaults.set(1, forKey: "main")
        let before = record.counts.onMain
        suite.expect(before >= 1, "a change made on the main thread is heard before the write returns")

        // The main thread waits here without serving its queue, as it does
        // while it waits for a lock that the writer holds.
        let returned = DispatchSemaphore(value: 0)
        Thread {
            defaults.set(2, forKey: "background")
            returned.signal()
        }.start()
        suite.expect(returned.wait(timeout: .now() + 5) == .success,
                     "a preference saved on another thread does not wait for the main one")
        suite.expect(record.counts.onMain == before, "that change waits for the main thread's next turn")
        let limit = Date(timeIntervalSinceNow: 5)
        while record.counts.onMain == before, Date() < limit {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        }
        suite.expect(record.counts.onMain > before, "and is heard there")
        suite.expect(record.counts.offMain == 0, "never on another thread")

        // The five places that used to make the writer wait.
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/RyzenStatus", isDirectory: true)
        for path in ["App/StatusItemController.swift", "Services/Notch/NotchService+Lifecycle.swift",
                     "UI/MenuBarMetricsPreview.swift", "UI/Settings/MenuBarSettings.swift",
                     "Services/Audio/MixerEffects.swift"] {
            let source = (try? String(contentsOf: sources.appendingPathComponent(path), encoding: .utf8)) ?? ""
            suite.expect(source.contains("DefaultsChangeObserver.observe")
                            && !source.contains("UserDefaults.didChangeNotification"),
                         "\(path) follows the preferences without holding their writer")
        }
    }
}
