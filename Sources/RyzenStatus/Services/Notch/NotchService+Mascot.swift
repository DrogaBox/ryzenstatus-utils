// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// The companion in the island: when it shows, where it stands and what it looks like.
extension NotchService {
    /// The companion as the island last synced its preferences. The views
    /// read this rather than the live preference, so switching it off takes
    /// it away only once its farewell is set up, with no frame between where
    /// it is simply gone.
    var mascotOn: Bool { mascotWasEnabled ?? false }

    /// The camera side it rests on, as the island last synced it, so a side
    /// changed in Settings moves it only together with the stroll across.
    var mascotSide: NotchMascotSide { mascotSideAtSync ?? NotchMascotSupport.side() }

    /// The companion rests in the closed island when nothing else is there,
    /// unless it hides in the island.
    var mascotAtRest: Bool { mascotOn && idleContent == .none && !mascotInBar && !mascotOnDesktop && !mascotTucked }

    /// The face it keeps at rest: wide awake while Keep Awake holds the Mac up.
    var mascotRestingMood: NotchMascotMood { KeepAwakeManager.shared.isActive ? .alert : .idle }

    /// Whether the closed island on `geometry` draws the companion: resting,
    /// or strolling through, where its wings fit beside the camera. A capsule
    /// holds it inside, as it holds the charge.
    func mascotShows(on geometry: NotchGeometry) -> Bool {
        // Resting means the island has no live activity to occupy its place.
        // Visits remain visible over content as intentional, temporary reactions.
        // A companion whose desktop self is still out never shows here, even
        // if a flag and the window ever disagree.
        (mascotRestsInView || mascotVisit != nil) && (geometry.floats || geometry.restingWingWidth > 0)
            && !mascotDesktop.isOut
    }

    /// The friend that lives with it, while it is in the island.
    var mascotFriendLook: NotchMascotLook? {
        mascotFriendOut || mascotFriend.isOut ? nil : NotchMascotSupport.desktopFriend()
    }

    /// A friend picked, at home and free to rest in the closed island,
    /// wherever the island finds it room.
    var mascotFriendAtHome: Bool {
        mascotOn && idleContent == .none && !mascotInBar && !mascotTucked && mascotFriendLook != nil
    }

    /// Whether the closed island on `geometry` keeps the friend: in the wing
    /// on the camera's other side, or at a capsule's other end, beyond what
    /// the capsule reads in its middle.
    func mascotFriendRests(on geometry: NotchGeometry) -> Bool {
        guard mascotFriendAtHome else { return false }
        if geometry.floats { return mascotCapsulePair(on: geometry) != nil }
        return geometry.restingWingWidth > 0
    }

    /// The companion and its friend at a resting capsule's two ends on
    /// `geometry`, with a friend picked, around whatever the middle reads.
    func mascotCapsulePair(on geometry: NotchGeometry) -> (companion: NotchMascotTrack, friend: NotchMascotTrack)? {
        guard geometry.floats, NotchMascotSupport.desktopFriend() != nil else { return nil }
        return NotchMascotSupport.capsulePair(mascotCapsuleTrack(width: restingCapsuleSize(on: geometry).width,
                                                                 on: geometry),
                                              inset: NotchMascotSupport.capsulePairInset(geometry), side: mascotSide)
    }

    /// A resting capsule's track `width` wide on `geometry`.
    func mascotCapsuleTrack(width: CGFloat, on geometry: NotchGeometry) -> NotchMascotTrack {
        NotchMascotSupport.track(stripWidth: width, stripHeight: geometry.stripHeight, wing: 0, cameraWidth: 0,
                                 floats: true, bodyHeight: geometry.stripBodyHeight)
    }

    /// The friend steps out of sight while the companion walks over its
    /// wing, or anywhere through a capsule.
    var mascotFriendSteppedAside: Bool {
        guard let visit = mascotVisit else { return false }
        return geometry.floats || visit.kind.crossesTheIsland
    }

    /// Where the friend rests in the closed island on `geometry`.
    func mascotFriendTrack(on geometry: NotchGeometry) -> NotchMascotTrack {
        if let pair = mascotCapsulePair(on: geometry) { return pair.friend }
        return NotchMascotSupport.track(stripWidth: geometry.collapsed.width, stripHeight: geometry.stripHeight,
                                        wing: geometry.restingWingWidth, cameraWidth: geometry.cameraWidth,
                                        floats: false, bodyHeight: geometry.stripBodyHeight, side: mascotSide.other)
    }

    /// The companion needs the menu bar measured to know where its wings fit.
    var mascotWantsRoom: Bool { NotchMascotSupport.isEnabled() }

    /// A visit needs the closed island on screen with room for the companion,
    /// whatever it shows. The companion coming back from the bar is not out in it.
    func canHostMascotVisit(returning: Bool = false) -> Bool {
        showsSystemFeedback && !hiddenUntilHover && (returning || (!mascotInBar && !mascotOnDesktop))
            && !expanded && !peeking && !dragPlaceholder && notice == nil
            && captureControls == nil && !showsCompactActivityPicker && !fullscreenCompact
            && panel?.isVisible == true && mascotHasRoom
    }

    /// Whether the closed island has room for the companion: a wing beside
    /// the camera wide enough for it, at rest or in the activity's strip,
    /// or a capsule.
    private var mascotHasRoom: Bool {
        guard let activity = compactActivity else { return geometry.floats || geometry.restingWingWidth > 0 }
        return mascotTrack(overActivityStrip: compactStripSize(for: activity, companion: compactCompanion)) != nil
    }

    /// Where the companion comes out over the activity strip of `size` the
    /// island shows, or nil when that strip has no room for it.
    func mascotTrack(overActivityStrip size: CGSize) -> NotchMascotTrack? {
        // Switched off, a visit under way still plays out over the strip.
        guard mascotOn || mascotVisit != nil else { return nil }
        return NotchMascotSupport.track(overActivity: geometry.floats ? geometry : compactActivityGeometry, size: size,
                                        side: mascotSide)
    }

    /// It rests in the closed island now, rather than only visiting it.
    var mascotRestsInView: Bool { mascotAtRest && compactActivity == nil }

    /// Open beside a camera, the island keeps the companion where it rests
    /// closed, in the top row beside the camera, so the island opens around
    /// it. The row must leave it room: free when the header sits below the
    /// camera, or past the title or the actions on its side of the camera.
    var mascotResidentShows: Bool {
        guard mascotOn, !mascotInBar, !mascotOnDesktop, expanded, !showingCommandBar, captureControls == nil,
              !dragPlaceholder, !noticeExpanded, geometry.isNotched, !geometry.floats else { return false }
        let header = expandedGeometry
        guard header.headerCameraGap > 0 else { return true }
        let side = (contentSize.width - header.headerCameraGap) / 2
        let lane = NotchMascotSupport.residentLane(stripHeight: geometry.stripHeight)
        switch mascotSide {
        case .left:
            // A level shown in the header, or the sections' search, fills that side.
            guard !showingSections, notice?.level == nil else { return false }
            return header.headerTitleWidth + lane <= side
        case .right:
            return headerActionsWidth + lane <= side
        }
    }

    /// Open below the menu bar, the floating island leaves the companion up
    /// in the bar, where it rests while the island is closed, to watch what
    /// happens below, as the open island beside a camera keeps it, tucked
    /// away or not. Not in full screen, with no bar to stand in, nor while
    /// it is out in the Command Bar.
    private var mascotPerches: Bool {
        running && !suspended && expanded && geometry.floatsBelowMenuBar && !hiddenInFullscreen
            && mascotOn && !mascotInBar && !mascotOnDesktop && captureControls == nil && !dragPlaceholder
            && windowHost != nil && NotchMascotSupport.perchesWhenOpen()
    }

    func syncMascotPerch() {
        if mascotPerches {
            // The friend that lives with it perches too, on the other side,
            // unless it is out on the desktop.
            let friend = mascotFriendOut ? nil : NotchMascotSupport.desktopFriend()
            mascotPerch.show(geometry: geometry, look: NotchMascotSupport.look(), mood: mascotRestingMood,
                             visibleInCaptures: NotchSupport.showsInCaptures(), side: friend == nil ? 0 : -1)
            if let friend {
                mascotFriendPerch.show(geometry: geometry, look: friend, mood: mascotRestingMood,
                                       visibleInCaptures: NotchSupport.showsInCaptures(), side: 1)
            } else if mascotFriendPerch.isShown {
                mascotFriendPerch.hide()
            }
        } else {
            if mascotPerch.isShown { mascotPerch.hide() }
            if mascotFriendPerch.isShown { mascotFriendPerch.hide() }
        }
    }

    /// The header's actions beside the camera: its menu, and the update
    /// button while one is offered or under way.
    private var headerActionsWidth: CGFloat {
        switch UpdateService.shared.state {
        case .available, .downloading, .installing: return 28 + 6 + 120
        default: return 28
        }
    }

    /// Where the open island keeps it, in a surface `width` wide: the same
    /// place beside the camera it rests in when the island is closed.
    func mascotResidentTrack(surfaceWidth width: CGFloat) -> NotchMascotTrack {
        let wing = (width - geometry.cameraWidth) / 2
        return NotchMascotSupport.track(stripWidth: width, stripHeight: geometry.stripHeight,
                                        wing: wing, cameraWidth: geometry.cameraWidth, floats: false,
                                        bodyHeight: geometry.stripBodyHeight, side: mascotSide)
    }
}
