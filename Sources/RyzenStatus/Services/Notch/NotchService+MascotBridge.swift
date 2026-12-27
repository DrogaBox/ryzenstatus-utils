// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// Crossing between the closed island, a notice and the open one.
extension NotchService {
    /// At rest in view as of the last refresh, or until a moment ago, since
    /// another refresh can run between an activity arriving and the island
    /// drawing it: what arrives crossfades from the companion, and a reaction
    /// asked for with it plays where the companion stood.
    var mascotJustRested: Bool { mascotRestedInView || CACurrentMediaTime() - mascotLeftRest < 0.35 }

    /// It stays where it rested to react as an activity takes its place.
    var mascotLingers: Bool {
        if case .linger = mascotVisit?.kind { return true }
        return false
    }

    /// Where the companion stands beside the camera if the island opens or
    /// closes around it now: its centre's offset from the camera's, before
    /// the change. Nil when it is not standing there, as on a visit.
    func mascotBridgeStart(opening: Bool) -> CGFloat? {
        // Only where it shows: a notice, a peek, the drop hint or an island
        // hidden until hover draws no companion to keep.
        guard mascotVisit == nil, geometry.isNotched, !geometry.floats,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              opening ? !expanded && mascotRestsInView && canHostMascotVisit() : expanded && mascotResidentShows
        else { return nil }
        let from = opening ? mascotClosedOffset : mascotOpenOffset
        mascotBridgeLift = opening ? mascotClosedTrack.hop(0.22)
            : mascotResidentTrack(surfaceWidth: expandedSize.width).hop(0.22)
        // In its own layer before the island changes, which redraws the
        // window at once: shown only afterwards, it was gone for two frames.
        endMascotBridgeNow()
        showMascotBridge(from: from, to: from, duration: 0)
        mascotBridgeTarget = opening ? .resident : .rest
        if !mascotBridging { mascotBridging = true }
        return from
    }

    /// Opened or closed around it, it stays in its place, sliding the little
    /// way to where the island keeps it now, while the page or the strip
    /// fades in and settles; then they show it again. Without a place for
    /// it after the change, it goes with the content as before.
    func bridgeMascot(from: CGFloat, opening: Bool) {
        // Closed, it shows again only with nothing over the resting island.
        guard opening ? mascotResidentShows : mascotRestsInView && canHostMascotVisit() else {
            mascotBridging = false
            windowHost?.endMascotBridge()
            return
        }
        // As long as the content takes to arrive: a reveal or a dismissal.
        let duration: TimeInterval = opening ? 0.45 : 0.4
        showMascotBridge(from: from, to: opening ? mascotOpenOffset : mascotClosedOffset, duration: duration)
        scheduleMascotBridgeEnd(after: duration)
    }

    /// A notice that carries the companion arrives while it rests in view:
    /// it stays in sight and steps into the notice, from beside the camera
    /// to the notice's end, a little smaller, as the notice comes in. Its
    /// centre's offset from the camera's before, nil when it is not there.
    func mascotNoticeBridgeStart(for incoming: NotchNotice) -> CGFloat? {
        // Another notice in place of the one it stepped into ends its step.
        if mascotBridging, notice != nil { endMascotBridgeNow() }
        guard incoming.mascot != nil, notice == nil, noticeCanPresent, mascotVisit == nil,
              NotchMascotSupport.isEnabled(), geometry.isNotched, !geometry.floats,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              mascotRestsInView, canHostMascotVisit() else { return nil }
        endMascotBridgeNow()
        let from = mascotClosedOffset
        showMascotBridge(from: from, to: from, duration: 0)
        mascotBridgeTarget = MascotBridgeTarget.notice(incoming)
        mascotBridging = true
        return from
    }

    func bridgeMascotIntoNotice(_ shown: NotchNotice, from: CGFloat) {
        guard notice == shown, let reaction = shown.mascot else { endMascotBridgeNow(); return }
        let scale = mascotNoticeScale
        // As long as the notice takes to come in.
        let duration: TimeInterval = 0.45
        showMascotBridge(from: from, to: shown.mascotOffset(in: geometry), duration: duration, scale: (1, scale),
                         trailsGrowth: true)
        // On the way it plays the notice's reaction, in step with the notice's own.
        if NotchMascotSupport.reacts() {
            windowHost?.reactMascotBridge(NotchMascotReactionEvent(id: UUID(), reaction: reaction,
                                                                   start: CACurrentMediaTime()),
                                          lift: NotchMascotSupport.noticeSize * 0.32 / scale)
        }
        scheduleMascotBridgeEnd(after: duration)
    }

    /// The notice it stood in leaves while it rests in view: it steps back
    /// out to its place beside the camera, growing to its size there. Its
    /// centre's offset in the notice, nil when it was not in one.
    func mascotNoticeBridgeBackStart(from ending: NotchNotice?) -> CGFloat? {
        guard let ending, ending.mascot != nil, NotchMascotSupport.isEnabled(), mascotVisit == nil,
              geometry.isNotched, !geometry.floats, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              mascotRestsInView else { return nil }
        // Where the notice draws it, before the notice starts to leave.
        endMascotBridgeNow()
        let from = ending.mascotOffset(in: geometry)
        let scale = mascotNoticeScale
        showMascotBridge(from: from, to: from, duration: 0, scale: (scale, scale))
        mascotBridgeTarget = .rest
        mascotBridging = true
        return from
    }

    func bridgeMascotHome(from: CGFloat) {
        // Only with nothing over the resting island once the notice is gone.
        guard mascotRestsInView, canHostMascotVisit() else { endMascotBridgeNow(); return }
        // The notice fades out, and the resting island back in, meanwhile.
        let duration: TimeInterval = 0.45
        // A little hop home, over the notice's words as they fade.
        showMascotBridge(from: from, to: mascotClosedOffset, duration: duration, scale: (mascotNoticeScale, 1),
                         hop: mascotClosedTrack.hop(0.22))
        scheduleMascotBridgeEnd(after: duration)
    }

    /// How much smaller a notice draws it than its resting place does.
    private var mascotNoticeScale: CGFloat {
        NotchMascotSupport.noticeSize / NotchMascotSupport.size(stripHeight: geometry.stripHeight, floats: false)
    }

    private func showMascotBridge(from: CGFloat, to: CGFloat, duration: TimeInterval,
                                  scale: (from: CGFloat, to: CGFloat) = (1, 1), trailsGrowth: Bool = false,
                                  hop: CGFloat = 0) {
        windowHost?.bridgeMascot(look: NotchMascotSupport.look(),
                                 size: NotchMascotSupport.size(stripHeight: geometry.stripHeight, floats: false),
                                 mood: mascotRestingMood, from: from, to: to,
                                 baseline: geometry.stripHeight / 2 + 0.5, duration: duration, scale: scale,
                                 trailsGrowth: trailsGrowth, hop: hop)
    }

    /// Once the content it stood in for has come in: the strip, page or
    /// notice beneath shows it again, and a frame later the stand-in goes.
    private func scheduleMascotBridgeEnd(after duration: TimeInterval) {
        mascotBridgeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.mascotBridgeWork = nil
            self.mascotBridging = false
            self.mascotBridgeTarget = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self, !self.mascotBridging else { return }
                self.windowHost?.endMascotBridge()
            }
        }
        mascotBridgeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    /// A step under way ends at once, the companion back where it is drawn.
    func endMascotBridgeNow(fading: Bool = false) {
        mascotBridgeWork?.cancel(); mascotBridgeWork = nil
        mascotBridgeTarget = nil
        if mascotBridging { mascotBridging = false }
        windowHost?.endMascotBridge(fading: fading)
    }

    /// Whether what the stand-in is headed for still draws the companion.
    var mascotBridgeTargetShows: Bool {
        switch mascotBridgeTarget {
        case .some(.rest): return mascotRestsInView && canHostMascotVisit()
        case .some(.resident): return mascotResidentShows
        case .some(.notice(let shown)): return notice == shown && !noticeExpanded && noticeCanPresent
        case .none: return true
        }
    }

    /// Where it rests in the closed island.
    var mascotClosedTrack: NotchMascotTrack {
        NotchMascotSupport.track(stripWidth: geometry.collapsed.width, stripHeight: geometry.stripHeight,
                                 wing: geometry.restingWingWidth, cameraWidth: geometry.cameraWidth,
                                 floats: false, bodyHeight: geometry.stripBodyHeight, side: mascotSide)
    }

    /// Its centre's offset from the camera's where it rests closed.
    var mascotClosedOffset: CGFloat { mascotClosedTrack.rest - geometry.collapsed.width / 2 }

    /// ... and where the open island keeps it.
    private var mascotOpenOffset: CGFloat {
        let width = expandedSize.width
        return mascotResidentTrack(surfaceWidth: width).rest - width / 2
    }
}
