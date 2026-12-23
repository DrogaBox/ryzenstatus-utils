// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import Combine
import Foundation

/// What the island asks of the system while nobody uses it, and the rules
/// that let it stop asking.
enum IslandCostTests {
    static func run(_ suite: TestSuite) {
        fileDropHold(suite)
    }

    static func source(_ path: String) -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return (try? String(contentsOf: root.appendingPathComponent("Sources/RyzenStatus/" + path), encoding: .utf8)) ?? ""
    }

    /// Pushing a dragged file against the top of the screen opens Mission
    /// Control; the island it is being dropped on stays under it.
    private static func fileDropHold(_ suite: TestSuite) {
        var hold = NotchFileDropHold()
        suite.expect(!hold.holds(pressedButtons: 1, now: 100), "a pressed button holds nothing without an accepted file")
        hold.setAccepted(false, now: 100)
        suite.expect(!hold.holds(pressedButtons: 1, now: 100), "a drag the island refused holds nothing")
        hold.setAccepted(true, now: 100)
        suite.expect(hold.holds(pressedButtons: 1, now: 160), "an accepted file holds the island for as long as it is in the hand")
        suite.expect(!hold.holds(pressedButtons: 2, now: 160) && !hold.holds(pressedButtons: 0, now: 160),
                     "a drag whose end was never reported does not hold it")
        hold.setAccepted(false, now: 200)
        suite.expect(hold.holds(pressedButtons: 0, now: 200.4) && !hold.holds(pressedButtons: 0, now: 200.6),
                     "the hold lasts half a second past the drop")
        hold.setAccepted(false, now: 300)
        suite.expect(!hold.holds(pressedButtons: 0, now: 300.1), "a second end starts no new hold")

        let host = source("Services/Notch/NotchWindowHost.swift")
        suite.expect(host.contains("guard concealedForMissionControl || !canvas.holdsFileDrop else {"),
                     "Mission Control asks for the hold before it takes the island away")
        suite.expect(host.contains("override func draggingEnded("), "a drag that ends without an exit still ends the hold")
    }
}
