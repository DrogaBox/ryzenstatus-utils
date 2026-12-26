// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import ImageIO

/// What a converted picture or GIF keeps of the original.
enum MediaConversionTests {
    static func run(_ suite: TestSuite) {
        for fps in 1...30 {
            let ticks = (0..<fps * 10).map { MediaSupport.gifFrameDelay(index: $0, fps: Double(fps)) * 100 }
            suite.expect(abs(ticks.reduce(0, +) - 1_000) < 0.001, "ten seconds of video make a ten second GIF at \(fps) fps")
            suite.expect(ticks.allSatisfy { abs($0 - $0.rounded()) < 0.001 && abs($0 - 100 / Double(fps)) < 1 },
                         "in the whole hundredths a GIF can hold (\(fps) fps)")
        }
        // Read back from a file, which is what a player does.
        for fps in [12.0, 15, 30] {
            let frames = Int(fps) * 3
            let seconds = gifSeconds(frames: frames) { MediaSupport.gifFrameDelay(index: $0, fps: fps) }
            suite.expectClose(seconds ?? 0, 3, "three seconds at \(Int(fps)) fps, read from the file", tol: 0.011)
        }
        for format in ["public.jpeg", "public.png"] {
            for orientation in [3, 6, 8] {
                let kept = keptMetadata(orientation: orientation, format: format)
                suite.expect(kept.map { $0.size == $0.expected } == true,
                             "\(format) from orientation \(orientation) opens upright when its data is kept")
                suite.expect(kept?.make == "Camera" && kept?.place == true,
                             "\(format) from orientation \(orientation) keeps the camera and the place")
                let stripped = keptMetadata(orientation: orientation, format: format, strip: true)
                suite.expect(stripped.map { $0.size == $0.expected && $0.make == nil && !$0.place } == true,
                             "\(format) from orientation \(orientation) keeps neither when they are to go, and stays upright")
            }
        }
        tooltips(suite)
    }

    private static func image(_ width: Int, _ height: Int) -> CGImage? {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage()
    }

    private static func gifSeconds(frames: Int, delay: (Int) -> Double) -> Double? {
        let data = NSMutableData()
        guard let image = image(4, 4),
              let destination = CGImageDestinationCreateWithData(data, "com.compuserve.gif" as CFString, frames, nil) else { return nil }
        for index in 0..<frames {
            CGImageDestinationAddImage(destination, image, [
                kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay(index)]] as CFDictionary)
        }
        guard CGImageDestinationFinalize(destination), let source = CGImageSourceCreateWithData(data, nil) else { return nil }
        return (0..<CGImageSourceGetCount(source)).reduce(0) { sum, index in
            let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
            let gif = properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            return sum + ((gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double) ?? 0)
        }
    }

    /// Writes a tagged photo, decodes it upright as the converter does and
    /// saves it with its data. Returns how the result reads back.
    private static func keptMetadata(orientation: Int, format: String, strip: Bool = false)
        -> (size: CGSize, expected: CGSize, make: String?, place: Bool)? {
        func write(_ image: CGImage, _ type: String, _ properties: [CFString: Any]) -> CGImageSource? {
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, type as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(destination, image, properties as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { return nil }
            return CGImageSourceCreateWithData(data, nil)
        }
        func properties(_ source: CGImageSource) -> [CFString: Any]? {
            CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        }
        guard let pixels = image(60, 40),
              let photo = write(pixels, "public.jpeg", [
                  kCGImagePropertyOrientation: orientation,
                  kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Camera"],
                  kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 31.4, kCGImagePropertyGPSLatitudeRef: "S"],
              ]),
              let source = properties(photo), source[kCGImagePropertyOrientation] as? Int == orientation,
              let upright = MediaImageProcessing.decode(photo, maximumDimension: 60),
              let output = write(upright, format, MediaSupport.outputImageProperties(from: source, image: upright, quality: 0.8,
                                                                                    stripMetadata: strip)),
              let saved = properties(output), (saved[kCGImagePropertyOrientation] as? Int ?? 1) == 1,
              let size = MediaSupport.imageDisplaySize(properties: saved) else { return nil }
        let tiff = saved[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        return (size, CGSize(width: upright.width, height: upright.height), tiff?[kCGImagePropertyTIFFMake] as? String,
                saved[kCGImagePropertyGPSDictionary] != nil)
    }

    // MARK: Shelf

    /// A tile taken away under the pointer takes its tooltip along. The window
    /// is never ordered in, so nothing shows on screen.
    private static func tooltips(_ suite: TestSuite) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: .borderless,
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        func tile() -> ShelfTileView {
            let tile = ShelfTileView(item: .init(payload: .text("note"), title: "note", icon: NSImage(), isImage: false),
                                     isSelected: false, isExpanded: false, isPinned: false)
            window.contentView?.addSubview(tile)
            return tile
        }
        let tooltip = ShelfTooltipPopover.shared
        defer { tooltip.hide() }
        let first = tile(), second = tile()
        tooltip.scheduleShow(text: "first", for: first)
        second.removeFromSuperview()
        suite.expect(tooltip.ownerID == ObjectIdentifier(first), "another tile going away leaves the tooltip alone")
        first.removeFromSuperview()
        suite.expect(tooltip.ownerID == nil, "the tile that goes takes its own")
        let third = tile()
        tooltip.scheduleShow(text: "third", for: third)
        window.contentView = NSView()
        suite.expect(tooltip.ownerID == nil, "also when the whole island closes")
    }
}
