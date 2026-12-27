// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// What it hears about (music, agents, the calendar, a countdown) and what it does then.
extension NotchService {
    func syncMascotSide() {
        let side = NotchMascotSupport.side()
        let previous = mascotSideAtSync
        // A visit under way finishes on the side it set out on, or its path
        // would turn around mid-way; the side chosen since follows once it
        // is over.
        guard previous == nil || mascotVisit == nil else { return }
        mascotSideAtSync = side
        // Across, behind the camera, closed or where the open island keeps it.
        guard let previous, previous != side, !geometry.floats,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              mascotResidentShows || (mascotRestsInView && canHostMascotVisit()) else { return }
        let cross = NotchMascotVisit(id: UUID(), kind: .cross, greeting: .wink, start: CACurrentMediaTime())
        mutatePresentation { mascotVisit = cross }
        mascotVisitWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.endMascotVisit() }
        mascotVisitWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + cross.duration + 0.1, execute: work)
    }

    /// Keep Awake starting or ending. Checked as the island refreshes too: a
    /// timed session sets its end first, and the refresh for that can draw
    /// the session's strip before word of the session itself arrives, too
    /// late for the companion to stay and react where it rested.
    func syncMascotKeepAwake() {
        let active = KeepAwakeManager.shared.isActive
        let saw = mascotSawKeepAwake
        // Noted first: the reaction refreshes the island, which looks again.
        mascotSawKeepAwake = active
        // The value it starts with is no news.
        guard let saw, saw != active, NotchMascotSupport.isEnabled() else { return }
        objectWillChange.send()
        reactMascot(active ? .perk : .yawn)
    }

    /// An AI agent getting to work where the companion rests: it stays in its
    /// wing with a ready face as the agent's strip takes its place, then
    /// goes behind the camera and leaves the agent's mark there. Checked as
    /// the island refreshes, before that strip is drawn, at most once in a
    /// while.
    func syncMascotAgents() {
        // Agents already at work when the app opens are no news: their logs
        // are read after the island first shows.
        guard AgentUsageService.shared.snapshot.loaded else { return }
        let working = hasAgentActivity
        let saw = mascotSawAgents
        mascotSawAgents = working
        guard saw == false, working, mascotRestedInView, NotchMascotSupport.reacts() else { return }
        let now = CACurrentMediaTime()
        guard now - lastMascotAgentStart > NotchMascotSupport.agentStartInterval else { return }
        lastMascotAgentStart = now
        reactMascot(.ready, patience: 1)
    }

    /// The event the island counted down to begins: the companion bounces,
    /// beside its time left or where it rests.
    func syncMascotCalendar() {
        let countdown = NotchCalendarService.shared.countdown
        defer { mascotSawCountdown = countdown }
        guard NotchMascotSupport.eventBegan(from: mascotSawCountdown, to: countdown, at: Date()) else { return }
        reactMascot(.bounce)
    }

    /// Music started: once the song's strip has settled, the companion comes
    /// out to bob along, if the music still plays, at most once in a while.
    func mascotHearsMusic() {
        let now = CACurrentMediaTime()
        guard NotchMascotSupport.reacts(), now - lastMascotGroove > NotchMascotSupport.grooveInterval else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + NotchMascotSupport.grooveDelay) { [weak self] in
            guard NowPlayingService.shared.playback?.isPlaying == true else { return }
            self?.reactMascot(.groove, patience: 3)
        }
    }

    /// Something happened the companion can react to. It plays where it
    /// rests, or out from behind the camera over whatever the closed island
    /// shows, now or as soon as the island closes again, if it does soon
    /// enough, and never twice in a row.
    /// `delay` holds it back a moment, so a reaction asked for right after
    /// takes its place, as a command's own does the Command Bar's cheer.
    func reactMascot(_ reaction: NotchMascotReaction, patience: TimeInterval = NotchMascotReactionGate.patience,
                     after delay: TimeInterval = 0, countsAsMoment: Bool = true) {
        guard NotchMascotSupport.reacts() else { return }
        // Something that happened comes before a game between the two.
        if mascotIslandPlaying { endMascotIslandPlay() }
        // Something it reacted to is a moment shared; its own celebrations are not.
        if countsAsMoment { NotchMascotBondStore.shared.record(.moment) }
        // A friend out on the desktop answers it there, a moment later.
        mascotGang.echo(reaction)
        // Out on the desktop, it plays it where it stands.
        if mascotOnDesktop {
            if mascotReactionGate.admits(reaction, at: CACurrentMediaTime()) { mascotDesktop.react(reaction) }
            return
        }
        // A notice on screen that shows the companion plays it there already.
        if notice?.mascot == reaction, noticeCanPresent {
            _ = mascotReactionGate.admits(reaction, at: CACurrentMediaTime())
            return
        }
        let now = CACurrentMediaTime()
        pendingMascotReaction = (reaction, now + delay + patience, now + delay)
        flushMascotReaction()
    }

    /// The magic word: the companion comes out if it is not, and the next
    /// rare encounter in turn passes it by, whatever the hour.
    func summonMascotEncounter() {
        guard NotchMascotSupport.isEnabled() else { return }
        let wasOut = mascotOnDesktop
        if !wasOut { beginMascotDesktop(grabbedAt: nil) }
        DispatchQueue.main.asyncAfter(deadline: .now() + (wasOut ? 0.4 : 2.8)) { [weak self] in
            guard let self, self.mascotOnDesktop else { return }
            let all = NotchMascotEncounter.allCases
            for step in 0..<all.count {
                let encounter = all[(self.nextSummonedEncounter + step) % all.count]
                if self.mascotDesktop.meet(encounter) {
                    self.nextSummonedEncounter = (self.nextSummonedEncounter + step + 1) % all.count
                    return
                }
            }
        }
    }
    /// A cheat typed anywhere. The magic words bring what they bring; every
    /// other one is a show the companions out on the desktop put on, the
    /// companion hopping out for it first where it may roam. Kept in the
    /// island, it celebrates there, three times over.
    func playMascotCheat(_ cheat: NotchMascotCheat) {
        guard NotchMascotSupport.isEnabled() else { return }
        let shows = NotchMascotCheatShows.shared
        switch cheat {
        case .xyzzy:
            summonMascotEncounter()
            shows.shake(mascotCheatCast)
            return
        case .plugh:
            previewMascotOccasion()
            shows.shake(mascotCheatCast)
            return
        case .chainreaction:
            shows.shake(mascotCheatCast)
            if mascotOnDesktop {
                NotificationCenter.default.post(name: .notchMascotChainNow, object: nil)
            } else if !startMascotIslandChain(), NotchMascotCheatShows.movesFreely {
                // Nothing to throw in the island: out they come, and the gang throws.
                beginMascotDesktop(grabbedAt: nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                    NotificationCenter.default.post(name: .notchMascotChainNow, object: nil)
                }
            }
            return
        case .party:
            NotificationCenter.default.post(name: .notchMascotSummonGang, object: nil)
        case .motherlode:
            // The gold its banner promises, outside the day's share of luck.
            NotchMascotRPG.collect(gold: NotchMascotCheat.motherlodeGold)
        default:
            break
        }
        let wasOut = mascotOnDesktop
        if !wasOut, NotchMascotCheatShows.movesFreely { beginMascotDesktop(grabbedAt: nil) }
        if !mascotOnDesktop {
            for (index, reaction) in [NotchMascotReaction.celebrate, .bounce, .celebrate].enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(index) * 1.6) { [weak self] in
                    self?.reactMascot(reaction, countsAsMoment: false)
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + (wasOut || !mascotOnDesktop ? 0.25 : 2.6)) { [weak self] in
            guard let self else { return }
            shows.play(cheat, cast: self.mascotCheatCast)
        }
    }
    /// The companions out on the desktop now, guests too: the cast of a cheat's show.
    var mascotCheatCast: [NotchMascotDesktop] { mascotGang.out }

    /// Hands a waiting reaction to the companion once the closed island shows
    /// with room for it, and no visit is under way. A countdown it watches
    /// ends once the timer's strip is no longer the one the island shows.
    func flushMascotReaction() {
        if mascotVisit?.kind.watchesTimer == true, compactActivity != .timer {
            endMascotCountdown(retreating: false)
        }
        guard let pending = pendingMascotReaction else { return }
        let now = CACurrentMediaTime()
        guard now <= pending.deadline, NotchMascotSupport.reacts() else { pendingMascotReaction = nil; return }
        guard now >= pending.notBefore else {
            mascotReactionFlushWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.mascotReactionFlushWork = nil
                self?.flushMascotReaction()
            }
            mascotReactionFlushWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + (pending.notBefore - now), execute: work)
            return
        }
        guard mascotVisit == nil, mascotResidentShows || canHostMascotVisit() else { return }
        // Back at rest as the activity that held its place leaves, it
        // crossfades in there first, and a hop played at once would be half
        // seen over the strip going away: the reaction waits until the island
        // draws it at rest and the crossfade is over.
        if mascotRestsInView, !mascotResidentShows, !mascotBridging {
            guard mascotRestedInView else { return }
            let shows = mascotBackAtRest + NotchMascotMotion.restCrossfade
            if now < shows {
                pendingMascotReaction = (pending.reaction, max(pending.deadline, shows + 0.5), shows)
                flushMascotReaction()
                return
            }
        }
        pendingMascotReaction = nil
        guard mascotReactionGate.admits(pending.reaction, at: now) else { return }
        // Its wait for the next song counts from a groove it played, not one
        // that never came, as when music started right after another reaction.
        if pending.reaction == .groove { lastMascotGroove = now }
        // Open, it plays where the island keeps it beside the camera. An
        // activity that has just taken its place finds it still there.
        if mascotResidentShows || mascotRestsInView {
            let event = NotchMascotReactionEvent(id: UUID(), reaction: pending.reaction, start: now)
            mascotReaction = event
            // Standing in the window's own layer as the island opens or
            // closes, it plays the reaction there too, in step with the one
            // the page or the strip shows once the island settles.
            if mascotBridging { windowHost?.reactMascotBridge(event, lift: mascotBridgeLift) }
        } else {
            beginMascotCameo(pending.reaction, lingering: mascotJustRested && compactActivity != nil)
        }
    }

    /// The last seconds of a countdown the closed island shows: the companion
    /// comes out over the timer's mark and watches the reading run out. A
    /// capsule has no camera to come from, so it stays as it is.
    func watchMascotCountdown(remaining: TimeInterval) {
        guard NotchMascotSupport.reacts(), remaining > 1, mascotVisit == nil, compactActivity == .timer,
              !geometry.floats, canHostMascotVisit() else { return }
        let watch = NotchMascotVisit(id: UUID(), kind: .countdown(remaining), greeting: .idle,
                                     start: CACurrentMediaTime())
        setMascotVisit(watch)
        mascotVisitWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.endMascotVisit() }
        mascotVisitWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + watch.duration, execute: work)
    }

    /// The countdown it watches ran out, stopped or went away. Paused, with
    /// its strip still there, it goes back behind the camera; otherwise the
    /// strip that held it is gone and so is it.
    func endMascotCountdown(retreating: Bool) {
        guard let visit = mascotVisit, case .countdown = visit.kind else { return }
        guard retreating, compactActivity == .timer, !geometry.floats else { endMascotVisit(); return }
        let retreat = NotchMascotVisit(id: UUID(), kind: .retreat, greeting: .idle, start: CACurrentMediaTime())
        setMascotVisit(retreat)
        mascotVisitWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.endMascotVisit() }
        mascotVisitWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + retreat.duration, execute: work)
    }

    /// Over what the closed island shows, the companion comes out from behind
    /// the camera, plays `reaction` where it would rest, and goes back.
    func beginMascotCameo(_ reaction: NotchMascotReaction, lingering: Bool = false) {
        let cameo = NotchMascotVisit(id: UUID(), kind: lingering ? .linger(reaction) : .cameo(reaction), greeting: .idle,
                                     start: CACurrentMediaTime())
        setMascotVisit(cameo)
        mascotVisitWork?.cancel()
        // Its last frame puts it behind the camera, and what it covered comes back.
        let work = DispatchWorkItem { [weak self] in self?.endMascotVisit() }
        mascotVisitWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + cameo.duration, execute: work)
    }

    /// A visit starting or ending changes no shape, so what it walks over
    /// steps aside and comes back with its strip's short fade.
    func setMascotVisit(_ visit: NotchMascotVisit?) {
        mascotStepBackWork?.cancel(); mascotStepBackWork = nil
        mascotVisit = visit
        mascotStepsAside = visit != nil
        refreshPresentation()
        // A cameo hands the strip back on its way home, timed from the
        // visit's own start, which its drawing follows.
        guard let visit, let handBack = NotchMascotMotion.handBack(of: visit.kind, floats: geometry.floats) else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.mascotStepBackWork = nil
            self?.mascotStepsAside = false
        }
        mascotStepBackWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, visit.start + handBack - CACurrentMediaTime()),
                                      execute: work)
    }
}
