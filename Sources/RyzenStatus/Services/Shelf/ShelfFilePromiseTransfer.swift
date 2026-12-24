// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// Copies each file inside AppKit's coordinated reader, before exposing it to
/// the shelf. Cancellation stops our copies, not the sending application's
/// write; its eventual completion still cleans the private incoming directory.
final class ShelfFilePromiseTransfer {
    struct Result {
        let urls: [URL]
        /// The receiver each URL came from, in the same order.
        let receiverIndices: [Int]
        let failed: Bool
    }

    private let incomingDirectory: URL
    private let storeDirectory: URL
    private let maximumFiles: Int
    private let queue = OperationQueue()
    private let lock = NSLock()
    private var cancelled = false
    private var finished = false
    private var expectedCount: Int?
    private var expectedNames: [[String]] = []
    private var receivedCount = 0
    private var failed = false
    private var copies: [(receiver: Int, url: URL)] = []
    /// Receivers with two ways to the same picture, and how many of the two
    /// can still bring it. Zero once it is here.
    private var racing: [Int: Int] = [:]
    private let completion: (Result) -> Void

    init?(temporaryDirectory: URL, storeDirectory: URL, maximumFiles: Int = Int.max,
          completion: @escaping (Result) -> Void) {
        let incoming = temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        guard PrivateFileStore.createDirectory(at: incoming, container: temporaryDirectory),
              PrivateFileStore.createDirectory(at: storeDirectory) else {
            try? FileManager.default.removeItem(at: incoming)
            return nil
        }
        self.incomingDirectory = incoming
        self.storeDirectory = storeDirectory
        self.maximumFiles = maximumFiles
        self.completion = completion
        queue.name = "com.ryzenstatus.utils.shelf-file-promises"
        queue.qualityOfService = .utility
        queue.maxConcurrentOperationCount = 1
    }

    /// Must run within the drag destination callback. In particular, fileTypes
    /// is not a file count: legacy sources may list a type only once for a batch.
    ///
    /// `promisedItems` are the pasteboard items behind the receivers. Where one
    /// already carries its picture, that copy and the promised file race and the
    /// first to arrive is kept. Nothing here waits for either of them.
    @discardableResult
    func receive(_ receivers: [NSFilePromiseReceiver], promisedItems: [NSPasteboardItem] = [],
                 imageName: String = "Image") -> Bool {
        var expected = 0
        var names: [[String]] = []
        // Without a one-to-one match there is no telling whose picture it is.
        let carried: [(index: Int, type: String)] = promisedItems.count != receivers.count ? []
            : receivers.indices.compactMap { index in
                Self.carriedImageType(promisedItems[index], receiver: receivers[index]).map { (index, $0) }
            }
        lock.withLock { racing = Dictionary(uniqueKeysWithValues: carried.map { ($0.index, 2) }) }
        for (index, receiver) in receivers.enumerated() {
            receiver.receivePromisedFiles(atDestination: incomingDirectory,
                                          options: [:], operationQueue: queue) { [self] url, error in
                var copy: URL?
                if error == nil, isAwaiting(index) {
                    copy = try? copyReceivedFile(url)
                }
                record(copy, receiver: index, failed: error != nil || copy == nil)
            }
            // AppKit supplies the actual names after calling in the promise.
            // A failed request can have no names, but still reports its error.
            let receivedNames = receiver.fileNames
            names.append(receivedNames)
            expected += lock.withLock { racing[index] != nil } ? 1 : max(1, receivedNames.count)
        }
        if expected > maximumFiles { cancel() }
        lock.lock()
        expectedCount = expected
        expectedNames = names
        lock.unlock()
        finishIfReady()
        if !carried.isEmpty { readCarriedImages(carried, in: promisedItems, fallback: imageName) }
        return expected <= maximumFiles
    }

    private static func carriedImageType(_ item: NSPasteboardItem, receiver: NSFilePromiseReceiver) -> String? {
        guard item.types.contains(.init("org.chromium.chromium-initiated-drag")) else { return nil }
        return ShelfPasteboardSupport.chromiumInlineImageType(itemTypes: item.types.map(\.rawValue),
                                                              promisedTypes: receiver.fileTypes)
    }

    /// Off `queue`, where AppKit may be holding its place for a promise that
    /// never comes, and off the main thread, which the browser can keep waiting.
    private func readCarriedImages(_ carried: [(index: Int, type: String)], in items: [NSPasteboardItem],
                                   fallback: String) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            var remainingBytes = 32 * 1024 * 1024
            for (index, type) in carried {
                var url: URL?
                if isAwaiting(index),
                   let image = Self.carriedImage(items[index], type: type, fallback: fallback, limit: remainingBytes),
                   isAwaiting(index) {
                    remainingBytes -= image.data.count
                    url = ShelfPersistenceSupport.writeGeneratedFile(image.data, named: image.name, in: storeDirectory)
                }
                record(url, receiver: index, failed: url == nil)
            }
        }
    }

    private static func carriedImage(_ item: NSPasteboardItem, type: String, fallback: String,
                                     limit: Int) -> (data: Data, name: String)? {
        guard let declared = item.data(forType: .init("com.apple.pasteboard.promised-file-content-type")),
              declared.count <= 1024,
              declared.elementsEqual(type.utf8) || (declared.starts(with: "bplist00".utf8)
                && (try? PropertyListSerialization.propertyList(from: declared, format: nil)) as? String == type),
              let data = item.data(forType: .init(type)), data.count <= limit,
              ShelfPasteboardSupport.matchesInlineImage(data, type: type) else { return nil }
        let source = item.string(forType: .URL).flatMap { $0.utf8.count <= 8192 ? URL(string: $0) : nil }
        return ShelfPasteboardSupport.inlineImageFileName(sourceURL: source, type: type, fallbackBase: fallback)
            .map { (data, $0) }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let abandoned = copies.map(\.url)
        copies.removeAll()
        lock.unlock()
        queue.addOperation { [storeDirectory] in
            Self.discard(abandoned, in: storeDirectory)
        }
    }

    /// Whether a file of this receiver would still be used.
    private func isAwaiting(_ receiver: Int) -> Bool {
        lock.withLock { !cancelled && !finished && racing[receiver] != 0 }
    }

    private func record(_ url: URL?, receiver: Int, failed: Bool) {
        lock.lock()
        if let left = racing[receiver] {
            // The other way already brought it, or can still do it.
            guard left > 0, url != nil || left == 1 else {
                racing[receiver] = max(0, left - 1)
                lock.unlock()
                if let url { Self.discard([url], in: storeDirectory) }
                return
            }
            racing[receiver] = 0
        }
        receivedCount += 1
        let discard = cancelled || finished
        if let url, !discard { copies.append((receiver, url)) }
        self.failed = self.failed || failed
        lock.unlock()
        if let url, discard { Self.discard([url], in: storeDirectory) }
        finishIfReady()
    }

    private func finishIfReady() {
        lock.lock()
        guard !finished, let expectedCount, receivedCount >= expectedCount else {
            lock.unlock()
            return
        }
        finished = true
        let shouldDeliver = !cancelled
        var used = [Int: Set<Int>]()
        var ordered: [(receiver: Int, order: Int, url: URL)] = []
        for (offset, copy) in copies.enumerated() {
            let names = expectedNames[copy.receiver]
            let index = names.indices.first {
                names[$0] == copy.url.lastPathComponent && !(used[copy.receiver]?.contains($0) ?? false)
            }
            var order = names.count + offset
            if let index {
                used[copy.receiver, default: []].insert(index)
                order = index
            }
            ordered.append((copy.receiver, order, copy.url))
        }
        ordered.sort {
            $0.receiver == $1.receiver ? $0.order < $1.order : $0.receiver < $1.receiver
        }
        let urls = ordered.map(\.url)
        copies.removeAll()
        let result = Result(urls: urls, receiverIndices: ordered.map(\.receiver), failed: failed)
        lock.unlock()
        // Callbacks already in this queue finish before its cleanup operation.
        queue.addOperation { [incomingDirectory] in
            try? FileManager.default.removeItem(at: incomingDirectory)
        }
        if shouldDeliver {
            DispatchQueue.main.async { [self] in
                lock.lock()
                let abandoned = cancelled
                lock.unlock()
                if abandoned {
                    Self.discard(result.urls, in: storeDirectory)
                } else {
                    completion(result)
                }
            }
        } else {
            Self.discard(urls, in: storeDirectory)
        }
    }

    private func copyReceivedFile(_ url: URL) throws -> URL {
        let manager = FileManager.default
        let source = url.standardizedFileURL
        let incoming = incomingDirectory.resolvingSymlinksInPath().standardizedFileURL.path
        let resolved = source.resolvingSymlinksInPath().path
        guard source.isFileURL, resolved.hasPrefix(incoming + "/"),
              source.lastPathComponent != ".", source.lastPathComponent != "..",
              !source.lastPathComponent.isEmpty,
              try source.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        // An owner-only parent preserves original names and separates equal
        // names from different promises, including callbacks in the same drop.
        let directory = storeDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        guard PrivateFileStore.createDirectory(at: directory) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let destination = directory.appendingPathComponent(source.lastPathComponent)
        do {
            try manager.copyItem(at: source, to: destination)
            return destination
        } catch {
            try? manager.removeItem(at: directory)
            throw error
        }
    }

    /// Only removes the private, UUID-named parent we created for this file.
    /// Never follows a caller-supplied path out of the shelf store.
    static func discard(_ urls: [URL], in storeDirectory: URL) {
        let root = storeDirectory.standardizedFileURL.path
        for url in urls {
            let parent = url.standardizedFileURL.deletingLastPathComponent()
            guard parent.deletingLastPathComponent().path == root,
                  UUID(uuidString: parent.lastPathComponent) != nil else { continue }
            try? FileManager.default.removeItem(at: parent)
        }
    }
}
