// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import Combine

/// The volume.
extension NotchService {
    /// Shows the output's current level. False when there is no level to show.
    @discardableResult
    func showCurrentVolume() -> Bool {
        pendingNativeVolumeKey = nil
        let mixer = AppVolumeMixer.shared
        guard let volume = mixer.systemOutputVolume else { return false }
        return showVolume(volume, muted: mixer.systemOutputMuted)
    }

    /// The island's own output controls already show the level they set.
    /// Their changes, and the device's reading that follows, leave the open
    /// header's title in place instead of covering it with the same level.
    func noteOwnVolumeAdjustment() {
        pendingNativeVolumeKey = nil
        ownVolumeAdjustmentUntil = ProcessInfo.processInfo.systemUptime + 1
    }

    private func ownsVolumeAdjustment() -> Bool {
        expanded && ProcessInfo.processInfo.systemUptime < ownVolumeAdjustmentUntil
    }

    func bindVolumeEvents() {
        pendingNativeVolumeKey = nil
        let mixer = AppVolumeMixer.shared
        volumeDeviceUID = mixer.currentOutputDeviceUID
        volumeBaseline = mixer.systemOutputVolume
        muteBaseline = mixer.systemOutputMuted
        mixer.$systemOutputVolume.combineLatest(mixer.$systemOutputMuted, mixer.$currentOutputDeviceUID)
            .handleEvents(receiveOutput: { [weak self] _, _, deviceUID in
                guard let self, deviceUID != self.volumeDeviceUID else { return }
                self.volumeDeviceUID = deviceUID
                self.volumeBaseline = nil
                self.muteBaseline = nil
                self.pendingNativeVolumeKey = nil
            })
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak mixer] _ in
                guard let mixer else { return }
                // Published fields arrive separately and before assignment. Read
                // the settled device and controls together on the main queue.
                self?.volumeChanged(mixer.systemOutputVolume, muted: mixer.systemOutputMuted)
            }
            .store(in: &subscriptions)
    }

    /// A press handed to macOS is answered by macOS's own volume HUD, so the
    /// island stays out of the levels it moves. A held key, quick presses and
    /// an output that reports one step in parts publish after the key, and
    /// not once for each press. Every reading therefore counts as the key's
    /// until a moment after the last press.
    func noteNativeVolumeKey(_ key: PreciseVolumeMediaKey) {
        pendingNativeVolumeKey = nil
        let mixer = AppVolumeMixer.shared
        guard key != .play, volumeBaseline != nil, let device = volumeDeviceUID,
              device == mixer.currentOutputDeviceUID, mixer.systemOutputVolume?.isFinite == true else { return }
        pendingNativeVolumeKey = NotchNativeVolumeKey(lifetime: mixer.currentOutputControlLifetime,
                                                      generation: mixer.currentOutputKeyGeneration,
                                                      pressedAt: ProcessInfo.processInfo.systemUptime)
    }

    private func followsNativeVolumeKey() -> Bool {
        guard let press = pendingNativeVolumeKey else { return false }
        let mixer = AppVolumeMixer.shared
        guard press.moved(lifetime: mixer.currentOutputControlLifetime, generation: mixer.currentOutputKeyGeneration,
                          at: ProcessInfo.processInfo.systemUptime) else {
            pendingNativeVolumeKey = nil
            return false
        }
        return true
    }

    private func volumeChanged(_ volume: Double?, muted: Bool?) {
        defer { volumeBaseline = volume; muteBaseline = muted }
        guard volumeDeviceUID != nil, let volume, let baseline = volumeBaseline else {
            pendingNativeVolumeKey = nil
            return
        }
        guard volume != baseline || (muteBaseline != nil && muted != muteBaseline) else { return }
        // The level this press moved is already on screen in macOS's own HUD,
        // and a level the island was showing before it is now out of date.
        if followsNativeVolumeKey() {
            if notice?.event == .volume { dismissNotice() }
            return
        }
        guard !ownsVolumeAdjustment() else { return }
        // A level the output set on its own carries no news: adaptive volume
        // rides the level for as long as the room is noisy, and each step
        // used to reschedule the indicator's dismissal, so it never left the
        // screen. Those steps move the state quietly, the way an automatic
        // brightness change raises no notice of its own. Muting always
        // reports, and so does a key step.
        let muteChanged = muteBaseline != nil && muted != muteBaseline
        if !muteChanged {
            let origin = NotchSupport.volumeChangeOrigin(
                from: baseline, to: volume,
                sinceRide: ProcessInfo.processInfo.systemUptime - lastVolumeRide)
            guard origin == .announces else {
                lastVolumeRide = ProcessInfo.processInfo.systemUptime
                return
            }
        }
        lastVolumeRide = -.infinity
        showVolume(volume, muted: muted)
    }

    /// Levels set outside the island, like Command Bar's, report here
    /// too. The observer skips a level that matches the current one and a new
    /// output's first reading. False leaves the confirmation to the caller.
    @discardableResult
    func showVolume(_ volume: Double, muted: Bool? = nil) -> Bool {
        guard volume.isFinite else { return false }
        let value = muted == true ? 0 : min(1, max(0, volume))
        let mixer = AppVolumeMixer.shared
        let output = mixer.outputDevices.first { $0.uid == mixer.currentOutputDeviceUID }
        let symbol: String
        if let output, output.isHeadphones {
            symbol = NotchAccessorySupport.symbol(for: .audio, name: output.name)
        } else {
            let showsMute = muted == true || (!mixer.outputIsMonitorSpeakers && value == 0)
            symbol = showsMute ? "speaker.slash.fill" : "speaker.wave.2.fill"
        }
        let language = L10n.shared.language
        let percent = Int((value * 100).rounded())
        return show(NotchNotice(event: .volume, title: FeatureStrings.notch(language).volume,
                                detail: "\(percent)%", symbol: symbol,
                                accessibilityDetail: muted == true
                                    ? FeatureStrings.brightness(language).mutedVolumeDescription(percent: percent) : nil,
                                level: value))
    }
}
