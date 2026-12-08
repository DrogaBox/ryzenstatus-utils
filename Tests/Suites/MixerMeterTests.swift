// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import CoreAudio
import Foundation

/// A mixer row's meter jumps to a louder peak, falls back at a steady rate,
/// and never leaves the range it is drawn in.
enum MixerMeterLevelTests {
    static func run(_ suite: TestSuite) {
        var meter = MixerMeterLevel()
        suite.expect(meter.level == 0 && meter.isAtRest && !meter.isHot, "a new meter is empty")

        meter.advance(peak: 1, elapsed: 0.1)
        suite.expectClose(meter.level, 1, "full scale fills the meter at once")
        suite.expect(meter.isHot && !meter.isAtRest, "full scale reaches the limiter's range")

        meter.advance(peak: 0, elapsed: 0.5)
        suite.expectClose(Double(meter.shownDB), -10, "silence lets the meter fall 20 dB a second")
        suite.expect(!meter.isHot, "a falling meter is no longer hot")
        meter.advance(peak: 0.1, elapsed: 0.5)
        suite.expectClose(Double(meter.shownDB), -20, "a quieter peak does not hold the meter up", tol: 0.001)
        meter.advance(peak: 0.5, elapsed: 0.1)
        suite.expectClose(Double(meter.shownDB), Double(20 * log10(Float(0.5))),
                          "a louder peak takes over at once", tol: 0.001)
        suite.expectClose(meter.level, 0.9, "minus 6 dB draws nine tenths of the bar", tol: 0.005)

        meter.advance(peak: 0, elapsed: 10)
        suite.expect(meter.level == 0 && meter.isAtRest, "a long silence empties the meter")

        meter.advance(peak: 4, elapsed: 0.1)
        suite.expect(meter.level == 1 && meter.shownDB == 0, "a boosted peak cannot overfill the meter")
        for bad in [Float.nan, .infinity, -1] {
            var broken = MixerMeterLevel()
            broken.advance(peak: bad, elapsed: 0.1)
            suite.expect(broken.level == 0 && broken.isAtRest, "a peak of \(bad) draws nothing")
        }
        var early = MixerMeterLevel()
        early.advance(peak: 0.5, elapsed: -3)
        suite.expectClose(early.level, 0.9, "a clock that ran backwards cannot raise the meter", tol: 0.005)

        meter = MixerMeterLevel()
        meter.advance(peak: 0.0005, elapsed: 0.1)
        suite.expect(meter.level == 0, "a peak under the floor draws nothing")
        suite.expect(Defaults.registeredDefaults[DefaultsKey.mixerShowLevelMeters] as? Bool == true,
                     "level meters are on unless turned off, and backed up with the other settings")
    }
}

/// The readout beside a fader holds the loudest recent peak for a moment,
/// then falls with the meter, and prints levels the way a desk does.
enum MixerMeterHoldTests {
    static func run(_ suite: TestSuite) {
        var meter = MixerMeterLevel()
        suite.expect(meter.heldDB == MixerMeterLevel.floorDB, "a new readout holds nothing")
        meter.advance(peak: 0.5, elapsed: 0.1)
        let held = meter.heldDB
        suite.expectClose(Double(held), Double(20 * log10(Float(0.5))), "a peak is held at its level", tol: 0.001)
        meter.advance(peak: 0, elapsed: 1)
        suite.expect(meter.heldDB == held && !meter.isAtRest, "the peak stays while the meter falls")
        meter.advance(peak: 0.25, elapsed: 0.3)
        suite.expect(meter.heldDB == held, "a quieter peak does not replace the held one")
        meter.advance(peak: 0, elapsed: 0.5)
        suite.expect(meter.heldDB < held, "after its time the held peak starts to fall")
        meter.advance(peak: 0.9, elapsed: 0.1)
        suite.expect(meter.heldDB > held, "a louder peak takes the readout at once")
        for _ in 0..<100 { meter.advance(peak: 0, elapsed: 0.1) }
        suite.expect(meter.heldDB == MixerMeterLevel.floorDB && meter.isAtRest,
                     "a long silence clears the readout, and only then is the meter at rest")
        meter.advance(peak: 9, elapsed: 0.1)
        suite.expect(meter.heldDB == 0, "a boosted peak is held at full scale, not above it")

        let mark = Locale.current.decimalSeparator ?? "."
        suite.expect(MixerMeterLevel.readout(0) == "0\(mark)0" && MixerMeterLevel.readout(-5.74) == "−5\(mark)7"
                        && MixerMeterLevel.readout(-17.4) == "−17" && MixerMeterLevel.readout(3.5) == "+3\(mark)5",
                     "levels print with one decimal near the top and whole numbers below −10")
        suite.expect(MixerMeterLevel.readout(-60) == "−∞" && MixerMeterLevel.readout(-.infinity) == "−∞"
                        && MixerMeterLevel.readout(.nan) == "−∞", "the floor and anything broken print as −∞")
        suite.expect(MixerMeterLevel.readout(-9.96) == "−10", "a level that rounds to −10 drops its decimal")

        // The output's meter sits after its fader.
        suite.expectClose(Double(MixerMeterLevel.outputGain(decibels: 0, volume: 1)), 1,
                          "an output at full volume passes the level unchanged")
        suite.expectClose(Double(MixerMeterLevel.outputGain(decibels: -20, volume: 0.5)), 0.1,
                          "an output that reports its level is read in decibels, whatever the slider says")
        suite.expectClose(Double(MixerMeterLevel.outputGain(decibels: -6.0206, volume: nil)), 0.5,
                          "minus six decibels halves the level", tol: 0.0005)
        suite.expect(MixerMeterLevel.outputGain(decibels: -.infinity, volume: 0.3) == 0,
                     "an output at the bottom of its range plays nothing")
        suite.expect(MixerMeterLevel.outputGain(decibels: 12, volume: 1) == 1,
                     "an output cannot raise the meter above the level it was given")
        suite.expectClose(Double(MixerMeterLevel.outputGain(decibels: nil, volume: 0.5)), 0.25,
                          "an output that reports no level is read from the slider, on the app faders' curve")
        suite.expect(MixerMeterLevel.outputGain(decibels: .nan, volume: 0.5) == 0.25,
                     "a level that is not a number falls back to the slider")
        suite.expect(MixerMeterLevel.outputGain(decibels: nil, volume: 0) == 0
                        && MixerMeterLevel.outputGain(decibels: nil, volume: 7) == 1
                        && MixerMeterLevel.outputGain(decibels: nil, volume: -2) == 0,
                     "a slider out of range is brought back to its ends")
        suite.expect(MixerMeterLevel.outputGain(decibels: nil, volume: nil) == 1
                        && MixerMeterLevel.outputGain(decibels: nil, volume: .nan) == 1,
                     "an output with no volume control at all leaves the level alone")
    }
}

// MARK: - Engine output probe

/// The probe on an engine's output measures each side's loudest sample, only
/// while a meter is showing, and starts again each time it is read.
enum MixerOutputProbeTests {
    private static func measure(_ probe: MixerOutputProbe, _ samples: [Float], channels: UInt32, frames: Int) {
        var samples = samples
        samples.withUnsafeMutableBufferPointer { pointer in
            let list = AudioBufferList.allocate(maximumBuffers: 1)
            defer { free(list.unsafeMutablePointer) }
            list[0] = AudioBuffer(mNumberChannels: channels,
                                  mDataByteSize: UInt32(pointer.count * MemoryLayout<Float>.size),
                                  mData: pointer.baseAddress)
            probe.measure(list, frames: frames)
        }
    }

    static func run(_ suite: TestSuite) {
        let probe = MixerOutputProbe()
        measure(probe, [0.5, -0.9, 0.2, 0.1], channels: 2, frames: 2)
        suite.expect(probe.takePeaks() == (0, 0), "nothing is measured until a meter is showing")

        probe.isMetering = true
        measure(probe, [0.5, -0.9, 0.2, 0.1], channels: 2, frames: 2)
        let first = probe.takePeaks()
        suite.expect(first.left == 0.5 && first.right == 0.9, "each side keeps its own loudest sample, whatever its sign")
        suite.expect(probe.takePeaks() == (0, 0), "reading the peaks starts the measurement again")

        measure(probe, [0.1, 0.1], channels: 2, frames: 1)
        measure(probe, [0.7, 0.2], channels: 2, frames: 1)
        measure(probe, [0.3, 0.6], channels: 2, frames: 1)
        let held = probe.takePeaks()
        suite.expect(held.left == 0.7 && held.right == 0.6, "the loudest of several blocks is kept until it is read")

        measure(probe, [0.4, 0.8, 0.1], channels: 1, frames: 3)
        let mono = probe.takePeaks()
        suite.expect(mono.left == 0.8 && mono.right == 0.8, "one channel counts for both sides")

        measure(probe, [0.1, 0.2, 0.9, 0.9, 0.3, 0.4, 0.9, 0.9], channels: 4, frames: 2)
        let wide = probe.takePeaks()
        suite.expect(wide.left == 0.3 && wide.right == 0.4, "on a wider output only the front pair is measured")

        measure(probe, [0.2, 0.2, 0.95, 0.95], channels: 2, frames: 1)
        let short = probe.takePeaks()
        suite.expect(short.left == 0.2 && short.right == 0.2, "frames past the ones just rendered are not measured")
        measure(probe, [0.2, 0.2], channels: 2, frames: 64)
        suite.expect(probe.takePeaks().left == 0.2, "a frame count past the buffer stops at the buffer")

        measure(probe, [0.6, 0.6], channels: 2, frames: 1)
        probe.isMetering = false
        suite.expect(probe.takePeaks() == (0, 0) && !probe.isMetering, "turning the meter off clears what was measured")
        measure(probe, [0.6, 0.6], channels: 2, frames: 1)
        suite.expect(probe.takePeaks() == (0, 0), "and nothing more is measured while it is off")
    }
}

/// The meter setting and where an engine is measured.
enum MixerMeterSettingTests {
    static func run(_ suite: TestSuite) {
        suite.expect(SettingsBackupSupport.exportKeys().contains(DefaultsKey.mixerShowLevelMeters),
                     "the meter setting travels with a settings backup")
        suite.expect(MixerLevelMeters.mainOutputID.hasPrefix("bus:"),
                     "the output's meter id cannot be taken for an app's row id")
    }
}

/// The output's fader printed in decibels beside its slider.
enum MixerOutputReadoutTests {
    static func run(_ suite: TestSuite) {
        let mark = Locale.current.decimalSeparator ?? "."
        suite.expect(MixerOutputGain.readout(forGain: 1) == "0\(mark)0", "an output at full volume reads 0 dB")
        suite.expect(MixerOutputGain.readout(forGain: 0.5) == "−6\(mark)0", "half the level reads −6 dB")
        suite.expect(MixerOutputGain.readout(forGain: 0.1) == "−20", "a tenth reads −20 dB, without a decimal")
        suite.expect(MixerOutputGain.readout(forGain: 0) == "−∞" && MixerOutputGain.readout(forGain: .nan) == "−∞"
                        && MixerOutputGain.readout(forGain: -1) == "−∞",
                     "a silent or broken level reads −∞")
    }
}
