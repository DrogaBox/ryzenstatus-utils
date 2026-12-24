// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// A drawing copied as SVG comes back from the history as a drawing, beside
/// the picture that every list shows. Reads a pasteboard of its own.
enum ClipboardDrawingTests {
    static func run(_ suite: TestSuite) {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ryzenstatus-drawings-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let svg = Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="40" height="20"><rect width="40" height="20" fill="red"/></svg>"#.utf8)
        guard let drawn = ClipboardImageCopy.png(drawing: svg) else {
            suite.expect(false, "a drawing becomes a picture")
            return
        }
        suite.expect(drawn.width == 40 && drawn.height == 20, "at its own size (\(drawn.width)×\(drawn.height))")
        let huge = Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="100000" height="100"><rect width="9" height="9"/></svg>"#.utf8)
        suite.expect((ClipboardImageCopy.png(drawing: huge)?.width).map { $0 <= 4096 } == true, "and never a giant one")
        suite.expect(ClipboardImageCopy.png(drawing: Data("not a drawing".utf8)) == nil, "something else does not")
        slowDrawing(suite, svg)
        copies(suite, svg, drawn.data)
        store(suite, folder, svg, drawn.data)
        write(suite, svg, drawn.data)
    }

    /// Every copy waits in one line, so a drawing that takes minutes may not
    /// hold it.
    private static func slowDrawing(_ suite: TestSuite, _ svg: Data) {
        final class Sides: @unchecked Sendable {
            private let lock = NSLock()
            private var sides: [CGFloat] = []
            func add(_ side: CGFloat) { lock.withLock { sides.append(side) } }
            var all: [CGFloat] { lock.withLock { sides } }
        }
        func waited(_ work: () -> Void) -> TimeInterval {
            let start = Date()
            work()
            return Date().timeIntervalSince(start)
        }
        /// The next drawing starts only when the last one is done.
        func settle() {
            let end = Date().addingTimeInterval(5)
            while ClipboardImageCopy.picture(of: svg, draw: { _, _ in (Data(), 1, 1) }) == nil, Date() < end { usleep(10_000) }
        }
        let quick = Sides()
        let best = ClipboardImageCopy.picture(of: svg, limit: 5) { _, side in
            quick.add(side)
            return (Data(), Int(side), Int(side))
        }
        suite.expect(best?.width == 4096 && quick.all == [512, 1024, 2048, 4096], "a light drawing gets its large picture")
        settle()

        let release = DispatchSemaphore(value: 0)
        var stuck: ClipboardImageCopy.Picture?
        let wait = waited {
            stuck = ClipboardImageCopy.picture(of: svg, limit: 0.2) { _, _ in
                release.wait()
                return (Data(), 512, 512)
            }
        }
        suite.expect(stuck == nil && wait < 2, "a heavy drawing does not hold the other copies")
        var second: ClipboardImageCopy.Picture?
        let turnedAway = waited { second = ClipboardImageCopy.picture(of: svg, limit: 5) }
        suite.expect(second == nil && turnedAway < 2, "and no second one waits behind it")
        release.signal()
        settle()

        let slow = Sides()
        let small = ClipboardImageCopy.picture(of: svg, limit: 0.4) { _, side in
            slow.add(side)
            usleep(120_000)
            return (Data(), Int(side), Int(side))
        }
        suite.expect(small?.width == 512 && slow.all == [512], "one that takes its time keeps the small picture")
        settle()
    }

    private static func copies(_ suite: TestSuite, _ svg: Data, _ png: Data) {
        let pasteboard = NSPasteboard(name: .init("RyzenStatusTests.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        func copy(_ types: [(NSPasteboard.PasteboardType, Data)]) -> ClipboardImageCopy? {
            pasteboard.clearContents()
            types.forEach { pasteboard.setData($0.1, forType: $0.0) }
            return ClipboardImageCopy(from: pasteboard)
        }
        let both = copy([(.svg, svg), (.png, png)])
        suite.expect(both?.svg == svg && both?.data == png, "the app's own picture and its drawing are both kept")
        suite.expect(copy([(.png, png)])?.svg == nil, "a plain picture has no drawing")
        let alone = copy([(.svgMIME, svg)])
        suite.expect(alone?.svg == svg && alone?.width == 40, "a drawing copied alone gets a picture made here")
        suite.expect(alone?.identities.first == svg && both?.identities == [png, svg],
                     "and is told by the drawing, not by a picture that can change size")
        suite.expect(copy([(.svg, svg), (.string, svg)]) == nil, "with text beside it and no picture, the text is the copy")
        suite.expect(copy([(.string, Data("hello".utf8))]) == nil, "text is no picture")
    }

    private static func store(_ suite: TestSuite, _ folder: URL, _ svg: Data, _ png: Data) {
        guard let plain = ClipboardImageStore.store(png, in: folder),
              let drawing = ClipboardImageStore.store(png, svg: svg, in: folder),
              let old = ClipboardImageStore.store(png, svg: svg, in: folder) else {
            suite.expect(false, "pictures are stored")
            return
        }
        suite.expect(ClipboardImageStore.vectorData(besides: plain, in: folder) == nil
                     && ClipboardImageStore.vectorData(besides: drawing, in: folder) == svg, "the drawing waits beside its picture")
        let file = folder.appendingPathComponent(ClipboardImageStore.vectorName(besides: drawing)).path
        func fileNumber() -> Int? { (try? FileManager.default.attributesOfItem(atPath: file))?[.systemFileNumber] as? Int }
        let number = fileNumber()
        ClipboardImageStore.storeVector(svg, besides: drawing, in: folder)
        suite.expect(number != nil && fileNumber() == number, "the same drawing copied again is not written again")
        ClipboardImageStore.storeVector(svg + Data(" ".utf8), besides: drawing, in: folder)
        suite.expect(ClipboardImageStore.vectorData(besides: drawing, in: folder)?.count == svg.count + 1, "a new one is")
        ClipboardImageStore.cleanup(keeping: [plain, drawing], filePaths: [], in: folder)
        let left = Set((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
        suite.expect(left == [plain, drawing, ClipboardImageStore.vectorName(besides: drawing)],
                     "it stays as long as its entry and goes with it (\(left.count), \(old))")
    }

    private static func write(_ suite: TestSuite, _ svg: Data, _ png: Data) {
        let pasteboard = NSPasteboard(name: .init("RyzenStatusTests.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        let result = ClipboardHistoryWrite.image(png: png, tiff: nil, svg: svg).write(to: pasteboard, isExpired: { false })
        suite.expect(result?.succeeded == true && pasteboard.data(forType: .svg) == svg
                     && pasteboard.data(forType: .png) == png, "pasting it gives both back")
        _ = ClipboardHistoryWrite.image(png: png, tiff: nil).write(to: pasteboard, isExpired: { false })
        suite.expect(pasteboard.data(forType: .svg) == nil, "and a plain picture only itself")
    }
}
