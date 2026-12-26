// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// A view of the island that moves on its own for as long as it shows.
protocol NotchMovingView: NSView {
    /// Starts or stops the motion, asking `NotchFullscreenMotion.allows` again.
    func syncMotion()
}

/// Rests that motion on a display an app covers in full screen. The island sits
/// above the app, so each step there makes the window server compose the whole
/// display, and a game loses its even pace.
///
/// A game can enter or leave its full screen with no Space or app change to
/// announce it, so the windows are listed every two seconds, off the main
/// thread and only while something would move.
enum NotchFullscreenMotion {
    static let interval: TimeInterval = 2
    /// Tests put their own answer here.
    static var check: (@escaping (Set<CGDirectDisplayID>) -> Void) -> Void = {
        NotchAppFullscreen.checkCoveredDisplays(then: $0)
    }

    /// The island is open: somebody is looking at it, so it moves as always.
    static var isOpen: () -> Bool = { NotchService.shared.expanded }

    private static var covered = Set<CGDirectDisplayID>()
    private static let views = NSHashTable<NSView>.weakObjects()
    private static var timer: Timer?

    static var isChecking: Bool { timer != nil }

    /// Whether `view` may move now. `wants`: it shows and has something to move.
    static func allows(_ view: NotchMovingView, wants: Bool) -> Bool {
        guard wants else {
            views.remove(view)
            if views.anyObject == nil { stop() }
            return false
        }
        views.add(view)
        start()
        guard !covered.isEmpty, let screen = view.window?.screen else { return true }
        return !covered.contains(screen.notchDisplayID) || isOpen()
    }

    private static func start() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: interval, repeats: true) { _ in look() }
        timer.tolerance = interval / 4
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        look()
    }

    private static func stop() {
        timer?.invalidate()
        timer = nil
        covered = []
    }

    static func look() {
        // A view let go without a word is no longer on the list.
        guard views.anyObject != nil else { stop(); return }
        check { displays in
            guard timer != nil, !displays.isEmpty || !covered.isEmpty else { return }
            covered = displays
            // Also with the same answer: the island may have opened or closed since.
            for case let view as NotchMovingView in views.allObjects { view.syncMotion() }
        }
    }
}
