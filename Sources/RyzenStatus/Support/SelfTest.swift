// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import IOKit.pwr_mgt

/// Quick subsystem check, run with `RyzenStatus --selftest`.
/// Core capabilities fail the test; hardware-dependent readings only warn.
enum SelfTest {
    static func runAndExit() -> Never {
        var passed: [String] = []
        var skipped: [String] = []
        var warnings: [String] = []
        var failures: [String] = []

        var assertionID = IOPMAssertionID(0)
        let result = IOPMAssertionCreateWithName("PreventUserIdleSystemSleep" as CFString,
                                                 IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                 "RyzenStatus selftest" as CFString,
                                                 &assertionID)
        if result == kIOReturnSuccess {
            IOPMAssertionRelease(assertionID)
            passed.append("power assertion")
        } else {
            failures.append("power assertion (\(result))")
        }

        if let memory = SystemInfo.memoryUsage() {
            if memory.total == 0 || memory.used > memory.total || memory.appUsed > memory.total
                || memory.compressed > memory.total || memory.cached > memory.total {
                failures.append("memory bounds")
            } else if memory.used == 0 {
                // Virtualized hosts can transiently report every page as
                // speculative or purgeable while idle; treat as warning.
                warnings.append("memory reading (virtualized host reported 0 used bytes)")
            } else {
                passed.append("memory bounds (\(memory.total / (1024 * 1024 * 1024)) GB total)")
            }
        } else {
            failures.append("memory reading")
        }

        if let battery = SystemInfo.batterySnapshot() {
            passed.append("battery snapshot (\(battery.percent)%)")
        } else {
            skipped.append("battery snapshot (desktop Mac without battery)")
        }

        if let uptime = SystemInfo.wallClockUptimeSeconds() {
            passed.append("uptime reading (\(Int(uptime)) s)")
        } else {
            failures.append("uptime reading")
        }

        if let smc = SMCClient() {
            let keys = smc.keys { $0.hasPrefix("Tp") || $0.hasPrefix("Te") || $0.hasPrefix("Tg") }
            if keys.isEmpty {
                skipped.append("AppleSMC temperature keys (none exposed by SMC)")
            } else if keys.compactMap({ smc.readValue($0) }).isEmpty {
                warnings.append("AppleSMC temperature keys found but unreadable on this host")
            } else {
                passed.append("AppleSMC temperature keys")
            }
        } else {
            skipped.append("AppleSMC (unavailable on AMD Hackintosh / host)")
        }

        // Network counters should be readable and never run backwards.
        let net1 = NetworkSampler.readCounters()
        let net2 = NetworkSampler.readCounters()
        if let net1, let net2 {
            if net2.received < net1.received || net2.sent < net1.sent {
                failures.append("network counters decreased")
            } else {
                passed.append("network counters")
            }
        } else {
            skipped.append("network counters unavailable")
        }

        let diskCounters = DiskSampler.readCounters()
        let disks = DiskSampler().sample(now: ProcessInfo.processInfo.systemUptime)
        if diskCounters.isEmpty {
            skipped.append("disk counters unavailable")
        } else {
            passed.append("disk counters")
        }
        if disks.isEmpty {
            skipped.append("no mounted disk volumes found")
        } else {
            passed.append("mounted disk volumes (\(disks.devices.count) volumes)")
        }

        // Power: laptops report battery/adapter flow; some desktops report nothing.
        if PowerSampler(smc: SMCClient()).sample().isEmpty {
            skipped.append("power metrics (unavailable on desktop Mac)")
        } else {
            passed.append("power metrics")
        }

        UserDefaults.standard.set("ok", forKey: "selftest")
        if UserDefaults.standard.string(forKey: "selftest") != "ok" {
            failures.append("UserDefaults")
        } else {
            passed.append("UserDefaults round-trip")
        }
        UserDefaults.standard.removeObject(forKey: "selftest")

        var glyphsValid = true
        for style in KeepAwakeActiveIcon.allCases {
            guard let image = BlackHoleGlyph.activeImage(style: style, tint: .orange) else {
                failures.append("Keep Awake icon \(style.rawValue)")
                glyphsValid = false
                continue
            }
            if image.size != NSSize(width: 20, height: 14) {
                failures.append("Keep Awake icon size \(style.rawValue)")
                glyphsValid = false
            }
        }
        if glyphsValid {
            passed.append("Keep Awake icon glyphs (\(KeepAwakeActiveIcon.allCases.count) styles)")
        }

        // AMD fan safety pure invariants verification
        let safeFloorValid = AMDFanSafety.clampManualPWM(0) == 40
        let guardTripValid = AMDFanSafety.effectiveManualPWM(userPWM: 50, currentTemp: 90.0) == 200
        let tempValidationValid = AMDFanSafety.isTempValid(50.0) && !AMDFanSafety.isTempValid(Double.nan)
        if safeFloorValid && guardTripValid && tempValidationValid {
            passed.append("AMDFanSafety pure invariants (hardware safety floor, thermal guard, temp validator)")
        } else {
            failures.append("AMDFanSafety pure invariants mismatch")
        }

        // AMD kext telemetry probe
        if ProcessorModel.shared.isConnected {
            passed.append("AMD kext connection (AMDRyzenCPUPowerManagement active)")
        } else {
            skipped.append("AMD kext connection (kext not loaded on this host)")
        }

        print("SELFTEST REPORT: \(passed.count) passed, \(skipped.count) skipped (hardware/platform dependent), \(warnings.count) warnings, \(failures.count) failures")
        for item in passed {
            print("  ✓ [PASS] \(item)")
        }
        for item in skipped {
            print("  ⚠ [SKIP] \(item)")
        }
        for item in warnings {
            print("  ! [WARN] \(item)")
        }

        if failures.isEmpty {
            print("SELFTEST OK")
            exit(0)
        } else {
            for item in failures {
                print("  ✗ [FAIL] \(item)")
            }
            print("SELFTEST FAILED: \(failures.joined(separator: ", "))")
            exit(1)
        }
    }
}

/// Prints every temperature sensor the monitor would consider, with its
/// classification. Run with `RyzenStatus --sensors`; handy when porting
/// the sensor mapping to a new chip generation.
enum SensorDump {
    static func runAndExit() -> Never {
        // The AMD kext is the primary sensor source on this platform, so
        // it is dumped first and unconditionally. Previously this command only
        // read AppleSMC Tp/Te/Tg keys, which VirtualSMC does not populate on an
        // AMD system — so `--sensors` printed nothing but its header on exactly
        // the hardware the app targets.
        printAMDTelemetry()
        printGPUSensors()
        printAwdl()

        // AppleSMC section. Non-fatal now: its absence must not suppress the AMD
        // dump above (the old `exit(1)` did precisely that).
        guard let smc = SMCClient() else {
            print("")
            print("AppleSMC unavailable — no SMC temperature keys to dump")
            exit(0)
        }
        let cpuPlatform = TemperatureSensorSelector.currentPlatform()
        // Intel CPUs publish their temperatures as TC keys (TCxC per core,
        // TC0P/TC0E/TC0F/TC0D for the package and TCGC for an integrated GPU).
        let keys = smc.keys { name in
            name.hasPrefix("Tp") || name.hasPrefix("Te") || name.hasPrefix("Tg")
                || (cpuPlatform == .intel && name.hasPrefix("TC"))
                || name.range(of: "^TB[0-9]T$", options: .regularExpression) != nil
        }
        let intelGPUKey = cpuPlatform == .intel
            ? TemperatureSensorSelector.intelIntegratedGPUKey(in: Set(keys.map(\.name))) : nil
        let hasCPUCoreSet = TemperatureSensorSelector.hasCPUCoreSet(platform: cpuPlatform)
        print("")
        print("== AppleSMC temperature keys ==")
        print("component    key   type   °C")
        for key in keys.sorted(by: { $0.name < $1.name }) {
            guard let value = smc.readValue(key), value > 1, value < 125 else { continue }
            let component: String
            if key.name.hasPrefix("TB") {
                component = "battery"
            } else if key.name.hasPrefix("Tg") || key.name == intelGPUKey {
                component = "gpu"
            } else if hasCPUCoreSet {
                component = TemperatureSensorSelector.isCPUCoreKey(key.name, platform: cpuPlatform) ? "cpu-core" : "cpu-aux"
            } else {
                component = "cpu"
            }
            print(String(format: "%-11@  %@  %@  %6.2f",
                         component as NSString, key.name, key.dataType, value))
        }
        exit(0)
    }

    /// The optional GPUSensors.kext readings, raw. Prints nothing without the
    /// kext, so the dump stays as it was on every other Mac.
    private static func printGPUSensors() {
        guard let reading = GPUSensorsService.readOnce() else { return }
        print("")
        print("== GPUSensors.kext (\(GPUSensorsReading.serviceClass)) ==")
        for name in reading.values.keys.sorted() {
            let value = reading.values[name] ?? 0
            let unit = reading.units[name] ?? ""
            let padded = name.padding(toLength: max(name.count, 26), withPad: " ", startingAt: 0)
            print(padded + String(format: " %8.0f ", value) + unit)
        }
    }

    /// The AWDL numbers a Wi-Fi driver that reports them publishes. Prints
    /// nothing without them.
    private static func printAwdl() {
        guard let activity = AwdlActivityService.readOnce() else { return }
        print("")
        print("== AWDL (\(AwdlActivity.interfaceClass)) ==")
        print("\(AwdlActivity.peersKey)    \(activity.peers)")
        print("\(AwdlActivity.channelKey)  \(activity.channel)")
        if let led = activity.led { print("\(AwdlActivity.ledKey)          \(led.rawValue)") }
    }

    /// Dumps the AMD kext's own telemetry — the authoritative sensor
    /// source on this platform. Everything here is `nonisolated` on
    /// ProcessorModel, so it is safe to call from this pre-NSApplication path.
    private static func printAMDTelemetry() {
        print("== AMD kext telemetry (AMDRyzenCPUPowerManagement) ==")

        guard ProcessorModel.shared.isConnected else {
            print("kext not loaded — no AMD telemetry available")
            print("  (expected on Intel/Apple Silicon, or if the kext failed to load)")
            return
        }

        guard let packet = ProcessorModel.shared.getTelemetry() else {
            print("kext connected but selector 100 returned no packet")
            print("  (privilege denied, or the kext's sampling timer has not run yet)")
            return
        }

        print(String(format: "package      power   %8.2f W", packet.packagePowerW))
        print(String(format: "package      temp    %8.2f °C", packet.packageTempC))
        print("logical cores        \(packet.numLogicalCores)")
        print("CCD count            \(packet.ccdCount)")

        let ccdCount = Int(packet.ccdCount)
        if ccdCount > 0 {
            for i in 0..<min(ccdCount, packet.ccdTemperatures.count) {
                let t = packet.ccdTemperatures[i]
                guard t > 0 else { continue }
                print(String(format: "ccd%-2d        temp    %8.2f °C", i, t))
            }
        }

        // Selector 100 reports coreFrequenciesMHz[] in XNU's thread-adjacent
        // order (0,1 = core 0; 2,3 = core 1; ...), matching selectors 21/32/33
        // and host_processor_info. Show one line per physical core using the
        // busier/primary reading, and note the sibling clock when it differs.
        let logicalCount = Int(packet.numLogicalCores)
        let physicalCount = Int(ProcessorModel.sysctlInt64(key: "hw.physicalcpu"))
        let smtActive = physicalCount > 0 && logicalCount == physicalCount * 2
        let coreCount = smtActive ? physicalCount : logicalCount
        if smtActive {
            print("SMT                  on (\(logicalCount) threads / \(physicalCount) cores — thread-adjacent order)")
        }
        if coreCount > 0 {
            var printed = 0
            for core in 0..<coreCount {
                let t0Idx = smtActive ? core * 2 : core
                let t1Idx = smtActive ? core * 2 + 1 : -1
                guard t0Idx < packet.coreFrequenciesMHz.count else { break }
                let mhz0 = packet.coreFrequenciesMHz[t0Idx]
                let mhz1 = (t1Idx >= 0 && t1Idx < packet.coreFrequenciesMHz.count) ? packet.coreFrequenciesMHz[t1Idx] : 0
                let best = max(mhz0, mhz1)
                guard best > 0 else { continue }
                if mhz0 > 0 && mhz1 > 0 && abs(mhz0 - mhz1) >= 25 {
                    print(String(format: "core%-2d       clock   %8.0f MHz  (T0 %.0f / T1 %.0f)", core, best, mhz0, mhz1))
                } else {
                    print(String(format: "core%-2d       clock   %8.0f MHz", core, best))
                }
                printed += 1
            }
            if printed == 0 {
                print("core clocks          none reported")
            }
        }

        let caps = ProcessorModel.shared.kernelGetScalars(count: 7, selector: 62)
        if !caps.isEmpty {
            let bits = caps[0]
            let fast = (bits & (1 << 14)) != 0
            let req2 = (bits & (1 << 15)) != 0
            if fast || req2 || caps.count >= 7 {
                let floorVal = caps.count >= 6 ? caps[5] : 0
                let floorCnt = caps.count >= 7 ? caps[6] : 0
                print(String(format: "CPPC extra           fast=%@ req2=%@ floor=%llu cnt=%llu",
                             (fast ? "yes" : "no") as NSString,
                             (req2 ? "yes" : "no") as NSString,
                             floorVal, floorCnt))
            }
        }

        if let moboTemps = ProcessorModel.shared.getSuperIOTemperatures() {
            let validTemps = moboTemps.filter { $0.celsius != nil }
            if !validTemps.isEmpty {
                print("board temps          \(validTemps.count) sensor(s)")
                for ch in validTemps {
                    if let c = ch.celsius {
                        let note = ch.isDuplicate ? "  [dup]" : (c <= 3.0 ? "  [unwired?]" : "")
                        print(String(format: "  %-10@ temp    %8.1f °C%@", ch.name as NSString, c, note as NSString))
                    }
                }
            }
        }

        let rst = ProcessorModel.shared.kernelGetScalars(count: 3, selector: AMDKextSelector.fchResetStatus.id)
        if rst.count >= 3 && rst[2] != 0 {
            let val = UInt32(truncatingIfNeeded: rst[0])
            let wdtEn = (rst[1] & 0xFF) != 0
            let wdtCtrl = UInt8(truncatingIfNeeded: (rst[1] >> 8) & 0xFF)
            let names: [(Int, String)] = [
                (0, "THERMTRIP"), (1, "PWRBTN_4S"), (2, "SHUTDOWN_PIN"), (4, "ASF_PWROFF"),
                (9, "CPU_THERM_LIMIT"), (16, "SYS_RST"), (17, "PCI_RST"),
                (18, "CF9_0x4"), (19, "CF9_0x6"), (20, "CF9_0xE"),
                (21, "ACPI_TRANS"), (22, "KB_RST"), (23, "CPU_SHUTDOWN"),
                (24, "FAIL_BOOT_TMR"), (25, "HW_WDT"), (26, "ASF_RST"),
                (27, "SYNC_FLOOD"), (29, "FCH_MP1_FAIL"), (30, "PARITY"), (31, "SW_SYNC_FLOOD"),
            ]
            let hits = names.compactMap { (bit, label) in (val & (1 << bit)) != 0 ? label : nil }
            let reason = hits.isEmpty ? "none" : hits.joined(separator: ",")
            print(String(format: "FCH reset reason     0x%08x [%@]  WDT=%@",
                         val, reason as NSString,
                         (wdtEn ? String(format: "en(ctrl=0x%02x)", wdtCtrl) : "off") as NSString))
        }

        let smb = ProcessorModel.shared.kernelGetScalars(count: 2, selector: AMDKextSelector.dimmSMBusInfo.id)
        if smb.count >= 2 && (smb[0] & 0xFF) != 0 {
            let s0 = smb[0], s1 = smb[1]
            let enabled = ((s0 >> 8) & 0xFF) != 0
            let mmio = ((s0 >> 16) & 0xFF) != 0
            let rev = (s0 >> 24) & 0xFF
            let dev = (s0 >> 32) & 0xFFFF
            let smba = (s0 >> 48) & 0xFFFF
            let spdMask = s1 & 0xFF
            let tsMask = (s1 >> 8) & 0xFF
            let ddrType = (s1 >> 16) & 0xFF
            let jc42 = (s1 >> 24) & 0xFF
            let spd5118 = (s1 >> 32) & 0xFF
            let semTO = (s1 >> 40) & 0xFF
            let ddrLabel = ddrType == 0x12 ? "DDR5" : (ddrType == 0x0C ? "DDR4" : "none")
            print(String(format: "SMBus                1022:%04llx rev 0x%02llx @ 0x%04llx (%@, en=%@) %@ spd=0x%02llx ts=0x%02llx jc42=%llu spd5118=%llu semTO=%llu",
                         dev, rev, smba, (mmio ? "MMIO" : "PIO") as NSString,
                         (enabled ? "yes" : "no") as NSString, ddrLabel as NSString,
                         spdMask, tsMask, jc42, spd5118, semTO))
        }

        if let dimmTemps = ProcessorModel.shared.getDIMMTemperatures() {
            let validDimms = dimmTemps.filter { $0.celsius != nil }
            if !validDimms.isEmpty {
                print("dimm temps           \(validDimms.count) sensor(s)")
                for ch in validDimms {
                    if let c = ch.celsius {
                        print(String(format: "  %-20@ %6.1f °C  (port %d)%@",
                                     ch.name as NSString, c, Int(ch.port),
                                     (ch.alarmCrit ? "  [CRIT]" : "") as NSString))
                    }
                }
            }
        }

        let fans = ProcessorModel.shared.getFans(includeNames: true)
        if fans.isEmpty {
            print("fans                 none detected (SuperIO not initialised?)")
        } else {
            for fan in fans {
                let pct = (Double(fan.throttle) / 255.0) * 100.0
                print(String(format: "fan%-2d  %-12@  %5d RPM  pwm %3d (%5.1f%%)%@",
                             fan.id, fan.name as NSString, Int(fan.rpm),
                             Int(fan.throttle), pct,
                             (fan.rpmValid ? "" : "  [tach unreliable]") as NSString))
            }
        }
    }
}
