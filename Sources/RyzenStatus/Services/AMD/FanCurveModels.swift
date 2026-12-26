// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

// MARK: - Fan Sensor

enum FanSensor: Int, Codable, CaseIterable, Sendable {
    case cpu = 0
    case gpu = 1
}

// MARK: - Fan Control Mode

enum FanControlMode: Int, Codable, Sendable, CaseIterable {
    case auto = 0
    case curve = 1
    case manual = 2
}

// MARK: - Fan State (Source of Truth Model)

struct FanState: Identifiable, Sendable, Hashable {
    let id: Int                       // SuperIO fan index (0..<16)
    var name: String
    var rpm: UInt64                   // selector 93 (RPM)
    /// Mirrors FanSnapshot.rpmValid.
    var rpmValid: Bool = true
    var throttlePWM: UInt8            // selector 94 bits [15:8] (0-255 SMC scale)
    var isKextAuto: Bool              // selector 94 bit 0 (1 = Auto / SmartGuardian)
    var controlMode: FanControlMode   // derived from hardware state + intent
    var mappedCurveIndex: Int?        // 0..<4, nil if unmapped/Auto
    var manualPWM: UInt8?             // non-nil in .manual (0-255)
    var isHidden: Bool
    var customName: String?

    init(id: Int,
         name: String,
         rpm: UInt64,
         throttlePWM: UInt8,
         isKextAuto: Bool,
         controlMode: FanControlMode,
         mappedCurveIndex: Int? = nil,
         manualPWM: UInt8? = nil,
         isHidden: Bool = false,
         customName: String? = nil,
         rpmValid: Bool = true) {
        self.id = id
        self.name = name
        self.rpm = rpm
        self.throttlePWM = throttlePWM
        self.isKextAuto = isKextAuto
        self.controlMode = controlMode
        self.mappedCurveIndex = mappedCurveIndex
        self.manualPWM = manualPWM
        self.isHidden = isHidden
        self.customName = customName
        self.rpmValid = rpmValid
    }

    var pwmPercentage: Double {
        (Double(throttlePWM) / 255.0) * 100.0
    }

    var effectiveDisplayName: String {
        if let customName, !customName.isEmpty {
            return customName
        }
        return name.isEmpty ? "Fan \(id + 1)" : name
    }

    /// True when this fan header is likely an AIO or water pump.
    /// Matched against custom/hardware name ("pump", "bomba", "aio") or header index 5
    /// (the dedicated AIO_PUMP header on the ASUS Crosshair VII Hero / IT8665E motherboard).
    var isPumpHeader: Bool {
        let n = effectiveDisplayName.lowercased()
        return n.contains("pump") || n.contains("bomba") || n.contains("aio") || id == 5
    }
}

// MARK: - Legacy / Telemetry Fan Snapshot

struct FanSnapshot: Identifiable, Sendable, Hashable {
    let id: Int
    var name: String
    var rpm: UInt64
    /// False when the tachometer word was implausible (out of the
    /// 0–10500 window). `rpm` is UInt64 so there is no in-band sentinel; the old
    /// `min(rpm, 9999)` laundering hid the fault from the UI and any future
    /// stall detection.
    var rpmValid: Bool = true
    var throttle: UInt8
    var isOverridden: Bool

    @available(*, deprecated, renamed: "isOverridden")
    var isOverrided: Bool {
        get { isOverridden }
        set { isOverridden = newValue }
    }

    var pwmPercentage: Double {
        (Double(throttle) / 255.0) * 100.0
    }
}

// MARK: - Fan Curve Point

struct FanCurvePoint: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    var temp: Double // 0-100 °C
    var pwm: Double  // 0-100 % (UI scale)

    init(id: UUID = UUID(), temp: Double, pwm: Double) {
        self.id = id
        self.temp = temp
        self.pwm = pwm
    }
}

// MARK: - Fan Curve Definition

struct FanCurveDefinition: Codable, Identifiable, Hashable, Sendable {
    var id: UUID
    var name: String
    var kextSlot: Int                 // 0..<4, assigned on upload
    var points: [FanCurvePoint]       // edit-time (0-100 % PWM)
    var sourceSensor: FanSensor       // 0=cpu, 1=gpu
    var hysteresis: UInt8             // °C (1..5)
    var rampRate: UInt8               // UI scale %/s (1..20) — converted on pack

    init(id: UUID = UUID(),
         name: String,
         kextSlot: Int = 0,
         points: [FanCurvePoint],
         sourceSensor: FanSensor = .cpu,
         hysteresis: UInt8 = 2,
         rampRate: UInt8 = 5) {
        self.id = id
        self.name = name
        self.kextSlot = kextSlot
        self.points = points
        self.sourceSensor = sourceSensor
        self.hysteresis = hysteresis
        self.rampRate = rampRate
    }

    /// Converts edit points (0-100% PWM) to the kext 256-point UInt8 LUT (0-255 PWM).
    /// Numeric contract: convert anchor points to 0-255 first (`round(pwm * 2.55)`),
    /// then interpolate in Double 0-255, and `.rounded()` per entry.
    func makeSMC_LUT() -> [UInt8] {
        FanCurveDefinition.interpolateAnchorsToSMC_LUT(points: points)
    }

    /// Converts edit points (0-100% PWM) to a 256-point Double array (0-100%) for UI graph rendering.
    func generateRPMLUT() -> [Double] {
        FanCurveDefinition.interpolatePointsToPercentLUT(points: points)
    }

    /// Pure LUT generator converting anchors to 0-255 scale first, then interpolating.
    static func interpolateAnchorsToSMC_LUT(points: [FanCurvePoint]) -> [UInt8] {
        guard !points.isEmpty else {
            return [UInt8](repeating: 0, count: 256)
        }
        let sorted = points.sorted { $0.temp < $1.temp }

        let convertedAnchors: [(temp: Int, pwm: Int)] = sorted.map { pt in
            let t = min(255, max(0, Int(pt.temp.rounded())))
            let p = min(255, max(0, Int((pt.pwm * 2.55).rounded())))
            return (temp: t, pwm: p)
        }

        return AMDFanCurvePreset.interpolate(anchors: convertedAnchors)
    }

    /// Interpolates points directly in percentage scale (0-100%).
    static func interpolatePointsToPercentLUT(points: [FanCurvePoint]) -> [Double] {
        var lut = [Double](repeating: 0.0, count: 256)
        let sorted = points.sorted { $0.temp < $1.temp }
        guard let firstPt = sorted.first, let lastPt = sorted.last else { return lut }

        for temp in 0...255 {
            let tempD = Double(temp)
            if tempD <= firstPt.temp {
                lut[temp] = firstPt.pwm
                continue
            }
            if tempD >= lastPt.temp {
                lut[temp] = lastPt.pwm
                continue
            }
            for i in 0..<(sorted.count - 1) {
                let p1 = sorted[i]
                let p2 = sorted[i + 1]
                if tempD >= p1.temp && tempD <= p2.temp {
                    let span = p2.temp - p1.temp
                    let pct = span > 0 ? (tempD - p1.temp) / span : 0.0
                    let interpPWM = p1.pwm + pct * (p2.pwm - p1.pwm)
                    lut[temp] = interpPWM
                    break
                }
            }
        }
        return lut
    }

    /// Validates that points form a coherent fan curve (>=2 points, temps in 0-100, pwms in 0-100).
    static func isValid(points: [FanCurvePoint]) -> Bool {
        guard points.count >= 2 else { return false }
        for pt in points {
            guard pt.temp >= 0 && pt.temp <= 100 && pt.pwm >= 0 && pt.pwm <= 100 else {
                return false
            }
        }
        return true
    }

    /// Packs this curve into the 272-byte `AMDFanCurveInput` struct for selector 101.
    func makeKextInput(slot: Int) -> AMDFanCurveInput {
        let convertedRampRate = UInt32(min(100, max(1, Int((Double(rampRate) * 2.55).rounded()))))
        let convertedHysteresis = UInt32(min(10, max(0, Int(hysteresis))))
        return AMDFanCurveInput(
            curveIndex: UInt32(slot),
            sourceSensor: UInt32(sourceSensor.rawValue),
            hysteresis: convertedHysteresis,
            rampRate: convertedRampRate,
            lut: makeSMC_LUT()
        )
    }

    // MARK: - Pure Math & Mapping Helpers

    /// Computes the next PWM level stepped smoothly according to ramp rate (%/s) and elapsed time (seconds).
    static func stepPWM(current: Double, target: Double, rampPerSec: Double, dt: Double) -> Double {
        guard dt > 0, rampPerSec > 0 else { return target }
        let maxStep = rampPerSec * dt
        let diff = target - current
        if abs(diff) <= maxStep {
            return target
        }
        return current + (diff > 0 ? maxStep : -maxStep)
    }

    /// Evaluates temperature with hysteresis against a reference anchor.
    /// Updates anchor only when temperature delta reaches or exceeds threshold.
    static func applyHysteresis(anchor: Double, raw: Double, threshold: Double) -> (effective: Double, newAnchor: Double) {
        if threshold <= 0 || abs(raw - anchor) >= threshold {
            return (effective: raw, newAnchor: raw)
        } else {
            return (effective: anchor, newAnchor: anchor)
        }
    }

    /// Compacts fan mapping indices when a curve at `deletedIndex` is removed:
    /// - Fans mapped to `deletedIndex` are set to `-1` (Auto mode)
    /// - Fans mapped to higher indices are shifted down by 1
    /// - Other mappings remain intact
    static func compactMappingsOnDeletion(mappings: [Int: Int], deletedIndex: Int) -> [Int: Int] {
        var result: [Int: Int] = [:]
        for (fanId, curveIdx) in mappings {
            if curveIdx == deletedIndex {
                result[fanId] = -1
            } else if curveIdx > deletedIndex {
                result[fanId] = curveIdx - 1
            } else {
                result[fanId] = curveIdx
            }
        }
        return result
    }
}

typealias FanCurve = FanCurveDefinition

// MARK: - Fan Polling Policy

/// When the fan controller polls the hardware. Kept apart from the
/// controller so it can be tested.
enum FanPollingPolicy {
    /// While a view shows live fan state.
    static let viewInterval: TimeInterval = 1.5
    /// With every view closed, while the safety work needs the poll.
    static let safetyInterval: TimeInterval = 3

    /// The poll interval, or nil for no poll. A manual fan needs the thermal
    /// guard and a GPU-sourced curve needs the GPU temperature fed to the
    /// kext, whether or not a window is open.
    static func interval(viewClients: Int, hasManualFan: Bool, hasGPUCurve: Bool) -> TimeInterval? {
        if viewClients > 0 { return viewInterval }
        if hasManualFan || hasGPUCurve { return safetyInterval }
        return nil
    }

    /// Whether the controller has to come up at launch: the curves are on
    /// and at least one fan is mapped to one. The upload itself still checks
    /// each mapping against the curves that exist.
    static func needsStartAtLaunch(curvesEnabled: Bool, mappings: [Int: Int]) -> Bool {
        curvesEnabled && mappings.values.contains { $0 >= 0 }
    }
}

// MARK: - GPU Curve Temperature Source

/// Where a GPU-sourced fan curve gets its temperature: the kext's own GPU
/// list, or, when the kext sees no GPU, the temperature the system reports
/// through IOAccelerator (`Temperature(C)`), if there is one. The fan poll reads either one itself, so the curve keeps
/// a live value with every window closed.
enum FanCurveGPUTemperature {
    /// Highest reading the kext bridge (selector 103) is sent.
    static let maximumCelsius = 120.0

    static func isUsable(_ celsius: Double?) -> Bool {
        guard let celsius else { return false }
        return celsius.isFinite && celsius > 0 && celsius <= maximumCelsius
    }

    /// Whether the curve editor offers the GPU sensor: only when the fan
    /// poll has a GPU reading of its own to feed the curve.
    static func offersGPUSensor(kextGPUCount: Int, acceleratorCelsius: Double?) -> Bool {
        kextGPUCount > 0 || isUsable(acceleratorCelsius)
    }

    /// Whether the fan poll reads IOAccelerator instead of the kext.
    static func pollReadsAccelerator(kextGPUCount: Int) -> Bool {
        kextGPUCount <= 0
    }

    /// What the IOAccelerator path sends to selector 103 this poll, or nil
    /// to send nothing. A usable reading is sent as is. When it disappears
    /// after one was sent, 0 is sent once: the kext reads 0 as "no GPU
    /// reading" and the curve falls back to the CPU temperature.
    static func acceleratorBridgeValue(fresh: Double?, lastSent: Double) -> Double? {
        if isUsable(fresh) { return fresh }
        return lastSent > 0 ? 0 : nil
    }

    /// The IOAccelerator latch once a selector-103 write finishes. The latch
    /// moves to `sent` when the write is queued; a write that failed puts back
    /// `previous`, so a 0 clear that did not land is sent again on the next
    /// poll. A newer write that already moved the latch is left alone.
    static func latchAfterWrite(current: Double, sent: Double, previous: Double, succeeded: Bool) -> Double {
        succeeded || current != sent ? current : previous
    }
}

// MARK: - Fan Write Plan

/// One fan write the controller sends to the kext.
enum FanKextWrite: Equatable, Sendable {
    /// Selector 102. A curve of -1 unmaps the fan, and the kext then hands
    /// it back to the BIOS (`setDefaultFanControl`).
    case mapToCurve(fan: Int, curve: Int)
    /// Selector 95 with this user duty; the thermal guard is applied at
    /// write time.
    case manualDuty(fan: Int, pwm: UInt8)
    /// Selector 96: the fan back to the BIOS.
    case biosControl(fan: Int)

    var isManualDuty: Bool {
        if case .manualDuty = self { return true }
        return false
    }
}

/// Turns the controller's fan state into kext writes. Kept apart from the
/// controller so it can be tested.
enum FanKextWritePlan {
    /// The writes that bring the kext in line with the controller.
    ///
    /// A manual fan never gets `mapToCurve(-1)` on its own: the kext answers
    /// that by handing the fan to the BIOS, which drops its duty. It gets one
    /// only when the kext still holds a curve for it, and then directly
    /// followed by its duty.
    ///
    /// - Parameters:
    ///   - mappings: fan → curve slot; -1 or a slot without a curve means
    ///     "not on a curve".
    ///   - manualPWMs: the fans in manual mode, with their user duty.
    ///   - kextMappings: the curve slot the kext holds for each fan, as far
    ///     as the app's own writes say; absent = not on a kext curve.
    ///   - curveCount: how many curves exist.
    ///   - assertDutyFor: manual fans whose duty is written even when their
    ///     mapping needs no change (the user just set it, or the kext dropped
    ///     it when the connection was reopened).
    static func writes(mappings: [Int: Int],
                       manualPWMs: [Int: UInt8],
                       kextMappings: [Int: Int],
                       curveCount: Int,
                       assertDutyFor: Set<Int> = []) -> [FanKextWrite] {
        let fanIds = Set(mappings.keys).union(manualPWMs.keys).union(kextMappings.keys)
        var writes: [FanKextWrite] = []
        for fan in fanIds.sorted() {
            let mapped = mappings[fan].flatMap { (0..<curveCount).contains($0) ? $0 : nil }
            let held = kextMappings[fan].flatMap { $0 >= 0 ? $0 : nil }
            if let mapped {
                if held != mapped { writes.append(.mapToCurve(fan: fan, curve: mapped)) }
            } else if let pwm = manualPWMs[fan] {
                if held != nil {
                    writes.append(.mapToCurve(fan: fan, curve: -1))
                    writes.append(.manualDuty(fan: fan, pwm: pwm))
                } else if assertDutyFor.contains(fan) {
                    writes.append(.manualDuty(fan: fan, pwm: pwm))
                }
            } else if held != nil {
                writes.append(.mapToCurve(fan: fan, curve: -1))
            }
        }
        return writes
    }

    /// The mappings that run: the saved ones while the curves are on, none
    /// while they are off. Turning the curves off hands every fan to the
    /// BIOS but keeps the user's assignments, so turning them back on puts
    /// each fan on its curve again.
    static func runningMappings(saved: [Int: Int], curvesEnabled: Bool) -> [Int: Int] {
        curvesEnabled ? saved : [:]
    }

    /// The curve slot the kext holds for the fan after `write` succeeded,
    /// or nil when the write does not change it: since kext 3.51.0 a manual
    /// duty (95) and the BIOS (96) take the fan off its curve, and an older
    /// one leaves the mapping alone.
    static func heldCurve(after write: FanKextWrite, kext version: String) -> (fan: Int, curve: Int?)? {
        switch write {
        case .mapToCurve(let fan, let curve): return (fan, curve >= 0 ? curve : nil)
        case .biosControl(let fan), .manualDuty(let fan, _):
            let leaves = !version.isEmpty && AmdKextVersionCheck.mismatch(loaded: version, expected: "3.51.0") == nil
            return leaves ? (fan, nil) : nil
        }
    }
}

// MARK: - Saved Fan Settings

/// Reads the fan curves and mappings saved as JSON. A value that is there
/// but does not decode (a schema change without a migration, a damaged
/// write) is copied aside before the caller falls back to the defaults: the
/// controller saves whatever it loaded, so the defaults would otherwise
/// replace the user's data at once and for good.
enum FanSettingsBlob {
    /// Where an unreadable value under `key` is kept.
    static func unreadableKey(for key: String) -> String { key + ".unreadable" }

    static func decode<T: Decodable>(_ type: T.Type, forKey key: String,
                                     in defaults: UserDefaults) -> T? {
        guard let data = defaults.data(forKey: key) else { return nil }
        if let value = try? JSONDecoder().decode(T.self, from: data) { return value }
        defaults.set(data, forKey: unreadableKey(for: key))
        return nil
    }
}

// MARK: - Saved Fan Mappings

/// The fan mappings the user chose, kept apart from the ones running now.
///
/// A write the kext refuses for privileges takes the fan off its curve in
/// the live state, so the UI shows the BIOS in charge and the thermal guard
/// stops retrying. The refusal can be passing (the privilege is not there
/// yet at launch), so it must not reach what is saved: the user's value is
/// held here and saved in place of the live one until the user changes that
/// fan or a privileged write succeeds and the value is applied again.
struct FanMappingRecord: Equatable {
    /// Fans whose live mapping a refusal changed, with the user's value.
    private(set) var heldBack: [Int: Int] = [:]

    var isEmpty: Bool { heldBack.isEmpty }

    /// A refused write is moving `fan` off `userValue` in the live state.
    /// A fan refused twice keeps the first value: that one is the user's.
    mutating func noteRefusal(fan: Int, userValue: Int) {
        if heldBack[fan] == nil { heldBack[fan] = userValue }
    }

    /// The user set these fans themselves: their new value is the one saved.
    mutating func userChanged<S: Sequence>(fans: S) where S.Element == Int {
        for fan in fans { heldBack[fan] = nil }
    }

    /// A curve was deleted: the held values follow the same compaction as
    /// the live ones.
    mutating func compactOnDeletion(deletedIndex: Int) {
        heldBack = FanCurveDefinition.compactMappingsOnDeletion(mappings: heldBack, deletedIndex: deletedIndex)
    }

    /// What goes to UserDefaults: the live mappings with the user's value in
    /// place of every refused one.
    func saved(live: [Int: Int]) -> [Int: Int] {
        live.merging(heldBack) { _, user in user }
    }

    /// The live mappings with the user's values back, emptying the record,
    /// for when the writes can be tried again.
    mutating func restore(into live: [Int: Int]) -> [Int: Int] {
        let restored = saved(live: live)
        heldBack = [:]
        return restored
    }
}

// MARK: - Hardware Safety Bounds

public enum AMDFanSafety {
    /// User-commanded manual duty floor. Raised from the
    /// old value of 3 (~1.2 %) to close the asymmetry with the curve-mode
    /// kCURVE_MIN_ACTIVE_PWM: a duty below the rotor's start threshold stalls
    /// the fan silently. This clamp applies ONLY to duty the user commands;
    /// see `guardOnlyPWM` for duty inherited from the hardware.
    public static let minimumManualPWM: UInt8 = 40
    /// Percentage representation of kCURVE_MIN_ACTIVE_PWM (40 / 255 * 100 ≈ 15.686%).
    /// Enforced by the kernel's evaluateFanCurves() to protect against silent rotor stall.
    public static let minimumCurvePWMPercent: Double = (Double(minimumManualPWM) / 255.0) * 100.0
    /// Temperature threshold at which emergency thermal guard activates.
    public static let thermalGuardTempC: Double = 85.0
    /// Emergency PWM floor (200 / 255 = ~78.4%) enforced at or above 85°C.
    public static let thermalGuardPWM: UInt8 = 200

    /// Clamps user manual PWM to the safe hardware floor (`minimumManualPWM`, ~16 %).
    public static func clampManualPWM(_ pwm: UInt8) -> UInt8 {
        max(minimumManualPWM, pwm)
    }

    /// Calculates effective manual PWM applying the thermal guard clamp at or above 85°C.
    /// Stateless: reverts to user's desired PWM when temperature drops below 85°C.
    public static func effectiveManualPWM(userPWM: UInt8, currentTemp: Double) -> UInt8 {
        let safeUserPWM = clampManualPWM(userPWM)
        if currentTemp >= thermalGuardTempC {
            return max(safeUserPWM, thermalGuardPWM)
        }
        return safeUserPWM
    }

    /// Emergency-guard-only variant, for PWM values inherited from the
    /// hardware rather than commanded by the user.
    ///
    /// `FanState.manualPWM` is seeded from `snap.throttle`, i.e. from whatever
    /// the Super I/O currently reports — typically a fixed duty configured in
    /// the BIOS. Applying `minimumManualPWM` to that would raise a fan that is
    /// demonstrably spinning fine at 4 % up to ~16 %, with no safety benefit:
    /// the stall risk is at rotor START, not at maintain.
    public static func guardOnlyPWM(userPWM: UInt8, currentTemp: Double) -> UInt8 {
        currentTemp >= thermalGuardTempC ? max(userPWM, thermalGuardPWM) : userPWM
    }

    /// Decodes selector 94 wire response (UInt64 per fan) together with tachometer reading:
    /// - Bits 15:8 = throttle/PWM value (0-255)
    /// - Bit 1     = tachometer validity (1 = hardware tach valid, 0 = implausible / torn / untrusted)
    /// - Bit 0     = autoFlag (1 = Auto/SmartGuardian, 0 = Manual/Override)
    ///
    /// Gated against kext >= 3.34.15 where bit 1 was introduced. Older kexts wrote bit 1 as 0,
    /// so un-gated decoding against older kexts would invalidate every fan.
    public static func decodeSelector94(raw: UInt64, rawRPM: UInt64, kextVersion: String) -> (throttle: UInt8, isAuto: Bool, rpmValid: Bool, rpm: UInt64) {
        let throttle = UInt8((raw >> 8) & 0xFF)
        let isAuto = (raw & 0x01) != 0
        let kextSupportsRpmValid = !kextVersion.isEmpty && kextVersion.compare("3.34.15", options: .numeric) != .orderedAscending
        let rpmValid: Bool
        if kextSupportsRpmValid {
            rpmValid = ((raw & 0x02) != 0) && (rawRPM <= 10_500)
        } else {
            rpmValid = rawRPM <= 10_500
        }
        let rpm = rpmValid ? rawRPM : 0
        return (throttle, isAuto, rpmValid, rpm)
    }

    /// Selector 94 bit 2 (kext 3.43.0): the chip says this fan channel is not
    /// wired on the board, neither its tachometer nor its PWM pin. Such a
    /// channel always reads 0 rpm and is left out of the fan list; the other
    /// fans keep their indices. Older kexts never set the bit, so every fan
    /// stays listed with them.
    public static func isHeaderWired(raw: UInt64) -> Bool {
        (raw & 0x04) == 0
    }

    /// Kernel fallback PWM applied when a curve source sensor is invalid or missing (~62.7% duty).
    /// Mirrors `kFAILSAFE_PWM` in `AMDRyzenCPUPowerManagement.hpp`.
    public static let failsafePWM: UInt8 = 160

    /// Pure mirror of kernel `isTempValid(float t)`.
    /// Valid Zen temperature window is (-20°C, 135°C). NaN and infinities fail.
    public static func isTempValid(_ celsius: Double) -> Bool {
        !celsius.isNaN && !celsius.isInfinite && (celsius > -20.0) && (celsius < 135.0)
    }

    /// Pure mirror of kernel exponential moving average (EMA) smoothing step (`alpha = 0.2`).
    /// If previous smoothed value is invalid, seeds immediately with current sample.
    /// If current sample is invalid, holds the previous valid smoothed value.
    public static func emaStep(previous: Double, sample: Double, alpha: Double = 0.2) -> Double {
        let prevValid = isTempValid(previous)
        let sampleValid = isTempValid(sample)
        if !prevValid && sampleValid {
            return sample
        }
        if prevValid && !sampleValid {
            return previous
        }
        guard prevValid && sampleValid else {
            return sample
        }
        return (alpha * sample) + ((1.0 - alpha) * previous)
    }

    /// Pure mirror of kernel thermal guard source arbitration between CPU and GPU temperatures.
    /// Evaluates the maximum valid temperature to drive the system-wide emergency thermal guard.
    public static func hottestSensor(cpuTemp: Double, gpuTemp: Double) -> Double {
        var guardTemp: Double = 0.0
        if isTempValid(cpuTemp) && cpuTemp > guardTemp {
            guardTemp = cpuTemp
        }
        if isTempValid(gpuTemp) && gpuTemp > guardTemp {
            guardTemp = gpuTemp
        }
        return guardTemp
    }

    /// How long one tachometer value has been read without a change.
    public struct TachometerRun: Equatable {
        public var value: UInt64
        public var since: TimeInterval
        public var last: TimeInterval
    }

    /// An unchanged non-zero value for this long marks the channel frozen.
    public static let tachometerFrozenAfter: TimeInterval = 90
    /// A longer silence between readings (polling paused, sleep) starts over.
    public static let tachometerRunGap: TimeInterval = 10

    /// Folds one reading into the fan's run of identical values.
    public static func advanceTachometerRun(_ run: TachometerRun?, rpm: UInt64,
                                            at time: TimeInterval) -> TachometerRun {
        guard let run, run.value == rpm, time >= run.last, time - run.last <= tachometerRunGap else {
            return TachometerRun(value: rpm, since: time, last: time)
        }
        return TachometerRun(value: rpm, since: run.since, last: time)
    }

    /// Whether a channel reads a frozen value: an unconnected header, or one
    /// reading electrical residue, repeats one plausible non-zero count
    /// forever, while a turning rotor drifts by a few RPM.
    ///
    /// Measured in time, not in readings: the kext re-reads the Super I/O on
    /// one call in four and answers the others from its cache, and other
    /// callers share that counter, so several polls in a row repeat one value
    /// by design. Counting readings marked healthy, steady fans as frozen.
    public static func isTachometerFrozen(_ run: TachometerRun) -> Bool {
        run.value > 0 && run.last - run.since >= tachometerFrozenAfter
    }
}
