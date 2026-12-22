// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// The tests leave no preferences behind: every domain they open is a scratch
/// one, the standard one included.
enum ScratchDefaultsTests {
    static func run(_ suite: TestSuite) {
        let key = "scratch"
        let first = ScratchDefaults.make("scratch-defaults")
        first.set(1, forKey: key)
        suite.expect(first.integer(forKey: key) == 1
                        && first.persistentDomain(forName: ScratchDefaults.domain("scratch-defaults"))?[key] as? Int == 1,
                     "a scratch domain keeps what is saved in it")
        suite.expect(ScratchDefaults.make("scratch-defaults").object(forKey: key) == nil, "opening it again empties it")
        suite.expect(ScratchDefaults.domain("a").hasPrefix(NSTemporaryDirectory()),
                     "scratch domains are files in the temporary folder")

        UserDefaults.standard.set(true, forKey: key)
        suite.expect(UserDefaults.standard.persistentDomain(forName: ScratchDefaults.domain("standard"))?[key] as? Bool == true,
                     "the standard preferences are a scratch domain")
        UserDefaults.standard.removeObject(forKey: key)

        let opening = "UserDefaults(" + "suiteName:"
        let files = (FileManager.default.enumerator(atPath: "Tests")?.allObjects as? [String] ?? [])
            .filter { $0.hasSuffix(".swift") && !$0.hasSuffix("/ScratchDefaults.swift") }
        let strays = files.filter {
            ((try? String(contentsOfFile: "Tests/" + $0, encoding: .utf8)) ?? opening).contains(opening)
        }
        suite.expect(!files.isEmpty && strays.isEmpty,
                     "tests open preferences only through ScratchDefaults (got \(strays))")
    }
}
