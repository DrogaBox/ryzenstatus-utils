// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation
import IOKit

/// The AMD hardware layer's rules: which fan writes reach the kext, which
/// kext answers make the connection suspect, and where EPP and P-state
/// writes go. Pure functions are tested directly; a source check stands in
/// only where the rule lives in wiring with no pure seam.
enum HardwareLayerTests {
    static func run(_ suite: TestSuite) {
        manualFansKeepTheirDuty(suite)
        curveMappingsChangeOnlyWhenNeeded(suite)
        refusedWritesKeepTheSavedMapping(suite)
        curvesSwitchKeepsTheAssignments(suite)
        unreadableFanSettingsAreKept(suite)
        planInvariantOverEveryState(suite)
        suspectReturnCodes(suite)
        eppWrites(suite)
        pStateRoutes(suite)
        presetFailureMessage(suite)
        notReadyIsRetriedAndExplained(suite)
        failedPowerWritesSaveNothing(suite)
        failedPresetWritesBackTheSavedChoice(suite)
        gamingModeSavedOnlyOnceApplied(suite)
        pmTableAgeAtReadTime(suite)
        cachesClear(suite)
        wiring(suite)
        ccdSchedulerStatus(suite)
        disclosureHeadersToggleWholeRow(suite)
    }

    // MARK: - Fan write plan

    private static func manualFansKeepTheirDuty(_ suite: TestSuite) {
        let idle = FanKextWritePlan.writes(mappings: [0: -1], manualPWMs: [0: 120],
                                           kextMappings: [:], curveCount: 2)
        suite.expect(idle.isEmpty,
                     "a manual fan the kext holds no curve for gets no write, above all no 102(-1)")

        let asserted = FanKextWritePlan.writes(mappings: [0: -1], manualPWMs: [0: 120],
                                               kextMappings: [:], curveCount: 2, assertDutyFor: [0])
        suite.expect(asserted == [.manualDuty(fan: 0, pwm: 120)],
                     "a duty the user just set is written without unmapping the fan again")

        let leavingCurve = FanKextWritePlan.writes(mappings: [0: -1], manualPWMs: [0: 120],
                                                   kextMappings: [0: 1], curveCount: 2)
        suite.expect(leavingCurve == [.mapToCurve(fan: 0, curve: -1), .manualDuty(fan: 0, pwm: 120)],
                     "a manual fan still on a kext curve is unmapped and gets its duty in the same pass")

        let allMax = FanKextWritePlan.writes(mappings: [0: -1, 1: -1, 2: -1],
                                             manualPWMs: [0: 255, 1: 255, 2: 255],
                                             kextMappings: [1: 0], curveCount: 2,
                                             assertDutyFor: [0, 1, 2])
        suite.expect(allMax == [.manualDuty(fan: 0, pwm: 255),
                                .mapToCurve(fan: 1, curve: -1), .manualDuty(fan: 1, pwm: 255),
                                .manualDuty(fan: 2, pwm: 255)],
                     "all max unmaps only the fan the kext ran a curve on, and every fan gets 255")

        let afterReconnect = FanKextWritePlan.writes(mappings: [0: -1, 1: 0],
                                                     manualPWMs: [0: 90],
                                                     kextMappings: [:], curveCount: 1,
                                                     assertDutyFor: [0])
        suite.expect(afterReconnect == [.manualDuty(fan: 0, pwm: 90), .mapToCurve(fan: 1, curve: 0)],
                     "after a reconnect the manual duty is re-applied and the curve fan mapped again")
    }

    /// Issue 184: a write refused for privileges (the privilege can be late
    /// at launch) erased the user's saved curve for good.
    private static func refusedWritesKeepTheSavedMapping(_ suite: TestSuite) {
        var record = FanMappingRecord()
        var live: [Int: Int] = [6: 0, 2: 1]
        record.noteRefusal(fan: 6, userValue: live[6] ?? -1)
        live[6] = -1
        suite.expect(live[6] == -1 && record.saved(live: live) == [6: 0, 2: 1],
                     "a refused write puts the fan on the BIOS live, and the saved mapping keeps its curve")

        record.noteRefusal(fan: 6, userValue: live[6] ?? -1)
        suite.expect(record.saved(live: live)[6] == 0,
                     "a second refusal does not replace the user's value with the live -1")

        live[2] = -1
        suite.expect(record.saved(live: live) == [6: 0, 2: -1],
                     "a change the user makes to another fan is saved without losing the refused one")

        var restored = record
        live = restored.restore(into: live)
        suite.expect(live == [6: 0, 2: -1] && restored.isEmpty,
                     "after a privileged write lands the refused fan goes back on its curve")

        var userPick = record
        userPick.userChanged(fans: [6])
        suite.expect(userPick.saved(live: [6: -1, 2: -1]) == [6: -1, 2: -1],
                     "the user moving the refused fan to Auto is the value saved")

        var deleted = FanMappingRecord()
        deleted.noteRefusal(fan: 6, userValue: 2)
        deleted.noteRefusal(fan: 7, userValue: 0)
        deleted.compactOnDeletion(deletedIndex: 0)
        suite.expect(deleted.saved(live: [6: -1, 7: -1]) == [6: 1, 7: -1],
                     "deleting a curve compacts the held values like the live ones")
    }

    /// Turning the curves switch off saved an empty mapping table, so turning
    /// it back on left every fan on the BIOS with its assignment gone.
    private static func curvesSwitchKeepsTheAssignments(_ suite: TestSuite) {
        let saved = [0: 1, 2: 0, 3: -1]
        suite.expect(FanKextWritePlan.runningMappings(saved: saved, curvesEnabled: true) == saved,
                     "with the curves on, the saved assignments run")
        let off = FanKextWritePlan.runningMappings(saved: saved, curvesEnabled: false)
        suite.expect(off.isEmpty, "with the curves off, no assignment runs")
        suite.expect(FanKextWritePlan.writes(mappings: off, manualPWMs: [:],
                                             kextMappings: [0: 1, 2: 0], curveCount: 2)
                     == [.mapToCurve(fan: 0, curve: -1), .mapToCurve(fan: 2, curve: -1)],
                     "a fan the kext still runs a curve on goes to the BIOS while the curves are off")

        let controller = source("Sources/RyzenStatus/Services/AMD/FanCurveController.swift", suite)
        let disable = body(of: "disableCurves", in: controller)
        suite.expect(!disable.isEmpty && !disable.contains("fanMappings ="),
                     "turning the curves off leaves the saved assignments alone")
        suite.expect(body(of: "plannedFanWrites", in: controller).contains("runningMappings.filter")
                     && !body(of: "plannedFanWrites", in: controller).contains("fanMappings.filter"),
                     "the kext gets the running assignments, not the saved ones")
        let view = source("Sources/RyzenStatus/UI/Settings/FansSettingsView.swift", suite)
        suite.expect(view.contains("controller.enableCurves()"),
                     "turning the curves back on puts the saved assignments back")
    }

    /// A saved curve set that did not decode was replaced by the factory
    /// curves, and the controller saved those over it at the same launch.
    private static func unreadableFanSettingsAreKept(_ suite: TestSuite) {
        let defaults = ScratchDefaults.make("fan-settings")
        let key = "curves"
        let garbage = Data("{not json".utf8)
        defaults.set(garbage, forKey: key)
        suite.expect(FanSettingsBlob.decode([Int: Int].self, forKey: key, in: defaults) == nil
                     && defaults.data(forKey: FanSettingsBlob.unreadableKey(for: key)) == garbage,
                     "an unreadable value is copied aside before the defaults replace it")
        defaults.set(try? JSONEncoder().encode([4: 1]), forKey: "mappings")
        suite.expect(FanSettingsBlob.decode([Int: Int].self, forKey: "mappings", in: defaults) == [4: 1]
                     && defaults.data(forKey: FanSettingsBlob.unreadableKey(for: "mappings")) == nil,
                     "a readable value loads and nothing is copied")
        suite.expect(FanSettingsBlob.decode([Int: Int].self, forKey: "absent", in: defaults) == nil
                     && defaults.data(forKey: FanSettingsBlob.unreadableKey(for: "absent")) == nil,
                     "nothing saved, nothing copied")
    }

    private static func curveMappingsChangeOnlyWhenNeeded(_ suite: TestSuite) {
        suite.expect(FanKextWritePlan.writes(mappings: [3: 1], manualPWMs: [:],
                                             kextMappings: [:], curveCount: 2)
                     == [.mapToCurve(fan: 3, curve: 1)],
                     "a fan newly on a curve is mapped")
        suite.expect(FanKextWritePlan.writes(mappings: [3: 1], manualPWMs: [:],
                                             kextMappings: [3: 1], curveCount: 2).isEmpty,
                     "an unchanged mapping is not uploaded again")
        suite.expect(FanKextWritePlan.writes(mappings: [3: 0], manualPWMs: [:],
                                             kextMappings: [3: 1], curveCount: 2)
                     == [.mapToCurve(fan: 3, curve: 0)],
                     "a fan moved to another curve is mapped once, to the new slot")
        suite.expect(FanKextWritePlan.writes(mappings: [3: -1], manualPWMs: [:],
                                             kextMappings: [3: 1], curveCount: 2)
                     == [.mapToCurve(fan: 3, curve: -1)],
                     "an auto fan the kext still runs a curve on goes back to the BIOS")
        suite.expect(FanKextWritePlan.writes(mappings: [3: -1], manualPWMs: [:],
                                             kextMappings: [:], curveCount: 2).isEmpty,
                     "an auto fan the kext holds nothing for gets no write")
        suite.expect(FanKextWritePlan.writes(mappings: [3: 2], manualPWMs: [:],
                                             kextMappings: [:], curveCount: 2).isEmpty,
                     "a mapping to a slot without a curve is not on a curve")
        for kext in ["3.50.0", "3.51.0"] {
            suite.expect(FanKextWritePlan.heldCurve(after: .mapToCurve(fan: 2, curve: 1), kext: kext)! == (2, 1)
                         && FanKextWritePlan.heldCurve(after: .mapToCurve(fan: 2, curve: -1), kext: kext)! == (2, nil),
                         "a successful selector 102 write records what the kext holds")
        }
        for kext in ["", "3.9.0", "3.50.0"] {
            suite.expect(FanKextWritePlan.heldCurve(after: .biosControl(fan: 2), kext: kext) == nil
                         && FanKextWritePlan.heldCurve(after: .manualDuty(fan: 2, pwm: 50), kext: kext) == nil,
                         "before kext 3.51.0 selectors 95 and 96 leave the recorded mapping alone (\(kext))")
        }
        // The thermal guard's duty is still queued when the user picks the
        // curve again: that duty takes the fan off it in the kext.
        for kext in ["3.51.0", "3.51.1", "3.60.0", "4.0.0"] {
            for write in [FanKextWrite.manualDuty(fan: 2, pwm: 200), .biosControl(fan: 2)] {
                let held = FanKextWritePlan.heldCurve(after: write, kext: kext)
                suite.expect(held != nil && held! == (2, nil), "since kext 3.51.0 selectors 95 and 96 end the mapping (\(kext))")
            }
        }
        suite.expect(FanKextWritePlan.writes(mappings: [2: 0], manualPWMs: [:], kextMappings: [:], curveCount: 1)
                     == [.mapToCurve(fan: 2, curve: 0)], "and a fan on a curve is mapped again")
    }

    /// Every combination of one fan's state: a manual fan never gets 102(-1)
    /// unless its duty follows at once, and a settled state writes nothing.
    private static func planInvariantOverEveryState(_ suite: TestSuite) {
        var violations: [String] = []
        for mapping in [nil, -1, 0, 1, 5] as [Int?] {
            for held in [nil, 0, 1] as [Int?] {
                for manual in [nil, 77] as [UInt8?] {
                    for assert in [false, true] {
                        var mappings: [Int: Int] = [:]
                        if let mapping { mappings[4] = mapping }
                        var kext: [Int: Int] = [:]
                        if let held { kext[4] = held }
                        var manuals: [Int: UInt8] = [:]
                        if let manual { manuals[4] = manual }
                        let writes = FanKextWritePlan.writes(mappings: mappings, manualPWMs: manuals,
                                                             kextMappings: kext, curveCount: 2,
                                                             assertDutyFor: assert ? [4] : [])
                        let label = "mapping=\(String(describing: mapping)) held=\(String(describing: held)) manual=\(String(describing: manual)) assert=\(assert)"
                        let onCurve = mapping.map { (0..<2).contains($0) } ?? false
                        for (i, write) in writes.enumerated() where write == .mapToCurve(fan: 4, curve: -1) {
                            if manual != nil && !onCurve
                                && (i + 1 >= writes.count || writes[i + 1] != .manualDuty(fan: 4, pwm: 77)) {
                                violations.append("unmap without duty: \(label)")
                            }
                        }
                        if !assert {
                            let settled = onCurve ? held == mapping : held == nil
                            if settled && !writes.isEmpty { violations.append("write in a settled state: \(label)") }
                        }
                    }
                }
            }
        }
        suite.expect(violations.isEmpty, "fan write plan invariants: \(violations)")
    }

    // MARK: - Connection health

    private static func suspectReturnCodes(_ suite: TestSuite) {
        let suspect: [(kern_return_t, String)] = [
            (kIOReturnNotReady, "NotReady"),
            (kIOReturnNotResponding, "NotResponding"),
            (kIOReturnNotAttached, "NotAttached"),
            (kern_return_t(MIG_SERVER_DIED), "MIG_SERVER_DIED"),
            (kern_return_t(MACH_SEND_INVALID_DEST), "MACH_SEND_INVALID_DEST"),
            (kern_return_t(MACH_SEND_TIMED_OUT), "MACH_SEND_TIMED_OUT"),
            (kern_return_t(MACH_SEND_INVALID_RIGHT), "MACH_SEND_INVALID_RIGHT"),
        ]
        for (kr, name) in suspect {
            suite.expect(KextTransportHealth.isSuspectFailure(kr, serviceMatches: true),
                         "\(name) makes the connection suspect")
        }
        suite.expect(KextTransportHealth.isSuspectFailure(kIOReturnNoDevice, serviceMatches: true),
                     "NoDevice counts while the service still matches")
        suite.expect(!KextTransportHealth.isSuspectFailure(kIOReturnNoDevice, serviceMatches: false),
                     "NoDevice with the service gone is the unload path's, not a stale handle")
        let normal: [(kern_return_t, String)] = [
            (KERN_SUCCESS, "success"),
            (kIOReturnNotPrivileged, "NotPrivileged"),
            (kIOReturnBadArgument, "BadArgument"),
            (kIOReturnUnsupported, "Unsupported"),
            (kern_return_t(MACH_SEND_IN_PROGRESS), "MACH_SEND_IN_PROGRESS"),
        ]
        for (kr, name) in normal {
            suite.expect(!KextTransportHealth.isSuspectFailure(kr, serviceMatches: true),
                         "\(name) is a normal kext answer")
        }
    }

    // MARK: - EPP and P-states

    private static func eppWrites(_ suite: TestSuite) {
        let older = ProcessorModel.decodeProfileFlags(0b0111, archName: "Zen 3 Vermeer")
        suite.expect(older.supportsCPPC && older.pmDispatchAllowed && older.legacyPstateAllowed
                     && !older.eppApplied && older.archName == "Zen 3 Vermeer",
                     "an older kext's flags (bit 3 clear) decode as CPPC without applied EPP")
        let applying = ProcessorModel.decodeProfileFlags(0b1100)
        suite.expect(applying.eppApplied && applying.supportsCPPC
                     && !applying.pmDispatchAllowed && !applying.legacyPstateAllowed,
                     "bit 3 of the profile flags is eppApplied, apart from the other bits")
        suite.expect(!ProcessorModel.decodeProfileFlags(0).eppApplied
                     && !ProcessorModel.decodeProfileFlags(~UInt64(0b1000)).eppApplied,
                     "eppApplied is read from bit 3 alone")
        suite.expect(AutoEppPolicy.shownEPP(writesTakeEffect: false, autoActive: false,
                                            autoEPP: nil, manualEPP: 0) == nil
                     && AutoEppPolicy.shownEPP(writesTakeEffect: false, autoActive: true,
                                               autoEPP: 255, manualEPP: 0) == nil,
                     "the EPP picker shows no value while the kext ignores EPP writes")
        suite.expect(AutoEppPolicy.shownEPP(writesTakeEffect: true, autoActive: true,
                                            autoEPP: nil, manualEPP: 0) == nil,
                     "Auto EPP that has applied nothing yet shows no value, not Max")
        suite.expect(AutoEppPolicy.shownEPP(writesTakeEffect: true, autoActive: true,
                                            autoEPP: 128, manualEPP: 0) == 170
                     && AutoEppPolicy.shownEPP(writesTakeEffect: true, autoActive: false,
                                               autoEPP: 255, manualEPP: 32) == 0,
                     "the picker shows what Auto EPP applied, else the manual EPP")
        suite.expect(ProcessorModel.eppWriteRefusal(writesTakeEffect: false) == kIOReturnUnsupported,
                     "an EPP write the kext would ignore answers unsupported without IPC")
        suite.expect(ProcessorModel.eppWriteRefusal(writesTakeEffect: true) == nil,
                     "an EPP write that takes effect goes to the kext")
        suite.expect(!AutoEppPolicy.shouldRun(enabled: true, suspended: false, kextLoaded: false),
                     "the Auto EPP loop never starts without a kext to write to")
        suite.expect(AutoEppPolicy.shouldRun(enabled: true, suspended: false, kextLoaded: true),
                     "Auto EPP runs once it is on and a kext is loaded")
        suite.expect(!AutoEppPolicy.shouldRun(enabled: false, suspended: false, kextLoaded: true)
                     && !AutoEppPolicy.shouldRun(enabled: true, suspended: true, kextLoaded: true),
                     "Auto EPP stays off while disabled or suspended by Gaming Mode")
        suite.expect(AutoEppPolicy.shouldRun(enabled: false, suspended: false, kextLoaded: true,
                                             profileIdleLimit: true)
                     && !AutoEppPolicy.shouldRun(enabled: false, suspended: true, kextLoaded: true,
                                                 profileIdleLimit: true)
                     && !AutoEppPolicy.shouldRun(enabled: false, suspended: false, kextLoaded: false,
                                                 profileIdleLimit: true),
                     "a custom profile's idle clock limit runs the loop with Auto EPP off, never while suspended or without a kext")
        do {
            var profile = AMDPowerProfile(name: "Quiet", boostLimitMHz: 3000)
            profile.idleClockLimitMHz = 1000
            let data = try JSONEncoder().encode(profile)
            let back = try JSONDecoder().decode(AMDPowerProfile.self, from: data)
            let old = try JSONDecoder().decode(AMDPowerProfile.self, from: Data(#"{"name":"Old","cpb":true}"#.utf8))
            suite.expect(back.idleClockLimitMHz == 1000 && old.idleClockLimitMHz == nil
                         && profile.levers == [.boostLimit],
                         "a profile keeps its idle clock limit through JSON, and profiles saved before it decode without one; applying it writes no extra lever")
        } catch {
            suite.expect(false, "profile JSON round trip threw \(error)")
        }
        suite.expect(!AMDPowerPreset.eco.cpbEnabled && AMDPowerPreset.balance.cpbEnabled
                     && AMDPowerPreset.performance.cpbEnabled,
                     "the Eco preset Auto EPP applies at idle turns boost off")
        suite.expect(AutoEppTarget.powerSave.preset == .eco
                     && AutoEppTarget.balanced.preset == .balance
                     && AutoEppTarget.gpuActive.preset == .balance
                     && AutoEppTarget.performance.preset == .performance
                     && AutoEppTarget.gpuPerformance.preset == .performance,
                     "the EPP thresholds pick Eco, Balance or Performance")
    }

    private static func pStateRoutes(_ suite: TestSuite) {
        suite.expect(ProcessorModel.pStateRoute(isEmulating: true, profileKnown: true, legacyAllowed: false) == .emulated,
                     "the emulated table maps to CPB/LPM/PPM whatever the profile says")
        suite.expect(ProcessorModel.pStateRoute(isEmulating: false, profileKnown: true, legacyAllowed: false) == .unsupported,
                     "a profile without legacy P-states reports unsupported instead of a silent success")
        suite.expect(ProcessorModel.pStateRoute(isEmulating: false, profileKnown: true, legacyAllowed: true) == .legacyMSR,
                     "legacy P-states go to selector 10")
        suite.expect(ProcessorModel.pStateRoute(isEmulating: false, profileKnown: false, legacyAllowed: false) == .legacyMSR,
                     "an older kext without a profile keeps selector 10")
    }

    /// A preset, custom profile or manual EPP was saved before the kext write
    /// and rolled back only on a privilege denial: a timeout or an
    /// unsupported answer left saved a choice the CPU never ran.
    private static func failedPowerWritesSaveNothing(_ suite: TestSuite) {
        var timedOut = AMDPowerProfileApplyResult()
        timedOut.statuses = [(.c6Idle, KERN_SUCCESS), (.powerLimits, kIOReturnTimeout)]
        suite.expect(!timedOut.succeeded && !timedOut.privilegeDenied && timedOut.firstFailureMessage != nil,
                     "a timeout is a failure with its own message, not a privilege denial")

        let presets = source("Sources/RyzenStatus/Services/AMD/AmdPresetController.swift", suite)
        for name in ["withPresetTransaction", "apply(_ preset", "apply(custom"] {
            let text = body(of: name, in: presets)
            suite.expect(!text.isEmpty && text.contains("if !result.succeeded")
                         && !text.contains("if result.privilegeDenied"),
                         "\(name) rolls back what it saved on any failure")
        }
        suite.expect(body(of: "apply(custom", in: presets).contains("AutoEppService.shared.setEnabled(true)")
                     && body(of: "apply(_ preset", in: presets).contains("AutoEppService.shared.setEnabled(true)"),
                     "a failed preset or profile switches Auto EPP back on if it stopped it")

        suite.expect(AdaptivePowerPolicy.target(stored: 0) == AdaptivePowerPolicy.defaultTargetCelsius
                     && AdaptivePowerPolicy.target(stored: 200) == AdaptivePowerPolicy.targetRange.upperBound
                     && AdaptivePowerPolicy.target(stored: 20) == AdaptivePowerPolicy.targetRange.lowerBound
                     && AdaptivePowerPolicy.target(stored: 82) == 82,
                     "the adaptive target stays inside its range, unset is the default")
    }

    /// A preset that failed part-way rolled the saved choice back but left
    /// the levers that landed in the CPU, so hardware and settings disagreed.
    private static func failedPresetWritesBackTheSavedChoice(_ suite: TestSuite) {
        suite.expect(PowerChoiceRestore.target(autoEppDriving: false, customInForce: nil,
                                               savedPreset: .balance, failed: .preset(.extreme)) == .preset(.balance),
                     "a failed preset writes the saved preset back")
        suite.expect(PowerChoiceRestore.target(autoEppDriving: false, customInForce: "Quiet",
                                               savedPreset: .balance, failed: .preset(.extreme)) == .custom("Quiet"),
                     "a custom profile in force is written back before the saved preset")
        suite.expect(PowerChoiceRestore.target(autoEppDriving: false, customInForce: nil,
                                               savedPreset: .extreme, failed: .preset(.extreme)) == nil
                     && PowerChoiceRestore.target(autoEppDriving: false, customInForce: "Quiet",
                                                  savedPreset: nil, failed: .custom("Quiet")) == nil,
                     "the choice that just failed is not tried again")
        suite.expect(PowerChoiceRestore.target(autoEppDriving: true, customInForce: nil,
                                               savedPreset: .balance, failed: .preset(.extreme)) == nil
                     && PowerChoiceRestore.target(autoEppDriving: false, customInForce: nil,
                                                  savedPreset: nil, failed: .preset(.extreme)) == nil,
                     "nothing is written while Auto EPP drives or when nothing was saved")

        var timedOut = AMDPowerProfileApplyResult()
        timedOut.statuses = [(.powerLimits, kIOReturnTimeout)]
        var denied = AMDPowerProfileApplyResult()
        denied.statuses = [(.powerLimits, ProcessorModel.kIOReturnNotPrivilegedCode)]
        var landed = AMDPowerProfileApplyResult()
        landed.statuses = [(.powerLimits, KERN_SUCCESS)]
        let first = timedOut.firstFailureMessage ?? ""
        let second = denied.firstFailureMessage ?? ""
        suite.expect(!first.isEmpty && first != second
                     && PowerChoiceRestore.message(applied: timedOut, restored: landed) == first
                     && PowerChoiceRestore.message(applied: timedOut, restored: nil) == first
                     && PowerChoiceRestore.message(applied: timedOut, restored: timedOut) == first
                     && PowerChoiceRestore.message(applied: timedOut, restored: denied) == "\(first) \(second)",
                     "a failed restore adds its own reason once, after the first one")

        let presets = source("Sources/RyzenStatus/Services/AMD/AmdPresetController.swift", suite)
        for name in ["withPresetTransaction", "apply(custom"] {
            suite.expect(body(of: name, in: presets).contains("PowerChoiceRestore.target("),
                         "\(name) writes the saved choice back after a failure")
        }
        suite.expect(body(of: "apply(_ preset", in: presets).contains("restore(.custom("),
                     "a failed preset writes back the custom profile it replaced")
        suite.expect(!body(of: "restore(_ target", in: presets).contains("withPresetTransaction"),
                     "the restore writes to the kext directly, never through the queue it runs in")
    }

    /// Gaming Mode was saved before Extreme was applied: a refusal left the
    /// mode saved and Auto EPP suspended, at every launch after.
    private static func gamingModeSavedOnlyOnceApplied(_ suite: TestSuite) {
        let gaming = source("Sources/RyzenStatus/Services/AMD/GamingModeService.swift", suite)
        let activate = gaming.range(of: "func activate()").flatMap { start in
            gaming.range(of: "private func applyExtremePreset", range: start.upperBound..<gaming.endIndex)
                .map { String(gaming[start.upperBound..<$0.lowerBound]) }
        } ?? ""
        suite.expect(!activate.isEmpty && !activate.contains("gamingModeActive = true"),
                     "turning the mode on saves nothing before Extreme lands")
        let apply = gaming.range(of: "private func applyExtremePreset").flatMap { start in
            gaming.range(of: "private func rollBackFailedActivation", range: start.upperBound..<gaming.endIndex)
                .map { String(gaming[start.upperBound..<$0.lowerBound]) }
        } ?? ""
        suite.expect(apply.contains("if result.succeeded")
                     && apply.contains("if isNewActivation { AmdSettingsStore.shared.gamingModeActive = true }")
                     && apply.contains("if isNewActivation { self.rollBackFailedActivation() }"),
                     "the mode is saved once Extreme landed, and a failed activation is undone")
        let rollBack = body(of: "rollBackFailedActivation", in: gaming)
        suite.expect(rollBack.contains("gamingModeActive = false") && rollBack.contains("AutoEppService.shared.resume()")
                     && rollBack.contains("isActive = false"),
                     "a refused activation turns the mode off and resumes Auto EPP")
    }

    /// Opening AMD Ryzen Power showed an alert reading "(iokit/common) not
    /// ready": the saved preset put back when the kext loaded met the kext's
    /// not-ready answer, and the raw IOKit text waited as an alert until the
    /// page opened.
    private static func notReadyIsRetriedAndExplained(_ suite: TestSuite) {
        let english = DashboardFeatureStrings.enUS
        for status in [kIOReturnNotReady, kIOReturnTimeout, kIOReturnError, kern_return_t(bitPattern: 0xE000_0FFF)] {
            let hint = ProcessorModel.privilegeHint(for: status) ?? ""
            let raw = String(cString: mach_error_string(status))
            suite.expect(!hint.isEmpty && hint != raw && !hint.contains("(iokit/"),
                         "a failed write is explained, never the raw IOKit text (0x\(String(UInt32(bitPattern: status), radix: 16)))")
        }
        var notReady = AMDPowerProfileApplyResult()
        notReady.statuses = [(.c6Idle, KERN_SUCCESS), (.powerLimits, kIOReturnNotReady)]
        suite.expect(notReady.notReady && !notReady.succeeded && !notReady.privilegeDenied
                     && !(notReady.firstFailureMessage ?? "(iokit/").contains("(iokit/"),
                     "a not-ready lever is a failure with a readable reason")
        var timedOut = AMDPowerProfileApplyResult()
        timedOut.statuses = [(.powerLimits, kIOReturnTimeout)]
        suite.expect(!timedOut.notReady, "only kIOReturnNotReady counts as not ready")

        // Kexts older than the app: the EFI was updated, the Mac not restarted.
        let old = AmdKextVersionCheck.mismatch(loaded: "3.42.0", expected: "3.44.0")
        suite.expect(old == AmdKextVersionCheck.Mismatch(loaded: "3.42.0", expected: "3.44.0"),
                     "3.42.0 loaded under an app built for 3.44.0 is older")
        suite.expect(AmdKextVersionCheck.mismatch(loaded: "3.9.0", expected: "3.10.0") != nil
                     && AmdKextVersionCheck.mismatch(loaded: "3.44.0", expected: "3.44.0") == nil
                     && AmdKextVersionCheck.mismatch(loaded: "3.45.0", expected: "3.44.0") == nil
                     && AmdKextVersionCheck.mismatch(loaded: "", expected: "3.44.0") == nil,
                     "versions compare numerically; equal, newer or unknown is no mismatch")
        let outdated = AmdWriteStatus.text(kIOReturnNotReady, strings: english, outdatedKext: old)
        suite.expect(outdated.contains("3.42.0") && outdated.contains("3.44.0") && outdated.contains("Restart"),
                     "not ready under older kexts says to restart or update them")
        suite.expect(AmdWriteStatus.text(kern_return_t(bitPattern: 0xE000_0FFF), strings: english, outdatedKext: old) == outdated
                     && AmdWriteStatus.text(ProcessorModel.kIOReturnNotPrivilegedCode, strings: english, outdatedKext: old)
                        == english.statusRequiresRoot
                     && AmdWriteStatus.text(kIOReturnNotReady, strings: english) == english.statusNotReady,
                     "an unknown code names the old kexts too; a specific refusal keeps its own reason")
        suite.expect(DashboardFeatureStrings.es.statusKextOutdatedFormat.contains("Reinicia")
                     && DashboardFeatureStrings.es.statusDriverNotReady.contains("Vuelve"),
                     "Spanish speaks to the user as tú")
        let savedVersion = AmdKextVersionCheck.loadedVersion
        let (olderKextHint, readyHint): (String?, String?) = MainActor.assumeIsolated {
            AmdKextVersionCheck.loadedVersion = "3.42.0"
            let older = FanCurveController.writeHint(for: kIOReturnNotReady)
            AmdKextVersionCheck.loadedVersion = ""
            return (older, FanCurveController.writeHint(for: kIOReturnNotReady))
        }
        AmdKextVersionCheck.loadedVersion = savedVersion
        suite.expect(olderKextHint?.contains("3.42.0") == true, "a fan write under older kexts names them")
        suite.expect(readyHint == FeatureStrings.dashboard(L10n.shared.language).statusDriverNotReady,
                     "a fan write that is not ready blames the driver")

        // Quiet retries: a few tries over about 2 s, only for "not ready".
        let delays = AmdNotReadyRetry.delaysNanoseconds
        suite.expect(delays.count == 3 && delays.reduce(0, +) <= 2_000_000_000,
                     "four tries, under 2 s of waiting in all")
        final class Probe: @unchecked Sendable {
            var answers: [kern_return_t] = []
            var attempts = 0
            var slept: [UInt64] = []
            var result: kern_return_t = KERN_SUCCESS
        }
        func runRetry(_ answers: [kern_return_t]) -> Probe {
            let probe = Probe()
            probe.answers = answers
            let done = DispatchSemaphore(value: 0)
            Task.detached {
                probe.result = await AmdNotReadyRetry.run(
                    attempt: { () async -> kern_return_t in
                        let answer = probe.answers[min(probe.attempts, probe.answers.count - 1)]
                        probe.attempts += 1
                        return answer
                    },
                    notReady: { $0 == kIOReturnNotReady },
                    sleep: { probe.slept.append($0) })
                done.signal()
            }
            _ = done.wait(timeout: .now() + 5)
            return probe
        }
        let recovers = runRetry([kIOReturnNotReady, kIOReturnNotReady, KERN_SUCCESS])
        suite.expect(recovers.result == KERN_SUCCESS && recovers.attempts == 3
                     && recovers.slept == Array(delays.prefix(2)),
                     "a driver that becomes ready lands on a later try")
        let stuck = runRetry([kIOReturnNotReady])
        suite.expect(stuck.result == kIOReturnNotReady && stuck.attempts == 4 && stuck.slept == delays,
                     "a driver that stays not ready is tried four times, then reported")
        let refused = runRetry([kIOReturnTimeout])
        suite.expect(refused.result == kIOReturnTimeout && refused.attempts == 1 && refused.slept.isEmpty,
                     "any other answer is not retried")

        // Wiring: the app's own re-apply retries and reports inline.
        let presets = source("Sources/RyzenStatus/Services/AMD/AmdPresetController.swift", suite)
        let reapply = body(of: "reapplySaved", in: presets)
        suite.expect(reapply.contains("withPresetTransaction(preset, automatic: true)")
                     && reapply.contains("withPresetTransaction(.extreme, automatic: true)")
                     && reapply.contains("AmdNotReadyRetry.run")
                     && reapply.contains("automaticReapplyFailure"),
                     "the saved preset or profile put back after load or wake retries and reports inline")
        let transaction = body(of: "withPresetTransaction", in: presets)
        suite.expect(transaction.contains("AmdNotReadyRetry.run")
                     && transaction.contains("self?.automaticReapplyFailure = message"),
                     "an automatic transaction keeps its failure out of the alert")
        let page = source("Sources/RyzenStatus/UI/Settings/AmdPowerSettingsView.swift", suite)
        suite.expect(page.contains("presetCtrl.automaticReapplyFailure")
                     && page.contains("l10n.dashboard.savedPowerNotApplied"),
                     "the AMD Ryzen Power page shows that failure in place")
    }

    private static func presetFailureMessage(_ suite: TestSuite) {
        let privilegeHint = ProcessorModel.privilegeHint(for: ProcessorModel.kIOReturnNotPrivilegedCode)
        var denied = AMDPowerProfileApplyResult()
        denied.statuses = [(.c6Idle, kIOReturnUnsupported), (.cpb, ProcessorModel.kIOReturnNotPrivilegedCode)]
        suite.expect(denied.privilegeDenied && denied.firstFailureMessage == privilegeHint && !denied.succeeded,
                     "a profile denied privilege shows the privilege hint, not another lever's error")
        var skipped = AMDPowerProfileApplyResult()
        skipped.statuses = [(.cpb, KERN_SUCCESS)]
        skipped.skipped = [.epp, .powerLimits]
        suite.expect(skipped.succeeded && !skipped.privilegeDenied && skipped.firstFailureMessage == nil,
                     "levers the CPU lacks are skipped, not failures")

        // ZenTune classes and limits.
        let xt = AMDPresetClass.classify(brand: "AMD Ryzen 9 5900XT 16-Core Processor",
                                         family: 0x19, model: 0x21, isApu: false)
        suite.expect(xt == .desktopX9(preRaphael: true), "a 5900XT is ZenTune's pre-Raphael X 9-series")
        let eco = AMDPowerPreset.eco.profile(for: xt)
        suite.expect(eco.pptW == 65 && eco.tdcA == 90 && eco.edcA == 90 && eco.chtcC == 95
                     && eco.cpb == false && eco.c6Idle == true && eco.epp == 255,
                     "Eco on a 5900XT: 65 W / 90 A / 90 A, 95 °C, boost off, CC6, EPP 255")
        let extreme = AMDPowerPreset.extreme.profile(for: xt)
        suite.expect(extreme.pptW == 170 && extreme.tdcA == 230 && extreme.edcA == 230 && extreme.c6Idle == false,
                     "Extreme on a 5900XT: 170 W / 230 A / 230 A without CC6")
        suite.expect(AMDPresetClass.classify(brand: "AMD Ryzen 7 5800X3D 8-Core Processor", family: 0x19, model: 0x21, isApu: false) == .desktopX3D
                     && AMDPresetClass.desktopX3D.tctlCelsius == 85,
                     "X3D parts get their own class and an 85 °C limit")
        suite.expect(AMDPresetClass.classify(brand: "AMD Ryzen 9 7950X 16-Core Processor", family: 0x19, model: 0x61, isApu: false)
                     == .desktopX9(preRaphael: false), "Raphael uses the AM5 X 9-series limits")
        suite.expect(AMDPresetClass.classify(brand: "AMD Ryzen 7 5700G with Radeon Graphics", family: 0x19, model: 0x50, isApu: true) == .apuDesktopG
                     && AMDPresetClass.apuDesktopG.limits(.balance)?.ppt == 65
                     && AMDPresetClass.apuDesktopG.limits(.balance)?.tdc == nil,
                     "desktop G APUs take a STAPM limit only")
        suite.expect(AMDPresetClass.classify(brand: "AMD Ryzen 5 3600 6-Core Processor", family: 0x17, model: 0x71, isApu: false) == .desktopStandard,
                     "a part without suffix is ZenTune's standard desktop class")

        // Profile files and ZenTune backups.
        let zenTune = Data(#"{"format":"ZenTune Preset Backup","version":1,"custom_presets":[{"name":"Quiet","tctl_temp":{"enabled":true,"value":80},"ppt_limit":{"enabled":true,"value":88},"tdc_limit":{"enabled":false,"value":60},"pbo_scalar":{"enabled":true,"value":2},"coall":{"enabled":true,"value":-40},"oc_clk":{"enabled":true,"value":4400}}]}"#.utf8)
        let outcome = AMDPowerProfileFile.decode(zenTune)
        let quiet = outcome?.profiles.first
        suite.expect(quiet?.name == "Quiet" && quiet?.chtcC == 80 && quiet?.pptW == 88 && quiet?.tdcA == nil
                     && quiet?.pboScalarX100 == 200 && quiet?.coAll == -30,
                     "a ZenTune record maps its enabled fields and clamps the all-core margin")
        suite.expect(outcome?.skippedKeys == ["oc_clk"], "fields with no equivalent are reported")
        let roundTrip = AMDPowerProfileFile.encode([eco]).flatMap(AMDPowerProfileFile.decode)
        suite.expect(roundTrip?.profiles == [eco], "the app's own profile file round-trips")
        suite.expect(AMDPowerProfileFile.decode(Data("{}".utf8)) == nil, "an unrelated JSON file is refused")

        // Adaptive power limit.
        suite.expect(AdaptivePowerPolicy.next(currentW: 125, ceilingW: 125, tempC: 85, targetC: 80,
                                              cpuLoad: 90, loadThreshold: 50) == 120,
                     "above the target the limit drops 5 W")
        suite.expect(AdaptivePowerPolicy.next(currentW: 45, ceilingW: 125, tempC: 90, targetC: 80,
                                              cpuLoad: 90, loadThreshold: 50) == 45,
                     "the limit never drops below 45 W")
        suite.expect(AdaptivePowerPolicy.next(currentW: 100, ceilingW: 125, tempC: 60, targetC: 80,
                                              cpuLoad: 90, loadThreshold: 50) == 105
                     && AdaptivePowerPolicy.next(currentW: 125, ceilingW: 125, tempC: 60, targetC: 80,
                                                 cpuLoad: 90, loadThreshold: 50) == 125,
                     "cool and busy climbs back, never past the profile's PPT")
        suite.expect(AdaptivePowerPolicy.next(currentW: 100, ceilingW: 125, tempC: 75, targetC: 80,
                                              cpuLoad: 90, loadThreshold: 50) == 100,
                     "inside the 10 °C margin the limit holds")
    }

    // MARK: - Caches

    private static func pmTableAgeAtReadTime(_ suite: TestSuite) {
        let box = ProcessorModel.PMTableBox()
        box.update(nil, capturedAtUptime: 0)
        suite.expect(box.ageMs(now: 100) == nil, "no capture, no age")
        box.update(nil, capturedAtUptime: 90)
        suite.expect(box.ageMs(now: 100) == 10_000, "the age grows with the clock after the read")
        suite.expect(box.ageMs(now: 89) == 0, "clock skew clamps the age to 0")
        suite.expect(box.freshSocketPowerW == 0 && box.freshCoreClocksMHz.isEmpty,
                     "nothing decoded, nothing promoted")
    }

    private static func cachesClear(_ suite: TestSuite) {
        let power = ProcessorModel.PowerCache()
        power.setCPU(5)
        power.setGPU(3)
        power.setCPUTemp(40)
        power.reset()
        suite.expect(power.cpuWatts == 0 && power.gpuWatts == 0 && power.cpuTemp == 0,
                     "an unload clears the power cache")
    }

    // MARK: - Wiring (no pure seam)

    private static func source(_ path: String, _ suite: TestSuite) -> String {
        let text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        suite.expect(!text.isEmpty, "\(path) is readable")
        return text
    }

    /// Every expandable group in the UI opens from its whole header, not
    /// only the small chevron: a plain `DisclosureGroup(` must have a label
    /// with `.disclosureHeader` before the next group starts.
    private static func disclosureHeadersToggleWholeRow(_ suite: TestSuite) {
        let root = "Sources/RyzenStatus/UI"
        let files = (FileManager.default.enumerator(atPath: root)?.allObjects as? [String] ?? [])
            .filter { $0.hasSuffix(".swift") && !$0.hasSuffix("DisclosureHeader.swift") }
        suite.expect(!files.isEmpty, "the UI sources are readable")
        for file in files {
            let text = (try? String(contentsOfFile: "\(root)/\(file)", encoding: .utf8)) ?? ""
            var pieces = text.components(separatedBy: "DisclosureGroup(")
            guard pieces.count > 1 else { continue }
            var plain: [String] = []
            for index in 1..<pieces.count where !pieces[index - 1].hasSuffix("Header") {
                plain.append(pieces[index])
            }
            pieces = plain
            for piece in pieces {
                // The piece runs to the next group of any kind, which is enough
                // to hold this group's label.
                suite.expect(piece.contains(".disclosureHeader("),
                             "\(file): a DisclosureGroup opens from its whole header")
            }
        }
    }

    /// The text of `name`'s body: from its declaration to the next `func`.
    private static func body(of name: String, in text: String) -> String {
        guard let start = text.range(of: "func \(name)") ?? text.range(of: "var \(name)") else { return "" }
        let rest = text[start.upperBound...]
        let end = rest.range(of: "\n    func ")?.lowerBound ?? rest.endIndex
        return String(rest[..<end])
    }

    private static func wiring(_ suite: TestSuite) {
        let controller = source("Sources/RyzenStatus/Services/AMD/FanCurveController.swift", suite)
        suite.expect(!body(of: "setManualPWM", in: controller).contains("mapKextFanToCurve"),
                     "a manual duty step does not unmap the fan first")
        suite.expect(body(of: "disableCurves", in: controller).contains("enqueueKextWrite"),
                     "disabling the curves joins the ordered write chain")
        for name in ["setFanMode", "setManualPWM", "setAllAuto", "setAllMaxSpeed",
                     "enforceManualThermalGuard", "currentCPUOrPackageTemp"] {
            let text = body(of: name, in: controller)
            suite.expect(!text.isEmpty && !text.contains("ProcessorModel.shared.set")
                         && !text.contains("ProcessorModel.shared.map")
                         && !text.contains("getTelemetry()"),
                         "\(name) makes no kext call on the main actor")
        }
        suite.expect(body(of: "pushGPUTempIfNeeded", in: controller).contains("enqueueKextWrite"),
                     "the GPU temperature bridge writes through the chain")
        suite.expect(!controller.contains("curveUploadTask") && !controller.contains("mappingUploadTask"),
                     "the curve and mapping uploads go through the write chain, not their own tasks")
        suite.expect(controller.contains("kextWriteTail") && !controller.contains("kextWriteTail?.cancel()"),
                     "nothing cancels the write chain")
        suite.expect(body(of: "persistMappings", in: controller).contains("refusedMappings.saved(live: fanMappings)"),
                     "a refused write never reaches the saved fan mappings")

        let editor = source("Sources/RyzenStatus/UI/Settings/FanCurveEditor.swift", suite)
        suite.expect(!editor.contains("getTelemetry()"), "the curve editor's body makes no kext call")

        let model = source("Sources/RyzenStatus/Services/AMD/ProcessorModel.swift", suite)
        suite.expect(model.contains("await self.forgetUnloadedKext()"),
                     "the watchdog clears the kext's caches when it unloads")
        let getFans = body(of: "getFans", in: model)
        suite.expect(getFans.contains("guard AMDFanSafety.isHeaderWired(raw: raw) else { continue }")
                     && getFans.contains("FanSnapshot(id: i,"),
                     "an unwired fan channel is left out and the others keep their kext index as id")
        suite.expect(body(of: "_finishInit", in: model).contains("kextChanged(loaded: true)")
                     && body(of: "_finishInit", in: model).contains("reapplySaved()")
                     && body(of: "_finishInit", in: model).contains("reapplyC6Idle()")
                     && body(of: "forgetUnloadedKext", in: model).contains("kextChanged(loaded: false)"),
                     "every kext load puts the saved choices back and tells Auto EPP; an unload stops it")
        let autoEpp = source("Sources/RyzenStatus/Services/AMD/AutoEppService.swift", suite)
        let setEnabled = body(of: "setEnabled", in: autoEpp)
        suite.expect(!autoEpp.contains("setCPPCActiveMode(active: false)")
                     && setEnabled.contains("restoreManualEPP") && setEnabled.contains("restoreManualBoost()")
                     && setEnabled.contains("withPresetTransaction(preset)"),
                     "switching Auto EPP off restores the user's preset or manual settings, never selector 24 = 0")
        suite.expect(body(of: "poll", in: autoEpp).contains("applyPreset(preset)")
                     && body(of: "poll", in: autoEpp).contains("showAutoPreset(applied ? preset : nil)")
                     && body(of: "stopLoop", in: autoEpp).contains("showAutoPreset(nil)"),
                     "Auto EPP applies and shows its target's whole preset profile")
        for view in ["Sources/RyzenStatus/UI/Settings/AmdPowerSettingsView.swift",
                     "Sources/RyzenStatus/UI/MenuPanel/AmdControlSection.swift"] {
            let text = source(view, suite)
            suite.expect(text.contains("presetCtrl.shownPreset == preset")
                         && !text.contains("autoEpp.isActive && autoEpp.controlsCPB"),
                         "\(view) highlights Auto EPP's preset and keeps the boost toggle usable")
        }
        suite.expect(model.contains("isLikelyStale, !self.probeConnection()"),
                     "a suspect handle is reopened only when the probe fails too")
        suite.expect(!model.contains("func setPState(def"), "the unused P-state definition write is gone")
        suite.expect(!model.contains("(PStateDef[1] & 0x8000000000000000) == 0"),
                     "P-state reads and writes share one routing rule")
        suite.expect(body(of: "refreshPMTableBox", in: model).contains("getPMTableSnapshot(info: info)"),
                     "a PM-table refresh makes one selector 56 call")
        suite.expect(!model.contains("getPackageC6Residency") && !model.contains("getCoreInstRetired"),
                     "selectors 31 and 33 are no longer read")

        let c6 = source("Sources/RyzenStatus/Services/AMD/C6ResidencyService.swift", suite)
        suite.expect(c6.contains("func startPolling()") && c6.contains("func stopPolling()")
                     && !c6.contains("willSleepNotification"),
                     "the residency poll is client-counted, with no sleep observers")
        let grid = source("Sources/RyzenStatus/UI/MenuPanel/CPUCoreGridView.swift", suite)
        suite.expect(grid.contains("C6ResidencyService.shared.startPolling()")
                     && grid.contains("C6ResidencyService.shared.stopPolling()"),
                     "the core grid is the residency poll's client")
        let delegate = source("Sources/RyzenStatus/App/AppDelegate.swift", suite)
        suite.expect(!delegate.contains("C6ResidencyService.shared.start()"),
                     "the residency poll no longer starts at launch")

        let settings = source("Sources/RyzenStatus/UI/Settings/AmdPowerSettingsView.swift", suite)
        suite.expect(body(of: "exportPMTable", in: settings).contains("Task.detached"),
                     "the PM-table save captures off the main actor")

        let smc = source("Sources/RyzenStatus/Services/SystemMonitor/SMCClient.swift", suite)
        suite.expect(!smc.contains("cmdWriteKey") && !smc.contains("func write"),
                     "the SMC client has no write path")
        let dump = source("Sources/RyzenStatus/Services/SystemMonitor/SMCDumpService.swift", suite)
        suite.expect(!dump.contains("lastKeyDiscovery"), "SMC keys are not re-listed on a timer")
        let sensors = source("Sources/RyzenStatus/UI/Settings/SensorsView.swift", suite)
        suite.expect(sensors.contains("smcDump.rediscoverKeys()"),
                     "SMC keys are listed when the Sensors page opens")
    }

    // MARK: - AMDCCDScheduler.kext
    private static func ccdSchedulerStatus(_ suite: TestSuite) {
        let s = CCDSchedulerStatus.parse("state 1 mode 1 psets 2 new 10 kept 5 same 3 nohint 2")
        suite.expect(s == CCDSchedulerStatus(rawState: 1, mode: 1, psets: 2, newThreads: 10, keptHome: 5,
                                             sameAnyway: 3, noHint: 2),
                     "debug.ccd_stat is parsed key by key")
        suite.expect(s?.isActive == true, "state 1 with mode 1 is active")
        suite.expect(s?.busyHome == nil, "a kext without the full counter leaves it out")
        let full = CCDSchedulerStatus.parse("state 1 mode 1 psets 2 new 10 kept 5 same 3 nohint 2 full 4")
        suite.expect(full?.busyHome == 4 && full?.keptHome == 5, "0.2.1 and later: full is read")
        suite.expect(CCDSchedulerStatus.parse("state 1 mode 1 psets 2 new 10 kept 5 same 3 nohint 2 full x")?.busyHome == nil,
                     "a malformed full counter is left out, the rest still parses")
        let legacy = CCDSchedulerStatus.parse("state 1 mode 2 psets 2 new 0 kept 0 same 0 nohint 0 full 0")
        suite.expect(legacy?.isLegacyMode == true && legacy?.isActive == false,
                     "mode 2 is the 0.1.0 comparison mode, not the active mode")
        suite.expect(CCDSchedulerStatus.parse("state 1 mode 0 psets 2 new 0 kept 0 same 0 nohint 0")?.isActive == false,
                     "mode 0 is hooked but not active")
        suite.expect(CCDSchedulerStatus.parse("state 3 mode 1 psets 2 new 0 kept 0 same 0 nohint 0")?.state == .layoutMismatch,
                     "state 3 is a kernel the kext does not know")
        suite.expect(CCDSchedulerStatus.parse("state 1 mode 1 psets 2 new 10") == nil,
                     "a string missing counters is rejected, not filled with zeros")
        suite.expect(CCDSchedulerStatus.parse("state x mode 1 psets 2 new 0 kept 0 same 0 nohint 0") == nil,
                     "a malformed number is rejected")
        suite.expect(CCDSchedulerStatus.parse("state 9 mode 1 psets 2 new 0 kept 0 same 0 nohint 0 extra 4")?.state == nil,
                     "an unknown state stays unknown and extra keys are ignored")
        suite.expect(CCDSchedulerStatus.l3Domains(cacheConfig: [32, 2, 2, 16, 0], logicalCPUs: 32) == 2,
                     "5900XT: 16 logical CPUs per L3 -> 2 CCDs")
        suite.expect(CCDSchedulerStatus.l3Domains(cacheConfig: [16, 2, 2, 16, 0], logicalCPUs: 16) == 1,
                     "single-CCD part -> 1")
        suite.expect(CCDSchedulerStatus.l3Domains(cacheConfig: [32, 2, 2, 0], logicalCPUs: 32) == 1,
                     "no L3 sharing data -> 1, never a division by zero")
    }
}
