// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// Pictures that reach the history in other forms than a small PNG. Reads a
/// pasteboard of its own.
enum ClipboardImageFormatsTests {
    static func run(_ suite: TestSuite) {
        let pasteboard = NSPasteboard(name: .init("RyzenStatusTests.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        func copy(_ data: Data, as type: NSPasteboard.PasteboardType) -> ClipboardImageCopy? {
            pasteboard.clearContents()
            pasteboard.setData(data, forType: type)
            return ClipboardImageCopy(from: pasteboard)
        }
        /// A Retina capture: twice the pixels of its size on the page.
        func capture(_ width: Int, _ height: Int, bits: Int, noise: Bool = false) -> NSBitmapImageRep? {
            let deep = bits == 16 ? CGBitmapInfo.byteOrder16Little.rawValue : 0
            guard let space = CGColorSpace(name: CGColorSpace.displayP3),
                  let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: bits,
                                          bytesPerRow: 0, space: space,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | deep) else { return nil }
            if noise, let pixels = context.data { arc4random_buf(pixels, context.bytesPerRow * height) }
            guard let image = context.makeImage() else { return nil }
            let rep = NSBitmapImageRep(cgImage: image)
            rep.size = NSSize(width: width / 2, height: height / 2)
            return rep
        }

        guard let plain = capture(64, 44, bits: 8), let png = plain.representation(using: .png, properties: [:]),
              let tiff = plain.tiffRepresentation,
              let deep = capture(2000, 1500, bits: 16, noise: true),
              let deepPNG = deep.representation(using: .png, properties: [:]), let deepTIFF = deep.tiffRepresentation
        else { return suite.expect(false, "the check makes its pictures") }

        suite.expect(copy(png, as: .png)?.data == png, "a PNG that fits is kept as it came")
        // The bytes say what they are; only the name on the pasteboard is new.
        for type in [NSPasteboard.PasteboardType.heic, .heif] {
            let kept = copy(tiff, as: type)
            suite.expect(kept?.width == 64 && kept?.height == 44, "a picture offered only as \(type.rawValue) is kept")
        }

        suite.expect(deepPNG.count > ClipboardImageCopy.maxBytes, "the deep picture is over the limit as a PNG")
        for (data, type) in [(deepTIFF, NSPasteboard.PasteboardType.tiff), (deepPNG, .png)] {
            let kept = copy(data, as: type)
            let rep = kept.flatMap { NSBitmapImageRep(data: $0.data) }
            suite.expect(kept?.width == 2000 && kept?.height == 1500 && rep?.bitsPerSample == 8
                         && (kept?.data.count ?? .max) <= ClipboardImageCopy.maxBytes,
                         "a deep picture that does not fit is kept with 8 bits (\(type.rawValue))")
            suite.expect(rep?.size == deep.size, "and pastes at the size it had (\(type.rawValue))")
            suite.expect(rep?.cgImage?.colorSpace?.name == CGColorSpace.displayP3,
                         "with the colors it had (\(type.rawValue))")
        }

        // Making the PNG has to end well before the read's deadline.
        let screen = capture(4200, 2800, bits: 16)?.tiffRepresentation.flatMap { copy($0, as: .tiff) }
        suite.expect(screen?.width == 4200 && screen.flatMap { NSBitmapImageRep(data: $0.data) }?.bitsPerSample == 8,
                     "a deep picture of a whole large screen goes straight to 8 bits")
        guard let vast = capture(6000, 4000, bits: 8)?.representation(using: .png, properties: [:])
        else { return suite.expect(false, "the check makes a vast PNG") }
        suite.expect(copy(vast, as: .png)?.data == vast && copy(vast, as: .heic) == nil,
                     "a vast picture is kept only when no PNG has to be made of it")

        guard let wide = capture(2600, 2300, bits: 8, noise: true)?.representation(using: .png, properties: [:])
        else { return suite.expect(false, "the check makes a large PNG") }
        suite.expect(wide.count > ClipboardImageCopy.maxBytes && copy(wide, as: .png) == nil,
                     "one that 8 bits cannot make smaller is still refused")
    }
}
