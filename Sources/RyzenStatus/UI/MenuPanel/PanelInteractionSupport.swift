// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// The panel's close policy as plain booleans, so the rules can be pinned by the
/// unit harness instead of only by running the app. The AppKit popover host
/// gathers the state it can see; the decision lives here.
enum PanelInteractionSupport {
    /// The one answer every dismissal path asks for. A workflow that spans
    /// clicks in other apps, a presented alert, or an operation still running
    /// outrank a click outside, and the service flags keep protecting the panel
    /// even after the user switched to another section of it.
    static func blocksDismissal(viewKeepsPopoverOpen: Bool,
                                isPresentingPopoverModal: Bool,
                                airPlayPickerShown: Bool = false,
                                homebrewOperationActive: Bool,
                                cleanerRunning: Bool,
                                uninstallerRunning: Bool) -> Bool {
        viewKeepsPopoverOpen
            || isPresentingPopoverModal
            || airPlayPickerShown
            || homebrewOperationActive
            || cleanerRunning
            || uninstallerRunning
    }

    /// Whether the panel closes when another app takes the front. A click
    /// away closes it by itself; what is left are apps that come forward on
    /// their own, as the ones a quick toggle starts.
    static func closesWhenAppLeavesFront(blocked: Bool, viewStartsOtherApps: Bool) -> Bool {
        !blocked && !viewStartsOtherApps
    }
}

/// Who has the front while the panel is up. Over a full-screen app, taking it
/// makes macOS travel to a desktop while the panel stays behind, so there the
/// panel opens without it. The panel is already key, and a click inside it
/// activates the app without leaving.
struct PanelFront {
    /// The panel is up and the app behind it kept the front.
    private(set) var isLeftAlone = false

    /// Answers whether the panel takes the front as it opens. The window
    /// server is asked only for a panel that is up over another app.
    mutating func panelOpened(isShown: Bool, appIsActive: Bool, overFullScreen: @autoclosure () -> Bool) -> Bool {
        isLeftAlone = isShown && !appIsActive && overFullScreen()
        return !isLeftAlone
    }

    /// The panel closed, or this app took the front after all, as a click in
    /// the panel does.
    mutating func ended() { isLeftAlone = false }

    /// With the front left alone this app never hears that it lost it, so
    /// another app coming forward closes the panel. The app behind coming
    /// forward again is not a leave: it never went away.
    func closesPanel(activated: Int32, own: Int32, source: Int32?) -> Bool {
        isLeftAlone && activated != own && activated != source
    }
}
