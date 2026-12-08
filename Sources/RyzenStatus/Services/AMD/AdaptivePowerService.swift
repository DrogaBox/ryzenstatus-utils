// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation
import IOKit

/// Adaptive power limit: while it is on, the package power limit follows the
/// temperature. Above the target it drops 5 W every 5 s; once the CPU is 10 °C
/// below the target and loaded, it climbs back 5 W at a time, never past the
/// PPT of the profile in force (Auto EPP's preset, the custom profile or the
/// saved preset). Desktop parts with PPT/TDC/EDC only (selector 62 bit 0).
@MainActor
final class AdaptivePowerService: ObservableObject {
    static let shared = AdaptivePowerService()

    /// The limit this service last wrote, in W; nil while it is idle.
    @Published private(set) var currentLimitW: Int?

    private var loopTask: Task<Void, Never>?
    private static let interval: UInt64 = 5_000_000_000
    /// The profile PPT the limit was last measured against: a new one (a
    /// preset switch) was written in full by the profile, so the limit
    /// restarts there.
    private var lastCeilingW: Int?

    private init() {}

    var isEnabled: Bool { UserDefaults.standard.bool(forKey: DefaultsKey.amdAdaptivePowerEnabled) }

    var targetCelsius: Int {
        AdaptivePowerPolicy.target(
            stored: UserDefaults.standard.integer(forKey: DefaultsKey.amdAdaptiveTargetCelsius))
    }

    func setEnabled(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: DefaultsKey.amdAdaptivePowerEnabled)
        on ? start() : stop()
    }

    func setTarget(celsius: Int) {
        UserDefaults.standard.set(AdaptivePowerPolicy.target(stored: celsius),
                                  forKey: DefaultsKey.amdAdaptiveTargetCelsius)
    }

    /// Starts the loop when enabled. Idempotent; called when the kext loads
    /// and when the user switches it on.
    func start() {
        guard loopTask == nil, isEnabled else { return }
        loopTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                try? await Task.sleep(nanoseconds: Self.interval)
            }
        }
    }

    /// Stops the loop and puts the profile's own limit back.
    func stop() {
        loopTask?.cancel()
        loopTask = nil
        currentLimitW = nil
        lastCeilingW = nil
        Task { await AmdPresetController.shared.reapplyLimitsInForce() }
    }

    /// The profile was just written in full, after wake or a kext load: the
    /// limit restarts at its PPT.
    func limitsReapplied() {
        guard loopTask != nil else { return }
        currentLimitW = lastCeilingW
    }

    /// Auto EPP's reading while it runs: each read of the load index measures
    /// from the one before, so two pollers would shorten each other's window.
    /// It only updates while running, so otherwise this reads the load itself.
    private func cpuLoadPercent() async -> Float {
        if AutoEppService.shared.isActive { return AutoEppService.shared.currentCPULoad }
        let loads = await ProcessorModel.shared.getLoadIndex()
        if loads.isEmpty { return Float((SystemMonitor.shared.snapshot.cpuUsage ?? 0) * 100) }
        return loads.reduce(0, +) * 100 / Float(loads.count)
    }

    private func tick() async {
        guard isEnabled, !GamingModeService.shared.isActive,
              AmdPowerControlsModel.shared.powerCapabilities.contains(.pptTdcEdcLimits),
              let profile = AmdPresetController.shared.profileInForce(),
              let ceiling = profile.pptW, let tdc = profile.tdcA, let edc = profile.edcA,
              let packet = await Task.detached(operation: { ProcessorModel.shared.getTelemetry() }).value else {
            currentLimitW = nil
            lastCeilingW = nil
            return
        }
        if lastCeilingW != ceiling {
            lastCeilingW = ceiling
            currentLimitW = ceiling
        }
        let current = currentLimitW ?? ceiling
        let cpuLoad = await cpuLoadPercent()
        let next = AdaptivePowerPolicy.next(currentW: current, ceilingW: ceiling,
                                            tempC: packet.packageTempC, targetC: targetCelsius,
                                            cpuLoad: cpuLoad,
                                            loadThreshold: Float(AmdSettingsStore.shared.autoEppLoadThreshold))
        guard next != current else { return }
        let res = await Task.detached {
            ProcessorModel.shared.setPBOLimits(pptMilliwatts: next * 1000,
                                               tdcMilliamps: tdc * 1000, edcMilliamps: edc * 1000)
        }.value
        if res == KERN_SUCCESS { currentLimitW = next }
    }
}

/// The adaptive limit's decision, apart from the service so it can be tested.
enum AdaptivePowerPolicy {
    static let stepW = 5
    static let floorW = 45
    static let defaultTargetCelsius = 80
    static let targetRange: ClosedRange<Int> = 60...95
    /// How far below the target the CPU must be before the limit climbs.
    static let recoveryMarginC: Float = 10

    /// The target a stored value stands for: unset (0) is the default, and
    /// anything else is kept inside `targetRange`. Above it the limit would
    /// never come down; an imported or hand-edited value can be anything.
    static func target(stored: Int) -> Int {
        stored == 0 ? defaultTargetCelsius : min(max(stored, targetRange.lowerBound), targetRange.upperBound)
    }

    static func next(currentW: Int, ceilingW: Int, tempC: Float, targetC: Int,
                     cpuLoad: Float, loadThreshold: Float) -> Int {
        let floor = min(floorW, ceilingW)
        if tempC > Float(targetC) { return max(floor, currentW - stepW) }
        if tempC < Float(targetC) - recoveryMarginC && cpuLoad > loadThreshold {
            return min(ceilingW, currentW + stepW)
        }
        return min(max(currentW, floor), ceilingW)
    }
}
