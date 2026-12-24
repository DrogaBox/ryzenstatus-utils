// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// A picture dragged from a Chromium browser. The browser promises a file and
/// may never write it, while the same drag already carries the picture.
enum ShelfImageDropTests {
    /// Stands in for the browser's promise, which here is never kept.
    private final class Promise: NSFilePromiseReceiver {
        var asked = false
        var types = ["public.png"]
        override var fileTypes: [String] { types }
        override var fileNames: [String] { ["promised"] }
        override func receivePromisedFiles(atDestination destinationDir: URL,
                                           options: [AnyHashable: Any] = [:],
                                           operationQueue: OperationQueue,
                                           reader: @escaping (URL, (any Error)?) -> Void) {
            asked = true
        }
    }

    /// An image whose bytes take their time, as over a slow connection.
    private final class SlowItem: NSPasteboardItem {
        let go = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        override func data(forType type: NSPasteboard.PasteboardType) -> Data? {
            guard type == .png else { return super.data(forType: type) }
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

        let kept = drop(item(png), into: folder, budget: .seconds(3))
        suite.expect(!kept.asked && kept.files.count == 1 && kept.files.first?.lastPathComponent == "my picture.png"
                        && kept.files.first.flatMap { try? Data(contentsOf: $0) } == png,
                     "the picture is on the shelf byte for byte, without waiting for the promise")

        for (name, other) in [("another app's", item(png, browser: false)), ("a cut", item(png.dropLast(8))),
                              ("an empty", item(Data()))] {
            suite.expect(drop(other, into: folder, budget: .seconds(3)).asked,
                         "\(name) picture still comes from its promise")
        }

        let slow = SlowItem()
        let started = Date()
        let late = drop(item(png, on: slow), into: folder, budget: .milliseconds(40))
        suite.expect(late.asked && Date().timeIntervalSince(started) < 2,
                     "a picture that is slow to arrive does not hold the drop")
        slow.go.signal()
        _ = slow.done.wait(timeout: .now() + 5)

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

    /// Whether the promise was asked for, and the files that arrived if not.
    private static func drop(_ item: NSPasteboardItem, into folder: URL,
                             budget: DispatchTimeInterval) -> (asked: Bool, files: [URL]) {
        var result: ShelfFilePromiseTransfer.Result?
        let promise = Promise()
        guard let transfer = ShelfFilePromiseTransfer(temporaryDirectory: folder.appendingPathComponent("incoming"),
                                                      storeDirectory: folder.appendingPathComponent("store"),
                                                      completion: { result = $0 }) else { return (true, []) }
        transfer.receive([promise], promisedItems: [item], imageName: "Image", inlineBudget: budget)
        guard !promise.asked else {
            transfer.cancel()
            return (true, [])
        }
        let end = Date().addingTimeInterval(5)
        while result == nil, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        return (false, result?.urls ?? [])
    }
}
