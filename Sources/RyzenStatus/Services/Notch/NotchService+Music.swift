// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// Music in the closed island: the capsule's middle, the strip under the pointer, the cover that flies.
extension NotchService {
    /// The copy on `id` draws the wave before it is uncovered. A newer move
    /// takes the hold over; this one lets it go.
    func holdMusicWave(on id: CGDirectDisplayID) {
        guard let mirror = mirrors[id], mirror.model.shown else { return }
        mirror.host.holdWave()
    }

    /// The window that is about to cover this display repeats the bars the
    /// copy there is already showing.
    func matchMusicWave() {
        guard let id = displayID, let mirror = mirrors[id], mirror.model.shown else { return }
        windowHost?.matchWave(from: mirror.host.panel.contentView)
    }

    /// The copy about to leave this display keeps its bars through the hide.
    func keepMusicWave() {
        guard let id = displayID, let mirror = mirrors[id] else { return }
        mirror.host.keepWave()
    }

    func releaseMusicWave() {
        for mirror in mirrors.values { mirror.host.releaseWave() }
    }

    /// A new song's title shows in the capsule for a few seconds, then the
    /// capsule keeps only the cover and the bars.
    /// `again` names the playing song once more, as the pointer comes onto
    /// the island, and starts its few seconds over before the bars return.
    func nameCapsuleSong(again: Bool = false) {
        // The song held for the next one's notice is the one that ended; the
        // next song is named once the notice lets it go. With New track off
        // it keeps to the cover and the bars from the start, as the notched
        // strip does.
        guard heldMusic == nil, NotchSupport.routes(.track) else { return }
        if again {
            guard NowPlayingService.shared.playback?.isPlaying == true,
                  NotchMusicVisualizerMode.current() != .title,
                  compactActivity == .music || restingCenterText != nil,
                  // The dancing companion is the point of the strip now: naming
                  // the song would fold it away as the pointer arrives.
                  !musicStripHasDancer else { return }
        }
        musicTitleWork?.cancel()
        // With only the visualizer, the bars come at once.
        guard again || NotchMusicVisualizerSupport.namesNewSong(NotchMusicVisualizerMode.current()) else {
            musicTitleWork = nil
            if capsuleMusicTitleShown { capsuleMusicTitleShown = false; refreshCapsuleMusic() }
            return
        }
        capsuleMusicTitleShown = true
        refreshCapsuleMusic()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.musicTitleWork = nil
            self.capsuleMusicTitleShown = false
            self.refreshCapsuleMusic()
        }
        musicTitleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + NotchMusicVisualizerSupport.titleSeconds(), execute: work)
    }

    /// Reads the capsule's middle once a second while a preference asks for
    /// one and a capsule can show it: this island floating, or a copy on
    /// another display that floats. A notch keeps its camera there, so on a
    /// notched Mac alone nothing runs. Only redraws the strip's width when
    /// the reading needs it.
    func syncCapsuleCenter() {
        let capsuleShows = geometry.floats
            || (showsOnAllDisplays && NSScreen.screens.contains { baseGeometry(for: $0).floats })
        guard NotchCapsuleCenterSupport.runsTimer(center: NotchCapsuleCenter.current(), running: running,
                                                  suspended: suspended, capsuleShows: capsuleShows) else {
            capsuleCenterTimer?.invalidate(); capsuleCenterTimer = nil
            // While suspended the presentation is torn down and clears it.
            if !suspended { showCapsuleCenter(nil) }
            return
        }
        if capsuleCenterTimer == nil {
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.updateCapsuleCenter() }
            timer.tolerance = 0.2
            RunLoop.main.add(timer, forMode: .common)
            capsuleCenterTimer = timer
        }
        updateCapsuleCenter()
    }

    private func updateCapsuleCenter() {
        let language = L10n.shared.language
        let track = NowPlayingService.shared.playback?.track
        let unit = TemperatureUnit(rawValue: UserDefaults.standard.string(forKey: DefaultsKey.temperatureUnit) ?? "") ?? .celsius
        let now = Date()
        let support = NotchCapsuleCenterSupport.self
        let strings = FeatureStrings.notchCapsuleCenter(language)
        let metricText = support.multiMetric(NotchCapsuleMetric.currentList(),
                                             snapshot: SystemMonitor.shared.snapshot, unit: unit, strings: strings)
        let text = support.text(center: NotchCapsuleCenter.current(),
                                song: support.song(title: track?.title, artist: track?.artist),
                                metric: metricText,
                                clock: support.clock(now, locale: language.formattingLocale()),
                                snapshot: SystemMonitor.shared.snapshot, unit: unit,
                                carouselMetrics: NotchCapsuleMetric.carouselList(),
                                now: now, strings: strings)
        showCapsuleCenter(text)
    }

    private func showCapsuleCenter(_ text: String?) {
        guard text != capsuleCenterText else { return }
        let measure = { (text: String?) in text.map(NotchCapsuleLayout.centerWidth) ?? 0 }
        let resizes = measure(text) != measure(capsuleCenterText)
        capsuleCenterText = text
        guard resizes else { return }
        if compactActivity == nil {
            // A capsule at rest grows around the reading, or gives it back.
            if geometry.floats && idleContent == .none { refreshPresentation() }
        } else {
            refreshCapsuleMusic()
        }
    }

    /// The visualizer's preferences changed: the capsule fits what it shows now.
    func musicVisualizerChanged() {
        refreshCapsuleMusic()
    }

    /// A capsule is as wide as what it shows of the song, here or on another display.
    func refreshCapsuleMusic() {
        // A capsule resting with the song beside the companion fits the name or the bars.
        if compactActivity == nil, geometry.floats, restingCenterText != nil {
            refreshPresentation()
            return
        }
        guard compactActivity == .music,
              geometry.floats || mirrors.values.contains(where: { $0.model.geometry.floats }) else { return }
        refreshPresentation()
    }


    /// Whether the closed music strip answers the pointer on `part` itself.
    /// Hovering must not open the island over it, which would show the song
    /// and its buttons anyway. The activity picker, which takes the place of
    /// that opening while several activities run, keeps the bars' button, but
    /// the strip at its top has no room to name the song.
    func musicStripAnswers(_ part: NotchMusicStripPart) -> Bool {
        guard compactMusicIsVisible, !hiddenUntilHover else { return false }
        if showsCompactActivityPicker { return part == .bars }
        // The companion dancing at the strip's end keeps it visible: resting
        // on the cover names nothing, so the bars and the companion stay put.
        if part == .cover, musicStripHasDancer { return false }
        guard UserDefaults.standard.bool(forKey: DefaultsKey.notchOpenOnHover) else { return true }
        // A preview opens over a strip without wings, as a capsule's is where
        // the menus leave it little room.
        return !UserDefaults.standard.bool(forKey: DefaultsKey.notchHoverExpands)
            && compactActivityGeometry.compactActivityWingWidth > 0
    }

    /// The strip shows the song's name for the pointer resting on its cover.
    var musicStripNamesSong: Bool {
        musicStripNamed && musicStripAnswers(.cover)
    }

    /// Whether the floating capsule's music strip hosts a dancing companion.
    var musicStripHasDancer: Bool {
        guard geometry.floats, compactActivity == .music, !expanded, !peeking, !dragPlaceholder,
              !hiddenUntilHover, !mascotOnDesktop,
              NotchMascotSupport.isEnabled(), NotchMusicVisualizerSupport.companionDances() else { return false }
        let mode = NotchMusicVisualizerMode.current()
        let playback = NowPlayingService.shared.playback
        let playing = playback?.isPlaying == true
        return mode != .title && playing && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// The companion dancing at the end of the floating capsule's music strip.
    /// While it is there the song's name stays away: naming it folds the bars
    /// away, and the companion with them, where the pointer cannot reach it.
    var musicStripDancerShown: Bool {
        guard musicStripHasDancer, !musicStripShowsControl else { return false }
        let mode = NotchMusicVisualizerMode.current()
        let playback = NowPlayingService.shared.playback
        let playing = playback?.isPlaying == true
        // A name from the song's arrival or from the pointer hides the bars,
        // and so the companion; a paused song is named instead of visualized.
        let named = capsuleMusicTitleShown || musicStripNamed
            || NotchMusicVisualizerSupport.namesPaused(mode: mode, playing: playing)
        return NotchMusicVisualizerSupport.shows(
            mode: mode, named: named, playing: playing,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    /// Where the dancing companion stands on screen, while it is there to be
    /// picked up and taken to the desktop.
    var musicStripDancerFrame: CGRect? {
        guard musicStripHasDancer else { return nil }
        let strip = compactStripSize(for: .music)
        let side = min(NotchCapsuleLayout.barsWidth, NotchCapsuleLayout.artworkSide(geometry))
        let inset = NotchCapsuleLayout.side(geometry) + NotchCapsuleLayout.endPadding
        let center = CGPoint(x: geometry.screen.midX + strip.width / 2 - inset - side / 2,
                             y: geometry.screen.maxY - geometry.floatingDrop - strip.height / 2)
        return CGRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side)
    }

    /// Beside a camera, the sides of a strip naming its song: the words and
    /// the cover on the camera's left, the bars alone on its right. Nil while
    /// it shows only the cover and the bars, or already shows the song.
    var namedMusicWings: NotchNoticeWings? {
        guard musicStripNamesSong, !geometry.floats else { return nil }
        // The song the strip shows, which may still be the one a skip left.
        let live = NowPlayingService.shared.playback
        let track = (heldMusic ?? musicStripStandIn(for: live))?.playback.track ?? live?.track
        return NotchMusicStripLayout.namedWings(title: track?.title, artist: track?.artist, geometry: compactActivityGeometry,
                                                room: geometry.compactSideRoom ?? 0)
    }

    /// Whether a reading is the song paused from the strip's button, or one
    /// from its player without a name, which some players send for a moment.
    func musicStripHolds(context: NowPlayingPlaybackContext?, player: Int32?) -> Bool {
        guard let held = musicStripHeldSong else { return false }
        return context.map { $0 == held } ?? (player == held.pid)
    }

    /// The held song, which the strip shows whole in place of a reading from
    /// its player without a name, so neither its words, cover nor width change.
    func musicStripStandIn(for playback: NowPlayingPlayback?) -> NotchCompactMusicSnapshot? {
        guard let playback, playback.commandContext == nil,
              musicStripHolds(context: nil, player: playback.track.appPID) else { return nil }
        return musicStripHeldMusic
    }

    /// What the strip shows for `reading`. The held song's own readings keep
    /// what stands in for it current.
    func musicStripSnapshot(for reading: NotchCompactMusicSnapshot) -> NotchCompactMusicSnapshot {
        guard let held = musicStripHeldSong else { return reading }
        if reading.playback.commandContext == held { musicStripHeldMusic = reading }
        return musicStripStandIn(for: reading.playback) ?? reading
    }

    /// A strip beside a camera naming its song fits the name it shows now in place.
    func fitNamedMusicStrip() {
        guard musicStripNamesSong, !geometry.floats else { return }
        musicStripFitsInPlace = true
        refreshPresentation()
    }

    /// The bars show the play or pause button: the pointer rests on them, the
    /// strip shows the song playing now, and its player takes the command.
    var musicStripShowsControl: Bool {
        musicStripPointer == .bars && musicStripAnswers(.bars) && heldMusic == nil && musicStripCanToggle
    }

    /// The strip's song can take play or pause.
    private var musicStripCanToggle: Bool {
        NowPlayingService.shared.canPerform(.toggle)
    }

    /// The strip reports the pointer resting on its cover or its bars, or
    /// leaving them. A rest on the cover names the song after a moment.
    func hoverMusicStrip(_ part: NotchMusicStripPart, entered: Bool) {
        guard entered else {
            if musicStripPointer == part { musicStripPointer = nil }
            if part == .cover { musicNamingWork?.cancel(); musicNamingWork = nil }
            return
        }
        guard musicStripAnswers(part) else { return }
        if musicStripPointer != part { musicStripPointer = part }
        guard part == .cover, !musicStripNamed, musicNamingWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.musicNamingWork = nil
            guard self.inside, self.musicStripPointer == .cover, self.musicStripAnswers(.cover) else { return }
            self.musicStripNamed = true
            self.musicStripFitsInPlace = true
            if self.geometry.floats { self.refreshCapsuleMusic() } else { self.refreshPresentation() }
            self.syncHoverExitMonitoring(entered: true, point: NSEvent.mouseLocation)
        }
        musicNamingWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + NotchMusicStripLayout.namingDelay, execute: work)
    }

    /// Leaving the island, or the strip giving way while the pointer is off
    /// the island, takes back what the strip showed for the pointer and lets a
    /// song paused from its button go, as any paused song goes. So does tearing
    /// the island down. A name left from an earlier visit goes as the pointer
    /// returns. True when the strip changes, for the caller's refresh to fit it.
    func endMusicStripHover(leaving: Bool) -> Bool {
        var changed = false
        if leaving {
            musicNamingWork?.cancel(); musicNamingWork = nil
            if musicStripPointer != nil { musicStripPointer = nil }
            if musicStripHeldSong != nil { musicStripHeldSong = nil; musicStripHeldMusic = nil; changed = true }
        }
        if musicStripNamed { musicStripNamed = false; changed = true }
        return changed
    }

    /// A click on the strip's bars while they show the button plays or pauses
    /// the song in place. Anywhere else it opens the island on the song.
    func activateMusicStrip() {
        guard musicStripShowsControl else { openActivity(.music); return }
        toggleMusicStripSong()
    }

    /// Plays or pauses the strip's song where it stands. False when its
    /// player cannot take the command.
    @discardableResult
    func toggleMusicStripSong() -> Bool {
        let music = NowPlayingService.shared
        guard heldMusic == nil, musicStripCanToggle, let playback = music.playback else { return false }
        let playing = musicStripRequest ?? playback.isPlaying
        // A command still on its way keeps the button, and a click meanwhile only waits for it.
        guard music.send(.toggle, context: playback.commandContext) else { return false }
        // Paused under the pointer, the song stays for the button to play it
        // again, and it keeps staying while the player takes the word back.
        if playing && inside {
            musicStripHeldSong = playback.commandContext
            musicStripHeldMusic = presentedMusic
            syncHoverExitMonitoring(entered: true, point: NSEvent.mouseLocation)
        }
        // Only a player the island writes to directly answers fast enough to
        // show its word early. A slower path waits for the player.
        guard playback.canSendCommandsDirectly else { return true }
        musicStripRequest = !playing
        musicRequestWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.endMusicStripRequest() }
        musicRequestWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
        return true
    }

    func endMusicStripRequest() {
        musicRequestWork?.cancel(); musicRequestWork = nil
        if musicStripRequest != nil { musicStripRequest = nil }
    }

    /// Another song or player takes over: what a click asked of the last one,
    /// and its hold on the island, end with it. A player can drop the song's
    /// name for a moment, which reads as no recording, and give the same song
    /// back as a new one, which keeps the hold.
    func endMusicStripSong(_ playback: NowPlayingPlayback?) {
        endMusicStripRequest()
        guard let held = musicStripHeldSong, playback?.commandContext != held else { return }
        if let playback, playback.track.appPID == held.pid {
            guard let context = playback.commandContext else { return }
            let shown = musicStripHeldMusic?.playback.track
            if playback.track.title == shown?.title, playback.track.artist == shown?.artist {
                musicStripHeldSong = context
                return
            }
        }
        musicStripHeldSong = nil
        musicStripHeldMusic = nil
        syncMenuSpaceMonitoring()
        refreshPresentation()
    }

    /// The companion moved to the camera's other side in Settings: from where
    /// it rested it goes behind the camera, across, and out on the new side.
    func registerCoverProbe(_ view: NotchCoverProbeView, role: NotchCoverProbe.Role) {
        switch role {
        case .strip: stripCoverProbe = view
        case .page: pageCoverProbe = view
        }
    }

    /// Where the closed strip's cover is on screen as the island opens onto
    /// the music page, with its corner. Nil when nothing flies: no song, no
    /// strip in view, another page, or Reduce Motion.
    func coverFlightStart(destination: NotchModule, appPanel: Bool, sections: Bool,
                                  metric: MetricDetailKind?) -> (frame: CGRect, radius: CGFloat)? {
        endCoverFlight()
        let music = NowPlayingService.shared
        guard !expanded, compactMusicIsVisible, destination == .music, !appPanel, !sections, metric == nil,
              music.artworkImage != nil, music.playback != nil,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let frame = stripCoverProbe?.screenFrame else { return nil }
        let geometry = compactActivityGeometry
        return (frame, min(NotchMusicStripLayout.coverSide(geometry) / 2, geometry.compactMusicArtworkRadius))
    }

    /// The page's artwork stays out of sight from the first frame; the copy
    /// sets off once the page has laid out, a pass or two later.
    func flyCover(from start: (frame: CGRect, radius: CGFloat)) {
        guard let artwork = NowPlayingService.shared.artworkImage else { return }
        // Lifted as the page draws it, so the hand-over shows no step.
        var lifted = artwork
        MainActor.assumeIsolated { lifted = NotchArtworkLift.image(for: artwork) }
        guard let image = lifted.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        coverFlightGeneration += 1
        let generation = coverFlightGeneration
        NotchCoverFlightState.shared.inFlight = true
        func attempt(_ remaining: Int) {
            DispatchQueue.main.async { [weak self] in
                guard let self, generation == self.coverFlightGeneration else { return }
                guard self.expanded, self.selected == .music, let end = self.pageCoverProbe?.screenFrame else {
                    if remaining > 0, self.expanded { attempt(remaining - 1) } else { self.endCoverFlight() }
                    return
                }
                let playing = NowPlayingService.shared.playback?.isPlaying == true
                let side = min(end.width, end.height)
                let flew = self.windowHost?.bridgeCover(
                    image, from: start.frame, fromRadius: start.radius, to: end,
                    toRadius: NotchCoverFlight.pageRadius(side: side),
                    toScale: playing ? 1 : NotchCoverFlight.pausedScale) { [weak self] in
                        guard let self, generation == self.coverFlightGeneration else { return }
                        NotchCoverFlightState.shared.inFlight = false
                    } ?? false
                if !flew { self.endCoverFlight() }
            }
        }
        attempt(2)
    }

    /// Anything on its way stops, and the page's own artwork shows.
    func endCoverFlight() {
        coverFlightGeneration += 1
        windowHost?.endCoverBridge()
        if NotchCoverFlightState.shared.inFlight { NotchCoverFlightState.shared.inFlight = false }
    }
}
