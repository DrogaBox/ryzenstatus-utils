// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// Opening the panel leaves the picture of a dimmed display as it is.
enum DimmedTintTests {
    static func run(_ suite: TestSuite) {
        let clean: [Float] = [0, 0.5, 1, 0, 0.5, 1, 0, 0.5, 1]
        let dimmed = BrightnessSupport.scaledGammaTable(clean, factor: 0.6)
        let tinted: [Float] = [0, 0.5, 1, 0, 0.4, 0.8, 0, 0.3, 0.6]
        func keeps(_ live: [Float], written: Double = 0.5, wanted: Double = 0.5) -> Bool {
            BrightnessSupport.keepsCurve(written: written, wanted: wanted, live: live, clean: clean)
        }
        suite.expect(keeps(tinted), "a tint that another app put on a dimmed display stays")
        suite.expect(keeps(dimmed), "our own dim is not written twice")
        suite.expect(!keeps(clean), "a display that macOS put back on its clean curve is dimmed again")
        suite.expect(!keeps(dimmed, wanted: 0.7) && !keeps(dimmed, wanted: 1), "a new level is always written")
        suite.expect(!keeps([]), "a curve that cannot be read is written, as before")

        let service = SourceText.service("Display/BrightnessService.swift")
        suite.expect(service.components(separatedBy: "!(onlyReads && !topologyChanged && keepsCurve(").count == 3
                     && service.contains("onlyReads: !force"),
                     "after sleep, a reconnection or a change of displays the dim is always put back")
    }
}
