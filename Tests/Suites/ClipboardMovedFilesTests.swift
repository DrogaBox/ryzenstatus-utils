// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// The history follows the files that Finder Cut/Paste moves.
enum ClipboardMovedFilesTests {
    static func run(_ suite: TestSuite) {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("RyzenStatusTests.\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        rows(suite)
        destination(suite, folder)
        history(suite, folder)
    }

    private static func rows(_ suite: TestSuite) {
        var row = ClipboardHistoryEntry(text: "", kind: .files,
                                        filePaths: ["/work/a/one.txt", "/work/ab/two.txt", "/work/three.txt"])
        suite.expect(row.relocateFiles([("/work/a", "/moved/a"), ("/work/three.txt", "/moved/three 2.txt")])
                     && row.filePaths == ["/moved/a/one.txt", "/work/ab/two.txt", "/moved/three 2.txt"],
                     "a file follows its own move and its folder's, not one whose name only starts the same")
        suite.expect(!row.relocateFiles([("/work/a", "/moved/a")]), "a move of other files changes nothing")
        var text = ClipboardHistoryEntry(text: "/work/a/one.txt")
        suite.expect(!text.relocateFiles([("/work/a", "/moved/a")]) && text.text == "/work/a/one.txt",
                     "copied text that looks like a path stays as it is")
    }

    private static func destination(_ suite: TestSuite, _ folder: URL) {
        let file = folder.appendingPathComponent("note.txt"), into = folder.appendingPathComponent("into", isDirectory: true)
        try? FileManager.default.createDirectory(at: into, withIntermediateDirectories: true)
        try? Data("new".utf8).write(to: file)
        try? Data("old".utf8).write(to: into.appendingPathComponent("note.txt"))
        guard case .moved(let placed) = FinderCutPaste.move(file, into: into, names: FileMovesUnderWay()) else {
            return suite.expect(false, "the file is moved")
        }
        suite.expect(placed.lastPathComponent != "note.txt" && (try? Data(contentsOf: placed)) == Data("new".utf8),
                     "a move says the name the file got when another had it")
    }

    private static func history(_ suite: TestSuite, _ folder: URL) {
        let store = folder.appendingPathComponent("ClipboardHistory.json")
        let copied = Date(timeIntervalSinceReferenceDate: 790_000_000)
        let pinned = ClipboardHistoryEntry(text: "", copiedAt: copied, pinnedAt: copied, kind: .files,
                                           filePaths: ["/pics/album/trip.jpg"], note: "summer")
        let other = ClipboardHistoryEntry(text: "", kind: .files, filePaths: ["/pics/album2/other.jpg"])
        try? ClipboardHistoryEditing.encodedHistory([pinned, other])?.data.write(to: store)
        let service = ClipboardHistoryService(storeURL: store)
        service.noteMovedFiles([("/pics/album", "/archive/album")])
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        service.flushBeforeTermination()
        let reopened = ClipboardHistoryService(storeURL: store).entries
        let moved = reopened.first { $0.id == pinned.id }
        suite.expect(moved?.filePaths == ["/archive/album/trip.jpg"] && moved?.pinnedAt == copied
                     && moved?.copiedAt == copied && moved?.note == "summer",
                     "the row keeps its pin, note and time, and the next launch finds the new place")
        suite.expect(reopened.first { $0.id == other.id }?.filePaths == ["/pics/album2/other.jpg"],
                     "the other rows stay as they were")
    }
}
