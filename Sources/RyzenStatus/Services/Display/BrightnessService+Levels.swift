// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import IOKit.graphics
import ObjectiveC.runtime

/// Setting the brightness of a display.
extension BrightnessService {
    /// Moves one display's brightness. The published value updates on the
    /// spot for a responsive slider; the hardware write happens on the work
    /// queue, and a drag folds into one write of the newest value. A key
    /// step passes `smooth`, so a system display eases into it.
    func setBrightness(_ value: Double, for id: CGDirectDisplayID,
                       showOSD: Bool = false, smooth: Bool = false) {
        guard value.isFinite else { return }
        let clamped = min(max(value, 0), 1)
        let shownInNotch = NotchService.shared.showBrightness(clamped)
        if let index = displays.firstIndex(where: { $0.id == id }),
           displays[index].brightness != clamped {
            displays[index].brightness = clamped
        }
        stateLock.lock()
        writeSequence &+= 1
        pendingLevels[id] = PendingWrite(value: clamped,
                                         showOSD: showOSD && !shownInNotch,
                                         sequence: writeSequence, smooth: smooth)
        lastApplied[id] = RememberedLevel(value: clamped,
                                          fingerprint: Self.displayFingerprint(id))
        levelKnownAt[id] = Date()
        let schedule = !drainScheduled
        if schedule { drainScheduled = true }
        stateLock.unlock()
        guard schedule else { return }
        workQueue.async { [weak self] in
            self?.drainPendingLevels()
        }
    }
}
