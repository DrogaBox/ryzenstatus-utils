// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import SwiftUI

enum MetricDetailKind: String, Equatable, Identifiable {
    case cpu, gpu, memory, network, disk, battery, power, connectedDevices

    var id: String { rawValue }

    var panelSection: PanelSectionID {
        switch self {
        case .cpu, .gpu, .memory, .battery, .connectedDevices:
            return .system
        case .network:
            return .network
        case .disk:
            return .disk
        case .power:
            return .power
        }
    }

    var symbolName: String {
        switch self {
        case .cpu: return "cpu"
        case .gpu: return "rectangle.connected.to.line.below"
        case .memory: return "memorychip"
        case .network: return "network"
        case .disk: return "internaldrive"
        case .battery: return "battery.100"
        case .power: return "powerplug.fill"
        case .connectedDevices: return "cable.connector"
        }
    }

    var monitorNeeds: SystemMonitorPanelNeeds {
        switch self {
        case .cpu:
            return SystemMonitorPanelNeeds(cpu: true, cpuTemperature: true)
        case .gpu:
            return SystemMonitorPanelNeeds(gpu: true, gpuTemperature: true)
        case .memory:
            return SystemMonitorPanelNeeds(memory: true)
        case .network:
            return SystemMonitorPanelNeeds(network: true)
        case .disk:
            return SystemMonitorPanelNeeds(disk: true)
        case .battery:
            return SystemMonitorPanelNeeds(power: true,
                                           battery: true,
                                           peripheralBattery: true,
                                           batteryTemperature: true)
        case .power:
            return SystemMonitorPanelNeeds(power: true)
        case .connectedDevices:
            // The list has its own event-driven owner; the AMD monitor
            // samples nothing extra for it.
            return SystemMonitorPanelNeeds()
        }
    }

    func title(_ s: Strings) -> String {
        switch self {
        case .cpu: return s.cpuLabel
        case .gpu: return s.gpuLabel
        case .memory: return s.memorySection
        case .network: return s.networkSection
        case .disk: return s.diskSection
        case .battery: return s.batteryLabel
        case .power: return s.powerSection
        case .connectedDevices: return FeatureStrings.connectedDevices(L10n.shared.language).title
        }
    }

    /// The long-history readings the detail graph can show over hours and
    /// days: the main one, and a second drawn small beneath it. Nil for kinds
    /// the store does not keep.
    var longHistory: (main: LongHistoryMetric, extra: LongHistoryMetric?)? {
        switch self {
        case .cpu: return (.cpu, .cpuTemperature)
        case .gpu: return (.gpu, .gpuTemperature)
        case .memory: return (.memory, nil)
        case .network: return (.networkUp, nil)
        case .disk: return (.diskWrite, nil)
        case .power: return (.systemPower, nil)
        case .battery, .connectedDevices: return nil
        }
    }

    var processKind: BreakdownKind? {
        switch self {
        case .cpu: return .cpu
        case .gpu: return .gpu
        case .memory: return .memory
        case .power: return .energy
        case .network: return .network
        case .disk, .battery, .connectedDevices: return nil
        }
    }
}

extension MenuBarMetric {
    var detailKind: MetricDetailKind {
        switch self {
        case .cpu, .cpuTemperature, .cpuPower, .cpuFrequency, .cpuTempPower:
            return .cpu
        case .gpu, .gpuTemperature, .gpuPower, .gpuTempPower:
            return .gpu
        case .memory:
            return .memory
        case .network:
            return .network
        case .diskUsage, .diskActivity:
            return .disk
        case .battery, .batteryTemperature, .peripheralBattery:
            return .battery
        case .batteryTime, .power:
            return .power
        case .connectedDevices:
            return .connectedDevices
        }
    }
}

struct MetricDetailView: View {
    @ObservedObject private var l10n = L10n.shared
    @ObservedObject private var monitor = PanelMonitorFeed.shared
    @ObservedObject private var speed = SpeedTest.shared
    @ObservedObject private var connectedDevices = ConnectedDevicesMonitor.shared
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(DefaultsKey.temperatureUnit) private var temperatureUnit = TemperatureUnit.celsius.rawValue
    @AppStorage(DefaultsKey.metricDetailHistoryRange) private var historyRangeRaw = 0
    let kind: MetricDetailKind
    @State private var processRows: [ProcessUsage] = []
    @State private var processRowsLoading = false
    @State private var lastProcessRefresh = Date.distantPast
    @State private var refreshSerial = 0
    @State private var networkMonitoringActive = false
    @State private var connectedDevicesWatching = false
    @State private var appeared = false
    @State private var windowVisible = false
    private let processLimit = 15

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            summaryCard
            detailCard
            if kind == .network {
                speedTestCard
            }
            if kind.processKind != nil {
                processCard
            }
        }
        .background(WindowVisibilityReader { windowVisible = $0 })
        .onAppear {
            appeared = true
            syncLiveState(forceRefresh: true)
        }
        .onChange(of: kind) { _, _ in
            syncLiveState(forceRefresh: true)
        }
        .onChange(of: windowVisible) { _, _ in
            syncLiveState(forceRefresh: true)
        }
        .onReceive(monitor.$snapshot) { _ in
            guard appeared, windowVisible else { return }
            refreshProcessRows(force: false, delay: 0.85)
        }
        .onDisappear {
            appeared = false
            syncLiveState(forceRefresh: false)
        }
    }

    private func syncLiveState(forceRefresh: Bool) {
        let onScreen = appeared && windowVisible
        if onScreen && kind == .network {
            startNetworkMonitoringIfNeeded()
        } else {
            stopNetworkMonitoringIfNeeded()
        }
        let shouldWatchDevices = onScreen && kind == .connectedDevices
        if shouldWatchDevices != connectedDevicesWatching {
            connectedDevicesWatching = shouldWatchDevices
            if shouldWatchDevices {
                connectedDevices.beginWatching()
            } else {
                connectedDevices.endWatching()
            }
        }
        if onScreen {
            if forceRefresh {
                refreshProcessRows(force: true, delay: 0.2)
            }
        } else {
            refreshSerial &+= 1
            processRows = []
            processRowsLoading = false
        }
    }

    private var summaryCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: kind.symbolName)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(summaryColor)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(primaryValue)
                        .font(.system(size: 28, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                    Text(secondaryValue)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
                if kind.longHistory != nil {
                    historyRangeMenu
                }
            }
            if let range = historyRange {
                longHistoryGraph(range)
            } else {
                graph
            }
        }
        .panelCard()
    }

    /// The long range picked in the menu, or nil for the live graph.
    private var historyRange: LongHistoryRange? {
        kind.longHistory == nil ? nil : LongHistoryRange(rawValue: historyRangeRaw)
    }

    private var historyRangeMenu: some View {
        Menu {
            Button(l10n.s.historyLive) { historyRangeRaw = 0 }
            Divider()
            ForEach(LongHistoryRange.allCases) { range in
                Button(range.label(l10n.language)) { historyRangeRaw = range.rawValue }
            }
        } label: {
            Text(historyRange?.label(l10n.language) ?? l10n.s.historyLive)
                .font(.system(size: 10, weight: .medium))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    /// The same readings averaged over `range`, from the long-history store.
    @ViewBuilder
    private func longHistoryGraph(_ range: LongHistoryRange) -> some View {
        let store = LongHistoryStore.shared
        let end = Date()
        let now = end.timeIntervalSince1970
        switch kind {
        case .network:
            LongHistoryGraph(series: .dual(upper: store.averages(.networkUp, range: range, end: now),
                                           lower: store.averages(.networkDown, range: range, end: now)),
                             range: range, end: end, language: l10n.language,
                             format: { up, down in "↑ \(trafficText(up)) ↓ \(trafficText(down ?? .nan))" })
                .frame(height: 38)
        case .disk:
            LongHistoryGraph(series: .dual(upper: store.averages(.diskWrite, range: range, end: now),
                                           lower: store.averages(.diskRead, range: range, end: now)),
                             range: range, end: end, language: l10n.language,
                             format: { write, read in "↑ \(trafficText(write)) ↓ \(trafficText(read ?? .nan))" })
                .frame(height: 38)
        case .power:
            let watts = store.averages(.systemPower, range: range, end: now)
            let ceiling = ColumnGraphGeometry.roundedCeiling(peak: watts.filter(\.isFinite).max() ?? 0,
                                                             step: 10, minimum: 10)
            LongHistoryGraph(series: .single(watts, ceiling: ceiling),
                             range: range, end: end, language: l10n.language,
                             format: { value, _ in value.isFinite ? MetricFormat.fixed(value, decimals: 1, unit: "W") : "—" })
                .frame(height: 38)
        case .cpu, .gpu, .memory:
            if let metrics = kind.longHistory {
                LongHistoryGraph(series: .single(store.averages(metrics.main, range: range, end: now), ceiling: 1),
                                 range: range, end: end, language: l10n.language,
                                 format: { value, _ in value.isFinite ? MetricFormat.percent(value) : "—" })
                    .frame(height: 38)
                if let extra = metrics.extra {
                    LongHistoryGraph(series: .single(store.averages(extra, range: range, end: now), ceiling: 100),
                                     range: range, end: end, language: l10n.language,
                                     format: { value, _ in value.isFinite ? formatTemperature(value) : "—" })
                        .frame(height: 16)
                }
                // The AMD kext's average clock and package power, kept only
                // with the kext; each strip appears once the range holds any.
                if kind == .cpu {
                    let clock = store.averages(.cpuClock, range: range, end: now)
                    if clock.contains(where: \.isFinite) {
                        // Stored in MHz; scaled like the live clock graph.
                        let ceiling = ColumnGraphGeometry.roundedCeiling(
                            peak: (clock.filter(\.isFinite).max() ?? 0) / 1000, step: 1, minimum: 5) * 1000
                        LongHistoryGraph(series: .single(clock, ceiling: ceiling),
                                         range: range, end: end, language: l10n.language,
                                         format: { value, _ in value.isFinite ? MetricFormat.fixed(value / 1000, decimals: 2, unit: "GHz") : "—" })
                            .frame(height: 16)
                    }
                    let power = store.averages(.cpuPower, range: range, end: now)
                    if power.contains(where: \.isFinite) {
                        let ceiling = ColumnGraphGeometry.roundedCeiling(peak: power.filter(\.isFinite).max() ?? 0,
                                                                         step: 10, minimum: 10)
                        LongHistoryGraph(series: .single(power, ceiling: ceiling),
                                         range: range, end: end, language: l10n.language,
                                         format: { value, _ in value.isFinite ? MetricFormat.fixed(value, decimals: 1, unit: "W") : "—" })
                            .frame(height: 16)
                    }
                }
                // GPUSensors.kext's VRAM temperature, kept only on Macs with
                // the kext; the strip appears once the range holds any.
                if kind == .gpu {
                    let vram = store.averages(.gpuMemoryTemperature, range: range, end: now)
                    if vram.contains(where: \.isFinite) {
                        LongHistoryGraph(series: .single(vram, ceiling: 100),
                                         range: range, end: end, language: l10n.language,
                                         format: { value, _ in value.isFinite ? "VRAM " + formatTemperature(value) : "—" })
                            .frame(height: 16)
                    }
                }
            }
        case .battery, .connectedDevices:
            EmptyView()
        }
    }

    private func trafficText(_ bytesPerSecond: Double) -> String {
        bytesPerSecond.isFinite ? MetricFormat.bytesPerSec(bytesPerSecond) : "—"
    }

    @ViewBuilder
    private var graph: some View {
        switch kind {
        case .cpu:
            // System time shows in the second color behind user time.
            let total = monitor.snapshot.cpuHistory
            if total.count >= 2 {
                ColumnHistoryGraph(layers: [total, MenuBarGraphGeometry.userShares(total: total,
                                                                                   system: monitor.snapshot.cpuSystemHistory)],
                                   inks: [.secondary, .primary])
                    .frame(height: 38)
            }
            frequencyGraph
        case .gpu:
            historyGraph(monitor.snapshot.gpuHistory)
        case .memory:
            // App memory in the main color, the rest of used memory above it.
            let used = monitor.snapshot.memoryHistory
            if used.count >= 2 {
                ColumnHistoryGraph(layers: [used, monitor.snapshot.memoryAppHistory], inks: [.secondary, .primary])
                    .frame(height: 38)
            }
        case .network:
            networkGraph
        case .disk:
            diskGraph
        case .battery:
            historyGraph(monitor.snapshot.batteryHistory)
        case .power:
            let history = monitor.snapshot.systemPowerHistory
            let ceiling = ColumnGraphGeometry.roundedCeiling(peak: history.filter(\.isFinite).max() ?? 0,
                                                             step: 10, minimum: 10)
            historyGraph(ColumnGraphGeometry.fractions(history, ceiling: ceiling))
        case .connectedDevices:
            EmptyView()
        }
    }

    /// A history already in fractions of its full scale (0...1).
    @ViewBuilder
    private func historyGraph(_ fractions: [Double]) -> some View {
        if fractions.count >= 2 {
            ColumnHistoryGraph(layers: [fractions], inks: [.primary])
                .frame(height: 38)
        }
    }

    /// Average CPU clock under the load graph, on its own scale: the busiest sample,
    /// rounded up to the next GHz and never below 5 GHz.
    @ViewBuilder
    private var frequencyGraph: some View {
        let history = monitor.snapshot.cpuFreqHistory
        if history.count >= 2 {
            let ceiling = ColumnGraphGeometry.roundedCeiling(peak: history.filter(\.isFinite).max() ?? 0,
                                                             step: 1, minimum: 5)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(l10n.s.amdAvgFrequency)
                    Spacer(minLength: 4)
                    if let latest = history.last, latest.isFinite, latest > 0 {
                        Text(String(format: "%.2f GHz", latest)).monospacedDigit()
                    }
                }
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(.secondary)
                ColumnHistoryGraph(layers: [ColumnGraphGeometry.fractions(history, ceiling: ceiling)],
                                   inks: [.tertiary])
                    .frame(height: 16)
            }
        }
    }

    /// Upload above, download below, each against its own busiest visible sample.
    @ViewBuilder
    private var networkGraph: some View {
        let down = monitor.snapshot.netDownHistory
        let up = monitor.snapshot.netUpHistory
        if down.count >= 2 || up.count >= 2 {
            DualColumnHistoryGraph(upper: up, lower: down)
                .frame(height: 38)
        }
    }

    /// Writes above, reads below, laid out like the network graph.
    @ViewBuilder
    private var diskGraph: some View {
        let read = monitor.snapshot.diskReadHistory
        let write = monitor.snapshot.diskWriteHistory
        if read.count >= 2 || write.count >= 2 {
            DualColumnHistoryGraph(upper: write, lower: read)
                .frame(height: 38)
        }
    }

    private var detailCard: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(detailRows) { row in
                detailRow(row)
            }
        }
        .panelCard()
    }

    private var speedTestCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if speed.isRunning {
                    ProgressView().controlSize(.small)
                    Text(l10n.s.speedTestTesting)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                } else {
                    Button {
                        speed.start()
                    } label: {
                        Label(speed.downloadMbps == nil ? l10n.s.speedTestRun : l10n.s.speedTestAgain,
                              systemImage: "gauge.with.dots.needle.67percent")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                Spacer()
                if let down = speed.downloadMbps, let up = speed.uploadMbps {
                    Text("↓\(mbps(down)) ↑\(mbps(up)) Mbps")
                        .font(.system(size: 11, weight: .semibold))
                        .monospacedDigit()
                }
            }
            if case .failed = speed.phase {
                Text(l10n.s.speedTestFailed)
                    .font(.system(size: 10))
                    .foregroundStyle(PanelMetricColor.orange(for: colorScheme))
            } else if let latency = speed.latencyMs {
                Text("\(l10n.s.speedTestLatency): \(Int(latency.rounded())) ms")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }
        }
        .panelCard()
    }

    private var processCard: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text(processTitle)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.tertiary)
                Spacer(minLength: 0)
            }
            if processRows.isEmpty {
                Text(processRowsLoading ? l10n.s.breakdownMeasuring : emptyProcessText)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
            } else {
                ForEach(processRows) { row in
                    ProcessUsageRow(row: row, value: processValue(row))
                }
            }
        }
        .panelCard()
    }

    private var detailRows: [MetricDetailRow] {
        let snapshot = monitor.snapshot
        switch kind {
        case .cpu:
            return [
                row(l10n.s.usageSection, snapshot.cpuUsage.map(MetricFormat.percent) ?? l10n.s.networkMeasuring),
                row(l10n.s.temperatures, snapshot.cpuTemperature.map(formatTemperature) ?? l10n.s.monitorUnavailable),
                row(l10n.s.systemLoadAverage, l10n.s.monitorUnavailable,
                    loadPercents: SystemSection.loadAveragePercents()),
                row(l10n.s.systemUptime, SystemSection.uptimeString()),
            ]
        case .gpu:
            let sensors = snapshot.gpuSensors
            let sensorText = FeatureStrings.sensors(l10n.language)
            // With GPUSensors.kext this reading is known to be the hotspot,
            // unless the RyzenStatus kext reports the GPU and supplies it.
            let temperatureTitle = sensors?.hotspot != nil && snapshot.gpuDevices.isEmpty
                ? sensorText.gpuHotspot : l10n.s.temperatures
            var rows = [
                row(l10n.s.usageSection, snapshot.gpuUsage.map(MetricFormat.percent) ?? l10n.s.networkMeasuring),
                row(id: "gpuTemperature", temperatureTitle,
                    snapshot.gpuTemperature.map(formatTemperature) ?? l10n.s.monitorUnavailable),
            ]
            if let edge = sensors?.edge {
                rows.append(row(sensorText.gpuEdgeTemperature, formatTemperature(edge)))
            }
            if let memory = sensors?.memory {
                rows.append(row(sensorText.gpuMemory, formatTemperature(memory)))
            }
            if let gap = sensors?.hotspotEdgeGap(load: snapshot.gpuUsage) {
                rows.append(row(sensorText.gpuHotspotEdgeGap,
                                MetricFormat.temperatureDifference(gap, unit: displayTemperatureUnit)))
            }
            if let throttle = sensors?.throttle {
                // One reason fits beside the title; two or three wrap under it.
                rows.append(row(sensorText.gpuThrottling, throttle.text(sensorText),
                                wrapsValue: throttle.rawValue.nonzeroBitCount > 1))
            }
            // Shown only while the driver reports the card's fan turning.
            if let fan = snapshot.gpuFan, fan > 0 {
                rows.append(row(FeatureStrings.notchCapsuleCenter(l10n.language).fanSpeed, String(format: "%.0f RPM", fan)))
            }
            return rows
        case .memory:
            let used = snapshot.memoryUsed.map(formatMemory) ?? l10n.s.networkMeasuring
            let total = snapshot.memoryTotal.map(formatMemory) ?? "-"
            var rows = [
                row(l10n.s.memorySection, "\(used) / \(total)"),
                row(l10n.s.memoryPressure, pressureText(snapshot.memoryPressure), showsPressure: true),
            ]
            if let compressed = snapshot.memoryCompressed {
                rows.append(row(l10n.s.memoryCompressed, formatMemory(compressed)))
            }
            if let cached = snapshot.memoryCached {
                rows.append(row(l10n.s.memoryCachedFiles, formatMemory(cached)))
            }
            if let swapUsed = snapshot.memorySwapUsed {
                rows.append(row(l10n.s.memorySwapUsed, formatMemory(swapUsed)))
            }
            if let pageIns = snapshot.memoryPageIns, let pageOuts = snapshot.memoryPageOuts {
                rows.append(row(l10n.s.memoryPageIns, formatMemory(pageIns)))
                rows.append(row(l10n.s.memoryPageOuts, formatMemory(pageOuts)))
            }
            return rows

        case .network:
            return [
                row(l10n.s.networkDownload,
                    snapshot.netDownBytesPerSec.map(MetricFormat.bytesPerSec) ?? l10n.s.networkMeasuring),
                row(l10n.s.networkUpload,
                    snapshot.netUpBytesPerSec.map(MetricFormat.bytesPerSec) ?? l10n.s.networkMeasuring),
                row(l10n.s.networkThisSession, sessionNetworkText(snapshot)),
            ]
        case .disk:
            guard let disk = primaryDisk(from: snapshot.disk) else {
                return [row(l10n.s.diskSection, l10n.s.diskNoDisks)]
            }
            let activity = diskActivity(from: snapshot.disk)
            return [
                row(disk.name, "\(MetricFormat.percent(disk.usedFraction)) \(l10n.s.diskUsed)"),
                row(l10n.s.diskFree, MetricFormat.diskBytes(disk.freeBytes)),
                row(l10n.s.diskRead, activity.map { MetricFormat.bytesPerSec($0.read) } ?? l10n.s.networkMeasuring),
                row(l10n.s.diskWrite, activity.map { MetricFormat.bytesPerSec($0.write) } ?? l10n.s.networkMeasuring),
            ]
        case .battery:
            let power = snapshot.power
            var rows = [
                row(l10n.s.batteryCharge, power?.chargePercent.map { "\($0)%" } ?? l10n.s.networkMeasuring),
                row(l10n.s.powerBattery, batteryFlowText(power)),
                row(l10n.s.temperatures, snapshot.batteryTemperature.map(formatTemperature) ?? l10n.s.monitorUnavailable),
                row(l10n.s.powerHealth, power?.healthPercent.map { "\(Int($0.rounded()))%" } ?? "-"),
                row(l10n.s.powerCycles, power?.cycleCount.map(String.init) ?? "-"),
            ]
            if snapshot.peripheralBatteries.isEmpty {
                rows.append(row(l10n.s.monitorShowPeripheralBattery,
                                l10n.s.peripheralBatteryNoDevices,
                                wrapsValue: true))
            } else {
                for device in PeripheralBatterySupport.sorted(snapshot.peripheralBatteries).prefix(5) {
                    rows.append(row(device.name, "\(device.percent)%"))
                }
            }
            return rows
        case .power:
            let power = snapshot.power
            var rows = [
                row(l10n.s.powerSystem, power?.systemWatts.map(MetricFormat.watts) ?? l10n.s.networkMeasuring),
                row(l10n.s.powerAdapter, adapterText(power)),
                row(l10n.s.powerBattery, batteryFlowText(power)),
            ]
            if let power, power.hasBattery,
               !power.externalConnected, !power.isCharging {
                let strings = FeatureStrings.batteryTime(l10n.language)
                rows.append(row(strings.title,
                                power.timeRemainingSeconds.flatMap(BatteryTimeSupport.formatted)
                                    ?? strings.calculating))
            }
            return rows
        case .connectedDevices:
            let strings = FeatureStrings.connectedDevices(l10n.language)
            guard !connectedDevices.devices.isEmpty else {
                return [row(connectedDevices.hasLoadedOnce ? strings.noDevices : l10n.s.networkMeasuring, "")]
            }
            return connectedDevices.devices.map { device in
                row(id: device.id,
                    device.name.isEmpty ? strings.unnamedDevice : device.name,
                    device.vendorName ?? "")
            }
        }
    }

    private var primaryValue: String {
        let snapshot = monitor.snapshot
        switch kind {
        case .cpu:
            return snapshot.cpuUsage.map(MetricFormat.percent) ?? "-"
        case .gpu:
            return snapshot.gpuUsage.map(MetricFormat.percent) ?? "-"
        case .memory:
            guard let used = snapshot.memoryUsed, let total = snapshot.memoryTotal, total > 0 else { return "-" }
            return MetricFormat.percent(Double(used) / Double(total))
        case .network:
            return snapshot.netDownBytesPerSec.map { MetricFormat.networkRateCompact($0) } ?? "-"
        case .disk:
            return primaryDisk(from: snapshot.disk).map { MetricFormat.percent($0.usedFraction) } ?? "-"
        case .battery:
            return snapshot.power?.chargePercent.map { "\($0)%" } ?? "-"
        case .power:
            return snapshot.power?.systemWatts.map(MetricFormat.wattsCompact) ?? "-"
        case .connectedDevices:
            return connectedDevices.hasLoadedOnce ? "\(connectedDevices.count)" : "-"
        }
    }

    private var secondaryValue: String {
        let snapshot = monitor.snapshot
        switch kind {
        case .cpu:
            return snapshot.cpuTemperature.map(formatTemperature) ?? l10n.s.temperatures
        case .gpu:
            guard let celsius = snapshot.gpuDisplayCelsius else { return l10n.s.temperatures }
            let value = formatTemperature(celsius)
            return snapshot.gpuDisplayLabel == "GPU" ? value : "\(snapshot.gpuDisplayLabel) \(value)"
        case .memory:
            guard let used = snapshot.memoryUsed, let total = snapshot.memoryTotal else { return l10n.s.memoryPressure }
            return "\(formatMemory(used)) / \(formatMemory(total))"
        case .network:
            return "\(l10n.s.networkUpload) \(snapshot.netUpBytesPerSec.map { MetricFormat.networkRateCompact($0) } ?? "-")"
        case .disk:
            guard let disk = primaryDisk(from: snapshot.disk) else { return l10n.s.diskNoDisks }
            return "\(MetricFormat.diskBytes(disk.freeBytes)) \(l10n.s.diskFree)"
        case .battery:
            return (snapshot.power?.isCharging ?? false) ? l10n.s.powerCharging : l10n.s.powerOnBattery
        case .power:
            return powerSubtitle(snapshot.power)
        case .connectedDevices:
            return FeatureStrings.connectedDevices(l10n.language).formattedCount(connectedDevices.count)
        }
    }

    private var summaryColor: Color {
        switch kind {
        case .cpu, .network:
            return .accentColor
        case .gpu:
            return PanelMetricColor.cyan(for: colorScheme)
        case .memory:
            return PanelMetricColor.mint(for: colorScheme)
        case .disk:
            return PanelMetricColor.yellow(for: colorScheme)
        case .battery:
            return PanelMetricColor.green(for: colorScheme)
        case .power:
            return PanelMetricColor.orange(for: colorScheme)
        case .connectedDevices:
            return PanelMetricColor.cyan(for: colorScheme)
        }
    }

    private var emptyProcessText: String {
        switch kind {
        case .power: return l10n.s.energyAppsIdle
        case .network: return l10n.s.networkAppsIdle
        default: return l10n.s.breakdownMeasuring
        }
    }

    private var processTitle: String {
        switch kind {
        case .power: return l10n.s.energyAppsTitle
        case .network: return l10n.s.networkApps
        default: return l10n.s.usageSection
        }
    }

    @ViewBuilder
    private func detailRow(_ row: MetricDetailRow) -> some View {
        if row.wrapsValue {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.title)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                Text(row.value)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            HStack(spacing: 8) {
                Text(row.title)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 0)
                if row.showsPressure, case .memory = kind {
                    PressureIndicator(pressure: monitor.snapshot.memoryPressure)
                } else if let percents = row.loadPercents {
                    LoadAverageText(percents: percents)
                } else {
                    Text(row.value)
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
    }

    /// `id` defaults to the title; rows that can share a title, such as two
    /// identical USB devices, pass their own.
    private func row(id: String? = nil,
                     _ title: String,
                     _ value: String,
                     showsPressure: Bool = false,
                     wrapsValue: Bool = false,
                     loadPercents: [Int]? = nil) -> MetricDetailRow {
        MetricDetailRow(id: id ?? title,
                        title: title,
                        value: value,
                        showsPressure: showsPressure,
                        wrapsValue: wrapsValue,
                        loadPercents: loadPercents)
    }

    private func refreshProcessRows(force: Bool, delay: TimeInterval = 0) {
        guard let processKind = kind.processKind else { return }
        if force {
            if let cached = ProcessUsageService.shared.cachedTop(processKind, limit: processLimit) {
                processRows = cached
                processRowsLoading = false
            } else {
                processRows = []
                processRowsLoading = true
            }
        }
        guard force || Date().timeIntervalSince(lastProcessRefresh) > 4 else { return }

        refreshSerial &+= 1
        let serial = refreshSerial
        let run = {
            guard self.refreshSerial == serial,
                  self.kind.processKind == processKind else { return }
            self.lastProcessRefresh = Date()
            self.processRowsLoading = self.processRows.isEmpty
            DispatchQueue.global(qos: .utility).async {
                let rows = ProcessUsageService.shared.top(processKind, limit: processLimit)
                let isWarmingUp = processKind == .network && ProcessUsageService.shared.networkMonitoringIsWarmingUp
                DispatchQueue.main.async {
                    guard self.refreshSerial == serial,
                          self.kind.processKind == processKind else { return }
                    self.processRowsLoading = rows.isEmpty && isWarmingUp
                    if !rows.isEmpty || self.processRows.isEmpty {
                        self.processRows = rows
                    }
                    if rows.isEmpty && isWarmingUp {
                        self.refreshProcessRows(force: true, delay: 1.0)
                    }
                }
            }
        }
        if delay > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: run)
        } else {
            run()
        }
    }

    private func startNetworkMonitoringIfNeeded() {
        guard !networkMonitoringActive else { return }
        networkMonitoringActive = true
        ProcessUsageService.shared.startNetworkMonitoring()
    }

    private func stopNetworkMonitoringIfNeeded() {
        guard networkMonitoringActive else { return }
        networkMonitoringActive = false
        ProcessUsageService.shared.stopNetworkMonitoring()
    }

    private func processValue(_ row: ProcessUsage) -> String {
        switch kind {
        case .memory:
            return formatMemory(UInt64(row.value))
        case .network:
            let down = row.networkDownBytesPerSec ?? 0
            let up = row.networkUpBytesPerSec ?? 0
            return "↓\(MetricFormat.networkRateCompact(down)) ↑\(MetricFormat.networkRateCompact(up))"
        default:
            return String(format: "%.1f%%", row.value)
        }
    }

    private func primaryDisk(from reading: DiskReading?) -> DiskDeviceReading? {
        guard let devices = reading?.devices, !devices.isEmpty else { return nil }
        return devices.first(where: { $0.isInternal }) ?? devices.first
    }

    private func diskActivity(from reading: DiskReading?) -> (read: Double, write: Double)? {
        let devices = reading?.uniqueIODevices ?? []
        guard !devices.isEmpty else { return nil }
        let readValues = devices.compactMap(\.readBytesPerSec)
        let writeValues = devices.compactMap(\.writeBytesPerSec)
        guard !readValues.isEmpty || !writeValues.isEmpty else { return nil }
        return (readValues.reduce(0, +), writeValues.reduce(0, +))
    }

    private func formatTemperature(_ celsius: Double) -> String {
        MetricFormat.temperature(celsius, unit: displayTemperatureUnit)
    }

    private var displayTemperatureUnit: TemperatureUnit {
        TemperatureUnit(rawValue: temperatureUnit) ?? .celsius
    }

    private func formatMemory(_ bytes: UInt64) -> String {
        Self.memoryFormatter.string(fromByteCount: Int64(bytes))
    }

    private func pressureText(_ pressure: MemoryPressure) -> String {
        switch pressure {
        case .normal: return l10n.s.pressureNormal
        case .warning: return l10n.s.pressureWarning
        case .critical: return l10n.s.pressureCritical
        case .unknown: return "-"
        }
    }

    private func sessionNetworkText(_ snapshot: SystemSnapshot) -> String {
        guard let down = snapshot.netTotalDown, let up = snapshot.netTotalUp else { return "-" }
        return "↓\(MetricFormat.bytes(down))  ↑\(MetricFormat.bytes(up))"
    }

    private func adapterText(_ power: PowerReading?) -> String {
        guard let power else { return "-" }
        if power.externalConnected, let adapter = power.adapterWatts {
            return MetricFormat.watts(adapter)
        }
        if power.externalConnected { return l10n.s.powerPluggedIn }
        return "-"
    }

    private func batteryFlowText(_ power: PowerReading?) -> String {
        guard let flow = power?.batteryWatts else { return "-" }
        let label = flow >= 0 ? l10n.s.powerCharging : l10n.s.powerOnBattery
        return "\(MetricFormat.watts(abs(flow))) · \(label)"
    }

    private func powerSubtitle(_ power: PowerReading?) -> String {
        guard let power else { return l10n.s.powerUnavailable }
        if power.externalConnected { return l10n.s.powerPluggedIn }
        if power.hasBattery { return l10n.s.powerOnBattery }
        return l10n.s.powerUnavailable
    }

    private func mbps(_ value: Double) -> String {
        value >= 100 ? String(format: "%.0f", value) : String(format: "%.1f", value)
    }

    private static let memoryFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .memory
        return formatter
    }()
}

private struct MetricDetailRow: Identifiable {
    let id: String
    let title: String
    let value: String
    var showsPressure = false
    var wrapsValue = false
    /// The 1, 5 and 15 minute load averages, drawn each in its level's color
    /// in place of `value`, which stands in when they are unavailable.
    var loadPercents: [Int]?
}
