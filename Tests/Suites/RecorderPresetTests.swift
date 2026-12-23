// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AVFoundation
import Foundation

/// What each quality of a saved video does, and that the menu says the same.
enum RecorderPresetTests {
    private typealias Quality = RecorderSupport.Quality

    static func run(_ suite: TestSuite) {
        requests(suite)
        storedValues(suite)
        labels(suite)
    }

    private static func requests(_ suite: TestSuite) {
        let screen = CGSize(width: 2560, height: 1440)
        func request(_ quality: Quality, captured: Int) -> (rate: Int, bits: Int, settings: [String: Any]) {
            let rate = RecorderSupport.exportFrameRate(captured: captured, quality: quality)
            let settings = RecorderExporter.videoSettings(size: RecorderSupport.outputSize(source: screen, quality: quality),
                                                          frameRate: rate, capturedFrameRate: captured,
                                                          quality: quality, codec: .h264)
            let compression = settings[AVVideoCompressionPropertiesKey] as? [String: Any] ?? [:]
            return (compression[AVVideoExpectedSourceFrameRateKey] as? Int ?? 0,
                    compression[AVVideoAverageBitRateKey] as? Int ?? 0, settings)
        }
        for (quality, bits) in [(Quality.small, 2_764_800), (.balanced, 13_271_040), (.high, 19_906_560)] {
            let asked = request(quality, captured: 60)
            suite.expect(asked.rate == 60 && asked.bits == bits, "\(quality) saves as before (\(asked.bits))")
        }
        let fast = request(.fast, captured: 60)
        let balanced = request(.balanced, captured: 60)
        suite.expect(fast.rate == 30 && fast.bits == balanced.bits * 3 / 4,
                     "Fast keeps half of the frames, with half as many bits again in each (\(fast.bits))")
        suite.expect(fast.settings[AVVideoWidthKey] as? Int == 2560 && fast.settings[AVVideoHeightKey] as? Int == 1440,
                     "and every pixel")
        suite.expect((request(.fast, captured: 30).settings as NSDictionary)
                        .isEqual(to: request(.balanced, captured: 30).settings),
                     "a recording made at 30 is saved by Fast as it is by Balanced")

        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/RyzenStatus/Services/Recorder/RecorderExporter.swift")
        let source = ((try? String(contentsOf: url, encoding: .utf8)) ?? "").filter { !$0.isWhitespace }
        suite.expect(source.contains("exportFrameRate(captured:frameRate,quality:document.resolvedQuality)")
                     && source.contains("frameRate:outputFrameRate,capturedFrameRate:frameRate,"),
                     "the export asks for both")
    }

    private static func storedValues(_ suite: TestSuite) {
        suite.expect(Quality.allCases.map(\.rawValue) == ["small", "fast", "balanced", "high"],
                     "the stored names stay the same")
        for quality in Quality.allCases {
            suite.expect(RecorderSupport.sanitizedQuality(quality.rawValue) == quality
                         && RecorderEditDocument(quality: quality.rawValue).resolvedQuality == quality,
                         "\(quality) is read back")
        }
        suite.expect(RecorderSupport.sanitizedQuality("later") == .balanced && RecorderSupport.sanitizedQuality(nil) == .balanced,
                     "a name that is not known is Balanced")
    }

    private static func labels(_ suite: TestSuite) {
        for language in AppLanguage.allCases {
            let strings = FeatureStrings.recorder(language)
            let choices = Quality.allCases.map(strings.qualityChoice)
            suite.expect(Set(choices).count == Quality.allCases.count && Set(Quality.allCases.map(strings.qualityTitle)).count == 4,
                         "\(language): four different choices")
            suite.expect(choices[0].contains("32") && choices[1].contains("30") && !choices.joined().contains("%"),
                         "\(language): the numbers are the real ones (\(choices))")
        }
    }
}
