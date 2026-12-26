// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// The disk that the menu bar and the panel sum up.
enum StartupDiskTests {
    static func run(_ suite: TestSuite) {
        func disk(_ path: String, inside: Bool) -> DiskDeviceReading {
            DiskDeviceReading(id: path, name: path, mountPath: path, totalBytes: 100, freeBytes: 50, usedBytes: 50,
                              isInternal: inside, isRemovable: !inside, isEjectable: !inside)
        }
        func chosen(_ devices: [DiskDeviceReading]) -> String? { DiskReading(devices: devices).primaryDevice?.mountPath }
        let inside = disk("/Volumes/Inside", inside: true), outside = disk("/Volumes/Outside", inside: false)
        suite.expect(chosen([inside, disk("/", inside: false)]) == "/",
                     "a Mac started from an external disk shows that disk")
        suite.expect(chosen([outside, disk("/", inside: true), inside]) == "/", "the usual startup disk stays first")
        suite.expect(chosen([outside, inside]) == inside.mountPath && chosen([outside]) == outside.mountPath
                     && chosen([]) == nil, "without it, an internal disk and then any other")
        for file in ["App/MenuBarRenderer.swift", "UI/MenuPanel/MetricDetailView.swift"] {
            suite.expect(SourceText.file(file).contains("reading?.primaryDevice"), "\(file) shows the same one")
        }
    }
}
