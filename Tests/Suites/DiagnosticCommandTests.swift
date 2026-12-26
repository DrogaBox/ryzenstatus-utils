// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// `--selftest` and `--sensors` run beside the app, which may be holding the
/// pointer settings, the fans and the power limits. They look and leave: no
/// preference is written and nothing of the Mac is put back. That they come
/// first in main.swift is checked by `SingleInstanceTests`.
enum DiagnosticCommandTests {
    static func run(_ suite: TestSuite) {
        arguments(suite)
        registration(suite)
        roundTrip(suite)
        mainThread(suite)
    }

    private static func arguments(_ suite: TestSuite) {
        suite.expect(DiagnosticCommand.requested(in: ["RyzenStatus", "--selftest"]) == .selfTest
                        && DiagnosticCommand.requested(in: ["RyzenStatus", "-AppleLanguages", "(es)", "--sensors"]) == .sensors,
                     "both commands are recognised wherever they stand")
        suite.expect(DiagnosticCommand.requested(in: ["RyzenStatus", "--sensors", "--selftest"]) == .selfTest,
                     "the check wins over the list, as it always did")
        for arguments in [["RyzenStatus"], ["--sensors"], ["RyzenStatus", "--sensor"], ["RyzenStatus", "--uninstall"]] {
            suite.expect(DiagnosticCommand.requested(in: arguments) == nil, "\(arguments) asks for neither")
        }
    }

    /// The keys an app of an older version left are the running app's to move.
    private static func registration(_ suite: TestSuite) {
        let name = "diagnostic-command"
        let defaults = ScratchDefaults.make(name)
        let saved: [String: Any] = [DefaultsKey.mixerUniversalOutputDevice: "speakers",
                                    "clipboardHistorySkipSensitive": true, "customCurves": Data([1])]
        for (key, value) in saved { defaults.set(value, forKey: key) }
        let before = defaults.persistentDomain(forName: ScratchDefaults.domain(name)) ?? [:]
        Defaults.registerValues(in: defaults)
        let after = defaults.persistentDomain(forName: ScratchDefaults.domain(name)) ?? [:]
        suite.expect(before.count == saved.count && NSDictionary(dictionary: before).isEqual(to: after),
                     "the values nobody chose are read without saving, moving or removing any (\(after.keys.sorted()))")
        suite.expect(defaults.object(forKey: DefaultsKey.monitorControlEnabled) as? Bool == false,
                     "and they are there to read")
    }

    private static func roundTrip(_ suite: TestSuite) {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("diagnostic-command-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // The test's standard preferences are a scratch domain too.
        let watched = "selftest"
        UserDefaults.standard.set("kept", forKey: watched)
        defer { UserDefaults.standard.removeObject(forKey: watched) }
        suite.expect(SelfTest.preferencesRoundTrip(in: folder), "the check of the preferences passes")
        suite.expect(UserDefaults.standard.string(forKey: watched) == "kept", "without writing in those of the app")
        suite.expect((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) == [], "and leaves no file")
        let file = folder.appendingPathComponent("file")
        try? Data().write(to: file)
        suite.expect(!SelfTest.preferencesRoundTrip(in: file),
                     "a folder that cannot be made fails the check")
    }

    /// Once connected, `ProcessorModel` puts the saved power preset and the
    /// idle choice back, on the main actor. A command that let the main thread
    /// turn would write them under the running app.
    private static func mainThread(_ suite: TestSuite) {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = (try? String(contentsOf: root.appendingPathComponent("Sources/RyzenStatus/Support/SelfTest.swift"),
                                  encoding: .utf8)) ?? ""
        let code = source.split(separator: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
        let turns = ["RunLoop", "dispatchMain", "NSApp", "await ", "Task {"].filter(code.contains)
        suite.expect(code.contains("enum SensorDump") && turns.isEmpty,
                     "neither command lets the main thread turn before it exits (found \(turns))")
        suite.expect(!code.contains("UserDefaults.standard"), "nor names the preferences of the app")
    }
}
