// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import Foundation
import IOKit
import SwiftUI

/// The dashboards and metrics services: which samples count, which pages
/// keep sampling, how process rows and adapter rates are read, which
/// hardware writes a bulk action sends, and the strings they show. Pure
/// functions are tested directly; a source check stands in only where the
/// rule lives in wiring with no pure seam.
enum DashboardMetricsTests {
    static func run(_ suite: TestSuite) {
        coreLoadBaselines(suite)
        coreTopology(suite)
        ccdTopology(suite)
        temperatureBridge(suite)
        alertNeeds(suite)
        kextPollRules(suite)
        adapterRates(suite)
        monitorIntervals(suite)
        pageActivity(suite)
        processTable(suite)
        monitorWindow(suite)
        monitorWindowMenu(suite)
        curveOptimizerPlan(suite)
        longHistoryFallback(suite)
        fanCurveGeometry(suite)
        energyAndSummaries(suite)
        writeStatus(suite)
        stringParity(suite)
        wiring(suite)
    }

    // MARK: - SystemMonitor

    private static func tick(_ user: UInt64, _ system: UInt64, _ idle: UInt64) -> CPUTickSample {
        CPUTickSample(user: user, system: system, idle: idle, nice: 0)
    }

    private static func coreLoadBaselines(_ suite: TestSuite) {
        let now = [tick(100, 0, 100), tick(100, 0, 100)]
        let before = [tick(0, 0, 0), tick(0, 0, 0)]
        suite.expect(SystemMonitor.coreLoads(current: now, previous: [], elapsed: 1) == nil,
                     "no per-core baseline publishes no cores")
        suite.expect(SystemMonitor.coreLoads(current: now, previous: [tick(0, 0, 0)], elapsed: 1) == nil,
                     "a changed CPU count is a new baseline")
        suite.expect(SystemMonitor.coreLoads(current: now, previous: before, elapsed: 13) == nil,
                     "a gap over 12.5 s is a new baseline, not a gap-long average")
        suite.expect(SystemMonitor.coreLoads(current: now, previous: before, elapsed: nil) == nil,
                     "an unknown baseline time is no baseline")
        let loads = SystemMonitor.coreLoads(current: now, previous: before, elapsed: SystemMonitor.maximumTickGap)
        suite.expect(loads?.count == 2, "a usable baseline gives one load per core")
        suite.expectClose(loads?.first??.busy ?? -1, 0.5, "half the ticks busy is 50 %")
        let wrapped = SystemMonitor.coreLoads(current: [tick(5, 0, 5)], previous: [tick(10, 0, 10)], elapsed: 1)
        suite.expect(wrapped?.count == 1 && wrapped?.first.map { $0 == nil } == true,
                     "a core whose counters went backwards gets no load")
    }

    private static func coreTopology(_ suite: TestSuite) {
        let smt = SystemMonitor.coreTopology(logicalCount: 12, physicalCount: 6)
        suite.expect(smt.map(\.physicalIndex) == [0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5],
                     "with SMT the two threads of a core sit next to each other")
        suite.expect(smt.map(\.isLogical) == (0..<12).map { $0 % 2 == 1 },
                     "every second thread is the logical sibling")
        let noSMT = SystemMonitor.coreTopology(logicalCount: 8, physicalCount: 8)
        suite.expect(noSMT.map(\.physicalIndex) == Array(0..<8) && noSMT.allSatisfy { !$0.isLogical },
                     "without SMT every logical CPU is a core")
        suite.expect(SystemMonitor.coreTopology(logicalCount: 0, physicalCount: 8).isEmpty,
                     "no CPUs reported is no topology")
        suite.expect(SystemMonitor.hostPhysicalCoreCount >= 1, "the kernel's core count is at least one")
    }

    /// Fixtures: a 5800X (1 CCD), a 5900XT (2×8) and a 5900X (2×6), and
    /// two-CCD X3D parts with and without a clean CPPC split.
    private static func ccdTopology(_ suite: TestSuite) {
        typealias T = AMDCCDTopology
        // Core → CCD in blocks.
        suite.expect((0..<16).map { T.ccd(ofPhysicalCore: $0, physicalCount: 16, ccdCount: 2) }
                        == (0..<16).map { $0 < 8 ? 0 : 1 }, "5900XT: cores 0–7 on CCD 0, 8–15 on CCD 1")
        suite.expect((0..<12).map { T.ccd(ofPhysicalCore: $0, physicalCount: 12, ccdCount: 2) }
                        == (0..<12).map { $0 < 6 ? 0 : 1 }, "5900X: six cores per CCD")
        suite.expect((0..<8).allSatisfy { T.ccd(ofPhysicalCore: $0, physicalCount: 8, ccdCount: 1) == 0 },
                     "5800X: every core on the one CCD")
        suite.expect(T.ccd(ofPhysicalCore: 0, physicalCount: 10, ccdCount: 3) == nil
                        && T.ccd(ofPhysicalCore: 16, physicalCount: 16, ccdCount: 2) == nil
                        && T.ccd(ofPhysicalCore: 0, physicalCount: 16, ccdCount: 0) == nil,
                     "uneven splits, cores past the end and no CCDs map to nothing")

        // Per-thread values to per-core, in the core grid's order.
        suite.expect(T.perPhysicalCore([10, 11, 20, 21, 30, 31, 40, 41], physicalCount: 4) == [10, 20, 30, 40],
                     "with SMT the first thread of each core stands for it")
        suite.expect(T.perPhysicalCore([1, 2, 3, 4], physicalCount: 4) == [1, 2, 3, 4], "without SMT nothing is dropped")

        // Clocks per CCD.
        let one = T.clocks(physicalMHz: [4000, 4200, 0, 4400, 3600, 3800, 4600, 4000], ccdCount: 1)
        suite.expect(one.count == 1 && one[0]?.maxMHz == 4600
                        && abs((one[0]?.averageMHz ?? 0) - 28600.0 / 7) < 0.001,
                     "1 CCD: average over the cores with a reading, 0 MHz left out")
        let twoMHz: [Double] = [4800, 4700, 4600, 4500, 4400, 4300, 4200, 4100,
                                3600, 3600, 3600, 3600, 3700, 3700, 3700, 3900]
        let two = T.clocks(physicalMHz: twoMHz, ccdCount: 2)
        suite.expect(two.count == 2 && two[0]?.maxMHz == 4800 && two[0]?.averageMHz == 4450
                        && two[1]?.maxMHz == 3900 && two[1]?.averageMHz == 3675,
                     "2 CCD: each CCD averages and peaks over its own eight cores")
        let asleep = T.clocks(physicalMHz: [4000, 4100, 0, 0], ccdCount: 2)
        suite.expect(asleep.count == 2 && asleep[0]?.maxMHz == 4100 && asleep[1] == nil,
                     "a CCD with no reading has no clock, not 0 MHz")
        suite.expect(T.clocks(physicalMHz: [4000, 4100, 4200], ccdCount: 2).isEmpty,
                     "cores that do not split evenly give no per-CCD clocks")

        // 3D V-Cache detection.
        let x3dSplit: [UInt8] = [166, 166, 161, 166, 156, 161, 151, 156,
                                 196, 201, 206, 201, 196, 191, 206, 201]
        suite.expect(T.cacheCCDs(brand: "AMD Ryzen 9 7950X3D 16-Core Processor", highestPerf: x3dSplit, ccdCount: 2) == [0],
                     "7950X3D: the CCD whose every core is below the other's is the cache CCD")
        let flipped = Array(x3dSplit[8...] + x3dSplit[..<8])
        suite.expect(T.cacheCCDs(brand: "AMD Ryzen 9 7950X3D 16-Core Processor", highestPerf: flipped, ccdCount: 2) == [1],
                     "the cache CCD is found on either side")
        let x3d12: [UInt8] = [151, 156, 151, 146, 156, 151, 186, 191, 196, 186, 191, 181]
        suite.expect(T.cacheCCDs(brand: "AMD Ryzen 9 7900X3D 12-Core Processor", highestPerf: x3d12, ccdCount: 2) == [0],
                     "7900X3D: six-core CCDs")
        suite.expect(T.cacheCCDs(brand: "AMD Ryzen 9 5950X 16-Core Processor", highestPerf: x3dSplit, ccdCount: 2).isEmpty,
                     "a part not named X3D never gets a cache CCD, whatever its scores")
        let overlap: [UInt8] = [166, 166, 161, 196, 156, 161, 151, 156,
                                196, 201, 206, 201, 196, 191, 206, 160]
        suite.expect(T.cacheCCDs(brand: "AMD Ryzen 9 7950X3D 16-Core Processor", highestPerf: overlap, ccdCount: 2).isEmpty,
                     "overlapping scores mark nothing: the cache CCD is never guessed")
        suite.expect(T.cacheCCDs(brand: "AMD Ryzen 9 7950X3D 16-Core Processor", highestPerf: Array(repeating: 166, count: 16), ccdCount: 2).isEmpty,
                     "equal scores mark nothing")
        suite.expect(T.cacheCCDs(brand: "AMD Ryzen 9 7950X3D 16-Core Processor", highestPerf: [], ccdCount: 2).isEmpty
                        && T.cacheCCDs(brand: "AMD Ryzen 9 7950X3D 16-Core Processor",
                                       highestPerf: [0] + Array(x3dSplit.dropFirst()), ccdCount: 2).isEmpty,
                     "no CPPC, or a core without a score, marks nothing")
        suite.expect(T.cacheCCDs(brand: "AMD Ryzen 7 7800X3D 8-Core Processor", highestPerf: Array(x3dSplit[..<8]), ccdCount: 1).isEmpty,
                     "a single-CCD X3D part has nothing to tell apart")
        suite.expect(T.cacheCCDs(brand: "AMD Ryzen 9 9950X3D2 16-Core Processor", highestPerf: Array(repeating: 200, count: 16), ccdCount: 2) == [0, 1],
                     "an X3D2 part has the cache on both CCDs")

        // The line under a CCD temperature.
        let clock = T.Clock(averageMHz: 4450, maxMHz: 4800)
        suite.expect(T.caption(for: 0, clocks: [clock, nil], cacheCCDs: [0], clockFormat: "avg %@ · max %@")
                        == "3D V-Cache · avg " + MetricFormat.fixed(4.45, decimals: 2, unit: "GHz")
                        + " · max " + MetricFormat.fixed(4.8, decimals: 2, unit: "GHz"),
                     "cache CCD: the label, then its clocks")
        suite.expect(T.caption(for: 1, clocks: [clock, nil], cacheCCDs: [0], clockFormat: "avg %@ · max %@") == nil,
                     "no clock and no cache: no line")
        suite.expect(T.caption(for: 1, clocks: [clock], cacheCCDs: [1], clockFormat: "avg %@ · max %@") == "3D V-Cache",
                     "the label alone when the CCD has no clock")

        // Every language has the clock line with its two slots.
        for language in AppLanguage.allCases {
            let format = FeatureStrings.sensors(language).ccdClockFormat
            suite.expect(format.components(separatedBy: "%@").count == 3, "\(language): ccdClockFormat has two %@ slots")
        }

        // Hardware Validation names the CPPC split it saw.
        var hv = HardwareValidation.Snapshot()
        hv.cpuBrand = "AMD Ryzen 9 7950X3D 16-Core Processor"
        hv.ccdTempsC = [55, 63.75]
        hv.coreHighestPerf = x3dSplit
        suite.expect(HardwareValidation.ccdHighestPerfLine(hv) == "ccd cppc highest: 1=151-166 2=191-206 v-cache=1",
                     "the report gives each CCD's CPPC range and the cache CCD")
        hv.cpuBrand = "AMD Ryzen 9 5900XT 16-Core Processor"
        suite.expect(HardwareValidation.ccdHighestPerfLine(hv)?.hasSuffix("v-cache=none") == true,
                     "a part without X3D says none")
        hv.coreHighestPerf = []
        suite.expect(HardwareValidation.ccdHighestPerfLine(hv) == nil, "no CPPC scores, no line")
        suite.expect(HardwareValidation.sensorLines(hv).allSatisfy { !$0.hasPrefix("ccd cppc") },
                     "and the sensors block leaves it out")
    }

    private static func temperatureBridge(_ suite: TestSuite) {
        suite.expectClose(SystemMonitor.temperatureBridge(stride: 1, intervalSeconds: 1), 12,
                          "the bridge never drops under 12 s")
        suite.expectClose(SystemMonitor.temperatureBridge(stride: 5, intervalSeconds: 1), 12,
                          "a 5 s stride still bridges 12 s")
        suite.expectClose(SystemMonitor.temperatureBridge(stride: 3, intervalSeconds: 5), 33,
                          "a slow background stride bridges a couple of gaps")
    }

    private static func alertNeeds(_ suite: TestSuite) {
        func needs(_ keys: Set<String>, available: Set<AppFeature> = [.monitorCPU, .monitorMemory, .monitorDisk,
                                                                        .monitorPower, .monitorGPU],
                   battery: Bool = true) -> SystemMonitorPanelNeeds {
            SystemMonitorPanelNeeds.alerts(boolFor: { keys.contains($0) },
                                           isAvailable: { available.contains($0) },
                                           hasInternalBattery: battery)
        }
        suite.expect(needs([]) == SystemMonitorPanelNeeds.none, "no alert samples nothing")
        suite.expect(needs([DefaultsKey.monitorAlertBattery], battery: false) == SystemMonitorPanelNeeds.none,
                     "a battery alert on a desktop samples nothing")
        let battery = needs([DefaultsKey.monitorAlertBattery])
        suite.expect(battery.battery && battery.cpu && battery.cpuTemperature
                     && !battery.gpu && !battery.network && !battery.disk && !battery.system,
                     "a battery alert samples the battery plus what the thermal check reads")
        let gpuPower = needs([DefaultsKey.monitorAlertGPUPower])
        suite.expect(gpuPower.gpu && !gpuPower.gpuTemperature && !gpuPower.memory,
                     "the GPU power alert rides the GPU read that brings the kext power")
        let memory = needs([DefaultsKey.monitorAlertMemory])
        suite.expect(memory.memory && !memory.disk && !memory.network, "a memory alert samples memory")
        suite.expect(needs([DefaultsKey.monitorAlertDisk], available: []) == SystemMonitorPanelNeeds.none,
                     "an alert whose metric the hub switched off samples nothing")
        suite.expect(!needs([DefaultsKey.monitorAlertCPU]).peripheralBattery,
                     "no alert wakes the peripheral battery sampler")
    }

    private static func kextPollRules(_ suite: TestSuite) {
        suite.expect(AmdPowerControlsModel.historySampleDue(last: nil, now: 5), "the first sample is always due")
        suite.expect(!AmdPowerControlsModel.historySampleDue(last: 10, now: 12),
                     "a second surface's sync 2 s later adds no history sample")
        suite.expect(AmdPowerControlsModel.historySampleDue(last: 10, now: 12.5),
                     "2.5 s after the last sample the next one is due")
        suite.expect(AmdPowerControlsModel.pmDecodeIsLive(snapshotValid: true, snapshotAgeMs: 1_000),
                     "a valid, fresh PM snapshot is live")
        suite.expect(!AmdPowerControlsModel.pmDecodeIsLive(snapshotValid: true, snapshotAgeMs: 60_000),
                     "an old PM snapshot is not shown as live")
        suite.expect(!AmdPowerControlsModel.pmDecodeIsLive(snapshotValid: false, snapshotAgeMs: 0),
                     "an invalid PM snapshot is not shown as live")
    }

    private static func adapterRates(_ suite: TestSuite) {
        suite.expectClose(NetworkScannerService.rate(previous: 1_000, current: 3_000, elapsed: 2), 1_000,
                          "bytes over seconds")
        suite.expectClose(NetworkScannerService.rate(previous: 5, current: 1, elapsed: 1), 0,
                          "a counter that went backwards is no burst")
        suite.expectClose(NetworkScannerService.rate(previous: 0, current: 10, elapsed: 0), 0,
                          "no elapsed time is no rate")
        let big = UInt64(1) << 33
        suite.expectClose(NetworkScannerService.rate(previous: big, current: big + 4_096, elapsed: 1), 4_096,
                          "64-bit counters past 4 GiB still give the delta")
    }

    private static func monitorIntervals(_ suite: TestSuite) {
        suite.expect(Defaults.allowedMonitorIntervals == [1.0, 2.0, 5.0],
                     "only intervals that sample as often as they say are offered")
        suite.expectClose(Defaults.sanitizedMonitorInterval(0.5), 1, "a stored 0.5 s becomes 1 s")
        suite.expectClose(Defaults.sanitizedMonitorInterval(0.7), 1, "a stored 0.7 s becomes 1 s")
    }

    private static func pageActivity(_ suite: TestSuite) {
        suite.expect(SettingsPageActivity.isActive(appeared: true, windowVisible: true),
                     "a page on screen in a visible window is live")
        suite.expect(!SettingsPageActivity.isActive(appeared: true, windowVisible: false),
                     "a closed or hidden Settings window stops the page")
        suite.expect(!SettingsPageActivity.isActive(appeared: false, windowVisible: true),
                     "a page that left stops")
        suite.expect(!SettingsPageActivity.isActive(appeared: false, windowVisible: false), "both off is off")
        suite.expect(SettingsLivePage.allCases.count == Set(SettingsLivePage.allCases.map { "\($0)" }).count,
                     "one row per page")
        suite.expect(!SettingsLivePage.amdValidation.holdsMonitorClient && !SettingsLivePage.amdValidation.holdsLiveSync,
                     "Validation takes its snapshot on request and holds nothing open")
        suite.expect(!SettingsLivePage.amdOverclocking.holdsMonitorClient && SettingsLivePage.amdOverclocking.holdsLiveSync,
                     "Overclocking reads only the kext caches")

        // A closed Settings window lets its pages go: kept, they re-evaluated
        // on every system monitor tick with nobody looking.
        let delegate = source("Sources/RyzenStatus/App/AppDelegate.swift", suite)
        suite.expect(delegate.contains("NSHostingController(rootView: SettingsWindowRoot())")
                     && !delegate.contains("NSHostingController(rootView: SettingsView())"),
                     "the Settings window hosts the root that can drop its pages")
        let open = delegate.range(of: "func openSettingsWindow()").map { String(delegate[$0.upperBound...].prefix(4_000)) } ?? ""
        suite.expect(open.contains("SettingsWindowContent.shared.set(true)") && open.contains("layoutSubtreeIfNeeded()"),
                     "opening Settings loads and lays out the pages before the window shows")
        let close = delegate.range(of: "func windowWillClose(").map { String(delegate[$0.upperBound...].prefix(1_600)) } ?? ""
        suite.expect(close.contains("SettingsWindowContent.shared.set(false)") && close.contains("!window.isVisible"),
                     "closing Settings drops the pages once the window is off screen")
        let content = SettingsWindowContent()
        content.set(true)
        content.set(false)
        suite.expect(!content.isLoaded, "the pages are dropped when the window closes")
    }

    // MARK: - Process rows

    private static func processTable(_ suite: TestSuite) {
        let output = """
          PID  PPID  %CPU    RSS COMM
          437     1  12.5  20480 /System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer
          901   437   3,5   1024 /Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Helper
        garbage line
            0     0   0.0      0 kernel_task
           77     1   abc    100 /usr/sbin/bad
        """
        let rows = ProcessTable.parse(output)
        suite.expect(rows.count == 2, "the header, malformed lines and pid 0 are skipped, never read as zeros")
        suite.expect(rows.first?.pid == 437 && rows.first?.ppid == 1, "pid and parent pid")
        suite.expectClose(rows.first?.cpuPercent ?? -1, 12.5, "ps's %cpu as reported")
        suite.expectClose(rows.first?.rssBytes ?? -1, 20_480 * 1_024, "resident memory in bytes")
        suite.expect(rows.last?.shortName == "Google Chrome Helper",
                     "a name with spaces is kept whole")
        suite.expectClose(rows.last?.cpuPercent ?? -1, 3.5, "a comma decimal reads like a point")
        suite.expect(ProcessTable.psArguments == ["-eo", "pid,ppid,pcpu,rss,comm"],
                     "one ps listing, the one the process manager reads")
    }

    // MARK: - Monitor window

    private static func monitorWindow(_ suite: TestSuite) {
        for section in MonitorSection.allCases {
            let needs = section.monitorNeeds
            suite.expect(!needs.system, "\(section) never asks for every sampler")
            suite.expect(needs.cpu && needs.memory && needs.network && needs.gpu,
                         "\(section) keeps the live charts' families, so their history has no false gap")
        }
        suite.expect(MonitorSection.summary.monitorNeeds.disk && !MonitorSection.summary.monitorNeeds.power,
                     "the overview samples disk, which it shows, and not the battery/SMC power it never shows")
        suite.expect(!MonitorSection.processes.monitorNeeds.disk && !MonitorSection.history.monitorNeeds.power,
                     "sections that do not show disk or power do not sample them")
        suite.expect(MonitorSection.diagnostics.monitorNeeds.cpuTemperature,
                     "diagnostics reads the CPU temperature for its heat notice")

        suite.expect(MonitorSection.restored(nil) == .summary, "no saved section opens the Overview")
        suite.expect(MonitorSection.restored("bogus") == .summary, "an unknown saved section opens the Overview")
        suite.expect(MonitorSection.restored("processor", isAvailable: { _ in true }) == .processor,
                     "an available saved section reopens")
        suite.expect(MonitorSection.restored("history", isAvailable: { $0 != .history }) == .summary,
                     "a saved section whose feature is off falls back to the Overview")
        suite.expect(AppFeature.monitorInsights.monitorSection == .diagnostics
                     && AppFeature.monitorAnalytics.monitorSection == .history
                     && AppFeature.monitorEnergy.monitorSection == .processes
                     && AppFeature.monitorNetworkDetails.monitorSection == .network
                     && AppFeature.monitorCPU.monitorSection == nil,
                     "each monitor extra opens the Monitor on its own section")

        let listed = [AppUsage(pid: 1, name: "Safari", cpuPercent: 1, memoryBytes: 1),
                      AppUsage(pid: 2, name: "Mail", cpuPercent: 2, memoryBytes: 2)]
        suite.expect(ProcessesFeed.matching(listed, search: "").count == 2, "an empty search lists every app")
        suite.expect(ProcessesFeed.matching(listed, search: " saf ").map(\.pid) == [1],
                     "the search matches part of the name, any case, ignoring outer spaces")
        suite.expect(ProcessesFeed.matching(listed, search: "zzz").isEmpty, "a search with no match lists nothing")
        for language in AppLanguage.allCases {
            suite.expect(String(format: FeatureStrings.dashboard(language).processCountFormat, 37).contains("37"),
                         "\(language.rawValue) process count line shows the count")
        }

        let off = ProcessesSection.energyGate(available: false, hidden: false, hiddenByGate: false)
        suite.expect(off.hide == true && off.hiddenByGate, "with the feature off the energy column is hidden by the gate")
        let userHidden = ProcessesSection.energyGate(available: false, hidden: true, hiddenByGate: false)
        suite.expect(userHidden.hide == nil && !userHidden.hiddenByGate,
                     "a column the user hid stays the user's choice while the feature is off")
        let back = ProcessesSection.energyGate(available: true, hidden: true, hiddenByGate: true)
        suite.expect(back.hide == false && !back.hiddenByGate, "the feature coming back restores what the gate hid")
        let kept = ProcessesSection.energyGate(available: true, hidden: true, hiddenByGate: false)
        suite.expect(kept.hide == nil, "with the feature on, the user's own hide is left alone")

        let unsaved = ProcessesSection.restoredColumns(from: Data())
        suite.expect(unsaved.failure == nil && unsaved.columns == TableColumnCustomization<ProcessTableRow>(),
                     "with no saved layout the table opens on the default columns, and nothing is logged")
        let stale = ProcessesSection.restoredColumns(from: Data("not a layout".utf8))
        suite.expect(stale.failure != nil && stale.columns == TableColumnCustomization<ProcessTableRow>(),
                     "a saved layout that no longer decodes falls back to the default and reports the failure")
        var customized = TableColumnCustomization<ProcessTableRow>()
        customized[visibility: "gpu"] = .hidden
        let saved = (try? JSONEncoder().encode(customized)) ?? Data()
        let restored = ProcessesSection.restoredColumns(from: saved)
        suite.expect(restored.failure == nil && restored.columns == customized,
                     "a saved layout comes back as it was saved")

        let cpu = [ProcessUsage(pid: 1, name: "Busy", value: 40), ProcessUsage(pid: 2, name: "helper", value: 0)]
        let memory = [ProcessUsage(pid: 2, name: "helper", value: 900), ProcessUsage(pid: 1, name: "Busy", value: 100)]
        let realNames: [pid_t: String] = [1: "Busy App", 2: "Heavy App"]
        let apps = ProcessUsageService.combined(cpu: cpu, memory: memory) { pid, fallback in realNames[pid] ?? fallback }
        suite.expect(apps.map(\.pid) == [1, 2], "every app of the CPU ranking, in its order")
        suite.expectClose(apps.first?.memoryBytes ?? -1, 100, "an app's memory joins its CPU row")
        suite.expect(apps.map(\.name) == ["Busy App", "Heavy App"],
                     "every row carries the app's real name, the one the terminate check compares")

        suite.expect(ProcessKillRequest.make(pid: 9, name: "Safari", startedAt: 42, currentName: "Safari")?.startedAt == 42,
                     "a row that still names its app gets a request carrying the start time read now")
        suite.expect(ProcessKillRequest.make(pid: 9, name: "Safari", startedAt: 42, currentName: "Mail") == nil,
                     "a pid that now names another app gets no request")
        suite.expect(ProcessKillRequest.make(pid: 9, name: "Safari", startedAt: nil, currentName: "Safari") == nil,
                     "a process that quit gets no request")
        suite.expect(ProcessKillRequest.make(pid: 9, name: "Safari", startedAt: 42, currentName: "") == nil,
                     "a live name that cannot be read never passes for the expected app")
        suite.expect(ProcessKillRequest.make(pid: 9, name: "", startedAt: 42, currentName: "") == nil,
                     "a row with no name is never acted on")

        let none = SystemMonitorPanelNeeds()
        suite.expect(!SystemMonitor.samplesInForeground(fullMonitor: false, menuPanel: none, dashboard: none, island: false),
                     "nothing on screen samples on the background strides")
        suite.expect(SystemMonitor.samplesInForeground(fullMonitor: false, menuPanel: none,
                                                        dashboard: MonitorSection.processes.monitorNeeds, island: false),
                     "a visible Monitor window samples on the foreground strides")
        suite.expect(SystemMonitor.samplesInForeground(fullMonitor: false, menuPanel: none, dashboard: none, island: true),
                     "the open island's System page samples on the foreground strides")
        suite.expect(SystemMonitorPanelNeeds.none.merging(MonitorSection.summary.monitorNeeds) == MonitorSection.summary.monitorNeeds,
                     "the window's needs merge with no others unchanged")

        suite.expectClose(TrendChart.niceCeiling(149.1), 150, "a top grid line reads like a familiar value")
        suite.expectClose(TrendChart.niceCeiling(61), 80, "61 rounds up to 80")
        suite.expectClose(TrendChart.niceCeiling(3.2), 4, "3.2 rounds up to 4")
        suite.expectClose(TrendChart.niceCeiling(0), 1, "an empty series still has a scale")
    }

    /// What the window holds while it is seen or not, and the View menu,
    /// all without opening a window: no Monitor window exists in this run.
    private static func monitorWindowMenu(_ suite: TestSuite) {
        for section in MonitorSection.allCases {
            let hidden = MonitorWindowState.holds(section: section, isVisible: false)
            suite.expect(hidden.needs == .none && !hidden.liveSync,
                         "hidden, minimized, covered or closed, the window holds no sampler on \(section)")
            let shown = MonitorWindowState.holds(section: section, isVisible: true)
            suite.expect(shown.needs == section.monitorNeeds && shown.liveSync == (section == .processor),
                         "visible on \(section), the window holds that section's families, and the kext poll only on Processor")
        }

        MainActor.assumeIsolated {
            for language in AppLanguage.allCases {
                let strings = MonitorWindowStrings.localized(language)
                let process = FeatureStrings.performanceSuite(language)
                let menu = MonitorWindowController.viewMenuItem(language: language).submenu
                let titles = menu?.items.filter { !$0.isSeparatorItem }.map(\.title) ?? []
                let expected = [strings.openMonitor] + MonitorSection.allCases.map { $0.title(strings) }
                    + [process.inspectButton, process.killButton + "…"]
                suite.expect(menu?.title == strings.viewMenu && titles == expected,
                             "\(language.rawValue) View menu is built in that language")
            }
            let controller = MonitorWindowController.shared
            let items = MonitorWindowController.viewMenuItem(language: .enUS).submenu?.items
                .filter { !$0.isSeparatorItem } ?? []
            suite.expect(items.count == MonitorSection.allCases.count + 3,
                         "the View menu lists Open, every section, Inspect and Terminate")
            suite.expect(items.first.map { controller.validateMenuItem($0) } == true,
                         "Open Monitor is offered with no window open, so a closed window can come back")
            suite.expect(items.dropFirst().allSatisfy { !controller.validateMenuItem($0) },
                         "with no Monitor window key, the sections, Inspect and Terminate are off")
        }

        let delegate = source("Sources/RyzenStatus/App/AppDelegate.swift", suite)
        suite.expect(delegate.contains("L10n.shared.$language") && delegate.contains("self?.installMainMenu()")
                     && delegate.contains("MonitorWindowController.viewMenuItem(language: L10n.shared.language)"),
                     "a language change rebuilds the main menu, the View menu with it")
    }

    // MARK: - Curve Optimizer

    private static func curveOptimizerPlan(_ suite: TestSuite) {
        suite.expect(CurveOptimizerWritePlan.changedCores(draft: [0, -5, 0], readback: nil).isEmpty,
                     "without a valid readback no difference is known, so nothing is written")
        suite.expect(CurveOptimizerWritePlan.changedCores(draft: [0, -5, 0], readback: [0, -5, 0]).isEmpty,
                     "no change writes nothing")
        suite.expect(CurveOptimizerWritePlan.changedCores(draft: [0, -7, 0], readback: [0, -5, 0]) == [1],
                     "only the changed core is written")
        suite.expect(CurveOptimizerWritePlan.coresToReset(readback: [0, -5, 3], coreCount: 3) == [1, 2],
                     "reset writes only cores the kext reports as non-zero")
        suite.expect(CurveOptimizerWritePlan.coresToReset(readback: [0, 0], coreCount: 2).isEmpty,
                     "everything at zero leaves nothing to reset")
        suite.expect(CurveOptimizerWritePlan.coresToReset(readback: nil, coreCount: 4) == [0, 1, 2, 3],
                     "with an unknown readback the reset the user asked for covers every core")
    }

    // MARK: - Long history

    private static func longHistoryFallback(_ suite: TestSuite) {
        let filled = LongHistoryStore.filledFromCoarse(fine: [.nan, 2, .nan], coarse: [1, 9, .nan])
        suite.expect(filled[0] == 1 && filled[1] == 2 && filled[2].isNaN,
                     "a bucket the fine ring lacks takes the minute ring's value; a real gap stays a gap")

        var coarse = LongHistoryTier(step: LongHistoryStore.coarseStep, capacity: LongHistoryStore.coarseCapacity)
        for minute in 0...60 { coarse.record(0.25, at: TimeInterval(minute * 60)) }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("long-history-test-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            try LongHistoryStore.encode([coarse]).write(to: url)
        } catch {
            suite.expect(false, "the long-history fixture could be written")
            return
        }
        let store = LongHistoryStore(fileURL: url, now: 3_600)
        suite.expect(store.averages(.cpu, range: .oneHour, end: 3_600).contains { $0.isFinite },
                     "after a relaunch the hour graph shows the saved minutes")
        store.record(.cpu, 0.5, at: 3_601)
        let tenMinutes = store.averages(.cpu, range: .tenMinutes, end: 3_602)
        suite.expect(tenMinutes.dropLast().contains { $0.isFinite },
                     "the minutes before launch stay on the ten-minute graph once new samples arrive")
    }

    // MARK: - Fan curve editor

    private static func fanCurveGeometry(_ suite: TestSuite) {
        let points = [FanCurvePoint(temp: 40, pwm: 30), FanCurvePoint(temp: 60, pwm: 50), FanCurvePoint(temp: 80, pwm: 90)]
        let low = FanCurveGeometry.clampedPoint(index: 1, temp: 10, pwm: 5, sorted: points, floor: 16)
        suite.expectClose(low.temp, 41, "a dragged point stays 1 °C above its left neighbour")
        suite.expectClose(low.pwm, 30, "and never below its left neighbour's duty")
        let high = FanCurveGeometry.clampedPoint(index: 1, temp: 95, pwm: 99, sorted: points, floor: 16)
        suite.expectClose(high.temp, 79, "a dragged point stays 1 °C below its right neighbour")
        suite.expectClose(high.pwm, 90, "and never above its right neighbour's duty")
        let edge = FanCurveGeometry.clampedPoint(index: 0, temp: -5, pwm: 2, sorted: points, floor: 16)
        suite.expect(edge.temp == 0 && edge.pwm == 16, "the first point stops at 0 °C and the floor")
        let tight = [FanCurvePoint(temp: 40, pwm: 60), FanCurvePoint(temp: 41, pwm: 50), FanCurvePoint(temp: 42, pwm: 40)]
        let pinned = FanCurveGeometry.clampedPoint(index: 1, temp: 50, pwm: 55, sorted: tight, floor: 16)
        suite.expect(pinned.temp == 41 && pinned.pwm == 60,
                     "crossed bounds (an older falling curve) pin the point to the lower bound")
        suite.expect(FanCurveGeometry.insertedPoint(temp: 40.5, pwm: 50, sorted: points, floor: 16) == nil,
                     "no new point closer than 1 °C to another")
        suite.expect(FanCurveGeometry.insertedPoint(temp: 41, pwm: 50, sorted: points, floor: 16) != nil,
                     "exactly 1 °C apart is allowed")
        let inserted = FanCurveGeometry.insertedPoint(temp: 70, pwm: 20, sorted: points, floor: 16)
        suite.expectClose(inserted?.pwm ?? -1, 50, "a new point's duty sits between its neighbours'")
    }

    // MARK: - Energy, summaries, formatting

    private static func energyAndSummaries(_ suite: TestSuite) {
        suite.expectClose(EnergyImpactService.score(cpuPct: 10, gpuPct: 2), 13,
                          "the estimate is CPU plus 1.5 × GPU, with no flat bonus for apps")
        suite.expectClose(EnergyImpactService.score(cpuPct: 0, gpuPct: 0), 0, "an idle process scores nothing")
        let summary = MetricSeriesSummary.summary([1, 3, .nan, 2])
        suite.expect(summary != nil, "a series with finite samples has a summary")
        suite.expectClose(summary?.average ?? -1, 2, "the average ignores non-finite samples")
        suite.expectClose(summary?.peak ?? -1, 3, "peak")
        suite.expectClose(summary?.last ?? -1, 2, "latest finite sample")
        suite.expect(MetricSeriesSummary.summary([]) == nil, "an empty series has no average, not 0")
        suite.expect(MetricSeriesSummary.summary([.nan]) == nil, "only gaps is no summary")

        let previous = MetricFormat.locale
        MetricFormat.locale = Locale(identifier: "en_US_POSIX")
        defer { MetricFormat.locale = previous }
        suite.expect(MetricFormat.temperaturePrecise(45.44, unit: .celsius) == "45.4 °C",
                     "the precise option shows one decimal and the unit")
        suite.expect(MetricFormat.temperaturePrecise(0, unit: .fahrenheit) == "32.0 °F",
                     "the precise option follows the temperature unit")
    }

    private static func writeStatus(_ suite: TestSuite) {
        let s = DashboardFeatureStrings.enUS
        suite.expect(AmdWriteStatus.text(kIOReturnNotReady, strings: s) == s.statusNotReady
                     && s.statusNotReady.contains("not ready"),
                     "NotReady says the driver may not be ready")
        suite.expect(AmdWriteStatus.text(kIOReturnNotPermitted, strings: s) == s.statusSmuRejected,
                     "a refused write has its own line")
        suite.expect(AmdWriteStatus.text(kIOReturnNotPermitted, strings: s, notPermitted: s.statusEnableOcFirst)
                     == s.statusEnableOcFirst, "a control can name what a refusal means there")
        suite.expect(AmdWriteStatus.text(kIOReturnBadArgument, strings: s, badArgument: s.statusInvalidCore)
                     == s.statusInvalidCore, "a bad argument names the control's input")
        suite.expect(AmdWriteStatus.text(ProcessorModel.kIOReturnNotPrivilegedCode, strings: s) == s.statusRequiresRoot,
                     "a privilege refusal asks for root or the boot flag")
        suite.expect(AmdWriteStatus.text(kern_return_t(bitPattern: 0xE000_0FFF), strings: s) == "Failed (0xE0000FFF)",
                     "an unknown code is shown, never swallowed")
    }

    // MARK: - Strings

    private static func specifiers(in format: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: "%(?:%|[0-9.]*(?:l|ll)?[@dDuUxXfFeEgGcCsSp])") else { return [] }
        let range = NSRange(format.startIndex..., in: format)
        return regex.matches(in: format, range: range).compactMap { match -> String? in
            guard let r = Range(match.range, in: format) else { return nil }
            let token = String(format[r])
            return token == "%%" ? nil : String(token.last!)
        }
    }

    private static func stringParity(_ suite: TestSuite) {
        let english = Mirror(reflecting: DashboardFeatureStrings.enUS).children
            .compactMap { child in child.label.map { ($0, child.value as? String ?? "") } }
        suite.expect(!english.isEmpty, "the dashboard strings have fields")
        for language in AppLanguage.allCases {
            let fields = Mirror(reflecting: DashboardFeatureStrings.current(language)).children
                .compactMap { child in child.label.map { ($0, child.value as? String ?? "") } }
            for (index, (name, value)) in fields.enumerated() {
                suite.expect(!value.trimmingCharacters(in: .whitespaces).isEmpty,
                             "\(language.rawValue).\(name) is filled")
                if index < english.count {
                    suite.expect(specifiers(in: value) == specifiers(in: english[index].1),
                                 "\(language.rawValue).\(name) keeps the English format specifiers")
                }
            }
        }
        for language in AppLanguage.allCases {
            let suiteStrings = FeatureStrings.performanceSuite(language)
            suite.expect(!suiteStrings.energyScoreColumn.isEmpty, "\(language.rawValue) names the energy score")
            let monitor = MonitorWindowStrings.localized(language)
            let english = Mirror(reflecting: MonitorWindowStrings.localized(.enUS)).children.map { ($0.label ?? "", $0.value as? String ?? "") }
            let fields = Mirror(reflecting: monitor).children.map { ($0.label ?? "", $0.value as? String ?? "") }
            suite.expect(fields.map(\.0) == english.map(\.0), "\(language.rawValue) Monitor strings have every field")
            for (index, field) in fields.enumerated() where index < english.count {
                suite.expect(!field.1.isEmpty, "\(language.rawValue).\(field.0) is filled in")
                suite.expect(specifiers(in: field.1) == specifiers(in: english[index].1),
                             "\(language.rawValue).\(field.0) keeps the English format specifiers")
            }
            suite.expect(MonitorSection.allCases.allSatisfy { !$0.title(monitor).isEmpty } && !monitor.viewMenu.isEmpty,
                         "\(language.rawValue) names every Monitor section and the View menu")
            suite.expect(specifiers(in: monitor.activeCoresFormat) == ["d", "d"]
                         && specifiers(in: monitor.averagePeakFormat) == ["@", "@"]
                         && specifiers(in: monitor.pptLimitFormat) == ["@"],
                         "\(language.rawValue) Monitor formats keep their specifiers")
        }
        suite.expect(FeatureStrings.performanceSuite(.enUS).energyScoreColumn.contains("Est."),
                     "the energy score is called an estimate")
    }

    // MARK: - Wiring

    private static func source(_ path: String, _ suite: TestSuite) -> String {
        let text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        suite.expect(!text.isEmpty, "\(path) is readable")
        return text
    }

    private static func wiring(_ suite: TestSuite) {
        let processes = source("Sources/RyzenStatus/UI/Dashboard/ProcessesSection.swift", suite)
        suite.expect(!processes.contains("SIGTERM") && processes.contains("KillProcessService.shared.kill(")
                     && processes.contains("startedAt: request.startedAt"),
                     "the process table's kill goes through KillProcessService, to the start time read on request")
        suite.expect(processes.contains("selection: $state.processSelection, sortOrder: $state.processSortOrder")
                     && processes.contains("feed.sortOrder = state.processSortOrder")
                     && !processes.contains("@State private var selection"),
                     "the table's sort order and selection live in the window state, so a trip to another section keeps them")
        let inspector = source("Sources/RyzenStatus/UI/MenuPanel/ProcessDetailSheet.swift", suite)
        suite.expect(inspector.contains("knownStartedAt ?? ProcessKillRequest.current(pid: row.pid, name: row.name)?.startedAt")
                     && processes.contains("startedAt: checked.startedAt"),
                     "the Inspector force quits only the start time read while checking the pid still names the app")
        for path in ["Sources/RyzenStatus/UI/Settings/MonitorSettings.swift",
                     "Sources/RyzenStatus/UI/Settings/MenuBarSettings.swift",
                     "Sources/RyzenStatus/UI/Settings/AmdOverclockingSettingsView.swift",
                     "Sources/RyzenStatus/UI/Settings/SensorsView.swift"] {
            suite.expect(!source(path, suite).contains("@AppStorage(\""), "\(path) keys come from DefaultsKey")
        }
        let kill = source("Sources/RyzenStatus/Services/KillProcess/KillProcessService.swift", suite)
        let usage = source("Sources/RyzenStatus/Services/SystemMonitor/ProcessUsageService.swift", suite)
        suite.expect(kill.contains("ProcessTable.parse(") && usage.contains("ProcessTable.parse("),
                     "both process lists read the one shared ps parser")
        let page = source("Sources/RyzenStatus/UI/KillProcess/KillProcessView.swift", suite)
        suite.expect(page.contains("strings.killFailedTitle") && page.contains("strings.killFailedMessage")
                     && page.components(separatedBy: "{ killRefused = true }").count == 4,
                     "every kill of the page says so when macOS refuses it")
        suite.expect(page.contains("DefaultsKey.killProcessCommandBarEnabled") && page.contains("isOn: $inCommandBar"),
                     "the command bar's process rows have their switch on the page")
    }
}
