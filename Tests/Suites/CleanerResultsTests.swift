// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Combine
import SwiftUI

/// The results list with the thousands of finds of an old Mac. Nothing is
/// scanned or cleaned: the finds are made up and point nowhere.
@MainActor
enum CleanerResultsTests {
    static func run(_ suite: TestSuite) {
        rows(suite)
        selection(suite)
        marks(suite)
    }

    private static func rows(_ suite: TestSuite) {
        suite.expect([0, 1, 2].map { CleanerPolicy.resultRowLimit(extraPages: $0) } == [100, 200, 300],
                     "a group draws a hundred finds, and a hundred more each time")
        suite.expect(CleanerPolicy.resultRowLimit(extraPages: -1) == 100
                     && CleanerPolicy.resultRowLimit(extraPages: .max) > 0, "no count of pages breaks it")
    }

    private static func finds(_ count: Int, _ category: CleanerSupport.Category) -> [JunkCleaner.Item] {
        (0..<count).map {
            JunkCleaner.Item(url: URL(fileURLWithPath: "/nonexistent/cleaner-results/\(category)/\($0)"),
                             category: category, size: Int64(count - $0), detail: "", recommended: false)
        }
    }

    private static func selection(_ suite: TestSuite) {
        let cleaner = JunkCleaner.shared
        defer { cleaner.reset() }
        let group = finds(5_000, .leftovers), others = finds(10, .logs)
        cleaner.items = group + others
        var published = 0
        let watch = cleaner.$items.dropFirst().sink { _ in published += 1 }
        defer { watch.cancel() }

        cleaner.setInclude(true, forItems: Set(group.map(\.id)))
        suite.expect(published == 1, "a whole group changes in one published change (\(published))")
        suite.expect(cleaner.selectedCount == 5_000 && cleaner.items.suffix(10).allSatisfy { !$0.include },
                     "every find of the group is selected, drawn or not, and no other")
        cleaner.setInclude(false, for: group[4_321].id)
        cleaner.setInclude(false, forItems: Set(group.prefix(2).map(\.id)))
        suite.expect(cleaner.selectedCount == 4_997, "and each can still be left out")
        cleaner.setInclude(true, forCategory: .logs)
        suite.expect(cleaner.selectedCount == 5_007, "a whole category too")
    }

    private static func marks(_ suite: TestSuite) {
        var included = [false, false, false]
        let sources = CleanerGroupMark.sources(included: { included }) { value in
            included = included.map { _ in value }
        }
        func shown() -> [Bool] { sources.map(\.wrappedValue) }
        // The system writes the same value to every source on a click.
        func click(_ value: Bool) { sources.forEach { $0.wrappedValue = value } }

        suite.expect(shown() == [false, false], "none selected is empty")
        included[2] = true
        suite.expect(shown() == [false, true], "part of them is mixed, never empty")
        for value in [true, false] {
            included = [true, false, true]
            click(value)
            suite.expect(included == [true, true, true], "a click on the mixed mark selects them all (\(value))")
        }
        suite.expect(shown() == [true, true], "all selected is checked")
        click(false)
        suite.expect(included == [false, false, false], "a click on the checked one clears them")
        click(true)
        suite.expect(included == [true, true, true], "and on the empty one selects them")
        included = []
        suite.expect(shown() == [false, false], "a group with nothing left is empty")
    }
}
