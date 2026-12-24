// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// A saved copy this version cannot read. It stays in the history file, with
/// its image on disk, until a version that can read it opens the history, the
/// person clears the history, or it grows older than the history keeps.
struct ClipboardUnreadableEntry: Equatable {
    /// Written into an entry whose own date cannot be read, so that it grows
    /// old too. Every version skips keys it does not know.
    private static let sinceKey = "unreadableSince"

    let data: Data
    let imageFile: String?
    let isPinned: Bool
    let date: Date

    static func entries(_ unreadable: [Any], now: Date = Date()) -> [Self] {
        unreadable.compactMap { raw in
            // Anything but an object never was a copy.
            guard var fields = raw as? [String: Any] else { return nil }
            // One ahead of the clock was written in some other unit.
            let date = [fields["copiedAt"], fields[sinceKey]].compactMap { $0 as? Double }
                .map(Date.init(timeIntervalSinceReferenceDate:))
                .first { $0 <= now.addingTimeInterval(86_400) }
            if date == nil { fields[sinceKey] = now.timeIntervalSinceReferenceDate }
            guard let data = try? JSONSerialization.data(withJSONObject: fields) else { return nil }
            let pinned = fields["pinnedAt"].map { !($0 is NSNull) } ?? false
            return Self(data: data, imageFile: fields["imageFile"] as? String, isPinned: pinned, date: date ?? now)
        }
    }

    /// The same rule as for the copies the person sees: pinned ones stay, and
    /// zero days means forever.
    static func retained(_ entries: [Self], retentionDays: Int, now: Date = Date()) -> [Self] {
        guard retentionDays > 0 else { return entries }
        return entries.filter { $0.isPinned || now.timeIntervalSince($0.date) <= Double(retentionDays) * 86_400 }
    }
}

extension SavedListAside {
    /// A history that waits here is private text, so it does not outlive what
    /// the history keeps. The file still has the date of its last save.
    func expire(retentionDays: Int, now: Date = Date()) {
        guard retentionDays > 0 else { return }
        discard { file in
            guard let saved = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate]
                    as? Date else { return false }
            return now.timeIntervalSince(saved) > Double(retentionDays) * 86_400
        }
    }

    /// The images a waiting history names. It cannot be read as a list, but
    /// the names can still be found in it, so only real orphans are swept.
    var imageFiles: Set<String> {
        var names = Set<String>()
        for file in files {
            guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { continue }
            var searched = data.startIndex
            while let ending = data.range(of: Data(".png".utf8), in: searched..<data.endIndex) {
                searched = ending.upperBound
                // The store names every image with a UUID, 36 characters.
                guard ending.lowerBound - data.startIndex >= 36 else { continue }
                let name = String(decoding: data[(ending.lowerBound - 36)..<ending.lowerBound], as: UTF8.self)
                if UUID(uuidString: name) != nil { names.insert(name + ".png") }
            }
        }
        return names
    }
}
