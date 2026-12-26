// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// Going out on the desktop, alone or with its friend, and coming home.
extension NotchService {
    /// The companion's centre on screen where it rests in the closed island,
    /// and its size there.
    var mascotRestScreenPoint: (center: CGPoint, size: CGFloat) {
        if geometry.floats {
            let track = NotchMascotSupport.track(stripWidth: geometry.collapsed.width, stripHeight: geometry.stripHeight,
                                                 wing: 0, cameraWidth: 0, floats: true,
                                                 bodyHeight: geometry.stripBodyHeight)
            let top = geometry.screen.maxY - geometry.floatingDrop
            let width = restingCapsuleSize(on: geometry).width
            // Beside a friend configured for the island, it rests at its end of the capsule.
            if let pair = mascotCapsulePair(on: geometry) {
                return (CGPoint(x: geometry.screen.midX + pair.companion.rest - width / 2, y: top - track.baseline),
                        track.size)
            }
            if restingCenterText != nil {
                let rest = NotchCapsuleLayout.restingCenterMascotRest(geometry)
                return (CGPoint(x: geometry.screen.midX + rest - width / 2, y: top - track.baseline), track.size)
            }
            return (CGPoint(x: geometry.screen.midX, y: top - track.baseline), track.size)
        }
        let track = mascotClosedTrack
        return (CGPoint(x: geometry.screen.midX + mascotClosedOffset, y: geometry.screen.maxY - track.baseline), track.size)
    }

    /// Where it goes back into the closed island from the desktop: behind the
    /// camera, which its homecoming hops out from, or where it rests in a
    /// capsule. Nil with the island stopped.
    func mascotDesktopEntrance() -> (center: CGPoint, size: CGFloat, screenTop: CGFloat)? {
        guard running, panel != nil else { return nil }
        let rest = mascotRestScreenPoint
        let x = geometry.floats ? rest.center.x : geometry.screen.midX
        return (CGPoint(x: x, y: rest.center.y), rest.size, geometry.screen.maxY)
    }

    /// Whether a press at `point` lands on the companion resting in the
    /// closed island, which a drag then pulls out onto the desktop.
    func mascotGrabbable(at point: CGPoint) -> Bool { mascotGrabTarget(at: point) != nil }

    /// Which companion resting in the closed island a press at `point` lands on.
    func mascotGrabTarget(at point: CGPoint) -> MascotGrabTarget? {
        guard NotchMascotSupport.roamsDesktop() else { return nil }
        func reaches(_ rest: (center: CGPoint, size: CGFloat)) -> Bool {
            // A grab reaches a little past the sprite, not across the island:
            // clicks between companions still open the capsule.
            let reach = min(max(rest.size / 2 + 12, 24), 40)
            return abs(point.x - rest.center.x) <= reach && abs(point.y - rest.center.y) <= reach
        }
        // A song's dancing companion is out at the strip's end; with any other
        // activity the companion is not drawn, so there is nothing to grab.
        let dancing = musicStripDancerFrame.map { (center: CGPoint(x: $0.midX, y: $0.midY), size: $0.width) }
        if !mascotOnDesktop, mascotVisit == nil, !expanded, !peeking, !dragPlaceholder,
           let rest = dancing ?? (mascotRestsInView ? mascotRestScreenPoint : nil),
           reaches(rest) {
            return .companion
        }
        if !mascotFriendOut, NotchMascotSupport.desktopFriend() != nil, !mascotFriendSteppedAside,
           compactActivity == nil, !expanded,
           let rest = mascotFriendEntrance(), reaches((rest.center, rest.size)) {
            return .friend
        }
        return nil
    }

    /// A drag that began on a resting companion: it comes out as it starts,
    /// and the desktop carries it from then on.
    func mascotGrab(_ grab: NotchMascotGrab) {
        switch grab {
        case .began(let point):
            mascotGrabTarget = mascotGrabTarget(at: point)
            switch mascotGrabTarget {
            case .companion: beginMascotDesktop(grabbedAt: point)
            case .friend: beginMascotFriend(grabbedAt: point)
            case nil: break
            }
        case .moved, .ended:
            switch mascotGrabTarget {
            case .companion: if mascotOnDesktop { mascotDesktop.continueGrab(grab) }
            case .friend: if mascotFriendOut { mascotFriend.continueGrab(grab) }
            case nil: break
            }
            if case .ended = grab { mascotGrabTarget = nil }
        }
    }

    /// The companion leaves the closed island for the desktop: pulled out by
    /// the pointer at `pointer`, or hopping out on its own with nil.
    func beginMascotDesktop(grabbedAt pointer: CGPoint?) {
        guard !mascotOnDesktop, NotchMascotSupport.roamsDesktop() else { return }
        let rest = mascotRestScreenPoint
        // Pulled out of the music strip, it starts from the size it danced at.
        let dancer = musicStripDancerFrame
        let origin = dancer.map { CGPoint(x: $0.midX, y: $0.midY) } ?? rest.center
        let originSize = dancer.map(\.width) ?? rest.size
        mascotVisitWork?.cancel(); mascotVisitWork = nil
        mascotStepBackWork?.cancel(); mascotStepBackWork = nil
        mutatePresentation {
            mascotVisit = nil
            mascotStepsAside = false
            mascotOnDesktop = true
        }
        noteMascotStirred()
        mascotDesktop.comeOut(from: origin, fromSize: originSize, look: NotchMascotSupport.look(),
                              mood: mascotRestingMood, grabbedAt: pointer)
        // The friend was already out: now that both are, their first play comes
        // before long, and the friend is no longer alone out there.
        if mascotFriendOut {
            mascotGang.cameOut()
            mascotFriendWork?.cancel(); mascotFriendWork = nil
        }
        // On a walk of its own its friend comes along, and pulled out too
        // where the island has no place for the friend to wait.
        if NotchMascotSupport.desktopFriend() != nil,
           NotchMascotRoam.friendComesAlong(grabbed: pointer != nil, friendRestsInIsland: mascotFriendRests(on: geometry)) {
            scheduleMascotFriend(after: NotchMascotRoam.friendDelay)
        }
    }

    /// The friend hops out of its wing `delay` seconds from now to go with
    /// the companion, if the companion is still out by then.
    private func scheduleMascotFriend(after delay: TimeInterval) {
        mascotFriendWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.mascotFriendWork = nil
            guard self.mascotOnDesktop else { return }
            self.beginMascotFriend(grabbedAt: nil, tagsAlong: true)
        }
        mascotFriendWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// The friend leaves its wing for the desktop: pulled out by the pointer
    /// at `pointer`, or hopping out on its own, outward, with nil.
    private func beginMascotFriend(grabbedAt pointer: CGPoint?, tagsAlong: Bool = false) {
        guard !mascotFriendOut, NotchMascotSupport.roamsDesktop(), let look = NotchMascotSupport.desktopFriend(),
              let rest = mascotFriendEntrance() else { return }
        mascotFriendTagsAlong = tagsAlong
        mascotGang.cameOut()
        mutatePresentation { mascotFriendOut = true }
        mascotFriend.comeOut(from: rest.center, fromSize: rest.size, look: look, mood: mascotRestingMood,
                             grabbedAt: pointer, hop: mascotSide.other == .left ? -1 : 1)
    }

    /// Where the friend goes back into the closed island: its wing, or,
    /// where there is none, behind the camera like the companion. Nil with
    /// the island stopped.
    func mascotFriendEntrance() -> (center: CGPoint, size: CGFloat, screenTop: CGFloat)? {
        guard running, panel != nil else { return nil }
        if let pair = mascotCapsulePair(on: geometry) {
            let width = restingCapsuleSize(on: geometry).width
            let top = geometry.screen.maxY - geometry.floatingDrop
            return (CGPoint(x: geometry.screen.midX + pair.friend.rest - width / 2, y: top - pair.friend.baseline),
                    pair.friend.size, geometry.screen.maxY)
        }
        guard !geometry.floats, geometry.restingWingWidth > 0 else { return mascotDesktopEntrance() }
        let track = mascotFriendTrack(on: geometry)
        return (CGPoint(x: geometry.screen.midX + track.rest - geometry.collapsed.width / 2,
                        y: geometry.screen.maxY - track.baseline), track.size, geometry.screen.maxY)
    }

    /// The friend landed back in its wing.
    func mascotFriendCameHome() {
        mascotGang.wentIn()
        mascotFriendTagsAlong = false
        mutatePresentation { mascotFriendOut = false }
    }

    /// Both go back into the island, one after the other, so neither is
    /// left out on the desktop on its own: the friend follows the companion
    /// home, or the companion the friend.
    func dismissBothToIsland() {
        mascotGang.cancel()
        mascotFriendWork?.cancel(); mascotFriendWork = nil
        if mascotOnDesktop { mascotDesktop.goHome() }
        if mascotFriendOut { mascotFriend.goHome() }
    }

    func dismissMascotFriend() {
        mascotGang.wentIn()
        mascotFriendWork?.cancel(); mascotFriendWork = nil
        mascotFriendTagsAlong = false
        mascotFriend.dismiss()
        if mascotFriendOut { mascotFriendOut = false }
    }

    /// The friend resting in the island answers `event` with its own take
    /// on it a moment later.
    func echoMascotFriend(_ event: NotchMascotReactionEvent?) {
        mascotFriendEchoWork?.cancel(); mascotFriendEchoWork = nil
        guard !mascotIslandPlaying, let event, let echo = NotchMascotPlay.echo(of: event.reaction),
              mascotFriendRests(on: geometry) else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.mascotFriendEchoWork = nil
            self?.mascotFriendReaction = NotchMascotReactionEvent(id: UUID(), reaction: echo, start: CACurrentMediaTime())
        }
        mascotFriendEchoWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Double.random(in: NotchMascotPlay.echoDelay), execute: work)
    }

    /// Out on the desktop, it keeps the look and the face the island would
    /// give it, and so does its friend; a friend no longer picked goes in.
    func syncMascotDesktop() {
        let friend = NotchMascotSupport.desktopFriend()
        let newlyPicked = friend != nil && friend?.style != mascotFriendPicked
        mascotFriendPicked = friend?.style
        if mascotFriendOut {
            if let friend {
                mascotFriend.configure(look: friend, mood: mascotRestingMood)
            } else {
                mascotFriend.goHome()
            }
        }
        // Out there, they bob along to the music.
        if mascotOnDesktop || mascotFriendOut {
            let dancing = NowPlayingService.shared.playback?.isPlaying == true
                && UserDefaults.standard.bool(forKey: DefaultsKey.notchMascotDances)
            mascotGang.syncMusic(dancing: dancing)
        }
        guard mascotOnDesktop else { return }
        mascotDesktop.configure(look: NotchMascotSupport.look(), mood: mascotRestingMood)
        // A friend picked while it is out joins it, unless the island keeps
        // a place where the friend waits to be pulled out.
        if newlyPicked, !mascotFriendOut, mascotFriendWork == nil,
           NotchMascotRoam.friendComesAlong(grabbed: true, friendRestsInIsland: mascotFriendRests(on: geometry)) {
            scheduleMascotFriend(after: NotchMascotRoam.friendDelay)
        }
    }

    /// The companion leaves the island for the Command Bar's drop, and comes
    /// back to rest once the drop has risen into it again. Back from a drop
    /// it saw rise, it hops out from behind the camera to its place,
    /// wearing `homecoming` until it lands, unless it hides in the island.
    func setMascotInBar(_ away: Bool, homecoming: NotchMascotMood? = nil) {
        guard away != mascotInBar else { return }
        if away, mascotVisit != nil { endMascotVisit() }
        let home = homecoming.flatMap { mood -> NotchMascotVisit? in
            guard !away, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, NotchMascotSupport.isEnabled(),
                  !mascotTucked, idleContent == .none, compactActivity == nil, canHostMascotVisit(returning: true)
            else { return nil }
            return NotchMascotVisit(id: UUID(), kind: .home, greeting: mood, start: CACurrentMediaTime())
        }
        mutatePresentation {
            mascotInBar = away
            if let home { mascotVisit = home }
        }
        guard let home else { return }
        mascotVisitWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.endMascotVisit() }
        mascotVisitWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + home.duration + 0.1, execute: work)
    }
}
