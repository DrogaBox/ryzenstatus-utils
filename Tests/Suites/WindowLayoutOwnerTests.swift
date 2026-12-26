// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// Windows that an app shows from a helper process.
enum WindowLayoutOwnerTests {
    static func run(_ suite: TestSuite) {
        // 10 is an app, 11 its helper, 20 a menu bar app of its own, 30 a daemon.
        func owner(_ pid: pid_t) -> pid_t? { pid == 11 ? 10 : nil }
        func app(_ pid: pid_t, _ policy: NSApplication.ActivationPolicy) -> pid_t? {
            WindowLayoutOwner.app(of: pid, policy: policy, regularOwner: owner)
        }
        suite.expect(app(10, .regular) == 10, "an app arranges its own windows")
        suite.expect(app(11, .accessory) == 10, "a helper's window belongs to its app, so it can be arranged")
        suite.expect(app(20, .accessory) == nil && app(11, .prohibited) == nil,
                     "a menu bar app or a background process stays out")

        func window(_ pid: pid_t, layer: Int = 0) -> [String: Any] {
            [kCGWindowOwnerPID as String: NSNumber(value: pid), kCGWindowLayer as String: NSNumber(value: layer)]
        }
        var asked: [pid_t] = []
        let helpers = WindowLayoutOwner.helpers(
            in: [window(11), window(10), window(11), window(20), window(12, layer: 25)],
            policy: { asked.append($0); return $0 == 10 ? .regular : .accessory }, regularOwner: owner)
        suite.expect(helpers == [10: [11]], "only a helper with a normal window counts, once (\(helpers))")
        suite.expect(asked == [11, 10, 20], "and each process is asked about once (\(asked))")

        let source = SourceText.type("Services/WindowLayout/WindowLayoutService.swift")
        suite.expect(!source.contains("app.activationPolicy == .regular else { return nil }"),
                     "keyboard, drag and edge snapping judge windows the same way")
        suite.expect(source.contains("lazy var helpers"), "an app with a window of its own costs nothing more")
    }
}
