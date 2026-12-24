// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// A picture dragged from a Chromium browser. The browser promises a file and
/// may never write it, while the same drag already carries the picture.
enum ShelfImageDropTests {
    /// Stands in for the browser's promise, kept only when a test says so.
    private final class Promise: NSFilePromiseReceiver {
        var asked = false
        private(set) var reader: ((URL, (any Error)?) -> Void)?
        private(set) var folder: URL?
        var types = ["public.png"]
        override var fileTypes: [String] { types }
        override var fileNames: [String] { ["promised"] }
        override func receivePromisedFiles(atDestination destinationDir: URL,
                                           options: [AnyHashable: Any] = [:],
                                           operationQueue: OperationQueue,
                                           reader: @escaping (URL, (any Error)?) -> Void) {
            asked = true
            self.reader = reader
            folder = destinationDir
        }

        /// The browser writes its file after all.
        func keep(_ data: Data) {
            guard let file = folder?.appendingPathComponent("promised.png") else { return }
            reader?(file, (try? data.write(to: file)) == nil ? CocoaError(.fileNoSuchFile) : nil)
        }
    }

    /// An image whose bytes take their time, as over a slow connection.
    private final class SlowItem: NSPasteboardItem {
        let asked = DispatchSemaphore(value: 0), go = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)

        override func data(forType type: NSPasteboard.PasteboardType) -> Data? {
            guard type == .png else { return super.data(forType: type) }
            asked.signal()
            _ = go.wait(timeout: .now() + 5)
            defer { done.signal() }
            return super.data(forType: type)
        }
    }

    static func run(_ suite: TestSuite) {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ryzenstatus-drop-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let png = picture()
        suite.expect(ShelfPasteboardSupport.matchesInlineImage(png, type: "public.png")
                        && !ShelfPasteboardSupport.matchesInlineImage(png.dropLast(4), type: "public.png")
                        && !ShelfPasteboardSupport.matchesInlineImage(png, type: "public.jpeg"),
                     "only a whole picture of the promised kind is taken")

        let kept = Drop(item(png), into: folder)
        kept.wait()
        suite.expect(kept.files?.count == 1 && kept.files?.first?.lastPathComponent == "my picture.png"
                        && kept.files?.first.flatMap { try? Data(contentsOf: $0) } == png && kept.result?.failed == false,
                     "the picture is on the shelf byte for byte, without waiting for the promise")
        kept.promise.keep(png)
        settle()
        suite.expect(kept.answers == 1 && stored(in: folder) == 1, "the promised file, when it comes late, is not added again")
        clear(folder)

        for (name, other) in [("another app's", item(png, browser: false)), ("a cut", item(png.dropLast(8))),
                              ("an empty", item(Data()))] {
            let drop = Drop(other, into: folder)
            settle()
            suite.expect(drop.answers == 0 && drop.promise.asked, "\(name) picture still comes from its promise")
            drop.promise.keep(png)
            drop.wait()
            suite.expect(drop.files?.map(\.lastPathComponent) == ["promised.png"], "\(name) picture arrives as the promised file")
            clear(folder)
        }

        // The drop ends on the main thread, which the browser must not hold.
        let slow = SlowItem()
        let started = Date()
        let late = Drop(item(png, on: slow), into: folder)
        suite.expect(Date().timeIntervalSince(started) < 1 && late.promise.asked && late.answers == 0,
                     "a picture that is slow to arrive does not hold the drop")
        late.promise.reader?(folder, CocoaError(.fileNoSuchFile))
        settle()
        suite.expect(late.answers == 0, "a broken promise is no failure while the picture can still come")
        slow.go.signal()
        late.wait()
        suite.expect(late.files?.map(\.lastPathComponent) == ["my picture.png"] && late.result?.failed == false,
                     "the picture lands even when it takes longer")
        clear(folder)

        let first = SlowItem()
        let raced = Drop(item(png, on: first), into: folder)
        _ = first.asked.wait(timeout: .now() + 5)
        raced.promise.keep(png)
        raced.wait()
        first.go.signal()
        _ = first.done.wait(timeout: .now() + 5)
        settle()
        suite.expect(raced.answers == 1 && raced.files?.map(\.lastPathComponent) == ["promised.png"] && stored(in: folder) == 1,
                     "a promise kept first is the one that stays")
        clear(folder)

        let broken = Drop(item(png.dropLast(8)), into: folder)
        broken.promise.reader?(folder, CocoaError(.fileNoSuchFile))
        broken.wait()
        suite.expect(broken.result?.failed == true && broken.files?.isEmpty == true, "with both ways broken, the drop says so")
        clear(folder)

        let left = SlowItem()
        let cancelled = Drop(item(png, on: left), into: folder)
        _ = left.asked.wait(timeout: .now() + 5)
        cancelled.transfer?.cancel()
        left.go.signal()
        _ = left.done.wait(timeout: .now() + 5)
        settle()
        suite.expect(cancelled.answers == 0 && stored(in: folder) == 0, "a drop given up leaves nothing behind")

        for (source, name) in [("https://example.com/a/photo.jpg?w=200", "photo.png"),
                               ("https://example.com/a%2Fb.png", "Image.png"),
                               ("https://example.com/a%E2%80%AEgnp.app", "Image.png"),
                               ("file:///tmp/image.png", "Image.png"), ("https://example.com/", "Image.png")] {
            suite.expect(ShelfPasteboardSupport.inlineImageFileName(sourceURL: URL(string: source), type: "public.png",
                                                                    fallbackBase: "Image") == name,
                         "\(source) is saved as \(name)")
        }
    }

    private static func picture() -> Data {
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8,
                                      samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
                                      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        return bitmap?.representation(using: .png, properties: [:]) ?? Data()
    }

    private static func item(_ data: Data, browser: Bool = true, on item: NSPasteboardItem = NSPasteboardItem())
        -> NSPasteboardItem {
        if browser { item.setString("1", forType: .init("org.chromium.chromium-initiated-drag")) }
        item.setString("public.png", forType: .init("com.apple.pasteboard.promised-file-content-type"))
        item.setString("", forType: .init("com.apple.pasteboard.promised-file-url"))
        item.setString("https://example.invalid/my%20picture.jpg?size=1", forType: .URL)
        item.setData(data, forType: .png)
        return item
    }

    private final class Drop {
        let promise = Promise()
        private(set) var transfer: ShelfFilePromiseTransfer?
        private(set) var result: ShelfFilePromiseTransfer.Result?
        private(set) var answers = 0
        var files: [URL]? { result?.urls }

        init(_ item: NSPasteboardItem, into folder: URL) {
            transfer = ShelfFilePromiseTransfer(temporaryDirectory: folder.appendingPathComponent("incoming"),
                                                storeDirectory: folder.appendingPathComponent("store"),
                                                completion: { [weak self] in
                self?.result = $0
                self?.answers += 1
            })
            transfer?.receive([promise], promisedItems: [item], imageName: "Image")
        }

        func wait() {
            let end = Date().addingTimeInterval(5)
            while result == nil, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        }
    }

    private static func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.15)) }

    private static func stored(in folder: URL) -> Int {
        (try? FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("store").path))?.count ?? 0
    }

    private static func clear(_ folder: URL) {
        try? FileManager.default.removeItem(at: folder.appendingPathComponent("store"))
    }
}
