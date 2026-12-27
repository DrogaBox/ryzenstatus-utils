// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// Swipes and pulls.
extension NotchService {
    func syncGestures() {
        if !NotchGestureSupport.isEnabled() { resetGesture() }
        panel?.handleScroll = { [weak self] event in self?.handleScroll(event) ?? false }
    }

    /// The gallery steps its rows from the wheel; every other scroll over the
    /// island is a gesture candidate.
    private func handleScroll(_ event: NSEvent) -> Bool {
        handleSectionScroll(event) || handleGesture(event)
    }

    private func handleSectionScroll(_ event: NSEvent) -> Bool {
        guard running, !suspended, expanded, showingSections, let panel, !trackingMenu,
              event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else {
            sectionScroll = NotchSectionScroll()
            return false
        }
        let screenPoint = panel.convertPoint(toScreen: event.locationInWindow)
        // The header keeps its own gesture; the tiles and the rest of the body step rows.
        guard windowHost?.containsSurface(screenPoint) == true,
              panel.frame.maxY - screenPoint.y > expandedGeometry.headerTopInset + expandedGeometry.headerRowHeight else {
            sectionScroll = NotchSectionScroll()
            return false
        }
        let steps = sectionScroll.steps(deltaY: Double(event.scrollingDeltaY), timestamp: event.timestamp,
                                        precise: event.hasPreciseScrollingDeltas, hasPhase: !event.phase.isEmpty,
                                        began: event.phase.contains(.began),
                                        ended: !event.phase.intersection([.ended, .cancelled]).isEmpty,
                                        momentum: !event.momentumPhase.isEmpty)
        if steps != 0 { scrollSections(by: steps) }
        return true
    }

    /// Forgets the scroll sequence; an island following it goes back to rest.
    private func resetGesture() {
        gesture = NotchGestureSupport()
        pullWatchdog?.cancel(); pullWatchdog = nil
        windowHost?.releasePull()
    }

    private func handleGesture(_ event: NSEvent) -> Bool {
        let handled = followGesture(event)
        // Whatever ended the pull without opening or closing, the island
        // goes back; an opening or closing has already taken its shape.
        if !gesture.isPulling { windowHost?.releasePull() }
        return handled
    }

    private func followGesture(_ event: NSEvent) -> Bool {
        guard running, !suspended, NotchGestureSupport.isEnabled(), let panel,
              !trackingMenu, captureControls == nil, !heldDrag,
              event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else {
            resetGesture()
            return false
        }
        let screenPoint = panel.convertPoint(toScreen: event.locationInWindow)
        guard windowHost?.contains(screenPoint) == true else { resetGesture(); return false }
        let fromTop = panel.frame.maxY - screenPoint.y
        let inHeader = NotchSupport.gestureIsOverHeader(expanded: expanded, peeking: peeking,
                                                       fromTop: fromTop, safeTop: expanded ? expandedGeometry.headerTopInset : geometry.safeContentTop,
                                                       height: expanded ? expandedGeometry.headerRowHeight : NotchLayout.headerHeight)
        let interaction = NotchGestureSupport.nativeInteraction(at: panel.contentView?.hitTest(event.locationInWindow))
        let musicSurface = modules.contains(.music)
            && (compactMusicIsVisible || noticeIsTrackInfo
                || (expanded && selected == .music && !showingAppPanel && !showingSections && !showingCommandBar))
        let vertical = NotchGestureSupport.allowsVertical(expanded: expanded, inHeader: inHeader,
                                                          musicSurface: musicSurface,
                                                          control: interaction.control, scroll: interaction.scroll)
        // Over another closed activity, a sideways swipe steps through the
        // activities the picker offers, as choosing the next one there.
        let activitySurface = !musicSurface && compactActivityIsVisible && compactActivities.count > 1
        // An open page with neighbours swipes sideways to them, as Spaces do,
        // from its top row or anywhere on a page that is not the player.
        let panelSurface = expanded && !peeking && modules.count > 1 && !showingAppPanel && selectedMetric == nil
            && !showingSections && !showingCommandBar
        let panels = panelSurface && (inHeader || !musicSurface)
        let horizontal = !interaction.control && !interaction.scroll
            && (panels || (!inHeader && (musicSurface || activitySurface)))
        let dismissible = notice != nil && !expanded && !peeking
        // Only a trackpad, which reports where the fingers are, is followed;
        // a wheel opens and closes in steps, and so does Reduce Motion. An
        // opening or closing a pull committed to finishes before another starts.
        let pull = event.hasPreciseScrollingDeltas && !event.phase.isEmpty
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let x = NotchGestureSupport.movement(Double(event.scrollingDeltaX), precise: event.hasPreciseScrollingDeltas,
                                             inverted: event.isDirectionInvertedFromDevice)
        let y = NotchGestureSupport.movement(Double(event.scrollingDeltaY), precise: event.hasPreciseScrollingDeltas,
                                             inverted: event.isDirectionInvertedFromDevice)
        guard let action = gesture.handle(x: x, y: y, timestamp: event.timestamp,
                                          began: event.phase.contains(.began),
                                          ended: !event.phase.intersection([.ended, .cancelled]).isEmpty,
                                          momentum: !event.momentumPhase.isEmpty,
                                          precise: event.hasPreciseScrollingDeltas,
                                          hasPhase: !event.phase.isEmpty,
                                          allowVertical: vertical && !pullCommit.isSettling,
                                          allowHorizontal: horizontal, expanded: expanded,
                                          dismissible: dismissible, pull: pull,
                                          cancelled: event.phase.contains(.cancelled)) else { return false }
        switch action {
        case .pull(let displacement):
            // The island changed under the fingers, as when hovering opened
            // it: it no longer follows them, and lifting decides as before.
            guard displacement == 0 || (displacement > 0) != expanded else { return true }
            windowHost?.pull(CGFloat(displacement))
            watchPull()
        case .retract:
            windowHost?.releasePull()
        case .open, .close:
            let pulled = windowHost?.isPulled == true
            if action == .open { open() } else { collapse() }
            if pulled { settleCommit() }
        case .dismiss:
            guard notice != nil, !expanded else { resetGesture(); return false }
            dismissNotice()
            provideHapticFeedback()
        case .forward, .back:
            if panels {
                // Fingers moving left bring in what lies to the right, as Spaces do.
                // Changing the page taps on its own.
                stepPanel(backwards: action == .back)
                return true
            }
            if musicSurface {
                NowPlayingService.shared.skipFromGesture(forward: action == .forward)
            } else if activitySurface {
                stepCompactActivity(forward: action == .forward)
            } else {
                resetGesture(); return false
            }
            // Opening taps on its own; a skip or a step has nothing else to feel.
            provideHapticFeedback()
        }
        return true
    }

    /// Until the island settles into what a pull committed to, no new pull
    /// starts over it. The token keeps an earlier commit's late report from
    /// ending a newer one.
    private func settleCommit() {
        guard let windowHost else { return }
        let token = pullCommit.begin()
        windowHost.whenSettled { [weak self] in self?.pullCommit.finish(token) }
        // A motion cut short by another can settle late; gestures never stay blocked.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.pullCommit.finish(token) }
    }

    /// A pull whose fingers never report lifting, as when the sequence goes
    /// to another window, must not leave the island stretched.
    private func watchPull() {
        pullWatchdog?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.gesture.isPulling else { return }
            self.resetGesture()
        }
        pullWatchdog = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }

    /// The next or previous closed activity, wrapping at either end.
    private func stepCompactActivity(forward: Bool) {
        let activities = compactActivities
        guard activities.count > 1, let current = compactActivity,
              let index = activities.firstIndex(of: current) else { return }
        let next = (index + (forward ? 1 : activities.count - 1)) % activities.count
        selectCompactActivity(activities[next])
    }

    /// Spaces stop at the first and last desktop; the swipe does too, and the
    /// keyboard's Control-Tab keeps the wrapping cycle.
    private func stepPanel(backwards: Bool) {
        guard let next = NotchSupport.steppedItem(from: selected, in: modules, backwards: backwards),
              next != selected else {
            windowHost?.bumpContent(forward: !backwards)
            return
        }
        open(next, takeFocus: nil)
    }

    /// One open page giving way to another slides along the page order;
    /// anything else entering or leaving, such as a detail or the gallery, fades.
    func pageSlide(to destination: NotchModule, appPanel: Bool, metric: MetricDetailKind?,
                           sections: Bool) -> NotchContentTransition {
        guard destination != selected, !showingCommandBar, !showingAppPanel, !appPanel, selectedMetric == nil,
              metric == nil, !showingSections, !sections,
              let from = modules.firstIndex(of: selected), let to = modules.firstIndex(of: destination) else {
            return .replace
        }
        return to > from ? .slideNext : .slidePrevious
    }
}
