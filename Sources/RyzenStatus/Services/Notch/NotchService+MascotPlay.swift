// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// Playing in the island: on its own, with an item, with another companion.
extension NotchService {
    /// Both rest in the closed island, in view, with nothing else going on
    /// there: room for a play between them.
    private var mascotIslandPlayFits: Bool {
        running && mascotRestsInView && mascotVisit == nil && !mascotBridging && !expanded && notice == nil
            && pendingMascotReaction == nil && mascotShows(on: geometry) && mascotFriendRests(on: geometry)
            && !mascotFriendSteppedAside && !mascotFriendOut
    }

    /// While the island cannot show, locked, asleep or with its display
    /// away, the companion's background life stops: its slow look, a play
    /// under way, the fireworks, its automatic moods and the cheat listener.
    /// `syncWithPreferences()` starts them again when the island returns, and
    /// the first look then counts the whole pause toward the hourglass.
    func suspendMascotLife() {
        mascotIslandPlayTick?.cancel(); mascotIslandPlayTick = nil
        endMascotIslandPlay()
        mascotFireworksWork.forEach { $0.cancel() }
        mascotFireworksWork.removeAll()
        mascotFireworks.close()
        NotchMascotAutomation.shared.sync(islandRunning: false)
        NotchMascotCheats.shared.stop()
        // Hearts, the hourglass and gold are kept before the Mac may shut down.
        NotchMascotRPG.flush()
    }

    /// Looks now and then for a moment to play, while the island runs.
    func scheduleMascotIslandPlayTick() {
        guard NotchMascotSupport.isEnabled() else {
            mascotIslandPlayTick?.cancel(); mascotIslandPlayTick = nil
            lastMascotRPGTick = CACurrentMediaTime()
            NotchMascotRPG.flush()
            return
        }
        guard mascotIslandPlayTick == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.mascotIslandPlayTick = nil
            guard self.running, NotchMascotSupport.isEnabled() else { return }
            let now = CACurrentMediaTime()
            NotchMascotRPG.tick(elapsed: now - self.lastMascotRPGTick, level: NotchMascotSupport.shownLevel())
            self.lastMascotRPGTick = now
            self.startMascotIslandPlayIfDue()
            self.startMascotItemUseIfDue()
            self.checkMascotOccasions()
            self.scheduleMascotIslandPlayTick()
        }
        mascotIslandPlayTick = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: work)
    }

    private func startMascotIslandPlayIfDue() {
        let now = CACurrentMediaTime()
        guard !mascotIslandPlaying, NotchMascotSupport.friendsPlay(), NotchMascotSupport.reacts(),
              let friend = mascotFriendLook else { return }
        // Apart, or something else going on: once back together, they
        // settle a while before they play.
        guard mascotIslandPlayFits else { lastMascotIslandPlay = max(lastMascotIslandPlay, now - 10); return }
        // Fresh from a reaction, it lets that one finish first.
        guard now - mascotStirred >= 3 else { return }
        // Something asked for from the Pocket Card goes first.
        if let pending = pendingMascotPlay {
            pendingMascotPlay = nil
            startMascotIslandPlay(pending)
            return
        }
        let leaderLook = NotchMascotSupport.look()
        let context = NotchMascotIslandPlay.Context(
            since: now - lastMascotIslandPlay,
            music: NowPlayingService.shared.playback?.isPlaying == true,
            hour: Calendar.current.component(.hour, from: Date()),
            recent: mascotIslandPlaysRecent,
            leaderWears: leaderLook.accessory,
            friendWears: friend.accessory,
            leaderStyle: leaderLook.style,
            friendStyle: friend.style,
            leaderForm: leaderLook.form,
            friendForm: friend.form,
            rpg: NotchMascotRPG.snapshot())
        guard let play = NotchMascotIslandPlay.next(in: context, random: { Double.random(in: 0..<1) }) else { return }
        startMascotIslandPlay(play)
    }

    /// Resting in the closed island, in view, with nothing else going on
    /// there: room for one of them to do its thing with what it wears.
    var mascotItemUseFits: Bool {
        running && mascotRestsInView && mascotVisit == nil && !mascotBridging && !expanded && notice == nil
            && pendingMascotReaction == nil && mascotShows(on: geometry)
    }
    /// Now and then one of the two resting there does its own thing with
    /// what it wears: a move shows as its reaction, with the thing's bursts.
    private func startMascotItemUseIfDue() {
        let now = CACurrentMediaTime()
        guard !mascotIslandPlaying, !mascotOnDesktop, NotchMascotSupport.reacts(), mascotItemUseFits,
              now - mascotStirred >= 3,
              NotchMascotItemUse.shouldStart(since: now - lastMascotItemUse, interval: NotchMascotItemUse.islandInterval,
                                             chance: NotchMascotItemUse.islandChance, random: Double.random(in: 0..<1))
        else { return }
        lastMascotItemUse = now
        // Now and then what one holds is thrown across the room instead.
        if Double.random(in: 0..<1) < NotchMascotChain.islandChance, startMascotIslandChain() { return }
        var users: [(byLeader: Bool, item: NotchMascotAccessory, style: NotchMascotStyle)] = []
        let leader = NotchMascotSupport.look()
        if leader.style.takesAccessory { users.append((true, leader.accessory, leader.style)) }
        if mascotFriendRests(on: geometry), !mascotFriendSteppedAside, !mascotFriendOut, let friend = mascotFriendLook,
           friend.style.takesAccessory {
            users.append((false, friend.accessory, friend.style))
        }
        guard let user = users.filter({ NotchMascotItemUse.of($0.item, style: $0.style) != nil }).randomElement(),
              let use = NotchMascotItemUse.of(user.item, style: user.style)?.settled() else { return }
        let beats = use.islandBeats(byLeader: user.byLeader)
        guard !beats.isEmpty else { return }
        startMascotIslandPlay(NotchMascotIslandPlay(kind: .item(user.item), beats: beats), solo: true)
    }
    /// The two resting in the island set off a chain: one throws what it
    /// holds or breathes across the room, the other takes it its own way and
    /// may throw something back. True when it started.
    @discardableResult
    func startMascotIslandChain() -> Bool {
        guard !mascotIslandPlaying, !mascotOnDesktop, NotchMascotSupport.reacts(), mascotItemUseFits,
              mascotFriendRests(on: geometry), !mascotFriendSteppedAside, !mascotFriendOut,
              let friend = mascotFriendLook else { return false }
        let leader = NotchMascotSupport.look()
        let members = [leader, friend].enumerated().map { index, look in
            NotchMascotChainMember(look.style.takesAccessory ? look.accessory : .none, look.style, x: CGFloat(index),
                                   formed: look.form != nil)
        }
        let starters = members.indices.filter {
            NotchMascotChain.emission(item: members[$0].item, style: members[$0].style) != nil
        }
        guard let starter = starters.randomElement(),
              let plan = NotchMascotChain.plan(members, starter: starter)?.settled() else { return false }
        NotchMascotChainLog.record(plan)
        startMascotIslandPlay(NotchMascotChain.islandPlay(plan, item: members[starter].item))
        return true
    }
    /// The Pocket Card asks for `play`: it plays now where the closed island
    /// shows the two at rest, or as soon as the island rests closed again.
    func requestMascotPlay(_ play: NotchMascotIslandPlay) {
        if mascotIslandPlaying { endMascotIslandPlay() }
        if mascotIslandPlayFits { startMascotIslandPlay(play) } else { pendingMascotPlay = play }
    }

    /// The combo the pair plays now by what they wear and are, if any.
    func currentMascotSynergy() -> NotchMascotSynergy? {
        let leader = NotchMascotSupport.look()
        let friend = NotchMascotSupport.desktopFriend() ?? leader
        return NotchMascotSynergyCatalog.resolveSynergy(leaderWears: leader.accessory, friendWears: friend.accessory,
                                                        leaderStyle: leader.style, friendStyle: friend.style,
                                                        leaderForm: leader.form, friendForm: friend.form)
    }

    /// What the pair's own context is, for the plays the card builds.
    private func mascotPlayContext() -> NotchMascotIslandPlay.Context {
        let leader = NotchMascotSupport.look()
        let friend = NotchMascotSupport.desktopFriend() ?? leader
        return NotchMascotIslandPlay.Context(since: .infinity, music: false,
                                             hour: Calendar.current.component(.hour, from: Date()),
                                             leaderWears: leader.accessory, friendWears: friend.accessory,
                                             leaderStyle: leader.style, friendStyle: friend.style,
                                             leaderForm: leader.form, friendForm: friend.form,
                                             rpg: NotchMascotRPG.snapshot())
    }

    /// The card's combo button: the pair's own combo, or a quest when theirs is not there.
    @discardableResult
    func playMascotCombo() -> NotchMascotSynergy? {
        let synergy = currentMascotSynergy()
            ?? NotchMascotSynergyCatalog.synergies(in: .quests).randomElement()
        guard let synergy else { return nil }
        let context = mascotPlayContext()
        let starter = synergy.starterIsLeader(leaderWears: context.leaderWears, friendWears: context.friendWears,
                                              leaderStyle: context.leaderStyle, friendStyle: context.friendStyle,
                                              leaderForm: context.leaderForm, friendForm: context.friendForm,
                                              fallback: Bool.random())
        requestMascotPlay(synergy.play(starterIsLeader: starter))
        return synergy
    }

    /// The card's fruit button: an apple thrown across with a jump and `+500`.
    func throwMascotFruit() {
        let thing = NotchMascotIslandPlay.Thing.snack(.apple)
        var score = NotchMascotIslandPlay.Score(byLeader: Bool.random())
        score.act(0, starter: .perk)
        score.toss(0.3, thing, fromStarter: true)
        score.act(0.3 + NotchMascotIslandPlay.flightLength, starter: .bounce, other: .celebrate)
        score.marker(0.3 + NotchMascotIslandPlay.flightLength, "+500", onStarter: false)
        score.burst(0.3 + NotchMascotIslandPlay.flightLength, .sparkles, onStarter: false)
        NotchMascotRPG.feed(.apple)
        NotchMascotRPG.collect(gold: 8)
        requestMascotPlay(NotchMascotIslandPlay(kind: .snack, beats: score.beats))
    }

    /// The card's door button.
    func enterMascotDoor(_ door: WonderBoySecretDoor) {
        var score = NotchMascotIslandPlay.Score(byLeader: Bool.random())
        NotchMascotIslandPlay.writeDoor(door, into: &score)
        requestMascotPlay(NotchMascotIslandPlay(kind: .door(door), beats: score.beats))
    }

    private func finishMascotIslandPlay(_ play: NotchMascotIslandPlay) {
        NotchMascotRPG.applyOutcome(of: play)
    }

    func startMascotIslandPlay(_ play: NotchMascotIslandPlay, solo: Bool = false) {
        mascotFriendEchoWork?.cancel(); mascotFriendEchoWork = nil
        mascotIslandPlaying = true
        mascotIslandSolo = solo
        if !solo {
            // A shifter takes the other's figure while they play.
            NotchMascotDisguise.beginForPair(leader: NotchMascotSupport.undisguisedLook(),
                                             friend: NotchMascotSupport.desktopFriend())
            mascotIslandPlaysRecent = Array((mascotIslandPlaysRecent + [play.kind]).suffix(NotchMascotIslandPlay.memory))
        }
        // Under Reduce Motion they still act it out, but nothing flies.
        let moves = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        for beat in play.beats {
            let work = DispatchWorkItem { [weak self] in self?.playMascotIslandBeat(beat, moves: moves) }
            mascotIslandPlayWork.append(work)
            DispatchQueue.main.asyncAfter(deadline: .now() + beat.at, execute: work)
        }
        let end = DispatchWorkItem { [weak self] in
            self?.finishMascotIslandPlay(play)
            self?.endMascotIslandPlay()
        }
        mascotIslandPlayWork.append(end)
        DispatchQueue.main.asyncAfter(deadline: .now() + play.length, execute: end)
    }

    private func playMascotIslandBeat(_ beat: NotchMascotIslandPlay.Beat, moves: Bool) {
        guard mascotIslandPlaying else { return }
        // Something took the island over: the play stops where it is.
        guard mascotIslandSolo ? mascotItemUseFits : mascotIslandPlayFits else { endMascotIslandPlay(); return }
        let now = CACurrentMediaTime()
        // Its later cues wait with the play, so a play that ends takes them along.
        let leaderOnLeft = NotchMascotSupport.side() == .left
        // Heard about where the island is across the displays.
        let island = NotchMascotSoundMap.pan(screenX: geometry.screen.midX, across: NSScreen.screens.map(\.frame))
        for cue in NotchMascotSoundMap.cues(for: beat) {
            let pan = NotchMascotSoundMap.pan(NotchMascotSoundMap.islandPan(onLeader: cue.onLeader, leaderOnLeft: leaderOnLeft),
                                              about: island)
            guard cue.delay > 0 else { NotchMascotSound.play(cue.effect, pan: pan); continue }
            let work = DispatchWorkItem { NotchMascotSound.play(cue.effect, pan: pan) }
            mascotIslandPlayWork.append(work)
            DispatchQueue.main.asyncAfter(deadline: .now() + cue.delay, execute: work)
        }
        if let reaction = beat.leader {
            mascotReaction = NotchMascotReactionEvent(id: UUID(), reaction: reaction, start: now)
        }
        if let reaction = beat.friend {
            mascotFriendReaction = NotchMascotReactionEvent(id: UUID(), reaction: reaction, start: now)
        }
        if moves, let flight = beat.flight {
            let event = NotchMascotIslandFlightEvent(id: UUID(), flight: flight, start: now)
            mascotIslandFlight = event
            DispatchQueue.main.asyncAfter(deadline: .now() + flight.duration + 0.1) { [weak self] in
                if self?.mascotIslandFlight?.id == event.id { self?.mascotIslandFlight = nil }
            }
        }
        if moves, let burst = beat.burst {
            let event = NotchMascotIslandBurstEvent(id: UUID(), burst: burst, start: now)
            mascotIslandBurst = event
            DispatchQueue.main.asyncAfter(deadline: .now() + burst.duration + 0.1) { [weak self] in
                if self?.mascotIslandBurst?.id == event.id { self?.mascotIslandBurst = nil }
            }
        }
        if moves, let marker = beat.marker {
            let event = NotchMascotIslandMarkerEvent(id: UUID(), marker: marker, start: now)
            mascotIslandMarker = event
            DispatchQueue.main.asyncAfter(deadline: .now() + NotchMascotIslandPlay.markerLength + 0.1) { [weak self] in
                if self?.mascotIslandMarker?.id == event.id { self?.mascotIslandMarker = nil }
            }
        }
    }

    func endMascotIslandPlay() {
        mascotIslandPlayWork.forEach { $0.cancel() }
        mascotIslandPlayWork.removeAll()
        if mascotIslandPlaying, !mascotIslandSolo { lastMascotIslandPlay = CACurrentMediaTime() }
        if !mascotIslandSolo { NotchMascotDisguise.end() }
        mascotIslandPlaying = false
        mascotIslandSolo = false
        if mascotTuckDeferred {
            mascotTuckDeferred = false
            if mascotHidesAtSync == true, !mascotTucked { scheduleMascotTuck(after: NotchMascotSupport.hideDelay) }
        }
        if mascotIslandFlight != nil { mascotIslandFlight = nil }
        if mascotIslandBurst != nil { mascotIslandBurst = nil }
        if mascotIslandMarker != nil { mascotIslandMarker = nil }
    }

    /// Back from the desktop: it hops out from behind the camera to its place,
    /// wearing `homecoming` until it lands, unless it hides in the island or
    /// the island has no room for it just then.
    func mascotCameHome(_ homecoming: NotchMascotMood) {
        guard mascotOnDesktop else { return }
        mascotGang.wentIn()
        // A friend that came along on its walk follows it in.
        mascotFriendWork?.cancel(); mascotFriendWork = nil
        // ... and so does one pulled out on its own: it is not left out there alone.
        if mascotFriendTagsAlong || mascotFriendOut { mascotFriend.goHome() }
        let home: NotchMascotVisit? = {
            guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, NotchMascotSupport.isEnabled(),
                  !mascotTucked, idleContent == .none, compactActivity == nil, canHostMascotVisit(returning: true)
            else { return nil }
            return NotchMascotVisit(id: UUID(), kind: .home, greeting: homecoming, start: CACurrentMediaTime())
        }()
        mutatePresentation {
            mascotOnDesktop = false
            if let home { mascotVisit = home }
        }
        noteMascotStirred()
        if running, NotchMascotSupport.visits(), home == nil {
            scheduleMascotVisit(after: NotchMascotSupport.nextVisitDelay())
        }
        guard let home else { return }
        mascotVisitWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.endMascotVisit() }
        mascotVisitWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + home.duration + 0.1, execute: work)
    }
}
