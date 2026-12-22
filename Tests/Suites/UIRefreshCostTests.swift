// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import Darwin
import SwiftUI

/// What the monitor views cost while they are open: the real menu panel
/// sections and the Settings sensor list, hosted in a window placed beyond
/// every display and fed a new snapshot every second, as the monitor does
/// at its default interval. Nothing reaches the screen and nothing reads the
/// hardware: `SystemMonitor.harnessMode` keeps the sampler off.
///
/// It runs in a child copy of this binary, under a sandbox that refuses the
/// processor kext's user client and any outbound network connection. Opening
/// that client and closing it again hands the fans back to the BIOS, so the
/// views are never hosted in a process that could open it. The child proves
/// the sandbox is in force before it builds a single view.
///
/// `metrics-tests --ui-refresh-cost [--seconds N] [--scenarios a,b]` prints
/// one `UICOST` line per scenario; the suite runs it and checks the numbers.
enum UIRefreshCostTests {
    static let childFlag = "--ui-refresh-cost"

    /// The scenarios the child knows, in the order the suite runs them. The
    /// sensor page keeps working after its window is ordered out, so whatever
    /// runs behind it in the same process is charged for it: it goes last.
    static let scenarios = ["system", "closed", "network", "disk", "sensors"]

    /// Main run loop wakes per published snapshot, at most. A page that only
    /// redraws when a snapshot lands measures 9 to 16 wakes per tick here
    /// (the publish, the Core Animation commit, AppKit layout and the
    /// Sensors page's own SMC sweep). An animation started by every tick
    /// redraws each display frame instead, hundreds of wakes per second, so
    /// the budget catches it with room to spare for slower machines.
    static let maxMainWakesPerTick = 30.0

    /// What the System section may cost after its window closed, as a share of
    /// what it costs on screen. Each alone in its process, two runs of 15 s on
    /// a Ryzen 9 5900XT: 9.8 and 9.5 ms of CPU per second open, 0.24 and 0.26
    /// closed (3 %), and 9.9 and 9.7 closed with the feed left on. An empty
    /// window takes 0.19.
    static let maxClosedShare = 0.2

    static let sandboxProfile = """
    (version 1)
    (allow default)
    (deny iokit-open (iokit-user-client-class "AMDRyzenCPUPMUserClient"))
    (deny network-outbound (remote ip))
    """

    struct Result {
        var scenario: String
        var seconds: Double
        var ticks: Int
        var cpuMillisecondsPerSecond: Double
        var mainWakesPerSecond: Double
        var processWakesPerSecond: Double

        var mainWakesPerTick: Double { ticks > 0 ? mainWakesPerSecond * seconds / Double(ticks) : .infinity }

        var line: String {
            String(format: "UICOST scenario=%@ seconds=%.1f ticks=%d cpu_ms_per_s=%.2f main_wakes_per_s=%.2f proc_wakes_per_s=%.2f",
                   scenario, seconds, ticks, cpuMillisecondsPerSecond, mainWakesPerSecond, processWakesPerSecond)
        }

        init(scenario: String, seconds: Double, ticks: Int, cpu: Double, mainWakes: Double, processWakes: Double) {
            self.scenario = scenario
            self.seconds = seconds
            self.ticks = ticks
            cpuMillisecondsPerSecond = cpu
            mainWakesPerSecond = mainWakes
            processWakesPerSecond = processWakes
        }

        init?(line: String) {
            guard line.hasPrefix("UICOST ") else { return nil }
            var fields: [String: String] = [:]
            for pair in line.dropFirst(7).split(separator: " ") {
                let parts = pair.split(separator: "=", maxSplits: 1)
                if parts.count == 2 { fields[String(parts[0])] = String(parts[1]) }
            }
            guard let scenario = fields["scenario"],
                  let seconds = fields["seconds"].flatMap(Double.init),
                  let ticks = fields["ticks"].flatMap(Int.init),
                  let cpu = fields["cpu_ms_per_s"].flatMap(Double.init),
                  let main = fields["main_wakes_per_s"].flatMap(Double.init),
                  let process = fields["proc_wakes_per_s"].flatMap(Double.init) else { return nil }
            self.init(scenario: scenario, seconds: seconds, ticks: ticks, cpu: cpu, mainWakes: main, processWakes: process)
        }
    }

    // MARK: - Suite (parent)

    static func run(_ suite: TestSuite) {
        let sample = Result(scenario: "system", seconds: 6, ticks: 6, cpu: 1.5, mainWakes: 3, processWakes: 4)
        let parsed = Result(line: sample.line)
        suite.expect(parsed?.scenario == "system" && parsed?.ticks == 6 && parsed?.mainWakesPerTick == 3,
                     "a UICOST line reads back as the result it printed")

        let sandbox = "/usr/bin/sandbox-exec"
        guard FileManager.default.isExecutableFile(atPath: sandbox) else {
            // Never host the views outside the sandbox.
            suite.expect(true, "no sandbox-exec here: the view cost run is skipped")
            print("  UIRefreshCost: sandbox-exec missing, skipped")
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: sandbox)
        process.arguments = ["-p", sandboxProfile, CommandLine.arguments[0], childFlag, "--seconds", "5"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            suite.expect(false, "the view cost child starts: \(error)")
            return
        }
        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        process.waitUntilExit()
        suite.expect(process.terminationStatus == 0,
                     "the view cost child finishes cleanly (status \(process.terminationStatus)): \(output.suffix(400))")
        let results = output.split(separator: "\n").compactMap { Result(line: String($0)) }
        for scenario in scenarios {
            guard let result = results.first(where: { $0.scenario == scenario }) else {
                suite.expect(false, "the view cost child reports the \(scenario) scenario")
                continue
            }
            print("  \(result.line)")
            suite.expect(result.ticks >= 4, "\(scenario): the child published a snapshot every second (\(result.ticks))")
            suite.expect(result.mainWakesPerTick <= maxMainWakesPerTick,
                         "\(scenario): a monitor tick wakes the main run loop a few times, not every display frame (\(String(format: "%.1f", result.mainWakesPerTick)) per tick)")
        }
        // The menu panel's popover keeps its views when it closes, and the
        // menu bar keeps the monitor ticking behind it all day.
        if let open = results.first(where: { $0.scenario == "system" }),
           let closed = results.first(where: { $0.scenario == "closed" }) {
            let share = closed.cpuMillisecondsPerSecond / max(open.cpuMillisecondsPerSecond, 0.001)
            suite.expect(share <= maxClosedShare,
                         "a closed panel does not follow the monitor (\(String(format: "%.0f", share * 100)) % of the open one's CPU time)")
        }
    }

    // MARK: - Measuring (child)

    static func childMain() -> Never {
        let arguments = CommandLine.arguments
        func value(after flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { return nil }
            return arguments[index + 1]
        }
        let seconds = value(after: "--seconds").flatMap(Double.init) ?? 10
        let wanted = value(after: "--scenarios").map { $0.split(separator: ",").map(String.init) } ?? scenarios

        guard sandboxIsInForce() else {
            print("UICOST-ERROR the sandbox is not in force; refusing to host the views")
            exit(2)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let defaults = UserDefaults.standard
        defaults.register(defaults: Defaults.registeredDefaults)
        defaults.register(defaults: AppFeature.availabilityDefaults)
        SystemMonitor.harnessMode = true
        // Pages run their live work (the sensor list's 1 s SMC sweep) only in
        // a visible Settings window; the offscreen one stands in for it.
        SettingsWindowVisibility.shared.set(true)

        for scenario in wanted {
            guard let result = measure(scenario, seconds: seconds) else {
                print("UICOST-ERROR \(scenario) could not be hosted off screen")
                exit(3)
            }
            print(result.line)
            fflush(stdout)
        }
        exit(0)
    }

    /// The profile denies every outbound IP connection; if one goes through,
    /// the processor kext rule is not in force either.
    private static func sandboxIsInForce() -> Bool {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return true }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(9).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let sent = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sendto(fd, "x", 1, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return sent < 0 && (errno == EPERM || errno == EACCES)
    }

    private struct DetachedPanelTab: View {
        let tab: String
        @State private var height: CGFloat = 0

        var body: some View {
            OverlayScrollView(measuredHeight: $height) {
                Group {
                    switch tab {
                    case "network": NetworkSection(collapsible: false)
                    case "disk": DiskSection(collapsible: false)
                    default: SystemSection(collapsible: false)
                    }
                }
                .frame(width: 308)
            }
            .frame(width: 308, height: 700)
            .padding(12)
        }
    }

    private struct CalibrationView: View {
        @ObservedObject private var monitor = SystemMonitor.shared

        var body: some View {
            let usage = monitor.snapshot.cpuUsage ?? 0
            Text(MetricFormat.percent(usage))
                .contentTransition(.numericText())
                .animation(.easeInOut(duration: 0.8), value: usage)
                .frame(width: 200 * usage + 20, height: 20)
                .background(Color.accentColor)
                .animation(.easeInOut(duration: 0.8), value: usage)
        }
    }

    /// A window AppKit may not pull back onto a display.
    private final class OffscreenWindow: NSWindow {
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    }

    private static func measure(_ scenario: String, seconds: Double) -> Result? {
        let root: AnyView
        let size: NSSize
        switch scenario {
        case "system", "network", "disk":
            // The detached panel window: one tab, as the panel shows it, in
            // the panel's own scroll view that re-measures its height.
            root = AnyView(DetachedPanelTab(tab: scenario))
            size = NSSize(width: 332, height: 760)
        case "closed", "closed-following":
            // The menu panel after its popover closed: the same views in a
            // window that was ordered out. `closed-following`, not in
            // `scenarios`, leaves the feed on, which is what the panel did
            // while its sections observed the monitor directly.
            root = AnyView(DetachedPanelTab(tab: "system"))
            size = NSSize(width: 332, height: 760)
        case "empty":
            // Not in `scenarios`: what the window and AppKit cost on their own.
            root = AnyView(Color.clear)
            size = NSSize(width: 300, height: 200)
        case "calibration":
            // Not in `scenarios`: a value animated on every tick, to show
            // that an offscreen window still runs animations frame by frame.
            root = AnyView(CalibrationView())
            size = NSSize(width: 300, height: 200)
        case "sensors":
            root = AnyView(SensorsView().formStyle(.grouped))
            size = NSSize(width: 620, height: 760)
        default:
            return nil
        }

        let displays = NSScreen.screens.reduce(NSRect.null) { $0.union($1.frame) }
        let origin = NSPoint(x: (displays.isNull ? 0 : displays.maxX) + 10_000, y: 0)
        let window = OffscreenWindow(contentRect: NSRect(origin: origin, size: size),
                                     styleMask: [.titled, .fullSizeContentView],
                                     backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.setFrameOrigin(origin)
        window.contentView = NSHostingView(rootView: root)
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        guard window.screen == nil,
              NSScreen.screens.allSatisfy({ !$0.frame.intersects(window.frame) }) else {
            window.orderOut(nil)
            return nil
        }

        var generator = SnapshotGenerator()
        let monitor = SystemMonitor.shared
        func spin(_ duration: TimeInterval) -> Int {
            var ticks = 0
            let end = Date().addingTimeInterval(duration)
            var next = Date()
            while Date() < end {
                if Date() >= next {
                    monitor.harnessPublish(generator.next())
                    ticks += 1
                    next = next.addingTimeInterval(1)
                }
                RunLoop.main.run(mode: .default, before: min(next, end))
            }
            return ticks
        }

        PanelMonitorFeed.shared.surfaceShown()
        var feedShown = true
        defer { if feedShown { PanelMonitorFeed.shared.surfaceHidden() } }

        _ = spin(3) // first layout, onAppear work, caches

        if scenario.hasPrefix("closed") {
            window.orderOut(nil)
            if scenario == "closed" {
                PanelMonitorFeed.shared.surfaceHidden()
                feedShown = false
            }
            _ = spin(2) // what closing itself sets off
        }

        let wakes = MainRunLoopWakeCounter()
        let cpuBefore = processCPUSeconds()
        let processWakesBefore = processWakeups()
        wakes.count = 0
        let started = Date()
        let ticks = spin(seconds)
        let elapsed = Date().timeIntervalSince(started)
        let cpu = processCPUSeconds() - cpuBefore
        let processWakes = processWakeups() &- processWakesBefore
        let mainWakes = wakes.count
        wakes.invalidate()

        return Result(scenario: scenario, seconds: elapsed, ticks: ticks,
                      cpu: cpu * 1000 / elapsed,
                      mainWakes: Double(mainWakes) / elapsed,
                      processWakes: Double(processWakes) / elapsed)
    }

    private final class MainRunLoopWakeCounter {
        var count = 0
        private var observer: CFRunLoopObserver?

        init() {
            observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue, true, 0) { [weak self] _, _ in
                self?.count += 1
            }
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        }

        func invalidate() {
            if let observer { CFRunLoopObserverInvalidate(observer) }
            observer = nil
        }
    }

    private static func processCPUSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) / 1_000_000 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }

    private static func processWakeups() -> UInt64 {
        var info = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            let raw = UnsafeMutableRawPointer(pointer)
            return proc_pid_rusage(getpid(), RUSAGE_INFO_V4, raw.bindMemory(to: (rusage_info_t?).self, capacity: 1))
        }
        guard status == 0 else { return 0 }
        return info.ri_interrupt_wkups &+ info.ri_pkg_idle_wkups
    }

    /// Readings that move like a busy 16-core desktop's, the same sequence on
    /// every run so two builds see the same numbers.
    struct SnapshotGenerator {
        private var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        private var tick = 0
        private var history: [String: [Double]] = [:]
        private var netDownTotal: UInt64 = 0
        private var netUpTotal: UInt64 = 0

        private mutating func random() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 11) / Double(1 << 53)
        }

        private mutating func push(_ key: String, _ value: Double) -> [Double] {
            var values = history[key] ?? []
            values.append(value)
            if values.count > 120 { values.removeFirst(values.count - 120) }
            history[key] = values
            return values
        }

        mutating func next() -> SystemSnapshot {
            tick += 1
            var s = SystemSnapshot()
            let cpu = 0.08 + 0.3 * random()
            let gpu = 0.02 + 0.2 * random()
            s.cpuUsage = cpu
            s.cpuSystemUsage = cpu * 0.3
            s.gpuUsage = gpu
            s.cpuTemperature = 42 + 12 * random()
            s.gpuTemperature = 40 + 8 * random()
            s.cpuPower = 30 + 40 * random()
            s.gpuPower = 20 + 30 * random()
            s.gpuFreq = 500 + 1500 * random()
            s.gpuFan = 900 + 200 * random()
            s.cpuCoreVoltage = 1.0 + 0.3 * random()
            s.cpuSocVoltage = 1.05
            s.cpuCorePowers = (0..<16).map { _ in 0.5 + 4 * random() }
            s.memoryTotal = 32 << 30
            s.memoryUsed = UInt64(Double(32 << 30) * (0.55 + 0.05 * random()))
            s.memoryAppUsed = UInt64(Double(32 << 30) * (0.35 + 0.05 * random()))
            s.memoryCompressed = 1 << 30
            s.memoryCached = 6 << 30
            s.memorySwapUsed = 0
            s.memoryPressure = .normal
            s.gpuMemoryTotal = 16 << 30
            s.gpuMemoryUsed = UInt64(Double(16 << 30) * (0.2 + 0.05 * random()))
            let down = 2_000 + 400_000 * random()
            let up = 1_000 + 60_000 * random()
            netDownTotal &+= UInt64(down)
            netUpTotal &+= UInt64(up)
            s.netDownBytesPerSec = down
            s.netUpBytesPerSec = up
            s.netTotalDown = netDownTotal
            s.netTotalUp = netUpTotal
            var power = PowerReading()
            power.systemWatts = 120 + 60 * random()
            s.power = power
            let read = 100_000 * random()
            let write = 400_000 * random()
            s.disk = DiskReading(devices: [
                DiskDeviceReading(id: "disk3s1", name: "Macintosh HD", mountPath: "/",
                                  bsdName: "disk3s1", wholeDisk: "disk3", ioCounterID: "disk3", fileSystem: "apfs",
                                  totalBytes: 1_000_000_000_000, freeBytes: 400_000_000_000,
                                  usedBytes: 600_000_000_000, isInternal: true, isRemovable: false, isEjectable: false,
                                  readBytesPerSec: read, writeBytesPerSec: write),
            ])
            s.cpuHistory = push("cpu", cpu)
            s.cpuSystemHistory = push("cpuSys", cpu * 0.3)
            s.gpuHistory = push("gpu", gpu)
            s.memoryHistory = push("mem", 0.57)
            s.memoryAppHistory = push("memApp", 0.37)
            s.netDownHistory = push("down", down)
            s.netUpHistory = push("up", up)
            s.diskReadHistory = push("read", read)
            s.diskWriteHistory = push("write", write)
            s.systemPowerHistory = push("power", power.systemWatts ?? 0)
            s.isKextAvailable = true
            s.numPhysicalCores = 16
            s.cores = (0..<32).map { id in
                CoreSnapshot(id: id, freqMHz: Float(3_000 + 1_800 * random()),
                             loadPct: Float(100 * random() * random()), isLogical: id >= 16,
                             systemPct: Float(10 * random()))
            }
            s.ccdTemperatures = [Float(44 + 10 * random()), Float(41 + 10 * random())]
            let freqs = s.cores.map { Double($0.freqMHz) }
            s.avgCPUFreq = freqs.reduce(0, +) / Double(freqs.count)
            s.peakCPUFreq = freqs.max()
            s.cpuFreqHistory = push("freq", (s.avgCPUFreq ?? 0) / 1000)
            s.gpuDevices = [GPUDeviceSnapshot(id: 0, temperature: s.gpuTemperature ?? 0,
                                              power: s.gpuPower ?? 0, supportsPower: true)]
            return s
        }
    }
}
