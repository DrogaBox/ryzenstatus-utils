// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import CoreGraphics
import Foundation

/// Going back to a Safari video in full screen, and turning around while a
/// desktop is still sliding.
enum FullScreenVideoTests {
    private static func window(_ id: CGWindowID, _ title: String, app: String = "Safari", pid: pid_t = 101,
                               fullScreen: Bool = false, elsewhere: Bool = false) -> SwitcherItem {
        SwitcherItem.window(id: id, title: title, appName: app, pid: pid, isOnScreen: !elsewhere,
                            isFullscreen: fullScreen, frame: .zero).withHiddenSpaceState(elsewhere)
    }

    static func run(_ suite: TestSuite) {
        let browser = window(1, "Video page"), other = window(2, "Notes", app: "Notes", pid: 102)
        let video = window(3, "", fullScreen: true, elsewhere: true)
        func entries(_ items: [SwitcherItem], here: Bool = false) -> [Int] {
            SwitcherSupport.appGroups(items: items, currentSpaceOnly: here).map(\.representativeIndex)
        }
        suite.expect(entries([other, browser, video]) == [0, 2],
                     "Safari's icon goes back to the full-screen video, not to the page it left behind")
        suite.expect(entries([other, browser, video], here: true) == [0, 1],
                     "with only this desktop listed it stays on this desktop")
        suite.expect(entries([browser, window(3, "", fullScreen: true)]) == [0],
                     "a video that is already in view changes nothing")
        suite.expect(!window(4, "", app: "Game", fullScreen: true).isFullscreenVideo
                     && !window(5, "Page", fullScreen: true).isFullscreenVideo,
                     "another app's untitled window, or a titled Safari one, is not a video")

        func stage(here: Bool, raised: Bool, video: Bool) -> SpaceHopSupport.FirstStage {
            SpaceHopSupport.firstStage(appHasWindowOnVisibleSpace: here, directRaiseSucceeded: raised,
                                       isFullscreenVideo: video)
        }
        suite.expect(stage(here: true, raised: true, video: true) == .moveASpace,
                     "the move to a video is asked for at once: Safari takes the raise and does not travel")
        suite.expect(stage(here: true, raised: true, video: false) == .waitForActivationTravel
                     && stage(here: true, raised: false, video: false) == .moveASpace
                     && stage(here: false, raised: true, video: true) == .waitForActivationTravel,
                     "every other window travels as before")

        func leftover(_ now: Set<UInt64>, hidden: Bool) -> SpaceHopSupport.LeftoverTravel {
            SpaceHopSupport.leftoverTravel(visibleBefore: [10], visibleNow: now, targetIsHidden: { hidden })
        }
        suite.expect(leftover([10], hidden: true) == .stillSliding, "a slide is watched until it lands")
        suite.expect(leftover([11], hidden: true) == .hidesTarget,
                     "one that lands away from the window chosen meanwhile is turned around")
        suite.expect(leftover([11], hidden: false) == .harmless, "one that lands on it is left alone")
        let activator = SourceText.service("Switcher/WindowActivator.swift")
        suite.expect(activator.contains("SpaceHop.afterLeftoverTravel(hiding: windowID) {\n                guard isCurrentActivation(generation)"),
                     "and a later choice of the user's cancels it")
    }
}
