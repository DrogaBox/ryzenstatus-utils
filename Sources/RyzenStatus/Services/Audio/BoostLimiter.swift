// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Accelerate
import CoreAudio
import Foundation

/// Keeps boosted audio inside the output's range without chopping the tops
/// off the waveform.
///
/// A boost above 100% pushes loud material past full scale, and clamping the
/// overshoot sample by sample flattens every peak into a burst of harsh
/// crackle for as long as the sound stays loud. What a booster
/// needs instead is a peak limiter: quiet passages get the full boost, and
/// when a peak would not fit, the whole signal is momentarily turned down by
/// just enough, which the ear reads as loudness rather than distortion.
///
/// The envelope rises instantly, so no sample ever lands above the ceiling,
/// and it falls back exponentially, so the gain does not chatter between two
/// nearby peaks. All channels of a frame share one gain: reducing them
/// together keeps the stereo image where it was.
///
/// One instance belongs to one audio stream. `process` runs on the realtime
/// audio thread; it allocates nothing and touches only this value.
struct BoostLimiter {
    /// Loudest sample the limiter lets out, about half a decibel below full
    /// scale so the device never receives a sample at the very edge.
    static let ceiling: Float = 0.944

    /// How long the gain takes to recover after a peak, chosen so speech and
    /// music breathe naturally instead of pumping.
    static let releaseMilliseconds: Double = 160

    /// How much of the previous level survives one sample, so that the
    /// recovery lasts the same fraction of a second whatever the rate.
    ///
    /// This lives outside the limiter on purpose. A device can change its
    /// rate while the audio path stays up, which is exactly what a headset
    /// does when a call takes the microphone, and the engine has to be able
    /// to hand the limiter a new figure without reaching into the state the
    /// audio thread is using. An unreadable rate falls back to the common one.
    static func release(sampleRate: Double) -> Float {
        let rate = sampleRate.isFinite && sampleRate >= 8000 ? sampleRate : 48000
        return Float(exp(-1000.0 / (rate * releaseMilliseconds)))
    }

    private var envelope: Float = 0

    /// How far a sample is from zero. One that is not a finite number becomes
    /// silence first: an infinite one would hold the gain at zero for good.
    @inline(__always)
    static func magnitude(_ sample: UnsafeMutablePointer<Float>) -> Float {
        let magnitude = abs(sample.pointee)
        guard magnitude.isFinite else {
            sample.pointee = 0
            return 0
        }
        return magnitude
    }

    /// Limits `frames` frames of `channels` interleaved channels in place.
    /// Samples already inside the ceiling pass through bit-identical.
    mutating func process(_ samples: UnsafeMutablePointer<Float>, frames: Int, channels: Int,
                          release: Float) {
        guard frames > 0, channels > 0 else { return }
        var envelope = self.envelope
        let ceiling = Self.ceiling
        var base = 0
        for _ in 0..<frames {
            var peak: Float = 0
            for channel in 0..<channels {
                let magnitude = Self.magnitude(samples + base + channel)
                if magnitude > peak { peak = magnitude }
            }
            // Instant attack, exponential decay toward the current level.
            envelope = peak > envelope ? peak : peak + (envelope - peak) * release
            if envelope > ceiling {
                let gain = ceiling / envelope
                for channel in 0..<channels {
                    samples[base + channel] *= gain
                }
            }
            base += channels
        }
        self.envelope = envelope
    }
}

/// Lookahead limiter for realtime output. It delays a very small block so a
/// peak is known before that sample is emitted, then moves one linked gain
/// toward the required level across that window. The delay storage is owned
/// by the engine and allocated before the audio callback starts.
final class BoostLookaheadLimiter {
    static let lookaheadFrames = 256

    private let channelCapacity: Int
    private var delay: ContiguousArray<Float>
    private var position = 0
    private var filledFrames = 0
    private var activeChannels = 0
    private var gain: Float = 1
    private var targetGain: Float = 1
    private var attackFrames = 0
    private var attackStep: Float = 0
    private var holdFrames = 0

    init(channels: Int) {
        channelCapacity = max(channels, 1)
        delay = ContiguousArray(
            repeating: 0,
            count: Self.lookaheadFrames * channelCapacity)
    }

    @discardableResult
    func process(_ samples: UnsafeMutablePointer<Float>, frames: Int, channels: Int,
                 release: Float) -> Bool {
        guard frames > 0, channels > 0, channels <= channelCapacity else { return false }
        if channels != activeChannels {
            delay.withUnsafeMutableBufferPointer { buffer in
                buffer.initialize(repeating: 0)
            }
            position = 0
            filledFrames = 0
            gain = 1
            targetGain = 1
            attackFrames = 0
            attackStep = 0
            holdFrames = 0
            activeChannels = channels
        }
        let ceiling = BoostLimiter.ceiling
        var inputBase = 0
        for _ in 0..<frames {
            var peak: Float = 0
            for channel in 0..<channels {
                let magnitude = BoostLimiter.magnitude(samples + inputBase + channel)
                if magnitude > peak { peak = magnitude }
            }
            let requiredGain = peak > ceiling ? ceiling / peak : 1
            let isOverCeiling = requiredGain < 1
            if requiredGain < targetGain {
                targetGain = requiredGain
                let nextStep = (targetGain - gain) / Float(Self.lookaheadFrames)
                attackStep = attackFrames > 0 ? min(attackStep, nextStep) : nextStep
                // Restarting the deadline cannot violate an earlier one: the
                // existing, faster ramp is retained whenever that is needed.
                attackFrames = Self.lookaheadFrames
            }
            if isOverCeiling { holdFrames = Self.lookaheadFrames }

            if attackFrames > 0 {
                gain += attackStep
                attackFrames -= 1
                if gain <= targetGain {
                    gain = targetGain
                    attackFrames = 0
                }
            } else if isOverCeiling {
                // Keep the full hold window; this frame is emitted only after
                // that window has elapsed.
            } else if holdFrames > 0 {
                holdFrames -= 1
            } else {
                gain = 1 + (gain - 1) * release
                targetGain = gain
            }

            let delayedBase = position * channelCapacity
            for channel in 0..<channels {
                let delayed = filledFrames >= Self.lookaheadFrames
                    ? delay[delayedBase + channel]
                    : 0
                delay[delayedBase + channel] = samples[inputBase + channel]
                samples[inputBase + channel] = delayed * gain
            }
            position += 1
            if position == Self.lookaheadFrames { position = 0 }
            if filledFrames < Self.lookaheadFrames { filledFrames += 1 }
            inputBase += channels
        }
        return true
    }
}

/// The same lookahead envelope across every buffer in an AudioBufferList.
/// Non-interleaved stereo and wider devices must receive one linked gain;
/// limiting each buffer independently moves the stereo image.
///
/// Everything the callback touches is raw memory made with the engine: the
/// delay line and the table of this call's buffers. No array, no iterator and
/// no allocation reaches the audio thread.
///
/// Most audio never comes near the ceiling. With the gain at rest and a whole
/// block inside the ceiling there is nothing to work out sample by sample: the
/// block only has to come out as late as every other, so it trades places with
/// the delay line. What comes out is the same, bit for bit.
final class BoostLookaheadBufferListLimiter {
    private let channelCapacity: Int
    /// `lookaheadFrames` frames of `channelCapacity` samples.
    private let delay: UnsafeMutablePointer<Float>
    /// This call's usable buffers: where each one's samples are, and its channels.
    private let bufferData: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    private let bufferChannels: UnsafeMutablePointer<Int>
    private var position = 0
    private var filledFrames = 0
    private var activeChannels = 0
    private var gain: Float = 1
    private var targetGain: Float = 1
    private var attackFrames = 0
    private var attackStep: Float = 0
    private var holdFrames = 0

    init(channelCapacity: Int) {
        self.channelCapacity = max(1, channelCapacity)
        let count = BoostLookaheadLimiter.lookaheadFrames * self.channelCapacity
        delay = .allocate(capacity: count)
        delay.initialize(repeating: 0, count: count)
        // Every usable buffer has at least one channel.
        bufferData = .allocate(capacity: self.channelCapacity)
        bufferChannels = .allocate(capacity: self.channelCapacity)
    }

    deinit {
        delay.deallocate()
        bufferData.deallocate()
        bufferChannels.deallocate()
    }

    /// Called only by the IO callback. The next valid buffer clears the
    /// delay and envelope before rendering, without allocating new storage.
    func reset() {
        activeChannels = 0
    }

    /// Whether another frame inside the ceiling would leave the gain where it
    /// is. That is not always 1: a recovering gain stops up to 0.01 dB short of
    /// it, where the next step is too small for a Float.
    func isAtRest(release: Float) -> Bool {
        attackFrames == 0 && holdFrames == 0 && targetGain == gain && 1 + (gain - 1) * release == gain
    }

    @discardableResult
    func process(_ buffers: UnsafeMutableAudioBufferListPointer,
                 frames: Int,
                 release: Float) -> Bool {
        var channels = 0
        for index in 0..<buffers.count where buffers[index].mData != nil {
            channels += Int(buffers[index].mNumberChannels)
        }
        guard frames > 0, channels > 0, channels <= channelCapacity else { return false }
        var used = 0
        for index in 0..<buffers.count {
            let count = Int(buffers[index].mNumberChannels)
            guard count > 0, let data = buffers[index].mData else { continue }
            bufferData[used] = data.assumingMemoryBound(to: Float.self)
            bufferChannels[used] = count
            used += 1
        }
        let lookahead = BoostLookaheadLimiter.lookaheadFrames
        if channels != activeChannels {
            delay.update(repeating: 0, count: lookahead * channelCapacity)
            position = 0
            filledFrames = 0
            gain = 1
            targetGain = 1
            attackFrames = 0
            attackStep = 0
            holdFrames = 0
            activeChannels = channels
        }

        if filledFrames >= lookahead, isAtRest(release: release), fitsUnderCeiling(buffers: used, frames: frames) {
            delayOnly(buffers: used, frames: frames)
            return true
        }

        let ceiling = BoostLimiter.ceiling
        for frame in 0..<frames {
            var peak: Float = 0
            for index in 0..<used {
                let count = bufferChannels[index]
                let samples = bufferData[index] + frame * count
                for channel in 0..<count {
                    peak = max(peak, BoostLimiter.magnitude(samples + channel))
                }
            }

            let requiredGain = peak > ceiling ? ceiling / peak : 1
            let isOverCeiling = requiredGain < 1
            if requiredGain < targetGain {
                targetGain = requiredGain
                let nextStep = (targetGain - gain) / Float(lookahead)
                attackStep = attackFrames > 0 ? min(attackStep, nextStep) : nextStep
                attackFrames = lookahead
            }
            if isOverCeiling { holdFrames = lookahead }

            if attackFrames > 0 {
                gain += attackStep
                attackFrames -= 1
                if gain <= targetGain {
                    gain = targetGain
                    attackFrames = 0
                }
            } else if !isOverCeiling, holdFrames > 0 {
                holdFrames -= 1
            } else if !isOverCeiling {
                gain = 1 + (gain - 1) * release
                targetGain = gain
            }

            let isFilled = filledFrames >= lookahead
            var delayed = delay + position * channelCapacity
            for index in 0..<used {
                let count = bufferChannels[index]
                let samples = bufferData[index] + frame * count
                for channel in 0..<count {
                    let output = isFilled ? delayed[channel] : 0
                    delayed[channel] = samples[channel]
                    samples[channel] = output * gain
                }
                delayed += count
            }
            position += 1
            if position == lookahead { position = 0 }
            if !isFilled { filledFrames += 1 }
        }
        return true
    }

    /// Whether every sample of the block is a number inside the ceiling. The
    /// peak scan alone may skip a sample that is not a number and lose the peak
    /// beside it; the sum of the squares never does.
    private func fitsUnderCeiling(buffers: Int, frames: Int) -> Bool {
        for index in 0..<buffers {
            let count = vDSP_Length(frames * bufferChannels[index])
            var peak: Float = 0
            var energy: Float = 0
            vDSP_maxmgv(bufferData[index], 1, &peak, count)
            vDSP_svesq(bufferData[index], 1, &energy, count)
            guard peak <= BoostLimiter.ceiling, !energy.isNaN else { return false }
        }
        return true
    }

    /// Swaps the block with the delay line, one stretch of the ring at a time,
    /// and applies the gain at rest to what comes out.
    private func delayOnly(buffers: Int, frames: Int) {
        let lookahead = BoostLookaheadLimiter.lookaheadFrames
        var done = 0
        while done < frames {
            let stretch = min(frames - done, lookahead - position)
            var delayed = delay + position * channelCapacity
            for index in 0..<buffers {
                let count = bufferChannels[index]
                let samples = bufferData[index] + done * count
                if count == channelCapacity {
                    vDSP_vswap(samples, 1, delayed, 1, vDSP_Length(stretch * count))
                } else {
                    for channel in 0..<count {
                        vDSP_vswap(samples + channel, vDSP_Stride(count),
                                   delayed + channel, vDSP_Stride(channelCapacity), vDSP_Length(stretch))
                    }
                }
                delayed += count
            }
            done += stretch
            position += stretch
            if position == lookahead { position = 0 }
        }
        guard gain != 1 else { return }
        var gain = gain
        for index in 0..<buffers {
            vDSP_vsmul(bufferData[index], 1, &gain, bufferData[index], 1, vDSP_Length(frames * bufferChannels[index]))
        }
    }
}

/// Zero-lookahead fallback for an unexpected output shape. It still links all
/// buffers, so the whole callback has one latency and one gain.
struct BoostBufferListLimiter {
    private var envelope: Float = 0

    mutating func process(_ buffers: UnsafeMutableAudioBufferListPointer,
                          frames: Int,
                          release: Float) {
        guard frames > 0 else { return }
        for frame in 0..<frames {
            var peak: Float = 0
            for buffer in buffers {
                let channels = Int(buffer.mNumberChannels)
                guard channels > 0,
                      let samples = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                let base = frame * channels
                for channel in 0..<channels { peak = max(peak, BoostLimiter.magnitude(samples + base + channel)) }
            }
            envelope = peak > envelope ? peak : peak + (envelope - peak) * release
            guard envelope > BoostLimiter.ceiling else { continue }
            let gain = BoostLimiter.ceiling / envelope
            for buffer in buffers {
                let channels = Int(buffer.mNumberChannels)
                guard channels > 0,
                      let samples = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                let base = frame * channels
                for channel in 0..<channels { samples[base + channel] *= gain }
            }
        }
    }
}
