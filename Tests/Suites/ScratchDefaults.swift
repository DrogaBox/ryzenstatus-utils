// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// The only place the tests get preferences from.
///
/// A suite opened by a plain name is a file in ~/Library/Preferences, written
/// by cfprefsd on its own schedule: `removePersistentDomain` leaves an empty
/// plist, and a file deleted by hand can be written again after the tests
/// end. A suite whose name is an absolute path is that file instead, so every
/// domain here lives in one temporary folder of this process, deleted when it
/// exits. A write that arrives later finds no folder and leaves nothing.
enum ScratchDefaults {
    /// Deleted by `exit`, whatever the result. After a crash it stays in the
    /// temporary folder, which macOS empties by itself.
    private static let folder: URL = {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("ryzenstatus-tests-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            fatalError("no folder for the tests' preferences: \(error)")
        }
        atexit { try? FileManager.default.removeItem(at: ScratchDefaults.folder) }
        return folder
    }()

    /// The domain `make` opens for `name`, for the calls that take one.
    static func domain(_ name: String) -> String {
        folder.appendingPathComponent(name).path
    }

    /// Empty preferences of their own. The same name is the same domain,
    /// emptied again.
    static func make(_ name: String) -> UserDefaults {
        let domain = domain(name)
        guard let defaults = UserDefaults(suiteName: domain) else {
            fatalError("no preferences at \(domain)")
        }
        defaults.removePersistentDomain(forName: domain)
        return defaults
    }

    private static let standard = make("standard")

    /// Makes `UserDefaults.standard` a scratch domain too, before anything
    /// reads it: app code under test saves there, and the next run must not
    /// find it.
    static func replaceStandard() {
        let selector = NSSelectorFromString("standardUserDefaults")
        guard let method = class_getClassMethod(UserDefaults.self, selector) else {
            fatalError("UserDefaults has no \(selector)")
        }
        let scratch = standard
        let replacement: @convention(block) (AnyObject) -> UserDefaults = { _ in scratch }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
    }
}
