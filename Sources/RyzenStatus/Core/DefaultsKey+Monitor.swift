// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

extension DefaultsKey {
    // System monitor — live metrics shown next to the menu bar icon (opt-in).
    static let monitorGraphCPUMode = "monitorGraphCPUMode"
    /// Core-grid metric in the panel's classic CPU card: "load" (the
    /// classic fill), "clock" / "temp" / "power" (SMU PM-table per-core
    /// values when the table decodes; falls back to load otherwise).
    static let panelCoreGridMetric = "panelCoreGridMetric"
    /// Range of the graph in a metric's detail view: 0 for the live graph,
    /// otherwise a `LongHistoryRange` in seconds.
    static let metricDetailHistoryRange = "metricDetailHistoryRange"
    /// Range of the long-history graphs in the panel, a `LongHistoryRange`
    /// in seconds.
    static let panelHistoryRange = "panelHistoryRange"
    static let menuBarCPU = "menuBarCPU"
    static let menuBarGPU = "menuBarGPU"
    static let menuBarCPUPower = "menuBarCPUPower"
    static let menuBarGPUPower = "menuBarGPUPower"
    static let menuBarCPUFrequency = "menuBarCPUFrequency"
    static let menuBarCPUTempPower = "menuBarCPUTempPower"
    static let menuBarGPUTempPower = "menuBarGPUTempPower"
    static let menuBarMemory = "menuBarMemory"
    static let menuBarCPUTemperature = "menuBarCPUTemperature"
    static let menuBarGPUTemperature = "menuBarGPUTemperature"
    /// Which GPU temperature the menu bar and the island show (`GPUTemperatureSource`); only
    /// hotspot means anything without GPUSensors.kext.
    static let gpuTemperatureSource = "gpuTemperatureSource"
    static let menuBarBatteryTemperature = "menuBarBatteryTemperature"
    static let menuBarTemperature = "menuBarTemperature" // legacy Developer key for the old generic temperature metric
    static let menuBarNetwork = "menuBarNetwork"
    static let menuBarDiskUsage = "menuBarDiskUsage"
    static let menuBarDiskActivity = "menuBarDiskActivity"
    static let menuBarBattery = "menuBarBattery"
    static let menuBarBatteryTime = "menuBarBatteryTime"
    static let menuBarPeripheralBattery = "menuBarPeripheralBattery"
    static let menuBarPower = "menuBarPower"
    static let menuBarMetricSpacing = "menuBarMetricSpacing" // standard | compact
    static let menuBarMetricAppearance = "menuBarMetricAppearance" // values | bars
    static let menuBarUsageBarNormalColor = "menuBarUsageBarNormalColor" // #RRGGBB
    static let menuBarUsageBarElevatedColor = "menuBarUsageBarElevatedColor" // #RRGGBB
    static let menuBarUsageBarCriticalColor = "menuBarUsageBarCriticalColor" // #RRGGBB
    static let menuBarUsageBarMediumThreshold = "menuBarUsageBarMediumThreshold" // percent
    static let menuBarUsageBarHighThreshold = "menuBarUsageBarHighThreshold" // percent
    static let menuBarHideIconWithMetrics = "menuBarHideIconWithMetrics" // glyph hides while metrics render in the main item
    static let menuBarGraphShowsValue = "menuBarGraphShowsValue" // render numeric text inside graph blocks
    static let menuBarGraphMonochrome = "menuBarGraphMonochrome" // menu bar graphs and bars in the text color
    static let menuBarHighlightHighValues = "menuBarHighlightHighValues" // usage values take the level colors
    static let menuBarNarrowText = "menuBarNarrowText" // condensed width for menu bar text
    static let menuBarGraphThemeLight = "menuBarGraphThemeLight" // MenuBarGraphTheme raw value
    static let menuBarGraphThemeDark = "menuBarGraphThemeDark"   // MenuBarGraphTheme raw value
    static let menuBarGraphLightBackground = "menuBarGraphLightBackground" // filled | outline
    static let menuBarGraphHistoryWidth = "menuBarGraphHistoryWidth" // narrow | standard | wide
    static let menuBarGraphHistorySpaced = "menuBarGraphHistorySpaced" // one point gap between history columns
    static let menuBarGraphShowThreads = "menuBarGraphShowThreads" // the core graph with a bar for each thread, not each core
    static let menuBarNetworkGraphLayout = "menuBarNetworkGraphLayout" // mirrored | split | rising
    static let menuBarMetricOrder = "menuBarMetricOrder" // comma-separated MenuBarMetric raw values
    static let menuBarCombineTemperatures = "menuBarCombineTemperatures" // usage/charge + temperature in one block when possible
    static let menuBarSeparateMetrics = "menuBarSeparateMetrics" // one status item per active metric
    static let menuBarSeparateMetricsCaptionVisible = "menuBarSeparateMetricsCaptionVisible"
    static let menuBarLayoutMode = "menuBarLayoutMode" // classic | modern
    static let menuBarNetworkUploadFirst = "menuBarNetworkUploadFirst" // network menu bar block shows upload above download
    static let menuBarMemoryStyle = "menuBarMemoryStyle"   // dot | percent | both
    static let monitorInterval = "monitorIntervalSeconds"  // sampling cadence: 1/2/5
    // System monitor — which blocks appear in the panel.
    static let monitorShowSystem = "monitorShowSystem"
    static let monitorShowNetwork = "monitorShowNetwork"
    static let monitorShowDisk = "monitorShowDisk"
    static let monitorShowPower = "monitorShowPower"
    static let monitorShowMixer = "monitorShowMixer"
    static let monitorShowFanControlBeta = "monitorShowFanControlBeta"
    // System monitor — per-metric history graphs (each independently toggleable).
    static let monitorGraphCPU = "monitorGraphCPU"
    static let monitorGraphGPU = "monitorGraphGPU"
    static let monitorGraphMemory = "monitorGraphMemory"
    static let monitorGraphNetwork = "monitorGraphNetwork"
    static let monitorGraphDisk = "monitorGraphDisk"
    static let monitorGraphPower = "monitorGraphPower"
    static let monitorGraphBattery = "monitorGraphBattery"
    // System monitor — per-item visibility inside each panel section.
    static let monitorSysTemps = "monitorSysTemps"
    static let monitorSysCPU = "monitorSysCPU"
    static let monitorSysGPU = "monitorSysGPU"
    static let monitorSysBattery = "monitorSysBattery"
    static let monitorSysMemory = "monitorSysMemory"
    static let monitorSysAlerts = "monitorSysAlerts"
    static let monitorSysUptime = "monitorSysUptime"
    static let monitorSysConnectedDevices = "monitorSysConnectedDevices"
    static let monitorNetSpeed = "monitorNetSpeed"
    static let monitorNetApps = "monitorNetApps"
    static let monitorNetTotals = "monitorNetTotals"
    static let monitorNetTest = "monitorNetTest"
    static let monitorNetLatency = "monitorNetLatency"
    /// The AWDL / AirDrop line, shown only with a Wi-Fi driver that reports AWDL.
    static let monitorNetAwdl = "monitorNetAwdl"
    /// Opt-in: the latency block pings a public resolver only once this is on.
    static let networkPingEnabled = "networkPingEnabled"
    /// Opt-in: the public address is asked of an outside service only once
    /// this is on.
    static let networkPublicIPEnabled = "networkPublicIPEnabled"
    static let monitorDiskUsage = "monitorDiskUsage"
    static let monitorDiskActivity = "monitorDiskActivity"
    static let monitorDiskSMART = "monitorDiskSMART"
    static let monitorDiskProtection = "monitorDiskProtection"
    static let monitorDiskTools = "monitorDiskTools"
    static let monitorDiskApps = "monitorDiskApps"
    static let monitorDiskNetworkVolumes = "monitorDiskNetworkVolumes"
    static let monitorPwrSystem = "monitorPwrSystem"
    static let monitorPwrAdapter = "monitorPwrAdapter"
    static let monitorPwrBattery = "monitorPwrBattery"
    static let monitorPwrTimeRemaining = "monitorPwrTimeRemaining"
    static let monitorPwrHealth = "monitorPwrHealth"
    // System monitor — optional notifications for sustained or actionable conditions.
    static let monitorAlertCPU = "monitorAlertCPU"
    static let monitorAlertCPUTemperature = "monitorAlertCPUTemperature"
    static let monitorAlertGPUTemperature = "monitorAlertGPUTemperature"
    static let monitorAlertGPUPower = "monitorAlertGPUPower"
    /// CPU package power from the AMD kext, the same reading the menu bar shows.
    static let monitorAlertCPUPower = "monitorAlertCPUPower"
    /// GPUSensors.kext alerts: VRAM temperature, and clocks held back by heat or current.
    static let monitorAlertGPUMemoryTemperature = "monitorAlertGPUMemoryTemperature"
    static let monitorAlertGPUThrottle = "monitorAlertGPUThrottle"
    /// The alerts that read GPUSensors.kext and mean nothing without it.
    static let gpuSensorsAlertKeys: Set<String> = [monitorAlertGPUMemoryTemperature, monitorAlertGPUThrottle]
    /// A notification when AWDL goes from no peers to some. An event, not a
    /// threshold: it keeps its own reader and ignores the sustain and cooldown pickers.
    static let monitorAlertAwdl = "monitorAlertAwdl"
    static let monitorAlertMemory = "monitorAlertMemory"
    static let monitorAlertDisk = "monitorAlertDisk"
    static let monitorAlertBattery = "monitorAlertBattery"
    static let monitorAlertCPUThreshold = "monitorAlertCPUThreshold"
    static let monitorAlertCPUTemperatureThreshold = "monitorAlertCPUTemperatureThreshold"
    static let monitorAlertGPUTemperatureThreshold = "monitorAlertGPUTemperatureThreshold"
    static let monitorAlertGPUPowerThreshold = "monitorAlertGPUPowerThreshold"
    static let monitorAlertCPUPowerThreshold = "monitorAlertCPUPowerThreshold"
    static let monitorAlertGPUMemoryTemperatureThreshold = "monitorAlertGPUMemoryTemperatureThreshold"
    static let monitorAlertDiskFreePercent = "monitorAlertDiskFreePercent"
    static let monitorAlertBatteryPercent = "monitorAlertBatteryPercent"
    static let monitorAlertCooldownMinutes = "monitorAlertCooldownMinutes"
    /// How long a reading must stay over its limit before its alert fires.
    /// An alert whose own built-in wait is longer keeps that wait.
    static let monitorAlertSustainSeconds = "monitorAlertSustainSeconds"
    static let monitorMemoryMetric = "monitorMemoryMetric"           // used | app
}
