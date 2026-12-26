// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import UniformTypeIdentifiers

extension NSPasteboard.PasteboardType {
    static let svg = NSPasteboard.PasteboardType(UTType.svg.identifier)
    /// How some browsers and drawing apps name the same thing.
    static let svgMIME = NSPasteboard.PasteboardType("image/svg+xml")
    static let heic = NSPasteboard.PasteboardType(UTType.heic.identifier)
    static let heif = NSPasteboard.PasteboardType(UTType.heif.identifier)
}

/// A picture as the history keeps it: a PNG, and the drawing it comes from
/// when the app that copied it offers one. Without the drawing, pasting it
/// back later gives only the pixels.
struct ClipboardImageCopy {
    static let maxBytes = 16 * 1024 * 1024
    /// A whole 5K screen at 16 bits per channel, as HDR captures come.
    static let maxRawBytes = 128 * 1024 * 1024
    /// A TIFF up to this size is read whatever its pixels are.
    static let maxPlainTIFFBytes = 64 * 1024 * 1024
    /// The most pixels of any other picture that has to be made into a PNG
    /// here, a little over a 6K screen. A read that takes longer than its
    /// deadline is dropped and started again, with every paste behind it.
    static let maxMadePixels = 22_000_000
    /// The most pixels tried with their whole depth first, for the same reason.
    static let maxDeepPixels = maxPlainTIFFBytes / 6
    /// The longest side of the picture made here for a drawing copied alone.
    static let maxDrawnPixels: CGFloat = 4096
    /// How long a copy may wait for that picture. Some drawings take minutes,
    /// and every other copy waits behind this one.
    static let drawingTime: TimeInterval = 1

    let data: Data
    let svg: Data?
    let width: Int
    let height: Int
    /// What tells this copy from others, the best first. A picture made here
    /// can come out another size next time; its drawing is always the same.
    let identities: [Data]

    /// Runs on the shared pasteboard lane.
    init?(from pasteboard: NSPasteboard) {
        let svg = Self.drawing(in: pasteboard)
        let png = pasteboard.data(forType: .png)
        let tiff = png == nil ? pasteboard.data(forType: .tiff) : nil
        let copied = png ?? tiff ?? pasteboard.data(forType: .heic) ?? pasteboard.data(forType: .heif)
        guard let source = copied else {
            // With text beside it, that text is the copy: often it is the
            // drawing's own source.
            guard let svg, pasteboard.string(forType: .string)?.isEmpty != false,
                  let drawn = Self.picture(of: svg), drawn.data.count <= Self.maxBytes else { return nil }
            (data, self.svg, width, height) = (drawn.data, svg, drawn.width, drawn.height)
            identities = [svg, drawn.data]
            return
        }
        let keepsPNG = png != nil && source.count <= Self.maxBytes
        guard source.count <= Self.maxRawBytes,
              let rep = NSBitmapImageRep(data: source),
              rep.pixelsWide > 0, rep.pixelsHigh > 0,
              keepsPNG || png == nil || rep.bitsPerSample > 8,
              keepsPNG || tiff.map({ $0.count <= Self.maxPlainTIFFBytes }) == true
                || rep.pixelsWide <= Self.maxMadePixels / rep.pixelsHigh,
              let data = keepsPNG ? source : Self.png(of: rep, triesDepth: png == nil),
              data.count <= Self.maxBytes
        else { return nil }
        (self.data, self.svg, width, height) = (data, svg, rep.pixelsWide, rep.pixelsHigh)
        identities = [data] + (svg.map { [$0] } ?? [])
    }

    /// The whole picture, or with 8 bits per channel when a deeper one does
    /// not fit. Its colors and its size on the page stay the same.
    private static func png(of rep: NSBitmapImageRep, triesDepth: Bool) -> Data? {
        if rep.bitsPerSample <= 8 || (triesDepth && rep.pixelsWide <= maxDeepPixels / rep.pixelsHigh) {
            let whole = rep.representation(using: .png, properties: [:])
            if let whole, whole.count <= maxBytes || rep.bitsPerSample <= 8 { return whole }
        }
        guard let image = rep.cgImage, let p3 = CGColorSpace(name: CGColorSpace.displayP3) else { return nil }
        let space = image.colorSpace.flatMap {
            $0.model == .rgb && !CGColorSpaceUsesExtendedRange($0) ? $0 : nil
        } ?? p3
        guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let drawn = context.makeImage() else { return nil }
        let smaller = NSBitmapImageRep(cgImage: drawn)
        smaller.size = rep.size
        return smaller.representation(using: .png, properties: [:])
    }

    private static func drawing(in pasteboard: NSPasteboard) -> Data? {
        guard let svg = pasteboard.data(forType: .svg) ?? pasteboard.data(forType: .svgMIME),
              !svg.isEmpty, svg.count <= maxBytes else { return nil }
        return svg
    }

    typealias Picture = (data: Data, width: Int, height: Int)

    private static let drawingQueue = DispatchQueue(label: "com.ryzenstatus.clipboard.drawing", qos: .utility)
    private static let drawingLock = NSLock()
    private static var isDrawing = false

    /// The best picture of a drawing that is ready within `limit`, or nil. One
    /// that takes longer finishes by itself, and until then no other is drawn.
    static func picture(of svg: Data, limit: TimeInterval = drawingTime,
                        draw: @escaping (Data, CGFloat) -> Picture? = png(drawing:side:)) -> Picture? {
        guard drawingLock.withLock({ isDrawing ? false : { isDrawing = true; return true }() }) else { return nil }
        let lock = NSLock(), done = DispatchSemaphore(value: 0), start = DispatchTime.now()
        var best: Picture?
        drawingQueue.async {
            defer {
                drawingLock.withLock { isDrawing = false }
                done.signal()
            }
            // A small one first, then twice as large each time while there is
            // time for four times the work of the last one.
            var side: CGFloat = 512, spent: TimeInterval = 0
            while true {
                let picture = autoreleasepool { draw(svg, side) }
                guard let picture else { return }
                lock.withLock { best = picture }
                let now = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e9
                guard CGFloat(max(picture.width, picture.height)) >= side, side < maxDrawnPixels,
                      now + (now - spent) * 4 < limit else { return }
                (side, spent) = (side * 2, now)
            }
        }
        _ = done.wait(timeout: start + limit)
        return lock.withLock { best }
    }

    static func png(drawing svg: Data, side: CGFloat = maxDrawnPixels) -> Picture? {
        guard let image = NSImage(data: svg) else { return nil }
        let size = image.size
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return nil }
        let scale = min(1, side / max(size.width, size.height))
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
