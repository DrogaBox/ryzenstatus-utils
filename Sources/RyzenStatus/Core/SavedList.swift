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
        let decoder = JSONDecoder()
        if let items = try? decoder.decode([Item].self, from: data) { return items }
        return (try? decoder.decode([Entry<Item>].self, from: data))?.compactMap(\.value)
    }

    /// The same entries, with the JSON of each one `decode` leaves out,
    /// untouched. A healthy list is still decoded only once.
    static func read<Item: Decodable>(_ type: Item.Type, from data: Data) -> (items: [Item], unreadable: [Any])? {
        let decoder = JSONDecoder()
        if let items = try? decoder.decode([Item].self, from: data) { return (items, []) }
        guard let entries = try? decoder.decode([Entry<Item>].self, from: data),
              let raw = (try? JSONSerialization.jsonObject(with: data)) as? [Any],
              raw.count == entries.count
        else { return nil }
        return (entries.compactMap(\.value), zip(raw, entries).filter { $0.1.value == nil }.map(\.0))
    }

    /// Encodes `items`, followed by what this version cannot read in `stored`,
    /// the list they replace. When that is not a list, it is kept in `aside`.
    static func encode<Item: Codable>(_ items: [Item], replacing stored: Data?,
                                      aside: @autoclosure () -> SavedListAside? = nil) -> Data? {
        guard let encoded = try? JSONEncoder().encode(items) else { return nil }
        guard let stored, !stored.isEmpty else { return encoded }
        guard let kept = read(Item.self, from: stored)?.unreadable else {
            aside()?.keep(stored)
            return encoded
        }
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
