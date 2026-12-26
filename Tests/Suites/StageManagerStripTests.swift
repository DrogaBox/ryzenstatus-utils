// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import CoreGraphics

/// The room left for Stage Manager's recent apps, only where there are any.
enum StageManagerStripTests {
    static func run(_ suite: TestSuite) {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let visible = CGRect(x: 0, y: 48, width: 1440, height: 827)
        func adjusted(_ strip: [CGRect], screen: CGRect = screen, visible: CGRect = visible,
                      dock: String = "bottom", on: Bool = true) -> CGRect {
            WindowStageManagerSupport.adjustedFrame(visibleFrame: visible, screenFrame: screen, enabled: true,
                                                    stageManagerEnabled: on, autoHide: false, dockPosition: dock,
                                                    rightToLeft: false, stripFrames: strip)
        }
        let shown = CGRect(x: 8, y: 200, width: 120, height: 400)
        let parked = CGRect(x: -246, y: 200, width: 175, height: 161)
        suite.expect(adjusted([]) == visible, "a display with no recent apps keeps its whole width")
        suite.expect(adjusted([shown]).minX == 136, "a strip on screen is measured, as before")
        suite.expect(adjusted([parked]).minX == 75, "a strip that a window covers still gets its room")
        suite.expect(adjusted([CGRect(x: 1511, y: 200, width: 175, height: 161)], dock: "left").maxX == 1365,
                     "also on the right, when the Dock is on the left")
        let next = screen.offsetBy(dx: 1440, dy: 0), nextVisible = visible.offsetBy(dx: 1440, dy: 0)
        suite.expect(adjusted([parked], screen: next, visible: nextVisible) == nextVisible,
                     "the strip of one display takes nothing from the next")
        suite.expect(adjusted([screen, CGRect(x: 600, y: 200, width: 120, height: 400),
                               CGRect(x: 8, y: 200, width: 12, height: 12)]) == visible,
                     "the desktop, a window being dragged and tiny pictures are not a strip")
        suite.expect(adjusted([shown], on: false) == visible, "with Stage Manager off nothing is reserved")
    }
}
