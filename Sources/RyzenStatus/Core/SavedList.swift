// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// A list the person made, saved as one JSON array.
///
/// Decoding the array in one call lets a single entry this version cannot read
/// (one that a newer version wrote, or a damaged one) turn the whole list into
/// an empty one, and the next save writes that over the original. Here every
/// entry stands on its own, and the ones left out are carried through each
/// save, so they are still there for a version that can read them.
enum SavedList {
    private struct Entry<Item: Decodable>: Decodable {
        let value: Item?

        init(from decoder: Decoder) throws {
            value = try? Item(from: decoder)
        }
    }

    /// The entries this version can read, in order. Nil when the data is not
    /// a list at all. A healthy list costs what it did before.
    static func decode<Item: Decodable>(_ type: Item.Type, from data: Data) -> [Item]? {
        read(type, from: data)?.items
    }

    /// What a saved list gives back.
    struct Reading<Item> {
        var items: [Item] = []
        /// The JSON of each entry this version cannot read, untouched.
        var unreadable: [Any] = []
        /// The entries that are not even JSON, as they were found. Written back
        /// among the others they would spoil the list, so they wait aside. So
        /// does one with a number too large to be written: it reads as
        /// infinity, and asking for its JSON ends the app.
        var damaged: Data?
    }

    /// The same entries, with each one `decode` leaves out. A healthy list is
    /// still decoded only once.
    static func read<Item: Decodable>(_ type: Item.Type, from data: Data) -> Reading<Item>? {
        let decoder = JSONDecoder()
        if let items = try? decoder.decode([Item].self, from: data) { return Reading(items: items) }
        guard let raw = (try? JSONSerialization.jsonObject(with: data)) as? [Any],
              let entries = try? decoder.decode([Entry<Item>].self, from: data),
              raw.count == entries.count
        else { return salvage(type, from: data) }
        let unreadable = zip(raw, entries).filter { $0.1.value == nil }.map(\.0)
        guard unreadable.isEmpty || JSONSerialization.isValidJSONObject(unreadable)
        else { return salvage(type, from: data) }
        return Reading(items: entries.compactMap(\.value), unreadable: unreadable)
    }

    /// One wrong byte, or a file cut short, and the array is not JSON any
    /// more. Its entries are read one by one. They are cut apart where one
    /// object ends and the next begins: inside a text those bytes cannot
    /// follow each other, because its quotes are escaped. Nil when no entry
    /// is left.
    private static func salvage<Item: Decodable>(_ type: Item.Type, from data: Data) -> Reading<Item>? {
        let boundary = Data("},{\"".utf8)
        guard data.starts(with: Data("[{\"".utf8)) else { return nil }
        var reading = Reading<Item>()
        var damaged: [Data] = []
        let decoder = JSONDecoder()
        var start = data.startIndex + 1
        while start < data.endIndex {
            let next = data.range(of: boundary, in: start..<data.endIndex)
            var piece = Data(data[start..<(next.map { $0.lowerBound + 1 } ?? data.endIndex)])
            if next == nil, piece.last == 0x5D { piece.removeLast() }
            if let item = try? decoder.decode(Item.self, from: piece) {
                reading.items.append(item)
            } else if let raw = (try? JSONSerialization.jsonObject(with: piece)) as? [String: Any],
                      JSONSerialization.isValidJSONObject(raw) {
                reading.unreadable.append(raw)
            } else {
                damaged.append(piece)
            }
            start = next.map { $0.lowerBound + 2 } ?? data.endIndex
        }
        guard !reading.items.isEmpty || !reading.unreadable.isEmpty else { return nil }
        if !damaged.isEmpty {
            var list = Data("[".utf8)
            for (index, piece) in damaged.enumerated() {
                if index > 0 { list.append(Data(",".utf8)) }
                list.append(piece)
            }
            list.append(Data("]".utf8))
            reading.damaged = list
        }
        return reading
    }

    /// Encodes `items`, followed by what this version cannot read in `stored`,
    /// the list they replace. What is not JSON in it, or all of it when it is
    /// not a list, is kept in `aside`.
    static func encode<Item: Codable>(_ items: [Item], replacing stored: Data?,
                                      aside: @autoclosure () -> SavedListAside? = nil) -> Data? {
        guard let encoded = try? JSONEncoder().encode(items) else { return nil }
        guard let stored, !stored.isEmpty else { return encoded }
        guard let reading = read(Item.self, from: stored) else {
            aside()?.keep(stored)
            return encoded
        }
        if let damaged = reading.damaged { aside()?.keep(damaged) }
        let kept = reading.unreadable
        guard !kept.isEmpty else { return encoded }
        guard let readable = (try? JSONSerialization.jsonObject(with: encoded)) as? [Any] else { return nil }
        return try? JSONSerialization.data(withJSONObject: readable + kept)
    }
}

/// A saved list that cannot be read as a list, moved out of the way of the
/// next save instead of being lost under it. Files wait beside the original,
/// readable by the owner alone, and an earlier one is never replaced.
struct SavedListAside {
    /// The file whose damaged copies this keeps, whether or not it exists.
    let original: URL

    /// For a list whose place is the preferences: what waits is still a file.
    static func privateFile(_ name: String) -> SavedListAside? {
        PrivateFileStore.containerURL.map { SavedListAside(original: $0.appendingPathComponent(name)) }
    }

    private var prefix: String { original.deletingPathExtension().lastPathComponent + ".unreadable" }

    var files: [URL] {
        let folder = original.deletingLastPathComponent()
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { $0.hasPrefix(prefix) }.sorted().map { folder.appendingPathComponent($0) }
    }

    private var freeURL: URL {
        let folder = original.deletingLastPathComponent()
        let taken = Set(files.map(\.lastPathComponent))
        let names = (1...).lazy.map { number in
            number == 1 ? "\(prefix).json" : "\(prefix)-\(number).json"
        }
        return folder.appendingPathComponent(names.first { !taken.contains($0) } ?? "\(prefix).json")
    }

    /// Moves the original itself. False when there is nothing to move.
    @discardableResult
    func takeOriginal() -> Bool {
        guard (try? FileManager.default.attributesOfItem(atPath: original.path)) != nil else { return false }
        return (try? FileManager.default.moveItem(at: original, to: freeURL)) != nil
    }

    /// Keeps a list that was saved somewhere else. The same one is kept once.
    @discardableResult
    func keep(_ data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        if files.contains(where: { (try? Data(contentsOf: $0)) == data }) { return true }
        return PrivateFileStore.createDirectory(at: original.deletingLastPathComponent())
            && PrivateFileStore.write(data, to: freeURL)
    }

    func discard(where matches: (URL) -> Bool = { _ in true }) {
        for file in files where matches(file) { try? FileManager.default.removeItem(at: file) }
    }
}
