// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// Per-CCD figures derived from data the app already has: the kext's CCD
/// count, its per-physical-core clocks and the CPPC ranking (selector 21).
/// Pure, so `./build.sh --test` covers 1-CCD, 2-CCD and X3D layouts.
enum AMDCCDTopology {
    /// The CCD a physical core sits on. Desktop Zen 3 and Zen 4 number the
    /// physical cores in one block per CCD (a 5900XT: cores 0–7 on CCD 0,
    /// 8–15 on CCD 1; a 5900X: 0–5 and 6–11). Nil when the cores do not
    /// split evenly, so an unusual topology shows no per-CCD figures
    /// instead of wrong ones.
    static func ccd(ofPhysicalCore physical: Int, physicalCount: Int, ccdCount: Int) -> Int? {
        guard ccdCount > 0, physicalCount >= ccdCount, physicalCount % ccdCount == 0,
              (0..<physicalCount).contains(physical) else { return nil }
        return physical / (physicalCount / ccdCount)
    }

    /// One value per physical core, picked from per-logical-thread values
    /// with the same thread order the core grid uses
    /// (`SystemMonitor.coreTopology`): the first thread of each core.
    static func perPhysicalCore<T>(_ logical: [T], physicalCount: Int) -> [T] {
        let places = SystemMonitor.coreTopology(logicalCount: logical.count, physicalCount: physicalCount)
        var out: [Int: T] = [:]
        for (index, place) in places.enumerated() where !place.isLogical && out[place.physicalIndex] == nil {
            out[place.physicalIndex] = logical[index]
        }
        return out.keys.sorted().compactMap { out[$0] }
    }

    struct Clock: Equatable {
        let averageMHz: Double
        let maxMHz: Double
    }

    /// Average and maximum clock of each CCD over its own cores. A core
    /// without a reading (0 MHz) is left out; a CCD with no reading at all
    /// is nil. Empty when the cores cannot be mapped to CCDs.
    static func clocks(physicalMHz: [Double], ccdCount: Int) -> [Clock?] {
        let count = physicalMHz.count
        guard ccdCount > 0, ccd(ofPhysicalCore: 0, physicalCount: count, ccdCount: ccdCount) != nil else { return [] }
        var groups = Array(repeating: [Double](), count: ccdCount)
        for (core, mhz) in physicalMHz.enumerated() where mhz > 0 && mhz.isFinite {
            if let c = ccd(ofPhysicalCore: core, physicalCount: count, ccdCount: ccdCount) {
                groups[c].append(mhz)
            }
        }
        return groups.map { values in
            guard let maxValue = values.max() else { return nil }
            return Clock(averageMHz: values.reduce(0, +) / Double(values.count), maxMHz: maxValue)
        }
    }

    /// The CCDs that carry 3D V-Cache.
    ///
    /// Only a part named X3D can have one. On a two-CCD X3D part
    /// (7950X3D, 7900X3D, 9950X3D, 9900X3D) only one CCD has the cache and
    /// it runs a lower clock ceiling, so every one of its cores reports a
    /// lower CPPC HighestPerformance than every core of the other CCD.
    /// Without that clean split (CPPC off, equal or overlapping scores)
    /// nothing is marked: the cache CCD is never guessed. A single-CCD X3D
    /// part has nothing to tell apart and gets no mark; an "X3D2" part has
    /// the cache on every CCD.
    ///
    /// - Parameters:
    ///   - highestPerf: CPPC HighestPerformance per physical core.
    static func cacheCCDs(brand: String, highestPerf: [UInt8], ccdCount: Int) -> Set<Int> {
        let name = brand.uppercased()
        guard name.contains("X3D"), ccdCount == 2 else { return [] }
        let count = highestPerf.count
        guard ccd(ofPhysicalCore: 0, physicalCount: count, ccdCount: ccdCount) != nil else { return [] }
        if name.contains("X3D2") { return [0, 1] }
        var groups: [[UInt8]] = [[], []]
        for (core, perf) in highestPerf.enumerated() {
            guard perf > 0, let c = ccd(ofPhysicalCore: core, physicalCount: count, ccdCount: ccdCount) else {
                return []
            }
            groups[c].append(perf)
        }
        guard let max0 = groups[0].max(), let min0 = groups[0].min(),
              let max1 = groups[1].max(), let min1 = groups[1].min() else { return [] }
        if max0 < min1 { return [0] }
        if max1 < min0 { return [1] }
        return []
    }

    /// AMD's product name for the stacked cache; not translated.
    static let vCacheLabel = "3D V-Cache"

    /// The line under a CCD's temperature: "3D V-Cache" on the cache CCD,
    /// then the CCD's average and maximum clock. Nil when there is neither.
    /// - Parameter clockFormat: two `%@` slots, average then maximum.
    static func caption(for ccd: Int, clocks: [Clock?], cacheCCDs: Set<Int>, clockFormat: String) -> String? {
        var parts: [String] = []
        if cacheCCDs.contains(ccd) { parts.append(vCacheLabel) }
        if clocks.indices.contains(ccd), let clock = clocks[ccd] {
            func ghz(_ mhz: Double) -> String { MetricFormat.fixed(mhz / 1000, decimals: 2, unit: "GHz") }
            parts.append(String(format: clockFormat, ghz(clock.averageMHz), ghz(clock.maxMHz)))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
