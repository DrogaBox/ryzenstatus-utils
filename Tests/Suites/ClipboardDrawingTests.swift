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
        copies(suite, svg, drawn.data)
        store(suite, folder, svg, drawn.data)
        write(suite, svg, drawn.data)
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
