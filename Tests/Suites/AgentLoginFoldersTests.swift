// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// Which folders are offered as logins. The home folder is made for the test.
enum AgentLoginFoldersTests {
    static func run(_ suite: TestSuite) {
        let files = FileManager.default
        let home = files.temporaryDirectory.appendingPathComponent("agent-logins-\(UUID().uuidString)")
        defer { try? files.removeItem(at: home) }
        do {
            for (name, hasLogin) in [(".claude-work", true), (".claude_home", true),
                                     (".claude_empty", false), (".claudeother", true)] {
                let folder = home.appendingPathComponent(name)
                try files.createDirectory(at: folder, withIntermediateDirectories: true,
                                          attributes: [.posixPermissions: 0o700])
                if hasLogin { try Data("{}".utf8).write(to: folder.appendingPathComponent(".claude.json")) }
            }
        } catch {
            suite.expect(false, "the folders of the test are made: \(error)")
            return
        }
        let found = ClaudeAccountProfile.discover(home: home)
        suite.expect(found.map { URL(fileURLWithPath: $0.directory).lastPathComponent } == [".claude-work", ".claude_home"],
                     "a login is found with a hyphen or an underscore, and nothing else (\(found.map(\.directory)))")
        suite.expect(found.map { $0.name(defaultName: "Default") } == ["work", "home"], "and both are shown by their own name")
    }
}
