// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// "Leave alone" for the app that receives a wheel turn.
enum PointerExceptionTests {
    static func run(_ suite: TestSuite) {
        let own = NSRunningApplication.current
        let key = MouseExceptionScope.smoothScroll.defaultsKey
        let before = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(before, forKey: key) }
        // The tests have no bundle, so what the app knows of them is a path.
        let listed = MouseAppExceptionSupport.identities(bundleID: own.bundleIdentifier,
                                                         executablePath: own.executableURL?.path, readsPath: true)
        UserDefaults.standard.set(listed, forKey: key)
        let point = CGPoint(x: 50, y: 50)
        // Another app's window is what the pointer finds.
        let window = MouseAppExceptionSupport.Window(frame: CGRect(x: 0, y: 0, width: 100, height: 100),
                                                     layer: 0, processID: 4242)
        let exceptions = MouseAppExceptions(uptime: { 1 }, onScreenWindows: { [window] }, receivingWindow: { _ in nil },
                                            identitiesForProcess: { _ in ["com.example.other"] },
                                            runningApplications: { [own] })
        exceptions.setSourceTracking(true, for: .smoothScroll)
        let pid = Int64(own.processIdentifier)
        suite.expect(exceptions.excludesPointerTarget(.smoothScroll, at: point, sourceProcessID: pid),
                     "the listed app is known by its process (\(listed), \(exceptions.list(.smoothScroll)))")
        suite.expect(exceptions.excludesPointerTarget(.smoothScroll, at: point, targetProcessID: pid),
                     "a wheel turn that a listed app receives is left alone, whatever the pointer is over")
        suite.expect(!exceptions.excludesPointerTarget(.smoothScroll, at: point, targetProcessID: 4242)
                     && !exceptions.excludesPointerTarget(.smoothScroll, at: point),
                     "one that another app receives is not")
        exceptions.setSourceTracking(false, for: .smoothScroll)
        suite.expect(!exceptions.excludesPointerTarget(.smoothScroll, at: point, targetProcessID: pid),
                     "with the feature off no process is remembered")
        suite.expect(SourceText.service("SmoothScrollService.swift").contains("targetProcessID: targetProcessID) else {"),
                     "smooth scrolling asks about the receiver")
    }
}
