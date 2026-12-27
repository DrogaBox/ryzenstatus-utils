// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import Carbon.HIToolbox
import SwiftUI

/// The bar's window: showing it, moving it, and what closes it.
extension CommandBarService {
    /// Borderless panels refuse key status by default, and the bar's field
    /// needs it for typing while the target app stays active.
    private final class KeyableBarPanel: OverlayPanel {
        override var canBecomeKey: Bool { true }
    }

    func ensurePanel() -> NSPanel {
        if let panel { return panel }
        let panel = KeyableBarPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 380),
                                    styleMask: [.borderless, .nonactivatingPanel],
                                    backing: .buffered,
                                    defer: false)
        panel.title = "RyzenStatus"
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = false
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let host = NSHostingController(rootView: CommandBarView())
        host.sizingOptions = .preferredContentSize
        panel.contentViewController = host
        self.panel = panel
        return panel
    }

    /// Centered, a bit above the middle of the screen the pointer is on:
    /// where the eye already is, and where the system's own search field
    /// puts itself. Anchored by the top edge so the list can grow and shrink
    /// below a field that never moves. Wherever the person dragged the bar
    /// away from that spot is added on, so the choice survives the close.
    func position(_ panel: NSPanel, animated: Bool = false) {
        panel.contentViewController?.view.layoutSubtreeIfNeeded()
        let size = panel.contentViewController?.view.fittingSize ?? NSSize(width: 560, height: 380)
        // Decided once, here: moving the pointer to another display while
        // typing must not clamp the panel against a screen it is not on.
        let screen = NSScreen.pointerVisibleFrame
        panelScreen = screen
        let offset = positionOffset
        let origin = CommandBarPreferences.clampedPanelOrigin(
            size: size, in: screen, offset: offset)
        panel.setFrame(NSRect(origin: origin, size: size),
                       display: true,
                       animate: animated)
    }

    /// How far the person dragged the bar from the spot it would otherwise
    /// open on.
    var positionOffset: CGSize {
        CommandBarPreferences.decodePositionOffset(
            UserDefaults.standard.string(forKey: DefaultsKey.commandBarPositionOffset) ?? "")
    }


    /// Clamps and saves only after the person's drag has ended. Programmatic
    /// positioning and content-driven resizing never rewrite this preference.
    func finishPanelDrag() {
        guard let panel else { return }
        let screen = panel.screen?.visibleFrame ?? panelScreen ?? NSScreen.pointerVisibleFrame
        panelScreen = screen
        let draggedOffset = CGSize(
            width: panel.frame.midX - screen.midX,
            height: panel.frame.maxY - (screen.minY + screen.height * 0.72))
        let origin = CommandBarPreferences.clampedPanelOrigin(
            size: panel.frame.size, in: screen, offset: draggedOffset)
        if panel.frame.origin != origin { panel.setFrameOrigin(origin) }
        let offset = CGSize(width: panel.frame.midX - screen.midX,
                            height: panel.frame.maxY - (screen.minY + screen.height * 0.72))
        let encoded = CommandBarPreferences.encodePositionOffset(offset)
        if encoded.isEmpty {
            UserDefaults.standard.removeObject(forKey: DefaultsKey.commandBarPositionOffset)
        } else {
            UserDefaults.standard.set(encoded, forKey: DefaultsKey.commandBarPositionOffset)
        }
        hasCustomPosition = !encoded.isEmpty
    }

    /// The way back: a double-click on the mark, or the button in Settings,
    /// returns the bar to the spot it opens on by default, with the same
    /// short slide it took on the way there.
    func resetPanelPosition() {
        UserDefaults.standard.removeObject(forKey: DefaultsKey.commandBarPositionOffset)
        hasCustomPosition = false
        guard let panel, panel.isVisible, presentation == .window else { return }
        position(panel, animated: true)
    }


    private func handleUninstallKey(_ keyCode: Int, searchFieldFocused: Bool) -> Bool {
        if keyCode == kVK_Escape {
            stepBack()
            return true
        }
        if (keyCode == kVK_Return || keyCode == kVK_ANSI_KeypadEnter), searchFieldFocused {
            runSelected()
            return true
        }
        return false
    }

    func installMonitors(for panel: NSPanel) {
        removeMonitors()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak panel] event in
            guard let self, let panel, event.window === panel else { return event }
            // A key while the drop still falls shows the bar at once, before
            // the field and its search take the key. Escape closes it instead.
            if self.presentation == .droplet, event.keyCode != 53 { CommandBarDroplet.shared.hurry() }

            // While a language is composing a character (Japanese, Korean,
            // Chinese, and dead keys for accents) Return confirms the
            // candidate and the arrows walk it. Taking those keys here would
            // make the field unusable in five of the languages the app
            // speaks, so composition always wins.
            if self.fieldIsComposing(in: panel) { return event }

            // Without the recording tap the monitors keep a captured key's
            // repeats and release with the recording after it ends. A fresh
            // press is never swallowed for a release the monitor did not see.
            // The tap-based drain does the same inside the tap.
            if !self.recordingTapAvailable {
                var capturing = false
                if case .capturingShortcut = self.mode { capturing = true }
                switch self.fallbackRouter.routeDown(
                    keyCode: Int64(event.keyCode),
                    captureIsActive: capturing,
                    isRepeat: event.isARepeat) {
                case .swallow:
                    return nil
                case .record:
                    break
                }
            }

            // Listening for a combination: every key belongs to the person,
            // except the two that mean "never mind" and "take it off". The
            // recording tap is the primary path; this is the fallback when
            // that tap cannot exist.
            if case .capturingShortcut = self.mode {
                self.handleCaptureKey(
                    keyCode: Int64(event.keyCode),
                    modifiers: GlobalShortcutModifiers(eventFlags: event.modifierFlags))
                return nil
            }

            let navigationModifiers = event.modifierFlags
                .intersection([.command, .option, .shift, .control])
            if event.modifierFlags.contains(.command) {
                // `characters` is the Command-aware key macOS resolves: it
                // follows remapped Latin layouts and supplies the positional
                // Latin equivalent when the active layout is non-Latin. Option
                // rewrites it into the alternate glyph, and the app's own menu
                // owns ⌥⌘H, so while Option is held the unmodified reading is
                // the one that still names the key to swallow.
                let key = (event.modifierFlags.contains(.option)
                    ? event.charactersIgnoringModifiers
                    : event.characters)?.lowercased()
                switch key {
                case "q", "w", "m", "h":
                    // The app's menu owns these combinations and the panel is
                    // key, so they would quit, close or hide RyzenStatus while
                    // the person believes they are acting on the app the bar
                    // is floating over.
                    return nil
                case ",":
                    self.hide()
                    Task { @MainActor in
                        SettingsRouter.shared.page = .commandBar
                        (NSApp.delegate as? AppDelegate)?.openSettingsWindow()
                    }
                    return nil
                case "k":
                    self.openActions()
                    return nil
                case "p":
                    if let entry = self.selectedEntry, !entry.isAnswer,
                       CommandBarPreferences.acceptsPin(rowID: entry.id) {
                        self.togglePin(entry)
                    }
                    return nil
                case "a" where navigationModifiers == [.command]:
                    return NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: panel) ? nil : event
                case "c" where navigationModifiers == [.command]:
                    return NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: panel) ? nil : event
                case "x" where navigationModifiers == [.command]:
                    return NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: panel) ? nil : event
                case "v" where navigationModifiers == [.command]:
                    return NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: panel) ? nil : event
                default:
                    break
                }
            }
            // ⌘Return shows the selected row where it lives. Guarded by the
            // row's own rule, so a row with nowhere to go hands the keys back
            // and Return goes on meaning what it always did.
            if event.modifierFlags.contains(.command),
               Int(event.keyCode) == kVK_Return || Int(event.keyCode) == kVK_ANSI_KeypadEnter {
                if case .search = self.mode, let entry = self.selectedEntry,
                   entry.canRevealInFinder {
                    self.revealInFinder(entry)
                    return nil
                }
            }
            if self.mode.ignoresRepeatedReturn(Int(event.keyCode), isRepeat: event.isARepeat) {
                return nil
            }
            // In a checklist, native controls own Tab, Space and arrows.
            // Only Return in the search field means the flow's primary action.
            if self.mode.isUninstallFlow {
                return self.handleUninstallKey(Int(event.keyCode),
                                               searchFieldFocused: panel.firstResponder is NSTextView)
                    ? nil : event
            }
            switch Int(event.keyCode) {
            case kVK_Escape:
                self.stepBack()
                return nil
            case kVK_Return, kVK_ANSI_KeypadEnter:
                self.runSelected()
                return nil
            case kVK_UpArrow:
                // Keep the existing selection behavior even while a shortcut
                // modifier is still held.
                self.stepSelection(-1)
                return nil
            case kVK_DownArrow:
                self.stepSelection(1)
                return nil
            case kVK_LeftArrow:
                // Bare arrows walk tiles. Modified arrows keep their field
                // meaning when text is present; with an empty field they also
                // walk the grid, including while its shortcut modifiers remain held.
                if CommandBarEmojiGridNavigation.consumesHorizontalArrow(
                    gridIsNavigable: self.isEmojiGridNavigable,
                    modifiersPresent: !navigationModifiers.isEmpty,
                    queryIsEmpty: self.query.isEmpty) {
                    self.moveSelectionInGrid(-1, 0, columns: self.emojiGridColumns)
                    return nil
                }
                // Handed back untouched when there is no grid to walk.
                return self.moveCategory(-1) ? nil : event
            case kVK_RightArrow:
                if CommandBarEmojiGridNavigation.consumesHorizontalArrow(
                    gridIsNavigable: self.isEmojiGridNavigable,
                    modifiersPresent: !navigationModifiers.isEmpty,
                    queryIsEmpty: self.query.isEmpty) {
                    self.moveSelectionInGrid(1, 0, columns: self.emojiGridColumns)
                    return nil
                }
                return self.moveCategory(1) ? nil : event
            case kVK_Tab:
                self.completeSelection()
                return nil
            default:
                // ⌘1…⌘9 run by position; plain digits belong to the field.
                if event.modifierFlags.contains(.command),
                   let index = Self.digitIndex(for: event.keyCode) {
                    self.run(at: index)
                    return nil
                }
                if navigationModifiers == [.control],
                   let key = event.charactersIgnoringModifiers?.lowercased() {
                    // Match the typed letter so alternate keyboard layouts
                    // follow the keys the person sees.
                    switch key {
                    case "n":
                        // Same ↓ in the footer's own hint, including the
                        // grid's whole-row step.
                        self.stepSelection(1)
                        return nil
                    case "p":
                        self.stepSelection(-1)
                        return nil
                    default:
                        break
                    }
                }
                // Typing while a confirmation is up takes the confirmation
                // down. Otherwise a destructive Return stays armed behind
                // what looks like an ordinary search.
                if case .confirm = self.mode { self.stepBack() }
                if case .naming = self.mode { self.aliasWarning = nil }
                // A key typed before the field took the keyboard goes to it, or
                // waits for it while the island is still drawing the bar.
                if !(panel.firstResponder is NSTextView), !self.focusField(in: panel),
                   self.presentation == .island {
                    self.pendingKeys.append(event)
                    DispatchQueue.main.async { self.deliverPendingKeys() }
                    return nil
                }
                return event
            }
        }
        // The fallback drain's debts live in these monitors: a captured
        // key's release ends its hold. With the tap the drain is the tap's
        // own; the monitors then only watch, and this stays a no-op.
        keyUpMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { [weak self, weak panel] event in
            guard let self, let panel, event.window === panel else { return event }
            if !self.recordingTapAvailable,
               self.fallbackRouter.swallowsUp(Int64(event.keyCode)) {
                return nil
            }
            return event
        }
        flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            guard let self else { return event }
            let held = event.modifierFlags.contains(.command)
            if held != self.commandIsHeld { self.commandIsHeld = held }
            return event
        }
        let mouseEvents: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: mouseEvents) { [weak self, weak panel] event in
            guard let self, let panel, panel.isVisible else { return event }
            if event.window !== panel, !Self.mouseIsInside(panel) {
                self.hide()
            }
            return event
        }
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: mouseEvents) { [weak self, weak panel] event in
            guard let self, let panel, panel.isVisible else { return }
            if event.windowNumber != panel.windowNumber, !Self.mouseIsInside(panel),
               // Every key on the Accessibility Keyboard is a click outside this
               // panel. Dismissing on those makes the panel impossible to type into.
               !AssistiveKeyboard.ownsCocoaPoint(NSEvent.mouseLocation) {
                self.hide()
            }
        }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier != Bundle.main.bundleIdentifier,
                  app.bundleIdentifier != AssistiveKeyboard.bundleID
            else { return }
            self.hide()
        }
    }

    func removeMonitors() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if let keyUpMonitor {
            NSEvent.removeMonitor(keyUpMonitor)
            self.keyUpMonitor = nil
        }
        if let localClickMonitor {
            NSEvent.removeMonitor(localClickMonitor)
            self.localClickMonitor = nil
        }
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
        if let flagsMonitor {
            NSEvent.removeMonitor(flagsMonitor)
            self.flagsMonitor = nil
        }
        commandIsHeld = false
        if let activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activationObserver)
            self.activationObserver = nil
        }
    }

    /// True while an input method is still composing in the field. The panel
    /// edits through a field editor, so the marked range lives there.
    private func fieldIsComposing(in panel: NSPanel) -> Bool {
        guard let responder = panel.firstResponder as? NSTextView else { return false }
        return responder.hasMarkedText()
    }

    private static func mouseIsInside(_ panel: NSPanel) -> Bool {
        panel.frame.insetBy(dx: -2, dy: -2).contains(NSEvent.mouseLocation)
    }

    private static func digitIndex(for keyCode: UInt16) -> Int? {
        switch Int(keyCode) {
        case kVK_ANSI_1, kVK_ANSI_Keypad1: return 0
        case kVK_ANSI_2, kVK_ANSI_Keypad2: return 1
        case kVK_ANSI_3, kVK_ANSI_Keypad3: return 2
        case kVK_ANSI_4, kVK_ANSI_Keypad4: return 3
        case kVK_ANSI_5, kVK_ANSI_Keypad5: return 4
        case kVK_ANSI_6, kVK_ANSI_Keypad6: return 5
        case kVK_ANSI_7, kVK_ANSI_Keypad7: return 6
        case kVK_ANSI_8, kVK_ANSI_Keypad8: return 7
        case kVK_ANSI_9, kVK_ANSI_Keypad9: return 8
        default: return nil
        }
    }
}
