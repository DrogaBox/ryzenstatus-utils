// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// Every quick tool hotkey is routed by its id in one shared table, so two
/// owners of one id answer each other's key. The ids are written where each
/// tool lives; this reads them all back from the sources.
enum HotkeyIDTests {
    static func run(_ suite: TestSuite) {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sources = root.appendingPathComponent("Sources/RyzenStatus")
        guard let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil),
              let pattern = try? NSRegularExpression(pattern: #"QuickToolHotkey\(id: (\d+)\)"#)
        else {
            suite.expect(false, "the sources are readable")
            return
        }
        var owners: [UInt32: [String]] = [:]
        for case let file as URL in files where file.pathExtension == "swift" {
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            let range = NSRange(text.startIndex..., in: text)
            for match in pattern.matches(in: text, range: range) {
                guard let digits = Range(match.range(at: 1), in: text), let id = UInt32(text[digits]) else { continue }
                owners[id, default: []].append(file.lastPathComponent)
            }
        }
        suite.expect(owners.count >= 25, "the hand-assigned hotkey ids were found, got \(owners.count)")
        for (id, names) in owners.sorted(by: { $0.key < $1.key }) {
            suite.expect(names.count == 1, "hotkey id \(id) has one owner, got \(names.sorted().joined(separator: ", "))")
        }

        let first = ScreenCaptureService.firstToolHotkeyID
        let captureTools = first ..< first + UInt32(ScreenCaptureTool.allCases.count)
        let inCaptureBlock = owners.keys.filter { captureTools.contains($0) }.sorted()
        suite.expect(inCaptureBlock.isEmpty,
                     "no hand-assigned hotkey sits in the capture tools' block \(captureTools), got \(inCaptureBlock)")
        // The Command Bar rows count up from 200 and the radial menus from
        // 1700, so a fixed id stays under both.
        let high = owners.keys.filter { $0 >= 200 }.sorted()
        suite.expect(high.isEmpty, "no hand-assigned hotkey id reaches the numbered blocks from 200, got \(high)")
    }
}
