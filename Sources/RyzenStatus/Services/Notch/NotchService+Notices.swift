// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// Notices: showing one, making the next one wait, letting it go.
extension NotchService {
    /// A mirrored banner the pointer can hold: on screen and not covered.
    /// Hidden mode keeps its notices out of reach, as the surface is not shown.
    var holdsNotification: Bool {
        notice?.notificationID != nil && noticeCanPresent && !hiddenUntilHover
    }

    private var canOpenNotificationOnHover: Bool {
        !hoverState.suppressed && !pinned && !heldDrag && !keepsWorkingSurface
            && UserDefaults.standard.bool(forKey: DefaultsKey.notchOpenOnHover)
            && windowHost?.containsHover(NSEvent.mouseLocation) == true
    }

    /// An open preview stays under the pointer. Until it actually opens, the
    /// banner keeps a dismissal even if its pending hover is cancelled.
    @discardableResult
    func holdNotification(_ id: UUID) -> Bool {
        if noticeExpanded { return true }
        guard canOpenNotificationOnHover, let notice else { return false }
        // Entering just before expiry still leaves time for a deliberate hover.
        scheduleNoticeDismissal(after: notice.event.duration)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.hoverWork = nil
            guard self.running, !self.suspended, self.inside, self.holdsNotification,
                  self.notice?.notificationID == id, !self.noticeExpanded, self.canOpenNotificationOnHover else { return }
            self.noticeWork?.cancel(); self.noticeWork = nil
            let offset = abs(NSEvent.mouseLocation.x - self.geometry.screen.midX)
            // The camera stays centered. Leave the pointer inside the visible
            // body of the card where its shoulder (or rounded capsule) ends.
            let inset = NotchLayout.shoulder + (self.geometry.floats ? NotchLayout.maximumCapsuleRadius : 0)
            self.mutatePresentation(transitionContent: .reveal) {
                self.notice?.minimumPreviewWidth = ceil(2 * (offset + inset + 1))
                self.peeking = false
                self.noticeExpanded = true
            }
            self.provideHapticFeedback()
        }
        hoverWork = work
        let delay = NotchSupport.sanitizedHoverDelay(UserDefaults.standard.double(forKey: DefaultsKey.notchHoverDelay))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        return true
    }

    /// Leaving closes an opened preview; a banner that was only held gets its
    /// full time again, so a quick pass over it never cuts it short.
    func releaseNotification(restarting pendingID: UUID? = nil) {
        guard let notice, let id = notice.notificationID, pendingID == nil || pendingID == id else { return }
        if noticeExpanded { dismissNotice() }
        else if noticeWork == nil || pendingID != nil { scheduleNoticeDismissal(after: notice.event.duration) }
    }

    func syncNoticeWithPreferences() {
        guard let notice else { return }
        if !NotchSupport.routes(notice.event) || (notice.notificationID != nil && hiddenUntilHover) {
            dismissNotice()
        }
    }

    func presentNotification(_ item: NotchSystemNotification) {
        let shown = show(NotchNotice(event: .systemNotification, title: item.content.title,
                                     detail: item.content.body, symbol: "bell.fill", notification: item.content, notificationID: item.id))
        if shown {
            if waitingNotification?.id == item.id { waitingNotification = nil }
            if !expanded, captureControls == nil, !dragPlaceholder {
                NotchNotificationService.shared.hideNative(item.id)
            }
        } else if showsSystemFeedback, notice != nil {
            waitingNotification = item
        }
    }

    /// Once the busier notice has left, the waiting message appears if the
    /// person has not closed it and it is still recent.
    private func presentWaitingNotification() {
        guard let waiting = waitingNotification else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.waitingNotification?.id == waiting.id else { return }
            self.waitingNotification = nil
            guard self.notice == nil,
                  NotchNotificationSupport.stillWaits(received: waiting.received, now: Date()),
                  NotchNotificationService.shared.items.contains(where: { $0.id == waiting.id }) else { return }
            self.presentNotification(waiting)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + NotchMotion.departureHidden, execute: work)
    }

    private func scheduleNoticeDismissal(after duration: TimeInterval) {
        noticeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.dismissNotice()
            self?.presentWaitingNotification()
        }
        noticeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    @discardableResult
    func show(_ incoming: NotchNotice) -> Bool {
        moveForNotice(incoming.event)
        guard showsSystemFeedback, NotchSupport.routes(incoming.event),
              NotchSupport.shouldReplace(notice?.event, with: incoming.event, held: noticeExpanded) else { return false }
        // A replacement can see the pointer outside before the old banner's
        // tracking exit. Its pending opening must not restart the new timer.
        if inside, holdsNotification, !noticeExpanded {
            hoverWork?.cancel(); hoverWork = nil
        }
        noticeWork?.cancel(); noticeWork = nil
        var incoming = incoming
        if incoming.notification != nil, let shown = notice, shown.notification != nil, noticeCanPresent, !noticeExpanded {
            incoming.minimumWings = shown.wings(in: geometry)
        }
        let keepsPreview = noticeExpanded && incoming.notificationID != nil
            && windowHost?.containsHover(NSEvent.mouseLocation) == true
        if keepsPreview, let shown = notice { incoming.minimumPreviewWidth = shown.minimumPreviewWidth }
        // Slider and key bursts only replace the displayed value. They never
        // restart a window resize or enqueue another layout animation.
        let transition: NotchContentTransition = !noticeCanPresent ? .none
            : notice == nil ? .reveal : notice?.event != incoming.event || noticeExpanded ? .replace : .none
        let mascotFrom = mascotNoticeBridgeStart(for: incoming)
        // The same notice with a new reading only fits its width, steadily.
        noticeFitsInPlace = noticeCanPresent && !noticeExpanded && !keepsPreview && notice?.event == incoming.event
        mutatePresentation(transitionContent: transition) {
            notice = incoming
            noticeExpanded = keepsPreview
        }
        if let mascotFrom { bridgeMascotIntoNotice(incoming, from: mascotFrom) }
        // A banner arriving under the pointer is held at once, whether the
        // pointer was already inside or an opening was pending. A hold that
        // cannot take it, as with "Open on hover" off or a suppressed hover,
        // leaves it its timer.
        if let id = incoming.notificationID, holdsNotification, windowHost?.containsHover(NSEvent.mouseLocation) == true {
            hoverWork?.cancel(); hoverWork = nil
            inside = true
            if !holdNotification(id) { scheduleNoticeDismissal(after: incoming.event.duration) }
        } else {
            scheduleNoticeDismissal(after: incoming.event.duration)
        }
        return true
    }

    /// With the island on every display, a full-screen app on the island's
    /// display would otherwise drop every notice while the other displays
    /// show an idle copy. The island moves to a display whose copy is showing,
    /// as a click on that copy brings it, and the notice appears there. It
    /// stays while the notice does, then follows the pointer back on its next move.
    private func moveForNotice(_ event: NotchEvent) {
        guard showsOnAllDisplays, acceptsUserInteraction, canFollowPointer, NotchSupport.routes(event) else { return }
        let screens = NSScreen.screens
        let visibleCopies = Set(mirrors.compactMap { $0.value.model.shown ? $0.key : nil })
        guard let target = NotchSupport.noticeDisplay(for: event, islandDisplay: displayID,
                                                      hiddenInFullscreen: hiddenInFullscreen,
                                                      displays: screens.map(\.notchDisplayID),
                                                      visibleCopies: visibleCopies),
              let screen = screens.first(where: { $0.notchDisplayID == target }) else { return }
        move(to: screen)
    }

    /// The strip keeps its outgoing button until another notice or page takes its place.
    var stripNotice: NotchNotice? {
        notice ?? (expanded || peeking ? nil : departingNotice)
    }

    func activateNotice(_ selectedNotice: NotchNotice, fromEdgePress: Bool = false) {
        guard acceptsSystemFeedback, noticeCanPresent, NotchSupport.routes(selectedNotice.event) else { return }
        let shown = stripNotice
        guard shown?.clickTarget == selectedNotice.clickTarget
            || (fromEdgePress && shown == nil) else { return }
        if let id = selectedNotice.notificationID {
            guard NotchNotificationService.shared.openingID == nil else { return }
            // The pointer stays where the banner was; like a click on the
            // island itself, this must not turn into a hover opening.
            settleNotificationHover()
            NotchNotificationService.shared.open(id) { [weak self] result in
                guard let self, self.acceptsSystemFeedback, self.noticeCanPresent, NotchSupport.routes(selectedNotice.event),
                      self.stripNotice == nil || self.stripNotice?.notificationID == id else { return }
                if self.notice?.notificationID == id { self.dismissNotice() }
                if result == .unavailable || result == .uncertain { self.open(.notifications) }
            }
            return
        }
        open(selectedNotice.event == .download ? .downloads : selectedNotice.event == .timer ? .timer
             : selectedNotice.event == .accessory ? .system : selectedNotice.event == .systemNotification ? .notifications
             : selectedNotice.event == .clipboard ? .clipboard : selectedNotice.event == .agents ? .agents
             : selectedNotice.event == .track ? .music : selectedNotice.event == .microphone ? .mixer
             : selectedNotice.event == .watch ? .watch : selectedNotice.event == .leave ? .calendar : .controls)
        // The notice grows into the page it led to, and stays gone after it closes.
        if expanded, (notice ?? departingNotice)?.clickTarget == selectedNotice.clickTarget { dismissNotice() }
    }

    /// Skipping through songs, or a title that lands before its artist, shows
    /// one notice for where playback settles. Until then the compact strip
    /// keeps the song it showed.
    func scheduleTrackNotice() {
        trackWork?.cancel()
        if heldMusic == nil, let presentedMusic { heldMusic = presentedMusic }
        // With no song on the strip, as after a long gap between songs, the
        // new one waits too, so the notice is still where it first appears.
        if heldMusic == nil { awaitsTrackNotice = true }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.trackWork = nil
            // Released once the notice covers the strip, or when none can.
            defer { self.releaseTrackHold() }
            // The open island already shows the song, or holds something else
            // the person is doing.
            guard !self.expanded, !self.peeking, !self.dragPlaceholder, self.captureControls == nil,
                  let playback = NowPlayingService.shared.playback, playback.isPlaying,
                  let title = playback.track.title, !title.isEmpty else { return }
            self.show(NotchNotice(event: .track, title: title, detail: playback.track.artist ?? "",
                                  symbol: "music.note"))
        }
        trackWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    /// The reading that ends the song names nothing, another player's song or
    /// the next one paused. Held, the strip leaves as the song it showed, and
    /// its hiding ends the hold.
    func holdEndingTrack() {
        if heldMusic == nil, let presentedMusic { heldMusic = presentedMusic }
    }

    /// The closed island turns to the live song. A song that waited for its
    /// notice appears now, unless a notice covers it, and the menu room is
    /// read again for the strip it brings.
    private func releaseTrackHold() {
        if heldMusic != nil {
            heldMusic = nil
            // A strip naming the song it held names the live one.
            fitNamedMusicStrip()
        }
        guard awaitsTrackNotice else { return }
        awaitsTrackNotice = false
        syncMenuSpaceMonitoring()
        if notice == nil { refreshPresentation() }
    }

    func showBrightness(_ level: Double) -> Bool {
        let text = FeatureStrings.notch(L10n.shared.language)
        return show(NotchNotice(event: .brightness, title: text.brightness,
                                detail: "\(BrightnessSupport.wholePercent(level))%",
                                symbol: "sun.max.fill", level: level))
    }

    @discardableResult
    func showKeyboardLight(_ level: Double) -> Bool {
        guard level.isFinite, (0...1).contains(level) else { return false }
        return show(NotchNotice(event: .keyboardLight,
                                title: FeatureStrings.brightness(L10n.shared.language).keyboardLight,
                                detail: "\(BrightnessSupport.wholePercent(level))%",
                                symbol: "keyboard", level: level))
    }

    /// The microphone switch reports here the way the volume does: its mark
    /// on one side of the camera, what happened on the other. False leaves
    /// the confirmation to its own panel.
    @discardableResult
    func showMicrophone(muted: Bool) -> Bool {
        // Only the closed island draws this notice. While it is open or busy
        // the floating confirmation keeps the job.
        guard noticeCanPresent else { return false }
        let text = L10n.shared.s
        return show(NotchNotice(event: .microphone, title: "",
                                detail: muted ? text.micMutedHUD : text.micUnmutedHUD,
                                symbol: muted ? "mic.slash.fill" : "mic.fill", mascot: muted ? .hush : .perk))
    }

    /// A partial result is confirmed by the floating panel alone, so the
    /// notice left by the press before it must not contradict the warning.
    func retractMicrophoneNotice() {
        guard notice?.event == .microphone else { return }
        dismissNotice()
    }

    /// The close button of a held preview also takes the message out of the
    /// inbox, like the close button of the inbox row.
    func dismissNotification(_ selectedNotice: NotchNotice) {
        guard notice == selectedNotice, let id = selectedNotice.notificationID else { return }
        settleNotificationHover()
        NotchNotificationService.shared.dismiss(id)
        dismissNotice()
    }

    private func settleNotificationHover() {
        hoverWork?.cancel(); hoverWork = nil
        hoverState.close(pointerInside: windowHost?.containsHover(NSEvent.mouseLocation) == true)
    }

    func dismissNotice() {
        noticeWork?.cancel(); noticeWork = nil
        endDeparture()
        let transition: NotchContentTransition = notice == nil || !noticeCanPresent ? .none
            : noticeExpanded ? .dismiss : .depart
        let departing = transition == .depart ? notice : nil
        let mascotBack = mascotNoticeBridgeBackStart(from: departing)
        mutatePresentation(transitionContent: transition) {
            departingNotice = departing
            notice = nil
            noticeExpanded = false
        }
        if let mascotBack { bridgeMascotHome(from: mascotBack) }
        guard departingNotice != nil else { return }
        // Without motion the host hides the content at once; so does the view.
        guard windowHost?.departsContent == true else { endDeparture(restoringClicks: true); return }
        let work = DispatchWorkItem { [weak self] in self?.endDeparture(restoringClicks: true) }
        departureWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + NotchMotion.departureHidden, execute: work)
    }

    func endDeparture(restoringClicks: Bool = false) {
        departureWork?.cancel(); departureWork = nil
        guard departingNotice != nil else { return }
        departingNotice = nil
        windowHost?.finishDeparture()
        if restoringClicks { refreshPresentation() }
    }

    var noticeCanPresent: Bool {
        !expanded && !dragPlaceholder && captureControls == nil
    }
}
