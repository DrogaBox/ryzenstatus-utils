// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Accelerate
import AppKit
import Darwin

/// The volume, balance and mute of one app.
extension AppVolumeMixer {
    /// A value the UI would round to 100% counts as unity.
    func isUnity(_ volume: Double) -> Bool { MixerRoutingSupport.isUnity(volume) }

    func canResetVolume(for app: MixerApp) -> Bool {
        guard !app.isBypassed else { return false }
        return !isUnity(app.volume) || (engines[app.id] != nil && !appNeedsEngine(app))
    }

    func resetVolume(for app: MixerApp) {
        setVolume(1, for: app, keepingUnityTap: false)
    }

    func setVolume(_ volume: Double, for app: MixerApp, keepingUnityTap: Bool = true) {
        guard !app.isBypassed else { return }
        engineRecovery.clear(app.id)
        let clamped = Defaults.sanitizedAppVolume(volume)
        persistVolume(clamped, for: app)
        if clamped > 0.001 { lastAudibleVolume[app.id] = clamped }
        var updated = app
        if let index = apps.firstIndex(where: { $0.id == app.id }) {
            apps[index].volume = clamped
            updated = apps[index]
        } else {
            updated.volume = clamped
        }
        applyRouting(for: updated, keepingUnityTap: keepingUnityTap)
        // Changing gain alone cannot revive a stalled aggregate. Check the
        // render path as well, including when the HAL snapshot did not change.
        reconcileEngines(with: apps)
    }

    /// Pans an app between the left and right channels. Centre needs no
    /// engine of its own, so an app at 100% and centre goes back to playing
    /// untouched.
    func setPan(_ pan: Double, for app: MixerApp) {
        guard !app.isBypassed else { return }
        engineRecovery.clear(app.id)
        let clamped = MixerBalance.isCentred(pan) ? 0 : MixerBalance.sanitized(pan)
        persistPan(clamped, for: app)
        var updated = app
        if let index = apps.firstIndex(where: { $0.id == app.id }) {
            apps[index].pan = clamped
            updated = apps[index]
        } else {
            updated.pan = clamped
        }
        applyRouting(for: updated)
        reconcileEngines(with: apps)
    }

    func savedPans() -> [String: Double] {
        (UserDefaults.standard.dictionary(forKey: DefaultsKey.appPans) ?? [:])
            .compactMapValues { ($0 as? NSNumber).map { MixerBalance.sanitized($0.doubleValue) } }
    }

    func persistPan(_ pan: Double, for app: MixerApp) {
        guard let id = app.persistenceID else {
            sessionPans[app.id] = pan == 0 ? nil : pan
            return
        }
        var pans = savedPans()
        pans[id] = pan == 0 ? nil : pan
        if pans.isEmpty {
            UserDefaults.standard.removeObject(forKey: DefaultsKey.appPans)
        } else {
            UserDefaults.standard.set(pans, forKey: DefaultsKey.appPans)
        }
    }

    func toggleMute(_ app: MixerApp) {
        if app.volume > 0.001 {
            lastAudibleVolume[app.id] = app.volume
            setVolume(0, for: app)
        } else {
            setVolume(lastAudibleVolume[app.id] ?? 1, for: app)
        }
    }
}
