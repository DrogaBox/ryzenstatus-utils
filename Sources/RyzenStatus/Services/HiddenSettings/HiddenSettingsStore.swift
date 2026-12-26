// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Darwin
import Foundation

/// Where the hidden settings keep what has to go back: a file of their own,
/// not a preference. macOS says that a preference was saved up to fifteen
/// seconds before it is on the disk, and goes on giving the new value to the
/// app that wrote it when it can never be written, on a full disk or in a
/// locked file. Nothing may change on the word of that.
struct HiddenSettingsStore {
    /// `Tools/uninstall.sh` looks for it too.
    static let fileName = "hidden-settings.plist"
    static let live = HiddenSettingsStore(
        url: PrivateFileStore.containerURL?.appendingPathComponent(fileName, isDirectory: false))

    let url: URL?
    /// Writes the whole file or nothing, and answers once the drive has it.
    var write: (Data, URL) -> Bool = { PrivateFileStore.write($0, to: $1) && flush($1) }

    /// Nil without a file. One that cannot be read comes back as something
    /// that is no journal, so it never passes for one with nothing in it.
    func load() -> Any? {
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let data = try? Data(contentsOf: url),
              let saved = try? PropertyListSerialization.propertyList(from: data, format: nil) else { return Data() }
        return saved
    }

    /// True only once the disk has it. Nil takes the file away, but only
    /// when the disk takes writes: on one that does not, what went back may
    /// not have reached it either, and what is saved is still needed.
    func save(_ fields: [String: Any]?) -> Bool {
        guard let url else { return false }
        if fields == nil, !FileManager.default.fileExists(atPath: url.path) { return true }
        let fields = fields ?? [:]
        let saved = fields.isEmpty ? HiddenSettingsJournal.empty : fields
        guard PrivateFileStore.createDirectory(at: url.deletingLastPathComponent()),
              let data = try? PropertyListSerialization.data(fromPropertyList: saved, format: .binary, options: 0),
              write(data, url), HiddenSettingsSupport.isExactly(load(), saved) else { return false }
        if fields.isEmpty { try? FileManager.default.removeItem(at: url) }
        return true
    }

    /// Out of the cache of the drive too, so a power cut cannot leave the
    /// change of macOS without the way back.
    private static func flush(_ url: URL) -> Bool {
        let file = open(url.path, O_RDONLY | O_CLOEXEC)
        guard file >= 0 else { return false }
        defer { close(file) }
        // Some network volumes only know the second one.
        return fcntl(file, F_FULLFSYNC) == 0 || fsync(file) == 0
    }
}
