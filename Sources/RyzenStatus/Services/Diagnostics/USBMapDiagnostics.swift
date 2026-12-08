// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// Judges the USB port map macOS is applying, from the merged result in the
/// IORegistry (what the kernel uses), never from a map file on the EFI.
///
/// Inputs are IORegistry nodes in the shape `ioreg -a` prints them, so the
/// recorded fixtures and the live reader go through the same code: one node
/// per XHCI controller's PCI parent, with the controller as a child, its
/// port nodes under it and the attached USB devices under those.
///
/// Ports are matched by NAME (HS03, SS01). The map's `usb-port-number` is
/// the firmware port and differs from the locationID ioreg shows for the
/// same port, so comparing numbers would flag healthy maps.
enum USBMapDiagnostics {
    /// macOS enumerates at most 15 ports per controller.
    static let portLimit = 15

    struct Port: Equatable, Sendable {
        let name: String
        let connector: Int?
        let number: Int?
        /// `UsbConnector` and `port`, the names every macOS release reads.
        let hasLegacyKeys: Bool
        /// `usb-port-type` and `usb-port-number`.
        let hasCurrentKeys: Bool
        /// A non-zero `usb-port-number`: macOS 26 creates the port only from it.
        let hasPortNumber: Bool
    }

    struct Device: Equatable, Sendable {
        let name: String
        let portName: String
    }

    struct Controller: Equatable, Sendable {
        var name: String
        var className: String
        /// Ports the hardware has (`port-count`).
        var portCount: Int?
        /// The `ports` dictionary; nil when the controller publishes none.
        var ports: [Port]?
        var sleepCurrentLimit: Int?
        var wakeCurrentLimit: Int?
        /// `UTB Version`, set on the PCI parent when USBToolBox merged a map.
        var utbVersion: String?
        var devices: [Device]
        /// Names of the port nodes macOS created under the controller.
        var portNodeNames: [String] = []
    }

    struct MapKext: Equatable, Sendable {
        let name: String
        let bundleID: String
        let version: String
    }

    enum KeySet: Equatable, Sendable {
        case both, legacyOnly, currentOnly, neither
    }

    enum Finding: Equatable, Sendable {
        case noMap
        case tooManyPorts(count: Int)
        case unmappedDevice(device: String, port: String)
        /// macOS 26 and later: these map entries have no `usb-port-number`.
        /// In IOUSBHostFamily of macOS 26.7.3 (25G342),
        /// `AppleUSBHostPort::init(OSDictionary*)` fails when the entry has
        /// no `usb-port-number` data and never falls back to `port`; only the
        /// connector type still falls back to `UsbConnector`. So these ports
        /// are not created at all.
        case missingPortNumber(ports: [String])
        /// Map entries with no port node under the controller.
        case portsNotCreated(ports: [String])
        case noCurrentLimits
        /// Before macOS 26: only `UsbConnector`/`port`, which those releases use.
        case legacyKeysOnly
        /// Only the macOS 26 names (`usb-port-type`/`usb-port-number`).
        case currentKeysOnly

        var level: SystemCheckLevel {
            switch self {
            case .noMap, .tooManyPorts, .unmappedDevice, .missingPortNumber, .portsNotCreated: return .problem
            case .noCurrentLimits: return .check
            case .legacyKeysOnly, .currentKeysOnly: return .info
            }
        }
    }

    struct ControllerResult: Equatable, Sendable {
        let controller: Controller
        let keySet: KeySet
        let findings: [Finding]

        var level: SystemCheckLevel {
            findings.map(\.level).filter { $0 > .info }.max() ?? .good
        }
        var mappedCount: Int { controller.ports?.count ?? 0 }
    }

    enum Summary: Equatable, Sendable {
        case noControllers
        /// A map kext is loaded and still no controller publishes `ports`:
        /// the map does not match this machine (usually the SMBIOS model).
        case mapNotMatching(kexts: [MapKext])
        case good(controllers: Int)
        case worst(controller: String, finding: Finding)
    }

    struct Report: Equatable, Sendable {
        let controllers: [ControllerResult]
        let mapKexts: [MapKext]
        let summary: Summary

        var level: SystemCheckLevel {
            switch summary {
            case .noControllers: return .info
            case .mapNotMatching: return .problem
            case .good: return .good
            case .worst(_, let finding): return finding.level
            }
        }
    }

    // MARK: - Evaluation

    static func evaluate(controllers: [Controller], loadedKexts: [String: String], osMajor: Int) -> Report {
        let kexts = mapKexts(in: loadedKexts)
        let results = controllers.map { evaluate($0, osMajor: osMajor) }
        if results.isEmpty {
            return Report(controllers: [], mapKexts: kexts, summary: .noControllers)
        }
        if !kexts.isEmpty, results.allSatisfy({ $0.controller.ports == nil }) {
            return Report(controllers: results, mapKexts: kexts, summary: .mapNotMatching(kexts: kexts))
        }
        var worst: (String, Finding)?
        for result in results {
            for finding in result.findings where finding.level > .info {
                if worst == nil || finding.level > worst!.1.level { worst = (result.controller.name, finding) }
            }
        }
        if let worst {
            return Report(controllers: results, mapKexts: kexts, summary: .worst(controller: worst.0, finding: worst.1))
        }
        return Report(controllers: results, mapKexts: kexts, summary: .good(controllers: results.count))
    }

    static func evaluate(_ controller: Controller, osMajor: Int) -> ControllerResult {
        guard let ports = controller.ports, !ports.isEmpty else {
            return ControllerResult(controller: controller, keySet: .neither, findings: [.noMap])
        }
        var findings: [Finding] = []
        if ports.count > portLimit { findings.append(.tooManyPorts(count: ports.count)) }
        let mapped = Set(ports.map(\.name))
        for device in controller.devices where !mapped.contains(device.portName) {
            findings.append(.unmappedDevice(device: device.name, port: device.portName))
        }
        let noNumber = ports.filter { !$0.hasPortNumber }.map(\.name)
        if osMajor >= 26, !noNumber.isEmpty { findings.append(.missingPortNumber(ports: noNumber)) }
        let created = Set(controller.portNodeNames)
        let missingNodes = ports.map(\.name).filter { !created.contains($0) && !(osMajor >= 26 && noNumber.contains($0)) }
        // Judged only when some port node was read, so a registry read that
        // brought no children never passes for a broken map.
        if !controller.portNodeNames.isEmpty, !missingNodes.isEmpty {
            findings.append(.portsNotCreated(ports: missingNodes))
        }
        if controller.sleepCurrentLimit == nil || controller.wakeCurrentLimit == nil {
            findings.append(.noCurrentLimits)
        }
        let legacy = ports.allSatisfy(\.hasLegacyKeys)
        let current = ports.allSatisfy(\.hasCurrentKeys)
        let keySet: KeySet
        switch (legacy, current) {
        case (true, true): keySet = .both
        case (true, false):
            keySet = .legacyOnly
            if osMajor < 26 { findings.append(.legacyKeysOnly) }
        case (false, true): keySet = .currentOnly; findings.append(.currentKeysOnly)
        case (false, false): keySet = .neither
        }
        return ControllerResult(controller: controller, keySet: keySet, findings: findings)
    }

    /// Port-map kexts among the loaded ones: USBToolBox (with UTBMap),
    /// USBMap and Hackintool's USBPorts. Matched by name inside the bundle ID
    /// because each tool lets the user build its own identifier.
    static func mapKexts(in loaded: [String: String]) -> [MapKext] {
        let markers = ["usbtoolbox", "utbmap", "usbmap", "usbports"]
        return loaded.compactMap { bundleID, version -> MapKext? in
            let lower = bundleID.lowercased()
            guard !lower.hasPrefix("com.apple."), markers.contains(where: lower.contains) else { return nil }
            let parts = bundleID.split(separator: ".").filter { $0.lowercased() != "kext" }
            return MapKext(name: parts.last.map(String.init) ?? bundleID, bundleID: bundleID, version: version)
        }
        .sorted { $0.name < $1.name }
    }

    // MARK: - IORegistry nodes

    /// Controllers from PCI parent nodes. A node that is itself a controller
    /// (an `ioreg -r -c AppleUSBHostController` root) is accepted as well.
    static func controllers(fromRegistryNodes nodes: [[String: Any]]) -> [Controller] {
        nodes.flatMap { node -> [Controller] in
            if isController(node) { return [controller(from: node, parent: nil)] }
            return RegistryValue.children(node).filter(isController).map { controller(from: $0, parent: node) }
        }
    }

    static func isController(_ node: [String: Any]) -> Bool {
        let className = node["IOObjectClass"] as? String ?? ""
        guard !className.hasSuffix("Port") else { return false }
        return node["port-count"] != nil || node["ports"] != nil || className.contains("XHCI")
    }

    static func controller(from node: [String: Any], parent: [String: Any]?) -> Controller {
        let ports: [Port]? = (node["ports"] as? [String: Any]).map { dictionary in
            dictionary.compactMap { name, value -> Port? in
                guard let entry = value as? [String: Any] else { return nil }
                return Port(name: name,
                            connector: RegistryValue.int(entry["usb-port-type"] ?? entry["UsbConnector"]),
                            number: RegistryValue.int(entry["usb-port-number"] ?? entry["port"]),
                            hasLegacyKeys: entry["UsbConnector"] != nil && entry["port"] != nil,
                            hasCurrentKeys: entry["usb-port-type"] != nil && entry["usb-port-number"] != nil,
                            hasPortNumber: (RegistryValue.int(entry["usb-port-number"]) ?? 0) != 0)
            }
            .sorted(by: portOrder)
        }
        var devices: [Device] = []
        var portNodeNames: [String] = []
        for portNode in RegistryValue.children(node) {
            let className = portNode["IOObjectClass"] as? String ?? ""
            guard className.hasSuffix("Port"), let portName = portNode["IORegistryEntryName"] as? String else { continue }
            portNodeNames.append(portName)
            for child in RegistryValue.children(portNode) where isUSBDevice(child) {
                devices.append(Device(name: deviceName(child), portName: portName))
            }
        }
        let utb = RegistryValue.string(node["UTB Version"]) ?? RegistryValue.string(parent?["UTB Version"])
        return Controller(name: node["IORegistryEntryName"] as? String ?? "?",
                          className: node["IOObjectClass"] as? String ?? "",
                          portCount: RegistryValue.int(node["port-count"]),
                          ports: ports,
                          sleepCurrentLimit: RegistryValue.int(node["kUSBSleepPortCurrentLimit"]),
                          wakeCurrentLimit: RegistryValue.int(node["kUSBWakePortCurrentLimit"]),
                          utbVersion: utb,
                          devices: devices,
                          portNodeNames: portNodeNames)
    }

    static func isUSBDevice(_ node: [String: Any]) -> Bool {
        let className = node["IOObjectClass"] as? String ?? ""
        return className == "IOUSBHostDevice" || className == "IOUSBDevice" || node["idVendor"] != nil
    }

    static func deviceName(_ node: [String: Any]) -> String {
        RegistryValue.string(node["USB Product Name"])
            ?? RegistryValue.string(node["kUSBProductString"])
            ?? RegistryValue.string(node["IORegistryEntryName"])
            ?? "USB device"
    }

    /// SS ports, then other names (PRT1, USR1…), then HS ports, each by number.
    static func portOrder(_ lhs: Port, _ rhs: Port) -> Bool {
        func key(_ port: Port) -> (Int, Int, String) {
            let rank = port.name.hasPrefix("SS") ? 0 : (port.name.hasPrefix("HS") ? 2 : 1)
            return (rank, Int(port.name.filter(\.isNumber)) ?? 0, port.name)
        }
        return key(lhs) < key(rhs)
    }

    /// Apple's connector types (ACPI _UPC).
    enum ConnectorKind: Equatable, Sendable {
        case usb2, usb3, typeCUSB2, typeCSwitch, typeCNoSwitch, internalPort, other(Int)

        init(_ value: Int) {
            switch value {
            case 0: self = .usb2
            case 3: self = .usb3
            case 8: self = .typeCUSB2
            case 9: self = .typeCSwitch
            case 10: self = .typeCNoSwitch
            case 255: self = .internalPort
            default: self = .other(value)
            }
        }
    }
}
