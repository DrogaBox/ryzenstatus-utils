// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import DiskArbitration
import Foundation

/// Which drives are told to stop once their volumes are unmounted. Made-up
/// drives: nothing is unmounted or ejected here.
enum DiskStopTests {
    static func run(_ suite: TestSuite) {
        typealias Media = DiskSupport.DriveMedia
        let media: [String: Media] = [
            "disk0": Media(isInternal: true, isRemovable: false, isEjectable: false, bus: "USB"),
            "disk5": Media(isInternal: false, isRemovable: false, isEjectable: false, bus: "USB"),
            "disk6": Media(isInternal: false, isRemovable: false, isEjectable: false, bus: "FireWire"),
            "disk7": Media(isInternal: false, isRemovable: true, isEjectable: true, bus: "USB"),
            "disk8": Media(isInternal: nil, isRemovable: false, isEjectable: false, bus: "USB"),
            "disk9": Media(isInternal: false, isRemovable: nil, isEjectable: nil, bus: "USB"),
        ]
        func stopped(_ drives: Set<String>, held: Set<String> = []) -> [String] {
            DiskSupport.drivesToStop(drives, held: held) { media[$0] }
        }
        suite.expect(stopped(["disk6", "disk5"]) == ["disk5", "disk6"], "an external hard disk is told to stop, once each")
        suite.expect(stopped(["disk5", "disk6"], held: ["disk5"]) == ["disk6"], "never one with another volume in use")
        suite.expect(stopped(["disk0"]).isEmpty, "never an internal one")
        suite.expect(stopped(["disk7"]).isEmpty, "a card or an image already left with the system's own eject")
        suite.expect(stopped(["disk8", "disk9", "disk99"]).isEmpty, "one that does not say what it is stays alone")

        // Inside a PC, on a controller that lets its disks be changed while it runs.
        func stops(on bus: String?) -> Bool {
            !DiskSupport.drivesToStop(["disk5"], held: []) { _ in
                Media(isInternal: false, isRemovable: false, isEjectable: false, bus: bus)
            }.isEmpty
        }
        suite.expect(stops(on: "USB") && stops(on: "FireWire"), "a drive on a cable is told to stop")
        for bus in ["SATA", "ATA", "PCI", "PCI-Express", "NVMe", "Apple Fabric", ""] {
            suite.expect(!stops(on: bus), "a disk on \(bus) that calls itself external is left alone")
        }
        suite.expect(!stops(on: nil), "and so is one that does not say its bus")

        let mounts = [("disk6s1", false), ("disk6s2s1", false), ("disk7s1", false), ("disk7s2", true), ("disk5s1", false)]
        suite.expect(DiskSupport.hiddenContainers(mounts, of: "disk5") == ["disk6"],
                     "a hidden snapshot goes first, and a container with a volume in sight stays")

        suite.expect(DiskSupport.meansUnsupported(Int32(truncatingIfNeeded: kDAReturnUnsupported))
                     && DiskSupport.meansUnsupported(0xC000 | ENOTSUP),
                     "a drive that has no way to stop is no failure")
        suite.expect(!DiskSupport.meansUnsupported(Int32(truncatingIfNeeded: kDAReturnBusy))
                     && !DiskSupport.meansUnsupported(0xC000 | EBUSY), "a busy one is")

        // Reading only: the disk this Mac started from, by way of its container.
        let root = DiskProtectionService.drives(under: [URL(fileURLWithPath: "/")])
        suite.expect(root.allSatisfy { DiskProtectionService.drives(holding: $0) == [$0] },
                     "the drive under a volume is the one at the top (\(root))")
        suite.expect(DiskProtectionService.drives(holding: "disk99999") == nil, "a disk that is not there has none")

        // Both places that eject disks go through it, and know the drives before the volumes go.
        for path in ["QuickTools/QuickTogglesService.swift", "Metrics/DiskProtectionService.swift"] {
            let parts = SourceText.service(path).components(separatedBy: "unmountAndEjectDevice(at:")
            suite.expect(parts.count == 2 && parts[0].contains("drives(under:") && parts[1].contains("stopDrives(drives)"),
                         "\(path) stops the drives that it emptied")
        }
    }
}
