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

        // Every service the watcher is told about is a mouse. A Mac with none
        // connected has nothing to compare.
        var iterator: io_iterator_t = 0
        suite.expect(IOServiceGetMatchingServices(kIOMainPortDefault, MouseServiceObservation.mice, &iterator)
                     == KERN_SUCCESS, "the services of mice can be asked for")
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            let usage = IORegistryEntryCreateCFProperty(entry, "PrimaryUsage" as CFString, nil, 0)?
                .takeRetainedValue() as? Int
            suite.expect(usage == kHIDUsage_GD_Mouse, "only mice are watched (\(String(describing: usage)))")
            IOObjectRelease(entry)
        }
        IOObjectRelease(iterator)

        let service = SourceText.service("MouseAcceleration/MouseAccelerationService.swift")
        suite.expect(service.contains("MouseServiceObservation") && !service.contains("IOHIDManagerOpen"),
                     "no input device is opened, which would need Input Monitoring")
    }
}
