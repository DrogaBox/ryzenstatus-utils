// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Combine
import SwiftUI

/// The monitor's snapshot for the sections of the menu panel, delivered only
/// while a surface that shows them is on screen.
///
/// Closing a popover orders its window out and nothing more: the SwiftUI
/// content stays alive, gets no `onDisappear`, and keeps following whatever
/// it observes. A section that observed `SystemMonitor` directly was laid out
/// and drawn again on every tick of the menu bar's sampling, all day, in a
/// window nobody saw, and its per-tick work (process lists, addresses,
/// network volumes) ran along.
///
/// Every surface that hosts these sections says when it is on screen: the
/// popover and the detached window through the app delegate, the island and
/// onboarding through `showsPanelReadings()`. The first one to show gets the
/// latest snapshot before it lays out, so an opening panel never flashes the
/// readings it closed with. Main thread only, like the monitor's snapshot.
final class PanelMonitorFeed: ObservableObject {
    static let shared = PanelMonitorFeed()

    @Published private(set) var snapshot: SystemSnapshot

    /// Sent before the first snapshot of an opening that comes after a pause
    /// longer than `keepsListsFor`. The sections drop their process lists on
    /// it: nothing refreshed them meanwhile, and measuring again takes from a
    /// moment to several seconds, with the old names and rates on screen.
    let resumedAfterPause = PassthroughSubject<Void, Never>()
    /// A quick reopen keeps the lists.
    static let keepsListsFor: TimeInterval = 10

    private let monitor: SystemMonitor
    private var surfaces = 0
    private var pausedAt: Date?
    private var subscription: AnyCancellable?

    init(monitor: SystemMonitor = .shared) {
        self.monitor = monitor
        snapshot = monitor.snapshot
    }

    /// Whether anything on screen shows the sections right now.
    var isLive: Bool { subscription != nil }

    /// A surface is about to show the sections. Paired with `surfaceHidden`.
    func surfaceShown(now: Date = Date()) {
        surfaces += 1
        guard subscription == nil else { return }
        if let pausedAt, now.timeIntervalSince(pausedAt) > Self.keepsListsFor { resumedAfterPause.send() }
        // What changed while nothing showed it is not news to animate.
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { snapshot = monitor.snapshot }
        // The monitor publishes on the main thread; the feed follows it in the
        // same pass. The value the subscription starts with was just taken.
        subscription = monitor.$snapshot.dropFirst().sink { [weak self] in self?.snapshot = $0 }
    }

    func surfaceHidden(now: Date = Date()) {
        surfaces = max(0, surfaces - 1)
        guard surfaces == 0, subscription != nil else { return }
        subscription = nil
        pausedAt = now
    }
}

extension View {
    /// Keeps the panel's readings coming while this view is part of a surface
    /// that removes it when it closes (the island, onboarding).
    func showsPanelReadings() -> some View {
        onAppear { PanelMonitorFeed.shared.surfaceShown() }
            .onDisappear { PanelMonitorFeed.shared.surfaceHidden() }
    }
}
