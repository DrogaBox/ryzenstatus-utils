// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// How the windows that list copies open.
enum ClipboardHistoryPanelTests {
    static func run(_ suite: TestSuite) {
        let bar = (try? String(contentsOfFile: "Sources/RyzenStatus/Services/CommandBar/CommandBarService.swift",
                               encoding: .utf8)) ?? ""
        let opening = bar.components(separatedBy: "private func show(promptingFor stableKey: String?")
            .dropFirst().first?.components(separatedBy: "private func beginPresentation()").first ?? ""
        let read = opening.range(of: "ClipboardHistoryService.shared.readPendingCopy()")
        let claim = opening.range(of: "claimKeyboard(with: panel)")
        suite.expect(read != nil && claim != nil && read!.lowerBound < claim!.lowerBound,
                     "the bar asks for the last copy before it takes the keyboard")
    }
}
