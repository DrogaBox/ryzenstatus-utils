// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// Follows changes to the preferences on the main thread without holding up
/// the thread that made the change.
///
/// `UserDefaults.didChangeNotification` is posted on whichever thread writes,
/// for every `UserDefaults` in the process, those of the system frameworks
/// included. An observer registered with the main operation queue makes that
/// thread wait until the main thread has run the block, with whatever lock or
/// serial queue it holds. If the main thread is waiting for that same lock or
/// queue, neither of them moves again.
///
/// Here the notification is taken on the thread that posted it: a change made
/// on the main thread reaches the handler at once, and one made anywhere else
/// is handed to the main queue while the writer goes on.
enum DefaultsChangeObserver {
    /// Runs `handler` on the main thread after each change. Remove the
    /// returned token from `center` to stop; a change already handed to the
    /// main queue still arrives.
    static func observe(center: NotificationCenter = .default,
                        _ handler: @escaping () -> Void) -> NSObjectProtocol {
        center.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: nil) { _ in
            if Thread.isMainThread {
                handler()
            } else {
                DispatchQueue.main.async(execute: handler)
            }
        }
    }
}
