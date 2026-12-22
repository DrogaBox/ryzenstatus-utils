// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import SwiftUI

/// Which per-app breakdown is expanded in the System section.
enum BreakdownKind {
    case cpu, gpu, memory, energy, network
}

/// The "System" section of the panel: component temperatures, hardware usage
/// and memory pressure, only the readings that matter, presented cleanly.
/// Tapping CPU, GPU, Battery or Memory expands the top consumers of that resource.
struct SystemSection: View {
    @ObservedObject private var l10n = L10n.shared
    @ObservedObject private var monitor = PanelMonitorFeed.shared
    /// Live SMU PM-table decode for the per-core grid, the same model the AMD
    /// section and the dashboard read. The grid view itself keeps the model
    /// live while it shows an SMU mode (`beginLiveSync`), so the System tab
    /// updates without the AMD tab open.
    @ObservedObject private var amdControls = AmdPowerControlsModel.shared
    @Environment(\.colorScheme) private var colorScheme
    var collapsible = true
    /// Core-grid metric mode, persisted ("load" = classic fill).
    @AppStorage(DefaultsKey.panelCoreGridMetric) private var coreGridMetricRaw = "load"
    @State private var expandedKinds: Set<BreakdownKind> = []
    /// CPU or GPU opened from its card: the details unfold under the cards
    /// instead of under the usage rows, which may be hidden or elsewhere.
    @State private var expandedFromCards: Set<BreakdownKind> = []
    @State private var alertsExpanded = false
    @State private var breakdownRows: [BreakdownKind: [ProcessUsage]] = [:]
    @State private var breakdownLoading: [BreakdownKind: Bool] = [:]
    @State private var lastBreakdownRefresh = Date.distantPast
    private let breakdownLimit = 15
    @AppStorage(DefaultsKey.monitorGraphCPU) private var graphCPU = true
    @AppStorage(DefaultsKey.panelAccordionMode) private var accordionMode = false
    @AppStorage(DefaultsKey.processListRefreshInterval) private var processListRefreshInterval = 1.0
    @AppStorage(DefaultsKey.monitorGraphCPUMode) private var graphCPUMode = false
    @AppStorage(DefaultsKey.monitorGraphGPU) private var graphGPU = true
    @AppStorage(DefaultsKey.monitorGraphMemory) private var graphMemory = true
    @AppStorage(DefaultsKey.monitorGraphBattery) private var graphBattery = true
    @AppStorage(DefaultsKey.panelViewStyle) private var panelViewStyle = "cards"
    @AppStorage(DefaultsKey.panelWidgetShowCPU) private var widgetCPU = true
    @AppStorage(DefaultsKey.panelWidgetShowGPU) private var widgetGPU = true
    @AppStorage(DefaultsKey.panelWidgetShowMemory) private var widgetMemory = true
    @AppStorage(DefaultsKey.panelWidgetShowCores) private var widgetCores = true
    @AppStorage(DefaultsKey.temperatureUnit) private var temperatureUnit = TemperatureUnit.celsius.rawValue
    @AppStorage(DefaultsKey.menuBarCPU) private var menuBarCPU = true
    @AppStorage(DefaultsKey.menuBarGPU) private var menuBarGPU = true
    @AppStorage(DefaultsKey.menuBarMemory) private var menuBarMemory = true
    @AppStorage(DefaultsKey.menuBarCPUTemperature) private var menuBarCPUTemperature = false
    @AppStorage(DefaultsKey.menuBarCPUFrequency) private var menuBarCPUFrequency = false
    @AppStorage(DefaultsKey.menuBarGPUTemperature) private var menuBarGPUTemperature = false
    @AppStorage(DefaultsKey.menuBarBatteryTemperature) private var menuBarBatteryTemperature = false
    @AppStorage(DefaultsKey.menuBarNetwork) private var menuBarNetwork = true
    @AppStorage(DefaultsKey.menuBarBattery) private var menuBarBattery = false
    @AppStorage(DefaultsKey.menuBarBatteryTime) private var menuBarBatteryTime = false
    @AppStorage(DefaultsKey.menuBarPeripheralBattery) private var menuBarPeripheralBattery = false
    @AppStorage(DefaultsKey.menuBarPower) private var menuBarPower = false
    @AppStorage(DefaultsKey.menuBarSeparateMetrics) private var separateMenuBarMetrics = false
    @AppStorage(DefaultsKey.menuBarSeparateMetricsCaptionVisible) private var separateMenuBarMetricsCaptionVisible = true
    @AppStorage(DefaultsKey.monitorSysTemps) private var sysTemps = true
    @AppStorage(DefaultsKey.monitorSysCPU) private var sysCPU = true
    @AppStorage(DefaultsKey.monitorSysGPU) private var sysGPU = true
    @AppStorage(DefaultsKey.monitorSysBattery) private var sysBattery = true
    @AppStorage(DefaultsKey.monitorSysMemory) private var sysMemory = true
    @AppStorage(DefaultsKey.monitorSysAlerts) private var sysAlerts = true
    @AppStorage(DefaultsKey.monitorSysUptime) private var sysUptime = true
    @AppStorage(DefaultsKey.monitorSysConnectedDevices) private var sysConnectedDevices = true
    @AppStorage(DefaultsKey.panelSystemOrder) private var systemOrderRaw = ""
    @State private var draggingBlock: Block?

    var body: some View {
        PanelSection(.system, title: l10n.s.systemSection, collapsible: collapsible,
                     supportsEditing: true,
                     resetAction: resetPanelDefaults) { editing in
            VStack(alignment: .leading, spacing: 10) {
                let currentBlocks = blocks(editing: editing)
                if hasMenuBarMetric {
                    menuBarMetricModeControl(editing: editing)
                    if !currentBlocks.isEmpty && (editing || separateMenuBarMetricsCaptionVisible) {
                        Divider()
                    }
                }
                ForEach(Array(currentBlocks.enumerated()), id: \.element) { index, block in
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
        .onReceive(monitor.resumedAfterPause) {
            breakdownRows = [:]
            breakdownLoading = Dictionary(uniqueKeysWithValues: expandedKinds.map { ($0, true) })
        }
        .onReceive(monitor.$snapshot) { _ in
            guard !expandedKinds.isEmpty else { return }
            refreshBreakdown()
        }
        .onReceive(NotificationCenter.default.publisher(for: .processUsageDidUpdate)) { _ in
            guard !expandedKinds.isEmpty else { return }
            for kind in expandedKinds {
                updateBreakdown(for: kind)
            }
        }
    }

    @ViewBuilder
    private func menuBarMetricModeControl(editing: Bool) -> some View {
        if !separateMenuBarMetricsCaptionVisible {
            if editing {
                PanelHiddenItemRow(title: l10n.s.monitorSeparateMenuBarMetrics,
                                   systemImage: "switch.2",
                                   isVisible: $separateMenuBarMetricsCaptionVisible)
            }
        } else {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Toggle(l10n.s.monitorSeparateMenuBarMetrics, isOn: $separateMenuBarMetrics)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 11.5, weight: .medium))
                    Spacer(minLength: 0)
                    if editing {
                        PanelInlineHideButton(isVisible: $separateMenuBarMetricsCaptionVisible)
                    }
                }
                Text(l10n.s.monitorSeparateMenuBarMetricsCaption)
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var hasMenuBarMetric: Bool {
        menuBarCPU ||
        menuBarGPU ||
        menuBarMemory ||
        menuBarCPUTemperature ||
        menuBarCPUFrequency ||
        menuBarGPUTemperature ||
        (batteryAvailable && menuBarBatteryTemperature) ||
        menuBarNetwork ||
        (batteryAvailable && menuBarBattery) ||
        (batteryAvailable && menuBarBatteryTime) ||
        menuBarPeripheralBattery ||
        menuBarPower
    }

    /// Card subsections, in order, filtered by the per-item toggles (and whether a
    /// battery exists). Drives divider interleaving so only rendered blocks get one.
    private enum Block: String, PanelOrderItem { case temps, usage, memory, alerts, uptime, connectedDevices }

    // Hub availability per metric family: an unavailable metric leaves the
    // card entirely, including the edit-mode hidden rows.
    private var cpuAvailable: Bool { AppFeature.monitorCPU.isAvailable }
    private var gpuAvailable: Bool { AppFeature.monitorGPU.isAvailable }
    private var memoryAvailable: Bool { AppFeature.monitorMemory.isAvailable }
    private var powerAvailable: Bool { AppFeature.monitorPower.isAvailable }
    private var batteryAvailable: Bool {
        powerAvailable && PowerSampler.hasInternalBattery
    }

    private var usageVisible: Bool {
        // The widgets have switches of their own. The classic cards' ones say
        // nothing about them: with those off, the widgets used to vanish whole.
        if panelViewStyle == "istats" {
            return IStatsCardKind.anyVisible(.init(cpu: widgetCPU, cores: widgetCores,
                                                   memory: widgetMemory, gpu: widgetGPU),
                                             families: .current)
        }
        return (sysCPU && cpuAvailable) || (sysGPU && gpuAvailable)
            || (sysBattery && batteryAvailable && monitor.snapshot.power?.chargePercent != nil)
    }

    /// The widgets carry the temperatures and the memory in their own
    /// cards, so those two blocks have no place in that style: not on the
    /// panel and not as rows of the edit mode, where their switches did
    /// nothing.
    private func belongsToStyle(_ block: Block) -> Bool {
        panelViewStyle != "istats" || (block != .temps && block != .memory)
    }

    private var visibleBlocks: [Block] {
        orderedBlocks.filter { isBlockAvailable($0) && belongsToStyle($0) && isVisible($0) }
    }

    private func blocks(editing: Bool) -> [Block] {
        editing ? orderedBlocks.filter { isBlockAvailable($0) && belongsToStyle($0) } : visibleBlocks
    }

    private func isBlockAvailable(_ block: Block) -> Bool {
        switch block {
        case .temps: return cpuAvailable || gpuAvailable || batteryAvailable
        // The widget style keeps the memory card in this block too.
        case .usage:
            return cpuAvailable || gpuAvailable || batteryAvailable
                || (panelViewStyle == "istats" && memoryAvailable)
        case .memory: return memoryAvailable
        case .alerts, .uptime: return true
        case .connectedDevices: return AppFeature.connectedDevices.isAvailable
        }
    }

    private var orderedBlocks: [Block] {
        _ = systemOrderRaw
        // Alert rules are configured in Settings. Keeping them out of the panel
        // avoids presenting the same controls twice.
        return PanelLayout.itemOrder(Block.self, key: DefaultsKey.panelSystemOrder).filter { $0 != .alerts }
    }

    private var blockOrderBinding: Binding<[Block]> {
        Binding {
            orderedBlocks
        } set: { newValue in
            PanelLayout.setItemOrder(newValue, key: DefaultsKey.panelSystemOrder)
        }
    }

    private func isVisible(_ block: Block) -> Bool {
        switch block {
        case .temps: return sysTemps
        case .usage: return usageVisible
        case .memory: return sysMemory
        case .alerts: return sysAlerts
        case .uptime: return sysUptime
        case .connectedDevices: return sysConnectedDevices
        }
    }

    private func resetPanelDefaults() {
        PanelLayout.resetItemOrder(key: DefaultsKey.panelSystemOrder)
        systemOrderRaw = ""
        sysTemps = true
        sysCPU = true
        sysGPU = true
        sysBattery = true
        sysMemory = true
        sysAlerts = true
        sysUptime = true
        sysConnectedDevices = true
        widgetCPU = true
        widgetGPU = true
        widgetMemory = true
        widgetCores = true
        UserDefaults.standard.removeObject(forKey: DefaultsKey.panelWidgetOrder)
    }

    @ViewBuilder
    private func blockContent(_ block: Block, editing: Bool) -> some View {
        switch block {
        case .temps: temperatureGrid(editing: editing)
        case .usage: usageRows(editing: editing)
        case .memory: memoryRows(editing: editing)
        case .alerts: alertRows(editing: editing)
        case .uptime: uptimeRow(editing: editing)
        case .connectedDevices:
            PanelConnectedDevicesRow(editing: editing, isVisible: $sysConnectedDevices)
        }
    }

    // MARK: SMU core-grid metric mode

    private var coreGridMetric: PanelCoreGridMetric {
        PanelCoreGridMetric(rawValue: coreGridMetricRaw) ?? .load
    }

    /// Present SMU cores for the grid (decode exists; disabled slots dropped).
    private var smuPresentCores: [AMDSmuPMTable.CoreRow] {
        amdControls.pmTableDecoded?.cores.filter { $0.isPresent } ?? []
    }

    /// Mode switch under the grid — compact segmented control, only rendered
    /// when SMU data exists. "Load" is the classic fill; the other modes are
    /// SMU-native per-physical-core values. Technical labels by convention.
    private var smuGridModePicker: some View {
        HStack(spacing: 0) {
            ForEach([PanelCoreGridMetric.load, .clock, .temp, .power], id: \.rawValue) { m in
                Button {
                    coreGridMetricRaw = m.rawValue
                } label: {
                    Text(smuModeLabel(m))
                        .font(.system(size: 8, weight: .semibold, design: .monospaced))
                        .foregroundColor(coreGridMetric == m ? .primary : .secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 4)
                                .fill(coreGridMetric == m ? Color.primary.opacity(0.10) : Color.clear)
                        )
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .padding(.top, 2)
    }

    private func smuModeLabel(_ m: PanelCoreGridMetric) -> String {
        switch m {
        case .load: return l10n.amdPower.gridLoad.localizedUppercase
        case .clock: return "MHz"
        case .temp: return "°C"
        case .power: return "W"
        }
    }

    // MARK: Per-app breakdown

    private func updateBreakdown(for kind: BreakdownKind) {
        let rows = ProcessUsageService.shared.top(kind, limit: breakdownLimit)
        if !rows.isEmpty {
            breakdownRows[kind] = rows
            breakdownLoading[kind] = false
        } else if (breakdownRows[kind] ?? []).isEmpty {
            breakdownLoading[kind] = true
        }
    }

    private func toggleBreakdown(_ kind: BreakdownKind, fromCards: Bool = false) {
        if expandedKinds.contains(kind) {
            expandedKinds.remove(kind)
            expandedFromCards.remove(kind)
            breakdownRows.removeValue(forKey: kind)
            breakdownLoading.removeValue(forKey: kind)
        } else {
            if accordionMode {
                expandedKinds.removeAll()
                expandedFromCards.removeAll()
                breakdownRows.removeAll()
                breakdownLoading.removeAll()
            }
            expandedKinds.insert(kind)
            if fromCards { expandedFromCards.insert(kind) }
            updateBreakdown(for: kind)
        }
    }

    /// Whether `kind`'s details unfold under the cards rather than the rows.
    private func unfoldsUnderCards(_ kind: BreakdownKind) -> Bool {
        sysTemps && expandedFromCards.contains(kind)
    }

    /// What CPU unfolds: load averages, the session's lowest and highest
    /// readings, history and the busiest processes.
    @ViewBuilder
    private var cpuDetails: some View {
        if expandedKinds.contains(.cpu) {
            loadAverageRow
            SessionPeaksRows()
            usageHistory(.cpu)
            breakdownList(for: .cpu)
        }
    }

    /// What GPU unfolds: video memory, history and the busiest processes.
    @ViewBuilder
    private var gpuDetails: some View {
        if expandedKinds.contains(.gpu) {
            if let used = monitor.snapshot.gpuMemoryUsed, let total = monitor.snapshot.gpuMemoryTotal {
                detailLine("VRAM", "\(formatMemory(used)) / \(formatMemory(total))")
            }
            // GPUSensors.kext: the VRAM temperature and why the clocks are low.
            if let sensors = monitor.snapshot.gpuSensors {
                let sensorText = FeatureStrings.sensors(l10n.language)
                if let memory = sensors.memory {
                    detailLine(sensorText.gpuMemory, MetricFormat.temperature(memory, unit: displayTemperatureUnit))
                }
                if let throttle = sensors.throttle {
                    detailLine(sensorText.gpuThrottling, throttle.text(sensorText))
                }
            }
            usageHistory(.gpu)
            breakdownList(for: .gpu)
        }
    }

    /// A secondary reading under an expanded row: title left, value right.
    private func detailLine(_ title: String, _ value: String) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .padding(.leading, 16)
    }

    private func refreshBreakdown(force: Bool = false) {
        guard !expandedKinds.isEmpty else { return }

        let now = Date()
        if !force {
            guard now.timeIntervalSince(lastBreakdownRefresh) >= max(0.5, processListRefreshInterval) else { return }
        }

        lastBreakdownRefresh = now
        for kind in expandedKinds {
            updateBreakdown(for: kind)
        }
    }

    @ViewBuilder
    private func breakdownList(for kind: BreakdownKind) -> some View {
        if expandedKinds.contains(kind) {
            let rows = breakdownRows[kind] ?? []
            let isLoading = breakdownLoading[kind] ?? false
            VStack(alignment: .leading, spacing: 4) {
                if rows.isEmpty {
                    Text(isLoading ? l10n.s.breakdownMeasuring : l10n.s.energyAppsIdle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                        .padding(.leading, 38)
                } else {
                    ForEach(rows) { row in
                        ProcessUsageRow(row: row,
                                        value: breakdownValue(row, for: kind),
                                        iconSize: 14,
                                        leadingPadding: 38)
                    }
                }
            }
        }
    }

    private func emptyBreakdownText(for kind: BreakdownKind) -> String {
        l10n.s.energyAppsIdle
    }

    private func breakdownValue(_ row: ProcessUsage, for kind: BreakdownKind) -> String {
        kind == .memory ? formatMemory(UInt64(row.value)) : String(format: "%.1f%%", row.value)
    }

    // MARK: Temperatures

    @ViewBuilder
    private func temperatureGrid(editing: Bool) -> some View {
        if !sysTemps {
            PanelHiddenItemRow(title: l10n.s.temperatures,
                               systemImage: "thermometer.medium",
                               isVisible: $sysTemps)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                // The cards name themselves; the title only marks the block
                // while the panel is being arranged.
                if editing {
                    HStack(spacing: 6) {
                        subsectionLabel(l10n.s.temperatures)
                        Spacer(minLength: 0)
                        PanelInlineHideButton(isVisible: $sysTemps)
                    }
                }
                HStack(spacing: 8) {
                    if cpuAvailable {
                        Button {
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                                toggleBreakdown(.cpu, fromCards: true)
                            }
                        } label: {
                            PanelSquareCard(
                                title: "CPU",
                                icon: "cpu",
                                usage: monitor.snapshot.cpuUsage ?? 0,
                                temp: monitor.snapshot.cpuTemperature,
                                freq: String(format: "%.1f GHz", averageCPUFreq),
                                power: monitor.snapshot.cpuPower,
                                accentColor: .cyan,
                                backgroundColor: colorScheme == .dark
                                    ? Color(red: 0.1, green: 0.2, blue: 0.2, opacity: 0.3)
                                    : Color.cyan.opacity(0.06)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                    if gpuAvailable {
                        let gpuFreqVal = monitor.snapshot.gpuFreq ?? 0
                        Button {
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                                toggleBreakdown(.gpu, fromCards: true)
                            }
                        } label: {
                            PanelSquareCard(
                                title: "GPU",
                                icon: "display",
                                usage: monitor.snapshot.gpuUsage ?? 0,
                                temp: monitor.snapshot.gpuDisplayCelsius,
                                tempLabel: monitor.snapshot.gpuDisplayLabel == "GPU" ? nil : monitor.snapshot.gpuDisplayLabel,
                                freq: gpuFreqVal > 0 ? String(format: "%.0f MHz", gpuFreqVal) : "--",
                                power: monitor.snapshot.gpuPower,
                                accentColor: .orange,
                                backgroundColor: colorScheme == .dark
                                    ? Color(red: 0.2, green: 0.15, blue: 0.05, opacity: 0.3)
                                    : Color.orange.opacity(0.06)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                if monitor.snapshot.cpuTemperature == nil,
                   monitor.snapshot.gpuTemperature == nil,
                   monitor.snapshot.cpuPower == nil {
                    Text(l10n.s.monitorUnavailable)
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
                if !editing {
                    if unfoldsUnderCards(.cpu) { cpuDetails }
                    if unfoldsUnderCards(.gpu) { gpuDetails }
                }
            }
        }
    }

    private var averageCPUFreq: Double { Self.averageFrequencyGHz(monitor.snapshot.cores) }

    /// The mean clock of the physical cores, in GHz; zero without any.
    nonisolated static func averageFrequencyGHz(_ cores: [CoreSnapshot]) -> Double {
        let physical = cores.filter { !$0.isLogical }
        guard !physical.isEmpty else { return 0 }
        return physical.reduce(0.0) { $0 + Double($1.freqMHz) } / Double(physical.count) / 1000
    }

    private func temperatureCell(icon: String, label: String, value: Double?) -> some View {
        VStack(spacing: 3) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                Text(label)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
            Text(value.map { MetricFormat.temperature($0, unit: displayTemperatureUnit) } ?? "-")
                .font(.system(size: 15, weight: .semibold, design: .rounded))
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        )
    }

    private func powerCell(label: String, watts: Double) -> some View {
        VStack(spacing: 3) {
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            Text(String(format: "%.0f W", watts))
                .font(.system(size: 15, weight: .semibold, design: .rounded))
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        )
    }

    private var displayTemperatureUnit: TemperatureUnit {
        TemperatureUnit(rawValue: temperatureUnit) ?? .celsius
    }

    // MARK: Hardware usage

    private func usageRows(editing: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if editing {
                HStack {
                    Spacer()
                    let appearanceStrings = FeatureStrings.menuBarAppearance(l10n.language)
                    Picker("", selection: $panelViewStyle) {
                        Text(appearanceStrings.classicCards).tag("cards")
                        Text(appearanceStrings.iStatsWidgets).tag("istats")
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 220)
                }
            }

            if panelViewStyle == "istats" {
                IStatsPopoverWidgetsView(monitor: monitor, editing: editing)
                    .padding(.vertical, 4)
            } else {
                if sysCPU, cpuAvailable {
                usageRow(label: l10n.s.cpuLabel, fraction: monitor.snapshot.cpuUsage,
                         kind: .cpu, editing: editing, visible: $sysCPU)

                if editing {
                    Toggle(l10n.s.monitorShowCPU, isOn: $graphCPU)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 10))
                        .padding(.leading, 18)
                        .padding(.bottom, 2)

                    Toggle(l10n.amdPower.perCoreGrid, isOn: $graphCPUMode)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 10))
                        .padding(.leading, 18)
                        .padding(.bottom, 4)
                }

                if graphCPU {
                    if graphCPUMode, !monitor.snapshot.cores.isEmpty {
                        // KEXT_WAVE C-1: overlay per-core C6 residency dots (from
                        // selector 32) and favorite-core badges (C-5) on the grid.
                        // Empty residency (kext pre-3.34.2 or no kext) renders no dots.
                        // When the SMU PM table decodes, a mode switch offers
                        // per-physical-core clock/temp/power cells; "load" keeps
                        // the classic grid exactly as it was.
                        CPUCoreGridView(cores: monitor.snapshot.cores,
                                        c6Residency: C6ResidencyService.shared.coreResidency,
                                        favoriteThreads: ProcessorModel.shared.favoriteThreadsCache.value,
                                        smuCores: smuPresentCores,
                                        metric: coreGridMetric)
                            .padding(.top, 4)
                            .padding(.bottom, 6)
                        if !smuPresentCores.isEmpty {
                            smuGridModePicker
                        }
                    } else if monitor.snapshot.cpuHistory.count >= 2 {
                        // System time shows in the second color behind user time.
                        let total = monitor.snapshot.cpuHistory
                        ColumnHistoryGraph(
                            layers: [total, MenuBarGraphGeometry.userShares(total: total,
                                                                            system: monitor.snapshot.cpuSystemHistory)],
                            inks: [.secondary, .primary])
                            .frame(height: 22)
                    }
                }
                if !unfoldsUnderCards(.cpu) {
                    cpuDetails
                }
            } else if editing, cpuAvailable {
                PanelHiddenItemRow(title: l10n.s.cpuLabel, systemImage: "cpu", isVisible: $sysCPU)
            }
            if sysGPU, gpuAvailable {
                usageRow(label: l10n.s.gpuLabel, fraction: monitor.snapshot.gpuUsage,
                         kind: .gpu, editing: editing, visible: $sysGPU)

                if editing {
                    Toggle(l10n.s.monitorShowGPU, isOn: $graphGPU)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 10))
                        .padding(.leading, 18)
                        .padding(.bottom, 4)
                }

                if graphGPU, monitor.snapshot.gpuHistory.count >= 2 {
                    ColumnHistoryGraph(layers: [monitor.snapshot.gpuHistory], inks: [.primary])
                        .frame(height: 22)
                }

                if !unfoldsUnderCards(.gpu) {
                    gpuDetails
                }
            } else if editing, gpuAvailable {
                PanelHiddenItemRow(title: l10n.s.gpuLabel, systemImage: "memorychip", isVisible: $sysGPU)
            }
            if sysBattery, batteryAvailable {
                batteryUsageRow(editing: editing)
            } else if editing, batteryAvailable {
                PanelHiddenItemRow(title: l10n.s.batteryLabel,
                                   systemImage: "battery.100",
                                   isVisible: $sysBattery)
            }
            if menuBarPeripheralBattery, powerAvailable, !monitor.snapshot.peripheralBatteries.isEmpty {
                peripheralBatteryRows
            }
            }
        }
    }

    // MARK: Battery (charge level, next to CPU/GPU) and uptime

    @ViewBuilder
    private func batteryUsageRow(editing: Bool) -> some View {
        if let charge = monitor.snapshot.power?.chargePercent {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    let isAC = monitor.snapshot.power?.externalConnected ?? false
                    let isCharging = monitor.snapshot.power?.isCharging ?? false
                    Image(systemName: isAC && !isCharging ? "macpro.gen3.fill" : (isCharging ? "bolt.fill" : "battery.100"))
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                        .frame(width: 10)
                    Text(l10n.s.batteryLabel)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(width: 52, alignment: .leading)
                    UsageBar(fraction: Double(charge) / 100, tint: chargeTint(charge))
                    Text("\(charge)%")
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .frame(width: 38, alignment: .trailing)
                    if editing {
                        PanelInlineHideButton(isVisible: $sysBattery)
                    }
                }
                energyAppsHeader
                breakdownList(for: .energy)
            }
        }
    }

    private var peripheralBatteryRows: some View {
        VStack(alignment: .leading, spacing: 5) {
            subsectionLabel(l10n.s.monitorShowPeripheralBattery)
            ForEach(PeripheralBatterySupport.sorted(monitor.snapshot.peripheralBatteries).prefix(5)) { device in
                HStack(spacing: 8) {
                    Image(systemName: peripheralIcon(for: device.kind))
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                        .frame(width: 10)
                    Text(device.name)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 8)
                    Text("\(device.percent)%")
                        .font(.system(size: 10.5, weight: .semibold))
                        .monospacedDigit()
                }
            }
            let extra = max(0, monitor.snapshot.peripheralBatteries.count - 5)
            if extra > 0 {
                Text("+\(extra)")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private func peripheralIcon(for kind: PeripheralBatteryKind) -> String {
        switch kind {
        case .keyboard: return "keyboard"
        case .mouse: return "computermouse"
        case .trackpad: return "rectangle.and.hand.point.up.left"
        case .audio: return "headphones"
        case .device: return "battery.100"
        }
    }

    private var energyAppsHeader: some View {
        Button {
            toggleBreakdown(.energy)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(expandedKinds.contains(.energy) ? 90 : 0))
                Text(l10n.s.energyAppsTitle)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func chargeTint(_ charge: Int) -> Color {
        if charge < 20 { return PanelMetricColor.red(for: colorScheme) }
        if charge < 40 { return PanelMetricColor.yellow(for: colorScheme) }
        return PanelMetricColor.green(for: colorScheme)
    }

    @ViewBuilder
    private func uptimeRow(editing: Bool) -> some View {
        if !sysUptime {
            PanelHiddenItemRow(title: l10n.s.monitorItemUptime, systemImage: "clock", isVisible: $sysUptime)
        } else {
            HStack(spacing: 6) {
                Image(systemName: "clock")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                Text("\(l10n.s.systemUptime) \(Self.uptimeString())")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                if editing {
                    PanelInlineHideButton(isVisible: $sysUptime)
                }
            }
        }
    }

    /// The 1, 5 and 15 minute load averages, shown under CPU while its
    /// processes are expanded.
    @ViewBuilder
    private var loadAverageRow: some View {
        if let percents = Self.loadAveragePercents() {
            HStack(spacing: 8) {
                Text(l10n.s.systemLoadAverage)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 4)
                LoadAverageText(percents: percents)
            }
            .padding(.leading, 16)
        }
    }

    /// A usage reading (0...1) over the range picked in the panel.
    private func usageHistory(_ metric: LongHistoryMetric) -> some View {
        PanelLongHistory(series: { range, end in
                             .single(LongHistoryStore.shared.averages(metric, range: range, end: end), ceiling: 1)
                         },
                         format: { value, _ in value.isFinite ? MetricFormat.percent(value) : "—" })
            .padding(.leading, 16)
            .padding(.bottom, 2)
    }

    static func uptimeString() -> String {
        let total = SystemInfo.wallClockUptimeSeconds() ?? Int(ProcessInfo.processInfo.systemUptime)
        return MetricFormat.uptime(total)
    }

    /// The 1, 5 and 15 minute load averages as a share of the logical CPUs:
    /// 100% means every thread had work on average, more means work waited.
    static func loadAveragePercents(threads: Int = ProcessInfo.processInfo.activeProcessorCount) -> [Int]? {
        guard threads > 0, let loads = SystemInfo.loadAverages() else { return nil }
        return loads.map { Int(($0 / Double(threads) * 100).rounded()) }
    }

    private static let memoryFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .memory
        return formatter
    }()

    private func usageRow(label: String, fraction: Double?, kind: BreakdownKind,
                          editing: Bool, visible: Binding<Bool>) -> some View {
        Group {
            if editing {
                usageRowContent(label: label, fraction: fraction, kind: kind, isInteractive: false) {
                    PanelInlineHideButton(isVisible: visible)
                }
            } else {
                Button {
                    toggleBreakdown(kind)
                } label: {
                    usageRowContent(label: label, fraction: fraction, kind: kind, isInteractive: true) {
                        EmptyView()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func usageRowContent<Trailing: View>(label: String, fraction: Double?,
                                                 kind: BreakdownKind, isInteractive: Bool,
                                                 @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "chevron.right")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(.secondary)
                .rotationEffect(.degrees(expandedKinds.contains(kind) ? 90 : 0))
                .opacity(isInteractive ? 1 : 0.35)
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: 52, alignment: .leading)
            UsageBar(fraction: fraction ?? 0)
            Text(fraction.map { String(format: "%.0f%%", $0 * 100) } ?? "-")
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .frame(width: 38, alignment: .trailing)
            trailing()
        }
    }

    // MARK: Memory

    @ViewBuilder
    private func memoryRows(editing: Bool) -> some View {
        if !sysMemory {
            PanelHiddenItemRow(title: l10n.s.memorySection,
                               systemImage: "memorychip.fill",
                               isVisible: $sysMemory)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    subsectionLabel(l10n.s.memorySection)
                    Spacer(minLength: 0)
                    if editing {
                        PanelInlineHideButton(isVisible: $sysMemory)
                    }
                }
                if editing {
                    memoryRowContent(isInteractive: false)
                } else {
                    Button(action: {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                            toggleBreakdown(.memory)
                        }
                    }) {
                        memoryRowContent(isInteractive: true)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }

                // The breakdown of used memory, its history and the busiest
                // processes unfold together; video memory sits under GPU.
                if expandedKinds.contains(.memory) {
                    memorySecondaryRow(l10n.s.memoryCompressed, monitor.snapshot.memoryCompressed)
                    memorySecondaryRow(l10n.s.memoryCachedFiles, monitor.snapshot.memoryCached)
                    memorySecondaryRow(l10n.s.memorySwapUsed, monitor.snapshot.memorySwapUsed)
                    memorySecondaryRow(l10n.s.memoryPageIns, monitor.snapshot.memoryPageIns)
                    memorySecondaryRow(l10n.s.memoryPageOuts, monitor.snapshot.memoryPageOuts)
                    usageHistory(.memory)
                }
                breakdownList(for: .memory)
            }
        }
    }

    @ViewBuilder
    private func memorySecondaryRow(_ title: String, _ bytes: UInt64?) -> some View {
        if let bytes {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(formatMemory(bytes))
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .padding(.leading, 16)
        }
    }


    private func memoryRowContent(isInteractive: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "chevron.right")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(.secondary)
                .rotationEffect(.degrees(expandedKinds.contains(.memory) ? 90 : 0))
                .opacity(isInteractive ? 1 : 0.35)
            Text(l10n.s.memoryPressure)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            PressureIndicator(pressure: monitor.snapshot.memoryPressure)
            Spacer()
            if let used = monitor.snapshot.memoryUsed, let total = monitor.snapshot.memoryTotal {
                Text("\(formatMemory(used)) / \(formatMemory(total))")
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func subsectionLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private func alertRows(editing: Bool) -> some View {
        let text = FeatureStrings.monitorAlerts(l10n.language)
        if !sysAlerts {
            PanelHiddenItemRow(title: text.section,
                               systemImage: "bell.badge",
                               isVisible: $sysAlerts)
        } else {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    Button {
                        alertsExpanded.toggle()
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 8, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .rotationEffect(.degrees(alertsExpanded ? 90 : 0))
                            subsectionLabel(text.section)
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if editing {
                        PanelInlineHideButton(isVisible: $sysAlerts)
                    }
                }
                if alertsExpanded {
                    MonitorAlertsControls(compact: true)
                }
            }
        }
    }

    private func formatMemory(_ bytes: UInt64) -> String {
        Self.memoryFormatter.string(fromByteCount: Int64(bytes))
    }
}

/// Thin capacity bar for CPU/GPU usage.
private struct UsageBar: View {
    @Environment(\.colorScheme) private var colorScheme
    let fraction: Double
    var tint: Color? = nil

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.08))
                Capsule()
                    .fill(tint ?? barColor)
                    .frame(width: max(3, proxy.size.width * min(1, fraction)))
            }
        }
        .frame(height: 5)
    }

    private var barColor: Color {
        switch fraction {
        case ..<0.6: return .accentColor
        case ..<0.85: return PanelMetricColor.yellow(for: colorScheme)
        default: return PanelMetricColor.red(for: colorScheme)
        }
    }
}

/// Traffic-light pill for memory pressure: green = normal, yellow = caution,
/// red = critical.
struct PressureIndicator: View {
    @ObservedObject private var l10n = L10n.shared
    @Environment(\.colorScheme) private var colorScheme
    let pressure: MemoryPressure

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
                .shadow(color: color.opacity(0.6), radius: 2)
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(color)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(color.opacity(0.13)))
    }

    private var color: Color {
        switch pressure {
        case .normal: return PanelMetricColor.green(for: colorScheme)
        case .warning: return PanelMetricColor.yellow(for: colorScheme)
        case .critical: return PanelMetricColor.red(for: colorScheme)
        case .unknown: return .secondary
        }
    }

    private var label: String {
        switch pressure {
        case .normal: return l10n.s.pressureNormal
        case .warning: return l10n.s.pressureWarning
        case .critical: return l10n.s.pressureCritical
        case .unknown: return "-"
        }
    }
}

struct PanelSquareCard: View {
    let title: String
    let icon: String
    let usage: Double
    let temp: Double?
    /// Names the temperature when it is not the chip's own (VRAM).
    var tempLabel: String? = nil
    let freq: String
    let power: Double?
    let accentColor: Color
    let backgroundColor: Color

    var body: some View {
        let tempStr: String = {
            guard let temp, temp > 0 else { return "--" }
            let unit = TemperatureUnit(rawValue: UserDefaults.standard.string(forKey: DefaultsKey.temperatureUnit) ?? "") ?? .celsius
            let value = MetricFormat.temperature(temp, unit: unit)
            return tempLabel.map { "\($0) \(value)" } ?? value
        }()
        let powerStr: String = {
            guard let power, power > 0 else { return "--" }
            return String(format: "%.1f W", power)
        }()

        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(accentColor)
                    .frame(width: 24, height: 24)
                    .background(accentColor.opacity(0.15))
                    .clipShape(RoundedRectangle(cornerRadius: 6))

                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.primary)
            }

            Text(MetricFormat.percent(usage))
                .font(.system(size: 28, weight: .bold))
                .foregroundColor(accentColor)
                .padding(.vertical, 2)

            VStack(alignment: .leading, spacing: 6) {
                PanelStatRow(icon: "thermometer", value: tempStr, color: .red)
                PanelStatRow(icon: "waveform.path.ecg", value: freq.isEmpty ? "--" : freq, color: accentColor)
                PanelStatRow(icon: "bolt.fill", value: powerStr, color: .yellow)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(backgroundColor)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(Color.primary.opacity(0.06), lineWidth: 1)
        )
    }
}

struct PanelStatRow: View {
    let icon: String
    let value: String
    let color: Color

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .foregroundColor(color)
                .font(.system(size: 10))
                .frame(width: 14)
            Text(value)
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(.secondary)
        }
    }
}
