// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import SwiftUI

/// Plausible readings for a 16-core Ryzen desktop with a Radeon card, a
/// light everyday load. Fixed seeds: every run draws the same pictures.
enum SampleData {
    /// Small deterministic generator (xorshift), so the graphs look alive
    /// but never change between runs.
    struct Noise {
        var state: UInt64
        mutating func next() -> Double {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return Double(state % 10_000) / 10_000
        }
    }

    /// A wandering series around `base`, with a few short bursts.
    static func series(count: Int, base: Double, spread: Double, bursts: [Int: Double] = [:],
                       seed: UInt64, range: ClosedRange<Double> = 0...1) -> [Double] {
        var noise = Noise(state: seed)
        var value = base
        return (0..<count).map { index in
            value += (noise.next() - 0.5) * spread
            value = value * 0.85 + base * 0.15
            var sample = value
            if let burst = bursts[index] { sample += burst }
            return min(range.upperBound, max(range.lowerBound, sample))
        }
    }

    static let gib: UInt64 = 1 << 30
    static let mib: UInt64 = 1 << 20

    static func systemSnapshot() -> SystemSnapshot {
        var s = SystemSnapshot()
        s.cpuTemperature = 47
        s.gpuTemperature = 41
        s.cpuPower = 46.8
        s.gpuPower = 27.4
        s.gpuFreq = 512
        s.gpuFan = 0
        s.cpuUsage = 0.11
        s.cpuSystemUsage = 0.03
        s.gpuUsage = 0.06
        s.memoryTotal = 32 * gib
        s.memoryUsed = UInt64(17.6 * Double(gib))
        s.memoryAppUsed = UInt64(11.2 * Double(gib))
        s.memoryCompressed = 612 * mib
        s.memoryCached = UInt64(7.4 * Double(gib))
        s.memorySwapUsed = 0
        s.memoryPageIns = 9 * gib
        s.memoryPageOuts = 0
        s.memoryPressure = .normal
        s.gpuMemoryUsed = UInt64(1.9 * Double(gib))
        s.gpuMemoryTotal = 16 * gib
        s.netDownBytesPerSec = 184_000
        s.netUpBytesPerSec = 22_000
        s.cpuHistory = series(count: 120, base: 0.10, spread: 0.06,
                              bursts: [34: 0.22, 35: 0.18, 71: 0.31, 72: 0.12, 104: 0.15], seed: 7)
        s.cpuSystemHistory = s.cpuHistory.map { $0 * 0.28 }
        s.gpuHistory = series(count: 120, base: 0.05, spread: 0.04,
                              bursts: [71: 0.18, 72: 0.10], seed: 11)
        s.memoryHistory = series(count: 120, base: 0.55, spread: 0.01, seed: 13)
        s.memoryAppHistory = s.memoryHistory.map { $0 * 0.64 }
        s.cpuFreqHistory = series(count: 120, base: 3.9, spread: 0.4, seed: 17, range: 2.2...5.1)
        s.isKextAvailable = true
        s.numPhysicalCores = 16
        s.cores = (0..<32).map { index in
            var noise = Noise(state: UInt64(100 + index))
            let busy = [0, 2, 5, 9].contains(index)
            let load = Float(busy ? 18 + noise.next() * 30 : noise.next() * 9)
            return CoreSnapshot(id: index,
                                freqMHz: Float(busy ? 4_650 + noise.next() * 300 : 3_400 + noise.next() * 900),
                                loadPct: load,
                                isLogical: index % 2 == 1,
                                systemPct: load * 0.25)
        }
        s.ccdTemperatures = [46.5, 43.0]
        s.peakCPUFreq = 4.93
        s.avgCPUFreq = 3.88
        return s
    }

    // MARK: AMD power

    // Each ends on the reading the System tab shows.
    static let packagePower = series(count: 59, base: 46, spread: 9,
                                     bursts: [18: 38, 19: 22, 41: 30], seed: 23, range: 28...142) + [46.8]
    static let packageTemperature = series(count: 59, base: 48, spread: 3,
                                           bursts: [18: 9, 19: 7, 41: 8], seed: 29, range: 38...80) + [47]

    // MARK: Fans

    static func fans() -> [FanState] {
        [
            FanState(id: 0, name: "CPU Fan", rpm: 1_046, throttlePWM: 92, isKextAuto: false,
                     controlMode: .curve, mappedCurveIndex: 0),
            FanState(id: 1, name: "Pump", rpm: 2_412, throttlePWM: 178, isKextAuto: false,
                     controlMode: .curve, mappedCurveIndex: 1),
            FanState(id: 2, name: "System Fan 1", rpm: 742, throttlePWM: 77, isKextAuto: true,
                     controlMode: .auto),
            FanState(id: 3, name: "System Fan 2", rpm: 738, throttlePWM: 77, isKextAuto: true,
                     controlMode: .auto),
        ]
    }

    static func curves() -> [FanCurveDefinition] {
        [
            FanCurveDefinition(name: "Quiet", kextSlot: 0, points: [
                FanCurvePoint(temp: 30, pwm: 22),
                FanCurvePoint(temp: 50, pwm: 32),
                FanCurvePoint(temp: 65, pwm: 48),
                FanCurvePoint(temp: 78, pwm: 74),
                FanCurvePoint(temp: 88, pwm: 100),
            ]),
            FanCurveDefinition(name: "Pump", kextSlot: 1, points: [
                FanCurvePoint(temp: 30, pwm: 60),
                FanCurvePoint(temp: 60, pwm: 70),
                FanCurvePoint(temp: 80, pwm: 100),
            ]),
        ]
    }
}
