// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation
import IOKit.hid

struct MouseAccelerationDeviceIdentity: Codable, Equatable {
    let vendorID: Int64?
    let productID: Int64?
    let locationID: Int64?
    let transport: String?
    let physicalUniqueID: String?
    let serialNumber: String?

    func matches(_ other: MouseAccelerationDeviceIdentity) -> Bool {
        if let physicalUniqueID, let otherID = other.physicalUniqueID {
            return physicalUniqueID == otherID
        }
        if let serialNumber, let otherSerial = other.serialNumber {
            return serialNumber == otherSerial
        }
        return vendorID == other.vendorID
            && productID == other.productID
            && locationID == other.locationID
            && transport == other.transport
    }

    var canMatchAcrossRegistryIDs: Bool {
        physicalUniqueID != nil
            || serialNumber != nil
            || ((vendorID ?? 0) > 0 && (productID ?? 0) > 0 && (locationID ?? 0) > 0)
    }
}

struct MouseAccelerationStoredValue: Codable, Equatable {
    let rawValue: Int64
    let isBoolean: Bool
}

struct MouseAccelerationRecoveryEntry: Codable, Equatable {
    let registryID: UInt64
    let identity: MouseAccelerationDeviceIdentity
    let key: String
    let original: MouseAccelerationStoredValue
}

struct MouseAccelerationRecoveryJournal: Codable, Equatable {
    let bootTime: Int64
    var entries: [MouseAccelerationRecoveryEntry]

    func entry(registryID: UInt64,
               identity: MouseAccelerationDeviceIdentity) -> MouseAccelerationRecoveryEntry? {
        entries.first { $0.registryID == registryID && $0.identity.matches(identity) }
    }

    func entriesToRestore(preserving connectedDevices: [UInt64: MouseAccelerationDeviceIdentity])
        -> [MouseAccelerationRecoveryEntry] {
        entries.filter { entry in
            guard let identity = connectedDevices[entry.registryID] else { return true }
            return !entry.identity.matches(identity)
        }
    }

    /// Whether a device that came back with a new registry id gets this value.
    /// Two mice of one model without a serial number, or one mouse with two
    /// services, cannot be told apart. When all of them had the same value it
    /// does not matter which is which; when they did not, none is guessed.
    func canRestore(_ entry: MouseAccelerationRecoveryEntry, toLookalikes count: Int) -> Bool {
        guard count > 1 else { return count == 1 }
        return entries.allSatisfy {
            !$0.identity.matches(entry.identity) || ($0.key == entry.key && $0.original == entry.original)
        }
    }

    /// Whether a value taken from such a device is still waiting for it to come
    /// back. Until then this one's value may be ours and is not to be captured.
    /// A twin that is connected answers for itself and holds nobody back.
    func awaitsReturn(of identity: MouseAccelerationDeviceIdentity, connected: Set<UInt64>) -> Bool {
        identity.canMatchAcrossRegistryIDs
            && entries.contains { !connected.contains($0.registryID) && $0.identity.matches(identity) }
    }

    mutating func upsert(_ entry: MouseAccelerationRecoveryEntry) {
        entries.removeAll { $0.registryID == entry.registryID }
        entries.append(entry)
        entries.sort { $0.registryID < $1.registryID }
    }

    mutating func remove(registryID: UInt64) {
        entries.removeAll { $0.registryID == registryID }
    }
}

/// A short settling window after hotplug, never a repeating idle timer.
struct MouseAccelerationReapplySchedule {
    private var generation: UUID?
    private var delays: ArraySlice<TimeInterval> = []

    mutating func restart() -> UUID {
        let token = UUID()
        generation = token
        delays = [0, 0.25, 0.75, 1.5, 2.5]
        return token
    }

    func isCurrent(_ token: UUID) -> Bool {
        generation == token
    }

    mutating func nextDelay(for token: UUID) -> TimeInterval? {
        guard isCurrent(token) else { return nil }
        guard let delay = delays.popFirst() else {
            cancel()
            return nil
        }
        return delay
    }

    mutating func cancel() {
        generation = nil
        delays = []
    }
}

enum MouseAccelerationSupport {
    static let linearScalingKey = "HIDUseLinearScalingMouseAcceleration"
    static let pointerAccelerationTypeKey = "HIDPointerAccelerationType"
    static let pointerAccelerationKey = "HIDPointerAcceleration"
    static let mouseAccelerationKey = "HIDMouseAcceleration"
    static let trackpadAccelerationType = "HIDTrackpadAcceleration"

    static func validatedRegistryID(_ value: UInt64?) -> UInt64? {
        guard let value, value != 0 else { return nil }
        return value
    }

    static func isRestorableKey(_ key: String) -> Bool {
        key == linearScalingKey || key == pointerAccelerationKey || key == mouseAccelerationKey
    }

    static func targetValue(for key: String,
                            originalIsBoolean: Bool) -> MouseAccelerationStoredValue {
        if key == linearScalingKey {
            return MouseAccelerationStoredValue(rawValue: 1, isBoolean: originalIsBoolean)
        }
        return MouseAccelerationStoredValue(rawValue: -1, isBoolean: false)
    }
}

/// Watch mouse services without opening input devices, which can require Input Monitoring.
final class MouseServiceObservation {
    private let port: IONotificationPortRef
    private var iterators: [io_iterator_t] = []
    /// The services whose acceleration is set, not the devices behind them. The
    /// kernel compares these two with every usage a service has: a receiver or a
    /// keyboard that is also a mouse names another one as its primary usage.
    static var mice: CFMutableDictionary {
        let match = IOServiceMatching("IOHIDEventService") as NSMutableDictionary
        match[kIOHIDDeviceUsagePageKey] = kHIDPage_GenericDesktop
        match[kIOHIDDeviceUsageKey] = kHIDUsage_GD_Mouse
        return match
    }
    private let onChange: () -> Void

    init?(onChange: @escaping () -> Void) {
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return nil }
        self.port = port
        self.onChange = onChange
        IONotificationPortSetDispatchQueue(port, .main)
        for notification in [kIOFirstMatchNotification, kIOTerminatedNotification] {
            var iterator: io_iterator_t = 0
            let result = IOServiceAddMatchingNotification(
                port, notification, Self.mice,
                { context, iterator in
                    MouseServiceObservation.drain(iterator)
                    guard let context else { return }
                    Unmanaged<MouseServiceObservation>.fromOpaque(context).takeUnretainedValue().onChange()
                },
                Unmanaged.passUnretained(self).toOpaque(), &iterator
            )
            if iterator != 0 { iterators.append(iterator) }
            guard result == KERN_SUCCESS else { return nil }
            // Drain the initial matches to arm the notification without reporting a change.
            Self.drain(iterator)
        }
    }

    private static func drain(_ iterator: io_iterator_t) {
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            IOObjectRelease(entry)
        }
    }

    deinit {
        for iterator in iterators { IOObjectRelease(iterator) }
        IONotificationPortDestroy(port)
    }
}
