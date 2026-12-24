// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// A paste lands where the person was typing, as what they asked for.
enum PasteTargetTests {
    static func run(_ suite: TestSuite) {
        let returns = ClipboardHistoryPasteTarget.returnsKeys
        suite.expect(returns(true, false, true), "a pinned note does not keep the keyboard the history had")
        suite.expect(!returns(true, true, true), "unless it was being typed in, or was just clicked")
        suite.expect(!returns(true, false, false) && !returns(false, false, true),
                     "with nothing in between there is nothing to give back")
        let history = source("Services/Clipboard/ClipboardHistoryService.swift")
        suite.expect(history.components(separatedBy: "orderOutReturningKeys(panel)").count == 3
                     && history.components(separatedBy: ".orderOut(nil)").count == 2,
                     "both ways the history leaves give the keyboard back")

        let native = QuickToolsSupport.allowsNativeMatchStylePaste
        suite.expect(!native("com.apple.finder") && !native("com.apple.Finder"),
                     "Finder's own command with those keys would make a clipping file")
        suite.expect(native("com.apple.TextEdit") && native(nil), "other apps keep theirs")
        let plain = source("Services/QuickTools/PastePlainService.swift")
        let asks = plain.range(of: "allowsNativeMatchStylePaste("), press = plain.range(of: "pressNativeMatchStyleItem() { return }")
        suite.expect(asks != nil && press != nil && asks!.lowerBound < press!.lowerBound, "it is asked before the menu is pressed")
    }

    static func source(_ path: String) -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/RyzenStatus")
        return (try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? ""
    }
}
