// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Darwin
import Foundation

/// Takes one file or folder to its new place. Inside a disk that is a rename.
/// To another disk it is a copy, and the original goes only once everything in
/// it is at the other side and nothing in it changed meanwhile: something
/// saved into a folder on its way would otherwise be deleted with it.
enum CutPasteTransfer {
    struct Incomplete: Error {}

    typealias Step = (_ source: URL, _ destination: URL) throws -> Void

    static func move(_ source: URL, to destination: URL, fm: FileManager = .default,
                     acrossDisks: Bool? = nil, copy: Step? = nil) throws {
        guard acrossDisks ?? isAcrossDisks(source, destination) else {
            try fm.moveItem(at: source, to: destination)
            return
        }
        // What cannot be read here may still be moved with a password.
        guard let before = inventory(source) else { throw CocoaError(.fileReadNoPermission) }
        do {
            try copy?(source, destination) ?? fm.copyItem(at: source, to: destination)
        } catch {
            // The name was taken by somebody else: what is there is not ours.
            if (error as? CocoaError)?.code != .fileWriteFileExists { discardCopy(destination, of: source, fm: fm) }
            throw error
        }
        guard let copied = inventory(destination), before.allSatisfy({ copied[$0.key]?.holds($0.value) == true }),
              inventory(source) == before else {
            discardCopy(destination, of: source, fm: fm)
            throw Incomplete()
        }
        do {
            try fm.removeItem(at: source)
        } catch {
            // Another move of the same file finished first. This copy is whole.
            if isGone(source) { return }
            // Untouched, it can still be moved with a password, and that needs
            // the name free. With part of it gone, the copy is the whole one.
            guard inventory(source) == before else { throw Incomplete() }
            discardCopy(destination, of: source, fm: fm)
            throw error
        }
    }

    /// An unfinished copy goes away only while the original can be seen. If
    /// its disk was pulled out, what arrived is all there is.
    private static func discardCopy(_ copy: URL, of source: URL, fm: FileManager) {
        guard inventory(source) != nil, !isGone(copy) else { return }
        guard (try? fm.removeItem(at: copy)) == nil else { return }
        // Locked files are copied locked.
        walk(copy) { path, info in
            if info.st_flags & UInt32(UF_IMMUTABLE) != 0 { lchflags(path, info.st_flags & ~UInt32(UF_IMMUTABLE)) }
        }
        try? fm.removeItem(at: copy)
    }

    /// Unknown disks count as one, and `moveItem` finds out by itself.
    private static func isAcrossDisks(_ source: URL, _ destination: URL) -> Bool {
        var from = stat(), to = stat()
        guard lstat(source.path, &from) == 0,
              stat(destination.deletingLastPathComponent().path, &to) == 0 else { return false }
        return from.st_dev != to.st_dev
    }

    private static func isGone(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) != 0 && errno == ENOENT
    }

    struct Entry: Equatable {
        let kind: mode_t
        /// Files only: a folder's size and date are its disk's business.
        let size: off_t
        let modified: Int
        let modifiedNanoseconds: Int

        init(_ info: stat) {
            kind = info.st_mode & S_IFMT
            let isFile = kind == S_IFREG
            size = isFile ? info.st_size : 0
            modified = isFile ? info.st_mtimespec.tv_sec : 0
            modifiedNanoseconds = isFile ? info.st_mtimespec.tv_nsec : 0
        }

        /// Dates are left out: some disks keep them only to the second or two.
        func holds(_ original: Entry) -> Bool { kind == original.kind && size == original.size }
    }

    /// Everything in a file or folder by its path inside it, or nil when some
    /// of it cannot be read. Finder's own notes come and go on their own.
    static func inventory(_ url: URL) -> [String: Entry]? {
        var entries: [String: Entry] = [:]
        let root = url.path.utf8.count
        let whole = walk(url) { path, info in
            let inside = String(decoding: UnsafeRawBufferPointer(start: path + root, count: strlen(path + root)), as: UTF8.self)
            guard !inside.hasSuffix("/.DS_Store"), !isAttributesFile(path, inside) else { return }
            entries[inside] = Entry(info)
        }
        return whole && !entries.isEmpty ? entries : nil
    }

    /// USB sticks keep a file's tags and other attributes in a "._" file beside
    /// it. On a Mac disk they join their file again, or go if it has none.
    private static func isAttributesFile(_ path: UnsafePointer<CChar>, _ inside: String) -> Bool {
        guard (inside as NSString).lastPathComponent.hasPrefix("._") else { return false }
        let file = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard file >= 0 else { return false }
        defer { close(file) }
        var start = [UInt8](repeating: 0, count: 4)
        return read(file, &start, 4) == 4 && start == [0x00, 0x05, 0x16, 0x07]
    }

    @discardableResult
    private static func walk(_ url: URL, _ visit: (UnsafePointer<CChar>, stat) -> Void) -> Bool {
        guard let path = strdup(url.path) else { return false }
        defer { free(path) }
        var roots: [UnsafeMutablePointer<CChar>?] = [path, nil]
        guard let tree = fts_open(&roots, FTS_PHYSICAL | FTS_NOCHDIR, nil) else { return false }
        defer { fts_close(tree) }
        while true {
            errno = 0
            guard let entry = fts_read(tree) else { return errno == 0 }
            switch Int32(entry.pointee.fts_info) {
            case FTS_DP: continue
            case FTS_ERR, FTS_DNR, FTS_NS: return false
            default: visit(entry.pointee.fts_path, entry.pointee.fts_statp.pointee)
            }
        }
    }
}
