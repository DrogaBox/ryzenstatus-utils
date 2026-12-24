// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// Knows whether a menu opened from a Dock preview is on screen. The menu
/// reaches beyond the panel, so a pointer on it has not left the preview and a
/// click on it is not a click on the Dock underneath. Listens only while a
/// preview is up. Main thread.
final class DockPreviewMenuWatch {
    private let center: NotificationCenter
    private let ownsMenu: (NSMenu) -> Bool
    private let onBegin: () -> Void
    private let onEnd: () -> Void
    private var observers: [NSObjectProtocol] = []
    private weak var menu: NSMenu?

    init(center: NotificationCenter = .default, ownsMenu: @escaping (NSMenu) -> Bool,
         onBegin: @escaping () -> Void, onEnd: @escaping () -> Void) {
        self.center = center
        self.ownsMenu = ownsMenu
        self.onBegin = onBegin
        self.onEnd = onEnd
    }

    deinit { observers.forEach(center.removeObserver) }

    var isTracking: Bool { menu != nil }
    var isWatching: Bool { !observers.isEmpty }

    func start() {
        guard observers.isEmpty else { return }
        observers = [
            center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil,
                               queue: .main) { [weak self] note in
                guard let self, self.isWatching, self.menu == nil,
                      let opened = note.object as? NSMenu, opened.supermenu == nil,
                      self.ownsMenu(opened) else { return }
                self.menu = opened
                self.onBegin()
            },
            center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil,
                               queue: .main) { [weak self] note in
                guard let self, let closed = note.object as? NSMenu, closed === self.menu else { return }
                self.menu = nil
                self.onEnd()
            }
        ]
    }

    /// Answers whether a menu was still up.
    @discardableResult
    func stop() -> Bool {
        observers.forEach(center.removeObserver)
        observers.removeAll()
        defer { menu = nil }
        return menu != nil
    }

    /// Whether a menu that starts tracking came from the preview. A SwiftUI
    /// context click can open its menu while AppKit names no event window, so
    /// the panel says when it is in the middle of one. The event can also still
    /// be the last click in the panel when another window opens its own menu.
    static func opensFromPanel(eventWindowIsPanel: Bool?, panelIsDispatchingContextClick: Bool,
                               isPanelMenu: Bool, belongsElsewhere: Bool) -> Bool {
        guard !belongsElsewhere else { return false }
        if let eventWindowIsPanel { return eventWindowIsPanel }
        return panelIsDispatchingContextClick || isPanelMenu
    }
}
