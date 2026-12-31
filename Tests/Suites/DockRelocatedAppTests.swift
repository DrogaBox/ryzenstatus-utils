// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// A Dock tile whose app runs from another folder than the one it names.
enum DockRelocatedAppTests {
    private typealias App = (pid: Int, identifier: String?, path: String?)

    static func run(_ suite: TestSuite) {
        let moved: App = (1, "com.example.chat", "/Users/tester/Library/chat/app-2/Chat.app")
        let other: App = (2, "com.example.mail", "/Applications/Mail.app")
        let nameless: App = (3, nil, nil)
        var reads = 0, opened = 0
        func behind(_ running: [App], identifier: String? = "com.example.chat",
                    tiles: [String]? = ["/Applications/Chat.app", "/Applications/Mail.app"]) -> Int? {
            DockClickSupport.relocatedApp(tilePath: "/Applications/Chat.app",
                                          tileIdentifier: { opened += 1; return identifier },
                                          running: running, identifier: { $0.identifier },
                                          path: { $0.path }, tilePaths: { reads += 1; return tiles })?.pid
        }
        suite.expect(behind([nameless, other, moved]) == 1, "a tile stands for the app its launcher runs elsewhere")
        reads = 0
        opened = 0
        suite.expect(behind([nameless, other]) == nil && opened == 0,
                     "a click that opens an app does not wait for the disk to name it")
        suite.expect(behind([nameless, other]) == nil && behind([nameless, moved], identifier: nil) == nil && reads == 0,
                     "a tile whose app is not running stands for none, and the Dock is not read for it")
        suite.expect(behind([moved, (4, "com.example.chat", "/tmp/Chat.app")]) == nil, "between two it does not guess")
        suite.expect(behind([moved], tiles: ["/Applications/Chat.app", moved.path!]) == nil,
                     "a copy with a tile of its own belongs to that tile")
        suite.expect(behind([moved], tiles: nil) == nil, "nor does it guess when the Dock did not answer")

        let resolver = SourceText.service("DockTileResolver.swift")
        let onlyApps = resolver.range(of: "bundle.pathExtension.lowercased() == \"app\""), opens = resolver.range(of: "Bundle(url:")
        suite.expect(onlyApps != nil && opens != nil && onlyApps!.lowerBound < opens!.lowerBound,
                     "a folder kept in the Dock is never opened to look for an app")
        suite.expect(resolver.components(separatedBy: "relocatedInstance(bundlePath: bundlePath, items:").count == 3,
                     "the click and the preview resolve a tile the same way")
    }
}
