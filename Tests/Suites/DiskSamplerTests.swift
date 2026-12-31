// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Darwin
import Foundation

/// What the disk readings are made of, with counters and mounts made up here.
enum DiskSamplerTests {
    static func run(_ suite: TestSuite) {
        sharedCounter(suite)
    }

    private static func sharedCounter(_ suite: TestSuite) {
        let sampler = DiskSampler()
        func ask(_ disk: String, _ read: UInt64, _ written: UInt64, at time: TimeInterval) -> DiskSampler.Activity {
            sampler.ratesAndTotals(for: disk, counters: DiskIOCounters(read: read, written: written), now: time)
        }
        for _ in 0..<2 { _ = ask("disk0", 100, 200, at: 1) }
        _ = ask("disk1", 0, 0, at: 1)
        let volumes = (0..<3).map { _ in ask("disk0", 140, 260, at: 3) }
        suite.expect(volumes.allSatisfy { $0.readBytesPerSec == 20 && $0.writeBytesPerSec == 30 },
                     "every volume of a disk shows its speed (\(volumes.map(\.readBytesPerSec)))")
        suite.expect(volumes.allSatisfy { $0.totalRead == 40 && $0.totalWritten == 60 },
                     "and each byte is counted once")
        suite.expect(ask("disk1", 0, 0, at: 3) == (0, 0, 0, 0), "another disk has readings of its own")
        let next = (0..<2).map { _ in ask("disk0", 150, 260, at: 4) }
        suite.expect(next.allSatisfy { $0.readBytesPerSec == 10 && $0.writeBytesPerSec == 0 && $0.totalRead == 50 },
                     "the next sample starts from this one")
        let late = ask("disk0", 900, 900, at: 60)
        suite.expect(late.readBytesPerSec == nil && late.totalRead == 50, "a long pause still gives no speed")
    }
}
