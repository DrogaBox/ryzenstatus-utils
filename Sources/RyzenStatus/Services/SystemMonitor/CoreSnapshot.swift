// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// Snapshot of a single AMD GPU device from kext telemetry (selectors 27-30).
public struct GPUDeviceSnapshot: Identifiable, Equatable {
    public let id: Int
    /// GPU temperature in °C. 0 if unavailable.
    public let temperature: Double
    /// GPU power in watts. 0 if unavailable.
    public let power: Double
    /// Whether this GPU supports power reading.
    public let supportsPower: Bool
    /// The registry entry id of the card's PCI device; nil when it is not known.
    public let registryEntryID: UInt64?

    public init(id: Int, temperature: Double, power: Double, supportsPower: Bool, registryEntryID: UInt64? = nil) {
        self.id = id
        self.temperature = temperature
        self.power = power
        self.supportsPower = supportsPower
        self.registryEntryID = registryEntryID
    }
}

/// Snapshot of a single logical core's state during one telemetry interval.
public struct CoreSnapshot: Identifiable, Equatable {
    public let id: Int
    public let freqMHz: Float
    public let loadPct: Float
    /// The kernel's share of `loadPct`, so graphs can stack system time over user time.
    public let systemPct: Float
    public let isLogical: Bool
    
    // CPPC / Core Ranking (optional, for Ryzen 3000/5000+ support)
    public let cppcScore: UInt8?
    public let cppcScoreEstimated: Bool
    public let coreRank: Int?

    public init(
        id: Int,
        freqMHz: Float,
        loadPct: Float,
        isLogical: Bool,
        cppcScore: UInt8? = nil,
        cppcScoreEstimated: Bool = false,
        coreRank: Int? = nil,
        systemPct: Float = 0
    ) {
        self.id = id
        self.freqMHz = freqMHz
        self.loadPct = loadPct
        self.systemPct = systemPct
        self.isLogical = isLogical
        self.cppcScore = cppcScore
        self.cppcScoreEstimated = cppcScoreEstimated
        self.coreRank = coreRank
    }

    /// A short name for each thread of a snapshot: "C1T1" and "C1T2" are the
    /// two threads of core 1, and "C1" is core 1 where cores have one thread.
    /// The second thread of a core comes right after the first.
    static func shortNames(_ cores: [CoreSnapshot]) -> [String] {
        let hasThreads = cores.contains(where: \.isLogical)
        var core = 0, thread = 0
        return cores.map {
            if $0.isLogical, core > 0 { thread += 1 } else { core += 1; thread = 1 }
            return hasThreads ? "C\(core)T\(thread)" : "C\(core)"
        }
    }
}
