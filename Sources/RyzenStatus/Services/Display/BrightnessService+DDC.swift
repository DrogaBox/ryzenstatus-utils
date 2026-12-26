// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import IOKit.graphics
import ObjectiveC.runtime

/// The monitor's own controls (DDC). On the work queue.
extension BrightnessService {
    /// Holds the standard's 50ms gap between whole commands to one display.
    /// The pauses inside a command are not enough on their own: without this
    /// gap a slider drag chains commands at the write pause, and monitors
    /// exist that answer a stream that fast by dropping their signal until
    /// they are power cycled.
    private func paceDDCCommand(for id: CGDirectDisplayID) {
        let now = DispatchTime.now().uptimeNanoseconds / 1_000
        let delay = BrightnessSupport.ddcCommandDelay(
            nowMicroseconds: now,
            lastCommandEndMicroseconds: ddcCommandEnds[id])
        if delay > 0 { usleep(delay) }
    }

    private func recordDDCCommandEnd(for id: CGDirectDisplayID) {
        ddcCommandEnds[id] = DispatchTime.now().uptimeNanoseconds / 1_000
    }

    func ddcSend(to id: CGDirectDisplayID, service: CFTypeRef, chip: UInt32, packet: @autoclosure () -> [UInt8]?,
                         acceptPartialWrite: Bool = false, once: Bool = false,
                         whileCurrent: () -> Bool = { true }) -> Bool {
        guard !(service is FramebufferDDC), let write = BrightnessBridge.writeI2C else { return false }
        paceDDCCommand(for: id)
        defer { recordDDCCommandEnd(for: id) }
        var success = false
        let retries = once ? 0 : BrightnessSupport.retryAttempts
        let cycles = once ? 1 : BrightnessSupport.writeCycles
        for attempt in 0...retries {
            for _ in 0..<cycles {
                usleep(BrightnessSupport.writePauseMicroseconds)
                guard whileCurrent(), var bytes = packet() else { return acceptPartialWrite && success }
                let accepted = write(service, chip,
                                     BrightnessSupport.dataAddress,
                                     &bytes, UInt32(bytes.count)) == KERN_SUCCESS
                success = accepted || success
            }
            if success { return true }
            if attempt < retries {
                usleep(BrightnessSupport.retryPauseMicroseconds)
            }
        }
        return success
    }

    enum DDCProbe: Equatable {
        case replied(current: UInt16, maximum: UInt16)
        case writeOnly
        case dead
        /// A Radeon's monitor that gave no answer. Unlike a write-only one it
        /// is never written to: some adapters accept what they do not pass on.
        case unavailable(retries: Bool)

        var isUnavailable: Bool { if case .unavailable = self { true } else { false } }

        init(_ answer: FramebufferDDC.Answer) {
            if case .value(let current, let maximum) = answer {
                self = .replied(current: current, maximum: maximum)
            } else {
                self = .unavailable(retries: answer.isWorthAnotherTry)
            }
        }
    }

    func forcedSoftwarePaths() -> Set<String> {
        Set(UserDefaults.standard.stringArray(
            forKey: DefaultsKey.brightnessForcedSoftwarePaths
        ) ?? [])
    }

    func extendedDimmingPaths() -> Set<String> {
        Set(UserDefaults.standard.stringArray(
            forKey: DefaultsKey.brightnessExtendedDimmingPaths
        ) ?? [])
    }

    /// Keeps the ordinary DDC route above the monitor's minimum and adds a
    /// software range below it only for this monitor on this connection.
    func setExtendedDimmingPreferred(_ preferred: Bool, for id: CGDirectDisplayID) {
        stateLock.lock()
        let pathKey = routes[id]?.ddcPathKey
        if pathKey != nil {
            pendingLevels.removeValue(forKey: id)
        }
        if pathKey != nil && !preferred {
            lastApplied[id] = nil
            levelKnownAt[id] = nil
        }
        stateLock.unlock()
        guard let pathKey else { return }
        ddcPendingSteps.removeValue(forKey: id)
        let defaults = UserDefaults.standard
        let stored = defaults.stringArray(forKey: DefaultsKey.brightnessExtendedDimmingPaths) ?? []
        let updated = BrightnessSupport.updatedRememberedPaths(
            stored, path: pathKey, remembered: preferred)
        if updated != stored {
            defaults.set(updated, forKey: DefaultsKey.brightnessExtendedDimmingPaths)
        }
        Self.log.log("display \(id) extended dimming preferred \(preferred)")
        guard !preferred else {
            refresh(force: true)
            return
        }
        workQueue.async { [weak self] in
            guard let self else { return }
            if self.dimmedDisplays.contains(id) {
                self.applySoftwareDim(id, value: 1)
            }
            DispatchQueue.main.async { [weak self] in self?.refresh(force: true) }
        }
    }

    /// Moves one display between the DDC and the gamma route by hand. Clearing
    /// the cached write-only verdict matters as much as the preference itself:
    /// turning the choice back off has to let the channel be probed again
    /// rather than reuse the answer that pinned the display here.
    func setSoftwareDimmingPreferred(_ preferred: Bool, for id: CGDirectDisplayID) {
        stateLock.lock()
        let pathKey = routes[id]?.ddcPathKey
        if pathKey != nil {
            pendingLevels.removeValue(forKey: id)
        }
        stateLock.unlock()
        guard let pathKey else { return }
        ddcPendingSteps.removeValue(forKey: id)
        let defaults = UserDefaults.standard
        let stored = defaults.stringArray(forKey: DefaultsKey.brightnessForcedSoftwarePaths) ?? []
        let updated = BrightnessSupport.updatedRememberedPaths(
            stored, path: pathKey, remembered: preferred)
        if updated != stored {
            defaults.set(updated, forKey: DefaultsKey.brightnessForcedSoftwarePaths)
        }
        forgetWriteOnlyDDCPath(pathKey)
        Self.log.log("display \(id) software dimming preferred \(preferred)")
        guard !preferred else {
            refresh(force: true)
            return
        }
        // Handing the display back to DDC has to hand the picture back with
        // it. The scaled curve belongs to this app, and the level behind it
        // describes the gamma route, not the monitor: left in place they show
        // a dark screen the monitor's own controls cannot explain, and the
        // first write to the panel then dims what is already dimmed. The
        // curve goes back before the rebuild, so the probe reads a display
        // showing its own picture.
        stateLock.lock()
        lastApplied[id] = nil
        levelKnownAt[id] = nil
        stateLock.unlock()
        workQueue.async { [weak self] in
            guard let self else { return }
            self.applySoftwareDim(id, value: 1)
            DispatchQueue.main.async { [weak self] in self?.refresh(force: true) }
        }
    }

    func rememberedPaths(_ key: String) -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
    }

    func writeOnlyDDCPaths() -> Set<String> {
        rememberedPaths(DefaultsKey.brightnessDDCWriteOnlyPaths)
    }

    func rememberPath(_ path: String?, key: String, remembered: Bool) {
        guard let path, !path.isEmpty else { return }
        let defaults = UserDefaults.standard
        let stored = defaults.stringArray(forKey: key) ?? []
        let updated = BrightnessSupport.updatedRememberedPaths(
            stored, path: path, remembered: remembered)
        if updated != stored {
            defaults.set(updated, forKey: key)
        }
    }

    func rememberWriteOnlyDDCPath(_ path: String?) {
        rememberPath(path, key: DefaultsKey.brightnessDDCWriteOnlyPaths, remembered: true)
    }

    func forgetWriteOnlyDDCPath(_ path: String?) {
        rememberPath(path, key: DefaultsKey.brightnessDDCWriteOnlyPaths, remembered: false)
    }

    /// Reads one VCP control while also judging the channel itself: the
    /// request write's own return value is the only reliable signal of a path
    /// that cannot carry DDC at all (HDMI conversions reject every write,
    /// while their reads "succeed" with cached EDID bytes).
    func ddcProbe(_ code: UInt8,
                          for id: CGDirectDisplayID,
                          service: CFTypeRef,
                          chip: UInt32,
                          classifyingChannel: Bool = false,
                          attempts: Int = BrightnessSupport.ddcProbeAttempts(),
                          whileCurrent: () -> Bool = { true }) -> DDCProbe {
        if let monitor = service as? FramebufferDDC {
            guard code == BrightnessSupport.luminanceCode else { return .dead }
            guard CGDisplayIsAsleep(id) == 0 else { return .unavailable(retries: true) }
            return DDCProbe(monitor.read(.brightness, while: whileCurrent))
        }
        guard let write = BrightnessBridge.writeI2C,
              let read = BrightnessBridge.readI2C else { return .dead }
        paceDDCCommand(for: id)
        defer { recordDDCCommandEnd(for: id) }
        var request = BrightnessSupport.readRequestPacket(code: code)
        var writeAccepted = false
        for attempt in 0..<attempts {
            let writeCycles = BrightnessSupport.ddcProbeWriteCycles(
                classifyingChannel: classifyingChannel,
                isFinalAttempt: attempt + 1 == attempts)
            var requestAccepted = false
            for _ in 0..<writeCycles {
                usleep(BrightnessSupport.writePauseMicroseconds)
                guard whileCurrent() else { return .dead }
                if write(service, chip,
                         BrightnessSupport.dataAddress,
                         &request, UInt32(request.count)) == KERN_SUCCESS {
                    requestAccepted = true
                    writeAccepted = true
                }
            }
            usleep(BrightnessSupport.readPauseMicroseconds)
            guard whileCurrent() else { return .dead }
            var reply = [UInt8](repeating: 0, count: BrightnessSupport.replyLength)
            if requestAccepted, read(service, chip, 0,
                    &reply, UInt32(reply.count)) == KERN_SUCCESS,
               let parsed = BrightnessSupport.parseReply(reply, code: code) {
                return .replied(current: parsed.current, maximum: parsed.maximum)
            }
            if attempt + 1 < attempts {
                usleep(BrightnessSupport.retryPauseMicroseconds)
            }
        }
        switch BrightnessSupport.channelOutcome(writeAccepted: writeAccepted, replyParsed: false) {
        case .writeOnly: return .writeOnly
        case .live, .dead: return .dead
        }
    }
}
