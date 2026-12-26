// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// What the system shows when it asks for a permission. It has to tell what the
/// app does with it, in every language.
enum PermissionPromptTests {
    static func run(_ suite: TestSuite) {
        let keys = ["NSAudioCaptureUsageDescription", "NSMicrophoneUsageDescription",
                    "NSBluetoothAlwaysUsageDescription"]
        let base = NSDictionary(contentsOfFile: "Resources/Info.plist") as? [String: Any] ?? [:]
        check(keys.map { base[$0] as? String ?? "" }, in: "English", suite)
        suite.expect((base[keys[0]] as? String)?.contains("recorded") == false,
                     "the prompt does not promise that no sound is recorded")

        // macOS asks in the language of the Mac, so every language the app
        // speaks needs every prompt, and has to be declared. The media library
        // prompt has no feature behind it.
        let all = base.keys.filter { $0.hasSuffix("UsageDescription") && $0 != "NSAppleMusicUsageDescription" }
        suite.expect(all.count >= 13, "every prompt of the app is looked at")
        let declared = base["CFBundleLocalizations"] as? [String] ?? []
        for language in AppLanguage.allCases where language != .enUS {
            let folder = "\(language.rawValue).lproj"
            suite.expect(declared.contains(language.rawValue), "\(folder): the app declares the language")
            let texts = NSDictionary(contentsOfFile: "Resources/\(folder)/InfoPlist.strings") as? [String: String] ?? [:]
            check(keys.map { texts[$0] ?? "" }, in: folder, suite)
            let missing = all.filter { texts[$0]?.contains("RyzenStatus") != true || texts[$0] == base[$0] as? String }
            suite.expect(missing.isEmpty, "\(folder): every prompt is translated \(missing.sorted())")
            suite.expect(texts["NSAppleEventsUsageDescription"]?.contains("Spotify") == true,
                         "\(folder): the Automation prompt names the players, which are who asks for it most")
        }
    }

    private static func check(_ prompts: [String], in language: String, _ suite: TestSuite) {
        suite.expect(prompts[0].contains("AirPlay") && prompts[0].contains("Dynamic Island"),
                     "\(language): the sound prompt names recordings, AirPlay and the music bars")
        suite.expect(prompts[2].contains("Dynamic Island"),
                     "\(language): the Bluetooth prompt names more than the battery")
        suite.expect(prompts.allSatisfy { $0.contains("RyzenStatus") }, "\(language): every prompt is there")
    }
}
