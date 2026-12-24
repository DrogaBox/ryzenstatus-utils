// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// SwiftUI writes a running time in the language of the Mac unless it is told
/// the one the app speaks, which every place that shows one has to do.
enum CaptureAgeTests {
    static func run(_ suite: TestSuite) {
        var places = 0
        let files = FileManager.default.enumerator(atPath: "Sources/RyzenStatus")?.compactMap { $0 as? String } ?? []
        for file in files where file.hasSuffix(".swift") {
            let source = (try? String(contentsOfFile: "Sources/RyzenStatus/\(file)", encoding: .utf8)) ?? ""
            guard source.contains("style: .relative)") else { continue }
            let lines = source.components(separatedBy: "\n")
            for (index, line) in lines.enumerated() where line.contains("style: .relative)") {
                places += 1
                let next = index + 1 < lines.count ? lines[index + 1] : ""
                suite.expect((line + next).contains("formattingLocale()"),
                             "\(file):\(index + 1) tells a running time in the app's language")
            }
        }
        suite.expect(places > 0, "the places with a running time are found")
    }
}
