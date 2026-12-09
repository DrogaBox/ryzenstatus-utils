// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import SwiftUI

/// Windows that draw at 2× whatever display they belong to. They are never
/// ordered in, sit far outside every display, and AppKit may not pull them
/// back onto one.
/// They also report themselves key and main, so they draw the way the
/// window in front does (colored window buttons, accent selections).
final class ReadmeWindow: NSWindow {
    override var backingScaleFactor: CGFloat { ReadmeRender.scale }
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    // The title bar asks these, not isKeyWindow, for its active look.
    @objc(_hasActiveAppearance) func readmeActiveAppearance() -> Bool { true }
    @objc(_hasActiveAppearanceIgnoringKeyFocus) func readmeActiveAppearanceIgnoringFocus() -> Bool { true }
    @objc(_hasKeyAppearance) func readmeKeyAppearance() -> Bool { true }
    @objc(_hasMainAppearance) func readmeMainAppearance() -> Bool { true }
}

final class ReadmeSettingsWindow: SettingsWindow {
    // Views that draw only while their window is on a display (the island
    // preview) take this one as shown.
    override var isVisible: Bool { true }
    override var occlusionState: NSWindow.OcclusionState { .visible }
    override var backingScaleFactor: CGFloat { ReadmeRender.scale }
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    // The title bar asks these, not isKeyWindow, for its active look.
    @objc(_hasActiveAppearance) func readmeActiveAppearance() -> Bool { true }
    @objc(_hasActiveAppearanceIgnoringKeyFocus) func readmeActiveAppearanceIgnoringFocus() -> Bool { true }
    @objc(_hasKeyAppearance) func readmeKeyAppearance() -> Bool { true }
    @objc(_hasMainAppearance) func readmeMainAppearance() -> Bool { true }
}

/// The colored track of a switch that is on. On macOS 26 that track is a
/// glass layer the window server composites, which a view-level capture
/// leaves out (the switch shows grey). This draws it in the switch's own
/// bounds, with the switch's own tint, only for the capture.
final class OnSwitchTrack: NSView {
    private let track: NSColor
    private let dimmed: Bool

    init(frame: NSRect, track: NSColor, dimmed: Bool) {
        self.track = track
        self.dimmed = dimmed
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func draw(_ dirtyRect: NSRect) {
        let alpha: CGFloat = dimmed ? 0.45 : 1
        let bounds = self.bounds
        track.withAlphaComponent(alpha).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
        // The knob, in NSSwitch's proportions: 32 of 54 pt wide and 2 of
        // 24 pt inside the track at the regular size.
        let inset = bounds.height / 12
        let knobWidth = bounds.width * 32 / 54
        let knob = NSRect(x: bounds.maxX - inset - knobWidth, y: bounds.minY + inset,
                          width: knobWidth, height: bounds.height - 2 * inset)
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.25 * alpha)
        shadow.shadowBlurRadius = 2
        shadow.shadowOffset = NSSize(width: 0, height: -0.5)
        NSGraphicsContext.saveGraphicsState()
        shadow.set()
        NSColor(white: 0.93, alpha: alpha).setFill()
        NSBezierPath(roundedRect: knob, xRadius: knob.height / 2, yRadius: knob.height / 2).fill()
        NSGraphicsContext.restoreGraphicsState()
    }
}

enum ReadmeRender {
    /// Read by the samplers patched in the renderer's copy of
    /// the sources (HOLDS in the script): while true, sample data stays as set.
    static var holdsModels = true
    static let scale: CGFloat = 2
    /// Far outside any display arrangement.
    static let offscreenOrigin = NSPoint(x: 20_000, y: 20_000)

    /// Lets SwiftUI settle: state changes land on the next run loop turns.
    /// Every few milliseconds it checks that no window of this process
    /// reached a display; one that did stops the renderer at once.
    @MainActor
    static func settle(_ seconds: TimeInterval = 0.8) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            RunLoop.main.run(until: min(end, Date().addingTimeInterval(0.02)))
            enforceOffscreen()
        }
    }

    @MainActor
    static func enforceOffscreen() {
        for window in NSApp.windows where window.isVisible {
            guard NSScreen.screens.contains(where: { $0.frame.intersects(window.frame) }) else { continue }
            window.orderOut(nil)
            FileHandle.standardError.write(Data("✗ A \(type(of: window)) window reached a display at \(window.frame); stopped.\n".utf8))
            exit(3)
        }
    }

    /// Draws `view` into a PNG at `scale`, in sRGB.
    @MainActor
    static func write(_ view: NSView, to url: URL, rect: NSRect? = nil) {
        view.layoutSubtreeIfNeeded()
        let overlays = addOnSwitchTracks(in: view)
        let glass = flattenGlass(in: view)
        defer {
            overlays.forEach { $0.removeFromSuperview() }
            glass()
        }
        view.displayIfNeeded()
        let vibrancy = view.layer.map { bakeVibrancy(in: $0) } ?? {}
        defer { vibrancy() }
        let bounds = rect ?? view.bounds
        guard let rep = view.bitmapImageRepForCachingDisplay(in: bounds) else {
            fatalError("no bitmap for \(url.lastPathComponent)")
        }
        view.cacheDisplay(in: bounds, to: rep)
        let tagged = rep.retagging(with: .sRGB) ?? rep
        guard let png = tagged.representation(using: .png, properties: [:]) else {
            fatalError("no PNG for \(url.lastPathComponent)")
        }
        do { try png.write(to: url) } catch { fatalError("\(url.path): \(error)") }
        print("  ✓ \(url.lastPathComponent) \(rep.pixelsWide)×\(rep.pixelsHigh)")
    }

    @MainActor
    static func addOnSwitchTracks(in root: NSView) -> [NSView] {
        var added: [NSView] = []
        func visit(_ view: NSView) {
            if let control = view as? NSSwitch, control.state == .on, !control.isHiddenOrHasHiddenAncestor {
                // `trackColor` holds SwiftUI's tint; nil means the accent color.
                let tint = (control.value(forKey: "trackColor") as? NSColor) ?? .controlAccentColor
                var resolved = tint
                control.effectiveAppearance.performAsCurrentDrawingAppearance {
                    resolved = tint.usingColorSpace(.sRGB) ?? tint
                }
                let overlay = OnSwitchTrack(frame: control.bounds, track: resolved, dimmed: !control.isEnabled)
                control.addSubview(overlay)
                added.append(overlay)
            }
            view.subviews.forEach(visit)
        }
        visit(root)
        return added
    }

    /// Liquid Glass (the Settings sidebar, the toolbar's button platter) is
    /// composited by the window server; a view-level capture draws its shape
    /// as a white slab over the content, and backdrop layers as black. For
    /// the capture the glass shape and the backdrops step aside, and the
    /// glass view gets the flat fill and rim it shows in dark mode (sampled
    /// from a window-server screenshot of the same window). Returns the undo.
    @MainActor
    static func flattenGlass(in root: NSView) -> () -> Void {
        var undo: [() -> Void] = []
        func hide(_ view: NSView) {
            guard !view.isHidden else { return }
            view.isHidden = true
            undo.append { view.isHidden = false }
        }
        func visit(_ view: NSView) {
            let name = String(describing: type(of: view))
            if name == "BackdropView" { hide(view); return }
            if name.contains("Glass") {
                // The glass shape lives in a private hosting view next to the content.
                view.subviews.filter { String(describing: type(of: $0)).hasPrefix("_NSCoreHostingView") }.forEach(hide)
            }
            if name.contains("GlassEffectView"), let layer = view.layer {
                let saved = (layer.backgroundColor, layer.cornerRadius, layer.borderWidth, layer.borderColor)
                let isSidebar = name.contains("Concentric")
                layer.backgroundColor = isSidebar
                    ? CGColor(srgbRed: 22 / 255, green: 21 / 255, blue: 23 / 255, alpha: 1)
                    : CGColor(srgbRed: 25 / 255, green: 25 / 255, blue: 26 / 255, alpha: 1)
                layer.cornerRadius = isSidebar ? 18 : view.bounds.height / 2
                layer.borderWidth = isSidebar ? 1 : 0.5
                layer.borderColor = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: isSidebar ? 0.13 : 0.1)
                undo.append {
                    layer.backgroundColor = saved.0
                    layer.cornerRadius = saved.1
                    layer.borderWidth = saved.2
                    layer.borderColor = saved.3
                }
            }
            view.subviews.forEach(visit)
        }
        visit(root)
        return { undo.reversed().forEach { $0() } }
    }

    /// Text and symbols on glass draw in a neutral color that a
    /// vibrantColorMatrix filter maps to the final one at composite time; a
    /// layer render skips filters, so sidebar labels come out black. Each
    /// such layer is drawn on its own with what it holds, the filter's own matrix applied to
    /// its pixels, and the result stands in for it during the capture.
    /// Returns the undo.
    @MainActor
    static func bakeVibrancy(in root: CALayer) -> () -> Void {
        var undo: [() -> Void] = []
        let matrix = vibrantMatrix(of:)
        func bake(_ layer: CALayer, _ m: [Float]) {
            guard let parent = layer.superlayer, layer.bounds.width >= 1, layer.bounds.height >= 1 else { return }
            let width = Int((layer.bounds.width * scale).rounded(.up))
            let height = Int((layer.bounds.height * scale).rounded(.up))
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let data = context.data else { return }
            if layer.contentsAreFlipped() {
                context.translateBy(x: 0, y: CGFloat(height))
                context.scaleBy(x: 1, y: -1)
            }
            context.scaleBy(x: scale, y: scale)
            layer.render(in: context)
            let pixels = data.assumingMemoryBound(to: UInt8.self)
            for i in 0..<(width * height) {
                let a = Float(pixels[i * 4 + 3]) / 255
                guard a > 0 else { continue }
                let r = Float(pixels[i * 4]) / 255 / a
                let g = Float(pixels[i * 4 + 1]) / 255 / a
                let b = Float(pixels[i * 4 + 2]) / 255 / a
                func channel(_ row: Int) -> Float {
                    let k = row * 5
                    return min(1, max(0, m[k] * r + m[k + 1] * g + m[k + 2] * b + m[k + 3] * a + m[k + 4]))
                }
                let na = channel(3)
                pixels[i * 4] = UInt8(channel(0) * na * 255)
                pixels[i * 4 + 1] = UInt8(channel(1) * na * 255)
                pixels[i * 4 + 2] = UInt8(channel(2) * na * 255)
                pixels[i * 4 + 3] = UInt8(na * 255)
            }
            let baked = CALayer()
            baked.contents = context.makeImage()
            baked.contentsScale = scale
            baked.frame = layer.frame
            parent.insertSublayer(baked, above: layer)
            layer.isHidden = true
            undo.append { baked.removeFromSuperlayer(); layer.isHidden = false }
        }
        func visit(_ layer: CALayer) {
            guard !layer.isHidden else { return }
            let sublayers = layer.sublayers ?? []
            // A vibrant layer is drawn with everything under it.
            if let m = matrix(layer) { bake(layer, m); return }
            sublayers.forEach(visit)
        }
        visit(root)
        return { undo.reversed().forEach { $0() } }
    }

    /// The 4×5 color matrix of a layer's vibrantColorMatrix filter, if any.
    static func vibrantMatrix(of layer: CALayer) -> [Float]? {
        for filter in layer.filters ?? [] {
            guard let object = filter as? NSObject, "\(object)".contains("vibrantColorMatrix"),
                  let value = object.value(forKey: "inputColorMatrix") as? NSValue else { continue }
            var m = [Float](repeating: 0, count: 20)
            value.getValue(&m, size: MemoryLayout<Float>.stride * 20)
            return m
        }
        return nil
    }

    /// Debugging aid: READMERENDER_DUMP=1 lists the views whose class names
    /// suggest glass, materials or split views, with their frames.
    @MainActor
    static func dumpGlassViews(_ root: NSView, label: String) {
        guard ProcessInfo.processInfo.environment["READMERENDER_DUMP"] == "1" else { return }
        print("— views in \(label)")
        func visit(_ view: NSView, _ depth: Int) {
            let name = String(describing: type(of: view))
            if ["Glass", "Effect", "Split", "Portal", "Toolbar", "Sidebar", "Backdrop", "Material", "Titlebar"]
                .contains(where: { name.contains($0) }) {
                print(String(repeating: "  ", count: min(depth, 20)) + "\(name) \(view.frame) layer=\(view.layer.map { String(describing: type(of: $0)) } ?? "-")")
                if name.contains("GlassEffectView"), let layer = view.layer {
                    func layers(_ l: CALayer, _ d: Int) {
                        print(String(repeating: "  ", count: d + 2) + "· \(type(of: l)) \(l.frame) hidden=\(l.isHidden) bg=\(l.backgroundColor.map { "\($0)" } ?? "-") contents=\(l.contents != nil) filters=\(l.filters?.count ?? 0)")
                        if d < 3 { (l.sublayers ?? []).forEach { layers($0, d + 1) } }
                    }
                    layers(layer, 0)
                }
            }
            view.subviews.forEach { visit($0, depth + 1) }
        }
        visit(root, 0)
        func layers(_ layer: CALayer, _ depth: Int) {
            if let m = vibrantMatrix(of: layer) {
                let rounded = m.map { (($0 * 100).rounded() / 100) }
                print("  vibrant d\(depth) \(type(of: layer)) \(layer.frame.size) sub=\(layer.sublayers?.count ?? 0) hidden=\(layer.isHidden) \(rounded)")
            }
            (layer.sublayers ?? []).forEach { layers($0, depth + 1) }
        }
        if let layer = root.layer { layers(layer, 0) }
    }
}
