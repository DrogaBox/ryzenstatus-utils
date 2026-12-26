// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Accelerate
import AppKit
import Darwin

/// What is remembered, the apps in a call, and the ones hidden from the list.
extension AppVolumeMixer {
    func savedVolumes() -> [String: Double] {
        let raw = UserDefaults.standard.dictionary(forKey: DefaultsKey.appVolumes) ?? [:]
        var sanitized: [String: Double] = [:]
        for (id, value) in raw {
            let number: Double?
            if let value = value as? Double {
                number = value
            } else if let value = value as? NSNumber {
                number = value.doubleValue
            } else {
                number = nil
            }
            guard let number, number.isFinite else { continue }
            sanitized[id] = Defaults.sanitizedAppVolume(number)
        }
        return sanitized
    }

    func savedOutputDeviceUIDs() -> [String: String] {
        let raw = UserDefaults.standard.dictionary(forKey: DefaultsKey.appOutputDevices) ?? [:]
        return Defaults.sanitizedAppOutputDevices(raw)
    }


    func savedCallAppVolumeEnabled() -> Set<String> {
        MixerRoutingSupport.sanitizedCallAppVolumeIDs(
            UserDefaults.standard.stringArray(forKey: DefaultsKey.mixerCallAppVolumeEnabled) ?? [])
    }

    /// Keep the user's volume and output choice for when control is re-enabled.
    /// Invalidate both pending discovery and builds before releasing the live
    /// tap, so an older result cannot put the call back through the mixer.
    func setCallAppVolumeControl(_ enabled: Bool, for app: MixerApp) {
        guard let index = apps.firstIndex(where: { $0.id == app.id }),
              apps[index].supportsVolumeOverride,
              let id = apps[index].persistenceID else { return }
        var allowed = savedCallAppVolumeEnabled()
        if enabled { allowed.insert(id.lowercased()) }
        else { allowed.remove(id.lowercased()) }
        UserDefaults.standard.set(allowed.sorted(), forKey: DefaultsKey.mixerCallAppVolumeEnabled)

        refresh.discardInFlight()
        builds.invalidate(app.id)
        apps[index].isBypassed = !enabled
        apps[index].universalOutputRouteUID = nil
        if enabled {
            apps[index].volume = storedVolume(for: apps[index].identity, saved: savedVolumes()) ?? 1
            applyOutputRoute(to: &apps[index], savedOutputs: savedOutputDeviceUIDs(),
                             availableUIDs: MixerRoutingSupport.routableOutputUIDs(
                                outputDevices.map(\.uid), airPlayConnected: AirPlayRouteManager.isSpeakerConnected),
                             defaultUID: currentOutputDeviceUID)
        } else {
            apps[index].volume = 1
            apps[index].selectedOutputDeviceUID = nil
            apps[index].effectiveOutputDeviceUID = nil
            apps[index].outputDeviceUnavailable = false
        }
        applyRouting(for: apps[index])
        clearPermissionIfNoActiveAdjustments()
        refreshApps()
    }


    /// Takes a row out of the list. Its saved volume and route are kept for
    /// the day it comes back; while hidden the app is never tapped, so it
    /// always plays untouched. The Finder keeps its own preference key, from
    /// the days when it was the only row that could be hidden.
    func hideFromList(_ app: MixerApp) {
        guard let id = app.persistenceID else { return }
        if id == MixerRoutingSupport.finderBundleIdentifier {
            UserDefaults.standard.set(false, forKey: DefaultsKey.mixerShowFinder)
        } else {
            var hidden = savedHiddenApps()
            hidden[id] = app.name
            persistHiddenApps(hidden)
        }
        publishHiddenApps()
        refreshApps()
    }

    /// Puts a hidden app back on the list; its saved volume and route apply
    /// again on the next refresh.
    func showInList(id: String) {
        if id == MixerRoutingSupport.finderBundleIdentifier {
            UserDefaults.standard.set(true, forKey: DefaultsKey.mixerShowFinder)
        } else {
            var hidden = savedHiddenApps()
            hidden.removeValue(forKey: id)
            persistHiddenApps(hidden)
        }
        publishHiddenApps()
        refreshApps()
    }

    func savedHiddenApps() -> [String: String] {
        MixerRoutingSupport.sanitizedHiddenApps(
            UserDefaults.standard.dictionary(forKey: DefaultsKey.mixerHiddenApps) ?? [:])
    }

    private func persistHiddenApps(_ hidden: [String: String]) {
        if hidden.isEmpty {
            UserDefaults.standard.removeObject(forKey: DefaultsKey.mixerHiddenApps)
        } else {
            UserDefaults.standard.set(hidden, forKey: DefaultsKey.mixerHiddenApps)
        }
    }

    /// Rebuilds the published hidden list: the stored map, plus the Finder
    /// while its toggle keeps it out, sorted the same way as the visible rows.
    func publishHiddenApps() {
        var entries = savedHiddenApps().map { MixerHiddenApp(id: $0.key, name: $0.value) }
        if !UserDefaults.standard.bool(forKey: DefaultsKey.mixerShowFinder) {
            let finderID = MixerRoutingSupport.finderBundleIdentifier
            let name = NSRunningApplication.runningApplications(withBundleIdentifier: finderID)
                .first?.localizedName ?? "Finder"
            entries.append(MixerHiddenApp(id: finderID, name: name))
        }
        entries.sort {
            MixerRoutingSupport.displayOrderedBefore(name: $0.name, id: $0.id,
                                                     otherName: $1.name, otherID: $1.id)
        }
        if hiddenApps != entries { hiddenApps = entries }
    }

    /// The volume of a row: from disk when the row has a key to save under,
    /// otherwise from this session only. Static so a refresh pass can resolve
    /// rows off the main thread from copies of the session maps.
    static func storedVolume(for identity: MixerRowIdentity,
                                     saved: [String: Double],
                                     session: [String: Double]) -> Double? {
        guard let key = identity.persistenceID else { return session[identity.rowID] }
        return saved[key]
    }

    static func storedRoute(for identity: MixerRowIdentity,
                                    saved: [String: String],
                                    session: [String: String]) -> String? {
        guard let key = identity.persistenceID else { return session[identity.rowID] }
        return saved[key]
    }

    func storedVolume(for identity: MixerRowIdentity, saved: [String: Double]) -> Double? {
        Self.storedVolume(for: identity, saved: saved, session: sessionVolumes)
    }

    func storedRoute(for identity: MixerRowIdentity, saved: [String: String]) -> String? {
        Self.storedRoute(for: identity, saved: saved, session: sessionRoutes)
    }

    /// Main thread. A refresh pass resolves volumes from the copy it captured
    /// when it was requested, and `setVolume` can write while the pass is still
    /// reading the HAL. Resolving them again at publish time keeps that newer
    /// write from being reverted; everything else in a row stays as read.
    func applyingCurrentVolumes(to rows: [MixerApp]) -> [MixerApp] {
        let saved = savedVolumes()
        // The pass reads no pans from the HAL; each row takes the one saved for it.
        let pans = savedPans()
        let effects = MixerEffects.shared
        return rows.map { row in
            var row = row
            row.volume = row.isBypassed ? 1 : (storedVolume(for: row.identity, saved: saved) ?? 1)
            row.pan = row.isBypassed ? 0 : (row.persistenceID.map { pans[$0] } ?? sessionPans[row.id]) ?? 0
            row.hasEffects = !row.isBypassed && effects.hasEffects(row)
            return row
        }
    }

    /// The probe on what an app's engine plays, when it has an engine that
    /// can be measured. The level meters read it in place of a tap.
    func outputProbe(for id: String) -> MixerOutputProbe? { engines[id]?.outputProbe }

    /// An app gained its first effect or lost its last: it may now need an
    /// engine, or no longer need one.
    func effectsChanged() {
        let next = applyingCurrentVolumes(to: apps)
        if next != apps { apps = next }
        reconcileEngines(with: apps)
    }

    func persistVolume(_ volume: Double, for app: MixerApp) {
        guard let id = app.persistenceID else {
            // Neither a bundle id nor a display name: nothing stable to write
            // down. The slider still works while the app runs.
            if isUnity(volume) {
                sessionVolumes.removeValue(forKey: app.id)
            } else {
                sessionVolumes[app.id] = volume
            }
            return
        }
        var volumes = savedVolumes()
        if isUnity(volume) {
            volumes.removeValue(forKey: id)
        } else {
            volumes[id] = volume
        }
        UserDefaults.standard.set(volumes, forKey: DefaultsKey.appVolumes)
    }

    func persistOutputDeviceUID(_ uid: String?, for app: MixerApp) {
        guard let id = app.persistenceID else {
            if let uid {
                sessionRoutes[app.id] = uid
            } else {
                sessionRoutes.removeValue(forKey: app.id)
            }
            return
        }
        var routes = savedOutputDeviceUIDs()
        if let uid {
            routes[id] = uid
        } else {
            routes.removeValue(forKey: id)
        }
        UserDefaults.standard.set(routes, forKey: DefaultsKey.appOutputDevices)
    }

    func persistOutputDeviceUIDs(_ routes: [String: String]) {
        if routes.isEmpty {
            UserDefaults.standard.removeObject(forKey: DefaultsKey.appOutputDevices)
        } else {
            UserDefaults.standard.set(routes, forKey: DefaultsKey.appOutputDevices)
        }
    }

    func clearPermissionIfNoActiveAdjustments() {
        guard needsPermission,
              !apps.contains(where: appNeedsEngine),
              engines.isEmpty,
              builds.isEmpty,
              softwareOutputs?.lacksPermission != true else { return }
        needsPermission = false
    }
}
