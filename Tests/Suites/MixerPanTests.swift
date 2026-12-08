// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import CoreAudio
import Foundation

enum MixerPanTests {
    static func run(_ suite: TestSuite) {
        law(suite)
        rendering(suite)
        dial(suite)
        readout(suite)
        listing(suite)
        backup(suite)
    }

    private static func law(_ suite: TestSuite) {
        let centre = MixerBalance.gains(pan: 0)
        suite.expect(centre.left == 1 && centre.right == 1, "centre leaves both channels alone")
        let hardLeft = MixerBalance.gains(pan: -1)
        suite.expect(hardLeft.left == 1 && abs(hardLeft.right) < 0.0001, "full left silences the right channel")
        let hardRight = MixerBalance.gains(pan: 1)
        suite.expect(hardRight.right == 1 && abs(hardRight.left) < 0.0001, "full right silences the left channel")
        let half = MixerBalance.gains(pan: 0.5)
        suite.expect(half.right == 1, "the near channel stays at full level")
        suite.expectClose(Double(half.left), cos(Double.pi / 4), "halfway turns the far channel down on a cosine",
                          tol: 0.0001)
        suite.expect(stride(from: Float(-1), through: 1, by: 0.05).allSatisfy {
            let g = MixerBalance.gains(pan: $0)
            return g.left <= 1 && g.right <= 1 && g.left >= 0 && g.right >= 0
        }, "no pan position makes a channel louder")
        suite.expect(MixerBalance.sanitized(.nan) == 0 && MixerBalance.sanitized(3) == 1
                         && MixerBalance.sanitized(-7) == -1, "an invalid pan is centre, an out-of-range one the nearest end")
        suite.expect(MixerBalance.isCentred(0.004) && !MixerBalance.isCentred(0.006),
                     "within half a step of the readout counts as centre")
        suite.expect(MixerBalance.displayValue(-0.333) == -33 && MixerBalance.displayValue(1) == 100,
                     "the readout runs −100…100")
    }

    /// Interleaved stereo, the usual output layout.
    private static func rendering(_ suite: TestSuite) {
        let frames = 64
        let samples = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
        defer { samples.deallocate() }
        samples.initialize(repeating: 1, count: frames * 2)
        let list = AudioBufferList.allocate(maximumBuffers: 1)
        defer { free(list.unsafeMutablePointer) }
        list[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 2 * MemoryLayout<Float>.size),
                              mData: UnsafeMutableRawPointer(samples))

        let balance = MixerBalance()
        balance.apply(to: list, frames: frames)
        suite.expect((0..<frames * 2).allSatisfy { samples[$0] == 1 }, "a centred pan leaves the audio bit for bit")

        balance.pan = 1
        balance.apply(to: list, frames: frames)
        suite.expect((0..<frames).allSatisfy { samples[$0 * 2 + 1] == 1 }, "panning right never touches the right channel")
        suite.expect(samples[0] < 1 && abs(samples[(frames - 1) * 2]) < 0.0001,
                     "the left channel slides down across the block and ends silent, so the move does not click")

        samples.initialize(repeating: 1, count: frames * 2)
        balance.apply(to: list, frames: frames)
        suite.expect((0..<frames).allSatisfy { abs(samples[$0 * 2]) < 0.0001 },
                     "a steady pan holds its gain across the next block")

        samples.initialize(repeating: 1, count: frames * 2)
        balance.pan = 0
        balance.reset()
        balance.apply(to: list, frames: frames)
        suite.expect((0..<frames * 2).allSatisfy { samples[$0] == 1 },
                     "after a reset the next block starts at the current pan instead of sliding from an old one")

        // One output channel: nothing to balance.
        let mono = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        defer { mono.deallocate() }
        mono.initialize(repeating: 1, count: frames)
        list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * MemoryLayout<Float>.size),
                              mData: UnsafeMutableRawPointer(mono))
        let monoBalance = MixerBalance()
        monoBalance.pan = -1
        monoBalance.apply(to: list, frames: frames)
        suite.expect((0..<frames).allSatisfy { mono[$0] == 1 }, "a mono output is left as it is")
    }

    private static func dial(_ suite: TestSuite) {
        suite.expect(MixerPanControl.pan(dial: 0) == 0, "twelve o'clock is centre")
        suite.expect(MixerPanControl.pan(dial: 1) == 1, "three o'clock is full right")
        suite.expect(MixerPanControl.pan(dial: 3) == -1, "nine o'clock is full left")
        suite.expect(MixerPanControl.pan(dial: 1.6) == 1 && MixerPanControl.pan(dial: 2.4) == -1,
                     "the lower half holds at the nearest side")
        suite.expectClose(MixerPanControl.pan(dial: 3.75), -0.25, "a little left of twelve is a little left")
        suite.expect(MixerPanControl.pan(dial: 4) == 0, "a full turn is back at centre")
        suite.expect([-1, -0.5, 0, 0.3, 1].allSatisfy { abs(MixerPanControl.pan(dial: MixerPanControl.dial(pan: $0)) - $0) < 1e-9 },
                     "a pan survives the trip to the dial and back")
    }

    private static func readout(_ suite: TestSuite) {
        let en = MixerPanStrings.localized(.enUS)
        suite.expect(en.reading(0) == "Centre" && en.reading(-40) == "L 40" && en.reading(25) == "R 25",
                     "the pan reads out as a side and an amount")
        for language in AppLanguage.allCases {
            let strings = MixerPanStrings.localized(language)
            suite.expect(!strings.pan.isEmpty && !strings.centre.isEmpty && !strings.resetHint.isEmpty
                             && strings.leftFormat.contains("%d") && strings.rightFormat.contains("%d")
                             && strings.leftFormat != strings.rightFormat,
                         "\(language.rawValue): the pan labels are complete")
        }
    }

    private static func listing(_ suite: TestSuite) {
        suite.expect(MixerRoutingSupport.shouldShowApp(isPlaying: false, volume: 1, pan: -0.5,
                                                       selectedOutputDeviceUID: nil, hideInactiveApps: true),
                     "a quiet app with a pan stays listed while inactive apps are hidden")
        suite.expect(!MixerRoutingSupport.shouldShowApp(isPlaying: false, volume: 1, pan: 0,
                                                        selectedOutputDeviceUID: nil, hideInactiveApps: true),
                     "a quiet, centred app at 100% is still hidden")
    }

    private static func backup(_ suite: TestSuite) {
        suite.expect(SettingsBackupSupport.exportKeys().contains(DefaultsKey.appPans),
                     "pans travel with a settings backup")
        let good = SettingsBackupSupport.configOverrides(from: [DefaultsKey.appPans: ["com.apple.Music": -0.5]])
        suite.expect(good[DefaultsKey.appPans] != nil, "a backup's pans are restored")
        let bad = SettingsBackupSupport.configOverrides(from: [DefaultsKey.appPans: ["com.apple.Music": "left"]])
        suite.expect(bad[DefaultsKey.appPans] == nil, "a damaged pan list leaves the local pans alone")
    }
}
