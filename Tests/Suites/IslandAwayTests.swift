// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// When the island leaves the screen.
enum IslandAwayTests {
    static func run(_ suite: TestSuite) {
        var session = NotchSessionState()
        session.poweringOff = true
        suite.expect(!session.canPresent && session.canRunTimer,
                     "a logout, restart or shutdown takes the island away and leaves its timers running")
        session.poweringOff = false
        suite.expect(session.canPresent, "a cancelled one brings it back")
    }
}
