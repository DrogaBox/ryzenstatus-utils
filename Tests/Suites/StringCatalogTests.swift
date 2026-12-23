// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// The large text tables are read thousands of times from view bodies and the
/// menu bar. As structs each reading copied the whole table: 14 µs for the
/// main one, against 0.3 µs as a class.
enum StringCatalogTests {
    /// Table and file, for every one written with an initializer by hand.
    private static let catalogs: [(type: Any.Type, name: String, file: String)] = [
        (Strings.self, "Strings", "Localization"),
        (AMDPowerFeatureStrings.self, "AMDPowerFeatureStrings", "AmdPowerStrings"),
        (ScreenshotFeatureStrings.self, "ScreenshotFeatureStrings", "ScreenshotStrings"),
        (CommandBarFeatureStrings.self, "CommandBarFeatureStrings", "CommandBarStrings"),
        (RecorderFeatureStrings.self, "RecorderFeatureStrings", "RecorderStrings"),
        (FeatureHubStrings.self, "FeatureHubStrings", "FeatureHubStrings"),
        (SensorStrings.self, "SensorStrings", "SensorStrings"),
        (RadialMenuFeatureStrings.self, "RadialMenuFeatureStrings", "RadialMenuStrings"),
        (NotchStrings.self, "NotchStrings", "NotchStrings"),
    ]

    static func run(_ suite: TestSuite) {
        let core = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/RyzenStatus/Core", isDirectory: true)
        for catalog in catalogs {
            suite.expect(catalog.type is AnyClass, "\(catalog.name) is passed by reference, not copied")

            // The compiler asks for every field in the initializer, but not
            // that each one gets its own text.
            let source = (try? String(contentsOf: core.appendingPathComponent(catalog.file + ".swift"),
                                      encoding: .utf8)) ?? ""
            let assignments = source.components(separatedBy: "\n").compactMap { line -> (String, String)? in
                let text = line.trimmingCharacters(in: .whitespaces)
                guard text.hasPrefix("self."), let equals = text.range(of: " = ") else { return nil }
                return (String(text[..<equals.lowerBound].dropFirst("self.".count)), String(text[equals.upperBound...]))
            }
            suite.expect(assignments.count > 100, "\(catalog.name) sets its fields (\(assignments.count))")
            for (field, value) in assignments where field != value {
                suite.expect(false, "\(catalog.name).\(field) is given the text of \(value)")
            }
        }
        for language in AppLanguage.allCases {
            suite.expect(Strings.localized(language) === Strings.localized(language),
                         "\(language.rawValue) has one table for everybody")
        }
    }
}
