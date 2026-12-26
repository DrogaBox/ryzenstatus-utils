// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// The list of apps on the network says nobody is using it only when that was
/// measured, never because a reading failed.
enum NetworkAppsReadingTests {
    static func run(_ suite: TestSuite) {
        func reading(_ bytes: Double) -> [NetworkProcessSample] {
            [NetworkProcessSample(pid: 10, name: "Browser", bytesIn: bytes, bytesOut: 0)]
        }
        var tracker = NetworkProcessDeltaTracker(maxGap: 10)
        suite.expect(tracker.activity(from: nil, now: 98) == nil, "a first reading that fails tells nothing")
        suite.expect(tracker.activity(from: reading(1_000), now: 100) == nil, "the first reading only sets the start")
        suite.expect(tracker.activity(from: nil, now: 102) == nil, "a reading that fails is not an idle network")
        suite.expect(tracker.activity(from: reading(5_000), now: 104)?.first?.bytesIn == 1_000,
                     "the next good reading still counts from the last good one")
        suite.expect(tracker.activity(from: reading(5_000), now: 106) == [], "a measured idle network is told as idle")
        suite.expect(tracker.activity(from: reading(9_000), now: 130) == nil, "after a long gap it starts over")

        // The list on screen: what it shows, or that it is still measuring.
        func warming(_ loading: Bool, rows: Int, age: TimeInterval?) -> Bool {
            NetworkProcessSamplingPolicy.isWarmingUp(loading: loading, cachedRows: rows, cachedAt: age.map { 1_000 - $0 },
                                                     now: 1_000, maxAge: 60)
        }
        suite.expect(warming(true, rows: 0, age: nil) && !warming(true, rows: 3, age: 60),
                     "recent apps stay on the list while a reading fails")
        suite.expect(warming(true, rows: 3, age: 61), "once they are too old to show, the list is measuring, not idle")
        suite.expect(!warming(false, rows: 0, age: 5) && !warming(false, rows: 3, age: 61), "a measured list is not measuring")
    }
}
