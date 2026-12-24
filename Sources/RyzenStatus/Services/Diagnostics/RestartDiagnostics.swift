// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// How the session before this one ended, from what the machine keeps: the
/// start and shutdown records of macOS, the panic reports, and the reset
/// status register of AMD's chipset when the kext can read it.
///
/// The "previous shutdown cause" that the kernel prints is left out on
/// purpose. It is the SMC key MSSD, and VirtualSMC answers a fixed 5 (a
/// normal shutdown) for it, after a power cut too.
enum RestartDiagnostics {
    enum Cause: Equatable, CaseIterable {
        case normal
        case kernelPanic
        case powerButton
        case resetButton
        case overheating
        case watchdog
        case processorError
        /// Not in order, and the chipset answered without naming a cause.
        case powerLoss
        case unknown
    }

    enum Record { case start, shutdown }

    struct Evidence {
        /// Nil when macOS has no record of the session before.
        var endedInOrder: Bool?
        /// The name of the panic report written since this start.
        var panicReport: String?
        /// False when this account may not read the panic reports.
        var panicReportsRead = true
        /// The chipset's register, nil when nothing can read it.
        var chipset: UInt32?
        var startedAt: Date?
    }

    struct Report: Equatable {
        let cause: Cause
        /// What the chipset recorded, when it is more than one cause.
        var candidates: [Cause] = []
        var endedInOrder: Bool?
        var panicReport: String?
        var panicReportsRead = true
        var chipset: UInt32?
        var startedAt: Date?

        var level: SystemCheckLevel {
            switch cause {
            case .normal: return .good
            case .kernelPanic, .overheating, .processorError: return .problem
            case .powerButton, .resetButton, .watchdog, .powerLoss: return .check
            case .unknown: return endedInOrder == nil ? .info : .check
            }
        }
    }

    /// The register keeps a bit until somebody clears it or the power goes, so
    /// one can be left from an earlier restart. It is believed only when macOS
    /// did not shut down in order, and only when it names a single cause.
    static func evaluate(_ evidence: Evidence) -> Report {
        func report(_ cause: Cause, _ candidates: [Cause] = []) -> Report {
            Report(cause: cause, candidates: candidates, endedInOrder: evidence.endedInOrder,
                   panicReport: evidence.panicReport, panicReportsRead: evidence.panicReportsRead,
                   chipset: evidence.chipset, startedAt: evidence.startedAt)
        }
        // A panic can also come after the shutdown record, on the way out.
        if evidence.panicReport != nil { return report(.kernelPanic) }
        guard let endedInOrder = evidence.endedInOrder else { return report(.unknown) }
        if endedInOrder { return report(.normal) }
        // It may have been a panic, and the register does not know of those.
        guard evidence.panicReportsRead else { return report(.unknown) }
        guard let chipset = evidence.chipset else { return report(.unknown) }
        let recorded = recordedCauses(chipset)
        if recorded.count == 1 { return report(recorded[0]) }
        if recorded.count > 1 { return report(.unknown, recorded) }
        return report(chipset & namedBits == 0 ? .powerLoss : .unknown)
    }

    // MARK: - The chipset's register (FCH::PM::S5_RESET_STATUS)

    /// The bits that name a cause on their own.
    private static let causeBits: [(cause: Cause, bits: [UInt32])] = [
        (.powerButton, [1]),                 // held for four seconds
        (.resetButton, [16]),
        (.overheating, [0, 9]),              // thermal trip pin, the processor's own limit
        (.watchdog, [25]),
        (.processorError, [23, 27, 30]),     // processor shutdown, uncorrected error, parity
    ]

    /// Every bit with a known meaning. The rest of them (17 to 21) are a restart
    /// asked for by software, which every normal restart leaves behind, or
    /// the remote management and pins that a desktop board does not use.
    static let namedBits: UInt32 = [0, 1, 2, 4, 9, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 29, 30, 31]
        .reduce(0) { $0 | 1 << $1 }

    static func recordedCauses(_ register: UInt32) -> [Cause] {
        causeBits.filter { $0.bits.contains { register & (1 << $0) != 0 } }.map(\.cause)
    }

    // MARK: - The records of macOS

    /// `records` are the start and shutdown records, newest first, and
    /// `startedAt` the start that macOS keeps for this session. Nil when this
    /// start is not the newest one, or when nothing is recorded before it.
    static func endedInOrder(_ records: some Sequence<(record: Record, seconds: Int)>, startedAt: Int?) -> Bool? {
        var iterator = records.makeIterator()
        guard let startedAt, let newest = iterator.next(), newest.record == .start,
              abs(newest.seconds - startedAt) <= 2 else { return nil }
        return iterator.next().map { $0.record == .shutdown }
    }

    /// The panic report written since this start, so about the session before
    /// it: a panic in this one would have ended it.
    static func panicReport(in files: [(name: String, modified: Date)], startedAt: Date) -> String? {
        files.filter { file in
            let name = file.name.lowercased()
            return !name.hasPrefix(".")
                && (name.hasSuffix(".panic") || (name.hasPrefix("panic-full") && name.hasSuffix(".ips")))
                && file.modified >= startedAt.addingTimeInterval(-60)
        }
        .max { $0.modified < $1.modified }?.name
    }
}
