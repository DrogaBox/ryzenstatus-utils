// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// Apps that live only in the menu bar quit without a notification. The apps
/// here are made up: none is asked to quit and none is opened.
enum MenuBarAppRestartTests {
    private final class App: NSRunningApplication, @unchecked Sendable {
        private let policy: NSApplication.ActivationPolicy
        private var gone: Bool
        init(_ policy: NSApplication.ActivationPolicy, gone: Bool = false) {
            self.policy = policy
            self.gone = gone
            super.init()
        }
        override var activationPolicy: NSApplication.ActivationPolicy { policy }
        override var isTerminated: Bool { gone }
        func report(gone: Bool) {
            willChangeValue(for: \.isTerminated)
            self.gone = gone
            didChangeValue(for: \.isTerminated)
        }
    }

    static func run(_ suite: TestSuite) {
        let app = App(.accessory)
        var quits = 0, onMain = false
        let observation = app.observeQuit { quits += 1; onMain = Thread.isMainThread }
        turn()
        suite.expect(quits == 0, "an app that still runs is not opened again")
        app.report(gone: false)
        turn()
        suite.expect(quits == 0, "nor when its state is only reported again")
        app.report(gone: true)
        suite.expect(quits == 0, "the answer waits for the app's own change to end")
        turn()
        suite.expect(quits == 1 && onMain, "an app of the menu bar is seen to quit, on the main thread")
        observation.invalidate()
        app.report(gone: true)
        turn()
        suite.expect(quits == 1, "a restart that was called off hears nothing more")

        for path in ["KillProcess/KillProcessService.swift", "CommandBar/CommandBarService.swift"] {
            let source = SourceText.type("Services/" + path)
            suite.expect(source.contains("restartObserver = app.observeQuit {")
                         && !source.contains("didTerminateApplicationNotification"),
                         "\(path) does not wait for a notification that never comes")
        }

        let quit = App(.accessory, gone: true), menuBar = App(.accessory), regular = App(.regular), agent = App(.prohibited)
        let open = CommandBarService.openApplications([quit, menuBar, agent, regular])
        suite.expect(open.count == 2 && open[0] === regular && open[1] === menuBar,
                     "the bar counts apps of the menu bar as open, after the ones with a Dock icon")
        let bar = SourceText.type("Services/CommandBar/CommandBarService.swift")
        suite.expect(bar.contains("quitEntries(running.filter { $0.activationPolicy == .regular }, bar: bar)"),
                     "helpers get no row to quit them")
        suite.expect(bar.contains("running.activationPolicy == .regular,\n           CommandBarRowShortcuts.hidesAppInFront("),
                     "and the shortcut of a menu bar app still opens it")
    }

    private static func turn() {
        _ = MainThreadGateTests.turnMainLoop(until: DispatchSemaphore(value: 0), limit: 0.05)
    }
}
