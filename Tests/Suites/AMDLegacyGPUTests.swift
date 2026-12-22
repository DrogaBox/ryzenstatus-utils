// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

enum AMDLegacyGPUTests {
    static func run(_ suite: TestSuite) {
        familyMapping(suite)
        familyFixtures(suite)
        hiddenValues(suite)
        labels(suite)
        malformed(suite)
        severalCards(suite)
        kextValues(suite)
        kextCards(suite)
        cadence(suite)
    }

    // MARK: - Made-up IORegistry dictionaries

    /// These dictionaries are made up. They copy only the property shape and
    /// the keys/divisors proven by IDA for each driver, with arbitrary values.
    private static func entry(deviceID: UInt16, vendorID: UInt16 = 0x1002,
                              temperature: Any? = nil, power: Any? = nil,
                              fanRPM: Any? = nil, coreClock: Any? = nil,
                              memoryClock: Any? = nil, activity: Any? = nil,
                              utilization: Any? = nil, vramFree: Any? = nil) -> [String: Any] {
        var stats: [String: Any] = [:]
        if let temperature { stats["Temperature(C)"] = temperature }
        if let power { stats["Total Power(W)"] = power }
        if let fanRPM { stats["Fan Speed(RPM)"] = fanRPM }
        if let coreClock { stats["Core Clock(MHz)"] = coreClock }
        if let memoryClock { stats["Memory Clock(MHz)"] = memoryClock }
        if let activity { stats["GPU Activity(%)"] = activity }
        if let utilization { stats["Device Utilization %"] = utilization }
        if let vramFree { stats["vramFreeBytes"] = vramFree }
        return [
            "vendor-id": Data([UInt8(vendorID & 0xff), UInt8(vendorID >> 8), 0, 0]),
            "device-id": Data([UInt8(deviceID & 0xff), UInt8(deviceID >> 8), 0, 0]),
            "PerformanceStatistics": stats,
        ]
    }

    private static func familyMapping(_ suite: TestSuite) {
        suite.expect(AMDGPUFamily.forDeviceID(0x67DF) == .polaris, "RX 480/580 (Polaris Ellesmere) is Polaris")
        suite.expect(AMDGPUFamily.forDeviceID(0x67EF) == .polaris, "RX 460/560 (Polaris Baffin) is Polaris")
        suite.expect(AMDGPUFamily.forDeviceID(0x687F) == .vega10, "Vega 56/64 is Vega 10")
        suite.expect(AMDGPUFamily.forDeviceID(0x69AF) == .vega12, "Vega 12 is Vega 12")
        suite.expect(AMDGPUFamily.forDeviceID(0x66AF) == .vega20, "Radeon VII is Vega 20")
        suite.expect(AMDGPUFamily.forDeviceID(0x731F) == .navi, "RX 5700 XT (Navi 10) is Navi")
        suite.expect(AMDGPUFamily.forDeviceID(0x7340) == .navi, "RX 5500 XT (Navi 14) is Navi")
        suite.expect(AMDGPUFamily.forDeviceID(0x73BF) == .navi, "RX 6800 XT (Navi 21) is Navi")
        suite.expect(AMDGPUFamily.forDeviceID(0x1234) == nil, "an unknown PCI id is not guessed")
    }

    private static func familyFixtures(_ suite: TestSuite) {
        // Polaris 0x67DF: made-up values matching the keys/divisors IDA shows.
        let polaris = AMDGPUReading.parse(properties: entry(deviceID: 0x67DF, temperature: 49,
                                                             power: 121, fanRPM: 900,
                                                             coreClock: 1183, memoryClock: 2000,
                                                             activity: 7, utilization: 5,
                                                             vramFree: NSNumber(value: 4_000_000_000)))
        suite.expect(polaris?.displayName == "GPU 0x67DF", "Polaris is named by its device id")
        suite.expect(polaris?.temperature == 49, "Polaris temperature is exposed")
        suite.expect(polaris?.fanRPM == 900, "Polaris fan RPM is exposed")
        suite.expect(polaris?.coreClockMHz == 1183 && polaris?.memoryClockMHz == 2000,
                     "Polaris current clocks are exposed")
        suite.expect(polaris?.activityPercent == 7 && polaris?.deviceUtilizationPercent == 5,
                     "Polaris activity and device utilization are exposed")
        suite.expect(polaris?.vramFreeBytes == 4_000_000_000, "Polaris free VRAM is exposed")

        // Vega 10 0x687F: made-up values.
        let vega10 = AMDGPUReading.parse(properties: entry(deviceID: 0x687F, temperature: 55,
                                                             power: 210, fanRPM: 1100,
                                                             coreClock: 1630, memoryClock: 1000,
                                                             activity: 33, utilization: 21))
        suite.expect(vega10?.displayName == "GPU 0x687F", "Vega 10 is named by its device id")
        suite.expect(vega10?.temperature == 55 && vega10?.fanRPM == 1100,
                     "Vega 10 temperature and fan are exposed")
        suite.expect(vega10?.coreClockMHz == 1630 && vega10?.memoryClockMHz == 1000,
                     "Vega 10 current clocks are exposed")
        suite.expect(vega10?.activityPercent == 33 && vega10?.deviceUtilizationPercent == 21,
                     "Vega 10 activity and device utilization are exposed")

        // Vega 12 0x69AF: made-up values; core/activity stubs publish 0.
        let vega12 = AMDGPUReading.parse(properties: entry(deviceID: 0x69AF, temperature: 52,
                                                             power: 0, fanRPM: 1200,
                                                             coreClock: 0, memoryClock: 1000,
                                                             activity: 0, utilization: 9))
        suite.expect(vega12?.temperature == 52 && vega12?.fanRPM == 1200,
                     "Vega 12 temperature and fan are exposed")
        suite.expect(vega12?.coreClockMHz == nil && vega12?.powerWatts == nil && vega12?.activityPercent == nil,
                     "Vega 12 hides its zero core clock, power and activity stub")

        // Vega 20 / Radeon VII 0x66AF: made-up values; clocks and power are 0 stubs.
        let vega20 = AMDGPUReading.parse(properties: entry(deviceID: 0x66AF, temperature: 58,
                                                             power: 0, fanRPM: 1500,
                                                             coreClock: 0, memoryClock: 0,
                                                             activity: 44, utilization: 40))
        suite.expect(vega20?.temperature == 58 && vega20?.fanRPM == 1500,
                     "Radeon VII temperature and fan are exposed")
        suite.expect(vega20?.coreClockMHz == nil && vega20?.memoryClockMHz == nil && vega20?.powerWatts == nil,
                     "Radeon VII hides zero clocks and power")
        suite.expect(vega20?.activityPercent == 44 && vega20?.deviceUtilizationPercent == 40,
                     "Radeon VII activity and device utilization are real")

        // Navi 10 (RX 5700 XT) and Navi 14 (RX 5500 XT): made-up values.
        for (id, name) in [(UInt16(0x731F), "GPU 0x731F"), (UInt16(0x7340), "GPU 0x7340")] {
            let navi = AMDGPUReading.parse(properties: entry(deviceID: id, temperature: 71,
                                                              power: 90, fanRPM: 1800,
                                                              coreClock: 1600, memoryClock: 1750,
                                                              activity: 88, utilization: 70))
            suite.expect(navi?.displayName == name, "\(name) is named by its device id")
            suite.expect(navi?.temperature == 71 && navi?.powerWatts == 90,
                         "\(name) exposes its real hotspot and power")
            suite.expect(navi?.fanRPM == 1800 && navi?.coreClockMHz == 1600 && navi?.memoryClockMHz == 1750,
                         "\(name) exposes its real fan and clocks")
            suite.expect(navi?.activityPercent == 88 && navi?.deviceUtilizationPercent == 70,
                         "\(name) exposes its real activity")
        }
    }

    private static func hiddenValues(_ suite: TestSuite) {
        let polaris = AMDGPUReading.parse(properties: entry(deviceID: 0x67DF, temperature: 49, power: 121))
        suite.expect(polaris?.powerWatts == nil, "Polaris power is hidden: its scale is wrong")
        let vega10 = AMDGPUReading.parse(properties: entry(deviceID: 0x687F, temperature: 55, power: 210))
        suite.expect(vega10?.powerWatts == nil, "Vega 10 power is hidden: its scale is wrong")
        let navi = AMDGPUReading.parse(properties: entry(deviceID: 0x731F, temperature: 60, power: 90))
        suite.expect(navi?.powerWatts == 90, "Navi power is the real ASIC power")
        suite.expect(AMDGPUReading.parse(properties: ["device-id": Data([0xDF, 0x67, 0, 0])]) == nil,
                     "a card with no proven reading is skipped")
    }

    private static func labels(_ suite: TestSuite) {
        let strings = FeatureStrings.sensors(.enUS)
        let edge = AMDGPUReading.parse(properties: entry(deviceID: 0x67DF, temperature: 49))
        let hotspot = AMDGPUReading.parse(properties: entry(deviceID: 0x731F, temperature: 71))
        suite.expect(edge?.temperatureLabel(strings) == strings.gpuEdgeTemperature,
                     "Polaris temperature is labelled Edge")
        suite.expect(hotspot?.temperatureLabel(strings) == strings.gpuHotspot,
                     "Navi temperature is labelled Hotspot")
        suite.expect(edge?.temperatureLabel(strings) != strings.temperature
                        && hotspot?.temperatureLabel(strings) != strings.temperature,
                     "neither temperature uses a generic Temperature label")
        let vega = AMDGPUReading.parse(properties: entry(deviceID: 0x66AF, temperature: 58))
        suite.expect(vega?.temperatureLabel(strings) == strings.gpuEdgeTemperature,
                     "Radeon VII temperature is labelled Edge")
    }

    private static func malformed(_ suite: TestSuite) {
        let badTemp = AMDGPUReading.parse(properties: entry(deviceID: 0x67DF, temperature: "hot"))
        suite.expect(badTemp == nil, "a non-numeric temperature is ignored")
        let outOfRange = AMDGPUReading.parse(properties: entry(deviceID: 0x67DF, temperature: 200,
                                                                fanRPM: 20_000, activity: 101))
        suite.expect(outOfRange == nil, "out-of-range sensor values are ignored")
        let zero = AMDGPUReading.parse(properties: entry(deviceID: 0x731F, temperature: 0, power: 0))
        suite.expect(zero == nil, "zero temperature and power are not real readings")
        let intel = AMDGPUReading.parse(properties: entry(deviceID: 0x67DF, vendorID: 0x8086, temperature: 49))
        suite.expect(intel == nil, "an Intel GPU with a colliding id is rejected")
        let direct = AMDGPUReading.parse(performanceStatistics: ["Temperature(C)": NSNumber(value: 45),
                                                                 "Device Utilization %": NSNumber(value: 12)],
                                         deviceID: 0x67DF, entryID: 42)
        suite.expect(direct?.id == 42 && direct?.temperature == 45 && direct?.deviceUtilizationPercent == 12,
                     "the live parser keeps the registry entry id and reads numbers")
    }

    private static func severalCards(_ suite: TestSuite) {
        func accelerator(_ entryID: UInt64, _ deviceID: UInt32, _ temperature: Double?,
                         vramUsed: Int = 0) -> AMDGPUPerformanceReader.Accelerator {
            var stats: [String: Any] = ["inUseVidMemoryBytes": NSNumber(value: vramUsed)]
            if let temperature { stats["Temperature(C)"] = NSNumber(value: temperature) }
            return .init(entryID: entryID, deviceID: deviceID, statistics: stats)
        }
        let twins = AMDGPUPerformanceReader.readings(from: [accelerator(10, 0x67DF, 40, vramUsed: 1_000),
                                                            accelerator(20, 0x67DF, 60, vramUsed: 2_000)])
        suite.expect(twins.map(\.id) == [10, 20] && twins.map(\.temperature) == [40, 60],
                     "two cards of the same model are two readings")
        suite.expect(twins.map(\.vramUsedBytes) == [1_000, 2_000], "each reading has its own card's memory in use")
        let oneCard = AMDGPUPerformanceReader.readings(from: [accelerator(10, 0x67DF, nil), accelerator(10, 0x67DF, 41),
                                                              accelerator(10, 0x67DF, 42)])
        suite.expect(oneCard.map(\.temperature) == [41], "two accelerators of one card are one reading, the first with values")

        func kextGPU(_ id: Int, _ entryID: UInt64?) -> GPUDeviceSnapshot {
            GPUDeviceSnapshot(id: id, temperature: 50, power: 0, supportsPower: false, registryEntryID: entryID)
        }
        let kext = [kextGPU(0, 10), kextGPU(1, 30), kextGPU(2, 20)]
        suite.expect(AMDKextGPUCards.withoutReading(kext, readings: twins).map(\.id) == [1],
                     "a GPU only the kext knows keeps its row, one with a reading is not listed twice")
        suite.expect(AMDKextGPUCards.withoutReading(kext, readings: []).map(\.id) == [0, 1, 2],
                     "without readings every kext GPU keeps its row")
        suite.expect(AMDKextGPUCards.withoutReading([kextGPU(0, nil)], readings: twins).map(\.id) == [0],
                     "a kext GPU whose card is not known is never hidden")
    }

    /// Values shaped as a Polaris card gives them: the driver has no package
    /// power it can be trusted with, the processor kext reads it.
    private static func kextValues(_ suite: TestSuite) {
        func reading(_ entryID: UInt64, _ deviceID: UInt32, _ stats: [String: Any]) -> AMDGPUReading? {
            AMDGPUReading.parse(performanceStatistics: stats, deviceID: deviceID, entryID: entryID)
        }
        func kextGPU(_ id: Int, _ entryID: UInt64?, temperature: Double, power: Double) -> GPUDeviceSnapshot {
            GPUDeviceSnapshot(id: id, temperature: temperature, power: power, supportsPower: true, registryEntryID: entryID)
        }
        let stats: [String: Any] = ["Temperature(C)": NSNumber(value: 49), "Fan Speed(RPM)": NSNumber(value: 900),
                                    "Core Clock(MHz)": NSNumber(value: 1183), "Memory Clock(MHz)": NSNumber(value: 2000),
                                    "GPU Activity(%)": NSNumber(value: 7), "Device Utilization %": NSNumber(value: 5)]
        let polaris = reading(10, 0x67DF, stats)
        let kext = [kextGPU(0, 20, temperature: 70, power: 150), kextGPU(1, 10, temperature: 51, power: 33.5)]

        let filled = polaris?.filled(from: kext)
        suite.expect(polaris?.powerWatts == nil && filled?.powerWatts == 33.5,
                     "Polaris power is the kext's for the same card, not the first kext GPU's")
        suite.expect(filled?.temperature == 49 && filled?.fanRPM == 900 && filled?.coreClockMHz == 1183
                        && filled?.memoryClockMHz == 2000 && filled?.activityPercent == 7
                        && filled?.deviceUtilizationPercent == 5,
                     "every value the driver gives stays the driver's")
        suite.expect(filled.map { AMDKextGPUCards.withoutReading(kext, readings: [$0]).map(\.id) } == [0],
                     "the card with both keeps one row, with the power in it")

        suite.expect(polaris?.filled(from: [kextGPU(0, 20, temperature: 70, power: 150)]) == polaris,
                     "another card's power is never used")
        suite.expect(polaris?.filled(from: [kextGPU(0, nil, temperature: 70, power: 150)]) == polaris,
                     "a kext GPU whose card is not known fills nothing")
        suite.expect(polaris.map { $0.filled(from: [kextGPU(0, 10, temperature: 0, power: 0)]).powerWatts == nil } == true,
                     "the kext's zero is no reading")

        let strings = FeatureStrings.sensors(.enUS)
        let noTemperature = reading(10, 0x67DF, ["Fan Speed(RPM)": NSNumber(value: 900)])?.filled(from: kext)
        suite.expect(noTemperature?.temperature == 51 && noTemperature?.temperatureLabel(strings) == strings.gpuEdgeTemperature,
                     "a missing temperature is the kext's for the same card")
        suite.expect(noTemperature != nil && reading(10, 0x67DF, ["Fan Speed(RPM)": NSNumber(value: 900)])
                        .map { $0.filled(from: [kextGPU(0, 10, temperature: 255, power: 0)]).temperature == nil } == true,
                     "the kext's invalid sample, 255, is no temperature")
        let navi = reading(10, 0x731F, ["Total Power(W)": NSNumber(value: 90)])?.filled(from: kext)
        suite.expect(navi?.powerWatts == 90 && navi?.temperature == 51 && navi?.temperatureLabel(strings) == strings.temperature,
                     "Navi keeps the driver's power, and the kext's temperature is not called a hotspot")

        // The one temperature and power of the menu bar and the dashboard.
        suite.expect(AMDKextGPUCards.main(of: kext, readingID: 10)?.id == 1,
                     "they are the card the other GPU values come from")
        suite.expect(AMDKextGPUCards.main(of: kext, readingID: 30) == nil,
                     "a card the kext does not read is not mixed with one it does")
        suite.expect(AMDKextGPUCards.main(of: kext, readingID: nil)?.id == 0
                        && AMDKextGPUCards.main(of: [kextGPU(0, nil, temperature: 50, power: 20)], readingID: 10)?.id == 0
                        && AMDKextGPUCards.main(of: [], readingID: 10) == nil,
                     "without a known card they are the kext's first GPU")

        let cache = ProcessorModel.GPUCache()
        cache.update(count: 2, temperatures: [70, 51], powers: [0, 33.5], capabilities: [0, 1], entryIDs: [20, 10])
        suite.expect(cache.devices == [GPUDeviceSnapshot(id: 0, temperature: 70, power: 0, supportsPower: false, registryEntryID: 20),
                                       kextGPU(1, 10, temperature: 51, power: 33.5)],
                     "the kext's arrays become one snapshot per GPU")
        cache.update(count: 2, temperatures: [70], powers: [12])
        suite.expect(cache.devices == [GPUDeviceSnapshot(id: 0, temperature: 70, power: 12, supportsPower: true),
                                       GPUDeviceSnapshot(id: 1, temperature: 0, power: 0, supportsPower: false)],
                     "short arrays from an older kext read as 0, with power support told by the value")
    }

    /// The app finds the kext's GPUs by the same device ids the kext takes, read
    /// here from its source.
    private static func kextCards(_ suite: TestSuite) {
        let path = "SMCAMDProcessor_Source/AMDRyzenCPUPowerManagement/AMDGPU.cpp"
        let source = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        guard let start = source.range(of: "bool AMDGPUDevice::initFromDevice"),
              let end = source.range(of: "default:", range: start.upperBound..<source.endIndex),
              let pattern = try? NSRegularExpression(pattern: "case 0x([0-9A-F]{4})(?: \\.\\.\\. 0x([0-9A-F]{4}))?:") else {
            suite.expect(false, "\(path) has the kext's list of GPUs")
            return
        }
        let list = String(source[start.upperBound..<end.lowerBound])
        var ids = Set<UInt32>()
        for match in pattern.matches(in: list, range: NSRange(list.startIndex..., in: list)) {
            let bounds = (1...2).compactMap { Range(match.range(at: $0), in: list).flatMap { UInt32(list[$0], radix: 16) } }
            if let low = bounds.first, let high = bounds.last { ids.formUnion(low...high) }
        }
        let differ = (UInt32(0)...0xFFFF).filter { AMDKextGPUCards.kextReads(deviceID: $0) != ids.contains($0) }
        suite.expect(ids.count > 500 && differ.isEmpty,
                     "the app and the kext take the same GPU ids: \(differ.prefix(8).map { String($0, radix: 16) })")
        suite.expect(AMDKextGPUCards.entryIDs(kextCount: 0).isEmpty, "no kext GPUs, no cards")
    }

    private static func cadence(_ suite: TestSuite) {
        suite.expect(AMDGPUPerformanceService.pollInterval == 1 && GPUSensorsService.pollInterval == 1,
                     "the new reader polls at the same one-second cadence as the GPU section")
    }
}
