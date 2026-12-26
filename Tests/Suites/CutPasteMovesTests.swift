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
        toAnotherDisk(suite, folder)
        quitting(suite)
        quittingWithDeadDisk(suite, folder)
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
        suite.expect(Set(outcomes.compactMap(place).map(\.lastPathComponent)) == Set(arrived.map(\.lastPathComponent))
                     && arrived.count == count && texts.count == count,
                     "\(count) files with one name all arrive (\(arrived.count), \(texts.count) different)")
    }

    /// Where a move left its file, or nil when it did not move.
    private static func place(_ outcome: FinderCutPaste.MoveOutcome) -> URL? {
        if case .moved(let url) = outcome { return url }
        return nil
    }

    private static func nothingReplaced(_ suite: TestSuite, _ folder: URL) {
        let fm = FileManager.default
        let names = FileMovesUnderWay()
        let target = folder.appendingPathComponent("busy", isDirectory: true)
        write("old", target.appendingPathComponent("a.txt"))
        write("new", folder.appendingPathComponent("a.txt"))
        suite.expect(FinderCutPaste.move(folder.appendingPathComponent("a.txt"), into: target, names: names)
                        == .moved(target.appendingPathComponent("a 2.txt"))
                     && (try? String(contentsOf: target.appendingPathComponent("a.txt"), encoding: .utf8)) == "old"
                     && (try? String(contentsOf: target.appendingPathComponent("a 2.txt"), encoding: .utf8)) == "new",
                     "a file already there stays as it was")

        // A link that leads nowhere is a file with that name too.
        try? fm.createSymbolicLink(at: target.appendingPathComponent("b.txt"),
                                   withDestinationURL: folder.appendingPathComponent("gone"))
        write("b", folder.appendingPathComponent("b.txt"))
        suite.expect(place(FinderCutPaste.move(folder.appendingPathComponent("b.txt"), into: target, names: names)) != nil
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
        suite.expect(place(FinderCutPaste.move(folder.appendingPathComponent("d"),
                                               into: folder.appendingPathComponent("d/inside"), names: names)) == nil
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

    /// A quit asks on the main thread, and a disk that does not answer can
    /// hold the search for a free name for as long as it likes.
    private static func quittingWithDeadDisk(_ suite: TestSuite, _ folder: URL) {
        final class DeadDisk: FileManager {
            let asked = DispatchSemaphore(value: 0), answer = DispatchSemaphore(value: 0)
            override func attributesOfItem(atPath path: String) throws -> [FileAttributeKey: Any] {
                asked.signal()
                answer.wait()
                throw CocoaError(.fileReadNoSuchFile)
            }
        }
        let disk = DeadDisk(), moves = FileMovesUnderWay(), quit = DispatchSemaphore(value: 0)
        moves.begin()
        DispatchQueue.global().async { _ = moves.reserveDestination(for: "a", in: folder, fm: disk) }
        _ = disk.asked.wait(timeout: .now() + 5)
        DispatchQueue.global().async {
            _ = moves.beginTermination()
            quit.signal()
        }
        suite.expect(quit.wait(timeout: .now() + 2) == .success, "a quit does not wait for a disk that does not answer")
        disk.answer.signal()
        moves.end()
    }

    /// Somebody else's folder: it cannot be deleted, or only in part.
    private final class Keeper: FileManager {
        private let losesPart: Bool

        init(losesPart: Bool) { self.losesPart = losesPart }

        override func removeItem(at url: URL) throws {
            guard url.deletingLastPathComponent().lastPathComponent == "home" else { return try super.removeItem(at: url) }
            if losesPart { try super.removeItem(at: url.appendingPathComponent("inside/b.txt")) }
            throw CocoaError(.fileWriteNoPermission)
        }
    }

    /// The original goes only after its copy is whole. `acrossDisks` takes the
    /// road between two disks inside one folder.
    private static func toAnotherDisk(_ suite: TestSuite, _ folder: URL) {
        let fm = FileManager.default
        let away = folder.appendingPathComponent("away", isDirectory: true)
        try? fm.createDirectory(at: away, withIntermediateDirectories: true)
        var round = 0
        /// Moves a fresh folder of two files, one of them deeper.
        func attempt(with fm: FileManager = .default, refusal: (Error) -> Void = { _ in },
                     before: (URL) -> Void = { _ in },
                     _ copy: ((URL, URL) throws -> Void)? = nil) -> (moved: Bool, source: URL, destination: URL) {
            round += 1
            let source = folder.appendingPathComponent("home/\(round)", isDirectory: true)
            write("one", source.appendingPathComponent("a.txt"))
            write("three", source.appendingPathComponent("inside/b.txt"))
            before(source)
            let destination = away.appendingPathComponent("\(round)", isDirectory: true)
            do {
                try CutPasteTransfer.move(source, to: destination, fm: fm, acrossDisks: true, copy: copy)
                return (true, source, destination)
            } catch {
                refusal(error)
                return (false, source, destination)
            }
        }
        func text(_ url: URL, _ name: String) -> String? {
            try? String(contentsOf: url.appendingPathComponent(name), encoding: .utf8)
        }
        func whole(_ url: URL) -> Bool { text(url, "a.txt") == "one" && text(url, "inside/b.txt") == "three" }

        let good = attempt()
        suite.expect(good.moved && whole(good.destination) && !fm.fileExists(atPath: good.source.path),
                     "a folder arrives whole at another disk and leaves its place")

        for (name, damage) in [("missing", { (url: URL) in try fm.removeItem(at: url) }),
                               ("cut short", { (url: URL) in try Data("th".utf8).write(to: url) })] {
            let short = attempt { source, destination in
                try fm.copyItem(at: source, to: destination)
                try damage(destination.appendingPathComponent("inside/b.txt"))
            }
            suite.expect(!short.moved && whole(short.source) && !fm.fileExists(atPath: short.destination.path),
                         "with a file \(name) at the other side, the original stays and the bad copy goes")
        }

        let saved = attempt { source, destination in
            try fm.copyItem(at: source, to: destination)
            write("new", source.appendingPathComponent("inside/new.txt"))
        }
        suite.expect(!saved.moved && whole(saved.source) && text(saved.source, "inside/new.txt") == "new"
                     && !fm.fileExists(atPath: saved.destination.path),
                     "something saved into the folder on its way is not deleted with it")

        let noted = attempt { source, destination in
            try fm.copyItem(at: source, to: destination)
            write("x", source.appendingPathComponent(".DS_Store"))
        }
        suite.expect(noted.moved, "Finder's own notes do not stop a move")

        // A USB stick keeps attributes in files of their own, which a Mac disk
        // does not. Any other file with such a name is somebody's file.
        for (name, start, isMoved) in [("inside/._b.txt", "\u{0}\u{5}\u{16}\u{7}", true),
                                       ("inside/._gone", "\u{0}\u{5}\u{16}\u{7}", true), ("inside/._b.txt", "mine", false)] {
            let stick = attempt(before: { write(start + " tags", $0.appendingPathComponent(name)) }) { source, destination in
                try fm.copyItem(at: source, to: destination)
                try? fm.removeItem(at: destination.appendingPathComponent(name))
            }
            suite.expect(stick.moved == isMoved && whole(isMoved ? stick.destination : stick.source),
                         "attributes kept apart on a USB stick do not stop a move, and a real file does (\(name))")
        }

        let full = attempt { source, destination in
            write("one", destination.appendingPathComponent("a.txt"))
            chflags(destination.appendingPathComponent("a.txt").path, UInt32(UF_IMMUTABLE))
            throw CocoaError(.fileWriteOutOfSpace)
        }
        suite.expect(!full.moved && whole(full.source) && !fm.fileExists(atPath: full.destination.path),
                     "a full disk keeps the original and no half copy, not even a locked one")

        // That half copy was locked against removal and may still be there:
        // unlock it so the temporary folder goes when this test ends.
        chflags(full.destination.appendingPathComponent("a.txt").path, 0)

        let taken = attempt { _, destination in
            write("theirs", destination.appendingPathComponent("a.txt"))
            throw CocoaError(.fileWriteFileExists)
        }
        suite.expect(!taken.moved && whole(taken.source) && text(taken.destination, "a.txt") == "theirs",
                     "a name taken by somebody else at the last moment is left alone")

        for losesPart in [false, true] {
            let keeper = Keeper(losesPart: losesPart)
            var refusal: Error?
            let kept = attempt(with: keeper, refusal: { refusal = $0 })
            let asksPassword = refusal.map(CutPastePrivilegeSupport.needsPrivileges) == true
            suite.expect(!kept.moved && asksPassword == !losesPart
                         && (losesPart ? whole(kept.destination)
                             : whole(kept.source) && !fm.fileExists(atPath: kept.destination.path)),
                         losesPart ? "an original that goes only in part leaves the whole copy where it is"
                             : "an original that may not go keeps its place, and the name stays free to try with a password")
        }

        let paste = (try? String(contentsOfFile: "Sources/RyzenStatus/Services/Finder/FinderCutPaste.swift", encoding: .utf8)) ?? ""
        suite.expect(paste.contains("CutPasteTransfer.move(") && !paste.contains("fm.moveItem("),
                     "a paste in Finder takes this road")

        let pulled = attempt { source, destination in
            try fm.copyItem(at: source, to: destination)
            try fm.removeItem(at: source)
        }
        suite.expect(!pulled.moved && whole(pulled.destination), "if the original disappears, what arrived is kept")
    }
}
