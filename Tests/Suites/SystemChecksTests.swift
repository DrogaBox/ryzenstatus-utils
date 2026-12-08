// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// The USB port map, audio and sleep checks of the Hardware Validation page,
/// fed with recorded `ioreg -a`, `kmutil showloaded`, `system_profiler` and
/// `pmset` output (Tests/Fixtures/SystemChecks/README.md), plus the empty and
/// broken cases built from them.
enum SystemChecksTests {
    static func run(_ suite: TestSuite) {
        usbRecordedMap(suite)
        usbBrokenMaps(suite)
        usbEmptyAndUnreadable(suite)
        audioRecordedMachine(suite)
        audioWithoutDriver(suite)
        audioDriverStates(suite)
        audioDetails(suite)
        sleepRecordedLog(suite)
        sleepSyntheticLog(suite)
        sleepEmptyAndBroken(suite)
        sleepParsing(suite)
        translations(suite)
    }

    // MARK: - Fixtures

    private static let folder = FileManager.default.currentDirectoryPath + "/Tests/Fixtures/SystemChecks/"

    private static func data(_ name: String) -> Data? {
        FileManager.default.contents(atPath: folder + name)
    }

    private static func text(_ name: String) -> String {
        data(name).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    private static func nodes(_ name: String) -> [[String: Any]] {
        guard let data = data(name),
              let list = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [[String: Any]] else {
            return []
        }
        return list
    }

    /// `kmutil showloaded` rows: "… com.vendor.Name (1.2.3) UUID <…>".
    private static func kmutil(_ output: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in output.split(separator: "\n") {
            let words = line.split(separator: " ", omittingEmptySubsequences: true)
            guard let index = words.firstIndex(where: { $0.hasPrefix("(") && $0.hasSuffix(")") }), index > 0 else { continue }
            result[String(words[index - 1])] = String(words[index].dropFirst().dropLast())
        }
        return result
    }

    /// `system_profiler SPAudioDataType -json` items as CoreAudio devices.
    private static func audioDevices(_ name: String) -> [AudioPathDiagnostics.Device] {
        guard let data = data(name),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sections = root["SPAudioDataType"] as? [[String: Any]],
              let items = sections.first?["_items"] as? [[String: Any]] else { return [] }
        return items.map { item in
            let transport: AudioPathDiagnostics.Transport
            switch item["coreaudio_device_transport"] as? String ?? "" {
            case "coreaudio_device_type_builtin": transport = .builtIn
            case "coreaudio_device_type_usb": transport = .usb
            case "coreaudio_device_type_displayport": transport = .displayPort
            case "coreaudio_device_type_hdmi": transport = .hdmi
            case "coreaudio_device_type_virtual": transport = .virtual
            case "coreaudio_device_type_bluetooth": transport = .bluetooth
            default: transport = .unknown
            }
            return AudioPathDiagnostics.Device(name: item["_name"] as? String ?? "",
                                               manufacturer: item["coreaudio_device_manufacturer"] as? String ?? "",
                                               transport: transport,
                                               outputChannels: item["coreaudio_device_output"] as? Int ?? 0,
                                               inputChannels: item["coreaudio_device_input"] as? Int ?? 0,
                                               isDefaultOutput: item["coreaudio_default_audio_output_device"] as? String == "spaudio_yes")
        }
    }

    private static func recordedAudioInput() -> AudioPathDiagnostics.Input {
        var input = AudioPathDiagnostics.Input(loadedKexts: kmutil(text("kmutil-showloaded-tahoe.txt")), osMajor: 26)
        input.controller = nodes("audio-hdef.plist").first.map(AudioPathDiagnostics.controller(from:))
        let drivers = nodes("audio-hdauniversal-devices.plist")
        for node in drivers {
            let role = node["HDAUniversalControllerRoleDetail"] as? String
            if role == nil || role == "AnalogHDEF" { input.attachedClasses.insert(node["IOObjectClass"] as? String ?? "") }
        }
        let engine = AudioPathDiagnostics.analogEngine(fromDriverNodes: drivers)
        input.analogEngineName = engine.name
        input.codecID = engine.codecID
        input.bootArgs = "keepsyms=1 alcid=7 debug=0x100"
        input.devices = audioDevices("audio-spaudio-usb-dp.json")
        return input
    }

    private static func date(_ text: String) -> Date {
        SleepWakeDiagnostics.timestamp(Substring(text).utf8)!
    }

    // MARK: - USB

    private static func usbRecordedMap(_ suite: TestSuite) {
        let controllers = USBMapDiagnostics.controllers(fromRegistryNodes: nodes("usb-tahoe-usbtoolbox.plist"))
        let kexts = kmutil(text("kmutil-showloaded-tahoe.txt"))
        suite.expect(kexts["com.dhinakg.USBToolBox.kext"] == "1.2.0" && kexts["org.olarila.driver.HDAUniversal"] == "1.0.46",
                     "the kmutil fixture reads bundle IDs and versions")
        suite.expect(controllers.map(\.name) == ["PTXH", "AS43", "XHC0"], "three XHCI controllers in the fixture")
        let report = USBMapDiagnostics.evaluate(controllers: controllers, loadedKexts: kexts, osMajor: 26)
        suite.expect(report.summary == .good(controllers: 3) && report.level == .good,
                     "the recorded USBToolBox map is good (got \(report.summary))")
        suite.expect(report.mapKexts == [.init(name: "USBToolBox", bundleID: "com.dhinakg.USBToolBox.kext", version: "1.2.0")],
                     "the map kext is USBToolBox 1.2.0")
        let ptxh = report.controllers[0]
        suite.expect(ptxh.mappedCount == 12 && ptxh.controller.portCount == 22 && ptxh.keySet == .both,
                     "PTXH maps 12 of its 22 ports with both key sets")
        suite.expect(ptxh.controller.sleepCurrentLimit == 2100 && ptxh.controller.wakeCurrentLimit == 2100,
                     "PTXH has the 2100 mA USBX limits")
        suite.expect(ptxh.controller.utbVersion == "REL-Jun 13 2025-15:09:49", "UTB Version comes from the PCI parent")
        suite.expect(ptxh.controller.devices.contains(.init(name: "SB Omni Surround 5.1", portName: "HS03")),
                     "devices are placed by port name")
        suite.expect(report.controllers.map(\.controller.devices.count) == [3, 2, 4], "nine attached devices")
        suite.expect(ptxh.controller.ports?.first?.name == "SS01" && ptxh.controller.ports?.last?.name == "HS09",
                     "ports list SS before HS, by number")
        // Port numbers differ from ioreg's locationID; only names are compared.
        suite.expect(ptxh.controller.ports?.first(where: { $0.name == "HS01" })?.number == 13,
                     "map numbers are kept as the firmware gave them")
        let as43 = report.controllers[1].controller
        suite.expect(as43.ports?.first(where: { $0.name == "SS01" })?.connector == 9,
                     "AS43 SS01 is a USB-C port with a switch")
    }

    private static func usbBrokenMaps(_ suite: TestSuite) {
        let recorded = USBMapDiagnostics.controllers(fromRegistryNodes: nodes("usb-tahoe-usbtoolbox.plist"))
        let kexts = kmutil(text("kmutil-showloaded-tahoe.txt"))

        // A map made for an earlier macOS: no usb-port-type / usb-port-number.
        var legacy = recorded
        legacy[0].ports = legacy[0].ports?.map {
            .init(name: $0.name, connector: $0.connector, number: $0.number,
                  hasLegacyKeys: true, hasCurrentKeys: false, hasPortNumber: false)
        }
        let onTahoe = USBMapDiagnostics.evaluate(controllers: legacy, loadedKexts: kexts, osMajor: 26)
        if case .worst("PTXH", .missingPortNumber(let ports)) = onTahoe.summary {
            suite.expect(ports.count == 12 && onTahoe.level == .problem, "macOS 26: every PTXH port lacks usb-port-number")
        } else {
            suite.expect(false, "macOS 26: an old-format map is a problem (got \(onTahoe.summary))")
        }
        let onSequoia = USBMapDiagnostics.evaluate(controllers: legacy, loadedKexts: kexts, osMajor: 15)
        suite.expect(onSequoia.level == .good && onSequoia.controllers[0].findings == [.legacyKeysOnly],
                     "macOS 15: the same map is only noted")

        var newOnly = recorded
        newOnly[1].ports = newOnly[1].ports?.map {
            .init(name: $0.name, connector: $0.connector, number: $0.number,
                  hasLegacyKeys: false, hasCurrentKeys: true, hasPortNumber: true)
        }
        let newReport = USBMapDiagnostics.evaluate(controllers: newOnly, loadedKexts: kexts, osMajor: 26)
        suite.expect(newReport.level == .good && newReport.controllers[1].findings == [.currentKeysOnly],
                     "a map with only the new names is information, not a fault")

        var missing = recorded
        missing[0].ports = nil
        let noMap = USBMapDiagnostics.evaluate(controllers: missing, loadedKexts: kexts, osMajor: 26)
        suite.expect(noMap.summary == .worst(controller: "PTXH", finding: .noMap), "a controller with no ports dictionary")

        var none = recorded
        for index in none.indices { none[index].ports = nil }
        let notMatching = USBMapDiagnostics.evaluate(controllers: none, loadedKexts: kexts, osMajor: 26)
        if case .mapNotMatching(let kexts) = notMatching.summary {
            suite.expect(kexts.first?.name == "USBToolBox", "map kext loaded and nothing applied: not matching")
        } else {
            suite.expect(false, "map kext loaded and nothing applied (got \(notMatching.summary))")
        }
        let nothingLoaded = USBMapDiagnostics.evaluate(controllers: none, loadedKexts: [:], osMajor: 26)
        suite.expect(nothingLoaded.level == .problem && nothingLoaded.mapKexts.isEmpty,
                     "no map at all is a problem on each controller")

        var tooMany = recorded
        tooMany[0].ports = (1...16).map {
            .init(name: "HS\(String(format: "%02d", $0))", connector: 3, number: $0,
                  hasLegacyKeys: true, hasCurrentKeys: true, hasPortNumber: true)
        }
        tooMany[0].portNodeNames = tooMany[0].ports!.map(\.name)
        let limit = USBMapDiagnostics.evaluate(controllers: tooMany, loadedKexts: kexts, osMajor: 26)
        suite.expect(limit.controllers[0].findings.contains(.tooManyPorts(count: 16)), "16 mapped ports pass the limit")

        var stray = recorded
        stray[2].devices.append(.init(name: "Flash Drive", portName: "HS07"))
        let unmapped = USBMapDiagnostics.evaluate(controllers: stray, loadedKexts: kexts, osMajor: 26)
        suite.expect(unmapped.summary == .worst(controller: "XHC0", finding: .unmappedDevice(device: "Flash Drive", port: "HS07")),
                     "a device on a port the map does not list")

        var dropped = recorded
        dropped[1].portNodeNames.removeAll { $0 == "SS02" }
        let notCreated = USBMapDiagnostics.evaluate(controllers: dropped, loadedKexts: kexts, osMajor: 26)
        suite.expect(notCreated.controllers[1].findings.contains(.portsNotCreated(ports: ["SS02"])),
                     "a mapped port with no port node")

        var noUSBX = recorded
        noUSBX[2].sleepCurrentLimit = nil
        let power = USBMapDiagnostics.evaluate(controllers: noUSBX, loadedKexts: kexts, osMajor: 26)
        suite.expect(power.level == .check && power.summary == .worst(controller: "XHC0", finding: .noCurrentLimits),
                     "missing USBX power limits is a check")
    }

    private static func usbEmptyAndUnreadable(_ suite: TestSuite) {
        let empty = USBMapDiagnostics.evaluate(controllers: [], loadedKexts: [:], osMajor: 26)
        suite.expect(empty.summary == .noControllers && empty.level == .info, "no controllers: information only")
        suite.expect(nodes("usb-truncated.plist").isEmpty
                         && USBMapDiagnostics.controllers(fromRegistryNodes: nodes("usb-truncated.plist")).isEmpty,
                     "an unreadable dump gives no controllers")
        let bare = USBMapDiagnostics.controllers(fromRegistryNodes: [["IORegistryEntryName": "XHC", "IOObjectClass": "AppleUSBXHCIPCI"]])
        suite.expect(bare.count == 1 && bare[0].ports == nil && bare[0].devices.isEmpty,
                     "a controller root with no properties is still read")
        let generated = USBMapDiagnostics.mapKexts(in: ["com.corpnewt.USBMap": "1.0", "com.apple.driver.usb.AppleUSBXHCI": "1.2",
                                                         "com.example.MyUSBPorts.kext": "2.1"])
        suite.expect(generated.map(\.name) == ["MyUSBPorts", "USBMap"], "USBMap and USBPorts builds are map kexts; Apple's are not")
        suite.expect(RegistryValue.int(Data([0x16, 0, 0, 0])) == 22 && RegistryValue.int(Data()) == nil
                         && RegistryValue.string(Data("pci1022,1487\u{0}".utf8)) == "pci1022,1487",
                     "registry data values decode little-endian and NUL-terminated")
    }

    // MARK: - Audio

    private static func audioRecordedMachine(_ suite: TestSuite) {
        let report = AudioPathDiagnostics.evaluate(recordedAudioInput())
        guard case .analogWorks(let driver) = report.status else {
            suite.expect(false, "the recorded machine plays built-in audio (got \(report.status))")
            return
        }
        suite.expect(driver.driver == .hdaUniversal && driver.version == "1.0.46" && driver.attached,
                     "HDAUniversal 1.0.46 drives the codec")
        suite.expect(report.layout.single == 7, "layout 7 from alcid, layout-id and alc-layout-id")
        suite.expect(report.codec == "ALC1220", "the codec is the ALC1220 (got \(report.codec ?? "nil"))")
        suite.expect(report.analogOutputs == [.init(name: "Internal Speakers", transport: .builtIn, count: 1),
                                              .init(name: "Line Out", transport: .builtIn, count: 3)],
                     "built-in outputs fold the three Line Outs")
        suite.expect(report.external.map(\.name) == ["SB Omni Surround 5.1 Digital Out", "SB Omni Surround 5.1",
                                                     "AudioBox USB", "ZOWIE XL LCD"],
                     "the USB devices and the DisplayPort monitor are other outputs")
        suite.expect(!report.external.contains { $0.name == "Internal Speakers (EQ)" },
                     "virtual devices are never listed as outputs")
        suite.expect(report.options.isEmpty && report.level == .good, "nothing to suggest when sound works")
    }

    private static func audioWithoutDriver(_ suite: TestSuite) {
        var input = recordedAudioInput()
        input.loadedKexts = input.loadedKexts.filter { !$0.key.contains("HDAUniversal") }
        input.attachedClasses = []
        input.devices = input.devices.filter { $0.transport != .builtIn }
        let report = AudioPathDiagnostics.evaluate(input)
        suite.expect(report.status == .noAnalogDriver && report.level == .good,
                     "no analog driver while USB plays is not a fault")
        suite.expect(report.inUse?.name == "SB Omni Surround 5.1" && report.options.isEmpty,
                     "the output in use is the USB interface, not its output-only digital endpoint; no options listed")

        // The default output is real hardware: name it, not the first USB.
        var withDefault = input
        withDefault.devices = withDefault.devices.map {
            .init(name: $0.name, manufacturer: $0.manufacturer, transport: $0.transport,
                  outputChannels: $0.outputChannels, inputChannels: $0.inputChannels,
                  isDefaultOutput: $0.name == "AudioBox USB")
        }
        suite.expect(AudioPathDiagnostics.evaluate(withDefault).inUse?.name == "AudioBox USB",
                     "a real default output is the one in use")

        var dpOnly = input
        dpOnly.devices = dpOnly.devices.filter { $0.transport != .usb }
        suite.expect(AudioPathDiagnostics.evaluate(dpOnly).inUse?.transport == .displayPort,
                     "with only the monitor left it is the output in use")

        var nothing = input
        nothing.devices = nothing.devices.filter { $0.transport == .virtual }
        let silent = AudioPathDiagnostics.evaluate(nothing)
        suite.expect(silent.status == .noAnalogDriver && silent.inUse == nil && silent.level == .check,
                     "no driver and no output at all")
        suite.expect(silent.options == [.appleHDARootPatch, .hdaUniversal, .simpleHDA, .usbAudio, .voodooHDA],
                     "macOS 26 options, alphabetical")
        nothing.osMajor = 15
        suite.expect(AudioPathDiagnostics.evaluate(nothing).options == [.appleALC, .usbAudio, .voodooHDA],
                     "before macOS 26 the options include AppleALC")

        let empty = AudioPathDiagnostics.evaluate(.init(loadedKexts: [:], osMajor: 26))
        suite.expect(empty.status == .noAnalogDriver && empty.drivers.isEmpty && empty.layout.isEmpty && empty.codec == nil,
                     "an empty machine reads as no driver and no layout")
    }

    private static func audioDriverStates(_ suite: TestSuite) {
        var base = recordedAudioInput()
        base.loadedKexts = base.loadedKexts.filter { !$0.key.contains("HDAUniversal") }
        base.attachedClasses = []

        var installed = base
        installed.installedKexts = ["org.olarila.driver.HDAUniversal": "1.0.46"]
        installed.devices = installed.devices.filter { $0.transport != .builtIn }
        let pending = AudioPathDiagnostics.evaluate(installed)
        suite.expect(pending.status == .installedNotLoaded(driver: .hdaUniversal, version: "1.0.46") && pending.level == .check,
                     "a driver kext on disk that did not load")
        suite.expect(pending.inUse?.transport == .usb, "and the USB output is still named")

        var restored = base
        restored.loadedKexts["com.apple.driver.AppleHDA"] = "500.7.4"
        restored.loadedKexts["as.vit9696.AppleALC"] = "1.9.5"
        restored.attachedClasses = ["AppleHDAController"]
        let hda = AudioPathDiagnostics.evaluate(restored)
        if case .analogWorks(let driver) = hda.status {
            suite.expect(driver.driver == .appleHDA && hda.drivers.map(\.driver) == [.appleHDA, .appleALC],
                         "restored AppleHDA with AppleALC: AppleHDA drives the codec, both listed")
        } else {
            suite.expect(false, "restored AppleHDA plays (got \(hda.status))")
        }

        var alcOnly = base
        alcOnly.loadedKexts["as.vit9696.AppleALC"] = "1.9.5"
        alcOnly.devices = alcOnly.devices.filter { $0.transport != .builtIn }
        let alc = AudioPathDiagnostics.evaluate(alcOnly)
        suite.expect(alc.status == .noAnalogDriver && alc.drivers.map(\.driver) == [.appleALC],
                     "AppleALC without AppleHDA is listed but drives nothing")

        var layoutless = recordedAudioInput()
        layoutless.devices = layoutless.devices.filter { $0.transport != .builtIn }
        let noOutputs = AudioPathDiagnostics.evaluate(layoutless)
        if case .noAnalogOutputs(let driver) = noOutputs.status {
            suite.expect(driver.driver == .hdaUniversal && noOutputs.level == .check, "a driver whose layout has no outputs")
        } else {
            suite.expect(false, "a driver with no outputs (got \(noOutputs.status))")
        }

        for (bundleID, driver) in [("org.voodoo.driver.VoodooHDA", AudioPathDiagnostics.Driver.voodooHDA),
                                   ("cn.laobamac.SimpleHDA", .simpleHDA), ("com.example.SimpleHDA", .simpleHDA)] {
            suite.expect(driver.matches(bundleID: bundleID), "\(bundleID) is \(driver.rawValue)")
        }
        suite.expect(!AudioPathDiagnostics.Driver.appleHDA.matches(bundleID: "com.apple.driver.AppleGFXHDA"),
                     "Apple's HDMI driver is not AppleHDA")
    }

    private static func audioDetails(_ suite: TestSuite) {
        suite.expect(AudioPathDiagnostics.bootArgLayout("-v alcid=11 keepsyms=1") == 11
                         && AudioPathDiagnostics.bootArgLayout("-v") == nil,
                     "alcid= is read from the boot arguments")
        let mixed = AudioPathDiagnostics.Layout(bootArg: 11, property: 7, alcProperty: 7)
        suite.expect(mixed.single == nil && !mixed.isEmpty, "disagreeing layouts are shown side by side")
        suite.expect(AudioPathDiagnostics.codecName(model: nil, engineName: nil, codecID: 0x14F1_50F4) == "Conexant 14f1:50f4"
                         && AudioPathDiagnostics.codecName(model: "Realtek ALC897", engineName: nil, codecID: nil) == "ALC897"
                         && AudioPathDiagnostics.codecName(model: nil, engineName: nil, codecID: nil) == nil,
                     "codec from the model name or the vendor/device pair")
        let gpuOnly = AudioPathDiagnostics.analogEngine(fromDriverNodes: [["IOHDACodecVendorID": 0x1002_AA01]])
        suite.expect(gpuOnly.codecID == nil, "an HDMI codec is never taken for the analog one")
        let hda = AudioPathDiagnostics.analogEngine(fromDriverNodes: [["IOHDACodecVendorID": 0x1002_AA01],
                                                                      ["IOHDACodecVendorID": 0x10EC_0897]])
        suite.expect(hda.codecID == 0x10EC_0897, "AppleHDA's analog codec ID is read")
    }

    // MARK: - Sleep

    private static func sleepRecordedLog(_ suite: TestSuite) {
        let now = date("2026-12-08 05:40:00 -0300")
        let summary = SleepWakeDiagnostics.summarize(log: text("pmset-log-tahoe-nosleep.txt"),
                                                     assertions: text("pmset-assertions-tahoe.txt"),
                                                     settings: text("pmset-settings-tahoe.txt"),
                                                     now: now)
        suite.expect(SleepWakeDiagnostics.status(summary) == .neverSlept, "the recorded week has no sleep")
        suite.expect(summary.sleeps == 0 && summary.wakes.isEmpty && summary.failures.isEmpty,
                     "no sleeps, wakes or failures")
        suite.expect(summary.boots == 20, "twenty starts of powerd (got \(summary.boots))")
        suite.expect(summary.coversWindow, "the log covers the whole week")
        suite.expect(summary.sleepTimerMinutes == 10, "the sleep timer is 10 minutes")
        let names = summary.holders.map(\.process)
        // The excerpt keeps only a few rows per process, so the order is
        // checked as an order (longest first), not as the full week's ranking.
        suite.expect(Set(names) == ["Studio", "AirPlayXPCHelper", "coreaudiod", "runningboardd", "Editor"],
                     "the processes that held sleep off (got \(names))")
        suite.expect(summary.holders.first(where: { $0.process == "coreaudiod" })?.isAudio == true
                         && !summary.holders.contains { $0.process != "coreaudiod" && $0.isAudio },
                     "only coreaudiod's holds are marked as audio")
        suite.expect(zip(summary.holders, summary.holders.dropFirst()).allSatisfy { $0.seconds >= $1.seconds },
                     "holders are listed longest first")
        suite.expect(summary.holders.contains { $0.process == "Studio" && $0.activeNow },
                     "an app still holding a no-idle-sleep assertion now is a holder")
        suite.expect(!names.contains("cloudd") && !names.contains("WindowServer") && !names.contains("rcd"),
                     "SystemIsActive and UserIsActive do not count as holding sleep")
        suite.expect(SleepWakeDiagnostics.level(.neverSlept) == .check, "never sleeping is a check")
    }

    private static func sleepSyntheticLog(_ suite: TestSuite) {
        let now = date("2026-12-05 00:00:00 -0300")
        let summary = SleepWakeDiagnostics.summarize(log: text("pmset-log-synthetic-sleeps.txt"), now: now)
        suite.expect(summary.sleeps == 7 && summary.wakes.count == 6, "seven sleeps, six wakes (\(summary.sleeps), \(summary.wakes.count))")
        suite.expect(summary.fullWakes == 5 && summary.darkWakes == 1 && summary.darkWakeSeconds == 45,
                     "five full wakes and one 45 s dark wake")
        suite.expect(summary.wakeRequests == 2, "wake requests are counted apart, never as wakes")
        suite.expect(summary.wakes.map(\.reason) == ["RTC", "XHC", "PWRB", "GLAN", "EC.SleepTimer", "GPP"],
                     "the reason is the word after \"due to\" (got \(summary.wakes.map(\.reason)))")
        suite.expect(summary.shortSleeps == 3 && summary.sleepDurations.count == 6, "three sleeps under a minute")
        suite.expect(summary.failures == ["Sleep failure: 0x00000040 - PME_ack timeout, aborting sleep"],
                     "the failure line is kept as written")
        suite.expect(SleepWakeDiagnostics.status(summary) == .failures(count: 1)
                         && SleepWakeDiagnostics.level(.failures(count: 1)) == .problem,
                     "failures outrank everything else")
        suite.expect(summary.holders.map(\.process) == ["Music"] && summary.holders[0].seconds == 45 * 60,
                     "Music held sleep for 45 minutes; cloudd's SystemIsActive is ignored")
        suite.expect(!summary.coversWindow, "a log that starts mid-window says since when")

        var noFailure = summary
        noFailure.failures = []
        suite.expect(SleepWakeDiagnostics.status(noFailure) == .normal, "a few wakes a day is normal")
        var busy = noFailure
        busy.wakes = (0..<100).map { .init(date: now.addingTimeInterval(TimeInterval(-$0 * 600)), dark: true, reason: "RTC", seconds: 30) }
        suite.expect(SleepWakeDiagnostics.status(busy) == .wakesOften(count: 100, topReason: "RTC"),
                     "many wakes a day name the top reason")
    }

    private static func sleepEmptyAndBroken(_ suite: TestSuite) {
        let now = date("2026-12-08 05:40:00 -0300")
        let empty = SleepWakeDiagnostics.summarize(log: text("pmset-log-empty.txt"), now: now)
        suite.expect(SleepWakeDiagnostics.status(empty) == .noLog && empty.holders.isEmpty, "an empty power log")
        let nothing = SleepWakeDiagnostics.summarize(log: "", assertions: "", settings: "", now: now)
        suite.expect(SleepWakeDiagnostics.status(nothing) == .noLog && nothing.sleepTimerMinutes == nil, "no output at all")
        let garbage = """
        2026-13-45 99:99:99 -0300 Sleep  \tEntering Sleep state
        2026-12-0 nonsense
        \t\t\t
        Sleep/Wakes since boot at 2026-12-01 21:11:56 -0300 :0
        2026-12-07 10:00:00 -0300 Wake               \tWake from Normal Sleep [CDNVA] : Using AC
        2026-12-07 10:00:00 -0300 Assertions         \tPID 9(x) Released PreventSystemSleep
        """
        let broken = SleepWakeDiagnostics.summarize(log: garbage, now: now)
        suite.expect(broken.sleeps == 0 && broken.wakes.count == 1 && broken.wakes[0].reason == "?",
                     "bad dates are skipped and a wake with no reason reads \"?\"")
        suite.expect(broken.holders == [.init(process: "x", seconds: 0, isAudio: false, activeNow: false)],
                     "a release with no duration counts zero time")
        let old = SleepWakeDiagnostics.summarize(log: "2026-11-01 10:00:00 -0300 Sleep   \tEntering Sleep state", now: now)
        suite.expect(old.sleeps == 0 && SleepWakeDiagnostics.status(old) == .neverSlept,
                     "entries older than the window are not counted")
    }

    private static func sleepParsing(_ suite: TestSuite) {
        suite.expect(date("2026-12-01 21:11:56 -0300") == Date(timeIntervalSince1970: 1_796_170_316),
                     "timestamps parse with their zone")
        suite.expect(SleepWakeDiagnostics.timestamp(Substring("2026-02-30x21:11:56 -0300").utf8) == nil,
                     "a malformed timestamp is refused")
        suite.expect(SleepWakeDiagnostics.wakeReason("DarkWake from Normal Sleep [CDNPB] : due to RTC/Maintenance Using AC") == "RTC"
                         && SleepWakeDiagnostics.wakeReason("Wake [CDNVA] : due to NUB.SPMI0Sw3IRQ Using BATT") == "NUB.SPMI0Sw3IRQ",
                     "the reason is never the bracketed code, and unknown codes stay raw")
        let spaced = SleepWakeDiagnostics.row("2026-12-01 21:11:56 -0300 Wake Requests [process=powerd request=UserWake]")
        suite.expect(spaced?.domain == "Wake Requests", "a space-separated \"Wake Requests\" stays one domain")
        suite.expect(SleepWakeDiagnostics.clock("12:38:22") == 45_502 && SleepWakeDiagnostics.clock("130:00:00") == 468_000,
                     "held times past a day")
        let holds = SleepWakeDiagnostics.currentHolds(text("pmset-assertions-tahoe.txt"))
        suite.expect(holds.map(\.process) == ["Studio"] && holds[0].seconds == 45_502,
                     "only sleep-preventing assertions held now are read (got \(holds.map(\.process)))")
        suite.expect(SleepWakeDiagnostics.sleepTimer(" sleep                0 (sleep prevented by x)") == 0,
                     "a sleep timer of 0 means automatic sleep is off")
    }

    // MARK: - Strings

    private static func translations(_ suite: TestSuite) {
        for language in AppLanguage.allCases {
            let s = FeatureStrings.systemChecks(language)
            let mirror = Mirror(reflecting: s)
            let fields = mirror.children.compactMap { $0.value as? String }
            suite.expect(fields.count == mirror.children.count
                             && fields.allSatisfy { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                             && Set(fields).count == fields.count,
                         "\(language): the system check strings are filled and distinct")
            let oneObject = [s.usbMapNotMatchingFormat, s.usbNoMapFormat, s.usbNoPowerLimitsFormat, s.usbLegacyKeysFormat,
                             s.usbCurrentKeysFormat, s.audioWorksFormat, s.audioNoOutputsFormat, s.audioInstalledFormat,
                             s.audioNoDriverUsingFormat, s.sleepNeverSleptSinceFormat, s.sleepHeldByFormat,
                             s.sleepWakesOftenFormat]
            suite.expect(oneObject.allSatisfy { !String(format: $0, "X").contains("%") && String(format: $0, "X").contains("X") },
                         "\(language): each one-value format takes exactly its value")
            let twoObjects = [s.usbUnmappedDeviceFormat, s.usbMissingNumberFormat, s.usbPortsNotCreatedFormat]
            suite.expect(twoObjects.allSatisfy {
                let out = String(format: $0, "AAA", "BBB")
                return !out.contains("%") && out.contains("AAA") && out.contains("BBB")
            }, "\(language): each two-value format takes both values")
            let count = String(format: s.usbTooManyFormat, "PTXH", 16)
            suite.expect(count.contains("PTXH") && count.contains("16") && !count.contains("%"),
                         "\(language): the port-limit format takes a name and a number")
            suite.expect(s.usbMissingNumberFormat.contains("usb-port-number") && s.usbNoPowerLimitsFormat.contains("SSDT-USBX")
                             && s.optionAppleHDA.contains("KDK") && s.optionSimpleHDA.contains("Lilu"),
                         "\(language): key and product names stay untranslated")
        }
    }
}
