// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Combine
import Foundation

/// One or two facts of the monitor's snapshot for a view that needs no more.
/// `SystemMonitor` publishes a whole snapshot every tick, and a view that
/// observes it is rebuilt every tick with everything under it. A slice
/// republishes only when its projected value changes, so a large view can
/// depend on, say, "the kext reports GPU devices" without redrawing each
/// second.
final class SystemMonitorSlice<Value: Equatable>: ObservableObject {
    @Published private(set) var value: Value
    private var subscription: AnyCancellable?

    init(_ monitor: SystemMonitor = .shared, _ project: @escaping (SystemSnapshot) -> Value) {
        value = project(monitor.snapshot)
        // The monitor publishes on the main thread; the slice follows it in
        // the same pass, so a view reading both never sees them disagree.
        subscription = monitor.$snapshot
            .map(project)
            .sink { [weak self] next in
                guard let self, next != self.value else { return }
                self.value = next
            }
    }
}
