// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// What happens to a display the person asked back when macOS says no. Only
/// the rules run: no display is configured.
enum DisplayPowerTests {
    static func run(_ suite: TestSuite) {
        let owes = BrightnessSupport.owesRefusedPowerOn
        suite.expect(owes(true, .failed, true), "a power-on macOS refused stays owed")
        suite.expect(owes(true, .closedLid, true) && owes(true, .closedLid, false),
                     "one the closed lid denied stays owed, as before")
        suite.expect(!owes(true, .failed, false),
                     "a display this app never switched off is not tried later: its number may be another's by then")
        suite.expect(!owes(true, .success, true) && !owes(false, .failed, true),
                     "nothing is owed after a success or a refused power-off")

        var requests = BrightnessSupport.DeferredDisplayRestoration()
        requests.keep(2)
        requests.record(2, result: .failed)
        suite.expect(requests.ids == [2], "the refused request is remembered, so the off choice is not reapplied")
        suite.expect(requests.candidates(lidClosed: nil).isEmpty,
                     "an ordinary notification does not try it in a loop")
        suite.expect(requests.candidates(lidClosed: nil, retryFailures: true) == [2], "the next wake tries it again")
        requests.record(2, result: .failed)
        suite.expect(requests.ids == [2], "and keeps it if macOS refuses once more")
        requests.record(2, result: .success)
        suite.expect(requests.ids.isEmpty, "until one attempt works")

        let source = SourceText.type("Services/Display/BrightnessService.swift")
        suite.expect(source.contains("deferredRestoration.record(display.id, result: result)\n                syncLidObserver()"),
                     "the service records the refusal it got")
        suite.expect(source.contains("guard !deferredRestoration.ids.contains(id), !pendingDisplayIDs.contains(id)"),
                     "a display that is owed back is not switched off again")
    }
}
