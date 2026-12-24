// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import Foundation

/// Files on their way after ⌘V, with another cut, another move or a quit in
/// the middle. Everything moves inside a temporary folder.
enum CutPasteMovesTests {
    static func run(_ suite: TestSuite) {
        anotherCutInTheMiddle(suite)
        givenUp(suite)
        results(suite)
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ryzenstatus-moves-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        sameName(suite, folder)
        nothingReplaced(suite, folder)
        quitting(suite)
    }

    private static func items(_ names: String...) -> [FinderCutPaste.MarkedItem] {
        names.map { .init(url: URL(fileURLWithPath: "/nowhere/\($0)"), icon: NSImage()) }
    }

    private static func progress(_ name: String) -> FinderCutPaste.MoveProgress {
        .init(completed: 0, total: 1, currentName: name, fraction: nil)
    }

    private static func anotherCutInTheMiddle(_ suite: TestSuite) {
        var moves = CutPasteMoves()
        let first = moves.add(items("big"), clipboard: 5)
        suite.expect(moves.start(first, clipboard: 5)?.map(\.lastPathComponent) == ["big"], "a paste starts its move")
        suite.expect(moves.report(progress("big"), for: first) && moves.progress?.currentName == "big",
                     "and shows how it goes")
        // Another ⌘X changes the pasteboard and gives up nothing.
        let second = moves.add(items("small"), clipboard: 6)
        suite.expect(moves.owns(clipboard: 5) && moves.owns(clipboard: 6), "both pastes own their files")
        suite.expect(moves.start(second, clipboard: 6) != nil, "a second move starts beside the first")
        suite.expect(moves.end(second)?.id == second && moves.progress?.currentName == "big",
                     "the end of the second leaves the first on show")
        suite.expect(moves.end(first)?.items.map(\.name) == ["big"], "and the end of the first is still told")
        suite.expect(!moves.report(progress("big"), for: first) && moves.end(first) == nil && moves.isEmpty,
                     "a late sample does not bring it back")
    }

    private static func givenUp(_ suite: TestSuite) {
        var moves = CutPasteMoves()
        let replaced = moves.add(items("a"), clipboard: 5)
        suite.expect(moves.start(replaced, clipboard: 6) == nil && moves.isEmpty,
                     "files stay when something was copied before Finder said where they go")
        let running = moves.add(items("b"), clipboard: 7)
        _ = moves.start(running, clipboard: 7)
        let waiting = moves.add(items("c"), clipboard: 8)
        moves.giveUpPending()
        suite.expect(moves.start(waiting, clipboard: 8) == nil, "a cancelled paste does not move")
        suite.expect(moves.all.map(\.id) == [running], "one already on its way goes on and is told of")
    }

    private static func results(_ suite: TestSuite) {
        let one = CutPasteMoves.result(nil, moved: 1, failed: 2)
        suite.expect(one == .init(moved: 1, failed: 2), "a move alone says how it ended")
        suite.expect(CutPasteMoves.result(one, moved: 3, failed: 0) == .init(moved: 4, failed: 2),
                     "the next one does not cover its failures")
    }

    private static func write(_ text: String, _ url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(text.utf8).write(to: url)
    }

    /// Two moves of files with one name into one folder, at once.
    private static func sameName(_ suite: TestSuite, _ folder: URL) {
        let names = FileMovesUnderWay()
        let target = folder.appendingPathComponent("target", isDirectory: true)
        try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        // The first is still being copied: nothing is at its place yet.
        let first = names.reserveDestination(for: "Note.txt", in: target)
        let second = names.reserveDestination(for: "note.txt", in: target)
        suite.expect(first.lastPathComponent == "Note.txt" && second.lastPathComponent == "note 2.txt",
                     "a name about to be used is taken (\(second.lastPathComponent))")
        names.release(first)
        names.release(second)
        suite.expect(names.reserveDestination(for: "Note.txt", in: target) == first, "and free again afterwards")
        names.release(first)

        let count = 40
        let sources = (0..<count).map { folder.appendingPathComponent("from/\($0)/same.txt") }
        sources.enumerated().forEach { write("\($0.offset)", $0.element) }
        let lock = NSLock()
        var outcomes: [FinderCutPaste.MoveOutcome] = []
        DispatchQueue.concurrentPerform(iterations: count) { index in
            let outcome = FinderCutPaste.move(sources[index], into: target, names: names)
            lock.withLock { outcomes.append(outcome) }
        }
        let arrived = (try? FileManager.default.contentsOfDirectory(at: target, includingPropertiesForKeys: nil)) ?? []
        let texts = Set(arrived.compactMap { try? String(contentsOf: $0, encoding: .utf8) })
        suite.expect(outcomes.allSatisfy { $0 == .moved } && arrived.count == count && texts.count == count,
                     "\(count) files with one name all arrive (\(arrived.count), \(texts.count) different)")
    }

    private static func nothingReplaced(_ suite: TestSuite, _ folder: URL) {
        let fm = FileManager.default
        let names = FileMovesUnderWay()
        let target = folder.appendingPathComponent("busy", isDirectory: true)
        write("old", target.appendingPathComponent("a.txt"))
        write("new", folder.appendingPathComponent("a.txt"))
        suite.expect(FinderCutPaste.move(folder.appendingPathComponent("a.txt"), into: target, names: names) == .moved
                     && (try? String(contentsOf: target.appendingPathComponent("a.txt"), encoding: .utf8)) == "old"
                     && (try? String(contentsOf: target.appendingPathComponent("a 2.txt"), encoding: .utf8)) == "new",
                     "a file already there stays as it was")

        // A link that leads nowhere is a file with that name too.
        try? fm.createSymbolicLink(at: target.appendingPathComponent("b.txt"),
                                   withDestinationURL: folder.appendingPathComponent("gone"))
        write("b", folder.appendingPathComponent("b.txt"))
        suite.expect(FinderCutPaste.move(folder.appendingPathComponent("b.txt"), into: target, names: names) == .moved
                     && (try? fm.destinationOfSymbolicLink(atPath: target.appendingPathComponent("b.txt").path)) != nil,
                     "and so does a link that leads nowhere")

        // A destination that refuses: the file stays where it was.
        let missing = folder.appendingPathComponent("not-there", isDirectory: true)
        write("c", folder.appendingPathComponent("c.txt"))
        suite.expect(FinderCutPaste.move(folder.appendingPathComponent("c.txt"), into: missing, names: names) == .failed
                     && fm.fileExists(atPath: folder.appendingPathComponent("c.txt").path),
                     "a move that fails leaves the file where it was")
        // A folder into itself.
        write("d", folder.appendingPathComponent("d/inside/d.txt"))
        suite.expect(FinderCutPaste.move(folder.appendingPathComponent("d"),
                                         into: folder.appendingPathComponent("d/inside"), names: names) != .moved
                     && fm.fileExists(atPath: folder.appendingPathComponent("d/inside/d.txt").path),
                     "a folder is not moved into itself")
    }

    private static func quitting(_ suite: TestSuite) {
        let idle = FileMovesUnderWay()
        suite.expect(!idle.beginTermination(), "with nothing on its way, a quit does not wait")
        let moves = FileMovesUnderWay()
        moves.begin()
        suite.expect(!moves.isStopping && moves.beginTermination() && moves.isStopping,
                     "a quit waits for the file on its way, and no other one starts")
        var replies = 0
        RecorderSupport.whenDone(moves.group, limit: 5) { replies += 1 }
        MainThreadGateTests.turnMainLoop(until: DispatchSemaphore(value: 0), limit: 0.1)
        suite.expect(replies == 0, "the app is still there while it arrives")
        DispatchQueue.global().async { moves.end() }
        let end = Date(timeIntervalSinceNow: 3)
        while replies == 0, Date() < end { RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01)) }
        suite.expect(replies == 1 && !moves.beginTermination(), "and goes once it has")
    }
}
