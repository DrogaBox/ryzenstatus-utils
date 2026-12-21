// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Combine
import Foundation
import IOKit

/// The families whose IOAccelerator publishes Apple's PerformanceStatistics.
/// The family decides which keys are real: Polaris and Vega publish an edge
/// temperature and no trustworthy package power; Navi 10/14/21/23 publish
/// hotspot temperature and a real ASIC power.
enum AMDGPUFamily: String, Equatable, Sendable {
    case polaris
    case vega10
    case vega12
    case vega20
    case navi

    var temperatureIsHotspot: Bool { self == .navi }
    var powerIsReal: Bool { self == .navi }
    var coreClockIsReal: Bool { self == .polaris || self == .vega10 || self == .navi }
    var memoryClockIsReal: Bool { self == .polaris || self == .vega10 || self == .navi }
    var activityIsReal: Bool { self != .vega12 }

    private static let polarisIDs: Set<UInt32> = [
        0x67E0, 0x67E3, 0x67E8, 0x67EB, 0x67EF, 0x67FF, 0x67E1, 0x67E7, 0x67E9,
        0x67C0, 0x67C1, 0x67C2, 0x67C4, 0x67C7, 0x67DF, 0x67D0, 0x67C8, 0x67C9, 0x67CA, 0x67CC, 0x67CF
    ]
    private static let vega10IDs: Set<UInt32> = [
        0x6860, 0x6861, 0x6862, 0x6863, 0x6864, 0x6867, 0x6868, 0x6869,
        0x686A, 0x686B, 0x686C, 0x686D, 0x686E, 0x686F, 0x687F
    ]
    private static let vega12IDs: Set<UInt32> = [0x69A0, 0x69A1, 0x69A2, 0x69A3, 0x69AF]
    private static let vega20IDs: Set<UInt32> = [0x66A0, 0x66A1, 0x66A2, 0x66A3, 0x66A7, 0x66AF]
    private static let naviIDs: Set<UInt32> = [
        0x7340, 0x7341, 0x7343, 0x7347, 0x734F,
        0x7360,
        0x73E3, 0x73FF, 0x73E0,
        0x73A2, 0x73AB, 0x73BF, 0x73A3,
        0x7310, 0x7312, 0x7318, 0x7319, 0x731A, 0x731B, 0x731F
    ]

    static func forDeviceID(_ deviceID: UInt32) -> AMDGPUFamily? {
        if polarisIDs.contains(deviceID) { return .polaris }
        if vega10IDs.contains(deviceID) { return .vega10 }
        if vega12IDs.contains(deviceID) { return .vega12 }
        if vega20IDs.contains(deviceID) { return .vega20 }
        if naviIDs.contains(deviceID) { return .navi }
        return nil
    }
}

/// One AMD GPU read from its IOAccelerator PerformanceStatistics. Only values
/// proven real for that family are present; a hidden key is nil, never 0.
struct AMDGPUReading: Equatable, Identifiable, Sendable {
    let id: UInt64
    let deviceID: UInt32
    let family: AMDGPUFamily
    let temperature: Double?
    let powerWatts: Double?
    let fanRPM: Double?
    let coreClockMHz: Double?
    let memoryClockMHz: Double?
    let activityPercent: Double?
    let deviceUtilizationPercent: Double?
    let vramFreeBytes: UInt64?
    let vramUsedBytes: UInt64?

    var displayName: String { String(format: "GPU 0x%04X", deviceID) }

    /// The label the GPU section shows for the temperature key, never generic.
    func temperatureLabel(_ strings: SensorStrings) -> String {
        family.temperatureIsHotspot ? strings.gpuHotspot : strings.gpuEdgeTemperature
    }

    /// Parses one accelerator's IORegistry properties. The tests use the same
    /// entry-point with made-up dictionaries that match what each driver writes.
    static func parse(properties: [String: Any], entryID: UInt64 = 0) -> AMDGPUReading? {
        if let vendor = pciNumber(properties["vendor-id"]), vendor != 0x1002 { return nil }
        guard let deviceID = pciNumber(properties["device-id"]),
              deviceID >= 0, deviceID <= Double(UInt32.max) else { return nil }
        let stats = properties["PerformanceStatistics"] as? [String: Any] ?? properties
        return parse(performanceStatistics: stats, deviceID: UInt32(deviceID), entryID: entryID)
    }

    static func parse(performanceStatistics values: [String: Any],
                      deviceID: UInt32,
                      entryID: UInt64 = 0) -> AMDGPUReading? {
        guard let family = AMDGPUFamily.forDeviceID(deviceID) else { return nil }
        let temperature = plausibleTemperature(number(values["Temperature(C)"]))
        let power = family.powerIsReal ? plausiblePower(number(values["Total Power(W)"])) : nil
        let fan = plausibleFanRPM(number(values["Fan Speed(RPM)"]))
        let core = family.coreClockIsReal
            ? plausibleClock(number(values["Core Clock(MHz)"]), max: 5_000) : nil
        let memory = family.memoryClockIsReal
            ? plausibleClock(number(values["Memory Clock(MHz)"]), max: 20_000) : nil
        let activity = family.activityIsReal
            ? plausiblePercent(number(values["GPU Activity(%)"])) : nil
        let utilization = plausiblePercent(number(values["Device Utilization %"]))
        let vramFree = plausibleVramBytes(values["vramFreeBytes"])
        let vramUsed = plausibleVramBytes(values["inUseVidMemoryBytes"])
        guard temperature != nil || power != nil || fan != nil || core != nil || memory != nil
                || activity != nil || utilization != nil || vramFree != nil else { return nil }
        return AMDGPUReading(id: entryID, deviceID: deviceID, family: family,
                             temperature: temperature, powerWatts: power, fanRPM: fan,
                             coreClockMHz: core, memoryClockMHz: memory,
                             activityPercent: activity, deviceUtilizationPercent: utilization,
                             vramFreeBytes: vramFree, vramUsedBytes: vramUsed)
    }

    /// IORegistry keeps PCI ids as four little-endian bytes, or as a number.
    private static func pciNumber(_ raw: Any?) -> Double? {
        if let data = raw as? Data, data.count >= 4 {
            let value = UInt32(data[0]) | UInt32(data[1]) << 8 | UInt32(data[2]) << 16 | UInt32(data[3]) << 24
            return Double(value)
        }
        return number(raw)
    }

    private static func number(_ raw: Any?) -> Double? {
        let value: Double?
        if let number = raw as? NSNumber { value = number.doubleValue }
        else if let number = raw as? Double { value = number }
        else if let number = raw as? Float { value = Double(number) }
        else if let number = raw as? Int { value = Double(number) }
        else if let number = raw as? UInt64 { value = Double(number) }
        else { value = nil }
        guard let value, value.isFinite else { return nil }
        return value
    }

    private static func plausibleTemperature(_ value: Double?) -> Double? {
        guard let value, value > 0, value < 150 else { return nil }
        return value
    }

    private static func plausiblePower(_ value: Double?) -> Double? {
        guard let value, value > 0, value <= 1_500 else { return nil }
        return value
    }

    private static func plausibleFanRPM(_ value: Double?) -> Double? {
        guard let value, value > 0, value <= 10_000 else { return nil }
        return value
    }

    private static func plausibleClock(_ value: Double?, max: Double) -> Double? {
        guard let value, value > 0, value <= max else { return nil }
        return value
    }

    private static func plausiblePercent(_ value: Double?) -> Double? {
        guard let value, value >= 0, value <= 100 else { return nil }
        return value
    }

    private static func plausibleVramBytes(_ raw: Any?) -> UInt64? {
        let value: UInt64?
        if let number = raw as? NSNumber { value = number.uint64Value }
        else if let number = raw as? UInt64 { value = number }
        else if let number = raw as? Int, number > 0 { value = UInt64(number) }
        else { value = nil }
        guard let value, value > 0, value < (1 << 40) else { return nil }
        return value
    }
}

/// Enumerates AMD IOAccelerator services and parses their PerformanceStatistics.
/// No registers are touched: only IORegistry properties Apple already publishes.
enum AMDGPUPerformanceReader {
    static func readAll() -> [AMDGPUReading] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"),
                                           &iterator) == kIOReturnSuccess else { return [] }
        defer { IOObjectRelease(iterator) }
        var readings: [AMDGPUReading] = []
        var seenDeviceIDs = Set<UInt32>()
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            guard let ref = IORegistryEntryCreateCFProperty(entry, "PerformanceStatistics" as CFString,
                                                            kCFAllocatorDefault, 0),
                  let stats = ref.takeRetainedValue() as? [String: Any],
                  let deviceID = GPUControlCardDevice.deviceID(from: entry, depth: 4),
                  !seenDeviceIDs.contains(deviceID) else { continue }
            var entryID: UInt64 = 0
            IORegistryEntryGetRegistryEntryID(entry, &entryID)
            guard let reading = AMDGPUReading.parse(performanceStatistics: stats,
                                                    deviceID: deviceID, entryID: entryID) else { continue }
            seenDeviceIDs.insert(deviceID)
            readings.append(reading)
        }
        return readings
    }
}

/// Publishes the PerformanceStatistics readings at the same one-second cadence
/// the GPU section uses, and shares the same cached read with the monitor.
final class AMDGPUPerformanceService: ObservableObject, @unchecked Sendable {
    static let shared = AMDGPUPerformanceService()
    static let pollInterval: TimeInterval = 1

    @Published private(set) var readings: [AMDGPUReading] = []

    private let lock = NSLock()
    private var cached: [AMDGPUReading] = []
    private var lastRefresh: TimeInterval = -.infinity
    private let queue = DispatchQueue(label: "com.ryzenstatus.amdgpu.performance", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var clients = 0

    private init() {}

    /// Returns the last readings, refreshing them at most once per second.
    func readingsIfNeeded() -> [AMDGPUReading] {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        if now - lastRefresh < Self.pollInterval - 0.1 {
            let current = cached
            lock.unlock()
            return current
        }
        let next = AMDGPUPerformanceReader.readAll()
        lastRefresh = now
        let changed = next != cached
        cached = next
        lock.unlock()
        if changed {
            DispatchQueue.main.async { [weak self] in self?.readings = next }
        }
        return next
    }

    /// One read outside the app's run loop.
    static func readOnce() -> [AMDGPUReading] {
        AMDGPUPerformanceReader.readAll()
    }

    /// Balanced with `stop()`; the first client starts the one-second poll.
    @MainActor func start() {
        clients += 1
        guard clients == 1 else { return }
        // The first read too runs on the queue: it walks the registry, which
        // must not hold the main thread.
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: Self.pollInterval,
                       leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            _ = self?.readingsIfNeeded()
        }
        self.timer = timer
        timer.resume()
    }

    @MainActor func stop() {
        guard clients > 0 else { return }
        clients -= 1
        guard clients == 0 else { return }
        timer?.cancel()
        timer = nil
    }
}
