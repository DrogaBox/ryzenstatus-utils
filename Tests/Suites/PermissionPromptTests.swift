// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// What the system shows when it asks for the sound of the Mac, for the
/// microphone and for Bluetooth. It has to tell what the app does with them,
/// in every language.
enum PermissionPromptTests {
    static func run(_ suite: TestSuite) {
        let keys = ["NSAudioCaptureUsageDescription", "NSMicrophoneUsageDescription",
                    "NSBluetoothAlwaysUsageDescription"]
        let base = NSDictionary(contentsOfFile: "Resources/Info.plist") as? [String: Any] ?? [:]
        check(keys.map { base[$0] as? String ?? "" }, in: "English", suite)
        suite.expect((base[keys[0]] as? String)?.contains("recorded") == false,
                     "the prompt does not promise that no sound is recorded")

        let folders = ((try? FileManager.default.contentsOfDirectory(atPath: "Resources")) ?? [])
            .filter { $0.hasSuffix(".lproj") }
        suite.expect(folders.count >= 12, "every translated prompt is looked at")
        for folder in folders {
            let texts = NSDictionary(contentsOfFile: "Resources/\(folder)/InfoPlist.strings") as? [String: String] ?? [:]
            check(keys.map { texts[$0] ?? "" }, in: folder, suite)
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
