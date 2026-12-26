//
//  ProcessorModel.swift
//  AMD Power Gadget
//
//  Created by trulyspinach, modified by Droga (2026) on 3/3/20.
//

import Cocoa
import Darwin
import Metal
import IOKit.kext
import os


actor ProcessorModel {
    static let shared = ProcessorModel()

    /// Posted (on the watchdog's thread) when the kext connection is open
    /// again after the kext was reloaded or a dead handle was replaced.
    /// Closing a connection hands the fans back to the BIOS, so anything that
    /// programmed the kext through it has to program it again.
    static let kextReconnectedNotification = Notification.Name("KextReconnected")
    static let kextUnloadedNotification = Notification.Name("KextUnloaded")


    // `iokitLock` removed. It was declared for exactly this purpose
    // but never locked anywhere in the codebase (only two stale comments
    // referenced it). Serialization now lives in ConnectBox.withHandle.
    // Locked connection box. The raw IOKit handle is guarded by its
    // own NSLock — every kext call path is nonisolated, so actor isolation can
    // never cover this handle.
    final class ConnectBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _handle: io_connect_t = 0
        /// Consecutive suspect failures (`KextTransportHealth`) on a non-zero handle.
        private var _consecutiveFailures: Int = 0

        var handle: io_connect_t {
            lock.lock(); defer { lock.unlock() }; return _handle
        }

        /// Runs `body` with the handle while holding the lock, so the
        /// handle cannot be closed underneath an in-flight IOConnectCallMethod.
        /// This also makes the kext channel serial, matching what the kext's
        /// command gate already assumes.
        func withHandle<T>(_ body: (io_connect_t) -> T) -> T {
            lock.lock(); defer { lock.unlock() }
            return body(_handle)
        }

        /// Atomic swap: closes the previous handle if any, installs the new one.
        /// The close happens under the lock so it cannot race an in-flight call.
        func install(_ new: io_connect_t) {
            lock.lock()
            let old = _handle
            _handle = new
            _consecutiveFailures = 0
            if old != 0 { IOServiceClose(old) }  // defensive; normally 0 here
            lock.unlock()
        }
        /// Atomic close-and-zero; returns whether a handle was open.
        @discardableResult
        func closeIfOpen() -> Bool {
            lock.lock()
            let was = _handle != 0
            let old = _handle
            _handle = 0
            _consecutiveFailures = 0
            if old != 0 { IOServiceClose(old) }
            lock.unlock()
            return was
        }

        // MARK: - Handle health tracking
        // Called from inside withHandle (lock already held) — must NOT re-lock.
        // NSLock is not reentrant; re-locking here would deadlock instantly.
        fileprivate func noteSuccess() { _consecutiveFailures = 0 }
        fileprivate func noteFailure() {
            if _consecutiveFailures < Int.max { _consecutiveFailures += 1 }
        }
        /// True when the handle may be alive-but-dead: non-zero yet failing
        /// every call. The watchdog confirms it with a probe before reopening.
        var isLikelyStale: Bool {
            lock.lock(); defer { lock.unlock() }
            return _handle != 0 && _consecutiveFailures >= 5
        }
    }
    nonisolated let connectBox = ConnectBox()
    /// Locked Task box for the watchdog. Writers: init (main thread),
    /// closeDriver (main thread, after watchdog start is long past) — but the
    /// compiler cannot prove it, so the lock documents and enforces the contract.
    final class WatchdogBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _task: Task<Void, Never>?
        var task: Task<Void, Never>? {
            lock.lock(); defer { lock.unlock() }; return _task
        }
        func set(_ t: Task<Void, Never>?) {
            lock.lock(); _task = t; lock.unlock()
        }
    }
    nonisolated let watchdogBox = WatchdogBox()

    // Thread-safe connection check to avoid data races with watchdog/closeDriver
    nonisolated var isConnected: Bool {
        connectBox.handle != 0
    }

    nonisolated func safeIOConnectCallMethod(
        _ selector: UInt32,
        _ scalarInput: UnsafePointer<UInt64>!,
        _ scalarInputCount: UInt32,
        _ structureInput: UnsafeRawPointer!,
        _ structureInputSize: Int,
        _ scalarOutput: UnsafeMutablePointer<UInt64>!,
        _ scalarOutputCount: UnsafeMutablePointer<UInt32>!,
        _ structureOutput: UnsafeMutableRawPointer!,
        _ structureOutputSize: UnsafeMutablePointer<Int>!
    ) -> kern_return_t {
        // The call happens *while holding the handle lock*, fixing
        // two defects at once.
        //
        //  1. Use-after-close. The handle used to be copied out under the lock
        //     and then used outside it, so a concurrent watchdog
        //     reconnect/teardown could close the port mid-flight. Mach port
        //     names are recycled within a task, so the in-flight selector could
        //     in principle land on an unrelated user client.
        //
        //  2. No serialization. There was no IOKit queue anywhere; the
        //     MainActor, SystemMonitor's utility queue, the 5 s watchdog,
        //     AutoEppService, C6ResidencyService and two detached fan readers
        //     all called in concurrently, with shared out-params unprotected.
        //
        // SMU mailbox writes are refused while another driver owns a client
        // of the AMD host bridge: its lock is not ours, so two mailbox
        // commands can overlap. Reads, fan and Super I/O calls are untouched.
        if AMDSmuCoexistence.blocksWrites(for: selector) {
            return kIOReturnNotPermitted
        }
        return connectBox.withHandle { handle in
            if handle == 0 { return kIOReturnNoDevice }
            let kr = IOConnectCallMethod(handle, selector, scalarInput, scalarInputCount, structureInput, structureInputSize, scalarOutput, scalarOutputCount, structureOutput, structureOutputSize)
            // Count suspect failures so a stale-but-non-zero handle can be
            // recovered by the watchdog, which probes before it reopens. A
            // call on an open handle runs against a matched service; the
            // watchdog's unload branch handles the service going away.
            if kr == KERN_SUCCESS {
                connectBox.noteSuccess()
            } else if KextTransportHealth.isSuspectFailure(kr, serviceMatches: true) {
                connectBox.noteFailure()
            }
            return kr
        }
    }


    class TerminationState: @unchecked Sendable {
        private let lock = NSLock()
        private var _isTerminating = false
        var isTerminating: Bool {
            get {
                lock.lock()
                defer { lock.unlock() }
                return _isTerminating
            }
            set {
                lock.lock()
                _isTerminating = newValue
                lock.unlock()
            }
        }
    }
    nonisolated let terminationState = TerminationState()
    nonisolated var isTerminating: Bool { terminationState.isTerminating }

    /// Locked snapshot box for the About-panel identity fields
    /// (kext version + baseboard strings). Replaces 4 `nonisolated(unsafe)`
    /// vars: the actor writes at connect/reconnect and SwiftUI reads
    /// synchronously from the main thread — same class-wrapper pattern as
    /// `PowerCache`/`TerminationState`.
    final class IdentityCache: @unchecked Sendable {
        private let lock = NSLock()
        private var _kextVersion = ""
        private var _boardValid = false
        private var _boardName = "Unknown"
        private var _boardVendor = "Unknown"

        var kextVersion: String {
            lock.lock(); defer { lock.unlock() }; return _kextVersion
        }
        var boardValid: Bool {
            lock.lock(); defer { lock.unlock() }; return _boardValid
        }
        var boardName: String {
            lock.lock(); defer { lock.unlock() }; return _boardName
        }
        var boardVendor: String {
            lock.lock(); defer { lock.unlock() }; return _boardVendor
        }

        func set(version: String) {
            lock.lock(); _kextVersion = version; lock.unlock()
            AmdKextVersionCheck.loadedVersion = version
        }
        func setBaseboard(valid: Bool, vendor: String, name: String) {
            lock.lock()
            _boardValid = valid
            _boardVendor = vendor
            _boardName = name
            lock.unlock()
        }
        func reset() {
            lock.lock()
            _kextVersion = ""
            _boardValid = false
            _boardName = "Unknown"
            _boardVendor = "Unknown"
            lock.unlock()
            AmdKextVersionCheck.loadedVersion = ""
        }
    }
    nonisolated let identityCache = IdentityCache()

    /// Queries the kernel for the true marketing bundle version of AMDRyzenCPUPowerManagement.
    /// Kext selector 8 historically returns MODULE_VERSION (internal module ABI = "6"),
    /// whereas KextManager retrieves the true CFBundleVersion / CFBundleShortVersionString ("3.35.1").
    static func queryLoadedKextVersion() -> String? {
        let bundleIDs = ["wtf.spinach.AMDRyzenCPUPowerManagement"] as CFArray
        guard let dict = KextManagerCopyLoadedKextInfo(bundleIDs, nil)?.takeRetainedValue() as? [String: [String: Any]],
              let kextInfo = dict["wtf.spinach.AMDRyzenCPUPowerManagement"],
              let version = (kextInfo["CFBundleShortVersionString"] as? String) ?? (kextInfo["CFBundleVersion"] as? String),
              !version.isEmpty else {
            return nil
        }
        return version
    }

    private var cachedMetric : [Float] = []
    private var numberOfCores : Int = 0
    private var lastMLoad : Double = 0

    private var PStateDef : [UInt64] = []
    private var PStateCur : Int = 0
    private var instructionDelta : [UInt64] = []
    private var loadIndex : [Float] = []
    private var previousCpuLoadInfo : [processor_cpu_load_info] = []
    private var PStateDefClock : [Float] = []
    private var validPStateLength : Int = 0
    private var emulatedPState : Int = 0
    private var isEmulatingPStates : Bool = false
    private var emulatedPStateDefClock : [Float] = []

    // Performance optimization: cache for expensive kernel calls
    private var cachedGPUStats: (temp: Float, power: Float, util: Float, vram: Float, fan: Float, freq: Float, lastUpdate: Date) = (0, 0, 0, 0, 0, 0, .distantPast)
    // gpuStatsCacheInterval removed — IOAcceleratorCache owns the 500ms refresh cadence.

    // Thread-safe power cache: readable nonisolated from any queue (SystemMonitor, MenuBarRenderer)
    // Uses same class-wrapper pattern as TerminationState to avoid actor isolation issues.
    final class PowerCache: @unchecked Sendable {
        private let lock = NSLock()
        private var _cpuWatts: Double = 0
        private var _gpuWatts: Double = 0
        private var _gpuEntryID: UInt64?
        private var _cpuTemp: Double = 0

        var cpuWatts: Double {
            lock.lock(); defer { lock.unlock() }; return _cpuWatts
        }
        /// The registry entry id of the card `gpuWatts` belongs to, when known.
        var gpuEntryID: UInt64? {
            lock.lock(); defer { lock.unlock() }; return _gpuEntryID
        }
        var gpuWatts: Double {
            lock.lock(); defer { lock.unlock() }; return _gpuWatts
        }
        var cpuTemp: Double {
            lock.lock(); defer { lock.unlock() }; return _cpuTemp
        }
        func setCPU(_ w: Double) {
            lock.lock()
            _cpuWatts = max(0, w)
            lock.unlock()
        }
        func setGPU(_ w: Double, entryID: UInt64? = nil) {
            lock.lock()
            _gpuWatts = max(0, w)
            _gpuEntryID = entryID
            lock.unlock()
        }
        func setCPUTemp(_ t: Double) {
            lock.lock()
            _cpuTemp = max(0, t)
            lock.unlock()
        }
        func reset() {
            lock.lock()
            _cpuWatts = 0
            _gpuWatts = 0
            _gpuEntryID = nil
            _cpuTemp = 0
            lock.unlock()
        }
    }
    nonisolated let powerCache = PowerCache()

    /// Thread-safe SMU PM-table decode + freshness, maintained by
    /// `loadMetric()` on the telemetry tick (the same cadence that feeds
    /// `powerCache`). Single owner of the fetch+decode — the AMD settings
    /// model and the dashboard are consumers. `@unchecked Sendable` matches
    /// the established `PowerCache` pattern for cross-queue reads.
    final class PMTableBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _decoded: AMDSmuPMTable.Decoded?
        /// When the kext captured `_decoded`, on the uptime clock (0 = none).
        /// The age is worked out when a value is read, so a decode nobody
        /// refreshed goes stale instead of keeping the age it was read with.
        private var _capturedAtUptime: TimeInterval = 0
        var decoded: AMDSmuPMTable.Decoded? {
            lock.lock(); defer { lock.unlock() }; return _decoded
        }
        var capturedAtUptime: TimeInterval {
            lock.lock(); defer { lock.unlock() }; return _capturedAtUptime
        }
        func update(_ decoded: AMDSmuPMTable.Decoded?, capturedAtUptime: TimeInterval) {
            lock.lock()
            _decoded = decoded
            _capturedAtUptime = capturedAtUptime
            lock.unlock()
        }
        /// Snapshot age at `now` in ms; nil while nothing was captured.
        func ageMs(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> UInt64? {
            let captured = capturedAtUptime
            guard captured > 0 else { return nil }
            return UInt64(max(0, (now - captured) * 1000))
        }
        private var isFresh: Bool {
            guard let age = ageMs() else { return false }
            return AMDSmuPMTable.isFresh(ageMs: age)
        }
        /// Cached SMU-native socket power (SOCKET_POWER), valid only while
        /// the snapshot is fresh (kext timer alive). 0 when absent/stale or
        /// unmapped in the table's layout.
        var freshSocketPowerW: Double {
            guard let d = decoded, isFresh else { return 0 }
            return d.summary.socketPowerW.map { max(0, Double($0)) } ?? 0
        }
        /// Cached per-slot SMU effective clocks in MHz (index = table slot,
        /// value 0 for disabled slots). Empty when absent/stale.
        var freshCoreClocksMHz: [Int: Double] {
            guard let d = decoded, isFresh else { return [:] }
            var out: [Int: Double] = [:]
            for row in d.cores where row.isPresent { out[row.slot] = Double(row.freqMHz) }
            return out
        }
    }
    nonisolated let pmTableBox = PMTableBox()

    /// Latest CPU package power in Watts. Thread-safe, no await needed.
    /// Prefers the SMU-native SOCKET_POWER while the kext's 1 Hz
    /// snapshot is fresh; falls back to the kext-computed selector-100
    /// Estimate otherwise. Both sources read only timer caches.
    nonisolated var lastCPUPowerWatts: Double {
        let smu = pmTableBox.freshSocketPowerW
        return smu > 0 ? smu : powerCache.cpuWatts
    }
    /// Latest GPU total power in Watts. Thread-safe, no await needed.
    nonisolated var lastGPUPowerWatts: Double { powerCache.gpuWatts }
    /// The card that power belongs to, by registry entry id. Nil when unknown.
    nonisolated var lastGPUEntryID: UInt64? { powerCache.gpuEntryID }
    /// Latest CPU package temperature in °C. Thread-safe, no await needed.
    nonisolated var lastCPUTemperature: Double {
        let cached = powerCache.cpuTemp
        if cached > 0 { return cached }
        if let packet = getTelemetry(), packet.packageTempC > 0 && packet.packageTempC <= 125.0 {
            let t = Double(packet.packageTempC)
            powerCache.setCPUTemp(t)
            return t
        }
        let metricTemp = getCoreMetricTemperature()
        if metricTemp > 0 { return metricTemp }
        return 0
    }

    nonisolated func getCoreMetricTemperature() -> Double {
        if isTerminating || Task.isCancelled || !isConnected { return 0 }
        var scalerOut: UInt64 = 0
        var outputCount: UInt32 = 1
        let maxStrLength = 67 // MaxCpu + 3
        var outputStr: [Float] = [Float](repeating: 0, count: maxStrLength)
        var outputStrCount: Int = 4 * maxStrLength
        let res = safeIOConnectCallMethod(AMDKextSelector.coreMetric.id, nil, 0, nil, 0,
                                          &scalerOut, &outputCount,
                                          &outputStr, &outputStrCount)
        if res == KERN_SUCCESS && outputStr.count > 1 {
            let temp = Double(outputStr[1])
            if temp > 0 && temp <= 125.0 {
                powerCache.setCPUTemp(temp)
                return temp
            }
        }
        return 0
    }

    // Thread-safe GPU cache for kext readings (selectors 27-30)
    // Provides nonisolated access to GPU temperature and power from the kext.
    final class GPUCache: @unchecked Sendable {
        private let lock = NSLock()
        private var _count: Int = 0
        private var _temperatures: [Double] = []
        private var _powers: [Double] = []
        private var _capabilities: [UInt8] = []
        private var _entryIDs: [UInt64] = []

        var count: Int {
            lock.lock(); defer { lock.unlock() }; return _count
        }
        var temperatures: [Double] {
            lock.lock(); defer { lock.unlock() }; return _temperatures
        }
        var powers: [Double] {
            lock.lock(); defer { lock.unlock() }; return _powers
        }
        /// The kext's GPUs, one snapshot each, in its order.
        var devices: [GPUDeviceSnapshot] {
            lock.lock(); defer { lock.unlock() }
            return (0..<_count).map { i in
                let power = i < _powers.count ? _powers[i] : 0
                // Capabilities bitmap (selector 30), bit 0 = supportsPower.
                // Falls back to the power > 0 heuristic when the loaded
                // kext does not report capabilities (older kext without
                // selector 30 returns an empty array).
                let supportsPower = i < _capabilities.count ? (_capabilities[i] & 0x01) != 0 : power > 0
                return GPUDeviceSnapshot(id: i, temperature: i < _temperatures.count ? _temperatures[i] : 0,
                                         power: power, supportsPower: supportsPower,
                                         registryEntryID: i < _entryIDs.count ? _entryIDs[i] : nil)
            }
        }
        func update(count: Int, temperatures: [Double], powers: [Double], capabilities: [UInt8] = [],
                    entryIDs: [UInt64] = []) {
            lock.lock()
            _count = count
            _temperatures = temperatures
            _powers = powers
            _capabilities = capabilities
            _entryIDs = entryIDs
            lock.unlock()
        }
    }
    nonisolated let gpuCache = GPUCache()

    /// Latest GPU temperature from kext (selectors 27-28). 0 if unavailable.
    nonisolated var lastKextGPUTemperature: Double {
        let temps = gpuCache.temperatures
        return temps.first ?? 0
    }
    /// Latest GPU power from kext (selectors 27-29). 0 if unavailable.
    nonisolated var lastKextGPUPower: Double {
        let powers = gpuCache.powers
        return powers.first ?? 0
    }
    /// Number of GPUs detected by kext (selector 27).
    nonisolated var lastKextGPUCount: Int { gpuCache.count }

    private var cpuListedAsSupported : Bool = false

    var systemConfig : [String : String] = [:]
    var cpuidBasic : [UInt64] = []
    private var lastLoadIndexTime: TimeInterval = 0

    var cpuFamily: Int {
        return cpuidBasic.count > 0 ? Int(cpuidBasic[0]) : 0
    }

    /// CPU model from the kext's CPUID report (selector 7, dataOut[1]).
    /// Combined with `cpuFamily` this classifies the Zen generation.
    var cpuModel: Int {
        return cpuidBasic.count > 1 ? Int(cpuidBasic[1]) : 0
    }

    /// Physical core count from the kext's CPUID report (selector 7,
    /// dataOut[2]) — the bound used by the kext's Curve Optimizer (selector 111).
    var physicalCoreCount: Int {
        return cpuidBasic.count > 2 ? Int(cpuidBasic[2]) : 0
    }

    // CPU profile: architecture name and capability flags from the kext.
    // Populated by loadCPUProfile().
    struct CPUProfile {
        var archName: String = ""           // e.g. "Zen 3 Vermeer"
        var pmDispatchAllowed: Bool = false // Full PM dispatch (Zen 1/2)
        var legacyPstateAllowed: Bool = false
        var supportsCPPC: Bool = false
        /// The kext programs MSR CPPC_REQ with the EPP it is sent (flag bit 3,
        /// kext 3.39.0+). Older kexts leave the bit clear.
        var eppApplied: Bool = false

        var modeDescription: String {
            pmDispatchAllowed ? "Full PM Dispatch" : "Telemetry-only"
        }

        var availableFeatures: [String] {
            var features: [String] = []
            if pmDispatchAllowed { features.append("PM Dispatch") }
            if legacyPstateAllowed { features.append("Legacy P-States") }
            if supportsCPPC { features.append("CPPC") }
            if features.isEmpty { features.append("Telemetry only") }
            return features
        }
    }

    private(set) var cpuProfile = CPUProfile()

    /// The capability flags of selector 26: bit 0 PM dispatch, bit 1 legacy
    /// P-states, bit 2 CPPC, bit 3 EPP applied.
    nonisolated static func decodeProfileFlags(_ flags: UInt64, archName: String = "") -> CPUProfile {
        CPUProfile(
            archName: archName,
            pmDispatchAllowed: (flags & (1 << 0)) != 0,
            legacyPstateAllowed: (flags & (1 << 1)) != 0,
            supportsCPPC: (flags & (1 << 2)) != 0,
            eppApplied: (flags & (1 << 3)) != 0
        )
    }

    private func loadCPUProfile() {
        guard isConnected else { return }
        let nameSize = 16
        let flagsSize = MemoryLayout<UInt64>.size
        let totalSize = nameSize + flagsSize

        var output = [UInt8](repeating: 0, count: totalSize)
        var outputSize = totalSize

        let res: kern_return_t = safeIOConnectCallMethod( AMDKextSelector.cpuPowerProfile.id, nil, 0, nil, 0,
                                                      nil, nil,
                                                      &output, &outputSize)
        guard res == KERN_SUCCESS, outputSize >= nameSize else {
            return
        }

        // Read architecture name (null-terminated within first 16 bytes)
        let nameBytes = output[0..<nameSize]
        let name = nameBytes.withUnsafeBufferPointer { buf -> String in
            if let nullIdx = buf.firstIndex(of: 0) {
                return String(decoding: buf[..<nullIdx], as: UTF8.self)
            }
            return String(decoding: buf, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        }

        // Read flags
        var flags: UInt64 = 0
        if outputSize >= totalSize {
            withUnsafeMutableBytes(of: &flags) { flagsBuf in
                let src = output[nameSize..<nameSize + MemoryLayout<UInt64>.size]
                src.withUnsafeBytes { srcBuf in
                    flagsBuf.copyMemory(from: srcBuf)
                }
            }
        }

        cpuProfile = Self.decodeProfileFlags(flags, archName: name)
        Self.eppWritesTakeEffect = cpuProfile.eppApplied
    }

    var isLegacyPStateSupported: Bool {
        // Use kext profile when available, fallback to family heuristic
        if !cpuProfile.archName.isEmpty {
            return cpuProfile.legacyPstateAllowed
        }
        return cpuFamily > 0 && cpuFamily <= 0x17
    }

    init() {
        let serviceObject = IOServiceGetMatchingService(kIOMainPortDefault,
                                                        IOServiceMatching("AMDRyzenCPUPowerManagement"))
        let conn: io_connect_t
        if serviceObject == 0 {
            conn = 0
        } else {
            var c: io_connect_t = 0
            let status = IOServiceOpen(serviceObject, mach_task_self_, 0, &c)
            IOObjectRelease(serviceObject)
            if status != KERN_SUCCESS {
                conn = 0
                NSLog("ProcessorModel: IOServiceOpen failed status=0x%08x (service was present)", status)
            } else {
                conn = c
            }
        }
        connectBox.install(conn)

        // Deferred actor-isolated initialization: the IOKit connection is established
        // synchronously, but all further setup (version check, CPUID, board info,
        // metrics, P-state defs) happens asynchronously via finishInit().
        // This avoids Swift 6 warnings about calling actor-isolated methods from
        // a nonisolated init() context.
        Task { await self._finishInit() }

        self.watchdogBox.set(Task.detached(priority: .background) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard let self = self else { break }
                let serviceObject = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AMDRyzenCPUPowerManagement"))
                if serviceObject == 0 {
                    let wasConnected = self.connectBox.closeIfOpen()
                    if wasConnected {
                        self.terminationState.isTerminating = true
                        // Awaited here, in the loop, so the clear cannot land
                        // after a reload's _finishInit below.
                        await self.forgetUnloadedKext()
                        NSLog("ProcessorModel: AMDRyzenCPUPowerManagement was unloaded!")
                        NotificationCenter.default.post(name: ProcessorModel.kextUnloadedNotification, object: nil)
                    }
                } else {
                    IOObjectRelease(serviceObject)
                    // The service is present but
                    // we hold no connection — the kext was (re)loaded after an
                    // unload, or we launched while the service was momentarily
                    // unmatchable. Reopen and refresh actor state instead of
                    // staying degraded until the app restarts.
                    // Recover an "alive but dead" handle. The old
                    // gate was `if !isConnected`, i.e. handle == 0. When the
                    // user client died across sleep while the service still
                    // matched, the handle stayed non-zero, isConnected stayed
                    // true, attemptReconnect() was never reached, and every
                    // selector failed forever with no recovery path.
                    // The count also includes the kext's ordinary "no device"
                    // answers (a board without a Super I/O), so a call that
                    // a live connection always answers decides; its success
                    // resets the count. A failed reopen leaves the handle at
                    // 0, which the branch below retries on every tick.
                    if self.connectBox.isLikelyStale, !self.probeConnection() {
                        NSLog("ProcessorModel: handle appears stale (5+ suspect failures, probe failed); forcing reopen")
                        self.connectBox.closeIfOpen()
                        if self.attemptReconnect() {
                            NSLog("ProcessorModel: stale-handle reconnect succeeded")
                            // Same Super I/O start as a launch, for the fan
                            // readers the notice wakes up.
                            _ = self.kernelGetUInt64(count: 2, selector: AMDKextSelector.fanInit)
                            NotificationCenter.default.post(name: ProcessorModel.kextReconnectedNotification, object: nil)
                        }
                    }
                    if !self.isConnected, self.attemptReconnect() {
                        // The unload path set isTerminating; clear it or every
                        // kernelGet* guard will keep returning empty arrays.
                        self.terminationState.isTerminating = false
                        NSLog("ProcessorModel: AMDRyzenCPUPowerManagement reconnected after reload")
                        // After the init: it starts the Super I/O fan
                        // reader the listeners need.
                        await self._finishInit()
                        NotificationCenter.default.post(name: ProcessorModel.kextReconnectedNotification, object: nil)
                    }
                }
            }
        })
    }

    private(set) var isKextAvailable: Bool = false

    /// Forgets everything read from a kext that went away, so no view keeps
    /// showing its last values; `_finishInit()` reads them again on reload.
    private func forgetUnloadedKext() async {
        isKextAvailable = false
        cachedMetric = []
        numberOfCores = 0
        cpuProfile = CPUProfile()
        powerCache.reset()
        pmTableBox.update(nil, capturedAtUptime: 0)
        gpuCache.update(count: 0, temperatures: [], powers: [])
        identityCache.reset()
        favoriteThreadsCache.set([])
        // No kext, no EPP: writes are refused until a reload reads the flag
        // again. Awaited, so it cannot land after the reload's `true`.
        Self.eppWritesTakeEffect = false
        await MainActor.run { AutoEppService.shared.kextChanged(loaded: false) }
    }

    /// One call a live connection always answers: selector 8 (the version
    /// string) fails only on a bad buffer, which this one is not.
    nonisolated private func probeConnection() -> Bool {
        var scalarOut: UInt64 = 0
        var scalarOutCount: UInt32 = 0
        var output = [CChar](repeating: 0, count: 64)
        var outputSize = output.count
        return safeIOConnectCallMethod(AMDKextSelector.kextVersion.id, nil, 0, nil, 0,
                                       &scalarOut, &scalarOutCount,
                                       &output, &outputSize) == KERN_SUCCESS
    }

    /// Re-opens a user-client connection to a (re)loaded
    /// AMDRyzenCPUPowerManagement service. Called only from the detached
    /// watchdog task; connection state transitions stay under ConnectBox's lock.
    nonisolated private func attemptReconnect() -> Bool {
        let serviceObject = IOServiceGetMatchingService(kIOMainPortDefault,
                                                        IOServiceMatching("AMDRyzenCPUPowerManagement"))
        guard serviceObject != 0 else { return false }
        defer { IOObjectRelease(serviceObject) }
        var c: io_connect_t = 0
        let status = IOServiceOpen(serviceObject, mach_task_self_, 0, &c)
        guard status == KERN_SUCCESS else {
            NSLog("ProcessorModel: reconnect IOServiceOpen failed status=0x%08x", status)
            return false
        }
        connectBox.install(c)
        return true
    }

    private func _finishInit() async {
        if !isConnected {
            NSLog("ProcessorModel: AMDRyzenCPUPowerManagement.kext is not loaded. Running in degraded mode.")
            isKextAvailable = false
            return
        }
        isKextAvailable = true

        // Badge favorite cores once at connect (scores are
        // static per silicon). Re-run after a kext reconnect via _finishInit.
        let threads = Int(ProcessorModel.sysctlInt64(key: "hw.logicalcpu"))
        refreshFavoriteThreads(logicalThreadCount: threads)

        var scalerOut: UInt64 = 0
        var outputCount: UInt32 = 0

        // 64 bytes comfortably covers any semver plus pre-release
        // and build metadata. The kext requires
        // maxLen >= sizeof(xStringify(MODULE_VERSION)) including the NUL, so a
        // 16-byte buffer made any 16+ character version string fail the call.
        let maxStrLength = 64
        var outputStr: [CChar] = [CChar](repeating: 0, count: maxStrLength)
        var outputStrCount: Int = maxStrLength
        let versionResult = safeIOConnectCallMethod( AMDKextSelector.kextVersion.id, nil, 0, nil, 0,
                                                 &scalerOut, &outputCount,
                                                 &outputStr, &outputStrCount)
        // The version string is diagnostic metadata, NOT a
        // capability gate. This used to `return`, skipping loadCPUID(),
        // loadMetric() and loadPStateDef() entirely while isKextAvailable had
        // already been set to true — so the UI reported a healthy kext and
        // displayed zeroes everywhere with no actionable error.
        //
        // Note the two hazards this branch must avoid:
        //   1. outputStrCount == 0 would make the range 0...(-1) and CRASH.
        //   2. An empty version makes the compatibility check below conclude
        //      "outdated kext" and call alertAndQuit(), terminating the app.
        // Both are handled by tracking whether the version is known.
        var versionKnown = false
        if let bundleVersion = Self.queryLoadedKextVersion() {
            identityCache.set(version: bundleVersion)
            versionKnown = true
        } else if versionResult == KERN_SUCCESS, outputStrCount > 0 {
            let upper = min(outputStrCount - 1, outputStr.count - 1)
            if upper >= 0 {
                identityCache.set(version: String(cString: Array(outputStr[0...upper])))
                versionKnown = true
            }
        }
        if !versionKnown {
            NSLog("ProcessorModel: kext version unreadable, kr=0x%08x — continuing init", versionResult)
            identityCache.set(version: "")
        }

        let compatVers = ["1.0.0"]

        let kextVersion = identityCache.kextVersion
        var isCompatible = compatVers.contains(kextVersion)
        if !isCompatible {
            if kextVersion.compare("1.0.0", options: .numeric) != .orderedAscending {
                isCompatible = true
            }
        }

        // Only refuse to run when the version is KNOWN to be
        // incompatible. An unreadable version string must not terminate the
        // app — telemetry does not depend on it, and quitting on a cosmetic
        // read failure is a far worse outcome than running unversioned.
        if !isCompatible && versionKnown {
            let fmt = NSLocalizedString("Your AMD Power Management kext version (%@) is outdated and no longer API compatible. Please use version 1.0.0 or newer and start this application again.", comment: "")
            alertAndQuit(message: String(format: fmt, kextVersion))
            return
        }

        loadCPUID()
        loadCPUProfile()
        loadBaseBoardInfo()
        loadMetric()
        loadSystemConfig()
        loadPStateDef()
        loadPStateDefClock()

        // Initialize SuperIO for fan reading (selector 90)
        _ = kernelGetUInt64(count: 2, selector: AMDKextSelector.fanInit)

        // Every load and reload tells Auto EPP: it starts (launch may have
        // tried before the kext answered), or, while it is off, the user's
        // manual EPP goes back on, since a freshly loaded kext holds none.
        await AmdPresetController.shared.refreshPresetClass()
        await AmdPresetController.shared.reapplySaved()
        await MainActor.run {
            AutoEppService.shared.kextChanged(loaded: true)
            AdaptivePowerService.shared.start()
        }
        // A freshly loaded kext idles in CC1: put the saved CC6 choice back.
        await AmdPowerControlsModel.shared.reapplyC6Idle()

        if numberOfCores < 1 {
            await MainActor.run {
                let alert = NSAlert()
                alert.messageText = NSLocalizedString("Error reading CPU data.", comment: "")
                alert.informativeText = NSLocalizedString("This application can not be launched due to AMD Power Management kext reporting incorrect data.", comment: "")
                alert.alertStyle = .critical
                alert.addButton(withTitle: NSLocalizedString("Quit", comment: ""))
                NSApp.activate(ignoringOtherApps: true)
                alert.runModal()
                NSApplication.shared.terminate(nil)
            }
        }
    }

    nonisolated func closeDriver() {
        // Cancel watchdog task to prevent background poll leak on teardown
        watchdogBox.task?.cancel()
        watchdogBox.set(nil)
        terminationState.isTerminating = true
        connectBox.closeIfOpen()
    }

    func alertAndQuit(message : String){
        Task { @MainActor in
            let alert = NSAlert()
            alert.messageText = NSLocalizedString("No AMD Power Management Kext Found!", comment: "")
            alert.informativeText = message
            alert.alertStyle = .critical
            alert.addButton(withTitle: NSLocalizedString("Quit", comment: ""))
            alert.addButton(withTitle: NSLocalizedString("Quit and Download", comment: ""))
            NSApp.activate(ignoringOtherApps: true)
            let res = alert.runModal()

            if res == .alertSecondButtonReturn {
                if let url = URL(string: "https://github.com/DrogaBox/SMCAMDProcessor-personal") {
                    NSWorkspace.shared.open(url)
                }
            }

            NSApplication.shared.terminate(nil)
        }
    }

    func alertDontQuit(message : String){
        Task { @MainActor in
            let alert = NSAlert()
            alert.messageText = NSLocalizedString("Kext Update Available", comment: "")
            alert.informativeText = message
            alert.alertStyle = .warning
            alert.addButton(withTitle: NSLocalizedString("Later", comment: ""))
            alert.addButton(withTitle: NSLocalizedString("Download", comment: ""))
            NSApp.activate(ignoringOtherApps: true)
            let res = alert.runModal()

            if res == .alertSecondButtonReturn {
                if let url = URL(string: "https://github.com/DrogaBox/SMCAMDProcessor-personal") {
                    NSWorkspace.shared.open(url)
                }
            }
        }
    }

    // MARK: - Kernel IOKit Calls

    nonisolated private func logKernelError(_ status: kern_return_t) {
        // The kext already logs every selector it does not implement.
        if status != KERN_SUCCESS && status != kIOReturnUnsupported {
            NSLog("ProcessorModel: selector failed with %@", String(cString: mach_error_string(status)))
        }
    }

    nonisolated func kernelGetFloats(count: Int, selector: UInt32) -> [Float] {
        if isTerminating || Task.isCancelled { return [] }
        var scalarOut: UInt64 = 0
        var scalarOutCount: UInt32 = 1
        var output = [Float](repeating: 0, count: count)
        var outputSize = MemoryLayout<Float>.size * count

        let status = safeIOConnectCallMethod( selector, nil, 0, nil, 0,
                                         &scalarOut, &scalarOutCount,
                                         &output, &outputSize)
        guard status == KERN_SUCCESS else {
            logKernelError(status)
            return []
        }

        let valid = min(count, outputSize / MemoryLayout<Float>.size)
        return Array(output.prefix(valid))
    }

    nonisolated func kernelGetUInt64(count: Int, selector: UInt32) -> [UInt64] {
        if isTerminating || Task.isCancelled { return [] }
        var scalarOut: UInt64 = 0
        var scalarOutCount: UInt32 = 1
        var output = [UInt64](repeating: 0, count: count)
        var outputSize = MemoryLayout<UInt64>.size * count

        let status = safeIOConnectCallMethod( selector, nil, 0, nil, 0,
                                         &scalarOut, &scalarOutCount,
                                         &output, &outputSize)
        guard status == KERN_SUCCESS else {
            logKernelError(status)
            return []
        }

        let valid = min(count, outputSize / MemoryLayout<UInt64>.size)
        return Array(output.prefix(valid))
    }

    nonisolated func kernelGetUInt16s(count: Int, selector: UInt32) -> [UInt16] {
        if isTerminating || Task.isCancelled { return [] }
        var scalarOut: UInt64 = 0
        var scalarOutCount: UInt32 = 1
        var output = [UInt16](repeating: 0, count: count)
        var outputSize = MemoryLayout<UInt16>.size * count

        let status = safeIOConnectCallMethod( selector, nil, 0, nil, 0,
                                         &scalarOut, &scalarOutCount,
                                         &output, &outputSize)
        guard status == KERN_SUCCESS else {
            logKernelError(status)
            return []
        }

        let valid = min(count, outputSize / MemoryLayout<UInt16>.size)
        return Array(output.prefix(valid))
    }

    /// IOKit `kIOReturnNotPrivileged` (0xe00002c1) — write selectors require root or `-amdpnopchk`.
    static let kIOReturnNotPrivilegedCode: kern_return_t = kern_return_t(bitPattern: 0xe00002c1)

    nonisolated func kernelSetStruct(selector: UInt32, data: Data) -> kern_return_t {
        if isTerminating || Task.isCancelled { return kIOReturnNotReady }
        return data.withUnsafeBytes { rawBuffer -> kern_return_t in
            guard let baseAddress = rawBuffer.baseAddress else { return kIOReturnBadArgument }
            return safeIOConnectCallMethod( selector, nil, 0, baseAddress, data.count, nil, nil, nil, nil)
        }
    }

    @discardableResult
    nonisolated func kernelSetStructSuccess(selector: UInt32, data: Data) -> Bool {
        kernelSetStruct(selector: selector, data: data) == KERN_SUCCESS
    }

    nonisolated func kernelGetString(selector : UInt32, args : [UInt64]) -> String {
        if isTerminating || Task.isCancelled { return "" }
        var argcpy = args
        var outbuffersize = 16
        var outputStr: [CChar] = [CChar](repeating: 0, count: outbuffersize)

        var res = safeIOConnectCallMethod( selector, &argcpy, UInt32(args.count), nil, 0,
                                      nil, nil,
                                      &outputStr, &outbuffersize)

        if res == MIG_ARRAY_TOO_LARGE{
            outputStr = [CChar](repeating: 0, count: outbuffersize)
            res = safeIOConnectCallMethod( selector, &argcpy, UInt32(args.count), nil, 0,
                                      nil, nil,
                                      &outputStr, &outbuffersize)
        }
        if res != KERN_SUCCESS || outbuffersize <= 0 {
            if res != KERN_SUCCESS { logKernelError(res) }
            return ""
        }

        var validBytes = Array(outputStr.prefix(outbuffersize))
        if validBytes.isEmpty || validBytes.last != 0 {
            validBytes.append(0)
        }
        return String(cString: validBytes)
    }

    /// Returns the raw IOKit status (KERN_SUCCESS / kIOReturnNotPrivileged / …).
    @discardableResult
    nonisolated func kernelSetUInt64Status(selector: UInt32, args: [UInt64]) -> kern_return_t {
        if isTerminating || Task.isCancelled { return kIOReturnNotReady }
        var argcpy = args
        return safeIOConnectCallMethod( selector, &argcpy, UInt32(args.count), nil, 0,
                                   nil, nil, nil, nil)
    }

    nonisolated func kernelSetUInt64(selector: UInt32, args: [UInt64]) -> Bool {
        kernelSetUInt64Status(selector: selector, args: args) == KERN_SUCCESS
    }

    /// Human-readable message for failed kernel write calls (localized).
    /// Other failures go through `AmdWriteStatus`: never the raw IOKit text
    /// ("(iokit/common) not ready"), which said nothing a user can act on.
    nonisolated static func privilegeHint(for status: kern_return_t) -> String? {
        if status == kIOReturnNotPrivilegedCode {
            return NSLocalizedString(
                "This action requires administrator privileges. Run RyzenStatus as root, or add the boot argument -amdpnopchk for debugging. Note: GPU temperature injection for fan curves also requires privilege.",
                comment: "Shown when a privileged kext write is denied"
            )
        }
        if status != KERN_SUCCESS {
            return AmdWriteStatus.localized(status)
        }
        return nil
    }

    private func loadMetric(){
        var scalerOut: UInt64 = 0
        var outputCount: UInt32 = 1

        let maxStrLength = 67 //MaxCpu + 3
        var outputStr: [Float] = [Float](repeating: 0, count: maxStrLength)
        var outputStrCount: Int = 4/*sizeof(float)*/ * maxStrLength
        let res = safeIOConnectCallMethod( AMDKextSelector.coreMetric.id, nil, 0, nil, 0,
                                      &scalerOut, &outputCount,
                                      &outputStr, &outputStrCount)

        if res != KERN_SUCCESS {
            logKernelError(res)
            // A failed read clears what it owns, so a stale value lasts at
            // most one tick instead of staying on screen.
            cachedMetric = []
            powerCache.setCPU(0)
            powerCache.setCPUTemp(0)
            return
        }

        numberOfCores = Int(scalerOut)
        let endIdx = min(numberOfCores + 2, outputStr.count - 1)
        cachedMetric = outputStr.count > 0 && endIdx >= 0 ? Array(outputStr[0...endIdx]) : []
        if outputStr.count > 2 { PStateCur = Int(outputStr[2]) }

        // metric[0] = CPU Package Power (W) — update the thread-safe cache
        if outputStr.count > 0 {
            powerCache.setCPU(Double(outputStr[0]))
        }
        // metric[1] = CPU Package Temperature (°C) — update the thread-safe cache
        if outputStr.count > 1 {
            let temp = Double(outputStr[1])
            // An impossible reading clears it, as a failed one does.
            powerCache.setCPUTemp(temp > 0 && temp <= 125.0 ? temp : 0)
        }

        // Single-owner SMU PM-table refresh on the telemetry tick. The
        // Kext's 1 Hz timer maintains the snapshot (no SMU traffic
        // here); we only read the kext's caches and decode app-side.
        refreshPMTableBox()

        lastMLoad = ProcessInfo.processInfo.systemUptime
    }

    /// Refresh the PM-table box from the kext's timer caches: one selector
    /// 56 call, then the chunks. The decode is a few hundred float loads.
    /// A failed chunk read keeps the last good decode with its own capture
    /// time, so a transient IPC failure ages into "stale" (freshness-gated)
    /// rather than clearing the promoted values outright.
    nonisolated private func refreshPMTableBox() {
        let now = ProcessInfo.processInfo.systemUptime
        guard let info = getPMTableInfo(), info.snapshotValid else {
            pmTableBox.update(nil, capturedAtUptime: 0)
            return
        }
        let capturedAt = max(0.001, now - Double(info.snapshotAgeMs) / 1000)
        guard let data = getPMTableSnapshot(info: info) else { return }
        pmTableBox.update(AMDSmuPMTable.decode(version: info.versionRaw, data: data),
                          capturedAtUptime: capturedAt)
    }

    private func loadLoadIndex() {
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastLoadIndexTime < 0.5 && !loadIndex.isEmpty {
            return
        }
        lastLoadIndexTime = now

        var numCPUs: mach_msg_type_number_t = 0
        var infoArray: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0

        // mach_host_self() returns a send right the caller owns; release it or
        // each call leaks a mach port (this runs on every sampling tick).
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let kr = host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &numCPUs, &infoArray, &infoCount)
        guard kr == KERN_SUCCESS, let info = infoArray else {
            return
        }

        let count = Int(numCPUs)
        var newLoads = [Float](repeating: 0.0, count: count)

        let cpuLoadData = info.withMemoryRebound(to: processor_cpu_load_info.self, capacity: count) { $0 }

        defer {
            let size = vm_size_t(infoCount) * vm_size_t(MemoryLayout<integer_t>.size)
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), size)
        }

        if previousCpuLoadInfo.count == count {
            for i in 0..<count {
                let prev = previousCpuLoadInfo[i]
                let curr = cpuLoadData[i]

                let userDiff   = max(0.0, Double(curr.cpu_ticks.0 &- prev.cpu_ticks.0))
                let systemDiff = max(0.0, Double(curr.cpu_ticks.1 &- prev.cpu_ticks.1))
                let idleDiff   = max(0.0, Double(curr.cpu_ticks.2 &- prev.cpu_ticks.2))
                let niceDiff   = max(0.0, Double(curr.cpu_ticks.3 &- prev.cpu_ticks.3))

                let total = userDiff + systemDiff + idleDiff + niceDiff
                if total > 0 {
                    newLoads[i] = Float(userDiff + systemDiff + niceDiff) / Float(total)
                } else {
                    newLoads[i] = 0.0
                }
            }
        }

        previousCpuLoadInfo = (0..<count).map { cpuLoadData[$0] }

        loadIndex = newLoads
    }

    private func loadPStateDef(){

        PStateDef = kernelGetUInt64(count: 8, selector: AMDKextSelector.pStateDef)
        var i = 0
        while i < PStateDef.count {
            if (PStateDef[i] & 0x8000000000000000) == 0 { //LOL Swift
                break
            }
            i += 1
        }
        validPStateLength = i

    }

    private func loadCPUID(){
        cpuidBasic = kernelGetUInt64(count: 8, selector: AMDKextSelector.cpuidInfo.id)
    }

    private func loadBaseBoardInfo(){
        var scalerOut: [UInt64] = [UInt64](repeating: 0, count: 1)
        var outputCount: UInt32 = 1

        let maxStrLength = 128
        var outputStr: [CChar] = [CChar](repeating: 0, count: maxStrLength)
        var outputStrCount: Int = maxStrLength
        let _ = safeIOConnectCallMethod( AMDKextSelector.baseboardInfo.id, nil, 0, nil, 0,
                                      &scalerOut, &outputCount,
                                      &outputStr, &outputStrCount)

        if scalerOut[0] == 1 {
            identityCache.setBaseboard(
                valid: true,
                vendor: String(cString: Array(outputStr[0...64-1]))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .trimmingCharacters(in: .controlCharacters),
                name: String(cString: Array(outputStr[64...128-1]))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .trimmingCharacters(in: .controlCharacters)
            )
        }

    }

    private func loadPStateDefClock(){
        // If already in emulation mode, do not read from the kernel again.
        // Emulated values are static and correct for the whole session.
        if isEmulatingPStates {
            PStateDefClock = emulatedPStateDefClock
            return
        }

        // The kext exports exactly kMSR_PSTATE_LEN = 8 P-state clocks
        // (selector 1). Requesting 10 used to rely on a clamp to trim the
        // answer; ask for the real table size instead of masking the mismatch.
        PStateDefClock = kernelGetFloats(count: 8, selector: AMDKextSelector.pStateDefClock)

        // Sanitizar valores NaN/Inf del kernel (CpuDfsId=0 produce NaN en la división)
        for i in 0..<PStateDefClock.count {
            if PStateDefClock[i].isNaN || PStateDefClock[i].isInfinite {
                PStateDefClock[i] = 0.0
            }
        }

        // If we detect only one (or zero) legacy P-states due to UEFI/BIOS behavior on Zen 3,
        // activate permanent emulation mode for this session.
        if validPStateLength <= 1 {
            var baseClock: Float = 0.0
            if PStateDefClock.count > 0 && PStateDefClock[0] > 1000.0 {
                baseClock = PStateDefClock[0]
            }

            // If baseClock is invalid, derive it from the CPU brand string
            if baseClock < 1000.0 {
                let cpuBrand = ProcessorModel.sysctlString(key: "machdep.cpu.brand_string").lowercased()
                if let range = cpuBrand.range(of: #"(\d+\.\d+)\s*ghz"#, options: .regularExpression) {
                    let ghzStr = cpuBrand[range].replacingOccurrences(of: "ghz", with: "").trimmingCharacters(in: .whitespaces)
                    if let ghz = Float(ghzStr) {
                        baseClock = ghz * 1000.0
                    }
                }
                if baseClock < 1000.0 {
                    if cpuBrand.contains("9950x") { baseClock = 4300.0 }
                    else if cpuBrand.contains("9900x") { baseClock = 4400.0 }
                    else if cpuBrand.contains("9700x") || cpuBrand.contains("9600x") { baseClock = 3800.0 }
                    else if cpuBrand.contains("7950x") { baseClock = 4500.0 }
                    else if cpuBrand.contains("7900x") { baseClock = 4700.0 }
                    else if cpuBrand.contains("7800x3d") { baseClock = 4200.0 }
                    else if cpuBrand.contains("7700x") { baseClock = 4500.0 }
                    else if cpuBrand.contains("7600x") { baseClock = 4700.0 }
                    else if cpuBrand.contains("8700g") || cpuBrand.contains("8600g") { baseClock = 4200.0 }
                    else if cpuBrand.contains("5900xt") { baseClock = 3300.0 }
                    else if cpuBrand.contains("5950x") { baseClock = 3400.0 }
                    else if cpuBrand.contains("5900x") { baseClock = 3700.0 }
                    else if cpuBrand.contains("5800x") { baseClock = 3800.0 }
                    else if cpuBrand.contains("5600x") { baseClock = 3700.0 }
                    else if cpuBrand.contains("7980x") || cpuBrand.contains("7995wx") { baseClock = 2500.0 }
                    else { baseClock = 3300.0 }
                }
            }

            var maxBoost: Float = baseClock + 1000.0
            let cpuBrand = ProcessorModel.sysctlString(key: "machdep.cpu.brand_string").lowercased()
            if cpuBrand.contains("9950x") { maxBoost = 5700.0 }
            else if cpuBrand.contains("9900x") { maxBoost = 5600.0 }
            else if cpuBrand.contains("9700x") { maxBoost = 5500.0 }
            else if cpuBrand.contains("9600x") { maxBoost = 5400.0 }
            else if cpuBrand.contains("7950x") { maxBoost = 5700.0 }
            else if cpuBrand.contains("7900x") { maxBoost = 5600.0 }
            else if cpuBrand.contains("7800x3d") { maxBoost = 5000.0 }
            else if cpuBrand.contains("7700x") { maxBoost = 5400.0 }
            else if cpuBrand.contains("7600x") { maxBoost = 5300.0 }
            else if cpuBrand.contains("8700g") { maxBoost = 5100.0 }
            else if cpuBrand.contains("8600g") { maxBoost = 5000.0 }
            else if cpuBrand.contains("7980x") || cpuBrand.contains("7995wx") { maxBoost = 5100.0 }
            else if cpuBrand.contains("5900xt") || cpuBrand.contains("5950x") {
                maxBoost = 4900.0
            } else if cpuBrand.contains("5900x") || cpuBrand.contains("5800x") || cpuBrand.contains("5700x") {
                maxBoost = 4800.0
            } else if cpuBrand.contains("5600x") || cpuBrand.contains("5600g") {
                maxBoost = 4600.0
            } else if cpuBrand.contains("3900x") || cpuBrand.contains("3950x") {
                maxBoost = 4600.0
            } else if cpuBrand.contains("3800x") || cpuBrand.contains("3700x") {
                maxBoost = 4500.0
            } else if cpuBrand.contains("3600") {
                maxBoost = 4200.0
            }

            if maxBoost <= baseClock {
                maxBoost = baseClock + 1000.0
            }

            let step5 = maxBoost
            let step4 = baseClock + (maxBoost - baseClock) * 0.5
            let step3 = baseClock
            let step2 = Float(2800.0)
            let step1 = Float(2200.0)

            PStateDefClock = [step5, step4, step3, step2, step1, 0.0, 0.0, 0.0, 0.0, 0.0]
            emulatedPStateDefClock = PStateDefClock
            validPStateLength = 5
            isEmulatingPStates = true
        }
    }

    func refreshPStateDef() {
        loadPStateDefClock()
    }

    nonisolated func getHPCpus() -> Int{
        let o = kernelGetUInt64(count: 1, selector: AMDKextSelector.hpCpusRead)
        return o.count > 0 ? Int(o[0]) : 0
    }

    /// Where a P-state write goes. One rule for `setPState(state:)` and
    /// `getPState()`, so the table the UI shows and the write always agree.
    enum PStateRoute: Equatable {
        /// The 5-step table built by `loadPStateDefClock()`, mapped to CPB/LPM/PPM.
        case emulated
        /// Selector 10 on the hardware P-state MSRs.
        case legacyMSR
        /// The loaded profile forbids legacy P-states: the kext would ignore
        /// selector 10 and still answer success.
        case unsupported
    }

    nonisolated static func pStateRoute(isEmulating: Bool, profileKnown: Bool,
                                        legacyAllowed: Bool) -> PStateRoute {
        if isEmulating { return .emulated }
        if profileKnown && !legacyAllowed { return .unsupported }
        return .legacyMSR
    }

    private var pStateRoute: PStateRoute {
        Self.pStateRoute(isEmulating: isEmulatingPStates,
                         profileKnown: !cpuProfile.archName.isEmpty,
                         legacyAllowed: cpuProfile.legacyPstateAllowed)
    }

    @discardableResult
    func setPState(state : Int) -> kern_return_t {
        switch pStateRoute {
        case .unsupported:
            return kIOReturnUnsupported
        case .emulated:
            // Smart mapping to real hardware controls in Zen 3 — surface first privilege failure
            var status: kern_return_t = KERN_SUCCESS
            switch state {
            case 0, 1: // Boost / High Performance
                status = setCPB(enabled: true)
                if status == KERN_SUCCESS { status = setLPM(enabled: false) }
                if status == KERN_SUCCESS { status = setPPM(enabled: true) }
            case 2: // Base Clock
                status = setCPB(enabled: false)
                if status == KERN_SUCCESS { status = setLPM(enabled: false) }
                if status == KERN_SUCCESS { status = setPPM(enabled: true) }
            case 3: // Balanced / Low-Medium
                status = setCPB(enabled: false)
                if status == KERN_SUCCESS { status = setLPM(enabled: false) }
                if status == KERN_SUCCESS { status = setPPM(enabled: true) }
            case 4: // LPM / Idle
                status = setCPB(enabled: false)
                if status == KERN_SUCCESS { status = setLPM(enabled: true) }
            default:
                break
            }
            if status == KERN_SUCCESS {
                emulatedPState = state
            } else {
                logKernelError(status)
            }
            return status
        case .legacyMSR:
            var input: [UInt64] = [UInt64(state)]
            let res = safeIOConnectCallMethod( AMDKextSelector.pStateWrite.id, &input, 1, nil, 0,
                                          nil, nil,
                                          nil, nil)

            if res != KERN_SUCCESS {
                logKernelError(res)
            }
            return res
        }
    }

    func getPState() -> Int {
        if pStateRoute == .emulated {
            let lpm = getLPM()
            let cpb = getCPB() // devuelve [cpbSupported, cpbEnabled]

            if lpm {
                return 4 // LPM / Idle
            } else if cpb.count > 1 && !cpb[1] {
                return 2 // Base Clock (CPB desactivado)
            } else {
                // If CPB is active, return the last emulated selection (0, 1, or 3)
                // otherwise default to 0 (Boost)
                return emulatedPState == 4 || emulatedPState == 2 ? 0 : emulatedPState
            }
        }
        return PStateCur
    }

    /// Selector 23: CPPC active mode and the EPP the kext holds, or nil when
    /// the call fails (no placeholder EPP for a view to show as real).
    nonisolated func getCPPCActiveMode() -> (active: Bool, epp: UInt8)? {
        var output: [UInt64] = [0, 0]
        var outputCount: UInt32 = 2
        let res = safeIOConnectCallMethod( AMDKextSelector.cppcActive.id, nil, 0, nil, 0, &output, &outputCount, nil, nil)
        if res != KERN_SUCCESS || outputCount < 2 {
            logKernelError(res)
            return nil
        }
        return (output[0] == 1, UInt8(truncatingIfNeeded: output[1]))
    }

    /// Whether the loaded kext programs the EPP it is sent. It follows the
    /// kext's eppApplied flag (selector 26, bit 3), read by `loadCPUProfile()`
    /// and cleared when the kext unloads: an older kext, or a CPU without
    /// MSR-based CPPC, would store the value and change nothing. While this
    /// is false selectors 24 and 25 are not sent and report
    /// `kIOReturnUnsupported`, for every caller.
    nonisolated static private(set) var eppWritesTakeEffect: Bool {
        get { eppWritesTakeEffectBox.withLock { $0 } }
        set { eppWritesTakeEffectBox.withLock { $0 = newValue } }
    }
    nonisolated private static let eppWritesTakeEffectBox = OSAllocatedUnfairLock(initialState: false)

    /// The status an EPP write (selector 24 or 25) answers without IPC, or nil
    /// when it goes to the kext.
    nonisolated static func eppWriteRefusal(writesTakeEffect: Bool) -> kern_return_t? {
        writesTakeEffect ? nil : kIOReturnUnsupported
    }

    /// Selector 25: stores the EPP (0 max performance, 255 max power saving)
    /// and, on a kext that applies EPP, engages active mode and programs it.
    func setCPPCEPPValue(epp: UInt8) -> kern_return_t {
        if let refusal = Self.eppWriteRefusal(writesTakeEffect: Self.eppWritesTakeEffect) { return refusal }
        var input: [UInt64] = [UInt64(epp)]
        return safeIOConnectCallMethod( AMDKextSelector.eppValue.id, &input, 1, nil, 0, nil, nil, nil, nil)
    }

    func getPStateDef() -> [UInt64]{
        return PStateDef
    }

    func getValidPStateClocks() -> [Float] {
        if validPStateLength <= 0 || PStateDefClock.isEmpty {
            return [3300.0] // Safe fallback: return at least one valid value
        }
        let len = min(validPStateLength, PStateDefClock.count)
        return Array(PStateDefClock[0...len-1])
    }

    func getMetric(forced : Bool) -> [Float] {
        if forced || (ProcessInfo.processInfo.systemUptime - lastMLoad >= 1.0) {
            loadMetric()
        }
        return cachedMetric
    }

    func getNumOfCore() -> Int {
        numberOfCores
    }

    func getLoadIndex() -> [Float] {
        loadLoadIndex()
        return loadIndex
    }

    nonisolated func getCPB() -> [Bool] {
        let o = kernelGetUInt64(count: 2, selector: AMDKextSelector.cpbRead)
        return o.map{ $0 == 0 ? false : true }
    }

    @discardableResult
    func setCPB(enabled: Bool) -> kern_return_t {
        var input: [UInt64] = [UInt64(enabled ? 1 : 0)]
        return safeIOConnectCallMethod( AMDKextSelector.cpb.id, &input, 1, nil, 0, nil, nil, nil, nil)
    }

    nonisolated func getPPM() -> Bool {
        let o = kernelGetUInt64(count: 2, selector: AMDKextSelector.ppmRead)
        return o.count > 0 && o[0] != 0
    }

    @discardableResult
    func setPPM(enabled: Bool) -> kern_return_t {
        var input: [UInt64] = [UInt64(enabled ? 1 : 0)]
        return safeIOConnectCallMethod( AMDKextSelector.ppm.id, &input, 1, nil, 0, nil, nil, nil, nil)
    }

    nonisolated func getLPM() -> Bool {
        let o = kernelGetUInt64(count: 1, selector: AMDKextSelector.lpmRead)
        return o.count > 0 && o[0] != 0
    }

    @discardableResult
    func setLPM(enabled: Bool) -> kern_return_t {
        var input: [UInt64] = [UInt64(enabled ? 1 : 0)]
        return safeIOConnectCallMethod( AMDKextSelector.lpm.id, &input, 1, nil, 0, nil, nil, nil, nil)
    }

    nonisolated func getInstructionDelta() -> [UInt64]{
        let o = kernelGetUInt64(count: 1, selector: AMDKextSelector.deltaInstructions.id)
        return o.count > 0 ? [o[0]] : [0]
    }

    static func sysctlString(key : String) -> String {
        var size = 0
        sysctlbyname(key, nil, &size, nil, 0)
        // P1-fix: size == 0 means the key is absent or the call failed.
        // Do NOT allocate an empty [CChar] — String(cString:) would read
        // past the buffer boundary looking for a NUL terminator.
        guard size > 0 else { return "" }
        var machine = [CChar](repeating: 0, count: size + 1) // +1 guarantees NUL terminator
        sysctlbyname(key, &machine, &size, nil, 0)
        return String(cString: machine)
    }

    static func sysctlInt64(key : String) -> Int64 {
        var v: Int64 = 0
        var size = MemoryLayout<Int64>.size
        sysctlbyname(key, &v, &size, nil, 0)
        return v
    }

    func loadSystemConfig() {
        systemConfig["ver"] = identityCache.kextVersion
        systemConfig["cpu"] = ProcessorModel.sysctlString(key: "machdep.cpu.brand_string")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        systemConfig["os"] = ProcessorModel.sysctlString(key: "kern.osproductversion")
        systemConfig["mem"] = "\(Int(ProcessorModel.sysctlInt64(key: "hw.memsize") / 1024 / 1024))"

        let paths = NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true)
        if let path = paths.last, let dictionary = try? FileManager.default.attributesOfFileSystem(forPath: path) {
            if let size = dictionary[FileAttributeKey.systemSize] as? NSNumber {
                systemConfig["rs"] = "\(Int(Int(truncating: size) / 1024 / 1024))"
            }
        }

        if identityCache.boardValid {
            systemConfig["mb"] = "\(identityCache.boardName) \(identityCache.boardVendor)"
        }

        // GPU info detection optimized and offloaded to avoid blocking the actor
        Task.detached(priority: .background) {
            var gpuString = "Unknown"
            var iter: io_iterator_t = 0
            let err = IOServiceGetMatchingServices(kIOMainPortDefault,
                                                   IOServiceMatching("IOPCIDevice"), &iter)
            if err == kIOReturnSuccess {
                defer { IOObjectRelease(iter) }
                var foundGPU = false
                while !foundGPU {
                    let reg = IOIteratorNext(iter)
                    guard reg != 0 else { break }
                    defer { IOObjectRelease(reg) }

                    var serviceDictionary: Unmanaged<CFMutableDictionary>?
                    let e = IORegistryEntryCreateCFProperties(reg, &serviceDictionary, kCFAllocatorDefault, .zero)
                    guard e == kIOReturnSuccess, let dic = serviceDictionary?.takeRetainedValue() as? NSDictionary else { continue }

                    if let type = dic.object(forKey: "IOName") as? String, type == "display" {
                        if let model = dic.object(forKey: "model") as? Data {
                            let rawStr = String(data: model, encoding: .ascii) ?? String(data: model, encoding: .utf8) ?? "Unknown GPU"
                            gpuString = rawStr
                                .trimmingCharacters(in: .controlCharacters)
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                        foundGPU = true
                    }
                }
            }
            await self.updateGPUConfig(gpuString)
        }
    }

    private func updateGPUConfig(_ gpu: String) {
        self.systemConfig["gpu"] = gpu
    }

    // MARK: - Kext GPU Data (Selectors 27-30)

    /// Number of AMD GPUs detected by the kext (selector 27).
    /// Returns 0 if selectors are not implemented in the loaded kext.
    nonisolated func getKextGPUCount() -> Int {
        // Selector 27 answers with a scalar output (kext case 27 writes
        // scalarOutput[0]); kernelGetUInt64 reads the structure buffer the
        // kext never touches, so it always returned 0.
        var output: UInt64 = 0
        var outputCount: UInt32 = 1
        let res = safeIOConnectCallMethod(AMDKextSelector.gpuLoad, nil, 0, nil, 0,
                                          &output, &outputCount, nil, nil)
        guard res == KERN_SUCCESS, outputCount >= 1 else { return 0 }
        return Int(output)
    }

    /// GPU temperatures from kext in integer degrees Celsius (selector 28, no conversion needed).
    /// Kext returns integer °C directly, no SP78 conversion
    nonisolated func getKextGPUTemperatures() -> [UInt16] {
        return kernelGetUInt16s(count: 16, selector: AMDKextSelector.gpuStats1.id)
    }

    /// GPU powers from kext in watts (selector 29).
    nonisolated func getKextGPUPowers() -> [Float] {
        return kernelGetFloats(count: 16, selector: AMDKextSelector.gpuStats2.id)
    }

    /// GPU capabilities from kext (selector 30).
    /// Bit 0: supportsPower. The kext packs each GPU's capability bitmap as a
    /// little-endian uint64 (one slot per GPU); reduce each slot to its low byte
    /// so the result is a per-GPU `UInt8` array as documented (bit 0 = supportsPower).
    nonisolated func getKextGPUCapabilities() -> [UInt8] {
        let raw = kernelGetUInt64(count: 16, selector: AMDKextSelector.gpuStats3.id)
        return raw.map { UInt8(truncatingIfNeeded: $0) }
    }

    /// The registry entry ids of the kext's GPUs, looked up once per GPU
    /// count: the kext makes its list when it starts and keeps it.
    private var kextGPUEntryIDs: (count: Int, ids: [UInt64]) = (0, [])

    /// Refresh cached kext GPU data. Call from actor context.
    func refreshKextGPUStats() {
        let count = getKextGPUCount()
        if kextGPUEntryIDs.count != count {
            kextGPUEntryIDs = (count, AMDKextGPUCards.entryIDs(kextCount: count))
        }
        guard count > 0 else {
            gpuCache.update(count: 0, temperatures: [], powers: [])
            return
        }

        let rawTemps = getKextGPUTemperatures()
        let temps = rawTemps.map { Double($0) }
        let powers = getKextGPUPowers().map(Double.init)
        let capabilities = getKextGPUCapabilities()

        gpuCache.update(count: min(count, 16), temperatures: temps, powers: powers, capabilities: capabilities,
                        entryIDs: kextGPUEntryIDs.ids)
    }

    // MARK: - GPU Statistics (via IOAcceleratorCache — single shared IOKit iterator)

    /// Refreshes the GPU stats tuple from the shared IOAcceleratorCache.
    /// The cache throttles IOKit walks to once per 500ms; this call is cheap
    /// when called more frequently (returns cached snapshot).
    private func updateGPUStatsCache() async {
        let primary = AMDGPUPerformanceService.shared.readingsIfNeeded().first?.filled(from: gpuCache.devices)
        let temp: Float
        let power: Float
        let util: Float
        let freq: Float
        let rawFan: Float
        let vram: Float
        // Every value comes from one card: with several GPUs the first reading
        // and the shared cache's accelerator can be different ones.
        if let primary {
            // The family-aware reader hides values IDA proved wrong (Polaris
            // and Vega power, Vega 20 clocks, Vega 12 activity); the kext's
            // reading of the same card fills the temperature and power.
            temp = Float(primary.temperature ?? 0)
            power = Float(primary.powerWatts ?? 0)
            util = Float(primary.deviceUtilizationPercent ?? primary.activityPercent ?? 0)
            freq = Float(primary.coreClockMHz ?? 0)
            rawFan = Float(primary.fanRPM ?? 0)
            vram = Float(primary.vramUsedBytes ?? 0)
        } else {
            let s = await IOAcceleratorCache.shared.snapshot().values
            temp = (s["Temperature(C)"] as? NSNumber)?.floatValue ?? (s["Temperature(C)"] as? Float) ?? 0
            power = (s["Total Power(W)"] as? NSNumber)?.floatValue ?? (s["Total Power(W)"] as? Float) ?? 0
            util = (s["Device Utilization %"] as? NSNumber)?.floatValue ?? 0
            freq = (s["Core Clock(MHz)"] as? NSNumber)?.floatValue ?? 0
            rawFan = (s["Fan Speed(RPM)"] as? NSNumber)?.floatValue ?? 0
            vram = (s["inUseVidMemoryBytes"] as? NSNumber)?.floatValue ?? 0
        }
        // Show the real reading whenever it is plausible.
        // The old temp<50 gate fabricated "0 RPM" for GPUs idling below 50 °C.
        let fan = (rawFan > 0 && rawFan < 10_000) ? rawFan : 0

        cachedGPUStats = (temp, power, util, vram, fan, freq, Date())
        powerCache.setGPU(Double(power), entryID: primary?.id)
    }

    func getGPUTemp() async -> Float {
        await updateGPUStatsCache()
        return cachedGPUStats.temp
    }

    func getGPUPower() async -> Float {
        await updateGPUStatsCache()
        return cachedGPUStats.power
    }

    func getGPUUtilization() async -> Float {
        await updateGPUStatsCache()
        return cachedGPUStats.util
    }

    func getGPUVramUsed() async -> Float {
        await updateGPUStatsCache()
        return cachedGPUStats.vram
    }

    func getGPUFanRPM() async -> Float {
        await updateGPUStatsCache()
        return cachedGPUStats.fan
    }

    func getGPUFreq() async -> Float {
        await updateGPUStatsCache()
        return cachedGPUStats.freq
    }

    nonisolated func getCCDTemperatures() -> [Float] {
        var scalerOut: UInt64 = 0
        var outputCount: UInt32 = 1
        let maxCCDs = 8
        var outputStr: [Float] = [Float](repeating: 0.0, count: maxCCDs)
        var outputStrCount: Int = MemoryLayout<Float>.size * maxCCDs

        let res = safeIOConnectCallMethod( AMDKextSelector.ccdTopology.id, nil, 0, nil, 0,
                                      &scalerOut, &outputCount,
                                      &outputStr, &outputStrCount)

        if res != KERN_SUCCESS {
            return []
        }

        let actualCCDCount = Int(scalerOut)
        guard actualCCDCount > 0 else {
            return []
        }

        return Array(outputStr[0..<min(actualCCDCount, maxCCDs, outputStrCount / MemoryLayout<Float>.size)])
    }

    nonisolated func getCPPCScore() -> (supported: Bool, scores: [UInt8]) {
        var scalerOut: UInt64 = 0
        var outputCount: UInt32 = 1
        let maxLogicalCores = 64
        var outputStr: [UInt8] = [UInt8](repeating: 0, count: maxLogicalCores)
        var outputStrCount: Int = MemoryLayout<UInt8>.size * maxLogicalCores

        let res = safeIOConnectCallMethod( AMDKextSelector.coreRanking.id, nil, 0, nil, 0,
                                      &scalerOut, &outputCount,
                                      &outputStr, &outputStrCount)

        if res != KERN_SUCCESS || scalerOut != 1 {
            return (false, [])
        }

        return (true, Array(outputStr[0..<maxLogicalCores]))
    }

    /// Last computed favorite-thread set (see
    /// `refreshFavoriteThreads()`), readable nonisolated so the per-core grid
    /// can badge them without awaiting the actor. Written only from
    /// `_finishInit()` (actor-isolated); UI reads are best-effort snapshots.
    /// NSLock box instead of `nonisolated(unsafe)`.
    final class FavoriteThreadsCache: @unchecked Sendable {
        private let lock = NSLock()
        private var _threads: Set<Int> = []
        private var _scores: [UInt8] = []
        var value: Set<Int> {
            lock.lock(); defer { lock.unlock() }; return _threads
        }
        /// CPPC HighestPerformance per logical thread, trimmed to the
        /// threads that exist; empty when the ranking is unsupported.
        var scores: [UInt8] {
            lock.lock(); defer { lock.unlock() }; return _scores
        }
        func set(_ threads: Set<Int>, scores: [UInt8] = []) {
            lock.lock(); _threads = threads; _scores = scores; lock.unlock()
        }
    }
    nonisolated let favoriteThreadsCache = FavoriteThreadsCache()

    /// Computes the favorite cores from the CPPC ranking
    /// (selector 21) using the pure, unit-tested `AMDCoreRanking` logic and
    /// caches them for the menu-panel grid.
    func refreshFavoriteThreads(logicalThreadCount: Int) {
        let (supported, scores) = getCPPCScore()
        favoriteThreadsCache.set(AMDCoreRanking.favoriteThreads(
            supported: supported,
            scores: scores,
            logicalThreadCount: logicalThreadCount
        ), scores: supported ? Array(scores.prefix(max(0, logicalThreadCount))) : [])
    }

    /// Per-core C6 residency percentage (kext 1.20.0+, selector 32).
    /// One entry per logical core, 0–100. Empty array = kext without the
    /// selector (pre-3.34.2) or kext absent.
    nonisolated func getCoreC6Residency(logicalCores: Int = 64) -> [UInt16] {
        return kernelGetUInt16s(count: logicalCores, selector: AMDKextSelector.coreC6Residency.id)
    }

    /// UInt32 variant of the kernelGet* family. Same guard/clamp semantics as
    /// `kernelGetUInt16s` (see that method for the buffer contract).
    nonisolated func kernelGetUInt32s(count: Int, selector: UInt32) -> [UInt32] {
        if isTerminating || Task.isCancelled { return [] }
        var scalarOut: UInt64 = 0
        var scalarOutCount: UInt32 = 1
        var output = [UInt32](repeating: 0, count: count)
        var outputSize = MemoryLayout<UInt32>.size * count

        let status = safeIOConnectCallMethod( selector, nil, 0, nil, 0,
                                         &scalarOut, &scalarOutCount,
                                         &output, &outputSize)
        guard status == KERN_SUCCESS else {
            logKernelError(status)
            return []
        }

        let valid = min(count, outputSize / MemoryLayout<UInt32>.size)
        return Array(output.prefix(valid))
    }

    /// SVI2 core / SoC voltages (kext 3.36.0+, selector 59). Nil when the
    /// kext predates the selector, the connection is down, or this silicon
    /// has no SVI2 layout (Zen 4/5). A plane the kext does not trust is nil
    /// inside the tuple.
    nonisolated func getSviVoltages() -> (coreVolts: Double?, socVolts: Double?)? {
        var output = [UInt64](repeating: 0, count: 8)
        var outputCount: UInt32 = 8
        let res = safeIOConnectCallMethod(AMDKextSelector.sviVoltage.id, nil, 0, nil, 0,
                                          &output, &outputCount, nil, nil)
        guard res == KERN_SUCCESS, outputCount >= 5, output[0] == 1 else { return nil }
        let core: Double? = output[1] == 1 ? Double(output[2]) / 1000.0 : nil
        let soc: Double? = output[3] == 1 ? Double(output[4]) / 1000.0 : nil
        return (core, soc)
    }

    /// Per-core power in watts (kext 3.37.0+, selector 60), one value per
    /// physical core. Nil when the kext predates the selector or the
    /// connection is down; quiet on failure, unlike kernelGetFloats, since an
    /// older kext answers "unsupported" on every poll.
    nonisolated func getCorePowers() -> [Double]? {
        if isTerminating || Task.isCancelled { return nil }
        var scalarOut: UInt64 = 0
        var scalarOutCount: UInt32 = 1
        var output = [Float](repeating: 0, count: 64)
        var outputSize = MemoryLayout<Float>.size * output.count
        let res = safeIOConnectCallMethod(AMDKextSelector.corePower.id, nil, 0, nil, 0,
                                          &scalarOut, &scalarOutCount, &output, &outputSize)
        guard res == KERN_SUCCESS else { return nil }
        let valid = min(output.count, outputSize / MemoryLayout<Float>.size)
        guard valid > 0 else { return nil }
        return output.prefix(valid).map { Double($0) }
    }

    /// Reads the zero-copy telemetry packet (selector 100) — a packed
    /// `CPUSensorPacket` of exactly 304 bytes. Returns nil when the kext does
    /// not answer or the buffer comes back short.
    nonisolated func getTelemetry() -> CPUSensorPacket? {
        if isTerminating || Task.isCancelled { return nil }
        var output = [UInt8](repeating: 0, count: CPUSensorPacket.byteSize)
        var outputSize = CPUSensorPacket.byteSize
        let status = safeIOConnectCallMethod( AMDKextSelector.telemetryFull.id, nil, 0, nil, 0,
                                         nil, nil,
                                         &output, &outputSize)
        guard status == KERN_SUCCESS, outputSize >= CPUSensorPacket.byteSize else {
            if status != KERN_SUCCESS { logKernelError(status) }
            return nil
        }
        return CPUSensorPacket.parse(output)
    }

    // MARK: - Snapshot Transaction (IPC Optimization)

    /// Consolidated telemetry snapshot returned by `snapshotTelemetry()`.
    /// Reduces actor hops from ~8 individual `await` calls to 1.
    struct TelemetrySnapshot {
        let metric: [Float]
        let loadIndex: [Float]
        let numPhysicalCores: Int
        let gpuTemp: Float
        let gpuPower: Float
        let gpuUtil: Float
        let gpuVram: Float
        let gpuFan: Float
        let gpuFreq: Float
        let ccdTemperatures: [Float]
    }

    /// Fetches all kext/mach telemetry in a single actor-isolated call,
    /// collapsing ~8 `await` crossings into one. Internally caches GPU stats
    /// via `updateGPUStatsCache()` (500 ms TTL).
    func snapshotTelemetry(forceMetric: Bool) async -> TelemetrySnapshot {
        let metric = getMetric(forced: forceMetric)
        let loadIdx = getLoadIndex()
        let cores = numberOfCores
        await updateGPUStatsCache()
        return TelemetrySnapshot(
            metric: metric,
            loadIndex: loadIdx,
            numPhysicalCores: cores,
            gpuTemp: cachedGPUStats.temp,
            gpuPower: cachedGPUStats.power,
            gpuUtil: cachedGPUStats.util,
            gpuVram: cachedGPUStats.vram,
            gpuFan: cachedGPUStats.fan,
            gpuFreq: cachedGPUStats.freq,
            ccdTemperatures: getCCDTemperatures()
        )
    }

    /// Lightweight refresh called by SystemMonitor when CPU/GPU power metrics
    /// are pinned to the menu bar. Updates the nonisolated PowerCache so the
    /// monitor queue can read fresh values without any actor crossing.
    /// Also refreshes kext GPU data (selectors 27-30).
    func refreshPowerCache() async {
        loadMetric()              // updates powerCache.cpu via setCPU
        refreshKextGPUStats()    // updates gpuCache via kext selectors 27-30
        await updateGPUStatsCache()  // updates powerCache.gpu via setGPU, filled from gpuCache
    }

    // MARK: - CPU Details (sysctl)

    struct CPUDetails {
        let name: String
        let vendor: String
        let physicalCores: Int64
        let logicalCores: Int64
        let family: Int64
        let model: Int64
        let extModel: Int64
        let extFamily: Int64
        let stepping: Int64
        let signature: Int64
        let brand: Int64
        let features: String
        let extFeatures: String
        let microcodeVersion: Int64
    }

    nonisolated func getCPUDetails() -> CPUDetails {
        return CPUDetails(
            name: ProcessorModel.sysctlString(key: "machdep.cpu.brand_string"),
            vendor: ProcessorModel.sysctlString(key: "machdep.cpu.vendor"),
            physicalCores: ProcessorModel.sysctlInt64(key: "hw.physicalcpu"),
            logicalCores: ProcessorModel.sysctlInt64(key: "hw.logicalcpu"),
            family: ProcessorModel.sysctlInt64(key: "machdep.cpu.family"),
            model: ProcessorModel.sysctlInt64(key: "machdep.cpu.model"),
            extModel: ProcessorModel.sysctlInt64(key: "machdep.cpu.extmodel"),
            extFamily: ProcessorModel.sysctlInt64(key: "machdep.cpu.extfamily"),
            stepping: ProcessorModel.sysctlInt64(key: "machdep.cpu.stepping"),
            signature: ProcessorModel.sysctlInt64(key: "machdep.cpu.signature"),
            brand: ProcessorModel.sysctlInt64(key: "machdep.cpu.brand"),
            features: ProcessorModel.sysctlString(key: "machdep.cpu.features"),
            extFeatures: ProcessorModel.sysctlString(key: "machdep.cpu.extfeatures"),
            microcodeVersion: ProcessorModel.sysctlInt64(key: "machdep.cpu.microcode_version")
        )
    }

    nonisolated func getCurveOptimizerOffsets() -> [Int8] {
        var output = [Int8](repeating: 0, count: 64) // MaxCpus is typically 64
        var outputSize = output.count

        let res = safeIOConnectCallMethod( AMDKextSelector.curveOptimizerRead.id, nil, 0, nil, 0,
                                      nil, nil,
                                      &output, &outputSize)

        if res == KERN_SUCCESS {
            return Array(output.prefix(Int(outputSize)))
        } else {
            NSLog("getCurveOptimizerOffsets failed: %@", String(cString: mach_error_string(res)))
            return []
        }
    }

    /// Every fan header the kext reports, less the channels the chip says
    /// the board did not wire. `id` stays the kext's channel index, so a
    /// left-out channel leaves a gap and curve mappings, names and hidden
    /// flags keep pointing at the same header. Names are the hardware's; the
    /// names the user gives fans live in `FanState.customName`.
    nonisolated func getFans(includeNames: Bool = true) -> [FanSnapshot] {
        let fansRes = kernelGetUInt64(count: 1, selector: AMDKextSelector.fanCountRead.id)
        guard fansRes.count > 0 else { return [] }
        let numFans = min(Int(fansRes[0]), 16) // Cap at 16 to prevent unbounded allocation
        guard numFans > 0 else { return [] }

        let fanRpms = kernelGetUInt64(count: numFans, selector: AMDKextSelector.fanSpeedRead.id)
        let fanCtrls = kernelGetUInt64(count: numFans, selector: AMDKextSelector.fanCtrlRead)

        let kextVer = identityCache.kextVersion
        var fans: [FanSnapshot] = []
        for i in 0..<numFans {
            let raw = (i < fanCtrls.count) ? fanCtrls[i] : 0
            guard AMDFanSafety.isHeaderWired(raw: raw) else { continue }
            let name = includeNames
                ? kernelGetString(selector: AMDKextSelector.fanName, args: [UInt64(i)])
                : ""
            let finalName = name.isEmpty ? "Fan \(i + 1)" : name

            let rawRPM = (i < fanRpms.count) ? fanRpms[i] : 0
            let decoded = AMDFanSafety.decodeSelector94(raw: raw, rawRPM: rawRPM, kextVersion: kextVer)

            fans.append(FanSnapshot(id: i, name: finalName, rpm: decoded.rpm, rpmValid: decoded.rpmValid, throttle: decoded.throttle, isOverridden: !decoded.isAuto))
        }
        return fans
    }

    // MARK: - Board voltages (Super I/O, kext 3.44.0+)

    /// The Super I/O analog inputs (selectors 104-106), or nil when the kext
    /// is older than 3.44.0, has no Super I/O chip, or the chip has no
    /// inputs. `knownPins` are the chip's input names from an earlier call
    /// for the same chip; selector 106 is only asked when they are missing.
    nonisolated func getSuperIOVoltages(knownPins: [String] = []) -> SuperIOVoltageReading? {
        let kextVer = identityCache.kextVersion
        guard !kextVer.isEmpty, kextVer.compare("3.44.0", options: .numeric) != .orderedAscending else { return nil }
        let info = kernelGetUInt64(count: 3, selector: AMDKextSelector.superIOVoltageInfo.id)
        guard info.count == 3 else { return nil }
        let count = min(Int(info[0]), 24)
        guard count > 0, info[2] > 0 else { return nil }
        let raw = kernelGetUInt64(count: count, selector: AMDKextSelector.superIOVoltageRead.id)
        guard raw.count == count else { return nil }
        let pins = knownPins.count == count
            ? knownPins
            : (0..<count).map { kernelGetString(selector: AMDKextSelector.superIOVoltageName.id, args: [UInt64($0)]) }
        return SuperIOVoltageReading(
            chipID: UInt16(truncatingIfNeeded: info[1]),
            step10uV: UInt16(truncatingIfNeeded: info[2]),
            inputs: (0..<count).map { SuperIOVoltageInput(index: $0, raw: raw[$0], pin: pins[$0]) })
    }

    // MARK: - Board temperatures (Super I/O, kext 3.47.0+)

    /// Every temperature input of the Super I/O chip (selector 107). Empty
    /// with an older kext, without a chip, or when the chip has none.
    nonisolated func getBoardTemperatures() -> [BoardTemperature] {
        let kextVersion = identityCache.kextVersion
        guard !isTerminating, !kextVersion.isEmpty,
              kextVersion.compare("3.47.0", options: .numeric) != .orderedAscending else { return [] }
        var bytes = [UInt8](repeating: 0, count: BoardTemperature.recordSize * BoardTemperature.maxInputs)
        var size = bytes.count
        let status = safeIOConnectCallMethod(AMDKextSelector.boardTemperatureRead.id, nil, 0, nil, 0,
                                             nil, nil, &bytes, &size)
        guard status == KERN_SUCCESS, size <= bytes.count else { return [] }
        return BoardTemperature.parse(Array(bytes.prefix(size))) ?? []
    }

    // MARK: - Memory modules (kext 3.52.0+)

    /// The memory modules that have a sensor (selector 116), nil when there is
    /// nothing to ask for again: an older kext, no boot argument -amddimm, or
    /// a bus that the kext leaves alone. The kext answers at once with what
    /// its last pass left, so the first answer is empty.
    nonisolated func getMemoryModules() -> [MemoryModuleTemperature]? {
        let kextVersion = identityCache.kextVersion
        guard !isTerminating, !kextVersion.isEmpty else { return [] }
        guard kextVersion.compare("3.51.0", options: .numeric) == .orderedDescending else { return nil }
        var state: UInt64 = 0
        var stateCount: UInt32 = 1
        var bytes = [UInt8](repeating: 0, count: MemoryModuleTemperature.recordSize * MemoryModuleTemperature.maxModules)
        var size = bytes.count
        let status = safeIOConnectCallMethod(AMDKextSelector.memoryModuleRead.id, nil, 0, nil, 0,
                                             &state, &stateCount, &bytes, &size)
        // The app's own answer for a closed connection is the same code.
        if status == kIOReturnNoDevice { return isConnected ? nil : [] }
        if status == kIOReturnUnsupported { return nil }
        guard status == KERN_SUCCESS, stateCount == 1, size <= bytes.count else { return [] }
        return state == 1 ? MemoryModuleTemperature.parse(Array(bytes.prefix(size))) : nil
    }

    // MARK: - Board controller (kext 3.48.0+)

    /// The sensors of the board's embedded controller (selector 108). The
    /// kext answers at once with what its last pass left and goes on reading
    /// for ten seconds, so this never waits for the controller. A board that
    /// is not in the kext's list answers that there is no such device.
    nonisolated func getBoardController() -> BoardControllerAnswer {
        let kextVersion = identityCache.kextVersion
        guard !isTerminating, !kextVersion.isEmpty else { return .unavailable }
        guard kextVersion.compare("3.48.0", options: .numeric) != .orderedAscending else { return .absent }
        var state: UInt64 = 0
        var stateCount: UInt32 = 1
        var bytes = [UInt8](repeating: 0, count: BoardControllerAnswer.recordSize * BoardControllerAnswer.maxSensors)
        var size = bytes.count
        let status = safeIOConnectCallMethod(AMDKextSelector.boardControllerRead.id, nil, 0, nil, 0,
                                             &state, &stateCount, &bytes, &size)
        // The app's own answer for a closed connection is the same code.
        if status == kIOReturnNoDevice { return isConnected ? .absent : .unavailable }
        guard status == KERN_SUCCESS else { return .unavailable }
        return .parse(state: stateCount > 0 ? state : nil, bytes: Array(bytes.prefix(min(size, bytes.count))))
    }

    /// Why the chipset last reset the machine or cut its power (selector 109),
    /// or nil when the kext is 3.48.0 or older, or could not read it.
    nonisolated func getResetStatus() -> UInt32? {
        let kextVersion = identityCache.kextVersion
        guard !isTerminating, !kextVersion.isEmpty,
              kextVersion.compare("3.48.0", options: .numeric) == .orderedDescending else { return nil }
        var value: UInt64 = 0
        var count: UInt32 = 1
        var size = 0
        guard safeIOConnectCallMethod(AMDKextSelector.resetStatusRead.id, nil, 0, nil, 0,
                                      &value, &count, nil, &size) == KERN_SUCCESS, count == 1 else { return nil }
        return UInt32(exactly: value)
    }

    // MARK: - SMC Fan Control

    /// Returns the kext's own status, so callers can say why a write failed.
    @discardableResult
    nonisolated func setFanMode(auto: Bool, fanIndex: Int = 0) -> kern_return_t {
        if auto {
            // Selector 96 = setDefaultFanControl(fanSel)
            return kernelSetUInt64Status(selector: AMDKextSelector.fanModeWrite, args: [UInt64(fanIndex)])
        }
        return KERN_SUCCESS
    }

    @discardableResult
    nonisolated func setFanSpeed(pwm: Int, fanIndex: Int = 0) -> kern_return_t {
        // Selector 95 = overrideFanControl(fanSel, pwm)
        kernelSetUInt64Status(selector: AMDKextSelector.fanSpeedWrite, args: [UInt64(fanIndex), UInt64(pwm)])
    }

    // MARK: - Kext Fan Curves (selectors 101/102)

    /// Uploads a 256-point fan curve LUT plus its parameters to the kext
    /// (selector 101, packed `FanCurveInput`, 272 bytes). `index` must be in
    /// `0..<MAX_FAN_CURVES` (4). Returns `kIOReturnNotPrivileged` when the
    /// process lacks root or the `-amdpnopchk` boot-arg.
    @discardableResult
    nonisolated func setKextFanCurve(index: UInt32,
                                     sourceSensor: UInt32,
                                     hysteresis: UInt32,
                                     rampRate: UInt32,
                                     lut: [UInt8]) -> kern_return_t {
        guard index < 4 else { return kIOReturnBadArgument }
        let input = AMDFanCurveInput(curveIndex: index,
                                     sourceSensor: sourceSensor,
                                     hysteresis: hysteresis,
                                     rampRate: rampRate,
                                     lut: lut)
        return kernelSetStruct(selector: AMDKextSelector.fanCurveLUTWrite.id, data: input.packedData())
    }

    /// Maps a physical fan header to a curve slot (selector 102).
    /// `curveIndex == -1` unmaps the fan and restores automatic control
    /// (the kext calls `setDefaultFanControl`). `fanIndex` must be a real
    /// SuperIO fan header (`0..<getNumberOfFans()`); the kext rejects others
    /// with `kIOReturnBadArgument`.
    @discardableResult
    nonisolated func mapKextFanToCurve(fanIndex: Int, curveIndex: Int) -> kern_return_t {
        // Curve index -1 (Auto) must cross as UInt64 bit pattern, not trap.
        let rawCurve = UInt64(bitPattern: Int64(curveIndex))
        return kernelSetUInt64Status(selector: AMDKextSelector.fanToCurveMap.id, args: [UInt64(fanIndex), rawCurve])
    }

    /// Injects the latest GPU temperature into the kext (selector 103) for GPU-sourced fan curves.
    /// Clamped to [0.0, 120.0] °C. Requires privilege (-amdpnopchk or root).
    ///
    /// The kext converts the incoming scalar by VALUE
    /// (`float t = (float)scalarInput[0]`), so the scalar must carry the
    /// temperature itself. Sending the IEEE-754 bit pattern made every
    /// value decode as ~1e9 and clamp to 120 °C, pinning GPU-sourced fan
    /// curves at max PWM. Must stay in sync with AMDRyzenCPUPMUserClient.cpp case 103.
    @discardableResult
    nonisolated func setKextGPUTemp(_ tempC: Float) -> kern_return_t {
        let clamped = max(0.0, min(120.0, tempC))
        var rawValue = UInt64(clamped)   // value conversion, matches kext case 103
        return safeIOConnectCallMethod(AMDKextSelector.gpuTempWrite.id, &rawValue, 1, nil, 0, nil, nil, nil, nil)
    }

    @discardableResult
    nonisolated func setCurveOptimizerOffset(core: UInt8, offset: Int8) -> kern_return_t {
        let clamped = AMDCurveOptimizer.clamp(Int(offset))
        let rawOffset = UInt64(bitPattern: Int64(clamped))
        var input: [UInt64] = [UInt64(core), rawOffset]
        return safeIOConnectCallMethod( AMDKextSelector.curveOptimizerWrite.id, &input, 2, nil, 0, nil, nil, nil, nil)
    }

    // MARK: — S4: Precision Boost Overdrive limits + scalar (Vermeer)

    /// Read-only PBO limits cache — the last values successfully programmed
    /// this boot (0 = never set). Nil when the kext is pre-1.24 (selector
    /// unsupported) or the connection is down.
    nonisolated func getPBOLimits() -> (pptMilliwatts: UInt64, tdcMilliamps: UInt64, edcMilliamps: UInt64)? {
        var output: [UInt64] = [0, 0, 0]
        var outputCount: UInt32 = 3
        let res = safeIOConnectCallMethod(AMDKextSelector.pboLimitsRead.id, nil, 0, nil, 0,
                                          &output, &outputCount, nil, nil)
        guard res == KERN_SUCCESS, outputCount >= 3 else { return nil }
        return (output[0], output[1], output[2])
    }

    /// Read-only PBO scalar cache in %×100 (200 = 2x; 0 = never set).
    nonisolated func getPBOScalar() -> UInt64? {
        var output: [UInt64] = [0]
        var outputCount: UInt32 = 1
        let res = safeIOConnectCallMethod(AMDKextSelector.pboScalarRead.id, nil, 0, nil, 0,
                                          &output, &outputCount, nil, nil)
        guard res == KERN_SUCCESS, outputCount >= 1 else { return nil }
        return output[0]
    }

    /// Program PPT/TDC/EDC in one call — the kext applies all three SMU writes
    /// under its control lock and aborts on the first failure, so a `success`
    /// return never leaves a half-applied set. Values are clamped to the kext's
    /// hard envelope (1…500 W/A) before submission.
    @discardableResult
    nonisolated func setPBOLimits(pptMilliwatts: Int, tdcMilliamps: Int, edcMilliamps: Int) -> kern_return_t {
        let clamped = AMDPBOLimits.clampTriple(ppt: pptMilliwatts, tdc: tdcMilliamps, edc: edcMilliamps)
        var input: [UInt64] = [UInt64(clamped.ppt), UInt64(clamped.tdc), UInt64(clamped.edc)]
        return safeIOConnectCallMethod(AMDKextSelector.pboLimitsWrite.id, &input, 3, nil, 0, nil, nil, nil, nil)
    }

    /// Program the PBO scalar in %×100 (100…1000 → 1x…10x).
    @discardableResult
    nonisolated func setPBOScalar(percentX100: Int) -> kern_return_t {
        let clamped = AMDPBOLimits.clampScalar(percentX100)
        var input: [UInt64] = [UInt64(clamped)]
        return safeIOConnectCallMethod(AMDKextSelector.pboScalarWrite.id, &input, 1, nil, 0, nil, nil, nil, nil)
    }

    // MARK: — S5: SMU boost telemetry (Vermeer read commands, selector 43)

    /// Read the kext's cached boost telemetry snapshot: max boost frequency in
    /// MHz (RSMU `GetMaxFrequency` 0x6E) and the raw `GetFastestCoreOfSocket`
    /// (0x59) word for `AMDSmuBoost.decodeFastestCore`. The kext refreshes
    /// these from its command-gate timer — this call never touches the SMU.
    /// Returns nil when the kext is pre-1.25 (selector unsupported), the
    /// connection is down, or the timer has not populated the caches yet.
    nonisolated func getBoostTelemetry() -> (maxBoostFreqMHz: UInt32, fastestCoreRaw: UInt32)? {
        var output: [UInt64] = [0, 0, 0]
        var outputCount: UInt32 = 3
        let res = safeIOConnectCallMethod(AMDKextSelector.boostTelemetry.id, nil, 0, nil, 0,
                                          &output, &outputCount, nil, nil)
        guard res == KERN_SUCCESS, outputCount >= 3, output[2] == 1 else { return nil }
        return (UInt32(truncatingIfNeeded: output[0]),
                UInt32(truncatingIfNeeded: output[1]))
    }

    // MARK: — S6: cHTC limit + ProcessorParameters (Vermeer SMU, selectors 44-46)

    /// Read the kext's cached `GetProcessorParameters` (0x6F) bitfield: bit 0
    /// IsOverclockable, bit 1 PBO support (decode in `AMDSmuParameters`).
    /// Returns nil when the kext is pre-1.26 (selector unsupported), the
    /// connection is down, or the kext timer has not read the command yet.
    nonisolated func getProcessorParameters() -> (raw: UInt32, polled: Bool)? {
        var output: [UInt64] = [0, 0]
        var outputCount: UInt32 = 2
        let res = safeIOConnectCallMethod(AMDKextSelector.processorParametersRead.id, nil, 0, nil, 0,
                                          &output, &outputCount, nil, nil)
        guard res == KERN_SUCCESS, outputCount >= 2 else { return nil }
        return (UInt32(truncatingIfNeeded: output[0]), output[1] == 1)
    }

    /// Read the kext's cHTC limit cache: the last value successfully
    /// programmed via SMU 0x56 this boot in °C (nil when pre-1.26 kext /
    /// connection down / nothing written yet).
    nonisolated func getCHTCLimit() -> UInt32? {
        var output: [UInt64] = [0]
        var outputCount: UInt32 = 1
        let res = safeIOConnectCallMethod(AMDKextSelector.chtcLimitRead.id, nil, 0, nil, 0,
                                          &output, &outputCount, nil, nil)
        guard res == KERN_SUCCESS, outputCount >= 1 else { return nil }
        let value = UInt32(truncatingIfNeeded: output[0])
        return value == 0 ? nil : value
    }

    /// Program the cHTC thermal limit (SMU 0x56) in °C. Values are clamped to
    /// the shared 40…95 °C window before submission; the kext additionally
    /// gates on Vermeer + SMU mailbox and blocks while the package is hot.
    @discardableResult
    nonisolated func setCHTCLimit(celsius: Int) -> kern_return_t {
        let clamped = AMDSmuParameters.clampCHTCCelsius(celsius)
        var input: [UInt64] = [UInt64(clamped)]
        return safeIOConnectCallMethod(AMDKextSelector.chtcLimitWrite.id, &input, 1, nil, 0, nil, nil, nil, nil)
    }

    // MARK: — S7: SMU firmware version + active scalar (selectors 47/48)

    /// Read the kext's cached SMU firmware version word (global 0x02 command,
    /// one-shot in the timer command gate). Returns nil when the kext is
    /// pre-1.27 (selector unsupported), the connection is down, or the timer
    /// has not read the command yet. Decode in `AMDSmuReadback`.
    nonisolated func getSmuVersion() -> (raw: UInt32, polled: Bool)? {
        var output: [UInt64] = [0, 0]
        var outputCount: UInt32 = 2
        let res = safeIOConnectCallMethod(AMDKextSelector.smuVersionRead.id, nil, 0, nil, 0,
                                          &output, &outputCount, nil, nil)
        guard res == KERN_SUCCESS, outputCount >= 2 else { return nil }
        return (UInt32(truncatingIfNeeded: output[0]), output[1] == 1)
    }

    /// Read the kext's cached active PBO scalar word (Vermeer 0x6C, an
    /// IEEE-754 float — what the SMU itself reports, complementing the 0x58
    /// write cache). Returns nil when the kext is pre-1.27, the connection is
    /// down, or the timer has not read the command yet.
    nonisolated func getActivePBOScalar() -> (raw: UInt32, polled: Bool)? {
        var output: [UInt64] = [0, 0]
        var outputCount: UInt32 = 2
        let res = safeIOConnectCallMethod(AMDKextSelector.activeScalarRead.id, nil, 0, nil, 0,
                                          &output, &outputCount, nil, nil)
        guard res == KERN_SUCCESS, outputCount >= 2 else { return nil }
        return (UInt32(truncatingIfNeeded: output[0]), output[1] == 1)
    }

    // MARK: — S8: OC capability + OC mode (selectors 49/50)

    /// Read the kext's OC capability report: whether OC-mode and frequency/
    /// VID commands are accepted on this silicon (Vermeer + SMU mailbox), the
    /// cached ProcessorParameters (0x6F) bitfield for context, the OC-mode
    /// cache state (`AMDOcMode` codes), and — S8.2 — whether frequency
    /// overrides are accepted (slot [3]; 0 on pre-1.29 kexts, which shipped
    /// it reserved), and — kext 3.45.0+ — the OC heat throttle's slots
    /// [4..6] (`AMDOcThermal`; nil while nothing is held and on older kexts).
    /// Returns nil on pre-1.28 kexts or when the connection is down.
    nonisolated func getOcCapability() -> (supported: Bool, procParamsRaw: UInt32, modeCode: UInt64, freqSupported: Bool, thermal: AMDOcThermal?)? {
        var output = [UInt64](repeating: 0, count: 7)
        var outputCount: UInt32 = 7
        let res = safeIOConnectCallMethod(AMDKextSelector.ocCapability.id, nil, 0, nil, 0,
                                          &output, &outputCount, nil, nil)
        guard res == KERN_SUCCESS, outputCount >= 4 else { return nil }
        return (output[0] == 1, UInt32(truncatingIfNeeded: output[1]), output[2], output[3] == 1,
                AMDOcThermal.parse(Array(output.prefix(Int(outputCount)))))
    }

    /// Enable or disable Vermeer OC mode (RSMU 0x5A/0x5B — semantics pinned
    /// by ZenStates-Core, resolving the doc's contradictory rows). When
    /// disabling, `resetScalar` additionally re-programs the PBO scalar to
    /// 1.0 via 0x58 (some SMU firmware does not auto-reset it). Frequency
    /// overrides (0x5C/0x5D) live in S8.2's selectors 51/52; VID (0x61)
    /// writes are deliberately not exposed yet.
    @discardableResult
    nonisolated func setOcMode(enable: Bool, resetScalar: Bool) -> kern_return_t {
        guard AMDOcMode.validate(enable: enable, resetScalar: resetScalar) else {
            return kIOReturnBadArgument
        }
        var input: [UInt64] = [enable ? 1 : 0, resetScalar ? 1 : 0]
        return safeIOConnectCallMethod(AMDKextSelector.ocModeWrite.id, &input, 2, nil, 0, nil, nil, nil, nil)
    }

    // MARK: — S8.2: frequency override (selectors 51/52)

    /// Read the kext's frequency-override cache (selector 52): the last
    /// values THIS driver successfully programmed this boot (SMU has no
    /// read-back), plus the kext's start-time CCD count for the per-CCD UI
    /// (0 = probe not ready / no AMD host — callers fall back to their own
    /// estimate). Returns nil on pre-1.29 kexts or when the connection is
    /// Down. Cache only — no SMU traffic.
    nonisolated func getOcFreqCache() -> (allCoresMHz: UInt32,
                                          kextCcdCount: UInt32,
                                          perCcdMHz: [UInt32])? {
        var output = [UInt64](repeating: 0, count: 10)
        var outputCount: UInt32 = 10
        let res = safeIOConnectCallMethod(AMDKextSelector.ocFreqCacheRead.id, nil, 0, nil, 0,
                                          &output, &outputCount, nil, nil)
        guard res == KERN_SUCCESS, outputCount >= 10 else { return nil }
        let perCcd = (0..<8).map { UInt32(truncatingIfNeeded: output[2 + $0]) }
        return (UInt32(truncatingIfNeeded: output[0]),
                UInt32(truncatingIfNeeded: output[1]),
                perCcd)
    }

    /// Program an all-core frequency override via 0x5C (selector 51, mode 0).
    /// App mirrors the kernel clamps first — fail fast in-process. The SMU
    /// still refuses unless this driver enabled OC mode earlier this boot.
    @discardableResult
    nonisolated func setOverclockFreq(allCoresMHz: Int) -> kern_return_t {
        guard let arg = AMDOcFreq.allCoresArg(allCoresMHz) else {
            return kIOReturnBadArgument
        }
        var input: [UInt64] = [0, UInt64(arg)]
        // The kext answers with 8 scalar outputs on the success path; with no
        // room for them the call comes back failed even though the SMU write
        // already ran (same trap forcePMTableCapture documents for selector 57).
        var output = [UInt64](repeating: 0, count: 8)
        var outputCount = UInt32(output.count)
        return safeIOConnectCallMethod(AMDKextSelector.ocFreqWrite.id, &input, 2, nil, 0,
                                       &output, &outputCount, nil, nil)
    }

    /// Program per-CCD frequency overrides via 0x5D (selector 51, mode 1).
    /// `targets` maps CCD index → absolute MHz and must form one contiguous
    /// window [startCcd = min, count = span]. The kext takes plain MHz and
    /// writes 0x5D to every core of each CCD itself. App mirrors the kernel
    /// clamps first — fail fast in-process.
    @discardableResult
    nonisolated func setOverclockFreq(perCcdMHz targets: [Int: Int]) -> kern_return_t {
        guard !targets.isEmpty, targets.count <= AMDOcFreq.maxCcds,
              let startCcd = targets.keys.min(),
              let endCcd = targets.keys.max(),
              endCcd - startCcd + 1 == targets.count,
              endCcd < AMDOcFreq.maxCcds else {
            return kIOReturnBadArgument
        }
        var input = [UInt64](repeating: 0, count: 12)
        input[0] = 1                                  // mode: per-CCD
        for (ccd, mhz) in targets {
            guard ccd >= startCcd, AMDOcFreq.isValidMHz(mhz) else {
                return kIOReturnBadArgument
            }
            input[2 + ccd - startCcd] = UInt64(mhz)
        }
        input[10] = UInt64(startCcd)
        input[11] = UInt64(targets.count)
        // Same 8 scalar outputs as the all-core path (see above).
        var output = [UInt64](repeating: 0, count: 8)
        var outputCount = UInt32(output.count)
        return safeIOConnectCallMethod(AMDKextSelector.ocFreqWrite.id, &input, 12, nil, 0,
                                       &output, &outputCount, nil, nil)
    }

    // MARK: — SMU PM-table plumbing (selectors 56/57)

    typealias PMTableInfo = (versionRaw: UInt32,
                             versionPolled: Bool,
                             sizeBytes: UInt32,
                             dramBase: UInt64,
                             snapshotValid: Bool,
                             snapshotAgeMs: UInt64)

    /// Read the kext's PM-table info (selector 56): version word + polled
    /// flag, documented size for that version (0 = unknown — fail closed),
    /// physical base, snapshot validity and age. Cache only — no SMU
    /// Traffic. Returns nil on pre-1.30 kexts or when the connection
    /// is down.
    nonisolated func getPMTableInfo() -> PMTableInfo? {
        var output = [UInt64](repeating: 0, count: 8)
        var outputCount: UInt32 = 8
        let res = safeIOConnectCallMethod(AMDKextSelector.pmTableInfo.id, nil, 0, nil, 0,
                                          &output, &outputCount, nil, nil)
        guard res == KERN_SUCCESS, outputCount >= 8 else { return nil }
        let base = (UInt64(truncatingIfNeeded: output[4]) << 32) | UInt64(truncatingIfNeeded: output[3])
        return (UInt32(truncatingIfNeeded: output[0]),
                output[1] == 1,
                UInt32(truncatingIfNeeded: output[2]),
                base,
                output[5] == 1,
                output[6])
    }

    /// Read a chunk of the kext's PM-table snapshot (selector 57 op 1).
    /// Returns nil when no snapshot is valid yet, on pre-1.30 kexts, or if
    /// the kext refuses the offset. Cache only — no SMU traffic.
    nonisolated func getPMTableChunk(offset: UInt32, maxBytes: Int = 4096) -> Data? {
        let requestedBytes = min(maxBytes, 4096)
        guard requestedBytes > 0 else { return nil }
        var input: [UInt64] = [1, UInt64(offset)]   // op 1 = read chunk
        var buffer = [UInt8](repeating: 0, count: requestedBytes)
        var size = requestedBytes
        let res = safeIOConnectCallMethod(AMDKextSelector.pmTableRaw.id,
                                          &input, 2, nil, 0,
                                          nil, nil, &buffer, &size)
        guard res == KERN_SUCCESS, size > 0 else { return nil }
        return Data(buffer.prefix(min(size, buffer.count)))
    }

    /// Read the whole snapshot through chunked calls (selector 57 op 1).
    /// Stops when the kext reports fewer bytes than requested (end of table).
    /// `info` saves the selector 56 call when the caller just made it.
    nonisolated func getPMTableSnapshot(info known: PMTableInfo? = nil) -> Data? {
        guard let info = known ?? getPMTableInfo(), info.snapshotValid, info.sizeBytes > 0 else { return nil }
        var out = Data()
        let chunkSize = 4096
        var offset: UInt32 = 0
        while offset < info.sizeBytes {
            guard let chunk = getPMTableChunk(offset: offset, maxBytes: chunkSize), !chunk.isEmpty else {
                return nil
            }
            out.append(chunk)
            offset += UInt32(chunk.count)
            if chunk.count < chunkSize && offset < info.sizeBytes {
                return nil
            }
        }
        guard offset == info.sizeBytes, out.count == Int(info.sizeBytes) else { return nil }
        return out
    }

    /// Force an immediate capture cycle (selector 57 op 2, privileged):
    /// 0x08 once, then 0x05 → 0x06 → read-only map → snapshot. Adds SMU
    /// mailbox traffic on demand — that is why the kext gates it behind
    /// root/`-amdpnopchk`.
    @discardableResult
    nonisolated func forcePMTableCapture() -> kern_return_t {
        var input: [UInt64] = [2]
        // The kext answers with one scalar; with no room for it the call
        // comes back as failed even though the capture ran.
        var output: UInt64 = 0
        var outputCount: UInt32 = 1
        return safeIOConnectCallMethod(AMDKextSelector.pmTableRaw.id, &input, 1, nil, 0, &output, &outputCount, nil, nil)
    }

    /// On-demand mailbox health report (selector 58, privileged — the kext
    /// adds SMU mailbox traffic to answer). Returns the kext's status code:
    /// `KERN_SUCCESS` with a decoded report on 3.34.13+ kexts;
    /// `kIOReturnNotPrivileged` without root/`-amdpnopchk`;
    /// `kIOReturnUnsupported` on older kexts; nil-report + `KERN_RETURN_MAX`
    /// style failures keep the raw code for the caller. A wrong wire size is
    /// a contract break and decodes to nothing (fail closed).
    nonisolated func getMailboxDiagnostics() -> (report: AMDSmuDiagnostics.Report?, status: kern_return_t) {
        var buffer = [UInt8](repeating: 0, count: AMDSmuDiagnostics.wireByteCount)
        var size = AMDSmuDiagnostics.wireByteCount
        let res = safeIOConnectCallMethod(AMDKextSelector.smuDiagnostics.id,
                                          nil, 0, nil, 0,
                                          nil, nil, &buffer, &size)
        guard res == KERN_SUCCESS else { return (nil, res) }
        return (AMDSmuDiagnostics.decode(Data(buffer.prefix(size))), KERN_SUCCESS)
    }
}

/// Which IOConnectCallMethod results make the connection suspect. The
/// watchdog acts only after five in a row, and only when a probe fails too,
/// so a normal kext answer that shares a code never reopens a live handle.
enum KextTransportHealth {
    /// MACH_SEND_* failures: the message never reached the user client.
    private static let machSendFailures: ClosedRange<kern_return_t> =
        kern_return_t(MACH_SEND_INVALID_DATA)...0x1000_00FF

    /// - Parameter serviceMatches: whether the kext service is still in the
    ///   registry. `kIOReturnNoDevice` is the kext's ordinary "no such
    ///   device" answer (a board without a Super I/O), and the app's own
    ///   answer for a closed handle; it is suspect only while the service
    ///   still matches.
    static func isSuspectFailure(_ kr: kern_return_t, serviceMatches: Bool) -> Bool {
        switch kr {
        case kIOReturnNoDevice:
            return serviceMatches
        case kIOReturnNotReady, kIOReturnNotResponding, kIOReturnNotAttached,
             kern_return_t(MIG_SERVER_DIED):
            // NotReady: a user client whose provider has stopped.
            return true
        default:
            return machSendFailures.contains(kr)
        }
    }
}
