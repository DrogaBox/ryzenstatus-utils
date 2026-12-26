// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// Reads a source file of the app, for what only its text can prove.
enum SourceText {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/RyzenStatus")
    static func file(_ path: String) -> String {
        (try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? ""
    }
    /// A type and its extensions, one file per subject (`Name.swift` and
    /// `Name+Subject.swift`), as one text.
    static func type(_ path: String) -> String {
        let main = root.appendingPathComponent(path), folder = main.deletingLastPathComponent()
        let name = main.deletingPathExtension().lastPathComponent
        let extensions = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { $0.hasPrefix(name + "+") && $0.hasSuffix(".swift") }.sorted()
        return ([main] + extensions.map(folder.appendingPathComponent))
            .compactMap { try? String(contentsOf: $0, encoding: .utf8) }.joined(separator: "\n")
    }
    static func service(_ path: String) -> String { file("Services/" + path) }
}
