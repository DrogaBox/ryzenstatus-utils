// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import Carbon.HIToolbox

/// Leaving a shortcut field with Tab. On macOS 14 the move has to wait for the
/// key press to be over, or Settings hangs.
enum ShortcutFieldTabTests {
    /// Never put on screen: it only keeps the focus and counts the moves.
    private final class Window: NSWindow {
        var forward = 0
        var back = 0
        override func selectNextKeyView(_ sender: Any?) { forward += 1 }
        override func selectPreviousKeyView(_ sender: Any?) { back += 1 }
    }

    private static func tab(_ modifiers: NSEvent.ModifierFlags = [], key: Int = kVK_Tab) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                         windowNumber: 0, context: nil, characters: "\t",
                         charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: UInt16(key))!
    }

    static func run(_ suite: TestSuite) {
        _ = NSApplication.shared
        func field(defers: Bool = true, navigation: Bool = true) -> (RecorderButton, Window) {
            let window = Window(contentRect: CGRect(x: 0, y: 0, width: 100, height: 100),
                                styleMask: .borderless, backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            let field = RecorderButton()
            field.defersKeyViewTraversal = defers
            field.keyboardNavigationEnabled = navigation
            window.contentView?.addSubview(field)
            window.makeFirstResponder(field)
            return (field, window)
        }
        func settle() {
            let turned = DispatchSemaphore(value: 0)
            DispatchQueue.main.async { turned.signal() }
            _ = MainThreadGateTests.turnMainLoop(until: turned, limit: 2)
        }

        let (forward, window) = field()
        forward.keyDown(with: tab())
        suite.expect(window.forward == 0, "nothing moves while the key press is being handled")
        settle()
        suite.expect(window.forward == 1 && window.back == 0, "Tab then moves on, once")

        let (back, other) = field()
        back.keyDown(with: tab(.shift))
        settle()
        suite.expect(other.back == 1 && other.forward == 0, "Shift-Tab moves back")

        let (left, gone) = field()
        left.keyDown(with: tab())
        gone.makeFirstResponder(nil)
        settle()
        suite.expect(gone.forward == 0, "a field that lost the focus meanwhile moves nothing")

        let (off, still) = field(navigation: false)
        off.keyDown(with: tab())
        let native = still.forward
        settle()
        suite.expect(still.forward == native, "with keyboard navigation off nothing is added to what macOS does")

        suite.expect(RecorderButton().defersKeyViewTraversal
                     == (ProcessInfo.processInfo.operatingSystemVersion.majorVersion < 15),
                     "newer systems keep their own way")
    }
}
