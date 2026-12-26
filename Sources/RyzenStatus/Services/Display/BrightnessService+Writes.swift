// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import IOKit.graphics
import ObjectiveC.runtime

/// Writing levels, and dimming in software. On the work queue.
extension BrightnessService {
    func drainPendingLevels() {
        while true {
            stateLock.lock()
            guard let (id, pending) = pendingLevels.first else {
                drainScheduled = false
                stateLock.unlock()
                return
            }
            pendingLevels.removeValue(forKey: id)
            let value = pending.value
            let osdLevel = pending.showOSD ? value : nil
            let route = routes[id]
            let writeGeneration = rebuildGeneration
            if route?.method == .system { systemWritesInFlight.insert(id) }
            stateLock.unlock()
            guard let route else { continue }
            var writeSucceeded = false
            switch route.method {
            case .system:
                writeSucceeded = Self.writeSystemBrightness(value, to: id, smooth: pending.smooth)
            case .ddc:
                guard let service = route.service else { continue }
                if route.extendedDimming {
                    writeSucceeded = writeExtendedBrightness(value, to: id,
                                                             route: route, service: service)
                    break
                }
                let deviceValue = BrightnessSupport.deviceValue(for: value,
                                                                maximum: route.maximum)
                writeSucceeded = writeDDCLuminance(deviceValue, to: id, route: route, service: service)
            case .software:
                writeSucceeded = applySoftwareDim(id, value: value)
            }
            Self.log.log("wrote display \(id) route \(String(describing: route.method), privacy: .public) level \(value) ok \(writeSucceeded)")
            if route.method == .ddc, !writeSucceeded, route.ddcReadable == false,
               let pathKey = route.ddcPathKey, !forcedSoftwarePaths().contains(pathKey) {
                forgetWriteOnlyDDCPath(pathKey)
                DispatchQueue.main.async { [weak self] in
                    self?.refresh(force: true)
                }
            }
            if route.method == .system {
                stateLock.lock()
                if pendingLevels[id] == nil { systemWritesInFlight.remove(id) }
                stateLock.unlock()
            }
            if writeSucceeded, let osdLevel {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.running,
                          UserDefaults.standard.bool(forKey: DefaultsKey.brightnessOSDEnabled) else { return }
                    self.stateLock.lock()
                    let current = self.rebuildGeneration
                    let latestWrite = self.writeSequence
                    self.stateLock.unlock()
                    guard current == writeGeneration,
                          latestWrite == pending.sequence else { return }
                    BrightnessOSD.show(displayID: id, level: osdLevel)
                }
            }
        }
    }

    /// A key step reaches a system display the way the system's own keys do:
    /// the level moves at once and the backlight eases after it, instead of
    /// jumping. The easing call takes a change, measured from
    /// the level the system reports, which is already the end of any ramp
    /// still running. A display that is asleep, refuses the change or does
    /// not land on the level gets the level directly.
    private static func writeSystemBrightness(_ value: Double, to id: CGDirectDisplayID,
                                              smooth: Bool) -> Bool {
        var current: Float = -1
        if smooth, CGDisplayIsAsleep(id) == 0,
           let ease = BrightnessBridge.setBrightnessSmooth, let read = BrightnessBridge.getBrightness,
           read(id, &current) == 0,
           let change = BrightnessSupport.easedBrightnessChange(to: value, from: current),
           ease(id, change) == 0, read(id, &current) == 0,
           BrightnessSupport.easedBrightnessLanded(on: value, reported: current) {
            return true
        }
        return BrightnessBridge.setBrightness?(id, Float(value)) == 0
    }

    /// The monitor stays at its hardware minimum while the lower part of the
    /// slider scales its picture. Restoring the picture before a brighter DDC
    /// write keeps a failed gamma restore from leaving a black screen at high
    /// backlight power.
    private func writeExtendedBrightness(_ value: Double, to id: CGDirectDisplayID,
                                         route: Route, service: CFTypeRef) -> Bool {
        let components = BrightnessSupport.extendedDimmingComponents(for: value)
        if components.picture >= 0.999, dimmedDisplays.contains(id),
           !applySoftwareDim(id, value: 1) { return false }

        let deviceValue = BrightnessSupport.deviceValue(for: components.hardware,
                                                        maximum: route.maximum)
        if route.lastDDCValue != deviceValue {
            guard writeDDCLuminance(deviceValue, to: id, route: route, service: service) else { return false }
            stateLock.lock()
            if routes[id]?.ddcPathKey == route.ddcPathKey,
               routes[id]?.extendedDimming == true {
                routes[id]?.lastDDCValue = deviceValue
            }
            stateLock.unlock()
        }
        return components.picture >= 0.999 || applySoftwareDim(id, value: components.picture)
    }

    private func writeDDCLuminance(_ value: UInt16, to id: CGDirectDisplayID,
                                   route: Route, service: CFTypeRef) -> Bool {
        // A dequeued write can still be waiting for the bus when the user
        // switches to software dimming. Recheck before every physical send.
        let isWanted = {
            guard let path = route.ddcPathKey else { return true }
            return !self.forcedSoftwarePaths().contains(path)
        }
        if let monitor = service as? FramebufferDDC {
            return CGDisplayIsAsleep(id) == 0 && monitor.write(.brightness, value, of: route.maximum, while: isWanted)
        }
        let packet = BrightnessSupport.writePacket(code: BrightnessSupport.luminanceCode, value: value)
        return ddcSend(to: id, service: service, chip: route.chipAddress, packet: packet, whileCurrent: isWanted)
    }

    /// What a monitor on a Radeon says about its contrast, 0...1 with its own
    /// range. A monitor without the control is asked once.
    func monitorContrast(_ service: CFTypeRef, path: String?) -> (level: Double, maximum: UInt16)? {
        guard let monitor = service as? FramebufferDDC, let path, !monitorsWithoutContrast.contains(path) else { return nil }
        switch monitor.read(.contrast) {
        case .value(let current, let maximum) where maximum > 0:
            return (BrightnessSupport.normalized(current: current, maximum: maximum), maximum)
        case .value, .unsupported, .silent:
            monitorsWithoutContrast.insert(path)
            return nil
        case .busy, .asleep, .gone:
            return nil
        }
    }

    /// Moves one monitor's own contrast. As with brightness the slider moves
    /// at once, and a drag folds into one write of the newest value.
    func setContrast(_ value: Double, for id: CGDirectDisplayID) {
        guard value.isFinite, let index = displays.firstIndex(where: { $0.id == id }),
              displays[index].contrast != nil else { return }
        let level = min(max(value, FramebufferDDC.Control.lowestContrast), 1)
        displays[index].contrast = level
        let schedule = stateLock.withLock {
            let idle = pendingContrast.isEmpty
            pendingContrast[id] = level
            return idle
        }
        guard schedule else { return }
        workQueue.async { [weak self] in self?.drainPendingContrast() }
    }

    private func drainPendingContrast() {
        while let (id, level, route) = stateLock.withLock({ () -> (CGDirectDisplayID, Double, Route?)? in
            pendingContrast.first.map { ($0.key, $0.value, routes[$0.key]) }
        }) {
            var written = false
            if let route, let maximum = route.contrastMaximum, let monitor = route.service as? FramebufferDDC,
               CGDisplayIsAsleep(id) == 0 {
                written = monitor.write(.contrast, BrightnessSupport.deviceValue(for: level, maximum: maximum), of: maximum)
            }
            Self.log.log("wrote contrast display \(id) level \(level) ok \(written)")
            // A value set meanwhile is still to be written.
            stateLock.withLock { if pendingContrast[id] == level { pendingContrast[id] = nil } }
        }
    }


    /// Remembers the display's untouched curve, once. While a dim is applied
    /// the live table is a scaled copy of it, and after a reconnection there
    /// is no way to tell a scaled copy from the real thing.
    func captureGammaBaselineIfNeeded(_ id: CGDirectDisplayID) {
        let fingerprint = Self.displayFingerprint(id)
        // A curve is only read while the screen is still showing its own. Once
        // a dim is applied the live curve is a scaled copy, and reading that
        // back would take the dim as the new normal and darken the screen
        // again on every reconnection until it is black. A display this app is
        // not dimming is read again, so a colour profile the user changes, or
        // a warm evening tint, becomes what everything else scales from.
        if gammaBaselines[id]?.fingerprint == fingerprint, dimmedDisplays.contains(id) { return }
        let capacity = 256
        var red = [CGGammaValue](repeating: 0, count: capacity)
        var green = [CGGammaValue](repeating: 0, count: capacity)
        var blue = [CGGammaValue](repeating: 0, count: capacity)
        var sampleCount: UInt32 = 0
        guard CGGetDisplayTransferByTable(id, UInt32(capacity), &red, &green, &blue,
                                          &sampleCount) == .success,
              sampleCount > 0 else { return }
        let count = Int(min(sampleCount, UInt32(capacity)))
        gammaBaselines[id] = GammaTable(red: Array(red.prefix(count)),
                                        green: Array(green.prefix(count)),
                                        blue: Array(blue.prefix(count)),
                                        count: UInt32(count),
                                        fingerprint: fingerprint)
        Self.log.log("captured gamma baseline for display \(id) [\(fingerprint, privacy: .public)], peak \(red[count - 1])")
    }

    @discardableResult
    func applySoftwareDim(_ id: CGDirectDisplayID, value: Double) -> Bool {
        guard let baseline = gammaBaselines[id],
              baseline.fingerprint == Self.displayFingerprint(id) else { return false }
        if value >= 0.999 {
            let restored = CGSetDisplayTransferByTable(id, baseline.count, baseline.red,
                                                       baseline.green, baseline.blue) == .success
            if restored { dimmedDisplays.remove(id) }
            return restored
        }
        let factor = BrightnessSupport.softwareDimFactor(for: value)
        let red = BrightnessSupport.scaledGammaTable(baseline.red, factor: factor)
        let green = BrightnessSupport.scaledGammaTable(baseline.green, factor: factor)
        let blue = BrightnessSupport.scaledGammaTable(baseline.blue, factor: factor)
        let applied = CGSetDisplayTransferByTable(id, baseline.count, red, green, blue) == .success
        if applied { dimmedDisplays.insert(id) }
        return applied
    }
}
