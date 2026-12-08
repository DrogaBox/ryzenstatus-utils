// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Combine
import SwiftUI

/// Whether the Settings window holds its pages. Closing the window keeps the
/// window itself (its frame and place) but lets the pages go: a page left in
/// a closed window still re-evaluates on every change of what it observes,
/// and the Sensors page lists every sensor and SMC key, which the system
/// monitor changes every second while a metric is pinned to the menu bar. Opening the window loads them again; the router
/// keeps the page that was showing.
final class SettingsWindowContent: ObservableObject {
    static let shared = SettingsWindowContent()
    @Published private(set) var isLoaded = false

    func set(_ loaded: Bool) {
        guard isLoaded != loaded else { return }
        isLoaded = loaded
    }
}

/// The Settings window's root: the pages while the window is open, nothing
/// while it is closed (see `SettingsWindowContent`).
struct SettingsWindowRoot: View {
    @ObservedObject private var content = SettingsWindowContent.shared

    var body: some View {
        if content.isLoaded {
            SettingsView()
        } else {
            Color.clear
        }
    }
}
