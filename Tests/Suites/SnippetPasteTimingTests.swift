// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import CoreGraphics
import Foundation

/// The paste of a snippet comes after its trigger was deleted. The keys are
/// kept here instead of being sent, and the clipboard is not touched.
enum SnippetPasteTimingTests {
    private struct Sent { let type: CGEventType, stamp: UInt64, at: UInt64 }

    static func run(_ suite: TestSuite) {
        func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
        func paste(_ prepare: (() -> Bool)?) -> (atOnce: Int, sent: [Sent], posted: Int, finished: Bool) {
            var sent: [Sent] = [], posted = 0, finished = false
            let done = DispatchSemaphore(value: 0)
            TransientPaste.postPasteShortcut(
                prepare: prepare, willPost: nil, didPost: { posted += 1 }, didFail: nil,
                post: { sent.append(Sent(type: $0.type, stamp: $0.timestamp, at: now())) },
                completion: { finished = true; done.signal() })
            let atOnce = sent.count
            _ = MainThreadGateTests.turnMainLoop(until: done, limit: 5)
            return (atOnce, sent, posted, finished)
        }

        var deletedAt: UInt64 = 0
        let snippet = paste { deletedAt = now(); return true }
        suite.expect(snippet.atOnce == 0 && snippet.sent.map(\.type) == [.keyDown, .keyUp]
                     && snippet.posted == 1 && snippet.finished, "a snippet is pasted once, after its trigger went")
        suite.expect(snippet.sent.first.map { $0.at >= deletedAt + UInt64(TransientPaste.settleDelay * 1e9) } == true,
                     "the app gets time to delete the trigger")
        suite.expect(snippet.sent.allSatisfy { $0.stamp > deletedAt },
                     "and no key of the paste is dated before the backspaces")

        let plain = paste(nil)
        suite.expect(plain.atOnce == 1 && plain.sent.count == 2 && plain.finished, "any other paste waits for nothing")
        let refused = paste { false }
        suite.expect(refused.sent.isEmpty && refused.posted == 0 && refused.finished, "a refused snippet sends no key")
    }
}
