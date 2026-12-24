// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// Quick middle clicks with three fingers, and the bounce they are told from.
enum MiddleClickRepeatTests {
    static func run(_ suite: TestSuite) {
        func action(settled: TimeInterval, since: TimeInterval?, tap: Bool = true) -> MiddleClickClickAction {
            MiddleClickSupport.actionForClick(fingerCount: 3, frameAge: 0.05, settledFor: settled,
                                              sinceLastTransformEnd: since, systemDragGestureEnabled: false,
                                              tapEnabled: tap)
        }
        suite.expect(action(settled: 0.08, since: 0.15) == .transform,
                     "a quick press counts once the fingers lifted and landed again")
        suite.expect(action(settled: 0.2, since: 0.1) == .swallow,
                     "a second click of the same touch is still the bounce of the first")
        suite.expect(action(settled: 0.02, since: 0.15) == .passThrough,
                     "a click that arrives as the fingers land is still a tap, not a press")
        suite.expect(action(settled: 0.2, since: 0.1, tap: false) == .transform,
                     "with taps off every press counts, as before")
    }
}
