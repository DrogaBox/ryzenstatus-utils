// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Combine
import SwiftUI

/// Single source of truth for applying AMD power presets.
///
/// Both `AmdPowerSettingsView` (Settings) and `AmdControlSection` (menu panel)
/// previously duplicated `applyPreset(_:)` + `presetColor(_:)` + `snapEPP` +
/// `selectedPreset` state. This controller owns all of that so each view just
/// calls `controller.apply(_:)` and observes `controller.selectedPreset`.
///
/// - Note: `@MainActor` because all IOKit writes go through `ProcessorModel`
///   which must be called on the main actor for the `nonisolated` methods and
///   because the published state drives SwiftUI views.
@MainActor
final class AmdPresetController: ObservableObject {

    // MARK: - Shared singleton

    static let shared = AmdPresetController()

    // MARK: - Published state (observed by both views)

    /// The preset currently applied (nil = none applied yet this session).
    @Published private(set) var selectedPreset: AMDPowerPreset? = AMDPowerPreset.saved()

    /// The user's own profiles, and the one last applied (nil when a preset is).
    @Published private(set) var customProfiles: [AMDPowerProfile] = AmdSettingsStore.shared.customProfiles
    @Published private(set) var selectedCustomName: String? = AmdSettingsStore.shared.customProfileName

    /// ZenTune class of this CPU, which picks each preset's limits. Read from
    /// the kext when it loads (`refreshPresetClass`).
    @Published private(set) var presetClass: AMDPresetClass = .other

    /// The preset Auto EPP's thresholds have applied, nil while Auto EPP is
    /// not switching presets. Shown in place of `selectedPreset` without
    /// replacing it, so the user's own preset is still there afterwards.
    @Published private(set) var autoPreset: AMDPowerPreset?

    /// The preset the views highlight.
    var shownPreset: AMDPowerPreset? { autoPreset ?? selectedPreset }

    /// Non-nil when the last `apply` was denied by the kext (no root / no -amdpnopchk).
    @Published private(set) var privilegeMessage: String?

    /// Why the saved choice the app put back on its own (after the kext
    /// loads, after wake) did not land. Shown inline on the AMD Ryzen Power
    /// page, never as an alert: nobody clicked anything, and the alert used
    /// to wait until the page opened to show the raw IOKit text.
    @Published private(set) var automaticReapplyFailure: String?

    // MARK: - Private

    private var cancellables = Set<AnyCancellable>()

    /// Tail of the preset-transaction queue. Every `withPresetTransaction`
    /// chains behind the previous one so the key write + kext write + rollback
    /// of one preset never interleaves with another — otherwise a restore and
    /// a new activation running in separate Tasks could leave the persisted
    /// key and the kext on different presets (FIFO: last queued wins).
    private var presetQueueTail: Task<AMDPowerProfileApplyResult, Never>?
    /// Monotonic sequence for the tail bookkeeping — `Task` is a struct, so
    /// identity is tracked by sequence number instead of `===`.
    private var presetQueueSequence = 0

    private init() {
        // Keep selectedPreset in sync whenever Gaming Mode toggles the kext
        // preset. The Gaming Mode service writes to DefaultsKey.amdPowerPreset
        // directly, so observing the publisher that GamingModeService updates
        // (isActive) is the correct hook.
        GamingModeService.shared.$isActive
            .sink { [weak self] _ in
                self?.selectedPreset = AMDPowerPreset.saved() ?? self?.selectedPreset
            }
            .store(in: &cancellables)
        // S3 resets the SMU limits with the cores: put the saved choice back
        // once the kext has re-initialised them (its first tick after wake).
        // AppKit posts this on the workspace's own center, not the default one.
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .sink { [weak self] _ in
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    await self?.reapplySaved()
                }
            }
            .store(in: &cancellables)
    }
    /// Puts the user's saved custom profile or preset back: after the kext
    /// loads, which starts from firmware defaults, and after wake. Not while
    /// Auto EPP owns the power settings; Gaming Mode re-applies Extreme.
    /// Nobody asked for these writes, so a "not ready" answer is retried
    /// quietly and a failure that stays is shown inline, not as an alert.
    func reapplySaved() async {
        if AmdSettingsStore.shared.gamingModeActive || GamingModeService.shared.isActive {
            await withPresetTransaction(.extreme, automatic: true)
            AdaptivePowerService.shared.limitsReapplied()
            return
        }
        guard !AmdSettingsStore.shared.autoEppEnabled else {
            // Auto EPP applies its own preset: an old failure is moot.
            automaticReapplyFailure = nil
            return
        }
        if let name = selectedCustomName, let profile = customProfiles.first(where: { $0.name == name }) {
            let result = await AmdNotReadyRetry.run(
                attempt: { await ProcessorModel.shared.applyPowerProfile(profile) },
                notReady: { $0.notReady })
            automaticReapplyFailure = result.succeeded ? nil : result.firstFailureMessage
        } else if let preset = AMDPowerPreset.saved() {
            await withPresetTransaction(preset, automatic: true)
        }
        AdaptivePowerService.shared.limitsReapplied()
    }

    // MARK: - Public API

    /// Applies `preset` to the kext: stops Auto EPP if active, writes the
    /// preset's profile for this CPU (`AMDPowerPreset.profile(for:)`),
    /// persists the choice, and surfaces privilege errors. A write that does
    /// not land in full (refused, timed out, unsupported) puts back the saved
    /// EPP, custom profile and Auto EPP switch it changed.
    ///
    /// Called from both `AmdPowerSettingsView.presetCard` and `AmdControlSection.presetButton`.
    func apply(_ preset: AMDPowerPreset) {
        let previousManualEpp = AmdSettingsStore.shared.manualEpp
        let previousCustomName = selectedCustomName
        let autoEppWasOn = AutoEppService.shared.isActive
        // The preset's EPP becomes the manual one first: switching Auto EPP
        // off below writes the manual EPP, which must not race the preset's
        // own write with a different value.
        AmdSettingsStore.shared.manualEpp = preset.eppValue
        // A preset owns the EPP profile: stop Auto EPP so its next poll cycle
        // cannot overwrite the preset's value (P2-fix: also resets lastWrittenEPP
        // sentinel, so the first Auto EPP write after re-enabling goes through).
        if AutoEppService.shared.isActive {
            AutoEppService.shared.setEnabled(false, restore: false)
        }
        setSelectedCustom(nil)

        Task {
            let result = await withPresetTransaction(preset)
            if !result.succeeded {
                AmdSettingsStore.shared.manualEpp = previousManualEpp
                if self.selectedCustomName == nil {
                    self.setSelectedCustom(previousCustomName)
                    // The transaction put a saved preset back; a custom
                    // profile that was in force is written back here.
                    if !autoEppWasOn, let name = previousCustomName,
                       let restored = await self.restore(.custom(name)) {
                        self.privilegeMessage = PowerChoiceRestore.message(applied: result, restored: restored)
                    }
                }
                if autoEppWasOn && !AutoEppService.shared.isActive {
                    AutoEppService.shared.setEnabled(true)
                }
            }
        }
    }

    // MARK: - Custom profiles

    /// Applies a custom profile the way `apply(_:)` applies a preset: Auto EPP
    /// stops, the profile is written, and on success it becomes the one shown
    /// as selected. Any failure puts back what was saved before.
    @discardableResult
    func apply(custom profile: AMDPowerProfile) async -> AMDPowerProfileApplyResult {
        let previousManualEpp = AmdSettingsStore.shared.manualEpp
        let autoEppWasOn = AutoEppService.shared.isActive
        if let epp = profile.epp { AmdSettingsStore.shared.manualEpp = epp }
        if AutoEppService.shared.isActive {
            AutoEppService.shared.setEnabled(false, restore: false)
        }
        let result = await ProcessorModel.shared.applyPowerProfile(profile)
        if !result.succeeded {
            // Not only a privilege denial: a timeout or an unsupported lever
            // also means the CPU is not running this profile, so it does not
            // become the saved one and the preset in force stays saved.
            AmdSettingsStore.shared.manualEpp = previousManualEpp
            // The levers that landed are written back to the choice still
            // saved, once; a failed restore is reported, not retried.
            let target = PowerChoiceRestore.target(autoEppDriving: autoEppWasOn,
                                                   customInForce: selectedCustomName,
                                                   savedPreset: AMDPowerPreset.saved(),
                                                   failed: .custom(profile.name))
            var restored: AMDPowerProfileApplyResult?
            if let target { restored = await restore(target) }
            privilegeMessage = PowerChoiceRestore.message(applied: result, restored: restored)
            if autoEppWasOn && !AutoEppService.shared.isActive {
                AutoEppService.shared.setEnabled(true)
            }
        } else {
            privilegeMessage = nil
            automaticReapplyFailure = nil
            AmdSettingsStore.shared.amdPowerPreset = nil
            selectedPreset = nil
            setSelectedCustom(profile.name)
        }
        return result
    }

    /// Adds `profile`, or replaces the one with the same name.
    func save(custom profile: AMDPowerProfile) {
        var list = customProfiles
        if let index = list.firstIndex(where: { $0.name == profile.name }) {
            list[index] = profile
        } else {
            list.append(profile)
        }
        storeCustom(list)
    }

    func deleteCustom(named name: String) {
        storeCustom(customProfiles.filter { $0.name != name })
        if selectedCustomName == name { setSelectedCustom(nil) }
    }

    /// Merges imported profiles by name; an imported one replaces a namesake.
    func importCustom(_ profiles: [AMDPowerProfile]) {
        var list = customProfiles
        for profile in profiles {
            if let index = list.firstIndex(where: { $0.name == profile.name }) {
                list[index] = profile
            } else {
                list.append(profile)
            }
        }
        storeCustom(list)
    }

    private func storeCustom(_ list: [AMDPowerProfile]) {
        customProfiles = list
        AmdSettingsStore.shared.customProfiles = list
        // An edit may have changed the idle clock limit of the profile in force.
        AutoEppService.shared.customProfileChanged()
    }

    private func setSelectedCustom(_ name: String?) {
        selectedCustomName = name
        AmdSettingsStore.shared.customProfileName = name
        AutoEppService.shared.customProfileChanged()
    }

    /// Applies a preset transactionally: the persisted `amdPowerPreset` key is
    /// written *before* the kext is touched, so a crash between the kext write
    /// and `UserDefaults.set` can never leave hardware and UI out of sync.
    /// If any lever fails (a privilege denial, a timeout, an unsupported or
    /// out-of-range answer), the key is rolled back to its previous value so
    /// the UI never advertises a preset the kext did not take.
    ///
    /// Internal so `GamingModeService` can reuse it for its activate/deactivate/
    /// restoreIfNeeded paths (it does NOT touch Auto EPP — callers that need
    /// that behavior use `apply(_:)` instead).
    ///
    /// All transactions are serialized FIFO through `presetQueueTail`, so a
    /// restore and a concurrent activation can never interleave their key
    /// write / kext write / rollback steps. The kext apply itself runs even if
    /// the controller has been released; only the published state needs `self`.
    ///
    /// `automatic` marks a write the app makes on its own (`reapplySaved`):
    /// a "not ready" answer is retried quietly (`AmdNotReadyRetry`), and a
    /// failure goes to `automaticReapplyFailure`, shown inline, instead of
    /// `privilegeMessage`, which the settings page shows as an alert.
    ///
    /// - Warning: do NOT call this re-entrantly from inside `apply` — the
    ///   chain tasks await each other's values on the MainActor, so a nested
    ///   transaction would deadlock.
    @discardableResult
    func withPresetTransaction(_ preset: AMDPowerPreset, automatic: Bool = false) async -> AMDPowerProfileApplyResult {
        let previous = presetQueueTail
        let sequence = presetQueueSequence
        presetQueueSequence += 1
        let task = Task { [weak self] () -> AMDPowerProfileApplyResult in
            // Wait for the previous transaction to fully settle (key + kext)
            // before starting this one — this is the serialization point.
            _ = await previous?.value

            let previousKey = AmdSettingsStore.shared.amdPowerPreset
            AmdSettingsStore.shared.amdPowerPreset = preset.rawValue
            self?.selectedPreset = preset

            let result: AMDPowerProfileApplyResult
            if automatic {
                result = await AmdNotReadyRetry.run(
                    attempt: { await ProcessorModel.shared.applyPreset(preset) },
                    notReady: { $0.notReady })
            } else {
                result = await ProcessorModel.shared.applyPreset(preset)
            }

            if !result.succeeded {
                // Roll back: the kext did not take the whole preset, so the
                // persisted key must not claim it did. Keep the error visible.
                AmdSettingsStore.shared.amdPowerPreset = previousKey
                let previousPreset = previousKey.flatMap(AMDPowerPreset.init(rawValue:))
                self?.selectedPreset = previousPreset
                // The levers that landed are written back to the choice
                // still saved, once; a failed restore is reported, not retried.
                var restored: AMDPowerProfileApplyResult?
                if let self, let target = PowerChoiceRestore.target(
                    autoEppDriving: self.autoPreset != nil,
                    customInForce: self.selectedCustomName,
                    savedPreset: previousPreset,
                    failed: .preset(preset)) {
                    restored = await self.restore(target)
                }
                let message = PowerChoiceRestore.message(applied: result, restored: restored)
                    ?? "Requires admin privileges (-amdpnopchk)."
                if automatic {
                    self?.automaticReapplyFailure = message
                } else {
                    self?.privilegeMessage = message
                }
            } else {
                self?.privilegeMessage = nil
                self?.automaticReapplyFailure = nil
            }
            return result
        }
        presetQueueTail = task
        let result = await task.value
        // Release the completed tail only when no newer transaction was queued
        // while this one ran (a newer transaction replaced `presetQueueTail`,
        // so the chain must keep pointing at it).
        if presetQueueSequence == sequence + 1 { presetQueueTail = nil }
        return result
    }

    /// Writes `target` back to the kext directly, outside the transaction
    /// queue (a transaction calls this), so it never chains or retries.
    private func restore(_ target: PowerChoiceRestore) async -> AMDPowerProfileApplyResult? {
        switch target {
        case .preset(let preset):
            return await ProcessorModel.shared.applyPreset(preset)
        case .custom(let name):
            guard let profile = customProfiles.first(where: { $0.name == name }) else { return nil }
            return await ProcessorModel.shared.applyPowerProfile(profile)
        }
    }

    func refreshPresetClass() async {
        let cpuClass = await ProcessorModel.shared.presetClass()
        if presetClass != cpuClass { presetClass = cpuClass }
    }

    /// The profile the CPU should be running: Auto EPP's preset while it
    /// drives, else the custom profile or the saved preset last applied.
    func profileInForce() -> AMDPowerProfile? {
        if let auto = autoPreset { return profile(for: auto) }
        if let name = selectedCustomName, let custom = customProfiles.first(where: { $0.name == name }) {
            return custom
        }
        return AMDPowerPreset.saved().map { profile(for: $0) }
    }
    /// Writes back the power limits of the profile in force, after the
    /// adaptive limit has moved them.
    func reapplyLimitsInForce() async {
        guard let inForce = profileInForce(), inForce.pptW != nil else { return }
        let limits = AMDPowerProfile(name: inForce.name, pptW: inForce.pptW, tdcA: inForce.tdcA, edcA: inForce.edcA)
        _ = await ProcessorModel.shared.applyPowerProfile(limits)
    }
    /// The profile `preset` applies on this CPU.
    func profile(for preset: AMDPowerPreset) -> AMDPowerProfile {
        preset.profile(for: presetClass)
    }

    /// Called by `AutoEppService` each poll with the preset it applied, and
    /// with nil when it stops.
    func showAutoPreset(_ preset: AMDPowerPreset?) {
        if autoPreset != preset { autoPreset = preset }
    }

    /// Clears any stale privilege warning (called after the user dismisses it).
    func clearPrivilegeMessage() {
        privilegeMessage = nil
    }
}
