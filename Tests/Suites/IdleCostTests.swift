// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Combine
import Foundation

/// Work that used to repeat with nobody looking, or once per reader instead
/// of once: the closed panel's readings and the accelerator's statistics.
/// `UIRefreshCostTests` measures what the closed panel costs; these are the
/// rules behind it.
enum IdleCostTests {
    static func run(_ suite: TestSuite) {
        panelFeed(suite)
        panelViewsUseTheFeed(suite)
        sharedStatistics(suite)
        mainAccelerator(suite)
    }

    // MARK: The panel's readings

    private static func snapshot(cpu: Double) -> SystemSnapshot {
        var snapshot = SystemSnapshot()
        snapshot.cpuUsage = cpu
        return snapshot
    }

    private static func panelFeed(_ suite: TestSuite) {
        let wasHarness = SystemMonitor.harnessMode
        SystemMonitor.harnessMode = true
        defer {
            SystemMonitor.shared.harnessPublish(SystemSnapshot())
            SystemMonitor.harnessMode = wasHarness
        }
        let monitor = SystemMonitor.shared
        monitor.harnessPublish(snapshot(cpu: 0.1))
        let feed = PanelMonitorFeed(monitor: monitor)
        var updates = 0
        let count = feed.objectWillChange.sink { updates += 1 }
        defer { count.cancel() }

        for step in 1...5 { monitor.harnessPublish(snapshot(cpu: Double(step) / 10)) }
        suite.expect(updates == 0 && !feed.isLive, "a closed panel hears none of five ticks (\(updates))")

        feed.surfaceShown()
        suite.expect(updates == 1 && feed.snapshot.cpuUsage == 0.5,
                     "opening it brings the latest readings at once, in one update (\(updates))")
        monitor.harnessPublish(snapshot(cpu: 0.6))
        suite.expect(updates == 2 && feed.snapshot.cpuUsage == 0.6, "an open panel follows each tick once (\(updates))")

        feed.surfaceShown()
        suite.expect(updates == 2, "a second surface finds the readings already current")
        feed.surfaceHidden()
        monitor.harnessPublish(snapshot(cpu: 0.7))
        suite.expect(updates == 3 && feed.isLive, "closing one of two surfaces leaves the other live")
        feed.surfaceHidden()
        monitor.harnessPublish(snapshot(cpu: 0.8))
        suite.expect(updates == 3 && !feed.isLive && feed.snapshot.cpuUsage == 0.7,
                     "closing the last one stops the updates")
        feed.surfaceHidden()
        feed.surfaceShown()
        suite.expect(feed.isLive && feed.snapshot.cpuUsage == 0.8, "one close too many does not keep the next open dark")
        feed.surfaceHidden()
    }

    /// One section that observes the monitor itself brings the whole cost
    /// back, and every host has to say when it is on screen.
    private static func panelViewsUseTheFeed(_ suite: TestSuite) {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/RyzenStatus", isDirectory: true)
        func text(_ path: String) -> String {
            (try? String(contentsOf: sources.appendingPathComponent(path), encoding: .utf8)) ?? ""
        }
        let panel = sources.appendingPathComponent("UI/MenuPanel", isDirectory: true)
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: panel.path)) ?? [])
            .filter { $0.hasSuffix(".swift") }
        suite.expect(files.count > 20, "the panel's sources are found (\(files.count))")
        let direct = files.filter { file in
            let source = text("UI/MenuPanel/" + file)
            return source.contains("ObservedObject private var monitor = SystemMonitor.shared")
                || source.contains("SystemMonitor.shared.$snapshot")
                || source.contains("monitor: SystemMonitor\n")
        }
        suite.expect(direct.isEmpty, "no panel view follows the monitor past the feed: \(direct.sorted())")

        let island = text("UI/Notch/NotchView.swift")
        suite.expect(island.contains("MenuPanelView(notchSize: pageSize).showsPanelReadings()")
                     && island.contains("MetricDetailView(kind: metric).showsPanelReadings()"),
                     "the island's panel and metric pages turn the readings on")
        suite.expect(text("UI/Onboarding/OnboardingView.swift").contains(".showsPanelReadings()"),
                     "so does onboarding's preview")
        let delegate = text("App/AppDelegate.swift")
        if let shown = delegate.range(of: "setPopoverReadsMonitor(true)"),
           let presented = delegate.range(of: "popover.show(relativeTo", range: shown.upperBound..<delegate.endIndex) {
            suite.expect(delegate.distance(from: shown.upperBound, to: presented.lowerBound) < 20,
                         "the popover gets its readings right before it lays out")
        } else {
            suite.expect(false, "the popover turns the readings on before it shows")
        }
    }

    // MARK: The accelerator's statistics

    private static func service(_ name: String, x6000: Bool, card: UInt64? = nil) -> AcceleratorStatistics.Service {
        AcceleratorStatistics.Service(isRadeonX6000: x6000, card: card.map { (deviceID: 0x73BF, entryID: $0) },
                                      statistics: ["name": name])
    }

    private static func sharedStatistics(_ suite: TestSuite) {
        var reads = 0
        let shared = AcceleratorStatistics(read: {
            reads += 1
            return [service("read \(reads)", x6000: true, card: 1)]
        })
        func name(at now: TimeInterval) -> String? { shared.current(now: now).first?.statistics["name"] as? String }
        // A tick: the accelerator cache and the per-card readings, a moment apart.
        suite.expect(name(at: 100) == "read 1" && name(at: 100.02) == "read 1" && reads == 1,
                     "two readers in one tick share one registry read (\(reads))")
        suite.expect(name(at: 100.5) == "read 2" && reads == 2, "the shortest reader interval still gets new numbers")
        suite.expect(name(at: 101.5) == "read 3" && reads == 3, "so does the next tick")
        suite.expect(name(at: 101.49) == "read 3" && reads == 3,
                     "a reader that took the time just before another one's read shares it")

        // Many threads at one moment.
        DispatchQueue.concurrentPerform(iterations: 16) { _ in _ = shared.current(now: 200) }
        suite.expect(reads == 4, "sixteen threads at once make one read (\(reads - 3))")

        var empty = 0
        let none = AcceleratorStatistics(read: { empty += 1; return [] })
        for _ in 0..<3 { suite.expect(none.current(now: 5).isEmpty, "no accelerator reads as none") }
        suite.expect(empty == 1, "a Mac without one is not walked again at once")
    }

    private static func mainAccelerator(_ suite: TestSuite) {
        func name(_ services: [AcceleratorStatistics.Service]) -> String? {
            AcceleratorStatistics.main(of: services)?.statistics["name"] as? String
        }
        let intel = service("intel", x6000: false), navi = service("navi", x6000: true, card: 1)
        let second = service("navi 2", x6000: true, card: 2), polaris = service("polaris", x6000: false, card: 3)
        suite.expect(name([intel, navi, second]) == "navi", "the first RX 6000 goes before an earlier iGPU")
        suite.expect(name([intel, polaris]) == "intel", "without one, the registry's order stands")
        suite.expect(name([]) == nil, "nothing gives nothing")
    }
}
