// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Combine
import Foundation

/// Runs the USB, audio, sleep and restart checks for the Hardware Validation page.
/// Nothing runs at launch or on a timer: the page starts a read when it comes
/// on screen, results are reused for a while, and leaving the page stops the
/// power-log read (the one that costs seconds of CPU).
@MainActor
final class SystemChecksModel: ObservableObject {
    static let shared = SystemChecksModel()

    @Published private(set) var usb: USBMapDiagnostics.Report?
    @Published private(set) var audio: AudioPathDiagnostics.Report?
    @Published private(set) var sleep: SleepWakeDiagnostics.Summary?
    @Published private(set) var restart: RestartDiagnostics.Report?
    @Published private(set) var readingHardware = false
    @Published private(set) var readingSleep = false

    /// Hardware reads are cheap (IORegistry and CoreAudio) but devices come
    /// and go; the power log changes slowly and is expensive to read.
    static let hardwareReuse: TimeInterval = 60
    static let sleepReuse: TimeInterval = 10 * 60

    private var hardwareReadAt: Date?
    private var sleepReadAt: Date?
    private var sleepCancellation: BoundedProcessCancellation?
    /// Set by the fixed-results initializer: such a model never reads.
    private let fixed: Bool

    private init() { fixed = false }

    /// A model that shows the given results and never reads the system,
    /// for previews and offscreen renders of the sections.
    init(usb: USBMapDiagnostics.Report?, audio: AudioPathDiagnostics.Report?, sleep: SleepWakeDiagnostics.Summary?,
         restart: RestartDiagnostics.Report? = nil) {
        fixed = true
        self.usb = usb
        self.audio = audio
        self.sleep = sleep
        self.restart = restart
    }

    func pageAppeared() {
        refreshHardware(force: false)
        refreshSleep(force: false)
    }

    func pageDisappeared() {
        sleepCancellation?.cancel()
    }

    func refreshHardware(force: Bool) {
        guard !fixed, !readingHardware else { return }
        if !force, let hardwareReadAt, Date().timeIntervalSince(hardwareReadAt) < Self.hardwareReuse { return }
        readingHardware = true
        Task.detached(priority: .utility) { [weak self] in
            let usb = SystemDiagnosticsReader.usbReport()
            let audio = SystemDiagnosticsReader.audioReport()
            let restart = SystemDiagnosticsReader.restartReport()
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.usb = usb
                self.audio = audio
                self.restart = restart
                self.hardwareReadAt = Date()
                self.readingHardware = false
            }
        }
    }

    func refreshSleep(force: Bool) {
        guard !fixed, !readingSleep else { return }
        if !force, let sleepReadAt, Date().timeIntervalSince(sleepReadAt) < Self.sleepReuse { return }
        readingSleep = true
        let cancellation = BoundedProcessCancellation()
        sleepCancellation = cancellation
        Task.detached(priority: .utility) { [weak self] in
            let summary = SystemDiagnosticsReader.sleepSummary(cancellation: cancellation)
            await MainActor.run { [weak self] in
                guard let self else { return }
                if self.sleepCancellation === cancellation { self.sleepCancellation = nil }
                self.readingSleep = false
                // A cancelled or failed read keeps the previous result.
                guard let summary else { return }
                self.sleep = summary
                self.sleepReadAt = Date()
            }
        }
    }
}
