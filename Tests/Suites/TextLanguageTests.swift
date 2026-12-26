// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// A sentence said word for word in two languages is a sentence nobody
/// translated.
enum TextLanguageTests {
    static func run(_ suite: TestSuite) {
        var languages: [String: [String]] = [:]
        for language in AppLanguage.allCases {
            for case let (name?, text as String) in Mirror(reflecting: Strings.localized(language)).children
            where text.split(separator: " ").count >= 6 {
                languages["\(name): \(text)", default: []].append(language.rawValue)
            }
        }
        suite.expect(languages.count > 1000, "the sentences of every language are looked at")
        // The three written forms of Chinese share many sentences.
        let untranslated = languages.filter { $0.value.count > 1 && !$0.value.allSatisfy { $0.hasPrefix("zh") } }
        suite.expect(untranslated.isEmpty, "every sentence is said in its own language \(untranslated.keys.sorted())")
        suite.expect(AppLanguage.allCases.allSatisfy { !Strings.localized($0).donateMessage.contains("Buy Me a Coffee") },
                     "the app only names the ways to support it that it has")
    }
}
