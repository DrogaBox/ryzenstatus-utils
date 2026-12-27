// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import QuartzCore

/// Rare encounters.
extension NotchMascotDesktop {
    /// Out a good while across its outings, now and then something rare
    /// passes by. True when it did.
    func maybeEncounter() -> Bool {
        guard !reduceMotion, !ProcessInfo.processInfo.isLowPowerModeEnabled, !isDozing, !Self.encounterUnderWay,
              NotchMascotEncounters.shouldHappen(since: CACurrentMediaTime() - Self.lastEncounter,
                                                 random: Double.random(in: 0..<1)),
              let encounter = NotchMascotEncounters.pick(hour: Calendar.current.component(.hour, from: Date()),
                                                         wearsItem: wearsItem, recent: Self.recentEncounters,
                                                         random: Double.random(in: 0..<1),
                                                         lure: look.accessory)
        else { return false }
        return meet(encounter)
    }
    /// Whether it wears something a bird could take.
    var wearsItem: Bool { look.style.takesAccessory && look.accessory != .none }
    /// `encounter` passes by it now. True when it did.
    @discardableResult
    func meet(_ encounter: NotchMascotEncounter) -> Bool {
        guard isOut, !isHoming, press == nil, !Self.encounterUnderWay, !reduceMotion,
              encounter != .magpie || wearsItem, !encounter.grounded || perch == nil else { return false }
        if inPlay { interrupted?() }
        cancelItemUse()
        cancelWindowPlans()
        planWork?.cancel(); planWork = nil
        if isWalking {
            setRun(nil)
            mode = .standing
        }
        guard let canvas = encounterCanvas() else { return false }
        inEncounter = true
        Self.encounterUnderWay = true
        Self.lastEncounter = CACurrentMediaTime()
        Self.recentEncounters = Array((Self.recentEncounters + [encounter]).suffix(NotchMascotEncounters.memory))
        sawEncounter?(encounter)
        visitorsLeave = 0
        let busy: TimeInterval
        switch encounter {
        case .dinosaur: busy = dinosaur(on: canvas)
        case .shootingStar: busy = shootingStar(on: canvas)
        case .ufo: busy = ufo(on: canvas)
        case .ghost: busy = ghost(on: canvas)
        case .magpie: busy = magpie(on: canvas)
        case .fireflies: busy = fireflies(on: canvas)
        case .ducklings: busy = ducklings(on: canvas)
        case .mimic: busy = mimic(on: canvas)
        case .merchant: busy = merchant(on: canvas)
        case .bubble: busy = bubble(on: canvas)
        case .cardboardBox: busy = cardboardBox(on: canvas)
        case .glitch: busy = glitch(on: canvas)
        case .dockBoat: busy = dockBoat(on: canvas)
        case .trashCan: busy = trashCan(on: canvas)
        case .coffee: busy = coffee(on: canvas)
        case .satellite: busy = satellite(on: canvas)
        case .meteorShower: busy = meteorShower(on: canvas)
        case .lostBalloon: busy = lostBalloon(on: canvas)
        case .rainbow: busy = rainbow(on: canvas)
        case .secretAdmirer: busy = secretAdmirer(on: canvas)
        case .zeroGravity: busy = zeroGravity(on: canvas)
        case .rainShower: busy = rainShower(on: canvas)
        case .butterflies: busy = butterflies(on: canvas)
        case .fishJump: busy = fishJump(on: canvas)
        }
        encounterStep(after: busy) { [weak self] in
            guard let self else { return }
            self.endEncounter()
            if self.mode == .standing { self.planNext(after: 2) }
        }
        // What passes by goes its way even if it is picked up meanwhile.
        let stage = encounterStage
        DispatchQueue.main.asyncAfter(deadline: .now() + max(busy, visitorsLeave) + 1.5) { [weak self] in
            guard let self, self.encounterStage === stage, !self.inEncounter else { return }
            stage?.close()
        }
        return true
    }
    /// The other companion saw something rare come by: it reacts from where it stands.
    func witness(_ encounter: NotchMascotEncounter) {
        guard isOut, !isHoming, !inEncounter, !isDozing else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.react(encounter.witnessReaction) }
    }
    /// It stops minding what passes by; what passes by goes on its way.
    func endEncounter() {
        encounterWork.forEach { $0.cancel() }
        encounterWork.removeAll()
        guard inEncounter else { return }
        inEncounter = false
        Self.encounterUnderWay = false
    }
    private func encounterStep(after delay: TimeInterval, _ block: @escaping () -> Void) {
        let work = DispatchWorkItem(block: block)
        encounterWork.append(work)
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, delay), execute: work)
    }
    /// Runs `block` after `delay` whatever it does meanwhile, what passes by,
    /// as long as this outing lasts.
    private func later(_ delay: TimeInterval, _ block: @escaping () -> Void) {
        let lasts = outingLasts
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, delay)) {
            if lasts() { block() }
        }
    }
    /// Whether the outing under way now is still on, asked later.
    var outingLasts: () -> Bool {
        let outing = self.outing
        return { [weak self] in self?.isOut == true && self?.outing == outing }
    }
    /// A sound of this outing: one still waiting once it is in is not heard.
    func sound(_ effect: NotchMascotSoundEffect, pan: Float = 0, after delay: TimeInterval = 0) {
        guard delay > 0 else { NotchMascotSound.play(effect, pan: pan); return }
        later(delay) { NotchMascotSound.play(effect, pan: pan) }
    }
    private func encounterCanvas() -> CALayer? {
        let stage = encounterStage ?? NotchMascotPlayStage()
        encounterStage = stage
        guard let screen = playScreen else { return nil }
        return stage.layer(over: screen)
    }
    func onStage(_ point: CGPoint) -> CGPoint { encounterStage?.point(point) ?? point }
    func pan(_ x: CGFloat) -> Float {
        NotchMascotSoundMap.pan(screenX: x, across: NSScreen.screens.map(\.frame))
    }
    /// Great footsteps, then a tail sweeping in at the nearer edge: it
    /// jumps away and trembles.
    private func dinosaur(on canvas: CALayer) -> TimeInterval {
        let area = self.area(for: body.position)
        let fromRight = body.position.x > area.midX
        let inward: CGFloat = fromRight ? -1 : 1
        let edgeX = fromRight ? area.maxX : area.minX
        for (index, at) in [0.0, 0.8, 1.6].enumerated() {
            later(at) { [weak self] in
                guard let self else { return }
                sound(.thud, pan: fromRight ? 0.85 : -0.85)
                NotchMascotEncounterArt.dust(in: canvas, at: self.onStage(CGPoint(x: edgeX + inward * CGFloat(20 + index * 30),
                                                                                  y: area.minY + 8)),
                                             radius: 26 + CGFloat(index) * 6)
            }
        }
        later(2.2) { [weak self] in
            guard let self else { return }
            NotchMascotEncounterArt.tail(in: canvas, edgeX: self.onStage(CGPoint(x: edgeX, y: 0)).x,
                                         floor: self.onStage(CGPoint(x: 0, y: area.minY)).y, inward: inward,
                                         length: min(440, area.width * 0.3), duration: 5.5)
            sound(.whoosh, pan: fromRight ? 0.7 : -0.7)
            sound(.whoosh, pan: fromRight ? 0.7 : -0.7, after: 1.6)
        }
        encounterStep(after: 0.1) { [weak self] in self?.react(.surprised) }
        encounterStep(after: 0.9) { [weak self] in self?.face(toward: edgeX) }
        encounterStep(after: 1.7) { [weak self] in self?.react(.sweat) }
        encounterStep(after: 2.6) { [weak self] in
            self?.react(.panic)
            self?.hop(dx: inward * 260, dy: 520)
        }
        encounterStep(after: 3.6) { [weak self] in self?.sway(amplitude: 0.1, speed: 45, duration: 1.4) }
        encounterStep(after: 5.6) { [weak self] in self?.react(.peek) }
        encounterStep(after: 8.0) { [weak self] in self?.react(.lookAround) }
        return 9.5
    }
    /// A star streaks across the top of the screen: it watches, and wishes.
    private func shootingStar(on canvas: CALayer) -> TimeInterval {
        let area = self.area(for: body.position)
        let way: CGFloat = Bool.random() ? 1 : -1
        let startX = way > 0 ? area.minX + area.width * CGFloat.random(in: 0.1...0.4)
                             : area.maxX - area.width * CGFloat.random(in: 0.1...0.4)
        let start = CGPoint(x: startX, y: area.maxY - 30)
        let end = CGPoint(x: startX + way * area.width * 0.38, y: area.maxY - area.height * 0.3)
        later(0.3) { [weak self] in
            guard let self else { return }
            NotchMascotEncounterArt.shootingStar(in: canvas, from: self.onStage(start), to: self.onStage(end), duration: 1.2)
            sound(.magic, pan: self.pan(end.x), after: 0.9)
        }
        encounterStep(after: 0.2) { [weak self] in
            self?.react(.perk)
            self?.face(toward: start.x)
        }
        encounterStep(after: 1.1) { [weak self] in self?.face(toward: end.x) }
        encounterStep(after: 1.7) { [weak self] in self?.react(.love) }
        encounterStep(after: 2.1) { [weak self] in
            guard let self else { return }
            NotchMascotPlayEffects.float("✦", in: canvas, at: self.onStage(self.head), size: max(9, self.size * 0.22),
                                         color: CGColor(srgbRed: 1, green: 0.88, blue: 0.4, alpha: 1), count: 3)
        }
        return 4.2
    }
    /// A saucer comes over, lifts it in its beam and flies off. With others
    /// out to give chase, it takes it along and drops it back a while later.
    private func ufo(on canvas: CALayer) -> TimeInterval {
        let area = self.area(for: body.position)
        let side: CGFloat = Bool.random() ? 1 : -1
        let feet = body.position
        let ship = max(70, size * 1.6)
        let hover = CGPoint(x: feet.x, y: min(area.maxY - ship * 0.4, feet.y + size * 4.2))
        let entry = CGPoint(x: side > 0 ? area.maxX + ship : area.minX - ship, y: area.maxY - ship * 0.3)
        let exit = CGPoint(x: hover.x - side * area.width * 0.2, y: area.maxY + ship * 1.5)
        let duration: TimeInterval = 8.5
        let stops = [entry, hover, CGPoint(x: hover.x + 6, y: hover.y + 8), hover, exit].map(onStage)
        NotchMascotEncounterArt.saucer(in: canvas, size: ship, stops: stops, times: [0, 0.25, 0.5, 0.72, 1],
                                       duration: duration)
        sound(.warble, pan: pan(entry.x), after: 0.2)
        NotchMascotEncounterArt.beam(in: canvas, top: onStage(CGPoint(x: hover.x, y: hover.y - ship * 0.12)),
                                     floor: onStage(CGPoint(x: 0, y: feet.y)).y, width: size * 2.4, delay: 2.4,
                                     length: 3.4)
        sound(.zap, pan: pan(hover.x), after: 2.4)
        sound(.warble, pan: pan(hover.x), after: 6.2)
        encounterStep(after: 0.5) { [weak self] in
            self?.react(.surprised)
            self?.face(toward: entry.x)
        }
        encounterStep(after: 2.0) { [weak self] in self?.face(toward: hover.x) }
        encounterSpot?(.ufo, CGPoint(x: onFloor(exit.x), y: feet.y))
        if (crowd?() ?? 0) > 0 { return abduction(under: hover, ship: ship, exitX: exit.x) }
        for (index, at) in [2.6, 3.3, 4.0, 4.7].enumerated() {
            encounterStep(after: at) { [weak self] in
                self?.hop(dx: 0, dy: index == 0 ? 900 : 560)
                if index == 0 { self?.react(.surprised) }
            }
        }
        encounterStep(after: 6.4) { [weak self] in self?.react(.confused) }
        encounterStep(after: 7.6) { [weak self] in
            self?.face(toward: exit.x)
            self?.react(.wave)
        }
        return 9
    }
    /// Taken up the beam into the saucer at `hover`, carried off the top of
    /// the screen out of sight, out of reach of the pointer too, while the
    /// saucer flies off, and dropped back from the top near `exitX`.
    private func abduction(under hover: CGPoint, ship: CGFloat, exitX: CGFloat) -> TimeInterval {
        encounterStep(after: 2.6) { [weak self] in
            self?.react(.surprised)
            self?.pullFace(.terrified, for: 2.6)
            self?.glide(to: CGPoint(x: hover.x, y: hover.y - ship * 0.2), over: 2.3)
        }
        encounterStep(after: 4.9) { [weak self] in
            guard let self, let panel = self.panel else { return }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.25
                panel.animator().alphaValue = 0
            }
            // It waits up there unseen while the saucer goes.
            let above = CGPoint(x: hover.x, y: (self.playScreen?.frame.maxY ?? hover.y) + self.size * 3)
            self.glide(to: above, over: 0.4) { [weak self] in self?.glide(to: above, over: 30) }
        }
        encounterStep(after: 10.4) { [weak self] in
            guard let self, let panel = self.panel else { return }
            let area = self.area(for: self.body.position)
            self.glideDone = nil
            self.body = NotchMascotRoam.Body(position: CGPoint(x: self.onFloor(exitX), y: area.maxY - self.size),
                                             velocity: CGVector(dx: 0, dy: -120), airborne: true)
            self.mode = .flying
            self.place()
            panel.alphaValue = 1
            self.pullFace(.dizzy, for: 3.5)
            self.resumeTicking()
        }
        return 13
    }
    /// At three in the morning, a little ghost floats right through it.
    private func ghost(on canvas: CALayer) -> TimeInterval {
        let side: CGFloat = Bool.random() ? 1 : -1
        let feet = body.position
        let reach = size * 5
        let stops = [CGPoint(x: feet.x + side * reach, y: feet.y + size * 1.0),
                     CGPoint(x: feet.x + side * reach * 0.5, y: feet.y + size * 0.6),
                     CGPoint(x: feet.x, y: feet.y + size * 0.55),
                     CGPoint(x: feet.x - side * reach * 0.5, y: feet.y + size * 0.9),
                     CGPoint(x: feet.x - side * reach, y: feet.y + size * 1.5)].map(onStage)
        NotchMascotEncounterArt.ghost(in: canvas, size: size * 1.1, stops: stops, duration: 6.5)
        sound(.hoot, pan: pan(feet.x + side * reach), after: 0.8)
        sound(.hoot, pan: pan(feet.x), after: 3.3)
        encounterStep(after: 0.6) { [weak self] in
            self?.face(toward: feet.x + side * reach)
            self?.react(.surprised)
        }
        encounterStep(after: 2.6) { [weak self] in
            self?.react(.panic)
            self?.sway(amplitude: 0.1, speed: 45, duration: 1.2)
        }
        encounterStep(after: 3.3) { [weak self] in self?.hop(dx: 0, dy: 520) }
        encounterStep(after: 4.4) { [weak self] in self?.face(toward: feet.x - side * reach) }
        encounterStep(after: 5.2) { [weak self] in self?.react(.sweat) }
        encounterStep(after: 6.6) { [weak self] in self?.react(.lookAround) }
        return 8
    }
    /// A magpie swoops on what it wears, perches a while on a window's top
    /// or under the menu bar, and brings it back.
    private func magpie(on canvas: CALayer) -> TimeInterval {
        let area = self.area(for: body.position)
        let side: CGFloat = Bool.random() ? 1 : -1
        let feet = body.position
        let bird = max(34, size * 0.8)
        let entry = CGPoint(x: side > 0 ? area.maxX + bird : area.minX - bird, y: area.maxY - bird)
        let head = CGPoint(x: feet.x, y: feet.y + size * 1.1)
        let standsOn = perch?.window
        let ledge = currentLedges().filter { $0.window != standsOn && abs($0.y - feet.y) > size * 2 }
            .min { abs(($0.minX + $0.maxX) / 2 - feet.x) < abs(($1.minX + $1.maxX) / 2 - feet.x) }
        let perchPoint: CGPoint
        if let ledge {
            let x = min(ledge.maxX - bird, max(ledge.minX + bird, feet.x - side * size * 3))
            perchPoint = CGPoint(x: x, y: ledge.y + bird * 0.3)
        } else {
            let x = min(area.maxX - bird, max(area.minX + bird, feet.x - side * size * 4))
            perchPoint = CGPoint(x: x, y: area.maxY - bird * 0.6)
        }
        let exit = CGPoint(x: side > 0 ? area.minX - bird * 2 : area.maxX + bird * 2, y: area.maxY - bird * 0.5)
        let duration: TimeInterval = 12.5
        let times: [Double] = [0, 0.14, 0.18, 0.32, 0.62, 0.76, 0.8, 1]
        let stops = [entry, head, head, perchPoint, perchPoint, head, head, exit].map(onStage)
        NotchMascotEncounterArt.magpie(in: canvas, size: bird, stops: stops, times: times.map { NSNumber(value: $0) },
                                       duration: duration, carryFrom: 0.18, carryUntil: 0.78)
        for at in [0.1, 0.4, 0.5, 0.75] {
            sound(.chirp, pan: pan(at < 0.3 ? entry.x : perchPoint.x), after: duration * at)
        }
        let taken = duration * 0.18, returned = duration * 0.78
        encounterStep(after: 0.4) { [weak self] in
            self?.react(.perk)
            self?.face(toward: entry.x)
        }
        encounterStep(after: taken) { [weak self] in
            self?.perform(.hide(returned - taken), toward: side)
            self?.react(.surprised)
        }
        encounterStep(after: taken + 0.8) { [weak self] in
            self?.react(.panic)
            self?.face(toward: perchPoint.x)
        }
        encounterStep(after: duration * 0.34) { [weak self] in
            guard let self, self.perch == nil else { return }
            self.stroll(to: perchPoint.x + side * self.size, pace: 2.4)
        }
        encounterStep(after: duration * 0.47) { [weak self] in self?.hop(dx: 0, dy: 640) }
        encounterStep(after: duration * 0.55) { [weak self] in
            self?.hop(dx: 0, dy: 700)
            self?.react(.confused)
        }
        encounterStep(after: duration * 0.7) { [weak self] in self?.face(toward: head.x) }
        encounterStep(after: returned) { [weak self] in
            guard let self else { return }
            self.react(.celebrate)
            NotchMascotPlayEffects.burst(.sparkles, in: canvas, at: self.onStage(self.head), size: self.size * 0.9,
                                         energy: NotchMascotPlay.energy(for: self.look))
        }
        return duration + 0.3
    }
    /// After dark, lights drift around it and it tries to catch them.
    private func fireflies(on canvas: CALayer) -> TimeInterval {
        let side: CGFloat = Bool.random() ? 1 : -1
        let center = CGPoint(x: body.position.x, y: body.position.y + size * 1.2)
        NotchMascotEncounterArt.fireflies(in: canvas, around: onStage(center), radius: size * 3, count: 7, duration: 9.5)
        sound(.chime, pan: pan(center.x), after: 0.4)
        encounterStep(after: 0.5) { [weak self] in self?.react(.perk) }
        encounterStep(after: 1.6) { [weak self] in self?.face(toward: center.x + side * 100) }
        encounterStep(after: 2.5) { [weak self] in self?.hop(dx: side * 120, dy: 520) }
        encounterStep(after: 3.6) { [weak self] in self?.face(toward: center.x - side * 100) }
        encounterStep(after: 4.5) { [weak self] in self?.hop(dx: -side * 120, dy: 560) }
        encounterStep(after: 6.0) { [weak self] in self?.react(.love) }
        encounterStep(after: 7.4) { [weak self] in self?.hop(dx: 0, dy: 420) }
        encounterStep(after: 8.6) { [weak self] in self?.react(.relax) }
        return 10
    }
    /// A mother duck and her ducklings walk across the floor; it falls in
    /// at the end of the line.
    private func ducklings(on canvas: CALayer) -> TimeInterval {
        let area = self.area(for: body.position)
        let fromLeft = Bool.random()
        let way: CGFloat = fromLeft ? 1 : -1
        let duck = max(26, size * 0.6)
        let babies = 4
        let line = duck * 0.8 + CGFloat(babies) * duck * 0.55
        let fromX = fromLeft ? area.minX - duck : area.maxX + duck
        let toX = fromLeft ? area.maxX + line + duck : area.minX - line - duck
        let speed: CGFloat = 130
        let duration = TimeInterval(abs(toX - fromX) / speed)
        NotchMascotEncounterArt.ducklings(in: canvas, fromX: onStage(CGPoint(x: fromX, y: 0)).x,
                                          toX: onStage(CGPoint(x: toX, y: 0)).x,
                                          floor: onStage(CGPoint(x: 0, y: area.minY)).y, size: duck, babies: babies,
                                          duration: duration)
        for at in stride(from: 0.6, to: duration, by: 2.2) {
            sound(.squeak, pan: pan(fromX + way * speed * CGFloat(at)), after: at)
        }
        let passes = TimeInterval(abs(body.position.x - fromX) / speed)
        let lastPasses = passes + TimeInterval(line / speed)
        encounterStep(after: 0.5) { [weak self] in
            self?.react(.perk)
            self?.face(toward: fromX)
        }
        encounterStep(after: max(0.8, passes - 0.4)) { [weak self] in self?.react(.bounce) }
        encounterStep(after: lastPasses + 0.3) { [weak self] in
            guard let self else { return }
            self.face(toward: toX)
            guard self.perch == nil else { self.react(.wave); return }
            // It falls in behind the last one, as far as the floor goes.
            self.stroll(to: toX, pace: speed / NotchMascotRoam.walkSpeed * 0.9)
        }
        let busy = min(duration, lastPasses + 4.5)
        encounterStep(after: busy - 0.4) { [weak self] in self?.react(.celebrate) }
        visitorsLeave = duration
        return busy
    }
    private func encounterMarker(_ text: String, on canvas: CALayer, at point: CGPoint) {
        NotchMascotPlayEffects.arcadeMarker(text, in: canvas, at: onStage(point), cell: max(1.6, size * 0.05))
    }
    /// The way along the floor with more room, right when positive.
    var roomier: CGFloat {
        let floor = self.floor
        return body.position.x - floor.lowerBound > floor.upperBound - body.position.x ? -1 : 1
    }
    func onFloor(_ x: CGFloat) -> CGFloat { min(floor.upperBound, max(floor.lowerBound, x)) }
    func walkTime(to x: CGFloat, from start: CGFloat, pace: CGFloat) -> TimeInterval {
        TimeInterval(abs(onFloor(x) - start) / (NotchMascotRoam.walkSpeed * pace))
    }
    static func marks(_ seconds: [TimeInterval], of total: TimeInterval) -> [NSNumber] {
        seconds.map { NSNumber(value: min(1, max(0, $0 / total))) }
    }
    /// A chest turns up by it; it goes to look, the chest bites and chases it
    /// a couple of hops, and goes, leaving coins.
    private func mimic(on canvas: CALayer) -> TimeInterval {
        let side = roomier
        let feet = body.position
        let chest = max(40, size * 0.9)
        let spot = onFloor(feet.x + side * size * 2.8)
        let near = onFloor(spot - side * (chest * 0.5 + size * 0.5))
        let walk = walkTime(to: near, from: feet.x, pace: 1.4)
        let open = 1.0 + walk + 0.7, close = open + 1.8
        let duration = close + 0.9
        let step = side * size * 0.6
        let floor = feet.y
        let at = { (x: CGFloat, up: CGFloat) in self.onStage(CGPoint(x: x, y: floor + up)) }
        let stops = [at(spot, 0), at(spot, 0), at(spot - step / 2, chest * 0.4), at(spot - step, 0), at(spot - step, 0),
                     at(spot - step * 1.5, chest * 0.4), at(spot - step * 2, 0), at(spot - step * 2, 0)]
        let seconds = [0, open + 0.3, open + 0.5, open + 0.7, open + 0.9, open + 1.1, open + 1.3, duration]
        NotchMascotEncounterArt.mimic(in: canvas, size: chest, stops: stops, times: Self.marks(seconds, of: duration),
                                      duration: duration, openAt: open / duration, closeAt: close / duration)
        NotchMascotPlayEffects.magicSmoke(in: canvas, at: at(spot, chest * 0.3), radius: chest * 0.5,
                                          energy: NotchMascotPlay.Energy(red: 0.8, green: 0.75, blue: 0.7), count: 5)
        sound(.poof, pan: pan(spot))
        sound(.creak, pan: pan(spot), after: open - 0.2)
        for bite in [open + 0.1, open + 0.8, open + 1.5] {
            sound(.munch, pan: pan(spot), after: bite)
        }
        later(open + 0.2) { [weak self] in
            self?.encounterMarker("CHOMP", on: canvas, at: CGPoint(x: spot, y: floor + chest * 1.1))
        }
        later(duration - 0.1) { [weak self] in
            guard let self else { return }
            let last = spot - step * 2
            NotchMascotPlayEffects.magicSmoke(in: canvas, at: at(last, chest * 0.3), radius: chest * 0.5,
                                              energy: NotchMascotPlay.Energy(red: 0.8, green: 0.75, blue: 0.7), count: 5)
            NotchMascotPlayEffects.goldCoins(in: canvas, at: at(last, chest * 0.3), radius: max(3, chest * 0.12))
            sound(.poof, pan: self.pan(last))
            sound(.coin, pan: self.pan(last), after: 0.3)
        }
        encounterStep(after: 0.3) { [weak self] in
            self?.react(.surprised)
            self?.face(toward: spot)
        }
        encounterStep(after: 1.0) { [weak self] in
            self?.react(.perk)
            self?.stroll(to: near, pace: 1.4)
        }
        encounterStep(after: open + 0.2) { [weak self] in self?.react(.surprised) }
        encounterStep(after: open + 0.5) { [weak self] in
            self?.react(.panic)
            self?.hop(dx: -side * 260, dy: 560)
        }
        encounterStep(after: open + 1.6) { [weak self] in self?.react(.sweat) }
        encounterStep(after: duration + 0.3) { [weak self] in
            self?.react(.celebrate)
            self?.encounterMarker("+10", on: canvas, at: CGPoint(x: spot - step * 2, y: floor + chest))
        }
        return duration + 1.4
    }
    /// A hooded seller with a great pack walks up and shows its wares; it pays
    /// a coin, gets something back, and the seller goes the way it came.
    private func merchant(on canvas: CALayer) -> TimeInterval {
        let side = roomier
        let feet = body.position
        let area = self.area(for: feet)
        let seller = max(44, size * 1.15)
        let stopX = onFloor(feet.x + side * (size * 0.6 + seller * 0.6))
        let edge = side > 0 ? area.maxX + seller : area.minX - seller
        let fromX = stopX + side * min(abs(edge - stopX), 360)
        let walkIn = TimeInterval(abs(fromX - stopX) / 90)
        // The others out queue up behind it, and the seller waits for each.
        let queue = min(NotchMascotEncounters.queueLength, crowd?() ?? 0)
        let arrive = walkIn, leave = walkIn + 4.6 + Double(queue) * NotchMascotEncounters.queueTurn
        let duration = leave + walkIn
        NotchMascotEncounterArt.merchant(in: canvas, fromX: onStage(CGPoint(x: fromX, y: 0)).x,
                                         stopX: onStage(CGPoint(x: stopX, y: 0)).x, toX: onStage(CGPoint(x: fromX, y: 0)).x,
                                         floor: onStage(CGPoint(x: 0, y: feet.y)).y, size: seller, duration: duration,
                                         arriveAt: arrive / duration, leaveAt: leave / duration)
        let hand = CGPoint(x: stopX - side * seller * 0.2, y: feet.y + seller * 0.6)
        sound(.chime, pan: pan(stopX), after: arrive + 0.2)
        later(arrive + 0.4) { [weak self] in
            self?.encounterMarker("SHOP", on: canvas, at: CGPoint(x: stopX, y: feet.y + seller * 1.25))
        }
        let ware: NotchMascotIslandPlay.Thing = [.potion, .key, .flower, .cookie, .balloon, .star].randomElement() ?? .potion
        encounterStep(after: 0.6) { [weak self] in
            self?.react(.perk)
            self?.face(toward: fromX)
        }
        encounterStep(after: arrive + 0.5) { [weak self] in self?.react(.bounce) }
        encounterStep(after: arrive + 1.7) { [weak self] in
            guard let self else { return }
            NotchMascotPlayEffects.fly(.coin, in: canvas, from: self.onStage(self.hand(toward: side)), to: self.onStage(hand),
                                       duration: 0.7, side: max(12, self.size * 0.28), while: self.outingLasts)
            sound(.coin, pan: self.pan(stopX), after: 0.6)
        }
        encounterStep(after: arrive + 2.8) { [weak self] in
            guard let self else { return }
            NotchMascotPlayEffects.fly(ware, in: canvas, from: self.onStage(hand), to: self.onStage(self.head),
                                       duration: 0.8, side: max(14, self.size * 0.34), while: self.outingLasts)
        }
        encounterStep(after: arrive + 3.7) { [weak self] in
            guard let self else { return }
            self.react(.celebrate)
            NotchMascotPlayEffects.burst(.sparkles, in: canvas, at: self.onStage(self.head), size: self.size * 0.9,
                                         energy: NotchMascotPlay.energy(for: self.look))
            self.encounterMarker("+1", on: canvas, at: CGPoint(x: self.head.x, y: self.head.y + self.size * 0.35))
        }
        if queue > 0 {
            later(arrive + 3.9) { [weak self] in self?.encounterSpot?(.merchant, CGPoint(x: stopX, y: feet.y)) }
        }
        encounterStep(after: leave + 0.3) { [weak self] in self?.react(.wave) }
        visitorsLeave = duration
        return leave + 1.6
    }
    /// Bubbles rise round it and it jumps at them, then a big one takes it in
    /// a moment and pops.
    private func bubble(on canvas: CALayer) -> TimeInterval {
        let side = roomier
        let feet = body.position
        let small = max(14, size * 0.4)
        var pops: [TimeInterval] = []
        for index in 0..<5 {
            let x = feet.x + CGFloat(index - 2) * size * 1.1 + CGFloat.random(in: -10...10)
            let rise = size * CGFloat.random(in: 3.5...5.5)
            let delay = Double(index) * 0.45
            let length = Double.random(in: 3...4.4)
            let stops = [CGPoint(x: x, y: feet.y), CGPoint(x: x + 14, y: feet.y + rise * 0.35),
                         CGPoint(x: x - 12, y: feet.y + rise * 0.7), CGPoint(x: x + 6, y: feet.y + rise)].map(onStage)
            NotchMascotEncounterArt.bubble(in: canvas, size: small * CGFloat.random(in: 0.7...1.2), stops: stops,
                                           duration: length, delay: delay)
            pops.append(delay + length)
        }
        // One rises right over its head, for it to jump at.
        let over = CGPoint(x: head.x, y: head.y + size * 0.5)
        NotchMascotEncounterArt.bubble(in: canvas, size: small, stops: [CGPoint(x: feet.x + side * size, y: feet.y),
                                                                        CGPoint(x: feet.x + side * size * 0.4, y: feet.y + size * 0.8),
                                                                        over].map(onStage),
                                       duration: 2.6, delay: 0.3)
        pops.append(2.9)
        for pop in pops { sound(.pop, pan: pan(feet.x), after: pop) }
        let big = size * 1.9
        let middle = figureCenter
        let entry = CGPoint(x: middle.x + side * size * 5, y: middle.y + size * 0.4)
        let stops = [entry, CGPoint(x: middle.x + side * size * 2.4, y: middle.y + size * 0.6), middle,
                     CGPoint(x: middle.x + 3, y: middle.y + 5), CGPoint(x: middle.x - 2, y: middle.y + 2), middle].map(onStage)
        NotchMascotEncounterArt.bubble(in: canvas, size: big, stops: stops, duration: 3.6, delay: 4.4)
        sound(.pop, pan: pan(middle.x), after: 8.0)
        sound(.splat, pan: pan(middle.x), after: 8.05)
        encounterStep(after: 0.3) { [weak self] in self?.react(.perk) }
        encounterStep(after: 2.45) { [weak self] in self?.hop(dx: 0, dy: 620) }
        encounterStep(after: 3.0) { [weak self] in
            guard let self else { return }
            self.encounterMarker("POP", on: canvas, at: CGPoint(x: over.x, y: over.y + self.size * 0.3))
        }
        encounterStep(after: 3.6) { [weak self] in self?.react(.bounce) }
        encounterStep(after: 4.6) { [weak self] in self?.face(toward: entry.x) }
        encounterStep(after: 5.4) { [weak self] in self?.react(.surprised) }
        encounterStep(after: 6.3) { [weak self] in self?.react(.love) }
        encounterStep(after: 8.05) { [weak self] in
            self?.react(.surprised)
            self?.hop(dx: 0, dy: 300)
        }
        encounterStep(after: 8.8) { [weak self] in self?.react(.sweat) }
        return 9.8
    }
    /// A cardboard box drops by it; it gets under, is nearly seen, sneaks
    /// along a way inside and comes out.
    private func cardboardBox(on canvas: CALayer) -> TimeInterval {
        let side = roomier
        let feet = body.position
        let area = self.area(for: feet)
        let crate = size * 1.5
        let x0 = onFloor(feet.x + side * size * 2.2)
        let x1 = onFloor(x0 + side * size * 3)
        let walk = walkTime(to: x0, from: feet.x, pace: 1.4)
        let sneak = walkTime(to: x1, from: x0, pace: 1)
        let under = 1.4 + walk
        let goes = under + 1.6, there = goes + sneak
        let duration = there + 1.8
        let floor = feet.y
        let at = { (x: CGFloat, up: CGFloat) in self.onStage(CGPoint(x: x, y: floor + up)) }
        let stops = [at(x0, area.maxY - floor + crate), at(x0, 0), at(x0, 0), at(x0, size * 0.9), at(x0, size * 0.9),
                     at(x0, 0), at(x0, 0), at(x1, 0), at(x1, 0), at(x1, size * 2.2), at(x1, size * 2.4)]
        let seconds = [0, 0.6, under - 0.6, under - 0.35, under + 0.05, under + 0.25, goes, there, there + 0.6,
                       there + 1.1, duration]
        NotchMascotEncounterArt.box(in: canvas, size: crate, stops: stops, times: Self.marks(seconds, of: duration),
                                    duration: duration)
        sound(.thud, pan: pan(x0), after: 0.6)
        sound(.thud, pan: pan(x0), after: under + 0.25)
        sound(.alert, pan: pan(x0), after: under + 0.8)
        sound(.whoosh, pan: pan(x1), after: there + 0.6)
        later(under + 0.8) { [weak self] in
            self?.encounterMarker("!", on: canvas, at: CGPoint(x: x0, y: floor + crate * 0.82 + crate * 0.25))
        }
        encounterStep(after: 0.7) { [weak self] in
            self?.react(.surprised)
            self?.face(toward: x0)
        }
        encounterStep(after: 1.4) { [weak self] in
            self?.react(.perk)
            self?.stroll(to: x0, pace: 1.4)
        }
        encounterStep(after: goes) { [weak self] in self?.stroll(to: x1, pace: 1) }
        encounterStep(after: there + 0.7) { [weak self] in self?.react(.peek) }
        encounterStep(after: there + 1.5) { [weak self] in
            guard let self else { return }
            self.react(.celebrate)
            self.encounterMarker("?", on: canvas, at: CGPoint(x: self.head.x, y: self.head.y + self.size * 0.35))
        }
        return duration + 0.6
    }
    /// A crack of loose pixels opens beside it: it flickers, a few coins
    /// fall out, and it seals.
    private func glitch(on canvas: CALayer) -> TimeInterval {
        let side = roomier
        let feet = body.position
        let center = CGPoint(x: onFloor(feet.x + side * size * 1.8), y: feet.y + size * 1.1)
        let duration: TimeInterval = 5.6
        later(0.2) { [weak self] in
            guard let self else { return }
            NotchMascotEncounterArt.glitch(in: canvas, at: self.onStage(center), height: self.size * 2.2, duration: duration)
        }
        for at in [0.2, 1.1, 2.7, 4.1, 5.5] { sound(.bleep, pan: pan(center.x), after: at) }
        later(1.3) { [weak self] in
            guard let self else { return }
            self.encounterMarker("ERROR", on: canvas, at: CGPoint(x: center.x, y: center.y + self.size * 1.4))
        }
        later(3.2) { [weak self] in
            guard let self else { return }
            NotchMascotPlayEffects.goldCoins(in: canvas, at: self.onStage(center), radius: max(3, self.size * 0.13))
            sound(.coin, pan: self.pan(center.x), after: 0.2)
        }
        encounterStep(after: 0.4) { [weak self] in
            self?.react(.surprised)
            self?.face(toward: center.x)
        }
        encounterStep(after: 1.4) { [weak self] in
            guard let self else { return }
            self.react(.flash)
            guard self.growth == 1, self.growWork == nil else { return }
            self.flicker(to: 0.75)
            self.encounterStep(after: 0.7) { [weak self] in self?.flicker(to: 1) }
        }
        encounterStep(after: 2.0) { [weak self] in self?.sway(amplitude: 0.14, speed: 60, duration: 0.9) }
        encounterStep(after: 3.5) { [weak self] in
            guard let self else { return }
            self.react(.bounce)
            self.encounterMarker("+8", on: canvas, at: CGPoint(x: self.head.x, y: self.head.y + self.size * 0.35))
        }
        encounterStep(after: 6.0) { [weak self] in self?.react(.confused) }
        encounterStep(after: 6.7) { [weak self] in self?.react(.lookAround) }
        return 7.4
    }
    /// A little boat sails along the top of the Dock; on the floor it jumps
    /// it as it passes, and waves it off.
    private func dockBoat(on canvas: CALayer) -> TimeInterval {
        let feet = body.position
        let area = self.area(for: feet)
        let fromLeft = Bool.random()
        let craft = max(40, size)
        let fromX = fromLeft ? area.minX - craft * 1.8 : area.maxX + craft * 1.8
        let toX = fromLeft ? area.maxX + craft * 1.8 : area.minX - craft * 1.8
        let speed = max(150, abs(toX - fromX) / 9)
        let duration = TimeInterval(abs(toX - fromX) / speed)
        NotchMascotEncounterArt.boat(in: canvas, fromX: onStage(CGPoint(x: fromX, y: 0)).x,
                                     toX: onStage(CGPoint(x: toX, y: 0)).x,
                                     water: onStage(CGPoint(x: 0, y: area.minY)).y, size: craft, duration: duration)
        let passes = TimeInterval(abs(feet.x - fromX) / speed)
        sound(.toot, pan: pan(fromLeft ? area.minX : area.maxX), after: 0.6)
        sound(.toot, pan: pan(feet.x), after: passes + 0.9)
        let onTheFloor = perch == nil
        encounterStep(after: 0.6) { [weak self] in
            self?.react(.perk)
            self?.face(toward: fromX)
        }
        encounterStep(after: max(0.9, passes - 1.3)) { [weak self] in self?.react(.bounce) }
        if onTheFloor {
            encounterStep(after: max(1.0, passes - 0.4)) { [weak self] in self?.hop(dx: 0, dy: 760) }
        }
        encounterStep(after: passes + 1.1) { [weak self] in
            self?.face(toward: toX)
            self?.react(.wave)
        }
        visitorsLeave = duration
        return min(duration, passes + 3)
    }
    /// A satellite drifts across the top of the screen, blinking. Most
    /// watch it go and wave; a hologram flickers as its signal reaches her,
    /// and an android beeps back and fills its gauge.
    private func satellite(on canvas: CALayer) -> TimeInterval {
        let area = self.area(for: body.position)
        let fromLeft = Bool.random()
        let fromX = fromLeft ? area.minX - 40 : area.maxX + 40
        let toX = fromLeft ? area.maxX + 40 : area.minX - 40
        let y = area.maxY - area.height * CGFloat.random(in: 0.08...0.18)
        let duration: TimeInterval = 11
        NotchMascotEncounterArt.satellite(in: canvas, from: onStage(CGPoint(x: fromX, y: y)), to: onStage(CGPoint(x: toX, y: y)),
                                          size: max(26, size * 0.6), duration: duration)
        let above = TimeInterval(abs(body.position.x - fromX) / abs(toX - fromX)) * duration
        for at in stride(from: 0.8, to: duration, by: 2.2) {
            sound(.bleep, pan: pan(fromX + (toX - fromX) * CGFloat(at / duration)), after: at)
        }
        let style = look.style
        encounterStep(after: 0.6) { [weak self] in
            self?.react(.peek)
            self?.face(toward: fromX)
        }
        encounterStep(after: max(1.2, above - 0.6)) { [weak self] in
            guard let self else { return }
            self.face(toward: toX)
            switch style {
            case .hologram:
                self.host?.mascot.phase(for: 1.2)
                NotchMascotPlayEffects.burst(.sparkles, in: canvas, at: self.onStage(self.head), size: self.size, energy: self.energy)
            case .android:
                self.host?.mascot.charge(for: 2)
                sound(.bleep, pan: self.pan(self.body.position.x), after: 0.3)
                sound(.bleep, pan: self.pan(self.body.position.x), after: 0.6)
            default:
                self.react(.surprised)
            }
            self.occasionMarkerOnStage(style == .hologram || style == .android ? "PING!" : "?", canvas: canvas)
        }
        encounterStep(after: above + 1.6) { [weak self] in self?.react(.wave) }
        visitorsLeave = duration
        return min(duration, above + 3.2)
    }
    /// Star after star streaks over the top of the screen: it watches each
    /// one, makes a wish, and its eyes shine.
    private func meteorShower(on canvas: CALayer) -> TimeInterval {
        let area = self.area(for: body.position)
        let way: CGFloat = Bool.random() ? 1 : -1
        for (index, at) in [0.2, 1.0, 1.5, 2.4, 2.8, 3.6].enumerated() {
            let startX = area.minX + area.width * CGFloat.random(in: 0.1...0.9)
            let start = CGPoint(x: startX, y: area.maxY - CGFloat.random(in: 10...60))
            let end = CGPoint(x: startX + way * area.width * CGFloat.random(in: 0.2...0.35),
                              y: start.y - area.height * CGFloat.random(in: 0.2...0.3))
            later(at) { [weak self] in
                guard let self else { return }
                NotchMascotEncounterArt.shootingStar(in: canvas, from: self.onStage(start), to: self.onStage(end),
                                                     duration: 0.9)
                if index % 2 == 0 { sound(.magic, pan: self.pan(end.x), after: 0.7) }
            }
        }
        encounterStep(after: 0.3) { [weak self] in self?.react(.perk) }
        encounterStep(after: 1.4) { [weak self] in self?.react(.surprised) }
        encounterStep(after: 3.0) { [weak self] in
            guard let self else { return }
            self.react(.love)
            self.occasionMarkerOnStage("WISH!", canvas: canvas)
        }
        encounterStep(after: 4.6) { [weak self] in
            guard let self else { return }
            NotchMascotPlayEffects.float("✦", in: canvas, at: self.onStage(self.head), size: max(9, self.size * 0.22),
                                         color: CGColor(srgbRed: 1, green: 0.88, blue: 0.4, alpha: 1), count: 4)
        }
        encounterStep(after: 6.6) { [weak self] in self?.react(.relax) }
        return 7.6
    }
    /// A balloon somebody let go of drifts up past it: it jumps for the
    /// string, misses, and waves it goodbye.
    private func lostBalloon(on canvas: CALayer) -> TimeInterval {
        let feet = body.position
        let area = self.area(for: feet)
        let side = roomier
        let from = CGPoint(x: feet.x + side * size * 2.4, y: area.minY - 30)
        let to = CGPoint(x: feet.x - side * size * 0.6, y: area.maxY + 60)
        NotchMascotPlayEffects.fly(.balloon, in: canvas, from: onStage(from), to: onStage(to), duration: 6,
                                   side: max(18, size * 0.45), while: outingLasts)
        encounterStep(after: 0.6) { [weak self] in
            self?.react(.perk)
            self?.face(toward: from.x)
        }
        encounterStep(after: 1.8) { [weak self] in
            guard let self else { return }
            self.react(.bounce)
            if self.perch == nil { self.hop(dx: side * 120, dy: 720) }
        }
        encounterStep(after: 3.0) { [weak self] in self?.react(.sweat) }
        encounterStep(after: 4.4) { [weak self] in self?.react(.wave) }
        visitorsLeave = 6
        return 6.4
    }
    /// A rainbow arches over the screen and fades: it stares, and is glad.
    private func rainbow(on canvas: CALayer) -> TimeInterval {
        let area = self.area(for: body.position)
        let span = min(area.width * 0.7, 900)
        let center = CGPoint(x: min(area.maxX - span / 2, max(area.minX + span / 2, body.position.x)), y: area.minY)
        NotchMascotEncounterArt.rainbow(in: canvas, center: onStage(center), radius: span / 2, duration: 6.5)
        sound(.chime, pan: pan(center.x), after: 0.5)
        encounterStep(after: 0.6) { [weak self] in self?.react(.surprised) }
        encounterStep(after: 1.8) { [weak self] in
            guard let self else { return }
            self.react(.love)
            NotchMascotPlayEffects.burst(.sparkles, in: canvas, at: self.onStage(self.head), size: self.size, energy: self.energy)
        }
        encounterStep(after: 4.0) { [weak self] in self?.sway(amplitude: 0.08, speed: 4, duration: 2) }
        visitorsLeave = 6.5
        return 6.8
    }
    /// Gravity lets go: it drifts up off the floor among little stars,
    /// tumbling slowly, and comes down with a bump when it takes hold again.
    private func zeroGravity(on canvas: CALayer) -> TimeInterval {
        let feet = body.position
        let up = CGPoint(x: feet.x + roomier * size * 0.6, y: feet.y + size * 2.2)
        NotchMascotEncounterArt.weightlessStars(in: canvas, around: onStage(CGPoint(x: feet.x, y: feet.y + size * 1.6)),
                                                reach: size * 1.6, duration: 6)
        sound(.warble, pan: pan(feet.x), after: 0.2)
        encounterStep(after: 0.2) { [weak self] in
            guard let self else { return }
            self.react(.surprised)
            self.emote(.exclaim)
            self.glide(to: up, over: 2.6)
            self.sway(amplitude: 0.35, speed: 1.6, duration: 5)
        }
        encounterStep(after: 3.0) { [weak self] in
            guard let self else { return }
            self.pullFace(.starstruck, for: 2.4)
            NotchMascotPlayEffects.float("✦", in: canvas, at: self.onStage(self.head), size: max(9, self.size * 0.2),
                                         color: Self.color(.gold), count: 3)
        }
        encounterStep(after: 5.4) { [weak self] in
            guard let self else { return }
            self.pullFace(.terrified, for: 1.2)
            self.emote(.interrobang)
            self.glide(to: feet, over: 0.45)
            self.sound(.thud, pan: self.pan(feet.x), after: 0.45)
        }
        encounterStep(after: 6.0) { [weak self] in
            guard let self else { return }
            self.react(.confused)
            NotchMascotPlayEffects.magicSmoke(in: canvas, at: self.onStage(CGPoint(x: feet.x, y: feet.y + 2)), radius: self.size * 0.25,
                                              energy: NotchMascotPlay.Energy(red: 0.72, green: 0.68, blue: 0.62), count: 3)
            NotchMascotPlayEffects.arcadeMarker("ZERO G", in: canvas,
                                                at: self.onStage(CGPoint(x: self.head.x, y: self.head.y + self.size * 0.45)),
                                                cell: max(1.6, self.size * 0.05))
        }
        visitorsLeave = 6.5
        return 7.5
    }
    /// A rain cloud drifts over it, raining all the way: under an umbrella
    /// it stays dry and pleased with itself; without one it gets soaked,
    /// grumbles, and shakes itself off once the cloud has gone.
    private func rainShower(on canvas: CALayer) -> TimeInterval {
        let feet = body.position
        let area = self.area(for: feet)
        let side = roomier
        let reach = min(area.width * 0.3, 420)
        let from = CGPoint(x: feet.x - side * reach, y: feet.y + size * 2.3)
        let to = CGPoint(x: feet.x + side * reach, y: feet.y + size * 2.3)
        NotchMascotEncounterArt.rainCloud(in: canvas, from: onStage(from), to: onStage(to), width: max(size * 2.6, 90),
                                          reach: size * 2.1, duration: 8)
        sound(.whoosh, pan: pan(feet.x), after: 0.3)
        let sheltered = look.accessory == .umbrella
        encounterStep(after: 1.0) { [weak self] in
            self?.react(.peek)
            self?.face(toward: from.x)
        }
        encounterStep(after: 3.2) { [weak self] in
            guard let self else { return }
            if sheltered {
                self.pullFace(.smug, for: 4)
                self.react(.wave)
            } else {
                self.react(.sweat)
                self.pullFace(.terrified, for: 3)
                self.emote(.curse)
                self.sway(amplitude: 0.18, speed: 10, duration: 3)
            }
            NotchMascotPlayEffects.float("•", in: canvas, at: self.onStage(CGPoint(x: feet.x, y: feet.y + 2)),
                                         size: max(7, self.size * 0.14), color: Self.color(.blue), count: 4)
        }
        encounterStep(after: 6.4) { [weak self] in
            guard let self else { return }
            let mark = self.onStage(CGPoint(x: self.head.x, y: self.head.y + self.size * 0.45))
            if sheltered {
                self.react(.celebrate)
                NotchMascotPlayEffects.arcadeMarker("DRY!", in: canvas, at: mark, cell: max(1.6, self.size * 0.05))
            } else {
                self.sway(amplitude: 0.4, speed: 16, duration: 0.9)
                NotchMascotPlayEffects.float("•", in: canvas, at: self.onStage(self.head), size: max(7, self.size * 0.14),
                                             color: Self.color(.blue), count: 5)
                NotchMascotPlayEffects.arcadeMarker("BRR", in: canvas, at: mark, cell: max(1.6, self.size * 0.05))
                self.pullFace(.bored, for: 2)
            }
        }
        visitorsLeave = 8
        return 8.6
    }
    /// Butterflies flutter across past it. With a net it leaps, catches one
    /// and lets it go again; under a crown of flowers they settle on it; with
    /// neither it jumps after them and they get away.
    private func butterflies(on canvas: CALayer) -> TimeInterval {
        let feet = body.position
        let area = self.area(for: feet)
        let side = roomier
        let from = CGPoint(x: feet.x - side * size * 3, y: feet.y + size * 1.4)
        let to = CGPoint(x: feet.x + side * min(area.width * 0.35, 520), y: feet.y + size * 2.6)
        NotchMascotEncounterArt.butterflies(in: canvas, from: onStage(from), to: onStage(to), count: 4,
                                            size: max(10, size * 0.34), duration: 7)
        sound(.chime, pan: pan(feet.x), after: 0.4)
        let netted = look.accessory == .butterflyNet
        let crowned = look.accessory == .flowerCrown
        encounterStep(after: 0.6) { [weak self] in
            self?.react(.perk)
            self?.face(toward: from.x)
        }
        encounterStep(after: 2.2) { [weak self] in
            guard let self else { return }
            if crowned {
                self.react(.love)
                self.pullFace(.love, for: 3)
            } else {
                self.react(netted ? .ready : .bounce)
                if self.perch == nil { self.hop(dx: side * (netted ? 140 : 100), dy: netted ? 760 : 620) }
            }
        }
        encounterStep(after: 3.8) { [weak self] in
            guard let self else { return }
            let mark = self.onStage(CGPoint(x: self.head.x, y: self.head.y + self.size * 0.45))
            NotchMascotPlayEffects.float("✿", in: canvas, at: self.onStage(self.head), size: max(8, self.size * 0.18),
                                         color: Self.color(.pink), count: crowned ? 4 : 2)
            if netted {
                self.react(.celebrate)
                NotchMascotPlayEffects.arcadeMarker("GOTCHA", in: canvas, at: mark, cell: max(1.6, self.size * 0.05))
            } else if crowned {
                self.sway(amplitude: 0.08, speed: 3, duration: 2)
                NotchMascotPlayEffects.arcadeMarker("SPRING", in: canvas, at: mark, cell: max(1.6, self.size * 0.05))
            } else {
                self.react(.sweat)
                self.emote(.question)
            }
        }
        encounterStep(after: 5.8) { [weak self] in self?.react(.wave) }
        visitorsLeave = 7
        return 7.4
    }
    /// A fish leaps out of the floor beside it and back in. With a rod it
    /// lands the fish, and the day's luck may pay for it; without one the
    /// splash soaks it.
    private func fishJump(on canvas: CALayer) -> TimeInterval {
        let feet = body.position
        let side = roomier
        let from = CGPoint(x: feet.x + side * size * 0.8, y: feet.y - size * 0.1)
        let to = CGPoint(x: feet.x + side * size * 2.8, y: feet.y - size * 0.1)
        let rod = look.accessory == .fishingRod
        encounterStep(after: 0.8) { [weak self] in
            guard let self else { return }
            self.react(.peek)
            self.face(toward: from.x)
            NotchMascotPlayEffects.float("~", in: canvas, at: self.onStage(CGPoint(x: from.x, y: from.y + 2)),
                                         size: max(8, self.size * 0.18), color: Self.color(.blue), count: 2)
        }
        encounterStep(after: 2.0) { [weak self] in
            guard let self else { return }
            NotchMascotEncounterArt.leapingFish(in: canvas, from: self.onStage(from), to: self.onStage(to),
                                                height: self.size * 2.2, size: max(12, self.size * 0.45), duration: 1.6)
            self.sound(.whoosh, pan: self.pan(from.x))
            self.react(.surprised)
            self.emote(.exclaim)
        }
        encounterStep(after: 3.6) { [weak self] in
            guard let self else { return }
            let mark = self.onStage(CGPoint(x: self.head.x, y: self.head.y + self.size * 0.45))
            if rod {
                let paid = NotchMascotLuck.pay(20)
                if paid > 0 { NotchMascotRPG.collect(gold: paid) }
                self.react(.celebrate)
                self.pullFace(.starstruck, for: 2)
                NotchMascotPlayEffects.burst(.coins, in: canvas, at: self.onStage(self.head), size: self.size, energy: self.energy)
                NotchMascotPlayEffects.arcadeMarker(paid > 0 ? "+\(paid)" : "BIG ONE!", in: canvas, at: mark,
                                                    cell: max(1.6, self.size * 0.05))
            } else {
                self.pullFace(.terrified, for: 1.6)
                self.sway(amplitude: 0.3, speed: 14, duration: 0.9)
                NotchMascotPlayEffects.float("•", in: canvas, at: self.onStage(self.head), size: max(7, self.size * 0.14),
                                             color: Self.color(.blue), count: 5)
                NotchMascotPlayEffects.arcadeMarker("SPLASH", in: canvas, at: mark, cell: max(1.6, self.size * 0.05))
            }
        }
        encounterStep(after: 5.6) { [weak self] in self?.react(rod ? .wave : .confused) }
        visitorsLeave = 5.8
        return 6.6
    }
    /// A heart flies in from someone off the edge of the screen: it looks
    /// round for who sent it, and blushes.
    private func secretAdmirer(on canvas: CALayer) -> TimeInterval {
        let area = self.area(for: body.position)
        let fromRight = Bool.random()
        let from = CGPoint(x: fromRight ? area.maxX + 30 : area.minX - 30, y: area.minY + area.height * 0.3)
        later(0.4) { [weak self] in
            guard let self else { return }
            NotchMascotPlayEffects.fly(.heart, in: canvas, from: self.onStage(from), to: self.onStage(self.head),
                                       duration: 1.6, side: max(14, self.size * 0.34), while: self.outingLasts)
        }
        encounterStep(after: 0.3) { [weak self] in self?.face(toward: from.x) }
        encounterStep(after: 2.1) { [weak self] in
            guard let self else { return }
            self.react(.surprised)
            NotchMascotPlayEffects.burst(.hearts, in: canvas, at: self.onStage(self.head), size: self.size, energy: self.energy)
        }
        encounterStep(after: 3.0) { [weak self] in
            guard let self else { return }
            self.react(.lookAround)
            self.occasionMarkerOnStage("♥?", canvas: canvas)
        }
        encounterStep(after: 4.8) { [weak self] in self?.react(.love) }
        return 6
    }
    /// An arcade marker over its head on the encounter's stage.
    private func occasionMarkerOnStage(_ text: String, canvas: CALayer) {
        NotchMascotPlayEffects.arcadeMarker(text, in: canvas, at: onStage(CGPoint(x: head.x, y: head.y + size * 0.35)),
                                            cell: max(1.6, size * 0.05))
    }
    /// A waste bin waddles up and spits its paper round it; it throws each
    /// ball back in, and the bin goes off pleased.
    private func trashCan(on canvas: CALayer) -> TimeInterval {
        let side = roomier
        let feet = body.position
        let area = self.area(for: feet)
        let bin = max(40, size * 1.1)
        let standX = onFloor(feet.x + side * size * 2.8)
        let edge = side > 0 ? area.maxX + bin : area.minX - bin
        let entry = standX + side * min(abs(edge - standX), 320)
        let walkIn = TimeInterval(abs(entry - standX) / 110)
        let mouth = CGPoint(x: standX, y: feet.y + bin * 0.85)
        let spots = [feet.x - side * size, feet.x - side * size * 2, feet.x + side * size * 1.4].map(onFloor)
        let spills = [walkIn + 0.6, walkIn + 1.1, walkIn + 1.6]
        var tosses: [TimeInterval] = []
        var clock = walkIn + 2.6, at = feet.x
        for spot in spots {
            let walk = walkTime(to: spot, from: at, pace: 1.6)
            let toss = clock + walk + 0.3
            let start = clock
            encounterStep(after: start) { [weak self] in self?.stroll(to: spot, pace: 1.6) }
            encounterStep(after: toss) { [weak self] in
                guard let self else { return }
                self.face(toward: standX)
                self.react(.ready)
                sound(.boing, pan: self.pan(spot))
            }
            encounterStep(after: toss + 0.7) { [weak self] in
                self?.encounterMarker("+10", on: canvas, at: CGPoint(x: standX, y: mouth.y + bin * 0.35))
            }
            tosses.append(toss)
            clock = toss + 0.8
            at = spot
        }
        let leave = clock + 0.9
        let duration = leave + walkIn
        let burps = spills.map { $0 / duration } + tosses.map { ($0 + 0.55) / duration } + [(leave - 0.5) / duration]
        let stops = [entry, standX, standX, entry].map { self.onStage(CGPoint(x: $0, y: feet.y)) }
        NotchMascotEncounterArt.trashCan(in: canvas, size: bin, stops: stops,
                                         times: Self.marks([0, walkIn, leave, duration], of: duration), duration: duration,
                                         burps: burps)
        for (index, spot) in spots.enumerated() {
            NotchMascotEncounterArt.paperBall(in: canvas, mouth: onStage(mouth), spot: onStage(CGPoint(x: spot, y: feet.y)),
                                              size: max(8, size * 0.22), spillAt: spills[index], tossAt: tosses[index])
            sound(.creak, pan: pan(standX), after: spills[index] - 0.1)
            sound(.pop, pan: pan(standX), after: spills[index])
        }
        later(leave - 0.5) { [weak self] in
            guard let self else { return }
            NotchMascotPlayEffects.burst(.hearts, in: canvas, at: self.onStage(CGPoint(x: standX, y: mouth.y + bin * 0.2)),
                                         size: bin, energy: NotchMascotPlay.energy(for: self.look))
            sound(.chime, pan: self.pan(standX))
        }
        encounterStep(after: 0.5) { [weak self] in
            self?.react(.perk)
            self?.face(toward: entry)
        }
        encounterStep(after: spills[0] + 0.2) { [weak self] in self?.react(.surprised) }
        encounterStep(after: spills[2] + 0.4) { [weak self] in self?.react(.confused) }
        encounterStep(after: leave) { [weak self] in self?.react(.celebrate) }
        visitorsLeave = duration
        return leave + 1.2
    }
    /// In the daytime a cup of coffee is set down by it: it drinks, runs
    /// round like mad a while, and then flags.
    private func coffee(on canvas: CALayer) -> TimeInterval {
        let side = roomier
        let feet = body.position
        let cup = max(22, size * 0.5)
        let cupX = onFloor(feet.x + side * size * 1.6)
        let standX = onFloor(cupX - side * (size * 0.55 + cup * 0.4))
        let walk = walkTime(to: standX, from: feet.x, pace: 1.2)
        let there = 1.2 + walk
        let drunk = there + 2.4
        let duration = there + 7.6
        NotchMascotEncounterArt.coffee(in: canvas, x: onStage(CGPoint(x: cupX, y: 0)).x,
                                       floor: onStage(CGPoint(x: 0, y: feet.y)).y, size: cup, duration: duration,
                                       emptyAt: drunk / duration)
        sound(.pop, pan: pan(cupX), after: 0.3)
        sound(.slurp, pan: pan(cupX), after: there + 0.4)
        sound(.slurp, pan: pan(cupX), after: there + 1.7)
        encounterStep(after: 0.4) { [weak self] in
            self?.react(.perk)
            self?.face(toward: cupX)
        }
        encounterStep(after: 1.2) { [weak self] in self?.stroll(to: standX, pace: 1.2) }
        encounterStep(after: there + 0.3) { [weak self] in
            self?.face(toward: cupX)
            self?.react(.sip)
        }
        encounterStep(after: there + 1.6) { [weak self] in self?.react(.sip) }
        encounterStep(after: drunk + 0.2) { [weak self] in
            guard let self else { return }
            self.react(.flash)
            self.encounterMarker("!!", on: canvas, at: CGPoint(x: self.head.x, y: self.head.y + self.size * 0.35))
            sound(.zap, pan: self.pan(self.head.x))
        }
        for (index, at) in [drunk + 0.7, drunk + 1.3, drunk + 1.9, drunk + 2.5].enumerated() {
            encounterStep(after: at) { [weak self] in
                guard let self else { return }
                let way: CGFloat = index.isMultiple(of: 2) ? -side : side
                self.hop(dx: way * 300, dy: 600)
                NotchMascotPlayEffects.sparks(in: canvas, at: self.onStage(self.figureCenter), reach: self.size * 0.8,
                                              energy: NotchMascotPlay.energy(for: self.look), count: 6)
                sound(.boing, pan: self.pan(self.head.x))
            }
        }
        encounterStep(after: drunk + 3.2) { [weak self] in self?.sway(amplitude: 0.2, speed: 70, duration: 1.0) }
        encounterStep(after: drunk + 4.4) { [weak self] in
            self?.react(.yawn)
            self?.perform(.doze(3), toward: side)
        }
        return drunk + 7.6
    }
}
