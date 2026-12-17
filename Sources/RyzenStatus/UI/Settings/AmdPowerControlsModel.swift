// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Combine
import Foundation
import SwiftUI

/// Shared observable model for AMD Ryzen Power Controls.
/// Bridges and deduplicates state between the menu bar panel (`AmdControlSection`)
/// and the Settings window (`AmdPowerSettingsView`).
@MainActor
final class AmdPowerControlsModel: ObservableObject {
    static let shared = AmdPowerControlsModel()

    @Published var selectedEpp: UInt8 = 127
    /// Selector 23 readback: CPPC active mode and the EPP the kext holds
    /// (nil when the kext did not answer), refreshed by every sync.
    @Published private(set) var cppcActiveMode: Bool = false
    @Published private(set) var cppcCurrentEPP: UInt8?
    @Published var cppcSupported: Bool = false
    @Published var cpbSupported: Bool = false
    @Published var legacyPstateAllowed: Bool = false
    @Published var selectedPState: Int = 0
    @Published var validPStateLabels: [String] = []

    @Published var corePerformanceBoost: Bool = true
    @Published var ppmEnabled: Bool = false
    @Published var lpmEnabled: Bool = false

    @Published var privilegeWarning: String?
    /// Status of the last failed write; a warning can be a non-privilege
    /// refusal, so Hardware Validation must not use the text alone.
    @Published private(set) var lastWriteStatus: kern_return_t?
    @Published var isLoading: Bool = false

    /// What the kext decoded about this CPU (selector 7 family/model/cores,
    /// selector 26 profile), copied on every sync for the hardware-validation
    /// report. Not published: no view draws them, they only travel in text.
    private(set) var kextCpuFamily = 0
    private(set) var kextCpuModel = 0
    private(set) var kextPhysicalCores = 0
    private(set) var kextCpuProfile = ProcessorModel.CPUProfile()

    // Rolling history for the AMD panel graphs — 60 samples, at least 2.5 s
    // apart (about 3 min at the 3 s poll) however many surfaces call
    // syncFromKext. Sampled inside syncFromKext, so no new timers.
    @Published private(set) var packagePowerHistory: [Double] = []
    @Published private(set) var packageTempHistory: [Double] = []
    private static let historyCapacity = 60
    private var lastHistorySampleAt: TimeInterval?

    // One 3 s kext poll shared by every surface that shows live AMD state,
    // reference-counted so two open surfaces do not poll twice.
    private var liveSyncDemand = AmdLiveSyncDemand()
    private var liveSyncTask: Task<Void, Never>?

    /// True while a hardware write is queued or running; the Apply buttons
    /// disable on it. Writes themselves wait their turn on `writeTail`.
    @Published private(set) var isWriting = false
    private var pendingWrites = 0
    private var writeTail: Task<kern_return_t, Never>?

    /// Bumped by every user write. A sync that started before the write
    /// carries the old value and must not put it back on the control.
    private var userWriteGeneration = 0
    /// A sync asked for while one was in flight (after a failed write)
    /// runs once the current one finishes instead of being dropped.
    private var resyncRequested = false

    // SMU boost telemetry (selector 43) — refreshed inside syncFromKext's
    // detached kext batch. `fastestCoreIndex` is nil while the kext cache is
    // cold or the raw 0x59 word does not decode; `fastestCoreRaw` then carries
    // the undecoded word for display.
    @Published private(set) var maxBoostFreqMHz: UInt32 = 0
    @Published private(set) var fastestCoreIndex: Int?
    @Published private(set) var fastestCoreRaw: UInt32 = 0

    // ProcessorParameters (0x6F) + cHTC limit cache — refreshed inside
    // SyncFromKext's detached kext batch alongside the boost telemetry.
    // `procParamsPolled` is false until the kext timer's one-shot 0x6F read
    // has succeeded this boot; `chtcLimitCelsius` stays nil until a write
    // succeeds (or the kext reports a cache from an earlier write).
    @Published private(set) var procParamsRaw: UInt32 = 0
    @Published private(set) var procParamsPolled = false
    @Published private(set) var chtcLimitCelsius: Int?

    // SMU firmware version (0x02, one-shot) + active PBO scalar (0x6C,
    // rides the boost throttle) — refreshed inside syncFromKext's detached
    // kext batch. `smuVersionPolled` distinguishes "not read yet" from a
    // cached answer; `activeScalarRaw` stays 0 until the timer succeeds.
    @Published private(set) var smuVersionRaw: UInt32 = 0
    @Published private(set) var smuVersionPolled = false
    @Published private(set) var activeScalarRaw: UInt32 = 0

    // OC capability + mode cache (selectors 49/50). `ocModeCode` mirrors
    // the kext's cache: 0 = this driver never touched OC mode this boot
    // (honestly unknown), 1 = enabled via 0x5A, 2 = disabled via 0x5B.
    @Published private(set) var ocSupported = false
    @Published private(set) var ocModeCode: UInt64 = 0

    // OC heat throttle (selector 49 [4..6], kext 3.45.0+). Nil while the
    // kext holds no lowered fixed frequency, and on kexts that send only the
    // four slots of 1.28.0.
    @Published private(set) var ocThermal: AMDOcThermal?

    /// The package limit the throttle works to: the cHTC written this boot,
    /// or the kext's own 90 °C when none was.
    var ocThermalLimitCelsius: Int { chtcLimitCelsius ?? 90 }

    // Frequency-override support flag (selector 49 [3], promoted from
    // reserved-0 in 1.28.0) + selector-52 cache. 0 MHz slots mean "never
    // written by this driver this boot" — never fabricated state.
    @Published private(set) var ocFreqSupported = false
    @Published private(set) var ocFreqAllCoresMHz: UInt32 = 0
    @Published private(set) var ocFreqPerCcdMHz: [UInt32] = []
    @Published private(set) var kextCcdCount: Int = 0

    // PM-table plumbing snapshot info (selector 56). All diagnostic —
    // `pmTableValid` is false until the timer's first successful capture.
    @Published private(set) var pmTableVersionRaw: UInt32 = 0
    @Published private(set) var pmTableVersionPolled = false
    @Published private(set) var pmTableSizeBytes: UInt32 = 0
    @Published private(set) var pmTableBase: UInt64 = 0
    @Published private(set) var pmTableValid = false
    @Published private(set) var pmTableAgeMs: UInt64 = 0
    // Decoded per-core/package telemetry (nil until a known-version
    // snapshot is captured — unknown versions stay unparsed, fail closed).
    @Published private(set) var pmTableDecoded: AMDSmuPMTable.Decoded?
    // Per-core rolling windows for the panel sparklines — [slot → history],
    // clock in MHz and temp in °C. Sampled on the same syncFromKext tick as
    // every other history here (no new timers); cleared whenever the decode
    // goes away (kext unload / undecodable version) so stale windows never show.
    @Published private(set) var pmCoreClockHistory: [Int: [Double]] = [:]
    @Published private(set) var pmCoreTempHistory: [Int: [Double]] = [:]

    // On-demand mailbox health report (selector 58). Never polled in the
    // sync tick — the kext adds real SMU mailbox traffic to answer, so this
    // only updates when the user asks for it (Diagnostics bundle button) or
    // when a sync happens to run after such a request. Nil until the first
    // successful run on a 3.34.13+ kext with privileges.
    @Published private(set) var smuDiagnostics: AMDSmuDiagnostics.Report?
    /// Selector 62: what this CPU accepts and what this driver wrote. nil
    /// while the kext is unreachable or predates 3.40.0.
    @Published private(set) var powerControlState: AMDPowerControlState?
    var powerCapabilities: AMDPowerCapabilities { powerControlState?.capabilities ?? [] }
    /// Selector 34: CC6 idle state, nil while the kext is unreachable.
    @Published private(set) var c6Policy: AMDCStatePolicy?
    @Published private(set) var smuDiagnosticsDenied = false

    /// Re-entrancy guard for `syncFromKext`. User writes no longer check it:
    /// every caller binds through `Binding(get:set:)`, so a sync never reaches
    /// a setter, and `userWriteGeneration` keeps a write from being undone.
    private(set) var isSyncingFromKext: Bool = false

    private var cancellables = Set<AnyCancellable>()

    private init() {
        // Mirror UserDefaults on init
        self.corePerformanceBoost = UserDefaults.standard.object(forKey: DefaultsKey.amdCpbEnabled) as? Bool ?? true
        self.ppmEnabled = UserDefaults.standard.bool(forKey: DefaultsKey.amdPpmEnabled)
        self.lpmEnabled = UserDefaults.standard.bool(forKey: DefaultsKey.amdLpmEnabled)

        // Observe preset controller privilege messages reactively
        AmdPresetController.shared.$privilegeMessage
            .receive(on: DispatchQueue.main)
            .sink { [weak self] msg in
                if let msg = msg {
                    self?.privilegeWarning = msg
                }
            }
            .store(in: &cancellables)
    }

    // MARK: - Actions

    func setEPP(_ value: UInt8) {
        let previous = AmdSettingsStore.shared.manualEpp
        AmdSettingsStore.shared.manualEpp = value
        userWriteGeneration &+= 1
        selectedEpp = value
        Task {
            let res = await self.sendEPP(value)
            if res != KERN_SUCCESS, AmdSettingsStore.shared.manualEpp == value {
                AmdSettingsStore.shared.manualEpp = previous
            }
        }
    }

    /// The EPP the user chose by hand: the picker's last value, else the
    /// applied preset's. nil when they never chose one.
    var manualEPPIntent: UInt8? {
        AmdSettingsStore.shared.manualEpp ?? AMDPowerPreset.saved()?.eppValue
    }

    /// Writes the manual EPP again, through the same ordered write queue as
    /// the picker: once a kext that applies EPP has loaded (it holds none of
    /// the user's) and when Auto EPP is switched off. Without a manual choice
    /// it writes `fallback`, or nothing. Callers keep it away from Gaming Mode.
    /// Returns the kext's answer, nil when nothing was written.
    @discardableResult
    func restoreManualEPP(fallback: UInt8? = nil) async -> kern_return_t? {
        guard let value = manualEPPIntent ?? fallback else { return nil }
        userWriteGeneration &+= 1
        selectedEpp = value
        return await sendEPP(value)
    }

    @discardableResult
    private func sendEPP(_ value: UInt8) async -> kern_return_t {
        let res = await perform { await ProcessorModel.shared.setCPPCEPPValue(epp: value) }
        if res == kIOReturnUnsupported {
            // The kext would store the value and change nothing; say so
            // instead of letting the picker look applied.
            privilegeWarning = L10n.shared.amdPower.eppNotApplied
            lastWriteStatus = res
        } else {
            await reportWriteFailure(res)
        }
        return res
    }

    /// Puts boost and PPM/LPM back to the user's own choices (the toggles'
    /// last values, boost on by default) when Auto EPP stops switching them.
    func restoreManualBoost() async {
        let defaults = UserDefaults.standard
        let cpb = defaults.object(forKey: DefaultsKey.amdCpbEnabled) as? Bool ?? true
        let ppm = defaults.bool(forKey: DefaultsKey.amdPpmEnabled)
        let lpm = defaults.bool(forKey: DefaultsKey.amdLpmEnabled)
        userWriteGeneration &+= 1
        corePerformanceBoost = cpb
        ppmEnabled = ppm
        lpmEnabled = lpm
        // PPM and LPM share one kext limit: switch the one going off first.
        let res = await perform {
            let model = ProcessorModel.shared
            let cpbRes = await model.setCPB(enabled: cpb)
            let offRes = lpm ? await model.setPPM(enabled: false) : await model.setLPM(enabled: false)
            let onRes = lpm ? await model.setLPM(enabled: true) : await model.setPPM(enabled: ppm)
            return [cpbRes, offRes, onRes].first { $0 != KERN_SUCCESS } ?? KERN_SUCCESS
        }
        await reportWriteFailure(res)
    }

    func setCPB(_ enabled: Bool) {
        let previous = UserDefaults.standard.object(forKey: DefaultsKey.amdCpbEnabled) as? Bool
        userWriteGeneration &+= 1
        corePerformanceBoost = enabled
        UserDefaults.standard.set(enabled, forKey: DefaultsKey.amdCpbEnabled)
        Task {
            let res = await perform { await ProcessorModel.shared.setCPB(enabled: enabled) }
            if res != KERN_SUCCESS {
                if let previous {
                    UserDefaults.standard.set(previous, forKey: DefaultsKey.amdCpbEnabled)
                } else {
                    UserDefaults.standard.removeObject(forKey: DefaultsKey.amdCpbEnabled)
                }
            }
            await self.reportWriteFailure(res)
        }
    }

    func setPPM(_ enabled: Bool) {
        let previousPpm = UserDefaults.standard.bool(forKey: DefaultsKey.amdPpmEnabled)
        let previousLpm = UserDefaults.standard.bool(forKey: DefaultsKey.amdLpmEnabled)
        userWriteGeneration &+= 1
        ppmEnabled = enabled
        if enabled { lpmEnabled = false }
        UserDefaults.standard.set(enabled, forKey: DefaultsKey.amdPpmEnabled)
        UserDefaults.standard.set(lpmEnabled, forKey: DefaultsKey.amdLpmEnabled)
        Task {
            let res = await perform { await ProcessorModel.shared.setPPM(enabled: enabled) }
            if res != KERN_SUCCESS {
                UserDefaults.standard.set(previousPpm, forKey: DefaultsKey.amdPpmEnabled)
                UserDefaults.standard.set(previousLpm, forKey: DefaultsKey.amdLpmEnabled)
            }
            await self.reportWriteFailure(res)
        }
    }

    func setLPM(_ enabled: Bool) {
        let previousLpm = UserDefaults.standard.bool(forKey: DefaultsKey.amdLpmEnabled)
        let previousPpm = UserDefaults.standard.bool(forKey: DefaultsKey.amdPpmEnabled)
        userWriteGeneration &+= 1
        lpmEnabled = enabled
        if enabled { ppmEnabled = false }
        UserDefaults.standard.set(enabled, forKey: DefaultsKey.amdLpmEnabled)
        UserDefaults.standard.set(ppmEnabled, forKey: DefaultsKey.amdPpmEnabled)
        Task {
            let res = await perform { await ProcessorModel.shared.setLPM(enabled: enabled) }
            if res != KERN_SUCCESS {
                UserDefaults.standard.set(previousLpm, forKey: DefaultsKey.amdLpmEnabled)
                UserDefaults.standard.set(previousPpm, forKey: DefaultsKey.amdPpmEnabled)
            }
            await self.reportWriteFailure(res)
        }
    }

    /// CC6 idle (selector 61). The choice is kept, so it comes back when the
    /// kext reloads after a reboot (`reapplyC6Idle`).
    func setC6Idle(_ on: Bool) {
        let previous = AmdSettingsStore.shared.c6IdleEnabled
        userWriteGeneration &+= 1
        AmdSettingsStore.shared.c6IdleEnabled = on
        Task {
            let res = await perform { ProcessorModel.shared.setC6Idle(on) }
            if res != KERN_SUCCESS {
                AmdSettingsStore.shared.c6IdleEnabled = previous
            }
            await self.reportWriteFailure(res)
            await self.syncFromKext()
        }
    }

    /// Puts the saved CC6 choice back on a freshly loaded kext, which always
    /// starts with CC6 off. Silent: nothing to report when the CPU lacks it.
    func reapplyC6Idle() async {
        guard AmdSettingsStore.shared.c6IdleEnabled,
              ProcessorModel.shared.getCStatePolicy()?.c6Available == true else { return }
        _ = await perform { ProcessorModel.shared.setC6Idle(true) }
    }

    /// OC VID (selector 65); the kext needs OC mode enabled by this driver.
    func setOcVoltage(millivolts: Int) {
        let vid = AMDOcVoltage.vid(millivolts: millivolts)
        Task {
            let res = await perform { ProcessorModel.shared.setOcVid(vid) }
            await self.reportWriteFailure(res)
            await self.syncFromKext()
        }
    }

    /// All-core Curve Optimizer margin (selector 66); replaces every
    /// per-core margin.
    func setCurveOptimizerAll(_ offset: Int8) {
        Task {
            let res = await perform { ProcessorModel.shared.setCurveOptimizerAll(offset) }
            await self.reportWriteFailure(res)
            await self.syncFromKext()
        }
    }

    /// Turns OC mode on or off (selector 50) and reads back what the kext
    /// holds right after, so the state row shows the result at once instead
    /// of on the next poll. With `resetScalar` the kext also writes the PBO
    /// scalar back to 1.0x; its selector-37 cache says whether that landed.
    func setOcMode(enable: Bool, resetScalar: Bool) async -> AMDOcMode.Outcome {
        userWriteGeneration &+= 1
        let status = await perform {
            ProcessorModel.shared.setOcMode(enable: enable, resetScalar: resetScalar)
        }
        let (cap, scalar) = await Task.detached(priority: .userInitiated) {
            (ProcessorModel.shared.getOcCapability(), ProcessorModel.shared.getPBOScalar())
        }.value
        if let cap { ocModeCode = cap.modeCode }
        if status != KERN_SUCCESS { lastWriteStatus = status }
        return AMDOcMode.outcome(enable: enable, status: status, codeAfter: cap?.modeCode,
                                 resetScalar: resetScalar, scalarAfterX100: scalar.map { Int($0) })
    }

    /// Boost frequency ceiling in MHz (selector 67).
    func setBoostLimit(mhz: UInt32) {
        Task {
            let res = await perform { ProcessorModel.shared.setBoostLimit(mhz: mhz) }
            await self.reportWriteFailure(res)
            await self.syncFromKext()
        }
    }

    func setPState(_ pstate: Int) {
        userWriteGeneration &+= 1
        let previous = selectedPState
        selectedPState = pstate
        Task {
            let res = await perform { await ProcessorModel.shared.setPState(state: pstate) }
            guard res != KERN_SUCCESS else { return }
            // A refused or ignored write must not stay shown as applied.
            if self.selectedPState == pstate { self.selectedPState = previous }
            self.lastWriteStatus = res
            if res == kIOReturnUnsupported {
                self.privilegeWarning = L10n.shared.amdPower.pstateNotApplied
            } else {
                self.privilegeWarning = AmdWriteStatus.localized(res)
            }
        }
    }

    /// Runs one kext write off the main thread, after every write queued
    /// before it. A second click waits its turn instead of being turned away
    /// as busy, so writes reach the kext in the order the user made them.
    func perform(_ write: @escaping @Sendable () async -> kern_return_t) async -> kern_return_t {
        let previous = writeTail
        pendingWrites += 1
        isWriting = true
        let task = Task.detached(priority: .userInitiated) { () -> kern_return_t in
            _ = await previous?.value
            return await write()
        }
        writeTail = task
        let status = await task.value
        pendingWrites -= 1
        if pendingWrites == 0 {
            isWriting = false
            writeTail = nil
        }
        return status
    }

    /// A failed write says why and puts the control back to what the kext
    /// really holds, instead of showing the new value until the next poll.
    private func reportWriteFailure(_ status: kern_return_t) async {
        guard status != KERN_SUCCESS else { return }
        lastWriteStatus = status
        privilegeWarning = AmdWriteStatus.localized(status)
        if isSyncingFromKext {
            resyncRequested = true
        } else {
            await syncFromKext()
        }
    }

    // MARK: - Live sync

    /// A surface that shows live AMD state (the panel's AMD section and core
    /// grid, the dashboard, the settings pages) starts the shared 3 s poll;
    /// the last one to leave stops it.
    func beginLiveSync() {
        guard liveSyncDemand.begin() else { return }
        // The histories are indexed by sample, not by time: a graph must not
        // join samples from both sides of a pause.
        packagePowerHistory = []
        packageTempHistory = []
        pmCoreClockHistory = [:]
        pmCoreTempHistory = [:]
        lastHistorySampleAt = nil
        liveSyncTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.syncFromKext()
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }

    func endLiveSync() {
        guard liveSyncDemand.end() else { return }
        liveSyncTask?.cancel()
        liveSyncTask = nil
    }

    /// Whether a history sample is due: at most one per `minimumSpacing`,
    /// however many surfaces call `syncFromKext`.
    nonisolated static func historySampleDue(last: TimeInterval?, now: TimeInterval,
                                             minimumSpacing: TimeInterval = 2.5) -> Bool {
        guard let last else { return true }
        return now - last >= minimumSpacing
    }

    /// The PM-table decode is shown as live only while the kext reports a
    /// valid snapshot whose age, read in this same sync, is fresh. The box's
    /// own age is frozen at its last refresh and cannot tell.
    nonisolated static func pmDecodeIsLive(snapshotValid: Bool, snapshotAgeMs: UInt64) -> Bool {
        snapshotValid && AMDSmuPMTable.isFresh(ageMs: snapshotAgeMs)
    }

    func clearPrivilegeWarning() {
        privilegeWarning = nil
        lastWriteStatus = nil
    }

    // MARK: - State Sync

    // Move blocking kext IPC off MainActor
    func syncFromKext() async {
        guard !isSyncingFromKext else { return }
        isSyncingFromKext = true
        await syncOnce()
        isSyncingFromKext = false
        // A failed write asked for the real state while this sync was in
        // flight; this sync read the kext before the failure, so read again.
        if resyncRequested {
            resyncRequested = false
            await syncFromKext()
        }
    }

    private func syncOnce() async {
        let generation = userWriteGeneration
        let (kernelAnswered, telemetry, cpb, cppcState, ppm, lpm, boost, procParams, chtcLimit,
             smuVersion, activeScalar, ocCap, ocFreq, pmInfo, powerState, cstate) = await Task.detached(priority: .userInitiated) {
            // Thread-safe connection check to avoid data races
            let kernelAnswered = ProcessorModel.shared.isConnected
            // Package power and temperature for the panel graphs.
            let telemetry = kernelAnswered ? ProcessorModel.shared.getTelemetry() : nil
            let cpb = ProcessorModel.shared.getCPB()
            let cppcState = kernelAnswered ? ProcessorModel.shared.getCPPCActiveMode() : nil
            let ppm = kernelAnswered ? ProcessorModel.shared.getPPM() : false
            let lpm = kernelAnswered ? ProcessorModel.shared.getLPM() : false
            // Cached boost telemetry — the kext call never touches the SMU,
            // it only reads the timer-populated cache.
            let boost = kernelAnswered ? ProcessorModel.shared.getBoostTelemetry() : nil
            // One-shot 0x6F bitfield + cHTC cache, same off-the-SMU policy.
            let procParams = kernelAnswered ? ProcessorModel.shared.getProcessorParameters() : nil
            let chtcLimit = kernelAnswered ? ProcessorModel.shared.getCHTCLimit() : nil
            // One-shot 0x02 version + 0x6C active scalar readbacks.
            let smuVersion = kernelAnswered ? ProcessorModel.shared.getSmuVersion() : nil
            let activeScalar = kernelAnswered ? ProcessorModel.shared.getActivePBOScalar() : nil
            // OC capability + mode cache (no SMU traffic — cache only).
            let ocCap = kernelAnswered ? ProcessorModel.shared.getOcCapability() : nil
            // Frequency-override cache (cache only, no SMU traffic).
            let ocFreq = kernelAnswered ? ProcessorModel.shared.getOcFreqCache() : nil
            // PM-table info (cache only, no SMU traffic).
            let pmInfo = kernelAnswered ? ProcessorModel.shared.getPMTableInfo() : nil
            // Capability report, written-value caches and CC6 state (cache only).
            let powerState = kernelAnswered ? ProcessorModel.shared.getPowerControlState() : nil
            let cstate = kernelAnswered ? ProcessorModel.shared.getCStatePolicy() : nil
            return (kernelAnswered, telemetry, cpb, cppcState, ppm, lpm, boost, procParams, chtcLimit,
                    smuVersion, activeScalar, ocCap, ocFreq, pmInfo, powerState, cstate)
        }.value
        // One history sample per 2.5 s at most, whoever calls this.
        let now = ProcessInfo.processInfo.systemUptime
        let appendHistory = Self.historySampleDue(last: lastHistorySampleAt, now: now)
        if appendHistory {
            lastHistorySampleAt = now
            recordTelemetrySample(telemetry)
        }
        let profile = await ProcessorModel.shared.cpuProfile
        // S8.2 fallback for the per-CCD row count when the kext's register
        // probe has not run (0): Vermeer packs 8 cores per CCD.
        let physicalCores = await ProcessorModel.shared.physicalCoreCount
        kextCpuFamily = await ProcessorModel.shared.cpuFamily
        kextCpuModel = await ProcessorModel.shared.cpuModel
        kextPhysicalCores = physicalCores
        kextCpuProfile = profile

        cppcSupported = kernelAnswered
        legacyPstateAllowed = profile.legacyPstateAllowed
        if powerControlState != powerState { powerControlState = powerState }
        if c6Policy != cstate { c6Policy = cstate }
        // What the kext really holds, refreshed on every sync tick.
        if cppcActiveMode != (cppcState?.active ?? false) { cppcActiveMode = cppcState?.active ?? false }
        if cppcCurrentEPP != cppcState?.epp { cppcCurrentEPP = cppcState?.epp }

        // A user write made while this sync was reading carries the newer
        // intent; the values read here would put the old state back.
        let userWroteMeanwhile = generation != userWriteGeneration
        if !userWroteMeanwhile {
            if let cppcState, cppcState.active {
                let target = AMDPowerPreset.snapEPP(cppcState.epp)
                if selectedEpp != target { selectedEpp = target }
            }

            if kernelAnswered {
                if ppmEnabled != ppm { ppmEnabled = ppm }
                if lpmEnabled != lpm { lpmEnabled = lpm }
            }
        }

        if cpb.count > 1 {
            cpbSupported = cpb[0]
            if !userWroteMeanwhile, corePerformanceBoost != cpb[1] { corePerformanceBoost = cpb[1] }
        }

        // Publish the boost telemetry snapshot (or clear it when the kext
        // is pre-1.25 / the cache has not been populated yet).
        if let boost {
            maxBoostFreqMHz = boost.maxBoostFreqMHz
            fastestCoreRaw = boost.fastestCoreRaw
            fastestCoreIndex = AMDSmuBoost.decodeFastestCore(boost.fastestCoreRaw)
        } else {
            maxBoostFreqMHz = 0
            fastestCoreRaw = 0
            fastestCoreIndex = nil
        }

        // Publish the ProcessorParameters bitfield + cHTC limit cache.
        if let procParams {
            procParamsRaw = procParams.raw
            procParamsPolled = procParams.polled
        } else {
            procParamsRaw = 0
            procParamsPolled = false
        }
        if chtcLimitCelsius != chtcLimit.map({ Int($0) }) {
            chtcLimitCelsius = chtcLimit.map({ Int($0) })
        }

        // Publish the SMU version + active scalar readbacks.
        if let smuVersion {
            smuVersionRaw = smuVersion.raw
            smuVersionPolled = smuVersion.polled
        } else {
            smuVersionRaw = 0
            smuVersionPolled = false
        }
        if let activeScalar {
            activeScalarRaw = activeScalar.raw
        } else {
            activeScalarRaw = 0
        }

        // Publish the OC capability + mode cache. A press of Activar or
        // Desactivar made while this sync was reading already published the
        // newer code; the one read here would put the old state back.
        if let ocCap {
            ocSupported = ocCap.supported
            if !userWroteMeanwhile { ocModeCode = ocCap.modeCode }
        } else {
            ocSupported = false
            if !userWroteMeanwhile { ocModeCode = 0 }
        }
        // The heat throttle's three slots: nothing on older kexts.
        if ocThermal != ocCap?.thermal { ocThermal = ocCap?.thermal }

        // Publish the frequency-override cache. `ocFreqSupported` reads
        // selector 49 [3] (0 on pre-1.30 kexts — controls stay hidden); the
        // kext's CCD count falls back to the app's own estimate when the
        // kext reports 0.
        ocFreqSupported = ocCap?.freqSupported ?? false
        if let ocFreq {
            ocFreqAllCoresMHz = ocFreq.allCoresMHz
            ocFreqPerCcdMHz = ocFreq.perCcdMHz
            kextCcdCount = ocFreq.kextCcdCount > 0
                ? Int(ocFreq.kextCcdCount)
                : max(1, physicalCores / 8)
        } else {
            ocFreqAllCoresMHz = 0
            ocFreqPerCcdMHz = []
            kextCcdCount = 0
        }

        // Publish the PM-table plumbing info.
        if let pmInfo {
            pmTableVersionRaw = pmInfo.versionRaw
            pmTableVersionPolled = pmInfo.versionPolled
            pmTableSizeBytes = pmInfo.sizeBytes
            pmTableBase = pmInfo.dramBase
            pmTableValid = pmInfo.snapshotValid
            pmTableAgeMs = pmInfo.snapshotAgeMs
        } else {
            pmTableVersionRaw = 0
            pmTableVersionPolled = false
            pmTableSizeBytes = 0
            pmTableBase = 0
            pmTableValid = false
            pmTableAgeMs = 0
        }
        // Consume ProcessorModel's single-owner decode instead of
        // decoding here — the box is refreshed on loadMetric's telemetry
        // tick (one fetch+decode app-wide; the settings section, the panel
        // and the dashboard all read the same instance). Nil for unknown
        // table versions — the layout must never be guessed. The decode is
        // only as live as the kext snapshot this sync just read: a stopped
        // kext timer must not leave old numbers on screen as current.
        let pmLive = pmInfo.map { Self.pmDecodeIsLive(snapshotValid: $0.snapshotValid,
                                                      snapshotAgeMs: $0.snapshotAgeMs) } ?? false
        let boxDecoded = pmLive ? ProcessorModel.shared.pmTableBox.decoded : nil
        if boxDecoded != pmTableDecoded { pmTableDecoded = boxDecoded }
        // The diagnostics report is deliberately NOT refreshed here —
        // the kext adds real SMU mailbox traffic to answer, so it only
        // updates when the user asks (runMailboxDiagnostics).
        // Feed the per-core sparkline windows from the same decode.
        if let decoded = pmTableDecoded {
            if appendHistory {
                for row in decoded.cores where row.isPresent {
                    appendPmCoreHistory(&pmCoreClockHistory, slot: row.slot, value: Double(row.freqMHz))
                    appendPmCoreHistory(&pmCoreTempHistory, slot: row.slot, value: Double(row.tempC))
                }
            }
        } else {
            pmCoreClockHistory = [:]
            pmCoreTempHistory = [:]
        }

        if profile.legacyPstateAllowed {
            let currentPState = await ProcessorModel.shared.getPState()
            if generation == userWriteGeneration, selectedPState != currentPState { selectedPState = currentPState }
            if validPStateLabels.isEmpty {
                let clocks = await ProcessorModel.shared.getValidPStateClocks()
                validPStateLabels = clocks.enumerated().map { index, clock in
                    String(format: "P%d (%.1f GHz)", index, Double(clock) / 1000.0)
                }
            }
        }
    }

    /// Run the mailbox health probes on demand (selector 58, root or
    /// `-amdpnopchk`). Off the main thread like every kext call; publishes
    /// the report on success or the denial flag when the kext refuses
    /// (pre-3.34.13 kexts answer `kIOReturnNotPrivileged`/unsupported).
    func runMailboxDiagnostics() async {
        let (report, status) = await Task.detached(priority: .userInitiated) {
            ProcessorModel.shared.getMailboxDiagnostics()
        }.value
        if let report {
            smuDiagnostics = report
            smuDiagnosticsDenied = false
        } else if status == ProcessorModel.kIOReturnNotPrivilegedCode {
            smuDiagnosticsDenied = true
        }
    }

    /// One-shot text bundle for bug reports — versions, chip identity,
    /// SMU/PM-table state and the last mailbox health report. Technical
    /// ASCII on purpose (paste-able into an issue); the UI button that
    /// copies it is localized, the artifact is not.
    func buildDiagnosticsBundle() -> String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        var lines: [String] = []
        lines.append("RyzenStatus SMU diagnostics — app \(short) (\(build)), kext \(ProcessorModel.shared.identityCache.kextVersion)")
        lines.append(contentsOf: smuStateLines())
        // The hardware-validation record rides along: a bug report and a probe
        // verdict are judged on the same numbers, so shipping two artifacts
        // that could disagree would be a trap. One button, one document.
        lines.append("")
        let record = HardwareValidation.Record.decode(
            UserDefaults.standard.string(forKey: DefaultsKey.validationRecord)
        )
        lines.append(HardwareValidation.report(HardwareValidation.liveSnapshot(from: self),
                                              samples: record.samples,
                                              now: Date()))
        return lines.joined(separator: "\n")
    }

    /// SMU/mailbox state as ASCII lines. Shared by the diagnostics bundle and
    /// the hardware-validation report so the two can never drift apart.
    func smuStateLines() -> [String] {
        var lines: [String] = []
        if let fw = AMDSmuReadback.formatSmuVersion(smuVersionRaw) {
            lines.append("smu firmware: \(fw)")
        }
        if let pm = pmTableSummaryLine() {
            lines.append("pm-table: \(pm)")
        }
        if let diag = smuDiagnostics {
            lines.append("mailbox-health:")
            lines.append(AMDSmuDiagnostics.line(for: diag))
        } else {
            lines.append("mailbox-health: not run this session")
        }
        lines.append(String(format: "boost: max=%u MHz fastestRaw=0x%04X scalar=%@",
                            maxBoostFreqMHz, fastestCoreRaw,
                            AMDSmuReadback.formatActiveScalar(activeScalarRaw) ?? "n/a"))
        if let c = chtcLimitCelsius {
            lines.append("chtc limit: \(c) C")
        }
        lines.append(String(format: "oc: mode=%u freqSupported=%@ allCores=%u MHz",
                            ocModeCode, ocFreqSupported ? "1" : "0", ocFreqAllCoresMHz))
        return lines
    }

    /// One line of PM-table plumbing state, or nil before the kext timer's
    /// first successful capture (`pmTableVersionPolled` false is "never read",
    /// not "version zero").
    func pmTableSummaryLine() -> String? {
        guard pmTableVersionPolled else { return nil }
        let size = pmTableSizeBytes > 0 ? " \(pmTableSizeBytes) B" : ""
        return String(format: "0x%08X%@ valid=%@ age=%lums",
                      pmTableVersionRaw, size,
                      pmTableValid ? "1" : "0", pmTableAgeMs)
    }

    /// What the app decodes from the table, as one line for the hardware-
    /// validation report: every mapped package field with its value, then
    /// the unmapped ones by name. Nil before the first capture.
    func pmTableDecodeLine() -> String? {
        guard pmTableVersionPolled else { return nil }
        if let decoded = pmTableDecoded {
            return AMDSmuPMTable.reportLine(decoded)
        }
        if !AMDSmuPMTable.hasLayout(pmTableVersionRaw) {
            return "no layout for this table version (raw export only)"
        }
        return "no fresh snapshot to decode"
    }

    /// Bounded append for one per-core sparkline window. Skips slots
    /// whose row vanished (disabled slot) but keeps their history around
    /// cheaply — a re-appearing slot continues its graph seamlessly.
    private func appendPmCoreHistory(_ into: inout [Int: [Double]], slot: Int, value: Double) {
        var window = into[slot] ?? []
        window.append(value)
        if window.count > Self.historyCapacity {
            window.removeFirst(window.count - Self.historyCapacity)
        }
        into[slot] = window
    }

    private func recordTelemetrySample(_ packet: CPUSensorPacket?) {
        guard let packet else { return }
        packagePowerHistory.append(Double(packet.packagePowerW))
        if packagePowerHistory.count > Self.historyCapacity {
            packagePowerHistory.removeFirst(packagePowerHistory.count - Self.historyCapacity)
        }
        packageTempHistory.append(Double(packet.packageTempC))
        if packageTempHistory.count > Self.historyCapacity {
            packageTempHistory.removeFirst(packageTempHistory.count - Self.historyCapacity)
        }
    }
}

/// How many views want the AMD model kept live. `begin` answers true for
/// the first one (start the loop), `end` true for the last (stop it).
struct AmdLiveSyncDemand {
    private(set) var clients = 0

    mutating func begin() -> Bool {
        clients += 1
        return clients == 1
    }

    mutating func end() -> Bool {
        guard clients > 0 else { return false }
        clients -= 1
        return clients == 0
    }
}
