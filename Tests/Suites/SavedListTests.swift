// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// One saved entry that cannot be read must not take the others with it, nor
/// be lost at the next save: snippets, the Command Bar's places and the
/// clipboard history.
enum SavedListTests {
    static func run(_ suite: TestSuite) {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ryzenstatus-lists-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        snippets(suite, folder)
        links(suite)
        damagedEntries(suite, folder.appendingPathComponent("snippets", isDirectory: true))
        unreadableCopies(suite)
        damagedCopy(suite, folder.appendingPathComponent("copy", isDirectory: true))
        history(suite, folder.appendingPathComponent("history", isDirectory: true))
        damagedHistory(suite, folder.appendingPathComponent("damaged", isDirectory: true))
        oldPreferences(suite, folder.appendingPathComponent("old", isDirectory: true))
    }

    private static func objects(_ data: Data?) -> [[String: Any]] {
        data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [[String: Any]] ?? []
    }

    // MARK: Snippets and places

    private static func snippets(_ suite: TestSuite, _ folder: URL) {
        var first = TextSnippet(), last = TextSnippet()
        (first.name, first.trigger, first.replacement) = ("First", ";a", "alpha")
        (last.name, last.trigger, last.replacement) = ("Last", ";z", "omega")
        let whole = TextSnippetSupport.encode([first, last])
        suite.expect(TextSnippetSupport.decode(whole) == [first, last], "a healthy list reads back as it was")

        var raw = objects(whole)
        raw.insert(["id": UUID().uuidString, "name": "New", "trigger": ";n", "replacement": "nu",
                    "expansion": "onDoubleTap", "enabled": true, "extra": 9_007_199_254_740_993], at: 1)
        let mixed = try? JSONSerialization.data(withJSONObject: raw)
        suite.expect(TextSnippetSupport.decode(mixed) == [first, last],
                     "a snippet of an unknown kind leaves the others in place")

        first.enabled = false
        let saved = TextSnippetSupport.encode([first], replacing: mixed)
        suite.expect(TextSnippetSupport.decode(saved) == [first], "the next save has the person's change")
        let kept = objects(saved).first { $0["name"] as? String == "New" }
        suite.expect(kept?["expansion"] as? String == "onDoubleTap"
                        && (kept?["extra"] as? NSNumber)?.int64Value == 9_007_199_254_740_993,
                     "and the snippet it could not read, untouched")
        let again = TextSnippetSupport.encode([], replacing: saved)
        suite.expect(objects(again).count == 1, "save after save")
        suite.expect(objects(TextSnippetSupport.encode([first], replacing: whole)).count == 1,
                     "a healthy list carries nothing along: a removed snippet is gone")

        let backup = { (data: Data?) in
            SettingsBackupSupport.configOverrides(from: [DefaultsKey.textSnippets: data ?? Data()])[DefaultsKey.textSnippets] != nil
        }
        suite.expect(backup(mixed) && backup(whole) && backup(Data("[]".utf8)),
                     "a backup with one such snippet is still restored")
        suite.expect(!backup(again) && !backup(Data("{}".utf8)), "one with nothing to read is not")

        // Not a list at all.
        let aside = SavedListAside(original: folder.appendingPathComponent("TextSnippets.json"))
        let damaged = Data(#"{"version":2,"snippets":[]}"#.utf8)
        for _ in 1...2 { _ = SavedList.encode([first], replacing: damaged, aside: aside) }
        suite.expect(aside.files.map(\.lastPathComponent) == ["TextSnippets.unreadable.json"]
                        && (try? Data(contentsOf: aside.files[0])) == damaged,
                     "saved data that is no list is kept in a file, once")
        _ = SavedList.encode([first], replacing: Data("[".utf8), aside: aside)
        suite.expect(aside.files.count == 2, "a second one does not replace it")
        let mode = (try? FileManager.default.attributesOfItem(atPath: aside.files[0].path))?[.posixPermissions]
        suite.expect((mode as? NSNumber)?.intValue == 0o600, "and only the owner reads it")
        _ = SavedList.encode([first], replacing: mixed, aside: aside)
        _ = SavedList.encode([first], replacing: Data(), aside: aside)
        suite.expect(aside.files.count == 2, "a list with an entry nobody reads, or none, needs no file")
    }

    private static func links(_ suite: TestSuite) {
        let mixed = Data(#"[{"name":"Docs","destination":"https://example.com"},{"name":"New","kind":"workspace","destination":"x"}]"#.utf8)
        let links = CommandBarLinks.decode(mixed)
        suite.expect(links.map(\.name) == ["Docs"], "a place of an unknown kind leaves the others in place")
        let saved = CommandBarLinks.encode(links, replacing: mixed)
        suite.expect(CommandBarLinks.decode(saved) == links && objects(saved).contains { $0["kind"] as? String == "workspace" },
                     "and outlives the next save")
    }

    /// Changes the bytes of `text`, which is in `data` once.
    private static func damage(_ data: Data, _ text: String, _ bytes: [UInt8]) -> Data {
        var data = data
        if let found = data.range(of: Data(text.utf8)) { data.replaceSubrange(found, with: bytes) }
        return data
    }

    /// One wrong byte is enough for the list to stop being JSON.
    private static func damagedEntries(_ suite: TestSuite, _ folder: URL) {
        let names = ["First", "Bad", "Tricky"]
        let list = names.map { name -> TextSnippet in
            var snippet = TextSnippet()
            (snippet.name, snippet.trigger) = (name, ";" + name)
            // The same bytes that part two entries, in somebody's text.
            snippet.replacement = #"a},{"id":"b"},{"c"#
            return snippet
        }
        let whole = TextSnippetSupport.encode(list) ?? Data()
        for (what, text, bytes) in [("a byte that is no text", "Bad\"", [0xFF, 0x22]), ("a control character", "Bad\"", [0x01, 0x22]),
                                    ("a lost quote", "Bad\"", [0x42, 0x20]), ("half a character", "Bad\"", Array(#"\ud83d""#.utf8)),
                                    ("a lost colon", "\"Bad", [0x3B, 0x42])] as [(String, String, [UInt8])] {
            let damaged = damage(whole, text, bytes)
            let aside = SavedListAside(original: folder.appendingPathComponent("\(UUID().uuidString).json"))
            suite.expect(damaged != whole && TextSnippetSupport.decode(damaged) == [list[0], list[2]],
                         "\(what) leaves the other snippets in place")
            let saved = SavedList.encode([list[0]], replacing: damaged, aside: aside)
            suite.expect(TextSnippetSupport.decode(saved) == [list[0]], "\(what) does not spoil the next save")
            let kept = aside.files.first.flatMap { try? Data(contentsOf: $0) } ?? Data()
            suite.expect(aside.files.count == 1 && kept.range(of: Data(bytes)) != nil && kept.range(of: Data("First".utf8)) == nil,
                         "\(what) waits in a file, without the snippets that can be read")
        }
        // It reads as minus infinity, which cannot be written back.
        let huge = Data(#"[{"name":"Docs","destination":"x"},{"name":1,"size":-1e400}]"#.utf8)
        let aside = SavedListAside(original: folder.appendingPathComponent("huge.json"))
        let saved = SavedList.encode(CommandBarLinks.decode(huge), replacing: huge, aside: aside)
        suite.expect(CommandBarLinks.decode(saved).map(\.name) == ["Docs"]
                        && aside.files.first.flatMap { try? Data(contentsOf: $0) } == Data(#"[{"name":1,"size":-1e400}]"#.utf8),
                     "an entry with a number out of range waits in a file too")
        suite.expect(TextSnippetSupport.decode(whole.dropLast(20)) == Array(list[0...1]), "a list cut short keeps what is whole")
    }

    // MARK: Clipboard history

    /// A history with one wrong byte is still the person's history.
    private static func damagedCopy(_ suite: TestSuite, _ folder: URL) {
        let store = folder.appendingPathComponent("ClipboardHistory.json")
        let aside = SavedListAside(original: store)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var pinned = ClipboardHistoryEntry(text: "pinned")
        pinned.pinnedAt = Date()
        let list = [pinned, ClipboardHistoryEntry(text: "broken"), ClipboardHistoryEntry(text: "last")]
        let damaged = damage(ClipboardHistoryEditing.encodedHistory(list)?.data ?? Data(), "broken", [0x62, 0xFF, 0x6E])
        try? damaged.write(to: store)

        let service = ClipboardHistoryService(storeURL: store)
        suite.expect(service.entries.map(\.text) == ["pinned", "last"], "a copy with a wrong byte leaves the others in place")
        settle(service)
        let kept = aside.files.first.flatMap { try? Data(contentsOf: $0) } ?? Data()
        suite.expect(aside.files.count == 1 && kept.range(of: Data([0x62, 0xFF, 0x6E])) != nil
                        && kept.range(of: Data("pinned".utf8)) == nil, "it waits in a file, alone")
        suite.expect(objects(try? Data(contentsOf: store)).map { $0["text"] as? String } == ["pinned", "last"],
                     "and the history is written clean at once")
        let reopened = ClipboardHistoryService(storeURL: store)
        settle(reopened)
        suite.expect(reopened.entries == service.entries && aside.files.count == 1, "so the next launch has nothing to mend")
    }

    private static func read(_ data: Data, at date: Date) -> [ClipboardUnreadableEntry] {
        ClipboardUnreadableEntry.entries(SavedList.read(ClipboardHistoryEntry.self, from: data)?.unreadable ?? [],
                                         now: date)
    }

    private static func unreadableCopies(_ suite: TestSuite) {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        func entries(_ json: String, at date: Date) -> [ClipboardUnreadableEntry] {
            read(Data(json.utf8), at: date)
        }
        let old = 800_000_000 - 3 * 86_400
        let found = entries(#"[{"kind":"new","text":"a","copiedAt":\#(old)},{"kind":"new","text":"p","copiedAt":\#(old),"pinnedAt":1},{"kind":"new","text":"d","copiedAt":"yesterday"},{"kind":"new","text":"ms","copiedAt":1794000000000}]"#, at: now)
        suite.expect(found.count == 4 && found.map(\.isPinned) == [false, true, false, false], "four copies are found")
        suite.expect(ClipboardUnreadableEntry.retained(found, retentionDays: 0, now: now) == found,
                     "a history kept forever keeps them all")
        suite.expect(ClipboardUnreadableEntry.retained(found, retentionDays: 1, now: now).count == 3,
                     "past the limit only the pinned one and those with no date stay")
        // Saved and read again five days later.
        let saved = ClipboardHistoryEditing.encodedHistory([], unreadable: found)?.data ?? Data()
        let later = read(saved, at: now.addingTimeInterval(5 * 86_400))
        suite.expect(later.count == 4
                        && ClipboardUnreadableEntry.retained(later, retentionDays: 1,
                                                             now: now.addingTimeInterval(5 * 86_400)).map(\.isPinned) == [true],
                     "one with no date grows old from the day it was first met")
        suite.expect(objects(saved).contains { $0["copiedAt"] as? String == "yesterday" }, "its own date is not touched")
    }

    private static func settle(_ service: ClipboardHistoryService) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        service.flushBeforeTermination()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
    }

    private static func history(_ suite: TestSuite, _ folder: URL) {
        let store = folder.appendingPathComponent("ClipboardHistory.json")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let good = [ClipboardHistoryEntry(text: "one"), ClipboardHistoryEntry(text: "two")]
        var raw = objects(ClipboardHistoryEditing.encodedHistory(good)?.data)
        let copied = Date().timeIntervalSinceReferenceDate
        raw.insert(["id": UUID().uuidString, "kind": "movie", "text": "", "imageFile": "movie.png", "copiedAt": copied], at: 1)
        raw.append(["id": UUID().uuidString, "kind": "movie", "text": "", "imageFile": "pinned.png",
                    "copiedAt": copied, "pinnedAt": copied])
        try? JSONSerialization.data(withJSONObject: raw).write(to: store)

        let service = ClipboardHistoryService(storeURL: store)
        suite.expect(service.entries.map(\.text) == ["one", "two"], "a copy of an unknown kind leaves the others in place")
        suite.expect(service.imageFilesInUse == ["movie.png", "pinned.png"], "and its image is not swept")
        service.remove(service.entries[0])
        settle(service)
        let names = objects(try? Data(contentsOf: store)).map { ($0["imageFile"] ?? $0["text"]) as? String ?? "" }
        suite.expect(Set(names) == ["two", "movie.png", "pinned.png"], "the next save keeps it (\(names))")
        suite.expect(SavedListAside(original: store).files.isEmpty, "a list with one such copy is not set aside")

        let reopened = ClipboardHistoryService(storeURL: store)
        reopened.clearRecent(reopened.recentEntriesSnapshot)
        settle(reopened)
        suite.expect(reopened.imageFilesInUse == ["pinned.png"]
                        && objects(try? Data(contentsOf: store)).map { $0["imageFile"] as? String } == ["pinned.png"],
                     "clearing the history removes it, and leaves one that was pinned")
    }

    private static func damagedHistory(_ suite: TestSuite, _ folder: URL) {
        let store = folder.appendingPathComponent("ClipboardHistory.json")
        let aside = SavedListAside(original: store)
        suite.expect(ClipboardHistoryService(storeURL: store).entries.isEmpty && aside.files.isEmpty,
                     "a first launch sets nothing aside")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = UUID().uuidString + ".png"
        let damaged = Data(#"[{"kind":"image","imageFile":"\#(image)","text":"cut of"#.utf8)
        try? damaged.write(to: store)

        let service = ClipboardHistoryService(storeURL: store)
        suite.expect(service.entries.isEmpty && aside.files.count == 1
                        && (try? Data(contentsOf: aside.files[0])) == damaged,
                     "a damaged history waits in a file of its own")
        suite.expect(service.imageFilesInUse == [image], "with the images it names")
        let reopened = ClipboardHistoryService(storeURL: store)
        suite.expect(reopened.imageFilesInUse == [image] && aside.files.count == 1, "launch after launch")

        aside.expire(retentionDays: 0, now: Date(timeIntervalSinceNow: 900 * 86_400))
        aside.expire(retentionDays: 7, now: Date(timeIntervalSinceNow: 6 * 86_400))
        suite.expect(aside.files.count == 1, "for as long as the history keeps its copies")
        aside.expire(retentionDays: 7, now: Date(timeIntervalSinceNow: 8 * 86_400))
        suite.expect(aside.files.isEmpty, "and no longer")

        try? damaged.write(to: store)
        let cleared = ClipboardHistoryService(storeURL: store)
        cleared.clearRecent([:])
        settle(cleared)
        suite.expect(aside.files.isEmpty && cleared.imageFilesInUse.isEmpty, "clearing the history removes it too")
    }

    /// Histories of the first versions live in the preferences.
    private static func oldPreferences(_ suite: TestSuite, _ folder: URL) {
        let store = folder.appendingPathComponent("ClipboardHistory.json")
        let defaults = UserDefaults.standard
        let key = DefaultsKey.clipboardHistoryEntries
        let before = defaults.data(forKey: key)
        defer { defaults.set(before, forKey: key) }
        let old = Data(#"{"not":"a list"}"#.utf8)
        defaults.set(old, forKey: key)
        let service = ClipboardHistoryService(storeURL: store)
        let files = SavedListAside(original: store).files
        suite.expect(service.entries.isEmpty && files.count == 1 && (try? Data(contentsOf: files[0])) == old,
                     "one that cannot be read is kept before the preferences let it go")

        // A folder that cannot be made at launch and can be made later.
        let blocked = folder.appendingPathComponent("blocked")
        try? Data().write(to: blocked)
        let stuck = ClipboardHistoryService(storeURL: blocked.appendingPathComponent("ClipboardHistory.json"))
        try? FileManager.default.removeItem(at: blocked)
        stuck.clearRecent([:])
        settle(stuck)
        suite.expect(FileManager.default.fileExists(atPath: blocked.appendingPathComponent("ClipboardHistory.json").path)
                        && defaults.data(forKey: key) == old, "and stays there when it could not be kept")
        _ = ClipboardHistoryService(storeURL: blocked.appendingPathComponent("ClipboardHistory.json"))
        let late = SavedListAside(original: blocked.appendingPathComponent("ClipboardHistory.json")).files
        suite.expect(defaults.data(forKey: key) == nil && late.first.flatMap { try? Data(contentsOf: $0) } == old,
                     "until the next launch keeps it")

        defaults.set(ClipboardHistoryEditing.encodedHistory([ClipboardHistoryEntry(text: "old")])?.data, forKey: key)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? Data("[".utf8).write(to: store)
        let moved = ClipboardHistoryService(storeURL: store)
        settle(moved)
        suite.expect(moved.entries.map(\.text) == ["old"] && defaults.data(forKey: key) == nil
                        && SavedListAside(original: store).files.count == 2,
                     "with a damaged file beside it, the one in the preferences is used and moved")
    }
}
