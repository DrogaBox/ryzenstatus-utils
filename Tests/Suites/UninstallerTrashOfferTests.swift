// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// An app put back from the Trash and thrown away again is offered again.
enum UninstallerTrashOfferTests {
    static func run(_ suite: TestSuite) {
        typealias Own = UninstallerSupport.OwnTrashMove
        let app = UninstallerSupport.FileIdentity(device: 1, inode: 2)
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let own = Own(identity: app, now: now)
        suite.expect(own.explains(app, now: now.addingTimeInterval(1)),
                     "Finder's notice of the uninstaller's own move is not an offer")
        suite.expect(!own.explains(app, now: now.addingTimeInterval(Own.window)),
                     "the same app thrown away later is")
        suite.expect(!own.explains(.init(device: 1, inode: 3), now: now), "and another app always is")

        let source = (try? String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/RyzenStatus/Services/Uninstall/AppUninstaller.swift"), encoding: .utf8)) ?? ""
        let offer = source.range(of: "func canOfferTrashCleanup(").map { source[$0.lowerBound...].prefix(400) } ?? ""
        suite.expect(offer.contains("ownTrashMove?.explains(") && !offer.contains("targetSelection"),
                     "a finished result on screen does not hold back an offer for its app")
    }
}
