// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import Carbon.HIToolbox
import Foundation

/// When a typed trigger becomes its snippet. Every event is kept here instead
/// of being sent, no app is asked for its selection and the clipboard is only
/// looked at.
enum TextSnippetExpansionTests {
    private static var sent: [String] = []

    static func run(_ suite: TestSuite) {
        let live = TextSnippetService.send
        TextSnippetService.send = { event in
            guard event.type == .keyDown else { return }
            if event.getIntegerValueField(.keyboardEventKeycode) == Int64(kVK_Delete) {
                sent.append("delete")
                return
            }
            var length = 0
            var units = [UniChar](repeating: 0, count: 64)
            event.keyboardGetUnicodeString(maxStringLength: 64, actualStringLength: &length, unicodeString: &units)
            sent.append(String(utf16CodeUnits: units, count: length))
        }
        defer {
            TextSnippetService.send = live
            sent = []
        }
        testKeyIsTakenLast(suite)
        testLateDecision(suite)
        testAnotherPlace(suite)
        testSingleKeyTrigger(suite)
        testWholeCharacters(suite)
        testRefusedPaste(suite)
        testGateAndExpansion(suite)
    }

    private struct Outcome {
        var accepted = false
        var commits = 0
        /// What had been sent when the key was taken.
        var sentAtCommit: [String] = []
        var expanded = 0
    }

    private static func expand(_ text: String, deletes: Int = 2, commit: Bool = true, pending: Bool = true,
                               valid: @escaping () -> Bool = { true }) -> Outcome {
        sent = []
        var outcome = Outcome()
        outcome.accepted = TextSnippetService.postExpansion(
            deleteCount: deletes, typedTrigger: String(repeating: ";", count: deletes), text: text,
            trailingKeyCode: nil, trailingFlags: [], failureKeyCode: CGKeyCode(kVK_ANSI_Semicolon),
            destination: { (valid(), nil) },
            pending: { pending },
            commit: {
                outcome.commits += 1
                outcome.sentAtCommit = sent
                return commit
            },
            didExpand: { outcome.expanded += 1 })
        return outcome
    }

    private static func testKeyIsTakenLast(_ suite: TestSuite) {
        let outcome = expand("hello")
        suite.expect(outcome.accepted && outcome.commits == 1 && outcome.sentAtCommit.isEmpty
                     && outcome.expanded == 1 && sent == ["delete", "delete", "hello"],
                     "the key is taken once, right before the first backspace (\(sent))")
    }

    private static func testLateDecision(_ suite: TestSuite) {
        let refused = expand("hello", commit: false)
        suite.expect(!refused.accepted && refused.expanded == 0 && sent.isEmpty,
                     "a key that was let go meanwhile is not typed over")
        let gone = expand("hello", pending: false)
        suite.expect(!gone.accepted && gone.commits == 0 && sent.isEmpty, "nor is one that went before asking")
    }

    private static func testAnotherPlace(_ suite: TestSuite) {
        for text in ["hello", "", "one\ntwo"] {
            let outcome = expand(text, valid: { false })
            suite.expect(!outcome.accepted && outcome.commits == 0 && sent.isEmpty,
                         "nothing is typed into another app (\(text.debugDescription))")
        }
        let single = expand("hello", deletes: 0, valid: { false })
        suite.expect(!single.accepted && single.commits == 0 && sent.isEmpty, "nor for a trigger of one key")
    }

    private static func testSingleKeyTrigger(_ suite: TestSuite) {
        let outcome = expand("a longer text than one event can carry", deletes: 0)
        suite.expect(outcome.accepted && outcome.commits == 1 && outcome.sentAtCommit.isEmpty
                     && sent.joined() == "a longer text than one event can carry" && sent.count == 2,
                     "a trigger of one key is taken right before the text")
        let refused = expand("hello", deletes: 0, commit: false)
        suite.expect(!refused.accepted && sent.isEmpty, "and stays with the app when it was let go")
        let empty = expand("", deletes: 0)
        suite.expect(empty.accepted && empty.commits == 1 && sent.isEmpty, "an empty snippet takes its key too")
    }

    private static func testWholeCharacters(_ suite: TestSuite) {
        let family = "👩‍👩‍👧‍👦"
        let text = "abcdefghijklmnop" + family + "e\u{301}" + family
        _ = expand(text, deletes: 1)
        let pieces = Array(sent.dropFirst())
        suite.expect(pieces.joined() == text && pieces.reduce(0) { $0 + $1.count } == text.count,
                     "a character is never split between two events")
    }

    /// Refused before the clipboard is touched.
    private static func testRefusedPaste(_ suite: TestSuite) {
        let before = NSPasteboard.general.changeCount
        let outcome = expand("one\ntwo", commit: false)
        suite.expect(!outcome.accepted && outcome.commits == 1 && sent.isEmpty,
                     "a snippet of several lines takes the key when its paste is accepted")
        suite.expect(!TransientPaste.shared.paste("one", admit: { false }), "a refused paste is not started")
        _ = MainThreadGateTests.turnMainLoop(until: DispatchSemaphore(value: 0), limit: 0.1)
        suite.expect(NSPasteboard.general.changeCount == before, "and leaves the clipboard alone")
        var asked = 0
        _ = TransientPaste.shared.paste("one", admit: { asked += 1; return false })
        suite.expect(asked == 1, "a refused paste does not hold up the next one")
    }

    /// The whole way from a tap thread, with a main thread that takes too long
    /// over the questions.
    private static func testGateAndExpansion(_ suite: TestSuite) {
        let gate = MainThreadGate(schedule: { DispatchQueue.main.async(execute: $0) },
                                  limits: .init(start: 1, startAfterStall: 1, run: 0.1))
        for slow in [false, true] {
            sent = []
            var consumed = false
            let answered = DispatchSemaphore(value: 0)
            Thread.detachNewThread {
                let answer = gate.runDeciding { pending, commit in
                    _ = TextSnippetService.postExpansion(
                        deleteCount: 1, typedTrigger: ";", text: "hello", trailingKeyCode: nil, trailingFlags: [],
                        destination: {
                            if slow { Thread.sleep(forTimeInterval: 0.3) }
                            return (true, nil)
                        },
                        pending: pending, commit: { commit(true) })
                }
                // Behind the work itself, which goes on after the wait is over.
                DispatchQueue.main.async {
                    consumed = answer
                    answered.signal()
                }
            }
            suite.expect(MainThreadGateTests.turnMainLoop(until: answered), "the tap thread gets its answer")
            suite.expect(consumed == !slow && sent == (slow ? [] : ["delete", "hello"]),
                         slow ? "a slow answer leaves the key with the app and types nothing"
                              : "an answer in time takes the key and types the snippet")
        }
    }
}
