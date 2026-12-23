// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import CoreAudio
import Foundation

/// An app's engine stops running once the app has been silent for a while,
/// and is waiting, whole, for the next sound.
enum MixerSilenceTests {
    static func run(_ suite: TestSuite) {
        verdicts(suite)
        passes(suite)
        device(suite)
        effects(suite)
    }

    private typealias Silence = MixerRoutingSupport.EngineSilence

    private static func verdict(_ previous: Silence?, sounds: UInt64 = 0, isPlaying: Bool = false,
                                isWaiting: Bool = false, now: Double) -> MixerRoutingSupport.EngineSilenceVerdict? {
        MixerRoutingSupport.engineSilenceVerdict(previous: previous, sounds: sounds, isPlaying: isPlaying,
                                                 isWaiting: isWaiting, now: now)
    }

    private static func verdicts(_ suite: TestSuite) {
        let window = MixerRoutingSupport.engineSilenceWindow
        let first = Silence(sounds: 0, since: 100)
        suite.expect(verdict(nil, now: 100) == .wait(first, recheckAfter: window),
                     "an app that just went quiet keeps its engine running for the whole window")
        suite.expect(verdict(first, now: 100 + window - 5) == .wait(first, recheckAfter: 5),
                     "a pass that comes early waits out what is left of the same window")
        suite.expect(verdict(first, now: 100 + window) == .rest, "after the window the engine stops running")
        suite.expect(verdict(first, isPlaying: true, now: 1000) == nil, "an app that plays keeps its engine")
        suite.expect(verdict(nil, isWaiting: true, now: 100) == .atRest
                        && verdict(first, isWaiting: true, now: 1000) == .atRest,
                     "an engine already waiting asks for no further look")
        suite.expect(verdict(first, sounds: 4, now: 1000) == .wait(Silence(sounds: 4, since: 1000), recheckAfter: window),
                     "an echo still sounding after its app went quiet starts the window over")
        suite.expect(verdict(first, now: 50) == .wait(first, recheckAfter: window),
                     "a clock set back cannot stretch the wait past the window")

        // An app that keeps stopping and starting, a game or a call, never
        // finds its engine asleep as long as it sounds once per window.
        var silence: Silence?
        var rested = false
        for second in 0..<600 {
            let playing = second % 29 == 0
            switch verdict(silence, isPlaying: playing, now: Double(second)) {
            case .wait(let next, _): silence = next
            case .rest: rested = true
            default: silence = nil
            }
        }
        suite.expect(!rested, "an app that sounds every half minute always finds its engine running")

        suite.expect(MixerRoutingSupport.engineRunsUnwatched(isPlaying: false, isWaiting: false, silence: nil),
                     "a sound too short to be seen gets its engine timed again")
        suite.expect(!MixerRoutingSupport.engineRunsUnwatched(isPlaying: true, isWaiting: false, silence: nil)
                        && !MixerRoutingSupport.engineRunsUnwatched(isPlaying: false, isWaiting: true, silence: nil)
                        && !MixerRoutingSupport.engineRunsUnwatched(isPlaying: false, isWaiting: false, silence: first),
                     "and nothing else asks for a pass")
    }

    private static func passes(_ suite: TestSuite) {
        var schedule = MixerReconcileSchedule()
        suite.expect(schedule.request(15), "the first request sets a timer")
        suite.expect(!schedule.request(20) && !schedule.request(15), "a later one is served by the same pass")
        suite.expect(schedule.request(1.5), "a check that cannot wait is not held back by a silent app")
        suite.expect(schedule.fire(1.5), "the earliest timer runs the pass")
        suite.expect(!schedule.fire(15), "and the one it overtook does nothing")
        suite.expect(schedule.request(16) && schedule.fire(16), "the next request starts over")
    }

    /// A device that counts how often it was started and stopped.
    private final class Device {
        private let lock = NSLock()
        private var log: [String] = []
        var starts = true
        func add(_ entry: String) { lock.withLock { log.append(entry) } }
        var entries: [String] { lock.withLock { log } }
    }

    private static func rest(_ io: MixerTapIO, on device: Device, isBusy: @escaping () -> Bool = { false },
                             duringStop: @escaping () -> Void = {}, duringStart: @escaping () -> Void = {}) {
        io.rest(unless: isBusy,
                stop: { device.add("stop"); duringStop() },
                start: { device.add("start"); duringStart(); return device.starts },
                onFailure: { device.add("failed") })
        io.finish()
    }

    private static func device(_ suite: TestSuite) {
        let io = MixerTapIO()
        suite.expect(io.isWaiting && io.callbacks == 0, "a new engine is waiting for its app")
        suite.expect(io.beginCallback(), "the first callback starts clean")
        suite.expect(!io.beginCallback() && !io.isWaiting && io.callbacks == 2, "the ones after it carry on")

        let device = Device()
        rest(io, on: device)
        suite.expect(device.entries == ["stop", "start"] && io.isWaiting,
                     "resting stops the device and leaves it started, waiting for the next sound")
        suite.expect(io.beginCallback() && !io.isWaiting && !io.beginCallback(),
                     "and the first block after the silence starts clean again, once")

        let busy = Device()
        rest(io, on: busy, isBusy: { true })
        suite.expect(busy.entries.isEmpty && !io.isWaiting, "an app that started playing meanwhile is left alone")

        let refusing = Device()
        refusing.starts = false
        rest(io, on: refusing)
        suite.expect(refusing.entries == ["stop", "start", "failed"], "a device that will not start again is reported")

        let stopping = Device()
        let ended = MixerTapIO()
        rest(ended, on: stopping, duringStop: { ended.markStopped() })
        suite.expect(stopping.entries == ["stop"], "an engine that ends while its device stops never starts again")

        let starting = Device()
        let racing = MixerTapIO()
        rest(racing, on: starting, duringStart: { racing.markStopped() })
        suite.expect(starting.entries == ["stop", "start", "stop"],
                     "one that ends while its device starts leaves it stopped")
        rest(racing, on: starting)
        suite.expect(starting.entries.count == 3, "and nothing touches the device after that")
    }

    private static func effects(_ suite: TestSuite) {
        let io = MixerTapIO()
        func note(_ samples: [Float], frames: Int? = nil) {
            var samples = samples
            samples.withUnsafeMutableBufferPointer { pointer in
                let list = AudioBufferList.allocate(maximumBuffers: 1)
                defer { free(list.unsafeMutablePointer) }
                list[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(pointer.count * 4), mData: pointer.baseAddress)
                io.noteEffects(list, frames: frames ?? pointer.count / 2)
            }
        }
        note([Float](repeating: 0, count: 64))
        note([Float](repeating: MixerTapIO.silenceLevel * 0.9, count: 64))
        suite.expect(io.sounds == 0, "effects that have died away count as silence")
        note([Float](repeating: 0, count: 63) + [-0.01])
        suite.expect(io.sounds == 1, "one sample of an echo, on either side, still counts as sound")
        note([Float](repeating: 0, count: 62) + [0.5, 0.5], frames: 31)
        suite.expect(io.sounds == 1, "what lies past the block does not")
    }
}
