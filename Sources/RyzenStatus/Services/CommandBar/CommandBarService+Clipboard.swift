// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import Carbon.HIToolbox

/// Pasting from the clipboard history.
extension CommandBarService {
    /// Pastes one history item at the caret. The panel never activated, so
    /// the target app still has focus; all this does is put the item on the
    /// clipboard, wait for a clean keyboard and press ⌘V for the person.
    func paste(_ entry: ClipboardHistoryEntry) {
        hide()
        if NSWorkspace.shared.frontmostApplication?.processIdentifier
            == ProcessInfo.processInfo.processIdentifier {
            NSSound.beep()
            return
        }
        // Without Accessibility the synthetic paste is dropped by the system.
        // Asking first matters: writing the item to the clipboard and then
        // failing would throw away what the person had copied, for nothing.
        guard AXIsProcessTrusted() else {
            if promptedForAccessibility {
                NSSound.beep()
            } else {
                promptedForAccessibility = true
                Permissions.shared.requestAccessibility()
            }
            return
        }
        ClipboardHistoryService.shared.copy(entry) { copied in
            guard copied else {
                NSSound.beep()
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                Self.postPasteWhenModifiersReleased(attempt: 0)
            }
        }
    }

    /// The proven dance: ⌘V posted while the summoning chord is still held
    /// merges with those modifiers and stops being a paste in the target
    /// app, so wait for a clean keyboard first (15 ms polls, ~1.5 s cap,
    /// then a settle beat). Secure input means a password field; leave it be.
    private static func postPasteWhenModifiersReleased(attempt: Int) {
        let held = CGEventSource.flagsState(.combinedSessionState)
            .intersection([.maskCommand, .maskAlternate, .maskShift, .maskControl])
        if attempt >= 100 {
            NSSound.beep()
            return
        }
        guard held.isEmpty else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.015) {
                postPasteWhenModifiersReleased(attempt: attempt + 1)
            }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            guard !IsSecureEventInputEnabled() else {
                NSSound.beep()
                return
            }
            // The key that is ⌘V on the current keyboard, not its QWERTY spot.
            let paste = GlobalShortcut.pasteKeyCode
            guard let source = CGEventSource(stateID: .hidSystemState),
                  let keyDown = CGEvent(keyboardEventSource: source,
                                        virtualKey: paste,
                                        keyDown: true),
                  let keyUp = CGEvent(keyboardEventSource: source,
                                      virtualKey: paste,
                                      keyDown: false)
            else { return }
            keyDown.flags = .maskCommand
            keyUp.flags = .maskCommand
            keyDown.post(tap: .cghidEventTap)
            keyUp.post(tap: .cghidEventTap)
        }
    }
}
