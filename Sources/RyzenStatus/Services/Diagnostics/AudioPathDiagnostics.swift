// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// Reports which analog audio driver is loaded, its layout and codec, and
/// which other outputs (USB, DisplayPort, HDMI…) work.
///
/// Neutral by rule: every driver is a valid choice, so nothing here ranks,
/// recommends or warns about one. The report states what is loaded and
/// whether sound has a way out. Only when nothing at all can play does it
/// list the usual paths for this macOS version, in alphabetical order.
enum AudioPathDiagnostics {
    enum Driver: String, CaseIterable, Equatable, Sendable {
        case appleALC = "AppleALC"
        case appleHDA = "AppleHDA"
        case hdaUniversal = "HDAUniversal"
        case simpleHDA = "SimpleHDA"
        case voodooHDA = "VoodooHDA"

        /// Matched inside the bundle ID: builds of the same driver ship
        /// under different identifiers (SimpleHDA sets its own at build time).
        func matches(bundleID: String) -> Bool {
            let lower = bundleID.lowercased()
            switch self {
            case .appleHDA: return lower == "com.apple.driver.applehda"
            case .appleALC: return lower.hasSuffix(".applealc")
            case .hdaUniversal: return lower.contains("hdauniversal")
            case .simpleHDA: return lower.contains("simplehda")
            case .voodooHDA: return lower.contains("voodoohda")
            }
        }

        /// The IOKit class an attached instance publishes. AppleALC and
        /// SimpleHDA run through AppleHDA's classes.
        var registryClass: String {
            switch self {
            case .appleHDA, .appleALC, .simpleHDA: return "AppleHDAController"
            case .hdaUniversal: return "HDAUniversalDevice"
            case .voodooHDA: return "VoodooHDADevice"
            }
        }

        /// Drivers that play sound by themselves (AppleALC only patches AppleHDA).
        var drivesCodec: Bool { self != .appleALC }

        static let registryClasses = Set(allCases.map(\.registryClass))
    }

    enum Transport: String, Equatable, Sendable {
        case builtIn, usb, displayPort, hdmi, thunderbolt, bluetooth, pci, fireWire, airPlay, avb
        case virtual, aggregate, unknown

        /// Real hardware outside the codec: these keep playing with no HDA driver.
        var isExternal: Bool {
            switch self {
            case .usb, .displayPort, .hdmi, .thunderbolt, .bluetooth, .pci, .fireWire, .airPlay, .avb: return true
            case .builtIn, .virtual, .aggregate, .unknown: return false
            }
        }

        /// Order used to name the output in use when the default is virtual.
        var preference: Int {
            switch self {
            case .usb: return 0
            case .pci, .thunderbolt, .fireWire, .avb: return 1
            case .bluetooth: return 2
            case .hdmi, .displayPort: return 3
            case .airPlay: return 4
            default: return 9
            }
        }
    }

    struct Device: Equatable, Sendable {
        let name: String
        let manufacturer: String
        let transport: Transport
        let outputChannels: Int
        let inputChannels: Int
        let isDefaultOutput: Bool
    }

    /// The HD Audio controller's PCI node (HDEF / HDAS / AZAL).
    struct Controller: Equatable, Sendable {
        var name: String
        var layoutID: Int?
        var alcLayoutID: Int?
        var model: String?
        var vendorID: Int?
        var deviceID: Int?
    }

    struct Input: Equatable, Sendable {
        var loadedKexts: [String: String]
        /// Third-party kexts in /Library/Extensions (bundle ID → version).
        var installedKexts: [String: String] = [:]
        /// Driver classes with at least one instance in the IORegistry.
        var attachedClasses: Set<String> = []
        var controller: Controller?
        /// Codec vendor/device (0x10EC1220) when a driver publishes it.
        var codecID: Int?
        /// The analog engine's name as the driver publishes it.
        var analogEngineName: String?
        var bootArgs: String = ""
        var devices: [Device] = []
        var osMajor: Int
    }

    struct LoadedDriver: Equatable, Sendable {
        let driver: Driver
        let version: String
        let attached: Bool
    }

    enum Status: Equatable, Sendable {
        /// A driver drives the codec and the layout has outputs.
        case analogWorks(driver: LoadedDriver)
        /// A driver drives the codec but publishes no output.
        case noAnalogOutputs(driver: LoadedDriver)
        /// The driver's kext is in /Library/Extensions but not loaded.
        case installedNotLoaded(driver: Driver, version: String)
        /// No analog driver; sound goes out another way.
        case noAnalogDriver
    }

    enum Option: String, CaseIterable, Equatable, Sendable {
        case appleALC, appleHDARootPatch, hdaUniversal, simpleHDA, usbAudio, voodooHDA
    }

    struct Report: Equatable, Sendable {
        let status: Status
        let drivers: [LoadedDriver]
        let layout: Layout
        let codec: String?
        let analogOutputs: [OutputGroup]
        let external: [OutputGroup]
        /// The external output to name in "Using: …".
        let inUse: Device?
        let options: [Option]

        var level: SystemCheckLevel {
            switch status {
            case .analogWorks: return .good
            case .noAnalogDriver: return inUse == nil ? .check : .good
            case .noAnalogOutputs, .installedNotLoaded: return .check
            }
        }
    }

    /// Same-named outputs folded into one line ("Line Out ×3").
    struct OutputGroup: Equatable, Sendable {
        let name: String
        let transport: Transport
        let count: Int
    }

    struct Layout: Equatable, Sendable {
        let bootArg: Int?
        let property: Int?
        let alcProperty: Int?

        /// One number when every source that has one agrees.
        var single: Int? {
            let values = Set([bootArg, property, alcProperty].compactMap { $0 })
            return values.count == 1 ? values.first : nil
        }
        var isEmpty: Bool { bootArg == nil && property == nil && alcProperty == nil }
    }

    // MARK: - Evaluation

    static func evaluate(_ input: Input) -> Report {
        let drivers = loadedDrivers(input)
        let analog = input.devices.filter { $0.transport == .builtIn && $0.outputChannels > 0 }
        let external = input.devices.filter { $0.transport.isExternal && $0.outputChannels > 0 }
        let layout = Layout(bootArg: bootArgLayout(input.bootArgs),
                            property: input.controller?.layoutID,
                            alcProperty: input.controller?.alcLayoutID)
        let codecDriver = drivers.first { $0.driver.drivesCodec && $0.attached }
            ?? drivers.first { $0.driver.drivesCodec }

        let status: Status
        if let codecDriver {
            status = analog.isEmpty ? .noAnalogOutputs(driver: codecDriver) : .analogWorks(driver: codecDriver)
        } else if let installed = installedButNotLoaded(input) {
            status = .installedNotLoaded(driver: installed.0, version: installed.1)
        } else {
            status = .noAnalogDriver
        }

        let inUse = outputInUse(external)
        let nothingPlays = codecDriver == nil && inUse == nil
        return Report(status: status,
                      drivers: drivers,
                      layout: layout,
                      codec: codecName(model: input.controller?.model,
                                       engineName: input.analogEngineName,
                                       codecID: input.codecID),
                      analogOutputs: group(analog),
                      external: group(external),
                      inUse: inUse,
                      options: nothingPlays ? options(osMajor: input.osMajor) : [])
    }

    static func loadedDrivers(_ input: Input) -> [LoadedDriver] {
        Driver.allCases.compactMap { driver in
            guard let entry = input.loadedKexts.first(where: { driver.matches(bundleID: $0.key) }) else { return nil }
            return LoadedDriver(driver: driver, version: entry.value,
                                attached: input.attachedClasses.contains(driver.registryClass))
        }
        // The one attached to the codec first, then by name.
        .sorted { ($0.attached && $0.driver.drivesCodec ? 0 : 1, $0.driver.rawValue)
            < ($1.attached && $1.driver.drivesCodec ? 0 : 1, $1.driver.rawValue) }
    }

    static func installedButNotLoaded(_ input: Input) -> (Driver, String)? {
        for driver in Driver.allCases where driver.drivesCodec && driver != .appleHDA {
            if let entry = input.installedKexts.first(where: { driver.matches(bundleID: $0.key) }),
               !input.loadedKexts.keys.contains(where: driver.matches) {
                return (driver, entry.value)
            }
        }
        return nil
    }

    /// The default output when it is real hardware outside the codec,
    /// otherwise the first external one by kind (a virtual default such as
    /// an equalizer says nothing about where the sound ends up).
    static func outputInUse(_ external: [Device]) -> Device? {
        if let preferred = external.first(where: \.isDefaultOutput) { return preferred }
        // A full interface (it records too) before an output-only endpoint
        // of the same kind, such as a USB card's separate digital out.
        func key(_ item: (offset: Int, element: Device)) -> (Int, Int, Int) {
            (item.element.transport.preference, item.element.inputChannels > 0 ? 0 : 1, item.offset)
        }
        return external.enumerated().min { key($0) < key($1) }?.element
    }

    static func group(_ devices: [Device]) -> [OutputGroup] {
        var order: [String] = []
        var counts: [String: (Transport, Int)] = [:]
        for device in devices {
            let key = "\(device.transport.rawValue)|\(device.name)"
            if let existing = counts[key] {
                counts[key] = (existing.0, existing.1 + 1)
            } else {
                order.append(key)
                counts[key] = (device.transport, 1)
            }
        }
        return order.map { key in
            let name = String(key.split(separator: "|", maxSplits: 1).last ?? "")
            return OutputGroup(name: name, transport: counts[key]!.0, count: counts[key]!.1)
        }
    }

    static func bootArgLayout(_ bootArgs: String) -> Int? {
        for argument in bootArgs.split(separator: " ") where argument.hasPrefix("alcid=") {
            return Int(argument.dropFirst("alcid=".count))
        }
        return nil
    }

    /// A codec name like "ALC1220" from the controller's `model` or the
    /// engine name; otherwise the vendor:device pair the driver publishes.
    static func codecName(model: String?, engineName: String?, codecID: Int?) -> String? {
        for text in [model, engineName].compactMap({ $0 }) {
            if let range = text.range(of: #"\b(ALC|CX|AD|VT|CS|STAC|IDT)[0-9][0-9A-Z]*\b"#, options: .regularExpression) {
                return String(text[range])
            }
        }
        guard let codecID, codecID > 0xFFFF else { return nil }
        let vendor = (codecID >> 16) & 0xFFFF
        let device = codecID & 0xFFFF
        let id = String(format: "%04x:%04x", vendor, device)
        let vendorName: String?
        switch vendor {
        case 0x10EC: vendorName = "Realtek"
        case 0x14F1: vendorName = "Conexant"
        case 0x11D4: vendorName = "Analog Devices"
        case 0x1106: vendorName = "VIA"
        case 0x111D, 0x8384: vendorName = "IDT"
        case 0x1013: vendorName = "Cirrus Logic"
        default: vendorName = nil
        }
        return vendorName.map { "\($0) \(id)" } ?? id
    }

    /// The usual ways to analog sound on this macOS version, alphabetical.
    /// macOS 26 ships without AppleHDA, so AppleALC alone has nothing to patch.
    static func options(osMajor: Int) -> [Option] {
        osMajor >= 26
            ? [.appleHDARootPatch, .hdaUniversal, .simpleHDA, .usbAudio, .voodooHDA]
            : [.appleALC, .usbAudio, .voodooHDA]
    }

    // MARK: - IORegistry nodes

    static func controller(from node: [String: Any]) -> Controller {
        Controller(name: node["IORegistryEntryName"] as? String ?? "HDEF",
                   layoutID: RegistryValue.int(node["layout-id"]),
                   alcLayoutID: RegistryValue.int(node["alc-layout-id"]),
                   model: RegistryValue.string(node["model"]),
                   vendorID: RegistryValue.int(node["vendor-id"]).map { $0 & 0xFFFF },
                   deviceID: RegistryValue.int(node["device-id"]).map { $0 & 0xFFFF })
    }

    /// The analog engine an HDA driver attached, from its device node: its
    /// name and codec ID when the driver publishes them. GPU (HDMI/DP)
    /// instances of the same class are skipped.
    static func analogEngine(fromDriverNodes nodes: [[String: Any]]) -> (name: String?, codecID: Int?) {
        for node in nodes {
            let role = node["HDAUniversalControllerRoleDetail"] as? String
            if let role, role != "AnalogHDEF" { continue }
            let codec = (RegistryValue.int(node["HDAUniversalCodecCAD0ID"])
                ?? RegistryValue.int(node["IOHDACodecVendorID"])).map { $0 & 0xFFFF_FFFF }
            // AMD, NVIDIA and Intel codecs are the HDMI/DisplayPort ones.
            if let codec, [0x1002, 0x10DE, 0x8086].contains(codec >> 16) { continue }
            let name = RegistryValue.string(node["IOAudioDeviceName"])
            if codec != nil || name != nil {
                return (name, codec)
            }
        }
        return (nil, nil)
    }
}
