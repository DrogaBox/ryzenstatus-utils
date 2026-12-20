import Foundation

// MARK: - Curve Optimizer (selectors 66, 110/111)

enum AMDCurveOptimizer {
    /// Safe offset range enforced by the kext ([-30, +30]).
    static let minOffset = -30
    static let maxOffset = 30

    /// Clamps an offset to the kext's safe [-30, +30] range.
    static func clamp(_ offset: Int) -> Int8 {
        Int8(min(maxOffset, max(minOffset, offset)))
    }

    /// True when the raw offsets array returned by selector 110 (fixed
    /// 64-entry buffer, `CPUInfo::MaxCpus`) is meaningful for `coreCount`.
    static func validOffsets(_ offsets: [Int8], coreCount: Int) -> Bool {
        !offsets.isEmpty && coreCount > 0 && offsets.count >= coreCount
    }
}

// MARK: - PBO Limits & Scalar (S4, selectors 36-42)

enum AMDPBOLimits {
    /// Hard envelope shared with the kext: 1000…500000 milli-units per axis
    /// (PPT in mW ⇒ 1…500 W; TDC/EDC in mA ⇒ 1…500 A). The lower bound also
    /// blocks "disable the limit" (0) writes.
    static let minLimit = 1000
    static let maxLimit = 500000

    /// PBO scalar range in %×100: 100 (1x) … 1000 (10x) — the Ryzen Master range.
    static let minScalarPercentX100 = 100
    static let maxScalarPercentX100 = 1000

    /// Clamps one limit axis to the shared 1…500000 milli-unit envelope.
    static func clampLimit(_ value: Int) -> Int {
        min(maxLimit, max(minLimit, value))
    }

    /// Clamps PPT/TDC/EDC as a triple (used by the settings UI stepper validation).
    static func clampTriple(ppt: Int, tdc: Int, edc: Int) -> (ppt: Int, tdc: Int, edc: Int) {
        (clampLimit(ppt), clampLimit(tdc), clampLimit(edc))
    }

    /// Clamps the scalar to 100…1000 (%×100).
    static func clampScalar(_ percentX100: Int) -> Int {
        min(maxScalarPercentX100, max(minScalarPercentX100, percentX100))
    }

    /// Formats a milli-unit value for the UI: ≥ 1000 renders in the base unit
    /// with at most one decimal ("142 W", "95.5 A"), smaller values stay in the
    /// milli unit ("800 mA"). `unitMilli`/`unitBase` are already-localized suffixes.
    static func formatLimit(_ milliValue: Int, unitMilli: String, unitBase: String) -> String {
        if milliValue >= 1000 {
            let whole = milliValue / 1000
            let tenths = (milliValue % 1000) / 100
            return tenths == 0 ? "\(whole) \(unitBase)" : "\(whole).\(tenths) \(unitBase)"
        }
        return "\(milliValue) \(unitMilli)"
    }

    /// Formats the scalar cache/capability values: %×100 → "2.0x" style.
    static func formatScalar(_ percentX100: Int) -> String {
        let whole = percentX100 / 100
        let tenths = (percentX100 % 100) / 10
        return "\(whole).\(tenths)x"
    }

    /// PM-table limits (W and A floats) → milli-units for the "active limits"
    /// row. nil unless all three are present, finite and inside the kext's
    /// own 1…500 envelope, so a half-decoded table never shows zeros.
    static func milliLimits(pptW: Float?, tdcA: Float?, edcA: Float?) -> (ppt: Int, tdc: Int, edc: Int)? {
        func milli(_ value: Float?) -> Int? {
            guard let value, value.isFinite else { return nil }
            let milli = Int((value * 1000).rounded())
            return (minLimit...maxLimit).contains(milli) ? milli : nil
        }
        guard let ppt = milli(pptW), let tdc = milli(tdcA), let edc = milli(edcA) else { return nil }
        return (ppt, tdc, edc)
    }

    /// Inverse of the UI display step: whole W (or A) → milli-units for the kext.
    static func milliFromBase(_ baseValue: Int) -> Int {
        baseValue * 1000
    }
}

// MARK: - SMU Boost Telemetry (S5, selector 43 — Vermeer read commands)

enum AMDSmuBoost {
    /// Vermeer RSMU read command IDs polled by the kext's command-gate timer
    /// (ryzen_smu `rsmu_commands.md`, same mailbox the kext already drives).
    static let getMaxFrequencyCmd: UInt32 = 0x6E
    static let getFastestCoreOfSocketCmd: UInt32 = 0x59

    /// Decode of the raw `GetFastestCoreOfSocket` (0x59) response word.
    ///
    /// The public record documents the response as the self-referential
    /// `Res0:(16 * BYTE2(Res0)) | (Res0 + 4 * BYTE1(Res0)) & 0xF` — an
    /// ambiguous expression, so this decode is kept in one tested place.
    /// Under the literal reading, the core index contributes 16·n to the
    /// word ⇒ n lives in the high nibble of byte 2 (`raw >> 20 & 0xF`),
    /// which exactly covers the 0…15 physical-core range of the silicon
    /// this feature is gated to (Vermeer, 1–16 cores).
    /// Returns nil for the "never read" placeholder (0) and for any word
    /// that does not fit the documented window — callers show the raw value
    /// instead of inventing a wrong core number.
    static func decodeFastestCore(_ raw: UInt32) -> Int? {
        guard raw != 0 else { return nil }
        let index = Int((raw >> 20) & 0xF)
        guard raw & 0x000F_0000 == 0, raw & 0xFF00_0000 == 0, index != 0 else { return nil }
        return index
    }
}

// MARK: - SMU Processor Parameters (S6, selector 44 — Vermeer read command)

enum AMDSmuParameters {
    /// Vermeer RSMU `GetProcessorParameters` command ID polled once by the
    /// kext's command-gate timer (ryzen_smu `rsmu_commands.md`; the doc
    /// carries an uncertainty marker, so the kext caches the raw word and
    /// every interpretation lives in this single unit-tested place).
    static let getProcessorParametersCmd: UInt32 = 0x6F

    /// cHTC default for the UI slider when nothing has been programmed this
    /// boot (°C) — AMD's stock thermal ceiling for Vermeer.
    static let defaultCHTCCelsius = 85

    /// Safety window enforced identically by the kext (selector 46) and the
    /// UI slider: below 40 °C the limit could engage before the package even
    /// warms up; Vermeer's Tjmax is 95 °C.
    static let minCHTCCelsius = 40
    static let maxCHTCCelsius = 95

    /// Clamps a cHTC target to the shared 40…95 °C window.
    static func clampCHTCCelsius(_ celsius: Int) -> Int {
        min(maxCHTCCelsius, max(minCHTCCelsius, celsius))
    }

    /// Bit 0 of the 0x6F bitfield: the fused overclocking fuse is blown —
    /// the silicon accepts SMU overclocking/limit commands.
    static func isOverclockable(_ raw: UInt32) -> Bool {
        raw & 0x1 != 0
    }

    /// Bit 1 of the 0x6F bitfield: fused PBO support.
    static func pboSupportFused(_ raw: UInt32) -> Bool {
        raw & 0x2 != 0
    }

    /// Bits above the two documented ones are reserved — surfaced as "unknown
    /// extra state" rather than silently dropped (honesty over guessing).
    static func hasReservedBits(_ raw: UInt32) -> Bool {
        raw & ~0x3 != 0
    }
}

// MARK: - SMU Readbacks (S7, selectors 47/48 — version + active scalar)

enum AMDSmuReadback {
    /// Global TestMessage-family SMU version command (0x02 — per ryzen_smu:
    /// "consistent with all platforms").
    static let getSmuVersionCmd: UInt32 = 0x02
    /// Vermeer RSMU `GetPBOScalar` command (0x6C).
    static let getPBOScalarCmd: UInt32 = 0x6C

    /// Decode of the SMU firmware version word from `GetSMUVersion` (0x02).
    ///
    /// The public record documents only `Res0: Version`; the reference
    /// libsmu renders the word byte-packed as dotted decimal — 24-bit
    /// `maj.min.rev`, or 32-bit `maj.min.rev.alt` when byte 3 ≠ 0. Returns
    /// nil for the "never read" placeholder (0) — callers show nothing
    /// rather than a bogus "0.0.0".
    static func formatSmuVersion(_ raw: UInt32) -> String? {
        guard raw != 0 else { return nil }
        if raw & 0xFF00_0000 != 0 {
            return "\((raw >> 24) & 0xFF).\((raw >> 16) & 0xFF).\((raw >> 8) & 0xFF).\(raw & 0xFF)"
        }
        return "\((raw >> 16) & 0xFF).\((raw >> 8) & 0xFF).\(raw & 0xFF)"
    }

    /// Decode of the SMU's active PBO scalar response word from
    /// `GetPBOScalar` (0x6C): an IEEE-754 float in the documented 1.0–10.0
    /// range (reference monitor_cpu.c renders `%.fx`). Returns nil for the
    /// "never read" placeholder (0) or any word outside the documented
    /// range — the kext's 0x58 write cache remains the authoritative UI
    /// value; this readback only reports what the SMU itself claims.
    static func formatActiveScalar(_ raw: UInt32) -> String? {
        guard raw != 0 else { return nil }
        let value = Float(bitPattern: raw)
        guard value >= 1.0, value <= 10.0, value.isFinite else { return nil }
        return String(format: "%.1fx", value)
    }
}

// MARK: - Mailbox Diagnostics (selector 58)

/// Decode + formatting for the kext's on-demand mailbox health report
/// (selector 58, kext 3.34.13+). The kext runs the same three probes as its
/// boot diagnostic — SMN aperture (Tctl), TestMessage round-trip (0x01:
/// documented Res0 = Arg0 + 1, so arg 0x42 returns 0x43) and GetSMUVersion
/// (0x02) — and hands back every raw
/// code; this type turns that into a human-readable verdict.
enum AMDSmuDiagnostics {
    /// Wire layout of the kext's 48-byte structure report (12 × UInt32,
    /// little-endian). Field order mirrors the C struct — pinned by the
    /// kernel-side static_assert and the app-side byte-count check.
    /// Mutable so tests can derive verdict-checking variants.
    struct Report: Equatable {
        var mailboxSupported: Bool
        var msgReg: UInt32
        var argReg: UInt32
        var rspReg: UInt32
        var curveOptimizerCmd: UInt32
        var smnTctlRaw: UInt32
        var testRspCode: Int32
        var testArg0: UInt32
        var testElapsedUs: UInt32
        var versionRspCode: Int32
        var versionRaw: UInt32
        var versionElapsedUs: UInt32
    }

    static let wireByteCount = 48

    /// Decode the kext's structure buffer. Returns nil for any size other
    /// than the pinned 48 bytes — a size mismatch means a kext/app mismatch
    /// and guessing would fabricate a verdict.
    static func decode(_ data: Data) -> Report? {
        guard data.count == wireByteCount else { return nil }
        func u32(_ offset: Int) -> UInt32 {
            var v: UInt32 = 0
            _ = withUnsafeMutableBytes(of: &v) { data.copyBytes(to: $0, from: offset..<offset + 4) }
            return v.littleEndian
        }
        return Report(
            mailboxSupported: u32(0) != 0,
            msgReg: u32(4),
            argReg: u32(8),
            rspReg: u32(12),
            curveOptimizerCmd: u32(16),
            smnTctlRaw: u32(20),
            testRspCode: Int32(bitPattern: u32(24)),
            testArg0: u32(28),
            testElapsedUs: u32(32),
            versionRspCode: Int32(bitPattern: u32(36)),
            versionRaw: u32(40),
            versionElapsedUs: u32(44)
        )
    }

    /// SMU response codes (kernel `SMUResponse`: the firmware's 0x01 and
    /// 0xFC-0xFF, the driver's 0x00 and 0xFB); negative app-side codes
    /// (e.g. -11 for an unsupported mailbox) ride the same fields.
    static func responseName(_ code: Int32) -> String {
        switch code {
        case 1: return "OK"
        case 0: return "TIMEOUT"
        case 0xFF: return "FAILED"
        case 0xFE: return "UNKNOWN_CMD"
        case 0xFD: return "REJECTED_PREREQ"
        case 0xFC: return "REJECTED_BUSY"
        case 0xFB: return "NOT_READY"
        case -11: return "UNSUPPORTED"
        default: return String(format: "0x%02X", UInt32(bitPattern: code))
        }
    }

    /// One rendered probe line for the diagnostics bundle.
    static func line(for report: Report) -> String {
        var lines: [String] = []
        lines.append(String(format: "mailbox: supported=%@ cmd=0x%08X arg=0x%08X rsp=0x%08X co=0x%02X",
                            report.mailboxSupported ? "1" : "0",
                            report.msgReg, report.argReg, report.rspReg,
                            report.curveOptimizerCmd))
        lines.append(String(format: "smn-aperture: TCTL(0x59800)=0x%08X%@",
                            report.smnTctlRaw,
                            report.smnTctlRaw == 0xFFFFFFFF ? " (BROKEN — PCI routing?)" : ""))
        lines.append(String(format: "test-message(0x01): rsp=%@ arg0=0x%X (%@) — %@",
                            responseName(report.testRspCode), report.testArg0,
                            formatUs(report.testElapsedUs),
                            (report.testRspCode == 1 && report.testArg0 == 0x43) ? "ROUND-TRIP OK" : "ROUND-TRIP MISMATCH"))
        lines.append(String(format: "smu-version(0x02): rsp=%@ raw=0x%08X (%@)%@",
                            responseName(report.versionRspCode), report.versionRaw,
                            formatUs(report.versionElapsedUs),
                            AMDSmuReadback.formatSmuVersion(report.versionRaw).map { " — SMU fw \($0)" } ?? ""))
        return lines.joined(separator: "\n")
    }

    /// Overall verdict: SMN aperture alive, the Arg0+1 round-trip came back
    /// exact, version read OK. Anything else is a degraded mailbox.
    static func decodeHealthy(_ report: Report) -> Bool {
        report.mailboxSupported
            && report.smnTctlRaw != 0 && report.smnTctlRaw != 0xFFFFFFFF
            && report.testRspCode == 1 && report.testArg0 == 0x43
            && report.versionRspCode == 1
    }

    private static func formatUs(_ us: UInt32) -> String {
        us >= 1000 ? String(format: "%.1f ms", Double(us) / 1000.0) : "\(us) us"
    }
}

// MARK: - OC Mode (S8, selectors 49/50 — Vermeer 0x5A/0x5B)

/// OC-mode cache-state codes reported by kext selector 49 ([2]) and the
/// semantic validation for selector 50 writes. The SMU has no read-back for
/// OC mode: `unknown` honestly means "this driver never touched it this
/// boot" — another tool may have flipped it before we loaded.
enum AMDOcMode {
    case unknown
    case enabled
    case disabled

    /// Decode the kext's cache code.
    static func from(code: UInt64) -> AMDOcMode {
        switch code {
        case 1: return .enabled
        case 2: return .disabled
        default: return .unknown
        }
    }

    /// Validate a selector-50 request before submission: enable and disable
    /// are both meaningful; anything else is rejected app-side.
    static func validate(enable: Bool, resetScalar: Bool) -> Bool {
        // A scalar reset only makes sense when disabling.
        !resetScalar || !enable
    }

    /// What one Activar/Desactivar press did, read back from the kext right
    /// after the write: the selector-49 cache code and, for a disable with
    /// the reset switch on, the selector-37 scalar cache.
    enum Outcome: Equatable {
        case enabled
        case disabled
        /// OC mode is off, but the 0x58 write back to 1.0x did not land:
        /// the kext only stores 100 in its scalar cache when the SMU took it.
        case disabledScalarNotReset
        /// The kext or the SMU refused the write.
        case refused(kern_return_t)
        /// The write reported success but the kext cache does not show the
        /// new state (or could not be read), so nothing can be claimed.
        case unconfirmed
    }

    static func outcome(enable: Bool, status: kern_return_t, codeAfter: UInt64?,
                        resetScalar: Bool, scalarAfterX100: Int?) -> Outcome {
        guard status == KERN_SUCCESS else { return .refused(status) }
        guard let codeAfter, from(code: codeAfter) == (enable ? .enabled : .disabled) else {
            return .unconfirmed
        }
        if enable { return .enabled }
        if resetScalar, let scalarAfterX100, scalarAfterX100 != AMDPBOLimits.minScalarPercentX100 {
            return .disabledScalarNotReset
        }
        return .disabled
    }
}

// MARK: - OC Heat Throttle (selector 49 [4..6], kext 3.45.0+)

/// The kext's OC heat throttle, as selector 49 reports it. While the package
/// stays over the cHTC limit (or 90 °C) the kext holds a fixed frequency and
/// lowers it by 200 MHz each time, leaving the voltage alone; it gives the
/// clocks back when the package cools down. `parse` returns nil both while
/// nothing is held and on kexts that send only the four slots of 1.28.0, so
/// the app shows nothing in either case.
struct AMDOcThermal: Equatable {
    /// Package temperature in °C when the throttle started (slot [5]).
    let startTempC: Int
    /// The highest fixed frequency the kext holds now, in MHz (slot [6]).
    let freqMHz: Int

    /// Parse the slots selector 49 returned. Fewer than seven slots are an
    /// older kext (nothing to show); [4] = 0 means no lowered frequency is
    /// held. Extra slots are ignored.
    static func parse(_ slots: [UInt64]) -> AMDOcThermal? {
        guard slots.count >= 7, slots[4] == 1 else { return nil }
        return AMDOcThermal(startTempC: Int(truncatingIfNeeded: slots[5]),
                            freqMHz: Int(truncatingIfNeeded: slots[6]))
    }
}

// MARK: - OC Frequency Override (selectors 51/52 — Vermeer 0x5C/0x5D)

/// Clamp and encoding helpers for the Vermeer SMU frequency overrides
/// (ryzen_smu rsmu_commands.md, ZenStates-Core SetFrequencyAllCore /
/// SetFrequencyCCD). 0x5C takes `freq & 0xFFFFF` in absolute MHz. Per-CCD
/// requests go to the kext as plain MHz; it writes 0x5D with each core's
/// mask ([31:28] CCD, [27:24] CCX, [23:20] core) for every core of the CCD.
enum AMDOcFreq {
    /// Doc-documented envelope: MIN 400, MAX 8000 MHz (absolute targets).
    static let minMHz = 400
    static let maxMHz = 8000
    /// Kernel `kOC_MAX_CCDS` mirror — Vermeer tops out well below this.
    static let maxCcds = 8

    /// Validate an absolute MHz target against the pinned envelope.
    static func isValidMHz(_ mhz: Int) -> Bool {
        mhz >= minMHz && mhz <= maxMHz
    }

    /// 0x5C argument for an all-core target. Nil outside 400…8000.
    static func allCoresArg(_ mhz: Int) -> UInt32? {
        guard isValidMHz(mhz) else { return nil }
        return UInt32(mhz) & 0xFFFFF
    }
}

// MARK: - SMU PM Table (selectors 56/57 — 0x05/0x06/0x08 plumbing)

/// Decode/format helpers for the SMU PM-table plumbing wave. The version
/// word from `GetPMTableVersion` (0x08) is BCD-style, e.g. 0x380904 renders
/// as "38.09.04" (the reference treats it as three byte fields; unknown
/// bytes stay honest in hex rather than guessed).
enum AMDSmuPMTable {
    /// BCD-ish rendering of the version word: three byte fields joined with
    /// dots. Refuses nothing — unknown words still render field-by-field,
    /// which is exactly what a bug report needs.
    static func formatVersion(_ raw: UInt32) -> String {
        String(format: "%02u.%02u.%02u",
               (raw >> 16) & 0xFF, (raw >> 8) & 0xFF, raw & 0xFF)
    }

    /// Known Matisse/Vermeer/Chagall and Raphael table versions — mirrors
    /// those entries of the kext's fail-closed size table (Ryzen-Master-
    /// sourced, reference smu.c). Used app-side only to display "unknown"
    /// when the kext reports 0.
    static func isKnownVersion(_ raw: UInt32) -> Bool {
        switch raw {
        case 0x2D0803, 0x2D0903, 0x380005, 0x380505, 0x380605,
             0x380705, 0x380804, 0x380805, 0x380904, 0x380905:
            return true
        case 0x540000, 0x540001, 0x540002, 0x540003, 0x540004, 0x540005,
             0x540100, 0x540101, 0x540102, 0x540103, 0x540104, 0x540105,
             0x540108, 0x540208:
            return true
        default:
            return false
        }
    }

    // MARK: — Decoded per-core telemetry from a captured snapshot

    /// One decoded core row of the 0x380805 Vermeer PM table. All raw SMU
    /// floats, byte-for-byte what the table holds (ryzen_monitor's mapping,
    /// pm_tables.c — validated on a 5900XT live capture).
    struct CoreRow: Equatable {
        /// Table slot index 0…15 (Vermeer topology order, not OS core number).
        let slot: Int
        /// CORE_POWER — watts.
        let powerW: Float
        /// CORE_VOLTAGE — raw SMU per-core voltage word (SVI2-ish; the
        /// display voltage ryzen_monitor derives from telemetry differs).
        let voltageRaw: Float
        /// CORE_TEMP — °C.
        let tempC: Float
        /// CORE_FREQEFF × 1000 — effective clock in MHz (the value AMD
        /// reports as the real average, vs CORE_FREQ the requested one).
        let freqMHz: Float
        /// CORE_C0 — % of time in C0 (0…100).
        let c0Percent: Float
        /// CORE_CC1 — % of time in CC1.
        let cc1Percent: Float
        /// CORE_CC6 — % of time in CC6 (package core-column entry).
        let cc6Percent: Float

        /// AMD/Ryzen Master sleeping threshold: a core that spent < 6% of
        /// the sample window in C0 is considered parked. Only its effective
        /// clock is meaningless then; temperature, power and voltage stay
        /// valid and are shown, as ryzen_monitor does.
        var isSleeping: Bool { c0Percent < 6.0 }

        /// A disabled (fused-off) slot decodes as all-zero on real silicon.
        var isPresent: Bool {
            powerW != 0 || tempC != 0 || freqMHz != 0 || c0Percent != 0
        }
    }

    /// Package-level fields decoded from the table head. A nil field is one
    /// the version's layout does not map: the public element maps disagree
    /// on it or never documented it for that version. Callers show nil as
    /// unavailable, never as a number. The four Zen 3 layouts map every
    /// field except the two SVI3 rails, which only the Raphael maps carry.
    struct Summary: Equatable {
        let pptLimitW: Float?
        let pptValueW: Float?
        let tdcLimitA: Float?
        let tdcValueA: Float?
        let edcLimitA: Float?
        let edcValueA: Float?
        let thmLimitC: Float?
        /// THM_VALUE — the package temperature the SMU regulates against
        /// THM_LIMIT, °C. This is the package reading to show.
        let thmValueC: Float?
        /// VID_VALUE — core VRM voltage in V (limit is element 10).
        let coreVoltageV: Float?
        let coreVoltageLimitV: Float?
        /// CPU_TELEMETRY_VOLTAGE — SVI2 telemetry V.
        let cpuTelemetryV: Float?
        /// SOCKET_POWER — package socket power in W.
        let socketPowerW: Float?
        /// FCLK/UCLK/MEMCLK in MHz.
        let fclkMHz: Float?
        let uclkMHz: Float?
        let memclkMHz: Float?
        /// PEAK_TEMP — marked unverified in the reference map. On live 5900XT
        /// captures it reads above every sensor and falls as load rises
        /// (65 °C idle, 62.5 °C light load), so it is not a current
        /// temperature; it is shown only as a raw diagnostic.
        let peakTempC: Float?
        /// PC6 — package C6 residency % (0 = unsupported/never sleeps).
        let pc6Percent: Float?
        /// VDDCR_SOC — SoC rail voltage in V (SVI3 rail on Raphael).
        let socVoltageV: Float?
        /// CLDO_VDDP — DDR PHY LDO voltage in V.
        let cldoVddpV: Float?
    }

    /// One decoded L3 (GameCache) cache row. Fields mirror the L3 block of
    /// `pm_tables.c`: 16 elements per cache, field arrays of `l3Count`
    /// consecutive elements — element(field j, cache i) = base + j·l3Count + i.
    /// Tested in ryzen_monitor (0x380805/0x380804) and against two live
    /// 5900XT captures; 0x380904/0x380905 inherit their head's guess caveat.
    struct L3Row: Equatable {
        /// Cache index within the package (0 for single-CCD parts, 0…1 for
        /// Vermeer dual-CCD).
        let id: Int
        /// L3_TEMP — °C.
        let tempC: Float
        /// L3_FREQ_EFF × 1000 — effective GameCache clock in MHz (the table
        /// stores GHz like the core clocks; live capture reads ~4.4).
        let freqEffMHz: Float
        /// L3_LOGIC_POWER — logic power in W.
        let logicPowerW: Float
        /// L3_VDDM_POWER — VDDM power in W.
        let vddmPowerW: Float
        /// L3_EDC_LIMIT — EDC ceiling for the cache in A.
        let edcLimitA: Float
    }

    /// Decoded snapshot for one capture. `cores` has one slot per core the
    /// version's layout defines: 16 for 0x380805 (Vermeer dual-CCD), 8 for
    /// 0x380904/0x380905 (single-CCD parts like the 5600X), none for the
    /// Raphael layouts (the public per-core maps disagree there). Disabled
    /// slots carry `isPresent == false`. `l3` follows the version's cache
    /// count (2 for the 16-core layouts, 1 for the 8-core ones, none for
    /// Raphael).
    struct Decoded: Equatable {
        let summary: Summary
        let cores: [CoreRow]
        let l3: [L3Row]

        /// True when the decode carries what the package-and-cores views are
        /// built around: socket power, the PPT limit and per-core rows. The
        /// Zen 3 layouts do; the Raphael ones do not yet, so those views keep
        /// their kernel-side fallback instead of showing empty rows.
        var coversPackageAndCores: Bool {
            summary.socketPowerW != nil && summary.pptLimitW != nil && !cores.isEmpty
        }
    }

    /// Freshness gate for promoting SMU-native values over the kext's
    /// computed estimates: the kext's 1 Hz timer must have published the
    /// snapshot within the promotion window (older ⇒ the timer stopped and
    /// SMU values are stale — callers fall back to the estimate path).
    static func isFresh(ageMs: UInt64, limitMs: UInt64 = 6_000) -> Bool {
        ageMs <= limitMs
    }

    /// Package-head element map — identical across the Vermeer/Zen3 layout
    /// family (verified element-by-element between `pm_table_0x380805`,
    /// `pm_table_0x380904` and `pm_table_0x380905` in hattedsquirrel
    /// ryzen_monitor pm_tables.c). 4-byte float stride.
    private enum PmHead {
        static let pptLimit = 0
        static let pptValue = 1
        static let tdcLimit = 2
        static let tdcValue = 3
        static let thmLimit = 4
        static let thmValue = 5
        static let edcLimit = 8
        static let edcValue = 9
        static let vidLimit = 10
        static let vidValue = 11
        static let socketPower = 29
        static let fclk = 48
        static let uclk = 50
        static let memclk = 51
        static let peakTemp = 140
    }

    /// Element index of each package field for one version, nil where the
    /// layout leaves the field unmapped (decodes to nil, shown unavailable).
    private struct HeadMap {
        var pptLimit: Int?
        var pptValue: Int?
        var tdcLimit: Int?
        var tdcValue: Int?
        var edcLimit: Int?
        var edcValue: Int?
        var thmLimit: Int?
        var thmValue: Int?
        var vidLimit: Int?
        var vidValue: Int?
        var cpuTelemetryVoltage: Int?
        var socketPower: Int?
        var fclk: Int?
        var uclk: Int?
        var memclk: Int?
        var peakTemp: Int?
        var pc6: Int?
        var socVoltage: Int?
        var cldoVddp: Int?

        /// The shared Zen 3 head plus the two per-version positions:
        /// CPU_TELEMETRY_VOLTAGE (0x380805/0x380905: 40; 0x380804/0x380904:
        /// 41) and PC6 (155 / 152).
        static func zen3(cpuTelemetryVoltage: Int, pc6: Int) -> HeadMap {
            HeadMap(pptLimit: PmHead.pptLimit, pptValue: PmHead.pptValue,
                    tdcLimit: PmHead.tdcLimit, tdcValue: PmHead.tdcValue,
                    edcLimit: PmHead.edcLimit, edcValue: PmHead.edcValue,
                    thmLimit: PmHead.thmLimit, thmValue: PmHead.thmValue,
                    vidLimit: PmHead.vidLimit, vidValue: PmHead.vidValue,
                    cpuTelemetryVoltage: cpuTelemetryVoltage,
                    socketPower: PmHead.socketPower,
                    fclk: PmHead.fclk, uclk: PmHead.uclk, memclk: PmHead.memclk,
                    peakTemp: PmHead.peakTemp, pc6: pc6)
        }

        /// Raphael (Zen 4 desktop, family 19h model 61h) system block, the
        /// part every public map places at the same elements for the whole
        /// 0x5400xx/0x5401xx family: FCLK 0x118, UCLK 0x128, MCLK 0x138,
        /// VDDCR_SOC 0x0D0, CLDO_VDDP 0x430 (ZenStates-Core PowerTable.cs
        /// and nwinfo ryzen_smu.c for every version; LibreHardwareMonitor
        /// RyzenSMU.cs and TuxTimings pm_table.c agree for 0x540004).
        /// `shift` is 1 for 0x540208 (Dragon Range), whose system block
        /// sits one element later in the same two sources.
        static func raphaelSystem(shift: Int = 0) -> HeadMap {
            HeadMap(fclk: 70 + shift, uclk: 74 + shift, memclk: 78 + shift,
                    socVoltage: 52 + shift, cldoVddp: 268 + shift)
        }

        /// 0x540004 (7950X/7900X/7950X3D): the system block plus the head
        /// fields the sources agree on for this version.
        /// - PPT limit 0x000 (RyzenAdj and nwinfo, every version).
        /// - TDC limit 0x020, Tctl limit/value 0x028/0x02C (RyzenAdj for the
        ///   same family; LibreHardwareMonitor reads Tctl from 0x02C here).
        /// - EDC 0x0C4: LibreHardwareMonitor's EDC reading, a core-rail
        ///   current inside ZenStates' SVI3 block — a live value, so it
        ///   decodes as `edcValueA`; the EDC limit is unmapped.
        /// Left unmapped because the maps disagree: PPT value (0x004 vs
        /// 0x00C), TDC value (0x024 vs 0x0C0), core voltage (0x048, 0x0BC
        /// or 0x43C), socket/SoC power (0x0D8/0x0DC are SoC-rail fields of
        /// the SVI3 block in ZenStates, power in one hwmon driver, and
        /// LibreHardwareMonitor puts power at 0x054/0x068), and every
        /// per-core array (frequency at 0x554 or 0x594, which collides with
        /// the per-core power block).
        static let raphael540004: HeadMap = {
            var map = raphaelSystem()
            map.pptLimit = 0
            map.tdcLimit = 8
            map.thmLimit = 10
            map.thmValue = 11
            map.edcValue = 49
            return map
        }()
    }

    /// Per-core block bases for one version (element of slot 0; each block
    /// is `maxCores` consecutive elements).
    private struct CoreBlock {
        let maxCores: Int
        let power: Int
        let voltage: Int
        let temp: Int
        let freqEff: Int
        let c0: Int
        let cc1: Int
        let cc6: Int
    }

    /// One version's layout: head map, per-core block and L3 block.
    private struct Layout {
        /// Smallest snapshot the layout may read. Zen 3: min_size from
        /// pm_tables.c (highest accessed element + 1) × 4, equal to the kext
        /// size-table entry. Raphael: the version's full table size (same in
        /// the kext, ryzen_smu and ZenStates-Core), so a short capture is
        /// refused rather than read.
        let minBytes: Int
        let head: HeadMap
        /// Nil when the version has no agreed per-core map.
        let cores: CoreBlock?
        /// First element of the L3 (GameCache) block, or nil when a version
        /// has no L3 map documented. On Zen 3 the block is the tail of every
        /// layout: pm_tables.c sets each table's `min_size = (highest L3
        /// element + 1) × 4`, so the minimum-size gate bounds-checks it.
        var l3Base: Int? = nil
        /// Caches in the L3 block (1 = single-CCD parts, 2 = Vermeer).
        var l3Count: Int = 0
    }

    /// Supported layouts. Status of each map, per pm_tables.c:
    /// - 0x380805: tested there on a 5900X and hardware-validated against
    ///   two live 5900XT captures (Tests/Fixtures/PMTable).
    /// - 0x380905: marked "pure guess" there, derived from 0x380805/0x380904
    ///   for the 5600X; synthetic tests exercise the mapping, silicon
    ///   confirmation still pending a real capture.
    /// - 0x380904: loosely tested there on a 5600X (older head: telemetry
    ///   voltage at 41, PC6 at 152, core blocks from 169).
    /// - 0x380804: tested there on a 5900X across several AGESA versions
    ///   (older head like 0x380904; 16-core blocks from 169).
    /// 0x380705 has NO public authoritative element map (verified: neither
    /// hattedsquirrel pm_tables.c nor leogx9r monitor_cpu.c defines it),
    /// so it stays fail-closed — the kext may capture it, the app must not
    /// guess telemetry offsets.
    /// Raphael: only the fields the public maps agree on (see `HeadMap`).
    /// No Raphael map is checked against a live capture yet; synthetic tests
    /// pin the element positions.
    private static let layouts: [UInt32: Layout] = {
        var table: [UInt32: Layout] = [
            0x380805: Layout(minBytes: 572 * 4,
                             head: .zen3(cpuTelemetryVoltage: 40, pc6: 155),
                             cores: CoreBlock(maxCores: 16, power: 172, voltage: 188, temp: 204,
                                              freqEff: 268, c0: 284, cc1: 300, cc6: 316),
                             l3Base: 540, l3Count: 2),
            0x380905: Layout(minBytes: 372 * 4,
                             head: .zen3(cpuTelemetryVoltage: 40, pc6: 155),
                             cores: CoreBlock(maxCores: 8, power: 172, voltage: 180, temp: 188,
                                              freqEff: 220, c0: 228, cc1: 236, cc6: 244),
                             l3Base: 356, l3Count: 1),
            0x380904: Layout(minBytes: 361 * 4,
                             head: .zen3(cpuTelemetryVoltage: 41, pc6: 152),
                             cores: CoreBlock(maxCores: 8, power: 169, voltage: 177, temp: 185,
                                              freqEff: 217, c0: 225, cc1: 233, cc6: 241),
                             l3Base: 345, l3Count: 1),
            0x380804: Layout(minBytes: 553 * 4,
                             head: .zen3(cpuTelemetryVoltage: 41, pc6: 152),
                             cores: CoreBlock(maxCores: 16, power: 169, voltage: 185, temp: 201,
                                              freqEff: 249, c0: 265, cc1: 281, cc6: 297),
                             l3Base: 521, l3Count: 2),
            0x540004: Layout(minBytes: 0x8BC, head: HeadMap.raphael540004, cores: nil),
            0x540208: Layout(minBytes: 0x8D0, head: .raphaelSystem(shift: 1), cores: nil),
        ]
        // The rest of the Raphael family: system block only. Sizes from the
        // kext's size table (= ryzen_smu smu.c and ZenStates-Core).
        let raphaelSizes: [UInt32: Int] = [
            0x540000: 0x828, 0x540001: 0x82C, 0x540002: 0x87C, 0x540003: 0x89C,
            0x540005: 0x8C8,
            0x540100: 0x618, 0x540101: 0x61C, 0x540102: 0x66C, 0x540103: 0x68C,
            0x540104: 0x6A8, 0x540105: 0x6B4, 0x540108: 0x6BC,
        ]
        for (version, size) in raphaelSizes {
            table[version] = Layout(minBytes: size, head: .raphaelSystem(), cores: nil)
        }
        return table
    }()

    /// True when `version` has a layout here (decodes at least in part).
    static func hasLayout(_ version: UInt32) -> Bool {
        layouts[version] != nil
    }

    /// Decode a captured snapshot for one table version. Fail-closed:
    /// returns nil for any version without a layout in `layouts` (e.g.
    /// 0x380705 — the kext can capture it but the app cannot yet decode it)
    /// or snapshots shorter than the layout's documented minimum. Fields the
    /// layout leaves unmapped decode as nil.
    static func decode(version: UInt32, data: Data) -> Decoded? {
        guard let l = layouts[version], data.count >= l.minBytes else { return nil }

        func f(_ element: Int) -> Float {
            Float(bitPattern: data.withUnsafeBytes { raw in
                raw.loadUnaligned(fromByteOffset: element * 4, as: UInt32.self)
            })
        }
        func mapped(_ element: Int?) -> Float? {
            element.map(f)
        }

        let h = l.head
        let summary = Summary(
            pptLimitW: mapped(h.pptLimit),
            pptValueW: mapped(h.pptValue),
            tdcLimitA: mapped(h.tdcLimit),
            tdcValueA: mapped(h.tdcValue),
            edcLimitA: mapped(h.edcLimit),
            edcValueA: mapped(h.edcValue),
            thmLimitC: mapped(h.thmLimit),
            thmValueC: mapped(h.thmValue),
            coreVoltageV: mapped(h.vidValue),
            coreVoltageLimitV: mapped(h.vidLimit),
            cpuTelemetryV: mapped(h.cpuTelemetryVoltage),
            socketPowerW: mapped(h.socketPower),
            fclkMHz: mapped(h.fclk),
            uclkMHz: mapped(h.uclk),
            memclkMHz: mapped(h.memclk),
            peakTempC: mapped(h.peakTemp),
            pc6Percent: mapped(h.pc6),
            socVoltageV: mapped(h.socVoltage),
            cldoVddpV: mapped(h.cldoVddp)
        )

        var cores = [CoreRow]()
        if let c = l.cores {
            cores.reserveCapacity(c.maxCores)
            for slot in 0..<c.maxCores {
                cores.append(CoreRow(
                    slot: slot,
                    powerW: f(c.power + slot),
                    voltageRaw: f(c.voltage + slot),
                    tempC: f(c.temp + slot),
                    freqMHz: f(c.freqEff + slot) * 1000,
                    c0Percent: f(c.c0 + slot),
                    cc1Percent: f(c.cc1 + slot),
                    cc6Percent: f(c.cc6 + slot)
                ))
            }
        }

        // L3 (GameCache) block. Element(field j, cache i) =
        // base + j·l3Count + i (field arrays are l3Count consecutive
        // elements). Display fields only — FIT/CKS_FDD/CCA/… stay raw.
        var l3 = [L3Row]()
        if let base = l.l3Base {
            l3.reserveCapacity(l.l3Count)
            for cache in 0..<l.l3Count {
                l3.append(L3Row(
                    id: cache,
                    tempC: f(base + 2 * l.l3Count + cache),
                    freqEffMHz: f(base + 6 * l.l3Count + cache) * 1000,
                    logicPowerW: f(base + cache),
                    vddmPowerW: f(base + 1 * l.l3Count + cache),
                    edcLimitA: f(base + 11 * l.l3Count + cache)
                ))
            }
        }
        return Decoded(summary: summary, cores: cores, l3: l3)
    }

    /// One ASCII line of the decoded package fields for the hardware-
    /// validation report and the diagnostics bundle, so a tester can check
    /// each value against BIOS/Ryzen Master. Unmapped fields are listed by
    /// name instead of printed as numbers.
    static func reportLine(_ d: Decoded) -> String {
        let s = d.summary
        func n(_ v: Float?, _ format: String) -> String? { v.map { String(format: format, $0) } }
        let fields: [(String, String?)] = [
            ("ppt", n(s.pptValueW, "%.1f W")), ("ppt-limit", n(s.pptLimitW, "%.1f W")),
            ("tdc", n(s.tdcValueA, "%.1f A")), ("tdc-limit", n(s.tdcLimitA, "%.1f A")),
            ("edc", n(s.edcValueA, "%.1f A")), ("edc-limit", n(s.edcLimitA, "%.1f A")),
            ("thm", n(s.thmValueC, "%.1f C")), ("thm-limit", n(s.thmLimitC, "%.1f C")),
            ("core-v", n(s.coreVoltageV, "%.3f V")), ("telemetry-v", n(s.cpuTelemetryV, "%.3f V")),
            ("socket", n(s.socketPowerW, "%.1f W")),
            ("fclk", n(s.fclkMHz, "%.0f MHz")), ("uclk", n(s.uclkMHz, "%.0f MHz")),
            ("memclk", n(s.memclkMHz, "%.0f MHz")),
            ("soc-v", n(s.socVoltageV, "%.3f V")), ("vddp", n(s.cldoVddpV, "%.3f V")),
        ]
        var line = fields.compactMap { name, value in value.map { "\(name)=\($0)" } }
            .joined(separator: " ")
        let present = d.cores.filter(\.isPresent).count
        line += d.cores.isEmpty ? "" : " cores=\(present)/\(d.cores.count)"
        var unmapped = fields.filter { $0.1 == nil }.map(\.0)
        if d.cores.isEmpty { unmapped.append("cores") }
        if !unmapped.isEmpty { line += " unmapped=" + unmapped.joined(separator: ",") }
        return line
    }
}
