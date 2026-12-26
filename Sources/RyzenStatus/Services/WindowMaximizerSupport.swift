// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import CoreGraphics
import Foundation

enum WindowMaximizerSupport {
    /// How far below a window's top edge its buttons can sit: the same reach
    /// the traffic light lookup gives them, whatever the window's title bar.
    private static let buttonBand: CGFloat = 46

    /// Whether a press here could be on a green button at all, asked of the
    /// window server's list alone so the tap can let every other click go
    /// without the main thread. A yes is only a reason to look properly.
    ///
    /// The app's own windows answer for their whole title bar: their buttons
    /// are found through AppKit, on whichever side the layout puts them.
    static func mayPressGreenButton(at point: CGPoint,
                                    windows: [[String: Any]],
                                    ownProcessID: pid_t) -> Bool {
        let overOwnTitleBar = windows.contains { window in
            guard (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == ownProcessID,
                  let bounds = WindowServerSupport.bounds(from: window),
                  bounds.insetBy(dx: -2, dy: -2).contains(point) else { return false }
            return point.y <= bounds.minY + buttonBand
        }
        return overOwnTitleBar
            || WindowServerSupport.trafficLightCandidate(in: windows,
                                                         at: point,
                                                         button: .zoom,
                                                         ownProcessID: ownProcessID,
                                                         pidIsEligible: { _ in true }) != nil
    }

    /// An app on the exception list keeps the green button's own behavior, so
    /// a game, an emulator or a player can still enter macOS full screen.
    static func excludes(bundleIdentifier: String?, excludedBundleIdentifiers: [String]) -> Bool {
        guard let bundleIdentifier else { return false }
        return Defaults.sanitizedBundleIdentifierList(excludedBundleIdentifiers).contains(bundleIdentifier)
    }

    /// A button drawn by the app itself is recognized by its subrole. Only the
    /// zoom button may fall back to the app's own action: pressing a full
    /// screen button would enter the full screen the user opted out of.
    static func greenButtonAllowsNativeFallback(subrole: String?) -> Bool? {
        switch subrole {
        case "AXZoomButton": return true
        case "AXFullScreenButton": return false
        default: return nil
        }
    }

    /// The green button of a window on a native fullscreen Space keeps its own
    /// behavior, which leaves fullscreen. Maximizing as well would grow the
    /// window again as it comes out. The Space decides even when
    /// Accessibility does not report AXFullScreen for the element under the
    /// pointer, as with the title bar revealed at the top of a fullscreen Space
    /// or a window still on its way out. Only a window that lives on
    /// fullscreen Spaces alone counts: one shown on every desktop may also be
    /// listed on a fullscreen Space and still maximizes.
    static func leavesGreenButtonToSystem(windowSpaces: [[UInt64]], fullscreenSpaces: Set<UInt64>) -> Bool {
        windowSpaces.contains { spaces in
            !spaces.isEmpty && spaces.allSatisfy { fullscreenSpaces.contains($0) }
        }
    }

    /// Some apps keep a window edge out from under a Dock at the side of the
    /// screen and refuse a size that would put it there: a window dragged in
    /// from another display stays wider than the target, by a few points or by
    /// the whole Dock. Within the frame tolerance that still reads as done while
    /// the window sits under the Dock, so any excess counts, not only one past
    /// the tolerance; half a point absorbs rounding.
    static func overshoots(_ actual: CGSize, target: CGSize) -> Bool {
        actual.width > target.width + 0.5 || actual.height > target.height + 0.5
    }

    /// Taking the target size a tolerance up and to the left keeps the far
    /// edges clear of the Dock, so those apps accept it in full; the move back
    /// onto the target is not limited the same way and lands where native zoom
    /// does. Growing into the target instead stops a point short.
    static func approachOrigin(for target: CGPoint, tolerance: CGFloat) -> CGPoint {
        CGPoint(x: target.x - tolerance, y: target.y - tolerance)
    }
}
