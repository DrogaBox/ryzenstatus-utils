// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// The Features list keeps its rows still while a notice above them comes and
/// goes. A real scroll view with no window: nothing is shown.
enum FeatureListScrollTests {
    private final class Page: NSView {
        override var isFlipped: Bool { true }
    }

    static func run(_ suite: TestSuite) {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 300, height: 400))
        let page = Page(frame: NSRect(x: 0, y: 0, width: 300, height: 2000))
        let header = FeatureHubScrollAnchor.AnchorView(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
        scroll.documentView = page
        page.addSubview(header)
        let clip = scroll.contentView
        func settle() { _ = MainThreadGateTests.turnMainLoop(until: DispatchSemaphore(value: 0), limit: 0.05) }
        /// The notice changes the page first and the header after it, as the
        /// two layouts do.
        func notice(_ shown: Bool) {
            page.setFrameSize(NSSize(width: 300, height: shown ? 2000 : 1950))
            header.setFrameSize(NSSize(width: 300, height: shown ? 100 : 50))
        }
        func scrollTo(_ y: CGFloat) {
            clip.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(clip)
            settle()
        }
        settle()

        scrollTo(1600)
        suite.expect(clip.bounds.minY == 1600, "the list starts at its bottom (\(clip.bounds.minY))")
        notice(false)
        suite.expect(clip.bounds.minY == 1550, "a shorter page moves the view at once (\(clip.bounds.minY))")
        notice(true)
        settle()
        suite.expect(clip.bounds.minY == 1600,
                     "a notice that leaves and comes back at once leaves the last rows in place (\(clip.bounds.minY))")

        scrollTo(1000)
        notice(false)
        settle()
        suite.expect(clip.bounds.minY == 950, "a notice that leaves does not move the row in view (\(clip.bounds.minY))")
        notice(true)
        settle()
        suite.expect(clip.bounds.minY == 1000, "nor does one that comes back (\(clip.bounds.minY))")

        notice(false)
        clip.scroll(to: NSPoint(x: 0, y: 700))
        settle()
        suite.expect(clip.bounds.minY == 700, "a scroll made meanwhile is kept (\(clip.bounds.minY))")
        notice(true)
        settle()

        // A taller window, then a notice, with no scroll in between.
        scrollTo(1000)
        scroll.setFrameSize(NSSize(width: 300, height: 500))
        settle()
        notice(false)
        settle()
        suite.expect(clip.bounds.minY == 950, "the next notice counts with the new height (\(clip.bounds.minY))")
        header.stop()
    }
}
