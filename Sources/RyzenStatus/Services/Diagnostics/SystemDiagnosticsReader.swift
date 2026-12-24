// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import CoreAudio
import Darwin
import Foundation
import IOKit
import IOKit.kext

/// The live reads behind the USB, audio, sleep and restart diagnostics.
/// Read-only and unprivileged: IORegistry properties, the loaded-kext list,
/// CoreAudio's device list, `pmset -g` and the system's start records. Every function blocks, so callers run them off
/// the main thread. Nodes are built in the shape `ioreg -a` prints, which is
/// what the pure diagnostics and the recorded test fixtures expect.
enum SystemDiagnosticsReader {
    static func osMajor() -> Int { ProcessInfo.processInfo.operatingSystemVersion.majorVersion }

    /// Every loaded kext, bundle ID → version, in one kernel request.
    static func loadedKexts() -> [String: String] {
        let keys = ["CFBundleIdentifier", "CFBundleVersion"] as CFArray
        guard let info = KextManagerCopyLoadedKextInfo(nil, keys)?.takeRetainedValue() as? [String: [String: Any]] else {
            return [:]
        }
        var result: [String: String] = [:]
        for (bundleID, entry) in info {
            result[bundleID] = entry["CFBundleVersion"] as? String ?? ""
        }
        return result
    }

    // MARK: - USB

    static func usbReport() -> USBMapDiagnostics.Report {
        USBMapDiagnostics.evaluate(controllers: USBMapDiagnostics.controllers(fromRegistryNodes: usbControllerNodes()),
                                   loadedKexts: loadedKexts(),
                                   osMajor: osMajor())
    }

    /// One node per USB host controller's PCI parent, holding the controller,
    /// its port nodes and the devices on each port. Only the properties the
    /// diagnostics use are read.
    static func usbControllerNodes() -> [[String: Any]] {
        var nodes: [[String: Any]] = []
        forEachService(matching: "AppleUSBHostController") { controller in
            let className = objectClass(controller)
            guard !className.contains("VHCI") else { return }
            var node = properties(of: controller, keys: ["ports", "port-count", "kUSBSleepPortCurrentLimit",
                                                         "kUSBWakePortCurrentLimit", "UTB Version"])
            node["IORegistryEntryName"] = entryName(controller)
            node["IOObjectClass"] = className
            node["IORegistryEntryChildren"] = mapChildren(of: controller) { port -> [String: Any]? in
                let portClass = objectClass(port)
                guard portClass.hasSuffix("Port") else { return nil }
                let devices = mapChildren(of: port) { device -> [String: Any]? in
                    var entry = properties(of: device, keys: ["USB Product Name", "kUSBProductString", "idVendor"])
                    entry["IORegistryEntryName"] = entryName(device)
                    entry["IOObjectClass"] = objectClass(device)
                    return USBMapDiagnostics.isUSBDevice(entry) ? entry : nil
                }
                return ["IORegistryEntryName": entryName(port), "IOObjectClass": portClass,
                        "IORegistryEntryChildren": devices]
            }
            var parentNode: [String: Any] = ["IORegistryEntryChildren": [node]]
            var parent: io_registry_entry_t = 0
            if IORegistryEntryGetParentEntry(controller, kIOServicePlane, &parent) == KERN_SUCCESS {
                parentNode.merge(properties(of: parent, keys: ["UTB Version"])) { $1 }
                parentNode["IORegistryEntryName"] = entryName(parent)
                IOObjectRelease(parent)
            }
            nodes.append(parentNode)
        }
        return nodes
    }

    // MARK: - Audio

    static func audioReport() -> AudioPathDiagnostics.Report {
        AudioPathDiagnostics.evaluate(audioInput())
    }

    static func audioInput() -> AudioPathDiagnostics.Input {
        var input = AudioPathDiagnostics.Input(loadedKexts: loadedKexts(), osMajor: osMajor())
        input.installedKexts = installedAudioKexts()
        input.bootArgs = bootArgs()
        input.controller = hdaController().map(AudioPathDiagnostics.controller(from:))

        var driverNodes: [[String: Any]] = []
        let driverKeys = ["HDAUniversalControllerRoleDetail", "HDAUniversalCodecCAD0ID", "IOAudioDeviceName"]
        for className in AudioPathDiagnostics.Driver.registryClasses.sorted() {
            forEachService(matching: className) { service in
                let node = properties(of: service, keys: driverKeys)
                let role = node["HDAUniversalControllerRoleDetail"] as? String
                if role == nil || role == "AnalogHDEF" { input.attachedClasses.insert(className) }
                driverNodes.append(node)
            }
        }
        forEachService(matching: "IOHDACodecDevice") { codec in
            driverNodes.append(properties(of: codec, keys: ["IOHDACodecVendorID"]))
        }
        let engine = AudioPathDiagnostics.analogEngine(fromDriverNodes: driverNodes)
        input.analogEngineName = engine.name
        input.codecID = engine.codecID
        input.devices = audioDevices()
        return input
    }

    /// The HD Audio controller under the names OpenCore guides give it.
    static func hdaController() -> [String: Any]? {
        for name in ["HDEF", "HDAS", "AZAL"] {
            guard let matching = IOServiceNameMatching(name) else { continue }
            let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
            guard service != 0 else { continue }
            defer { IOObjectRelease(service) }
            var node = properties(of: service, keys: ["layout-id", "alc-layout-id", "model", "vendor-id", "device-id"])
            node["IORegistryEntryName"] = name
            return node
        }
        return nil
    }

    /// Audio driver kexts in /Library/Extensions, to tell "installed but not
    /// loaded" apart from "not installed".
    static func installedAudioKexts() -> [String: String] {
        let root = URL(fileURLWithPath: "/Library/Extensions", isDirectory: true)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return [:] }
        var result: [String: String] = [:]
        for name in names where name.hasSuffix(".kext") {
            let plist = root.appendingPathComponent(name).appendingPathComponent("Contents/Info.plist")
            guard let data = try? Data(contentsOf: plist),
                  let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let bundleID = info["CFBundleIdentifier"] as? String,
                  AudioPathDiagnostics.Driver.allCases.contains(where: { $0.matches(bundleID: bundleID) }) else { continue }
            result[bundleID] = info["CFBundleVersion"] as? String ?? info["CFBundleShortVersionString"] as? String ?? ""
        }
        return result
    }

    static func bootArgs() -> String {
        var size = 0
        guard sysctlbyname("kern.bootargs", nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootargs", &buffer, &size, nil, 0) == 0 else { return "" }
        return String(cString: buffer)
    }

    static func audioDevices() -> [AudioPathDiagnostics.Device] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }

        var defaultOutput = AudioObjectID(0)
        var defaultSize = UInt32(MemoryLayout<AudioObjectID>.size)
        address.mSelector = kAudioHardwarePropertyDefaultOutputDevice
        _ = AudioObjectGetPropertyData(system, &address, 0, nil, &defaultSize, &defaultOutput)

        return ids.compactMap { id in
            var hidden: UInt32 = 0
            if readScalar(id, kAudioDevicePropertyIsHidden, &hidden), hidden != 0 { return nil }
            var transport: UInt32 = 0
            _ = readScalar(id, kAudioDevicePropertyTransportType, &transport)
            return AudioPathDiagnostics.Device(name: readString(id, kAudioObjectPropertyName) ?? "Audio device",
                                               manufacturer: readString(id, kAudioObjectPropertyManufacturer) ?? "",
                                               transport: Self.transport(transport),
                                               outputChannels: channels(id, scope: kAudioObjectPropertyScopeOutput),
                                               inputChannels: channels(id, scope: kAudioObjectPropertyScopeInput),
                                               isDefaultOutput: id == defaultOutput)
        }
    }

    static func transport(_ value: UInt32) -> AudioPathDiagnostics.Transport {
        switch value {
        case kAudioDeviceTransportTypeBuiltIn: return .builtIn
        case kAudioDeviceTransportTypeUSB: return .usb
        case kAudioDeviceTransportTypeDisplayPort: return .displayPort
        case kAudioDeviceTransportTypeHDMI: return .hdmi
        case kAudioDeviceTransportTypeThunderbolt: return .thunderbolt
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return .bluetooth
        case kAudioDeviceTransportTypePCI: return .pci
        case kAudioDeviceTransportTypeFireWire: return .fireWire
        case kAudioDeviceTransportTypeAirPlay: return .airPlay
        case kAudioDeviceTransportTypeAVB: return .avb
        case kAudioDeviceTransportTypeVirtual: return .virtual
        case kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeAutoAggregate: return .aggregate
        default: return .unknown
        }
    }

    private static func readScalar(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: inout UInt32) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr
    }

    private static func readString(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr,
              let string = value?.takeRetainedValue() as String?, !string.isEmpty else { return nil }
        return string
    }

    private static func channels(_ id: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: scope,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        let list = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, list) == noErr else { return 0 }
        return UnsafeMutableAudioBufferListPointer(list).reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    // MARK: - Sleep and wake

    /// `pmset -g log` is several megabytes and takes seconds of CPU, so this
    /// runs only while the page is on screen, and stops when it is not.
    static func sleepSummary(cancellation: BoundedProcessCancellation, now: Date = Date()) -> SleepWakeDiagnostics.Summary? {
        let log = BoundedProcessRunner.run("/usr/bin/pmset", ["-g", "log"], timeout: 90,
                                           maxOutputBytes: 128 << 20, cancellation: cancellation)
        guard !cancellation.isCancelled, log.status == 0, !log.timedOut else { return nil }
        let assertions = BoundedProcessRunner.run("/usr/bin/pmset", ["-g", "assertions"], timeout: 10,
                                                  maxOutputBytes: 1 << 20, cancellation: nil)
        let settings = BoundedProcessRunner.run("/usr/bin/pmset", ["-g"], timeout: 10,
                                                maxOutputBytes: 1 << 20, cancellation: nil)
        guard !cancellation.isCancelled else { return nil }
        return SleepWakeDiagnostics.summarize(log: String(decoding: log.output, as: UTF8.self),
                                              assertions: String(decoding: assertions.output, as: UTF8.self),
                                              settings: String(decoding: settings.output, as: UTF8.self),
                                              now: now)
    }

    // MARK: - Restart

    /// About 40 ms on a Mac with two months of start records: macOS goes
    /// through all of them to hand out the newest. The rest takes 1 ms, with
    /// the call to the kext, which read its register when it started.
    static func restartReport() -> RestartDiagnostics.Report {
        let startedAt = SystemInfo.wallClockUptimeSeconds().map { Date().addingTimeInterval(-Double($0)) }
        let reports = panicReports()
        return RestartDiagnostics.evaluate(RestartDiagnostics.Evidence(
            endedInOrder: endedInOrder(),
            panicReport: startedAt.flatMap { RestartDiagnostics.panicReport(in: reports ?? [], startedAt: $0) },
            panicReportsRead: reports != nil,
            chipset: ProcessorModel.shared.getResetStatus(),
            startedAt: startedAt))
    }

    private static func endedInOrder() -> Bool? {
        var startedAt: Int?
        setutxent()
        while startedAt == nil, let entry = getutxent() {
            if entry.pointee.ut_type == Int16(BOOT_TIME) { startedAt = entry.pointee.ut_tv.tv_sec }
        }
        endutxent()

        setutxent_wtmp(0)
        defer { endutxent_wtmp() }
        let newestFirst = AnyIterator<(record: RestartDiagnostics.Record, seconds: Int)> {
            while let entry = getutxent_wtmp() {
                switch Int32(entry.pointee.ut_type) {
                case BOOT_TIME: return (.start, entry.pointee.ut_tv.tv_sec)
                case SHUTDOWN_TIME: return (.shutdown, entry.pointee.ut_tv.tv_sec)
                default: continue
                }
            }
            return nil
        }
        return RestartDiagnostics.endedInOrder(newestFirst, startedAt: startedAt)
    }

    /// Nil when the folder cannot be read, as with a user who is not an
    /// administrator. macOS moves the older reports to "Retired".
    static func panicReports(in folder: String = "/Library/Logs/DiagnosticReports") -> [(name: String, modified: Date)]? {
        func files(in folder: String) -> [(name: String, modified: Date)]? {
            try? FileManager.default.contentsOfDirectory(
                at: URL(fileURLWithPath: folder), includingPropertiesForKeys: [.contentModificationDateKey],
                options: .skipsHiddenFiles).compactMap { file in
                    guard let modified = try? file.resourceValues(forKeys: [.contentModificationDateKey])
                        .contentModificationDate else { return nil }
                    return (file.lastPathComponent, modified)
                }
        }
        guard FileManager.default.fileExists(atPath: folder) else { return [] }
        return files(in: folder).map { $0 + (files(in: folder + "/Retired") ?? []) }
    }

    // MARK: - IORegistry helpers

    private static func forEachService(matching className: String, _ body: (io_service_t) -> Void) {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(className), &iterator) == KERN_SUCCESS else {
            return
        }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            body(service)
            IOObjectRelease(service)
        }
    }

    /// Transforms each child in the service plane and releases it after.
    private static func mapChildren<T>(of entry: io_registry_entry_t,
                                       _ transform: (io_registry_entry_t) -> T?) -> [T] {
        var iterator: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(entry, kIOServicePlane, &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var result: [T] = []
        while case let child = IOIteratorNext(iterator), child != 0 {
            if let value = transform(child) { result.append(value) }
            IOObjectRelease(child)
        }
        return result
    }

    private static func properties(of entry: io_registry_entry_t, keys: [String]) -> [String: Any] {
        var result: [String: Any] = [:]
        for key in keys {
            if let value = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() {
                result[key] = value
            }
        }
        return result
    }

    private static func entryName(_ entry: io_registry_entry_t) -> String {
        var name = [CChar](repeating: 0, count: 128)
        guard IORegistryEntryGetName(entry, &name) == KERN_SUCCESS else { return "" }
        return String(cString: name)
    }

    private static func objectClass(_ entry: io_registry_entry_t) -> String {
        var name = [CChar](repeating: 0, count: 128)
        guard IOObjectGetClass(entry, &name) == KERN_SUCCESS else { return "" }
        return String(cString: name)
    }
}
