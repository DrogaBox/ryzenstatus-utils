// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// The moves a ⌘V has started. They are apart from the files cut and still
/// waiting for theirs, so another ⌘X while a big folder is on its way to
/// another disk neither hides that move nor loses how it ended.
struct CutPasteMoves {
    typealias Item = FinderCutPaste.MarkedItem
    typealias Progress = FinderCutPaste.MoveProgress
    typealias Result = FinderCutPaste.MoveResult

    struct Move: Equatable {
        let id: Int
        let items: [Item]
        /// The pasteboard's change count of the cut it comes from.
        let clipboard: Int
        /// False until Finder has said where the files go.
        var isUnderWay = false
        var progress: Progress?
    }

    private(set) var all: [Move] = []
    private var lastID = 0

    var isEmpty: Bool { all.isEmpty }
    var items: [Item] { all.first?.items ?? [] }
    var progress: Progress? { all.lazy.compactMap(\.progress).first }

    /// While a move owns the pasteboard, another ⌘V of the same files must not
    /// reach Finder, which would copy what is being moved.
    func owns(clipboard: Int) -> Bool { all.contains { $0.clipboard == clipboard } }

    mutating func add(_ items: [Item], clipboard: Int) -> Int {
        lastID += 1
        all.append(Move(id: lastID, items: items, clipboard: clipboard))
        return lastID
    }

    /// Finder has said where. Nil when the move was given up meanwhile, or
    /// when something copied since the cut replaced it.
    mutating func start(_ id: Int, clipboard: Int) -> [URL]? {
        guard let index = all.firstIndex(where: { $0.id == id }) else { return nil }
        guard all[index].clipboard == clipboard else {
            all.remove(at: index)
            return nil
        }
        all[index].isUnderWay = true
        return all[index].items.map(\.url)
    }

    /// False for a move that is already over: a last sample can arrive late.
    mutating func report(_ progress: Progress, for id: Int) -> Bool {
        guard let index = all.firstIndex(where: { $0.id == id }) else { return false }
        all[index].progress = progress
        return true
    }

    mutating func end(_ id: Int) -> Move? {
        guard let index = all.firstIndex(where: { $0.id == id }) else { return nil }
        return all.remove(at: index)
    }

    /// Files already on their way arrive and are told of; the rest stay where
    /// they are.
    mutating func giveUpPending() { all.removeAll { !$0.isUnderWay } }

    /// Two moves that end together are told of together, so that a failure of
    /// the first is not covered by the second.
    static func result(_ shown: Result?, moved: Int, failed: Int) -> Result {
        Result(moved: (shown?.moved ?? 0) + moved, failed: (shown?.failed ?? 0) + failed)
    }
}

/// Files being moved, for a quit that has to wait for them, and the names they
/// are about to take, so two moves into one folder never choose the same one.
/// Used from the threads that move.
final class FileMovesUnderWay: @unchecked Sendable {
    let group = DispatchGroup()
    private let lock = NSLock()
    private var count = 0
    private var stopping = false
    /// Apart from `lock`: looking for a free name asks the disk, and a quit
    /// must not wait on the main thread for one that does not answer.
    private let namesLock = NSLock()
    private var takenPaths: Set<String> = []

    var isStopping: Bool { lock.withLock { stopping } }

    func begin() {
        group.enter()
        lock.withLock { count += 1 }
    }

    func end() {
        lock.withLock { count -= 1 }
        group.leave()
    }

    /// The app is going: the file on its way arrives and no other one starts.
    /// True when there is one to wait for.
    func beginTermination() -> Bool {
        lock.withLock {
            stopping = true
            return count > 0
        }
    }

    /// Appends " 2", " 3"… before the extension when a name already exists,
    /// matching how Finder de-duplicates. The name is this move's until
    /// `release`.
    func reserveDestination(for name: String, in dir: URL, fm: FileManager = .default) -> URL {
        namesLock.withLock {
            func isFree(_ url: URL) -> Bool {
                // A link that leads nowhere has the name all the same.
                !takenPaths.contains(url.path.lowercased())
                    && (try? fm.attributesOfItem(atPath: url.path)) == nil
            }
            let base = (name as NSString).deletingPathExtension
            let ext = (name as NSString).pathExtension
            var candidate = dir.appendingPathComponent(name)
            var n = 2
            while !isFree(candidate) {
                candidate = dir.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
                n += 1
            }
            takenPaths.insert(candidate.path.lowercased())
            return candidate
        }
    }

    func release(_ url: URL) { namesLock.withLock { _ = takenPaths.remove(url.path.lowercased()) } }
}
