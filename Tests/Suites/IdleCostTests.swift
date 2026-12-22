// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Combine
import Foundation

/// Work that used to repeat with nobody looking: the closed panel's readings.
/// `UIRefreshCostTests` measures what the closed panel costs; these are the
/// rules behind it.
enum IdleCostTests {
    static func run(_ suite: TestSuite) {
        panelFeed(suite)
        panelViewsUseTheFeed(suite)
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
}
