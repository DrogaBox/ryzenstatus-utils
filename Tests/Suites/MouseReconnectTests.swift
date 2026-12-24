// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation
import IOKit.hid

/// Noticing a mouse that comes back, without reading what it sends.
enum MouseReconnectTests {
    static func run(_ suite: TestSuite) {
        var changes = 0
        weak var previous: MouseServiceObservation?
        for _ in 0..<2 {
            let observation = MouseServiceObservation { changes += 1 }
            suite.expect(observation != nil && changes == 0,
                         "watching starts without reporting the mice already there")
            previous = observation
        }
        suite.expect(previous == nil, "stopping releases the watcher, so it can start again")

        // What is watched is what the setting is applied to, also a keyboard
        // that is a mouse too. A Mac with no mouse has nothing to compare.
        let watched = services(matching: MouseServiceObservation.mice)
        let mice = services(matching: IOServiceMatching("IOHIDEventService")).filter { $0.value }
        suite.expect(Set(watched.keys) == Set(mice.keys),
                     "every mouse is watched and nothing else (\(watched.keys.sorted()), \(mice.keys.sorted()))")

        lookalikes(suite)

        let service = SourceText.service("MouseAcceleration/MouseAccelerationService.swift")
        suite.expect(service.contains("MouseServiceObservation") && !service.contains("IOHIDManagerOpen"),
                     "no input device is opened, which would need Input Monitoring")
    }

    /// Two mice, or two services of one, that nothing tells apart.
    private static func lookalikes(_ suite: TestSuite) {
        func identity(serial: String? = nil, location: Int64 = 100) -> MouseAccelerationDeviceIdentity {
            .init(vendorID: 1, productID: 2, locationID: location, transport: "USB", physicalUniqueID: nil,
                  serialNumber: serial)
        }
        func entry(_ id: UInt64, _ value: Int64, _ identity: MouseAccelerationDeviceIdentity,
                   key: String = MouseAccelerationSupport.linearScalingKey) -> MouseAccelerationRecoveryEntry {
            .init(registryID: id, identity: identity, key: key, original: .init(rawValue: value, isBoolean: true))
        }
        func restores(_ entries: [MouseAccelerationRecoveryEntry], to count: Int) -> Bool {
            MouseAccelerationRecoveryJournal(bootTime: 1, entries: entries).canRestore(entries[0], toLookalikes: count)
        }
        let twin = identity(serial: "000000000001")
        suite.expect(restores([entry(1, 0, twin), entry(2, 0, identity(serial: "000000000001", location: 200))], to: 2),
                     "two mice that share a serial number and a value both get it back")
        suite.expect(!restores([entry(1, 0, twin), entry(2, 1, twin)], to: 2)
                     && !restores([entry(1, 0, twin), entry(2, 0, twin, key: MouseAccelerationSupport.mouseAccelerationKey)], to: 2),
                     "with different values none is guessed")
        suite.expect(restores([entry(1, 0, twin), entry(2, 1, identity(location: 300))], to: 2),
                     "another mouse's value does not get in the way")
        suite.expect(restores([entry(1, 0, twin), entry(2, 1, twin)], to: 1) && !restores([entry(1, 0, twin)], to: 0),
                     "one match is enough, as before, and no match restores nothing")

        let journal = MouseAccelerationRecoveryJournal(bootTime: 1, entries: [entry(1, 0, twin)])
        suite.expect(!journal.awaitsReturn(of: twin, connected: [1, 2]),
                     "a second mouse like the first gets the setting too")
        suite.expect(journal.awaitsReturn(of: twin, connected: [2]),
                     "but not while the value of one that left may still be on it")
        suite.expect(!journal.awaitsReturn(of: identity(location: 300), connected: [2]), "a different mouse waits for nobody")
    }

    /// The services a match finds, by registry id, and whether each has the
    /// usage of a mouse among its own.
    private static func services(matching match: CFMutableDictionary) -> [UInt64: Bool] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, match, &iterator) == KERN_SUCCESS else { return [:] }
        defer { IOObjectRelease(iterator) }
        var found: [UInt64: Bool] = [:]
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            var id: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(entry, &id) == KERN_SUCCESS else { continue }
            let pairs = IORegistryEntryCreateCFProperty(entry, kIOHIDDeviceUsagePairsKey as CFString, nil, 0)?
                .takeRetainedValue() as? [[String: Int]] ?? []
            found[id] = pairs.contains {
                $0[kIOHIDDeviceUsagePageKey] == kHIDPage_GenericDesktop && $0[kIOHIDDeviceUsageKey] == kHIDUsage_GD_Mouse
            }
        }
        return found
    }
}
