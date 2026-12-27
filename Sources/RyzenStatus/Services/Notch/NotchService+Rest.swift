// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// What the island is when nothing is open: hidden until the pointer comes, floating, a capsule, or empty.
extension NotchService {
    var hiddenUntilHover: Bool {
        !hiddenInFullscreen && UserDefaults.standard.bool(forKey: DefaultsKey.notchHideUntilHover)
            && UserDefaults.standard.bool(forKey: DefaultsKey.notchOpenOnHover)
            && !expanded && !peeking && !dragPlaceholder && captureControls == nil
            // Set to show activity, it comes into sight while one runs or a
            // notice shows. Closed beside a simulated cutout with no room
            // from the menus, it draws no activity, so it keeps waiting for
            // the pointer to reach its place.
            && !(NotchSupport.hiddenShowsActivity() && (notice != nil
                || compactActivity != nil && (geometry.isNotched || geometry.compactSideRoom != nil)))
    }

    /// The floating style, closed, with no activity, notice or resting
    /// content of its own below the menu bar.
    private var floatsAtRestBelowMenuBar: Bool {
        geometry.floatsBelowMenuBar && !hiddenInFullscreen && !expanded && !peeking && notice == nil
            && !dragPlaceholder && captureControls == nil && compactActivity == nil && departingMusic == nil
            && idleContent == .none && restingCenterText == nil
    }

    /// The center reading a capsule rests with when it has nothing else to
    /// rest with, beside the companion when it shows.
    var restingCenterText: String? {
        guard geometry.floats, compactActivity == nil, idleContent == .none else { return nil }
        return capsuleCenterText
    }

    /// At rest beside the companion, a playing song's reading gives way to
    /// the visualizer once the song has been named, as the music strip's does.
    var restingVisualizes: Bool {
        guard restingCenterText != nil, NotchCapsuleCenter.current() == .song,
              NowPlayingService.shared.playback?.isPlaying == true else { return false }
        return NotchMusicVisualizerSupport.shows(
            mode: .current(), named: capsuleMusicTitleShown, playing: true,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    /// A capsule at rest: bare, or as wide as its center reading or the visualizer.
    func restingCapsuleSize(on geometry: NotchGeometry) -> CGSize {
        guard let text = restingCenterText else {
            if mascotShows(on: geometry) || mascotFriendAtHome {
                let track = mascotCapsuleTrack(width: geometry.collapsed.width, on: geometry)
                let inset = NotchMascotSupport.capsulePairInset(geometry)
                let pairFloor = (inset + track.size / 2) * 2 + track.size + 16
                // The mascots may widen a bare pill so both sit at its ends, but
                // never past the camera housing — a length set by hand still holds.
                let base = geometry.restingSize(showsContent: false)
                return CGSize(width: min(max(base.width, pairFloor), geometry.cameraWidth), height: base.height)
            }
            return geometry.restingSize(showsContent: false)
        }
        return NotchCapsuleLayout.restingCenterSurface(text: text, companion: mascotShows(on: geometry),
                                                       friend: mascotFriendAtHome,
                                                       visualizer: restingVisualizes, geometry: geometry)
    }

    /// Nothing at all to show, not even the companion: nothing is drawn, and
    /// a thin strip under the menu bar stands in for the island.
    var floatsWithNothingToShow: Bool {
        floatsAtRestBelowMenuBar && !mascotShows(on: geometry) && !mascotFriendRests(on: geometry)
    }

    /// The companion alone at rest below the menu bar, with no surface under it.
    var floatsWithCompanionOnly: Bool {
        floatsAtRestBelowMenuBar && (mascotShows(on: geometry) || mascotFriendRests(on: geometry))
    }

    /// The empty floating island stays off screen until the pointer reaches its strip.
    var floatingRestHidden: Bool { floatsWithNothingToShow && !inside }

    /// Whether a screen point is over the closed island for hovering: its
    /// surface, or for an empty floating island, the strip under the bar.
    func restingHoverContains(_ point: CGPoint) -> Bool {
        if watchesHiddenHover { return geometry.contains(point, in: geometry.collapsed) }
        if floatsWithNothingToShow || floatsWithCompanionOnly,
           geometry.floatingHoverStrip?.contains(point) == true { return true }
        return geometry.contains(point, in: surfaceSize)
    }

    /// Full screen keeps a clickable black cutout until the user opens it.
    var fullscreenCompact: Bool {
        hiddenInFullscreen && !expanded && !peeking
    }

    /// A simulated cutout covers no camera, so in full screen it stays out
    /// of the picture until the configured hover or a shortcut opens it.
    var hiddenAtRestInFullscreen: Bool {
        fullscreenCompact && !geometry.isNotched
    }

    /// Full-screen hover is opt-in independently of the opening mode used
    /// on the desktop. Hiding full-screen content alone never enables it.
    var hoverOpeningEnabled: Bool {
        hiddenInFullscreen ? UserDefaults.standard.bool(forKey: DefaultsKey.notchHoverInFullscreen)
            : UserDefaults.standard.bool(forKey: DefaultsKey.notchOpenOnHover)
    }

    var closesAfterClick: Bool {
        !UserDefaults.standard.bool(forKey: DefaultsKey.notchOpenOnHover)
            && UserDefaults.standard.bool(forKey: DefaultsKey.notchCloseOnPointerExit)
    }

    /// Out of sight at rest, the island has no window for the pointer to
    /// enter, so hover follows the pointer over its place instead.
    var watchesHiddenHover: Bool {
        hiddenUntilHover || (hiddenAtRestInFullscreen && !dragPlaceholder && captureControls == nil
            && hoverOpeningEnabled)
    }

    /// A Mac without a battery has no charge to show, so a saved battery
    /// choice rests empty there; playing music still shows as before.
    var idleContent: NotchIdleContent {
        let content = NotchSupport.visibleIdleContent(isPlaying: !awaitsTrackNotice && NowPlayingService.shared.playback?.isPlaying == true)
        return content == .battery && !PowerSampler.hasInternalBattery ? .none : content
    }
}
