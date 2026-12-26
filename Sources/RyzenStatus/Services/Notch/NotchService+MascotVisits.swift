// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import SwiftUI

/// Its visits to the closed island, and tucking away when nothing happens.
extension NotchService {
    /// Visits come every few minutes while the island rests. One is set up at
    /// a time, minutes ahead. Nothing ticks in between, and the stroll itself
    /// is Core Animation's to draw.
    func syncMascotVisits() {
        let visits = running && NotchMascotSupport.visits()
        let frequency = NotchMascotSupport.visitFrequency()
        defer { mascotVisitsWereOn = visits; mascotFrequencyAtSync = frequency }
        guard visits else {
            nextMascotVisitWork?.cancel(); nextMascotVisitWork = nil
            // Visits turned off only stop coming: what plays now, a stroll, a
            // reaction or an entrance, plays out, and switched off it says
            // goodbye once back in its place. A stopped island ends everything.
            if let visit = mascotVisit, visit.kind != .farewell, !running { endMascotVisit() }
            return
        }
        // Turned on just now: it says hello almost at once. Coming out from
        // behind the camera as it is switched on is that hello already.
        if !mascotVisitsWereOn {
            if mascotVisit?.kind != .arrive {
                scheduleMascotVisit(after: NotchMascotSupport.welcomeDelay, greeting: .wink)
            }
        } else if mascotVisit == nil, nextMascotVisitWork == nil || mascotFrequencyAtSync != frequency {
            // A new pace takes effect now, not after the visit already planned.
            scheduleMascotVisit(after: NotchMascotSupport.nextVisitDelay(frequency))
        }
    }

    func scheduleMascotVisit(after delay: TimeInterval, greeting: NotchMascotMood? = nil) {
        nextMascotVisitWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.beginMascotVisit(greeting: greeting) }
        nextMascotVisitWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// `asked` is a hello Settings asked for, which comes whatever the visits.
    func beginMascotVisit(greeting: NotchMascotMood?, asked: Bool = false) {
        nextMascotVisitWork = nil
        guard asked || NotchMascotSupport.visits() else { return }
        // Busy, hidden or out of room: it tries again on its next visit.
        guard canHostMascotVisit(), mascotVisit == nil else {
            scheduleMascotVisit(after: NotchMascotSupport.nextVisitDelay())
            return
        }
        // Low Power Mode keeps it at rest, and a pending visit simply comes later.
        guard asked || !ProcessInfo.processInfo.isLowPowerModeEnabled else {
            scheduleMascotVisit(after: NotchMascotSupport.nextVisitDelay())
            return
        }
        // Free to roam, it now and then hops out onto the desktop instead.
        if !asked, NotchMascotSupport.goesOnExcursions(), mascotRestsInView,
           !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
           Double.random(in: 0..<1) < NotchMascotSupport.excursionChance {
            beginMascotDesktop(grabbedAt: nil)
            return
        }
        // Without motion a stroll over an activity hides its strip for
        // seconds: it waits for the island to rest, and a hello asked for
        // plays in its own wing. Hidden in an island with nothing else to
        // show, it covers nothing and comes out all the same.
        let coversNothing = mascotRestsInView || (mascotTucked && idleContent == .none && compactActivity == nil)
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, !coversNothing {
            if asked { beginMascotCameo(.celebrate) } else { scheduleMascotVisit(after: NotchMascotSupport.nextVisitDelay()) }
            return
        }
        let visit = NotchMascotVisit(id: UUID(), kind: mascotRestsInView ? .lap : .pass,
                                     greeting: greeting ?? NotchMascotSupport.greeting(), start: CACurrentMediaTime())
        setMascotVisit(visit)
        // Every stroll ends out of sight or where it rests, so its last frame
        // hands the strip straight back.
        let work = DispatchWorkItem { [weak self] in self?.endMascotVisit() }
        mascotVisitWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + visit.duration, execute: work)
    }

    func endMascotVisit() {
        mascotVisitWork?.cancel(); mascotVisitWork = nil
        guard let ended = mascotVisit else { return }
        // Gone behind the camera from a reaction over an activity that left
        // meanwhile, it comes back out to its place rather than appear there.
        if ended.kind.reaction != nil, mascotRestsInView, CACurrentMediaTime() >= ended.start + ended.duration - 0.05,
           !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            // From the moment it went behind the camera, which a late timer missed.
            let back = NotchMascotVisit(id: UUID(), kind: .arrive, greeting: .idle,
                                        start: max(ended.start + ended.duration, CACurrentMediaTime() - 0.1))
            setMascotVisit(back)
            let work = DispatchWorkItem { [weak self] in self?.endMascotVisit() }
            mascotVisitWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + back.duration, execute: work)
            return
        }
        // Switched off while it strolled to its place: it says goodbye from
        // there rather than vanish, as it does switched off at rest.
        if running, !NotchMascotSupport.isEnabled(), !ended.kind.endsOutOfSight, ended.kind != .farewell,
           !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, idleContent == .none, compactActivity == nil,
           !mascotInBar, canHostMascotVisit() {
            let farewell = NotchMascotVisit(id: UUID(), kind: .farewell, greeting: .happy, start: CACurrentMediaTime())
            setMascotVisit(farewell)
            let work = DispatchWorkItem { [weak self] in self?.endMascotVisit() }
            mascotVisitWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + farewell.duration, execute: work)
            return
        }
        setMascotVisit(nil)
        // A side chosen while it was out takes effect now.
        if mascotSideAtSync != NotchMascotSupport.side() {
            syncMascotSide()
            if mascotVisit != nil { return }
        }
        if running, NotchMascotSupport.visits() { scheduleMascotVisit(after: NotchMascotSupport.nextVisitDelay()) }
    }

    /// Back at rest in view while it reacted over an activity that has gone
    /// meanwhile: standing in its place, or on its way there, it stays once
    /// its reaction is over instead of going behind the camera.
    func mascotReturnedToRest() {
        guard let visit = mascotVisit, let reaction = visit.kind.reaction else { return }
        let landed = visit.start + (visit.kind == .linger(reaction) ? 0 : NotchMascotMotion.cameoArrival)
        let now = CACurrentMediaTime()
        // Already on its way behind the camera, it comes back out once gone.
        guard now < landed + NotchMascotMotion.cameoHold(reaction) - 0.05 else { return }
        // It ends where it landed, its reaction playing on there.
        let wait = max(0, landed + 0.05 - now)
        mascotVisitWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.mascotVisit?.id == visit.id else { return }
            if self.mascotRestsInView { self.endMascotVisit(); return }
            // Something took its place again: it leaves as it came for.
            let leave = DispatchWorkItem { [weak self] in self?.endMascotVisit() }
            self.mascotVisitWork = leave
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, visit.start + visit.duration - CACurrentMediaTime()),
                                          execute: leave)
        }
        mascotVisitWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
    }

    /// Turned on while the closed island rests with nothing else to show, it
    /// hops out from behind the camera as its wings open, or into a capsule
    /// at its near end, and so it does when it stops hiding in the island.
    /// Turned off there, it gives a glad hop and goes behind the camera, and
    /// the wings fold once it is gone, since the farewell keeps it drawn
    /// until then. Hidden in the island, it is gone already.
    func stageMascotEntrance(arriving: Bool) {
        // A stroll under way when it is turned off finishes first and says
        // goodbye after. One turned back on mid-farewell comes out from where it went.
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, idleContent == .none,
              compactActivity == nil, !mascotInBar, !mascotOnDesktop, arriving || !mascotTucked, canHostMascotVisit(),
              arriving ? mascotVisit == nil || mascotVisit?.kind == .farewell : mascotVisit == nil else { return }
        let visit = NotchMascotVisit(id: UUID(), kind: arriving ? .arrive : .farewell,
                                     greeting: arriving ? .wink : .happy, start: CACurrentMediaTime())
        mascotVisitWork?.cancel()
        mascotStepBackWork?.cancel(); mascotStepBackWork = nil
        mascotVisit = visit
        mascotStepsAside = false
        // The wings fold the moment a farewell is out of sight.
        let work = DispatchWorkItem { [weak self] in self?.endMascotVisit() }
        mascotVisitWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + visit.duration, execute: work)
    }


    /// Hiding in the island when idle, as Settings has it. At launch it starts
    /// hidden, and switched on it comes out to say hello and hides a quiet
    /// while later. Turned on, it goes in at once, and turned off, it comes
    /// back out to rest. True when that changes what the closed island holds.
    func syncMascotHiding(switchedOn: Bool) -> Bool {
        let hides = NotchMascotSupport.hidesWhenIdle()
        let previous = mascotHidesAtSync
        mascotHidesAtSync = hides
        var toggled = false
        if previous == nil {
            mascotTucked = hides
        } else if switchedOn {
            mascotTucked = false
        } else if previous != hides, mascotOn {
            toggled = true
            if !hides { untuckMascot() } else if !stageMascotTuck() {
                scheduleMascotTuck(after: NotchMascotSupport.hideRetry, now: true)
            }
        }
        if !hides {
            mascotTuckWork?.cancel(); mascotTuckWork = nil
        } else if !mascotTucked, mascotTuckWork == nil {
            // Out of the island, a quiet while is always counting.
            scheduleMascotTuck(after: NotchMascotSupport.hideDelay)
        }
        return toggled
    }

    /// Something happened where it is, or it came to rest: hiding when idle,
    /// it waits a whole quiet while from now before it goes into the island.
    func noteMascotStirred() {
        mascotStirred = CACurrentMediaTime()
    }

    /// One of the two resting in the island was patted: the hide starts its
    /// wait over, the pat brings a little experience, and the other one,
    /// if it rests there too, answers with a playful hop.
    func noteMascotPettedInIsland(isFriend: Bool) {
        noteMascotStirred()
        let now = CACurrentMediaTime()
        if now - lastMascotIslandPat >= NotchMascotRPG.islandPatInterval {
            lastMascotIslandPat = now
            NotchMascotBondStore.shared.award(experience: NotchMascotRPG.islandPatExperience)
            NotchMascotRPG.collect(gold: 3)
        }
        guard NotchMascotSupport.reacts(), !mascotOnDesktop, !mascotIslandPlaying,
              mascotFriendRests(on: geometry) else { return }
        let event = NotchMascotReactionEvent(id: UUID(), reaction: .bounce, start: now)
        if isFriend { mascotReaction = event } else { mascotFriendReaction = event }
    }

    /// `now` hides it as soon as it is free, without waiting for quiet.
    func scheduleMascotTuck(after delay: TimeInterval, now: Bool = false) {
        mascotTuckWork?.cancel()
        // A play between the two is never cut by the hide: it is planned
        // again when the play ends.
        if mascotIslandPlaying {
            mascotTuckWork = nil
            mascotTuckDeferred = true
            return
        }
        let work = DispatchWorkItem { [weak self] in self?.tuckMascotIfQuiet(now: now) }
        mascotTuckWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// A quiet while after it last did anything, it goes into the island,
    /// which takes back its own size. Anything it does meanwhile starts the
    /// while over, and so one check is planned at a time, never a tick.
    private func tuckMascotIfQuiet(now: Bool) {
        mascotTuckWork = nil
        guard running, mascotHidesAtSync == true, !mascotTucked else { return }
        // Out on the desktop, it is not in the island to hide in it.
        if mascotOnDesktop {
            scheduleMascotTuck(after: NotchMascotSupport.hideDelay)
            return
        }
        let quiet = CACurrentMediaTime() - mascotStirred
        if !now, quiet < NotchMascotSupport.hideDelay - 0.05 {
            scheduleMascotTuck(after: NotchMascotSupport.hideDelay - quiet)
            return
        }
        // The pointer on it looks at it or pets it, and it stays meanwhile.
        if !now, mascotRestsInView, windowHost?.containsHover(NSEvent.mouseLocation) == true {
            scheduleMascotTuck(after: NotchMascotSupport.hideRetry)
            return
        }
        guard stageMascotTuck() else {
            scheduleMascotTuck(after: NotchMascotSupport.hideRetry, now: now)
            return
        }
        refreshPresentation()
    }

    /// Hides it in the island. Where the closed island shows it at rest, it
    /// yawns and hops in behind the camera, or walks out at a capsule's far
    /// end, and the wings fold once it is gone. Anywhere else it is simply
    /// in there when the island rests again. False while it is busy with a
    /// visit, a reaction, the Command Bar or the island opening around it.
    private func stageMascotTuck() -> Bool {
        // A reaction still waiting to be seen comes first. One past its time never will be.
        let reacting = pendingMascotReaction.map { CACurrentMediaTime() <= $0.deadline } ?? false
        guard mascotVisit == nil, !reacting, !mascotBridging, !mascotInBar, !mascotOnDesktop else { return false }
        let shown = mascotRestsInView && canHostMascotVisit()
        mascotTucked = true
        mascotTuckWork?.cancel(); mascotTuckWork = nil
        guard shown, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return true }
        let tuck = NotchMascotVisit(id: UUID(), kind: NotchMascotSupport.hideAway, greeting: .idle,
                                    start: CACurrentMediaTime())
        mascotVisitWork?.cancel()
        mascotStepBackWork?.cancel(); mascotStepBackWork = nil
        mascotVisit = tuck
        // An activity arriving as it yawns finds its wing covered, as for any
        // reaction it stays to play, and has it back as the companion goes
        // behind the camera, timed as setMascotVisit times every reaction.
        mascotStepsAside = true
        if let handBack = NotchMascotMotion.handBack(of: tuck.kind, floats: geometry.floats) {
            let back = DispatchWorkItem { [weak self] in
                self?.mascotStepBackWork = nil
                self?.mascotStepsAside = false
            }
            mascotStepBackWork = back
            DispatchQueue.main.asyncAfter(deadline: .now() + handBack, execute: back)
        }
        let work = DispatchWorkItem { [weak self] in self?.endMascotVisit() }
        mascotVisitWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + tuck.duration, execute: work)
        return true
    }

    /// Hiding turned off: it comes back out to rest, as when switched on.
    private func untuckMascot() {
        guard mascotTucked else { return }
        mascotTucked = false
        if !expanded { stageMascotEntrance(arriving: true) }
    }
}
