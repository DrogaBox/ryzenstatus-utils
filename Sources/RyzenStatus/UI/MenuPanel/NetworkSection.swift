// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import SwiftUI

/// The "Network" card: live download/upload speed, a history graph and the
/// totals moved this session.
struct NetworkSection: View {
    @ObservedObject private var l10n = L10n.shared
    @ObservedObject private var monitor = PanelMonitorFeed.shared
    @ObservedObject private var speed = SpeedTest.shared
    @StateObject private var addresses = NetworkAddressService()
    @ObservedObject private var awdl = AwdlActivityService.shared
    @Environment(\.colorScheme) private var colorScheme
    var collapsible = true
    @AppStorage(DefaultsKey.monitorGraphNetwork) private var showGraph = true
    @AppStorage(DefaultsKey.monitorNetSpeed) private var netSpeed = true
    @AppStorage(DefaultsKey.monitorNetApps) private var netApps = true
    @AppStorage(DefaultsKey.monitorNetTotals) private var netTotals = true
    @AppStorage(DefaultsKey.monitorNetTest) private var netTest = true
    @AppStorage(DefaultsKey.monitorNetAddresses) private var netAddresses = true
    @AppStorage(DefaultsKey.monitorNetLatency) private var netLatency = true
    @AppStorage(DefaultsKey.monitorNetAwdl) private var netAwdl = true
    @AppStorage(DefaultsKey.panelNetworkOrder) private var networkOrderRaw = ""
    @State private var draggingBlock: Block?
    @State private var appRows: [ProcessUsage] = []
    @State private var appRowsLoading = false
    @State private var lastAppRefresh = Date.distantPast
    @State private var appRefreshSerial = 0
    @State private var networkMonitoringActive = false
    @State private var awdlWatching = false
    private let appLimit = 6

    var body: some View {
        PanelSection(.network, title: l10n.s.networkSection, collapsible: collapsible,
                     supportsEditing: true,
                     resetAction: resetPanelDefaults) { editing in
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(blocks(editing: editing).enumerated()), id: \.element) { index, block in
                    if index > 0 { Divider() }
                    PanelReorderableItem(item: block,
                                         isEnabled: editing,
                                         order: blockOrderBinding,
                                         dragging: $draggingBlock) {
                        HStack(alignment: .top, spacing: 8) {
                            if editing {
                                PanelDragHandle()
                            }
                            blockContent(block, editing: editing)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
            .panelCard()
        }
        .onAppear {
            if netApps {
                startNetworkMonitoringIfNeeded()
            }
            refreshAppRows(force: true, delay: 0.2)
            updateAwdlWatching(onScreen: true)
        }
        .onReceive(monitor.resumedAfterPause) {
            appRows = []
            appRowsLoading = true
        }
        .onReceive(monitor.$snapshot) { _ in
            refreshAppRows(force: false, delay: 0.2)
        }
        .onChange(of: netApps) { _, visible in
            if visible {
                startNetworkMonitoringIfNeeded()
                refreshAppRows(force: true, delay: 0.2)
            } else {
                appRefreshSerial &+= 1
                appRows = []
                appRowsLoading = false
                stopNetworkMonitoringIfNeeded()
            }
        }
        .onChange(of: netAwdl) { _, _ in updateAwdlWatching(onScreen: true) }
        .onDisappear {
            appRefreshSerial &+= 1
            appRows = []
            appRowsLoading = false
            stopNetworkMonitoringIfNeeded()
            updateAwdlWatching(onScreen: false)
        }
    }

    private enum Block: String, PanelOrderItem { case speed, apps, totals, addresses, latency, awdl, test }

    private var visibleBlocks: [Block] {
        orderedBlocks.filter(isVisible)
    }

    /// The AWDL line exists only with a driver that reports AWDL; without
    /// one it is left out even while editing, so there is nothing to hide.
    private func blocks(editing: Bool) -> [Block] {
        (editing ? orderedBlocks : visibleBlocks).filter { $0 != .awdl || awdl.activity != nil }
    }

    /// Reads AWDL only while this card is on screen with its line shown;
    /// every start is balanced.
    private func updateAwdlWatching(onScreen: Bool) {
        let shouldWatch = onScreen && netAwdl
        guard shouldWatch != awdlWatching else { return }
        awdlWatching = shouldWatch
        if shouldWatch { awdl.start() } else { awdl.stop() }
    }

    private var orderedBlocks: [Block] {
        _ = networkOrderRaw
        return PanelLayout.itemOrder(Block.self, key: DefaultsKey.panelNetworkOrder)
    }

    private var blockOrderBinding: Binding<[Block]> {
        Binding {
            orderedBlocks
        } set: { newValue in
            PanelLayout.setItemOrder(newValue, key: DefaultsKey.panelNetworkOrder)
        }
    }

    private func isVisible(_ block: Block) -> Bool {
        switch block {
        case .speed: return netSpeed
        case .apps: return netApps
        case .totals: return netTotals
        case .addresses: return netAddresses
        case .latency: return netLatency
        case .awdl: return netAwdl
        case .test: return netTest
        }
    }

    private func resetPanelDefaults() {
        PanelLayout.resetItemOrder(key: DefaultsKey.panelNetworkOrder)
        networkOrderRaw = ""
        netSpeed = true
        netApps = true
        netTotals = true
        netAddresses = true
        netLatency = true
        netAwdl = true
        netTest = true
    }

    @ViewBuilder
    private func blockContent(_ block: Block, editing: Bool) -> some View {
        switch block {
        case .speed: speedBlock(editing: editing)
        case .apps: appUsageBlock(editing: editing)
        case .totals: totalsRow(editing: editing)
        case .addresses: NetworkAddressBlock(service: addresses, isVisible: $netAddresses, editing: editing)
        case .latency: NetworkLatencyBlock(isVisible: $netLatency, editing: editing)
        case .awdl: NetworkAwdlBlock(service: awdl, isVisible: $netAwdl, editing: editing)
        case .test: speedTestRow(editing: editing)
        }
    }

    @ViewBuilder
    private func appUsageBlock(editing: Bool) -> some View {
        if !netApps {
            PanelHiddenItemRow(title: l10n.s.networkApps,
                               systemImage: "list.bullet.rectangle",
                               isVisible: $netApps)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(l10n.s.networkApps)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.tertiary)
                    Spacer(minLength: 0)
                    if editing {
                        PanelInlineHideButton(isVisible: $netApps)
                    }
                }
                if appRows.isEmpty {
                    Text(appRowsLoading ? l10n.s.breakdownMeasuring : l10n.s.networkAppsIdle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                } else {
                    ForEach(appRows) { row in
                        ProcessUsageRow(row: row,
                                        value: networkValue(row),
                                        iconSize: 14)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func speedBlock(editing: Bool) -> some View {
        if !netSpeed {
            PanelHiddenItemRow(title: l10n.s.monitorItemNetSpeed,
                               systemImage: "arrow.down",
                               isVisible: $netSpeed)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                if editing {
                    HStack {
                        Spacer(minLength: 0)
                        PanelInlineHideButton(isVisible: $netSpeed)
                    }
                }
                // The arrows take the graph's colors, so they double as its legend.
                GraphThemeReader { colors in
                    HStack(spacing: 10) {
                        rateColumn(icon: "arrow.down",
                                   label: l10n.s.networkDownload,
                                   value: monitor.snapshot.netDownBytesPerSec,
                                   color: colors.primary)
                        Divider().frame(height: 28)
                        rateColumn(icon: "arrow.up",
                                   label: l10n.s.networkUpload,
                                   value: monitor.snapshot.netUpBytesPerSec,
                                   color: colors.secondary)
                    }
                }
                if showGraph, monitor.snapshot.netDownHistory.count >= 2 {
                    graph
                }
                if showGraph {
                    PanelLongHistory(collapsible: true,
                                     series: { range, end in
                                         .dual(upper: LongHistoryStore.shared.averages(.networkUp, range: range, end: end),
                                               lower: LongHistoryStore.shared.averages(.networkDown, range: range, end: end))
                                     },
                                     format: { upper, lower in
                                         "↑ \(Self.historyRate(upper)) ↓ \(Self.historyRate(lower ?? .nan))"
                                     })
                }
            }
        }
    }

    private func rateColumn(icon: String, label: String, value: Double?, color: Color) -> some View {
        HStack(spacing: 7) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(color)
            VStack(alignment: .leading, spacing: 1) {
                Text(value.map { MetricFormat.networkRate($0) } ?? l10n.s.networkMeasuring)
                    .font(.system(size: 13.5, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                Text(label)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// A long-history column's rate, or a dash for a gap.
    static func historyRate(_ bytesPerSecond: Double) -> String {
        bytesPerSecond.isFinite ? MetricFormat.bytesPerSec(bytesPerSecond) : "—"
    }

    /// Upload above, download below, each against its own busiest visible
    /// sample: a slow upload stays readable next to a fast download.
    private var graph: some View {
        DualColumnHistoryGraph(upper: monitor.snapshot.netUpHistory,
                               lower: monitor.snapshot.netDownHistory)
            .frame(height: 30)
    }

    @ViewBuilder
    private func totalsRow(editing: Bool) -> some View {
        if !netTotals {
            PanelHiddenItemRow(title: l10n.s.monitorItemNetTotals,
                               systemImage: "sum",
                               isVisible: $netTotals)
        } else {
            HStack(spacing: 6) {
                Text(l10n.s.networkThisSession)
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                Spacer()
                if let down = monitor.snapshot.netTotalDown, let up = monitor.snapshot.netTotalUp {
                    Text("↓\(MetricFormat.bytes(down))  ↑\(MetricFormat.bytes(up))")
                        .font(.system(size: 10.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                if editing {
                    PanelInlineHideButton(isVisible: $netTotals)
                }
            }
        }
    }

    /// On-demand internet speed test (latency, download, upload).
    @ViewBuilder
    private func speedTestRow(editing: Bool) -> some View {
        if !netTest {
            PanelHiddenItemRow(title: l10n.s.monitorItemNetTest,
                               systemImage: "gauge.with.dots.needle.67percent",
                               isVisible: $netTest)
        } else {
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
                            .contentTransition(.numericText())
                    }
                    if editing {
                        PanelInlineHideButton(isVisible: $netTest)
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
        }
    }

    private func mbps(_ value: Double) -> String {
        value >= 100 ? String(format: "%.0f", value) : String(format: "%.1f", value)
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

    private func refreshAppRows(force: Bool, delay: TimeInterval = 0) {
        guard netApps else { return }
        if force {
            if let cached = ProcessUsageService.shared.cachedTop(.network, limit: appLimit) {
                appRows = cached
                appRowsLoading = false
            } else {
                appRows = []
                appRowsLoading = true
            }
        }
        guard force || Date().timeIntervalSince(lastAppRefresh) > 2 else { return }
        lastAppRefresh = Date()

        appRefreshSerial &+= 1
        let serial = appRefreshSerial
        let run = {
            guard self.appRefreshSerial == serial, self.netApps else { return }
            self.appRowsLoading = self.appRows.isEmpty
            DispatchQueue.global(qos: .utility).async {
                let rows = ProcessUsageService.shared.top(.network, limit: appLimit)
                let isWarmingUp = ProcessUsageService.shared.networkMonitoringIsWarmingUp
                DispatchQueue.main.async {
                    guard self.appRefreshSerial == serial, self.netApps else { return }
                    self.appRowsLoading = rows.isEmpty && isWarmingUp
                    if !rows.isEmpty || self.appRows.isEmpty {
                        self.appRows = rows
                    }
                    if rows.isEmpty && isWarmingUp {
                        self.refreshAppRows(force: true, delay: 1.0)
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

    private func networkValue(_ row: ProcessUsage) -> String {
        let down = row.networkDownBytesPerSec ?? 0
        let up = row.networkUpBytesPerSec ?? 0
        return "↓\(MetricFormat.networkRateCompact(down)) ↑\(MetricFormat.networkRateCompact(up))"
    }
}

/// The address block. The local addresses never leave the machine; the
/// public one is asked of Cloudflare only after the user turns it on.
private struct NetworkAddressBlock: View {
    @ObservedObject var service: NetworkAddressService
    @Binding var isVisible: Bool
    var editing: Bool
    @ObservedObject private var l10n = L10n.shared
    @ObservedObject private var publicIP = PublicIPService.shared
    @AppStorage(DefaultsKey.networkPublicIPEnabled) private var publicIPEnabled = false

    var body: some View {
        if !isVisible {
            PanelHiddenItemRow(title: l10n.s.networkIPAddresses,
                               systemImage: "network", isVisible: $isVisible)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                localRow
                publicRow
            }
        }
    }

    private var publicRow: some View {
        HStack(spacing: 6) {
            Text(l10n.s.networkPublicIP)
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
            Spacer()
            if publicIPEnabled {
                Text(publicIP.address ?? (publicIP.failed ? l10n.s.monitorUnavailable : "…"))
                    .font(.system(size: 10.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Button {
                    publicIPEnabled = false
                } label: {
                    Image(systemName: "eye.slash")
                        .font(.system(size: 9))
                }
                .buttonStyle(.borderless)
                .help(l10n.s.networkPublicIPHide)
            } else {
                Button(l10n.s.networkPublicIPShow) {
                    publicIPEnabled = true
                }
                .buttonStyle(.link)
                .font(.system(size: 10.5))
            }
        }
        .onAppear { if publicIPEnabled { publicIP.refresh() } }
        .onReceive(PanelMonitorFeed.shared.$snapshot) { _ in
            if publicIPEnabled { publicIP.refresh() }
        }
        .onChange(of: publicIPEnabled) { _, enabled in
            if enabled { publicIP.refresh(force: true) } else { publicIP.clear() }
        }
    }

    private var localRow: some View {
        Group {
            HStack(alignment: .top, spacing: 6) {
                Text(l10n.s.networkLocalIP)
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                Spacer()
                // Nothing connected: the value is left out, like the totals block.
                if !service.localAddresses.isEmpty {
                    Text(service.localAddresses.joined(separator: "\n"))
                        .font(.system(size: 10.5, weight: .medium))
                        .monospacedDigit()
                        .multilineTextAlignment(.trailing)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                if editing { PanelInlineHideButton(isVisible: $isVisible) }
            }
            // The interfaces are read only while this line is on screen: a
            // hidden block or a collapsed card costs nothing per snapshot.
            .onAppear { service.refreshLocalAddresses() }
            .onReceive(PanelMonitorFeed.shared.$snapshot) { _ in service.refreshLocalAddresses() }
            .onDisappear { service.cancel() }
        }
    }
}

/// Round-trip time to 1.1.1.1, pinged only after the user starts it and only
/// while this block is on screen.
private struct NetworkLatencyBlock: View {
    @Binding var isVisible: Bool
    var editing: Bool
    @ObservedObject private var l10n = L10n.shared
    @ObservedObject private var ping = PingService.shared
    @AppStorage(DefaultsKey.networkPingEnabled) private var enabled = false
    @State private var watching = false
    @State private var onScreen = false
    @State private var windowVisible = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if !isVisible {
            PanelHiddenItemRow(title: l10n.s.networkLatency, systemImage: "timer", isVisible: $isVisible)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(l10n.s.networkLatency)
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                    Spacer()
                    if enabled {
                        Text(valueText)
                            .font(.system(size: 10.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(ping.lastLost ? PanelMetricColor.red(for: colorScheme) : .secondary)
                        Button {
                            enabled = false
                        } label: {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 8))
                        }
                        .buttonStyle(.borderless)
                        .help(l10n.s.networkLatencyStop)
                    } else {
                        Button(l10n.s.networkLatencyStart) {
                            enabled = true
                        }
                        .buttonStyle(.link)
                        .font(.system(size: 10.5))
                    }
                    if editing { PanelInlineHideButton(isVisible: $isVisible) }
                }
                if enabled, ping.history.count >= 2 {
                    let finite = ping.history.filter(\.isFinite)
                    let ceiling = ColumnGraphGeometry.roundedCeiling(peak: finite.max() ?? 0, step: 50, minimum: 100)
                    ColumnHistoryGraph(layers: [ColumnGraphGeometry.fractions(ping.history, ceiling: ceiling)],
                                       inks: [.primary])
                        .frame(height: 18)
                }
            }
            .background(WindowVisibilityReader { windowVisible = $0 })
            .onAppear {
                onScreen = true
                updateWatching()
            }
            .onDisappear {
                onScreen = false
                updateWatching()
            }
            .onChange(of: windowVisible) { _, _ in updateWatching() }
            .onChange(of: enabled) { _, _ in updateWatching() }
        }
    }

    private var valueText: String {
        if let latest = ping.latest { return String(format: "%.0f ms", latest) }
        return ping.lastLost ? l10n.s.networkLatencyLost : "…"
    }

    /// Pings only while started and on screen; every start is balanced.
    private func updateWatching() {
        let shouldWatch = enabled && onScreen && windowVisible
        guard shouldWatch != watching else { return }
        watching = shouldWatch
        if shouldWatch { ping.beginWatching() } else { ping.endWatching() }
    }
}

/// AWDL (AirDrop, Sidecar, Continuity) as the Wi-Fi driver reports it: the
/// peers exchanging data in the last few seconds and the data channel.
/// Shown only while the driver publishes those numbers.
private struct NetworkAwdlBlock: View {
    @ObservedObject var service: AwdlActivityService
    @Binding var isVisible: Bool
    var editing: Bool
    @ObservedObject private var l10n = L10n.shared
    @Environment(\.colorScheme) private var colorScheme

    private static let symbol = "dot.radiowaves.left.and.right"

    var body: some View {
        let strings = FeatureStrings.awdl(l10n.language)
        if !isVisible {
            PanelHiddenItemRow(title: strings.rowTitle, systemImage: Self.symbol, isVisible: $isVisible)
        } else if let activity = service.activity {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: Self.symbol)
                        .font(.system(size: 9))
                        .foregroundStyle(activity.isActive
                                         ? AnyShapeStyle(PanelMetricColor.green(for: colorScheme))
                                         : AnyShapeStyle(.tertiary))
                    Text(strings.rowTitle)
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                    Spacer()
                    Text(activity.summary(strings))
                        .font(.system(size: 10.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(activity.isActive ? .primary : .secondary)
                    if editing { PanelInlineHideButton(isVisible: $isVisible) }
                }
                if let led = activity.led {
                    HStack(spacing: 6) {
                        Text(strings.led)
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                        Spacer()
                        Text(led.label(strings))
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .accessibilityElement(children: .combine)
        }
    }
}
