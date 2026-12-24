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

        let service = SourceText.service("MouseAcceleration/MouseAccelerationService.swift")
        suite.expect(service.contains("MouseServiceObservation") && !service.contains("IOHIDManagerOpen"),
                     "no input device is opened, which would need Input Monitoring")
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
