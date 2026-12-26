// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import SwiftUI
import UniformTypeIdentifiers

struct SensorsView: View {
    @ObservedObject private var smcDump = SMCDumpService.shared
    @ObservedObject private var boardTemperatures = BoardTemperatureService.shared
    @State private var loadTimer: Timer?
    @AppStorage(DefaultsKey.showPreciseTemperature) private var showPreciseTemperature = true
    @AppStorage(DefaultsKey.showRawSMCSensors) private var showRawSMCSensors = false
    @AppStorage(DefaultsKey.temperatureUnit) private var temperatureUnitRaw = TemperatureUnit.celsius.rawValue
    @ObservedObject private var l10n = L10n.shared
    /// The page lists SMC readings, which change once a second with its own
    /// sweep. It does not observe the monitor: the rows that show monitor
    /// readings are views of their own, and the list needs only these two
    /// facts to drop duplicate rows, which rarely change.
    @StateObject private var monitorFlags = SystemMonitorSlice { SensorsMonitorFlags($0) }

    private var strings: SensorStrings { FeatureStrings.sensors(l10n.language) }
    /// TCxC keys are one CCD each on AMD and one core each on Intel.
    static let cpuPlatform = TemperatureSensorSelector.currentPlatform()
    /// An Intel integrated GPU publishes TCGC, which would read as core 17.
    private var intelIntegratedGPUKey: String? {
        guard Self.cpuPlatform == .intel else { return nil }
        return TemperatureSensorSelector.intelIntegratedGPUKey(in: Set(smcDump.readings.map(\.key)))
    }

    @State private var showingCPUDetails = false
    
    var body: some View {
        Form {
            Section {
                Toggle(strings.preciseTemperature, isOn: $showPreciseTemperature)
                    .tint(.blue)
                
                VStack(alignment: .leading, spacing: 8) {
                    Toggle(strings.rawSensorsToggle, isOn: $showRawSMCSensors)
                        .tint(.gray)
                    
                    Text(strings.rawSensorsCaption)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 4)
                
                HStack {
                    Text(strings.namedSensors)
                    Spacer()
                    Text("\(smcDump.readings.filter { $0.category != "Other" }.count)")
                        .foregroundColor(.secondary)
                }
                
                HStack {
                    Text(strings.totalKeys)
                    Spacer()
                    Text("\(smcDump.readings.count)")
                        .foregroundColor(.secondary)
                }
            }
            
            Section(header: Text(strings.exportHeader), footer: Text(strings.exportFooter)) {
                HStack {
                    Button {
                        exportSensorDumpCSV()
                    } label: {
                        Label(strings.exportButton, systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.plain)
                    .foregroundColor(.blue)
                    
                    Spacer()
                }
                .padding(.vertical, 4)
            }
            
            if !showRawSMCSensors {
                // Deduplicate lowercase sensor keys if uppercase counterpart exists
                let allReadings = smcDump.readings
                let filteredReadings = allReadings.filter { sensor in
                    let key = sensor.key
                    if key.hasPrefix("TC") && key.hasSuffix("c") {
                        let upperKey = key.dropLast() + "C"
                        if allReadings.contains(where: { $0.key == upperKey }) {
                            return false
                        }
                    }
                    if key.hasPrefix("TG") && key.hasSuffix("d") {
                        if allReadings.contains(where: { $0.key == "TG0D" || $0.key == "TG0P" }) {
                            return false
                        }
                    }
                    if key.hasPrefix("TG") && key.hasSuffix("p") {
                        if allReadings.contains(where: { $0.key == "TG0D" || $0.key == "TG0P" }) {
                            return false
                        }
                    }
                    return true
                }
                
                let cpuSensors = buildCPUSensors(from: filteredReadings)
                
                let hasKextGpu = monitorFlags.value.hasKextGPU
                let rawGpuSensors = filteredReadings.filter { $0.key.hasPrefix("TG") && $0.value > 0 }
                // When kext GPU devices exist, filter out duplicate primary die temperature keys (TG0D/TG0P),
                // but preserve supplemental sensors such as Hotspot (TG0H) and VRAM (TG0M/TG0V).
                let gpuSensors = rawGpuSensors.filter { sensor in
                    if hasKextGpu {
                        let k = sensor.key
                        if k == "TG0D" || k == "TG0d" || k == "TG0P" || k == "TG0p" {
                            return false
                        }
                    }
                    return true
                }
                let diskSensors = filteredReadings.filter { $0.key.hasPrefix("TH") && $0.value > 0 }
                let ramSensors = filteredReadings.filter { $0.key.hasPrefix("TM") && $0.value > 0 }
                let airSensors = filteredReadings.filter { ($0.key.hasPrefix("TA") || $0.key.hasPrefix("Te") || $0.key.hasPrefix("TW")) && $0.value > 0 }
                let batterySensors = filteredReadings.filter { $0.key.hasPrefix("TB") && $0.value > 0 }
                // Only the FxAc tachometers: FNum is the fan count and FAC0 a
                // flag, neither of them a speed.
                let fanSensors = filteredReadings.filter {
                    $0.key.count == 4 && $0.key.hasPrefix("F") && $0.key.hasSuffix("Ac") && $0.value > 0
                }
                // VC0C comes from the kext's SVI2 reading when the CPU
                // section already shows it; listing it again here would
                // show the same voltage twice.
                let voltageSensors = filteredReadings.filter {
                    $0.key.hasPrefix("V") && $0.value > 0
                        && !($0.key == "VC0C" && monitorFlags.value.hasCoreVoltage)
                }
                let powerSensors = filteredReadings.filter { $0.key.hasPrefix("P") && $0.value > 0 }
                let currentSensors = filteredReadings.filter { $0.key.hasPrefix("I") && $0.value > 0 }
                // The other inputs of the chip behind Te0D (kext 3.47.0).
                let boardInputs = BoardTemperature.rows(
                    boardTemperatures.inputs, motherboardShown: airSensors.contains { $0.key == "Te0D" })
                let names = rowNames([cpuSensors, gpuSensors, diskSensors, ramSensors, fanSensors, voltageSensors,
                                      powerSensors, currentSensors, airSensors, batterySensors].flatMap { $0 })
                
                // 1. CPU Section
                Section {
                    DisclosureGroup(isExpanded: $cpuExpanded) {
                        Button {
                            showingCPUDetails = true
                        } label: {
                            HStack {
                                Image(systemName: "cpu")
                                    .frame(width: 24)
                                    .foregroundColor(.blue)
                                Text(strings.cpuDetailsButton)
                                Spacer()
                                Image(systemName: "info.circle")
                                    .foregroundColor(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                        
                        // Package temperature and power, and the SVI2 voltages.
                        SensorsCPUMonitorRows(strings: strings)
                        
                        Divider()
                            .padding(.vertical, 4)
                        
                        Text(String(format: Self.cpuPlatform == .intel
                                        ? strings.coreTemperaturesFormat : strings.ccdTemperaturesFormat,
                                    cpuSensors.count))
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .padding(.bottom, 2)
                        
                        // 2-column Grid for CPU Cores to save vertical space
                        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                            ForEach(cpuSensors) { sensor in
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack {
                                        Image(systemName: "cpu")
                                            .foregroundColor(.blue)
                                            .font(.caption)
                                        Text(names[sensor.key, default: sensor.key])
                                            .font(.subheadline)
                                        Spacer(minLength: 4)
                                        Text(formatValue(sensor))
                                            .font(.system(.subheadline, design: .monospaced, weight: .semibold))
                                    }
                                    // The CCD's clocks (and its 3D V-Cache)
                                    // under its temperature.
                                    if let unit = TemperatureSensorSelector.cpuUnitIndex(ofKey: sensor.key, platform: Self.cpuPlatform) {
                                        SensorsCCDCaption(ccd: unit, ccdSensorCount: cpuSensors.count,
                                                          clockFormat: strings.ccdClockFormat)
                                    }
                                }
                                .accessibilityElement(children: .combine)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 6)
                                .background(Color.primary.opacity(0.04))
                                .cornerRadius(6)
                            }
                        }
                        .padding(.vertical, 4)

                        // Per-core power from the kext's CORE_ENERGY_STAT
                        // counters (selector 60); absent on older kexts.
                        SensorsCorePowerGrid(strings: strings)
                    } label: {
                        HStack {
                            Image(systemName: "cpu")
                                .foregroundColor(.blue)
                            Text(strings.cpuSection)
                                .font(.headline)
                            Spacer()
                            Text(strings.sensorCount(cpuSensors.count + 2))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        .disclosureHeader(isExpanded: $cpuExpanded)
                    }
                }
                
                // 2. GPU Section
                SensorsGPUSection(smcRows: gpuSensors.map {
                                      SensorsTextRow(id: $0.id, name: names[$0.key, default: $0.key], value: formatValue($0))
                                  },
                                  strings: strings, isExpanded: $gpuExpanded)
                
                // 2b. What GPUSensors.kext's GPU control reports (0.3.0+), read only.
                SensorsGPUControlSection(language: l10n.language, isExpanded: $gpuControlExpanded)
                // 3. Storage / Disks Section
                if !diskSensors.isEmpty {
                    Section {
                        DisclosureGroup(isExpanded: $disksExpanded) {
                            ForEach(diskSensors) { sensor in
                                SensorRow(name: names[sensor.key, default: sensor.key], value: formatValue(sensor), icon: "internaldrive")
                            }
                        } label: {
                            HStack {
                                Image(systemName: "internaldrive")
                                    .foregroundColor(.purple)
                                Text(strings.storageSection)
                                    .font(.headline)
                                Spacer()
                                Text(strings.sensorCount(diskSensors.count))
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            .disclosureHeader(isExpanded: $disksExpanded)
                        }
                    }
                }
                
                // 4. Memory (RAM) Section
                let ramModules = boardTemperatures.modules
                if !ramSensors.isEmpty || !ramModules.isEmpty {
                    Section {
                        DisclosureGroup(isExpanded: $ramExpanded) {
                            ForEach(ramSensors) { sensor in
                                SensorRow(name: names[sensor.key, default: sensor.key], value: formatValue(sensor), icon: "memorychip")
                            }
                            ForEach(ramModules) { module in
                                SensorRow(name: String(format: strings.ramSensorFormat, module.address),
                                          value: formatTemp(module.celsius), icon: "memorychip")
                            }
                        } label: {
                            HStack {
                                Image(systemName: "memorychip")
                                    .foregroundColor(.green)
                                Text(strings.memorySection)
                                    .font(.headline)
                                Spacer()
                                Text(strings.sensorCount(ramSensors.count + ramModules.count))
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            .disclosureHeader(isExpanded: $ramExpanded)
                        }
                    }
                }
                
                // 5. Fans & Cooling Section
                if !fanSensors.isEmpty {
                    Section {
                        DisclosureGroup(isExpanded: $fansExpanded) {
                            ForEach(fanSensors) { sensor in
                                SensorRow(name: names[sensor.key, default: sensor.key], value: formatValue(sensor), icon: "fanblades")
                            }
                        } label: {
                            HStack {
                                Image(systemName: "fanblades")
                                    .foregroundColor(.cyan)
                                Text(strings.fansSection)
                                    .font(.headline)
                                Spacer()
                                Text(strings.sensorCount(fanSensors.count))
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            .disclosureHeader(isExpanded: $fansExpanded)
                        }
                    }
                }
                
                // 6. Voltages, Power & Current Section
                if !voltageSensors.isEmpty || !powerSensors.isEmpty || !currentSensors.isEmpty {
                    Section {
                        DisclosureGroup(isExpanded: $powerExpanded) {
                            ForEach(powerSensors) { sensor in
                                SensorRow(name: names[sensor.key, default: sensor.key], value: formatValue(sensor), icon: "bolt.circle")
                            }
                            ForEach(voltageSensors) { sensor in
                                SensorRow(name: names[sensor.key, default: sensor.key], value: formatValue(sensor), icon: "gauge.with.dots.needle.bottom.100percent")
                            }
                            ForEach(currentSensors) { sensor in
                                SensorRow(name: names[sensor.key, default: sensor.key], value: formatValue(sensor), icon: "waveform.path.ecg")
                            }
                        } label: {
                            HStack {
                                Image(systemName: "bolt.fill")
                                    .foregroundColor(.yellow)
                                Text(strings.powerSection)
                                    .font(.headline)
                                Spacer()
                                Text(strings.sensorCount(voltageSensors.count + powerSensors.count + currentSensors.count))
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            .disclosureHeader(isExpanded: $powerExpanded)
                        }
                    }
                }
                
                // 6b. The motherboard's voltages from its Super I/O chip
                // (kext 3.44.0); absent without one.
                // Its own view, so the readings changing each second redraw
                // only this group, not the whole page.
                SensorsBoardVoltagesGroup(language: l10n.language,
                                          isExpanded: $boardVoltagesExpanded)

                // 6c. The board's embedded controller (kext 3.48.0): the AIO
                // pump, the VRM, the chipset. Nothing on boards without one.
                SensorsBoardControllerGroup(language: l10n.language,
                                            isExpanded: $boardControllerExpanded)

                // 7. System & Airflow Section
                if !airSensors.isEmpty || !batterySensors.isEmpty || !boardInputs.isEmpty {
                    Section {
                        DisclosureGroup(isExpanded: $systemExpanded) {
                            ForEach(airSensors) { sensor in
                                SensorRow(name: names[sensor.key, default: sensor.key], value: formatValue(sensor), icon: "wind")
                            }
                            ForEach(boardInputs) { input in
                                SensorRow(name: input.name, value: formatTemp(Double(input.celsius)), icon: "thermometer.medium")
                            }
                            ForEach(batterySensors) { sensor in
                                SensorRow(name: names[sensor.key, default: sensor.key], value: formatValue(sensor), icon: "battery.100")
                            }
                            if !boardInputs.isEmpty {
                                Text(strings.boardInputsCaption)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        } label: {
                            HStack {
                                Image(systemName: "wind")
                                    .foregroundColor(.teal)
                                Text(strings.environmentSection)
                                    .font(.headline)
                                Spacer()
                                Text(strings.sensorCount(airSensors.count + batterySensors.count + boardInputs.count))
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            .disclosureHeader(isExpanded: $systemExpanded)
                        }
                    }
                }
            } else {
                Section(header: Text(strings.rawSection)) {
                    if smcDump.readings.isEmpty {
                        Text(strings.readingSMC)
                            .foregroundColor(.secondary)
                    } else {
                        let names = rowNames(smcDump.readings)
                        ForEach(smcDump.readings) { reading in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(names[reading.key, default: reading.key])
                                        .font(.system(.body, weight: .semibold))
                                    Text("\(reading.key) • \(strings.category(reading.category))")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                Text(formatValue(reading))
                                    .font(.system(.body, design: .monospaced))
                            }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        // The monitor client (a depth-counted panel client, so the popover
        // cannot wipe these needs) and the 1 s SMC sweep run only while the
        // page is on screen in a visible Settings window.
        .settingsPageActivity(.sensors, activate: {
            GPUSensorsService.shared.start()
            AMDGPUPerformanceService.shared.start()
            smcDump.rediscoverKeys()
            smcDump.refresh()
            BoardVoltageService.shared.refresh()
            boardTemperatures.refresh()
            BoardControllerService.shared.probe()
            loadTimer?.invalidate()
            let timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
                Task { @MainActor in
                    smcDump.refresh()
                    BoardVoltageService.shared.refresh()
                    boardTemperatures.refresh()
                }
            }
            timer.tolerance = 0.2
            loadTimer = timer
            syncBoardController()
        }, deactivate: {
            loadTimer?.invalidate()
            loadTimer = nil
            syncBoardController()
            GPUSensorsService.shared.stop()
            AMDGPUPerformanceService.shared.stop()
        })
        .onChange(of: boardControllerExpanded) { _, _ in syncBoardController() }
        .onChange(of: showRawSMCSensors) { _, _ in syncBoardController() }
        .sheet(isPresented: $showingCPUDetails) {
            VStack {
                HStack {
                    Spacer()
                    Button(strings.done) {
                        showingCPUDetails = false
                    }
                    .padding()
                }
                CPUDetailsView()
                    .frame(width: 500, height: 600)
            }
        }
    }
    
    @State private var cpuExpanded = true
    @State private var gpuExpanded = true
    @State private var gpuControlExpanded = true
    @State private var disksExpanded = false
    @State private var ramExpanded = false
    @State private var fansExpanded = false
    @State private var powerExpanded = false
    @State private var boardVoltagesExpanded = false
    @State private var boardControllerExpanded = false
    @State private var systemExpanded = false
    
    /// The board's controller is asked only while its values are in the page:
    /// with the group closed, or the raw list in its place, it rests.
    private func syncBoardController() {
        BoardControllerService.shared.setWatching(
            .sensorsPage, loadTimer != nil && boardControllerExpanded && !showRawSMCSensors)
    }

    /// Follows the app's temperature unit; the precise option adds one decimal.
    private func formatTemp(_ value: Double) -> String {
        Self.formatTemp(value, unitRaw: temperatureUnitRaw, precise: showPreciseTemperature)
    }

    static func formatTemp(_ value: Double, unitRaw: String, precise: Bool) -> String {
        let unit = TemperatureUnit(rawValue: unitRaw) ?? .celsius
        return precise
            ? MetricFormat.temperaturePrecise(value, unit: unit)
            : MetricFormat.temperature(value, unit: unit)
    }
    
    private func formatValue(_ sensor: SMCSensorReading) -> String {
        let key = sensor.key
        if key.hasPrefix("T") {
            return formatTemp(sensor.value)
        } else if key.hasPrefix("F") {
            return String(format: "%.0f RPM", sensor.value)
        } else if key.hasPrefix("V") {
            return MetricFormat.fixed(sensor.value, decimals: 3, unit: "V")
        } else if key.hasPrefix("P") {
            return MetricFormat.fixed(sensor.value, decimals: 2, unit: "W")
        } else if key.hasPrefix("I") {
            return MetricFormat.fixed(sensor.value, decimals: 2, unit: "A")
        }
        return String(format: "%.2f", locale: MetricFormat.locale, sensor.value)
    }
    
    private func rowNames(_ rows: [SMCSensorReading]) -> [String: String] {
        let s = strings, integratedGPUKey = intelIntegratedGPUKey
        return Self.distinctNames(rows.map {
            ($0.key, Self.sensorDisplayName(for: $0.key, strings: s, integratedGPUKey: integratedGPUKey))
        })
    }

    /// Two keys can have one name (TH0P and TH0D are both the first drive), and
    /// two rows that read the same look like two of the thing: those also say
    /// their key.
    static func distinctNames(_ rows: [(key: String, name: String)]) -> [String: String] {
        let uses = Dictionary(rows.map { ($0.name, 1) }, uniquingKeysWith: +)
        return Dictionary(rows.map { row in
            (row.key, uses[row.name] == 1 || row.name.contains(row.key) ? row.name : "\(row.name) (\(row.key))")
        }, uniquingKeysWith: { first, _ in first })
    }

    static func sensorDisplayName(for key: String, strings s: SensorStrings, integratedGPUKey: String?) -> String {
        if key == integratedGPUKey { return s.gpuTemperature }
        // TC<x>C and TC<x>c are one CCD each on AMD (TC0C = CCD 1) and one
        // core each on Intel (TC0C = core 1).
        if let unit = TemperatureSensorSelector.cpuUnitIndex(ofKey: key, platform: cpuPlatform) {
            return String(format: cpuPlatform == .intel ? s.coreFormat : s.ccdTempFormat, unit + 1)
        }

        switch key {
        case "TC0D", "TC0P": return s.cpuPackage
        case "TCCD", "TCCD1": return String(format: s.cpuCCDFormat, 1)
        case "TCCD2": return String(format: s.cpuCCDFormat, 2)
        case "TDS0": return String(format: s.cpuSocketFormat, 0)
        case "TDS1": return String(format: s.cpuSocketFormat, 1)
        case "Tp0D": return s.cpuVRM
        case "Te0D": return s.systemEnvironment
        case "Tf0D": return s.chipsetVRM
        case "TG0D", "TG0d": return s.gpuDie
        case "TG0P", "TG0p": return s.gpuProximity
        case "TG0H": return s.gpuHotspot
        case "TG0V", "TG0M": return s.gpuMemory
        case "TGDD": return s.gpuDisplayEngine
        case "TH0P", "TH0D": return String(format: s.ssdDriveFormat, 1)
        case "TH1P", "TH1D": return String(format: s.ssdDriveFormat, 2)
        case "TH2P", "TH2D": return String(format: s.ssdDriveFormat, 3)
        // TM0P and TM1P are not a module: Apple calls them "DIMM proximity",
        // the air around them. They read "RAM sensor (TM0P)" below.
        case "TM0S": return String(format: s.ramModuleFormat, 1)
        case "TM1S": return String(format: s.ramModuleFormat, 2)
        case "TA0P", "TA0S": return s.ambientIntake
        case "TA1P", "TA1S": return s.ambientExhaust
        case "TW0P": return s.pcieCard
        case "VC0C": return s.cpuCoreVoltageVCore
        case "VG0C": return s.gpuVoltage
        case "PC0C": return s.cpuPowerConsumed
        case "PG0C": return s.gpuPowerConsumed
        default:
            // FxAc / FxID: one Super I/O header each, x = 0-9, A-Z (the kext
            // publishes FNum + FxAc from 3.36.0; SMCSuperIO uses the same keys).
            if key.count == 4, key.hasPrefix("F"), key.hasSuffix("Ac") || key.hasSuffix("ID"),
               let fan = Int(String(key[key.index(key.startIndex, offsetBy: 1)]), radix: 36) {
                return String(format: s.fanSpeedFormat, fan + 1)
            }
            if key.hasPrefix("TC") { return String(format: s.cpuSensorFormat, key) }
            if key.hasPrefix("TG") { return String(format: s.gpuSensorFormat, key) }
            if key.hasPrefix("TH") { return String(format: s.ssdSensorFormat, key) }
            if key.hasPrefix("TM") { return String(format: s.ramSensorFormat, key) }
            if key.hasPrefix("TA") { return String(format: s.airSensorFormat, key) }
            if key.hasPrefix("F") { return String(format: s.fanSensorFormat, key) }
            if key.hasPrefix("V") { return String(format: s.voltageSensorFormat, key) }
            if key.hasPrefix("P") { return String(format: s.powerSensorFormat, key) }
            return key
        }
    }

    /// S2-T5: export the current SMC dump as CSV via a save panel (replaces
    /// the dead stub; the verification flow was never implemented and is gone).
    private func exportSensorDumpCSV() {
        let readings = smcDump.readings
        guard !readings.isEmpty else { return }
        
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "RyzenStatus-Sensors"
        panel.allowedContentTypes = [UTType.commaSeparatedText]
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        var csv = "Key,Value,Type,Category\n"
        for r in readings {
            let value = (r.value.isFinite)
                ? String(format: "%.4f", r.value)
                : ""
            csv += "\(r.key),\(value),\(r.type),\(r.category)\n"
        }
        try? csv.write(to: url, atomically: true, encoding: .utf8)
    }
    
    /// The kext publishes TCxC/TCxc once per CCD (Zen has no per-core
    /// temperature sensor), so this lists the CCDs it actually reports and
    /// never fills in rows for keys that do not exist.
    private func buildCPUSensors(from filteredReadings: [SMCSensorReading]) -> [SMCSensorReading] {
        var perCCD: [Int: SMCSensorReading] = [:]
        let igpu = intelIntegratedGPUKey
        for sensor in filteredReadings where sensor.key != igpu {
            let key = sensor.key
            if let unit = TemperatureSensorSelector.cpuUnitIndex(ofKey: key, platform: Self.cpuPlatform),
               perCCD[unit] == nil || key.last == "C" {
                perCCD[unit] = sensor
            }
        }
        return perCCD.keys.sorted().compactMap { perCCD[$0] }
    }
}

/// The two monitor facts the sensor list filters by.
struct SensorsMonitorFlags: Equatable {
    /// The kext reports GPU devices, so its readings replace the duplicate
    /// SMC die keys.
    var hasKextGPU: Bool
    /// The CPU section shows the kext's SVI2 core voltage, so VC0C would
    /// list it twice.
    var hasCoreVoltage: Bool

    init(_ snapshot: SystemSnapshot) {
        hasKextGPU = !snapshot.gpuDevices.isEmpty
        hasCoreVoltage = snapshot.cpuCoreVoltage != nil
    }
}

/// A sensor row the page has already named and formatted.
struct SensorsTextRow: Identifiable, Equatable {
    let id: String
    let name: String
    let value: String
}

/// Package temperature and power, and the SVI2 voltages, from the monitor.
private struct SensorsCPUMonitorRows: View {
    @ObservedObject private var monitor = SystemMonitor.shared
    @AppStorage(DefaultsKey.showPreciseTemperature) private var showPreciseTemperature = true
    @AppStorage(DefaultsKey.temperatureUnit) private var temperatureUnitRaw = TemperatureUnit.celsius.rawValue
    let strings: SensorStrings

    var body: some View {
        // A missing reading shows a dash, never 0 °C or 0 W.
        SensorRow(name: strings.cpuPackageTemp, value: monitor.snapshot.cpuTemperature.map(formatTemp) ?? "—", icon: "thermometer")
        SensorRow(name: strings.cpuPackagePower, value: monitor.snapshot.cpuPower.map { MetricFormat.fixed($0, decimals: 1, unit: "W") } ?? "—", icon: "bolt.fill")
        // SVI2 planes read by the kext (selector 59); Zen 4/5 report none.
        if let coreVolts = monitor.snapshot.cpuCoreVoltage {
            SensorRow(name: strings.cpuCoreVoltageSVI2, value: MetricFormat.fixed(coreVolts, decimals: 3, unit: "V"), icon: "bolt.horizontal")
        }
        if let socVolts = monitor.snapshot.cpuSocVoltage {
            SensorRow(name: strings.socVoltageSVI2, value: MetricFormat.fixed(socVolts, decimals: 3, unit: "V"), icon: "bolt.horizontal.circle")
        }
    }

    private func formatTemp(_ value: Double) -> String {
        SensorsView.formatTemp(value, unitRaw: temperatureUnitRaw, precise: showPreciseTemperature)
    }
}

/// The line under one CCD temperature: the average and highest clock of the
/// CCD's own cores, and "3D V-Cache" on the cache CCD of a two-CCD X3D part.
/// Nothing on Intel, or when the cores cannot be mapped to CCDs.
private struct SensorsCCDCaption: View {
    @ObservedObject private var monitor = SystemMonitor.shared
    let ccd: Int
    let ccdSensorCount: Int
    let clockFormat: String

    private static let cpuBrand = ProcessorModel.sysctlString(key: "machdep.cpu.brand_string")

    var body: some View {
        if let caption {
            Text(caption)
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }

    private var caption: String? {
        guard SensorsView.cpuPlatform != .intel else { return nil }
        let snapshot = monitor.snapshot
        let ccdCount = snapshot.ccdTemperatures.isEmpty ? ccdSensorCount : snapshot.ccdTemperatures.count
        let physical = snapshot.numPhysicalCores
        guard ccdCount > 0, physical > 0, ccd < ccdCount else { return nil }
        let clocks = AMDCCDTopology.clocks(
            physicalMHz: AMDCCDTopology.perPhysicalCore(snapshot.cores.map { Double($0.freqMHz) }, physicalCount: physical),
            ccdCount: ccdCount)
        let cache = AMDCCDTopology.cacheCCDs(
            brand: Self.cpuBrand,
            highestPerf: AMDCCDTopology.perPhysicalCore(ProcessorModel.shared.favoriteThreadsCache.scores, physicalCount: physical),
            ccdCount: ccdCount)
        return AMDCCDTopology.caption(for: ccd, clocks: clocks, cacheCCDs: cache, clockFormat: clockFormat)
    }
}

/// Per-core power from the kext's CORE_ENERGY_STAT counters (selector 60);
/// nothing on older kexts.
private struct SensorsCorePowerGrid: View {
    @ObservedObject private var monitor = SystemMonitor.shared
    let strings: SensorStrings

    var body: some View {
        let corePowers = monitor.snapshot.cpuCorePowers
        if !corePowers.isEmpty {
            Text(String(format: strings.corePowerFormat, corePowers.count,
                        MetricFormat.fixed(corePowers.reduce(0, +), decimals: 1, unit: "W")))
                .font(.caption)
                .foregroundColor(.secondary)
                .padding(.top, 4)
                .padding(.bottom, 2)

            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                ForEach(Array(corePowers.enumerated()), id: \.offset) { index, watts in
                    HStack {
                        Text(String(format: strings.coreFormat, index))
                            .font(.subheadline)
                        Spacer(minLength: 4)
                        Text(MetricFormat.fixed(watts, decimals: 2, unit: "W"))
                            .font(.system(.subheadline, design: .monospaced, weight: .semibold))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(Color.primary.opacity(0.04))
                    .cornerRadius(6)
                }
            }
            .padding(.vertical, 4)
        }
    }
}

/// The GPU section of the sensor list. It reads the monitor and
/// GPUSensors.kext itself, so their updates redraw this section alone and
/// not the whole SMC list around it.
private struct SensorsGPUSection: View {
    @ObservedObject private var monitor = SystemMonitor.shared
    @ObservedObject private var gpuSensorsService = GPUSensorsService.shared
    @AppStorage(DefaultsKey.showPreciseTemperature) private var showPreciseTemperature = true
    @AppStorage(DefaultsKey.temperatureUnit) private var temperatureUnitRaw = TemperatureUnit.celsius.rawValue
    @AppStorage(DefaultsKey.gpuTemperatureSource) private var gpuTemperatureSource = GPUTemperatureSource.hotspot.rawValue
    /// The SMC TGxx rows, named and formatted by the page.
    let smcRows: [SensorsTextRow]
    let strings: SensorStrings
    @Binding var isExpanded: Bool

    var body: some View {
        let hasKextGpu = !monitor.snapshot.gpuDevices.isEmpty
        // Extra readings from the optional GPUSensors.kext; empty without it.
        let gpuExtraRows = gpuSensorsService.reading?.rows(strings) ?? []
        // Without a GPUSensors reading, show the AMD GPUs read from their
        // IOAccelerator PerformanceStatistics, named by PCI device id. What
        // the driver does not give is the kext's value for the same card.
        let legacyReadings = gpuSensorsService.reading == nil
            ? monitor.snapshot.legacyGPUReadings.map { $0.filled(from: monitor.snapshot.gpuDevices) } : []
        // A GPU only the kext knows keeps its row beside them.
        let kextOnlyGPUs = AMDKextGPUCards.withoutReading(monitor.snapshot.gpuDevices, readings: legacyReadings)
        let showsFallback = legacyReadings.isEmpty && kextOnlyGPUs.isEmpty
        // Without kext GPU devices the generic GPU temperature is
        // PerformanceStatistics' Temperature(C) or the hottest SMC TG
        // key, which this platform's SMC plug-in fills from that same
        // value. GPUSensors names it: its hotspot takes the row's place,
        // labelled so, and the SMC keys keep their own rows below.
        let gpuHotspotRow = hasKextGpu ? nil : gpuExtraRows.first { $0.id == GPUSensorsRow.hotspotID }
        let gpuExtraShown = gpuHotspotRow == nil
            ? gpuExtraRows
            : gpuExtraRows.filter { $0.id != GPUSensorsRow.hotspotID }
        Section {
            DisclosureGroup(isExpanded: $isExpanded) {
                ForEach(legacyReadings) { reading in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Image(systemName: "display")
                                .foregroundColor(.orange)
                                .frame(width: 24)
                            Text(reading.displayName)
                                .font(.subheadline)
                            Spacer()
                        }
                        HStack {
                            Image(systemName: "thermometer.snowflake")
                                .frame(width: 24)
                                .foregroundColor(.secondary)
                            Text(reading.temperatureLabel(strings))
                            Spacer()
                            Text(reading.temperature.map(formatTemp) ?? "—")
                                .font(.system(.body, design: .monospaced))
                        }
                        if let power = reading.powerWatts {
                            HStack {
                                Image(systemName: "bolt")
                                    .frame(width: 24)
                                    .foregroundColor(.secondary)
                                Text(strings.power)
                                Spacer()
                                Text(MetricFormat.fixed(power, decimals: 1, unit: "W"))
                                    .font(.system(.body, design: .monospaced))
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
                // Kext GPU devices (selectors 27-30)
                ForEach(kextOnlyGPUs) { gpu in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Image(systemName: "display")
                                .foregroundColor(.orange)
                                .frame(width: 24)
                            Text(String(format: strings.gpuDeviceFormat, gpu.id))
                                .font(.subheadline)
                            Spacer()
                        }
                        HStack {
                            Image(systemName: "thermometer.snowflake")
                                .frame(width: 24)
                                .foregroundColor(.secondary)
                            Text(strings.temperature)
                            Spacer()
                            // The kext reports 0 for a reading it does not have.
                            Text(gpu.temperature > 0 ? formatTemp(gpu.temperature) : "—")
                                .font(.system(.body, design: .monospaced))
                        }
                        if gpu.supportsPower {
                            HStack {
                                Image(systemName: "bolt")
                                    .frame(width: 24)
                                    .foregroundColor(.secondary)
                                Text(strings.power)
                                Spacer()
                                Text(gpu.power > 0 ? MetricFormat.fixed(gpu.power, decimals: 1, unit: "W") : "—")
                                    .font(.system(.body, design: .monospaced))
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
                if showsFallback {
                    // Fallback: show monitor snapshot GPU data ONLY when no discrete kext devices detected
                    if let hotspot = gpuHotspotRow {
                        SensorRow(name: hotspot.label, value: gpuExtraText(hotspot), icon: gpuExtraIcon(hotspot.value))
                    } else if let temp = monitor.snapshot.gpuTemperature, temp > 0 {
                        SensorRow(name: strings.gpuTemperature, value: formatTemp(temp), icon: "thermometer.snowflake")
                    }
                    if let power = monitor.snapshot.gpuPower, power > 0 {
                        SensorRow(name: strings.gpuPower, value: MetricFormat.fixed(power, decimals: 1, unit: "W"), icon: "bolt")
                    }
                }
                ForEach(gpuExtraShown) { row in
                    SensorRow(name: row.label, value: gpuExtraText(row), icon: gpuExtraIcon(row.value))
                }
                // The card's own fan, as its driver reports it; it cannot be set from macOS.
                if let fan = monitor.snapshot.gpuFan, fan > 0 {
                    SensorRow(name: FeatureStrings.notchCapsuleCenter(L10n.shared.language).fanSpeed,
                              value: String(format: "%.0f RPM", fan), icon: "fanblades")
                }

                // Supplemental SMC TGxx sensors (Hotspot, VRAM, or fallback die)
                ForEach(smcRows) { row in
                    SensorRow(name: row.name, value: row.value, icon: "thermometer.snowflake")
                }
                if !gpuExtraRows.isEmpty {
                    Text(strings.gpuSensorsSource)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                // The menu bar, the island and the panel card follow
                // this choice; it only exists with GPUSensors.kext.
                if gpuSensorsService.isPresent || gpuTemperatureSource != GPUTemperatureSource.hotspot.rawValue {
                    SensorsGPUSourcePicker(title: strings.gpuTemperatureSource,
                                           hotspot: strings.gpuSourceHotspot,
                                           edge: strings.gpuSourceEdge,
                                           memory: strings.gpuSourceMemory)
                        .equatable()
                        .padding(.top, 4)
                    Text(strings.gpuTemperatureSourceHelp)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            } label: {
                HStack {
                    Image(systemName: "display")
                        .foregroundColor(.orange)
                    Text(strings.gpuSection)
                        .font(.headline)
                    Spacer()
                    let fanCount = (monitor.snapshot.gpuFan ?? 0) > 0 ? 1 : 0
                    let fallbackTemperatureCount = (gpuHotspotRow != nil || monitor.snapshot.gpuTemperature != nil) ? 1 : 0
                    let legacyRowCount = legacyReadings.reduce(0) { $0 + 1 + ($1.powerWatts != nil ? 1 : 0) }
                    let totalGpuCount = fanCount + gpuExtraShown.count + legacyRowCount + kextOnlyGPUs.count
                        + smcRows.count + (showsFallback ? fallbackTemperatureCount : 0)
                    Text(strings.sensorCount(totalGpuCount))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .disclosureHeader(isExpanded: $isExpanded)
            }
        }
    }

    private func formatTemp(_ value: Double) -> String {
        SensorsView.formatTemp(value, unitRaw: temperatureUnitRaw, precise: showPreciseTemperature)
    }

    private func gpuExtraText(_ row: GPUSensorsRow) -> String {
        if case .temperature(let celsius) = row.value { return formatTemp(celsius) }
        return GPUSensorsRow.text(row.value, strings: strings) ?? "—"
    }

    private func gpuExtraIcon(_ value: GPUSensorsRow.Value) -> String {
        switch value {
        case .temperature: return "thermometer.snowflake"
        case .volts: return "bolt.horizontal"
        case .percent: return "memorychip"
        case .megahertz: return "speedometer"
        case .throttle: return "gauge.with.dots.needle.33percent"
        case .pcie: return "point.3.connected.trianglepath.dotted"
        }
    }
}

/// What GPUSensors.kext's GPU control reports (0.3.0+), read only.
/// The GPU temperature source choice, apart from the live rows around it.
/// Its inputs are fixed text and the stored choice, so a tick that changes
/// the GPU readings leaves it alone. The segmented control asks SwiftUI for
/// its baseline on each layout; at its ideal size it is measured once
/// instead of against every width the row proposes.
/// Settings > Sensors: the motherboard's voltages group. It observes the
/// voltage service itself, so a new reading redraws only this group.
private struct SensorsBoardVoltagesGroup: View {
    let language: AppLanguage
    @Binding var isExpanded: Bool
    @ObservedObject private var boardVoltages = BoardVoltageService.shared
    @AppStorage(DefaultsKey.boardVoltageProfile) private var choice = BoardVoltageChoice.automatic

    var body: some View {
        if let reading = boardVoltages.reading, !reading.inputs.isEmpty {
            BoardVoltagesSection(reading: reading,
                                 strings: FeatureStrings.boardVoltages(language),
                                 sensorCount: FeatureStrings.sensors(language).sensorCount,
                                 choice: $choice,
                                 isExpanded: $isExpanded)
        }
    }
}

/// Settings > Sensors: the board controller's group, redrawn by itself.
private struct SensorsBoardControllerGroup: View {
    let language: AppLanguage
    @Binding var isExpanded: Bool
    @ObservedObject private var controller = BoardControllerService.shared
    @AppStorage(DefaultsKey.temperatureUnit) private var temperatureUnitRaw = TemperatureUnit.celsius.rawValue

    var body: some View {
        if let reading = controller.reading {
            BoardControllerSection(reading: reading,
                                   strings: FeatureStrings.boardController(language),
                                   unit: TemperatureUnit(rawValue: temperatureUnitRaw) ?? .celsius,
                                   sensorCount: FeatureStrings.sensors(language).sensorCount,
                                   isExpanded: $isExpanded)
        }
    }
}

private struct SensorsGPUSourcePicker: View, Equatable {
    let title: String
    let hotspot: String
    let edge: String
    let memory: String
    @AppStorage(DefaultsKey.gpuTemperatureSource) private var source = GPUTemperatureSource.hotspot.rawValue

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.title == rhs.title && lhs.hotspot == rhs.hotspot && lhs.edge == rhs.edge && lhs.memory == rhs.memory
    }

    var body: some View {
        Picker(title, selection: $source) {
            Text(hotspot).tag(GPUTemperatureSource.hotspot.rawValue)
            Text(edge).tag(GPUTemperatureSource.edge.rawValue)
            Text(memory).tag(GPUTemperatureSource.memory.rawValue)
        }
        .pickerStyle(.segmented)
        .fixedSize()
    }
}

private struct SensorsGPUControlSection: View {
    @ObservedObject private var gpuSensorsService = GPUSensorsService.shared
    let language: AppLanguage
    @Binding var isExpanded: Bool

    var body: some View {
        if let control = gpuSensorsService.control {
            GPUControlSection(status: control,
                              strings: FeatureStrings.gpuControl(language),
                              isExpanded: $isExpanded)
        }
    }
}

struct SensorRow: View {
    let name: String
    let value: String
    let icon: String
    
    var body: some View {
        HStack {
            Image(systemName: icon)
                .frame(width: 24)
                .foregroundColor(.secondary)
            Text(name)
            Spacer()
            Text(value)
                .font(.system(.body, design: .monospaced))
        }
    }
}
