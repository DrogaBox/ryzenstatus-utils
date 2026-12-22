// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation
import IOKit

/// The `PerformanceStatistics` of every graphics accelerator, read once for
/// all who want it at the same moment.
///
/// Copying that property is a trip to the kernel that keeps the caller for
/// about a millisecond (RX 6800 XT, a sample of the running app). The
/// accelerator cache and the per-card readings each made it on every tick of
/// the monitor, for the same numbers.
final class AcceleratorStatistics: @unchecked Sendable {
    struct Service {
        /// The driver's own class for an RX 6000 accelerator, or a subclass.
        var isRadeonX6000: Bool
        /// The PCI node of the AMD card behind it, nil for another vendor's.
        var card: (deviceID: UInt32, entryID: UInt64)?
        var statistics: [String: Any]
    }

    static let shared = AcceleratorStatistics()

    /// Shorter than either reader's own interval, so none of them ever gets
    /// the numbers of its previous round.
    static let lifetime: TimeInterval = 0.4

    private let read: () -> [Service]
    private let lock = NSLock()
    private var services: [Service] = []
    private var readAt: TimeInterval = -.infinity

    init(read: @escaping () -> [Service] = AcceleratorStatistics.readRegistry) {
        self.read = read
    }

    /// Thread-safe. A caller that arrives during a read waits for it and
    /// shares its result.
    func current(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [Service] {
        lock.lock()
        defer { lock.unlock() }
        if now - readAt >= Self.lifetime {
            services = read()
            readAt = now
        }
        return services
    }

    /// The accelerator the single-GPU values come from: an RX 6000 before any
    /// other, in the registry's order.
    static func main(of services: [Service]) -> Service? {
        services.first(where: \.isRadeonX6000) ?? services.first
    }

    private static func readRegistry() -> [Service] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"),
                                           &iterator) == kIOReturnSuccess else { return [] }
        defer { IOObjectRelease(iterator) }
        var services: [Service] = []
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            guard let ref = IORegistryEntryCreateCFProperty(entry, "PerformanceStatistics" as CFString,
                                                            kCFAllocatorDefault, 0),
                  let statistics = ref.takeRetainedValue() as? [String: Any] else { continue }
            services.append(Service(isRadeonX6000: IOObjectConformsTo(entry, "AMDRadeonX6000_AMDGraphicsAccelerator") != 0,
                                    card: GPUControlCardDevice.card(from: entry, depth: 4),
                                    statistics: statistics))
        }
        return services
    }
}
