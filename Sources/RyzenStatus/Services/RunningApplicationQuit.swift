// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

extension NSRunningApplication {
    /// Runs `action` on the main queue once this app has quit. It watches the
    /// app's own state because macOS posts no termination notification for an
    /// app that lives only in the menu bar. The caller keeps the app and the
    /// observation for as long as it waits.
    func observeQuit(_ action: @escaping () -> Void) -> NSKeyValueObservation {
        observe(\.isTerminated) { app, _ in
            DispatchQueue.main.async {
                if app.isTerminated { action() }
            }
        }
    }
}
