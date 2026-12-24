// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import UniformTypeIdentifiers

extension NSPasteboard.PasteboardType {
    static let svg = NSPasteboard.PasteboardType(UTType.svg.identifier)
    /// How some browsers and drawing apps name the same thing.
    static let svgMIME = NSPasteboard.PasteboardType("image/svg+xml")
}

/// A picture as the history keeps it: a PNG, and the drawing it comes from
/// when the app that copied it offers one. Without the drawing, pasting it
/// back later gives only the pixels.
struct ClipboardImageCopy {
    static let maxBytes = 16 * 1024 * 1024
    static let maxRawBytes = 64 * 1024 * 1024
    /// The longest side of the picture made here for a drawing copied alone.
    static let maxDrawnPixels: CGFloat = 4096

    let data: Data
    let svg: Data?
    let width: Int
    let height: Int

    /// Runs on the shared pasteboard lane.
    init?(from pasteboard: NSPasteboard) {
        let svg = Self.drawing(in: pasteboard)
        let png = pasteboard.data(forType: .png)
        guard let source = png ?? pasteboard.data(forType: .tiff) else {
            // With text beside it, that text is the copy: often it is the
            // drawing's own source.
            guard let svg, pasteboard.string(forType: .string)?.isEmpty != false,
                  let drawn = Self.png(drawing: svg), drawn.data.count <= Self.maxBytes else { return nil }
            (data, self.svg, width, height) = (drawn.data, svg, drawn.width, drawn.height)
            return
        }
        guard source.count <= (png == nil ? Self.maxRawBytes : Self.maxBytes),
              let rep = NSBitmapImageRep(data: source),
              rep.pixelsWide > 0, rep.pixelsHigh > 0,
              let data = png ?? rep.representation(using: .png, properties: [:]),
              data.count <= Self.maxBytes
        else { return nil }
        (self.data, self.svg, width, height) = (data, svg, rep.pixelsWide, rep.pixelsHigh)
    }

    private static func drawing(in pasteboard: NSPasteboard) -> Data? {
        guard let svg = pasteboard.data(forType: .svg) ?? pasteboard.data(forType: .svgMIME),
              !svg.isEmpty, svg.count <= maxBytes else { return nil }
        return svg
    }

    static func png(drawing svg: Data) -> (data: Data, width: Int, height: Int)? {
        guard let image = NSImage(data: svg) else { return nil }
        let size = image.size
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return nil }
        let scale = min(1, maxDrawnPixels / max(size.width, size.height))
        let width = max(1, Int((size.width * scale).rounded())), height = max(1, Int((size.height * scale).rounded()))
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        image.draw(in: NSRect(x: 0, y: 0, width: width, height: height), from: .zero, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        guard let data = rep.representation(using: .png, properties: [:]) else { return nil }
        return (data, width, height)
    }
}
