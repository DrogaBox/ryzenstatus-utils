// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import CryptoKit
import ImageIO

/// The app's face is Tosh. The old mark was a processor maker's own logo: it must not come
/// back, and the glyph that took its place must stay a template of one ink.
enum BrandArtTests {
    private static let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    private static let brand = root.appendingPathComponent("Resources/Brand")

    /// SHA-256 of the retired artwork: the two logos, what the build drew from them (icon,
    /// glyph at 1x and 2x, mark), the picture that still had an older glyph and the video
    /// installer's old icon.
    private static let retired: Set<String> = [
        "313a58b302de8645e13ea60a2f89a50998fb8079399c65bf182bba1f7c768d8c",
        "04043f5e3a74ce658c6aa6086f554e39b66b1fac92680c916eb4b7f12ad1bcae",
        "5f6984d7a6fa0c5bb675639ac7750e3671d2655a0a91052c54cf8a941c0c36dd",
        "d50513bb674eba410440d091c69ae2e69d726397219dea512a89e66ae6221eeb",
        "8275b1c1f2a0248a72f5023e29278cf4e166f20e0271fd762e6bde39b17f2e5a",
        "a9d15b961449d1baa3694e3708583e30f5e00918e1520d021dbe5e925e0141f7",
        "754c68a72a1ba0323e2312ba8b1d77812a8c34ce82d3fd10ca3ef59bd0c2a931",
        "a4f74c73087d97eccdfb486ab1c5ac156fa351f155e75183cb8f10e42cc69c53",
    ]

    static func run(_ suite: TestSuite) {
        retiredArtStaysOut(suite)
        oneInk(suite, "MenuBarIcon.png", width: 20, height: 16)
        oneInk(suite, "MenuBarIcon@2x.png", width: 40, height: 32)
        oneInk(suite, "BrandMark.png")
        for name in ["BrandMark.png", "MenuBarIcon.png"] { readsSmall(suite, name) }
        panelFace(suite, "tosh-color-24.png", width: 28, height: 24)
        panelFace(suite, "tosh-color-24@2x.png", width: 57, height: 48)
        suite.expect(BlackHoleGlyph.pointSize == NSSize(width: 20, height: 16),
                     "the menu bar glyph is drawn at the size of its picture")
        for path in ["Resources/Brand/AppIcon.icns", "GPU/installer/assets/AppIcon.icns"] { icon(suite, path) }
    }

    private static func retiredArtStaysOut(_ suite: TestSuite) {
        var pictures = 0
        var hits: [String] = []
        for folder in ["Resources", "docs", "GPU/installer"] {
            let walk = FileManager.default.enumerator(at: root.appendingPathComponent(folder),
                                                      includingPropertiesForKeys: nil)
            for case let url as URL in walk ?? .init() {
                guard ["png", "icns", "jpg", "gif"].contains(url.pathExtension.lowercased()),
                      let data = try? Data(contentsOf: url) else { continue }
                pictures += 1
                let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                if retired.contains(hash) { hits.append(url.path) }
            }
        }
        suite.expect(pictures > 15, "the pictures are found from the repo root (\(pictures))")
        suite.expect(hits.isEmpty, "no retired logo is back in the repository: \(hits)")
    }

    /// A template image is read by its alpha alone, and the mark is tinted the same way: every
    /// visible pixel is pure black, some are solid and some are clear.
    private static func oneInk(_ suite: TestSuite, _ name: String, width: Int? = nil, height: Int? = nil) {
        guard let data = try? Data(contentsOf: brand.appendingPathComponent(name)),
              let picture = NSBitmapImageRep(data: data) else {
            suite.expect(false, "\(name) opens")
            return
        }
        if let width, let height {
            suite.expect(picture.pixelsWide == width && picture.pixelsHigh == height,
                         "\(name) is \(width)x\(height), it is \(picture.pixelsWide)x\(picture.pixelsHigh)")
        }
        var colored = 0, solid = 0, clear = 0
        for y in 0..<picture.pixelsHigh {
            for x in 0..<picture.pixelsWide {
                guard let color = picture.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                if color.alphaComponent == 0 { clear += 1; continue }
                if color.alphaComponent > 0.95 { solid += 1 }
                if color.redComponent + color.greenComponent + color.blueComponent > 0 { colored += 1 }
            }
        }
        suite.expect(colored == 0, "\(name) is one ink: \(colored) pixels have a color of their own")
        suite.expect(solid > 0 && clear > 0, "\(name) is a drawing: \(solid) solid pixels, \(clear) clear")
    }

    /// The first mark was a line drawing: 16 points tall on a 1x screen it was a scribble. Drawn
    /// at that size, two thirds of the head must be filled (it was 49%, and is 82% now). The
    /// head is measured row by row, from the first dark pixel to the last.
    private static func readsSmall(_ suite: TestSuite, _ name: String) {
        let height = 16
        guard let data = try? Data(contentsOf: brand.appendingPathComponent(name)),
              let picture = NSBitmapImageRep(data: data)?.cgImage else {
            suite.expect(false, "\(name) opens")
            return
        }
        let width = Int((Double(height * picture.width) / Double(picture.height)).rounded())
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue) else {
            suite.expect(false, "\(name) can be drawn")
            return
        }
        context.interpolationQuality = .high
        context.draw(picture, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let alpha = context.data?.assumingMemoryBound(to: UInt8.self) else { return }
        var head = 0, filled = 0
        for y in 0..<height {
            let dark = (0..<width).filter { alpha[y * context.bytesPerRow + $0] >= 128 }
            guard let first = dark.first, let last = dark.last else { continue }
            head += last - first + 1
            filled += dark.count
        }
        let share = head > 0 ? Double(filled) / Double(head) : 0
        suite.expect(share > 0.66, "\(name) at 16 points is a filled head: \(Int(share * 100))% of it")
    }

    /// The panel shows these pixel for pixel, 24 points tall.
    private static func panelFace(_ suite: TestSuite, _ name: String, width: Int, height: Int) {
        let picture = (try? Data(contentsOf: brand.appendingPathComponent(name))).flatMap { NSBitmapImageRep(data: $0) }
        suite.expect(picture?.pixelsWide == width && picture?.pixelsHigh == height, "\(name) is \(width)x\(height)")
    }

    /// macOS 26 puts a gray frame around the 16 and 32 pixel pictures of an .icns and none
    /// around the ones it scales down itself, so the icon starts at 64.
    private static func icon(_ suite: TestSuite, _ path: String) {
        guard let source = CGImageSourceCreateWithURL(root.appendingPathComponent(path) as CFURL, nil) else {
            suite.expect(false, "\(path) opens")
            return
        }
        let sides = (0..<CGImageSourceGetCount(source)).compactMap {
            (CGImageSourceCopyPropertiesAtIndex(source, $0, nil) as? [CFString: Any])?[kCGImagePropertyPixelWidth] as? Int
        }
        suite.expect(sides.min() == 64 && sides.max() == 1024, "\(path) goes from 64 to 1024 pixels: \(sides.sorted())")
    }
}
