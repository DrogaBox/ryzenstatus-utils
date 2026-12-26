// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import QuartzCore

/// Occasions of its own.
extension NotchMascotDesktop {
    /// What it is busy with of its own: longing for something, a game, a
    /// moment the Mac or the calendar brought, a dance.
    enum Occasion: Equatable {
        case craving(NotchMascotCraving), tantrum, fed, tickled
        case fishing, bite, seeking, laser, game, dance
        /// A yard game, played by `yardPlay`.
        case yard
        case show(NotchMascotOccasion)
    }
    private func occasionStep(after delay: TimeInterval, _ block: @escaping () -> Void) {
        let work = DispatchWorkItem(block: block)
        occasionWork.append(work)
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, delay), execute: work)
    }
    private func occasionCanvas() -> CALayer? {
        let stage = occasionStage ?? NotchMascotPlayStage()
        occasionStage = stage
        guard let screen = playScreen else { return nil }
        return stage.layer(over: screen)
    }
    func onOccasion(_ point: CGPoint) -> CGPoint { occasionStage?.point(point) ?? point }
    private func occasionMarker(_ text: String, at point: CGPoint? = nil) {
        guard let canvas = occasionCanvas() else { return }
        let at = point ?? CGPoint(x: head.x, y: head.y + size * 0.35)
        NotchMascotPlayEffects.arcadeMarker(text, in: canvas, at: onOccasion(at), cell: max(1.6, size * 0.05))
    }
    var energy: NotchMascotPlay.Energy { NotchMascotPlay.energy(for: look) }
    /// Starts `kind`, stopping a walk and its plans; nil when it cannot now.
    func beginOccasion(_ kind: Occasion) -> CALayer? {
        guard isOut, !isHoming, press == nil, !inEncounter else { return nil }
        if occasion != nil { endOccasion() }
        if inPlay { interrupted?() }
        cancelItemUse()
        planWork?.cancel(); planWork = nil
        if isWalking {
            setRun(nil)
            mode = .standing
        }
        guard let canvas = occasionCanvas() else { return nil }
        occasion = kind
        return canvas
    }
    /// Done with it in `delay` seconds: it goes on with its own life.
    private func finishOccasion(after delay: TimeInterval) {
        occasionStep(after: delay) { [weak self] in
            guard let self else { return }
            self.endOccasion()
            if self.isOut, self.mode == .standing { self.planNext(after: 2) }
        }
    }
    /// Stops whatever it was busy with at once; what it drew finishes alone.
    func endOccasion() {
        occasionWork.forEach { $0.cancel() }
        occasionWork.removeAll()
        laserTimer?.cancel(); laserTimer = nil
        laserDot?.removeFromSuperlayer(); laserDot = nil
        if upsideDown {
            upsideDown = false
            host?.mascot.setUpsideDown(false)
        }
        if occasion == .seeking { endPeek() }
        if let yard = yardPlay {
            yardPlay = nil
            yard.close()
            endPeek()
        }
        askedFor = false
        guard occasion != nil else { return }
        occasion = nil
        let stage = occasionStage
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self, self.occasionStage === stage, self.occasion == nil else { return }
            stage?.close()
        }
    }
    /// It puts `item` on for `length`, then goes back to what was chosen.
    private func wear(_ item: NotchMascotAccessory?, for length: TimeInterval) {
        guard let item, look.style.takesAccessory, !itemHidden else { return }
        dressUpWork?.cancel()
        dressUpItem = item
        configure(look: baseLook, mood: mood)
        let work = DispatchWorkItem { [weak self] in self?.endDressUp() }
        dressUpWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + length, execute: work)
    }
    /// A click on it while it is busy with something that waits for one.
    /// True when the click was its answer, not a grab.
    func answerOccasion() -> Bool {
        switch occasion {
        case .craving(let craving):
            satisfy(craving)
            return true
        case .bite:
            pullCatch()
            return true
        case .seeking where peekDepth > 0:
            found()
            return true
        case .laser:
            stopLaser()
            return true
        case .none:
            return false
        default:
            endOccasion()
            return false
        }
    }
    // Cravings and tantrums.
    func maybeCrave() -> Bool {
        let now = CACurrentMediaTime()
        guard !isDozing, NotchMascotCravings.shouldStart(since: now - lastCraving, random: Double.random(in: 0..<1))
        else { return false }
        lastCraving = now
        crave(NotchMascotCraving.pick(hour: Calendar.current.component(.hour, from: Date()), style: look.style,
                                      random: Double.random(in: 0..<1)))
        return true
    }
    /// A thought bubble over it shows what it longs for: a click on it is
    /// understanding; left alone too long, it stamps its feet.
    func crave(_ craving: NotchMascotCraving) {
        guard let canvas = beginOccasion(.craving(craving)) else { return }
        react(.perk)
        NotchMascotOccasionArt.thought(in: canvas, over: onOccasion(head), size: max(40, size * 0.95),
                                       icon: .craving(craving), duration: NotchMascotCravings.patience)
        sound(.pop, pan: pan(body.position.x))
        occasionStep(after: 3.5) { [weak self] in self?.react(.lookAround) }
        occasionStep(after: NotchMascotCravings.patience) { [weak self] in self?.tantrum() }
    }
    private func satisfy(_ craving: NotchMascotCraving) {
        occasionWork.forEach { $0.cancel() }
        occasionWork.removeAll()
        occasionStage?.close()
        occasion = .fed
        guard let canvas = occasionCanvas() else { return }
        let from = CGPoint(x: head.x + size * 1.6, y: head.y + size * 1.4)
        NotchMascotPlayEffects.fly(craving.thing, in: canvas, from: onOccasion(from), to: onOccasion(head), duration: 0.7,
                                   side: max(14, size * 0.34), energy: energy, while: outingLasts)
        react(.celebrate)
        hop(dx: 0, dy: 640)
        sound(.chime, pan: pan(body.position.x))
        occasionStep(after: 0.8) { [weak self] in
            guard let self, let canvas = self.occasionCanvas() else { return }
            NotchMascotPlayEffects.burst(.hearts, in: canvas, at: self.onOccasion(self.head), size: self.size * 0.9,
                                         energy: self.energy)
            self.occasionMarker("♥")
        }
        NotchMascotBondStore.shared.record(.moment)
        finishOccasion(after: 2.6)
    }
    /// Nobody understood: it stamps, huffs and turns its back a moment.
    private func tantrum() {
        occasion = .tantrum
        guard let canvas = occasionCanvas() else { return }
        for (index, at) in [0.0, 0.45, 0.9].enumerated() {
            occasionStep(after: at) { [weak self] in
                guard let self else { return }
                self.hop(dx: 0, dy: 300)
                sound(.thud, pan: self.pan(self.body.position.x))
                NotchMascotPlayEffects.magicSmoke(in: canvas, at: self.onOccasion(CGPoint(x: self.head.x, y: self.head.y + self.size * 0.2)),
                                                  radius: self.size * 0.3,
                                                  energy: NotchMascotPlay.Energy(red: 0.95, green: 0.95, blue: 0.95), count: 3)
                if index == 0 {
                    self.react(.confused)
                    self.occasionMarker("HMPH!")
                }
            }
        }
        occasionStep(after: 1.6) { [weak self] in self?.sway(amplitude: 0.12, speed: 30, duration: 1.0) }
        occasionStep(after: 2.8) { [weak self] in self?.react(.sweat) }
        finishOccasion(after: 3.6)
    }
    /// Something was dropped on it: food it catches and eats, anything else
    /// it sniffs at and wonders about.
    func dropped(_ drop: NotchMascotSnackDrop) {
        lastTouched = CACurrentMediaTime()
        if case .craving(let craving) = occasion, drop == .food {
            satisfy(craving)
            return
        }
        guard beginOccasion(.fed) != nil else { return }
        switch drop {
        case .food:
            react(.surprised)
            occasionStep(after: 0.3) { [weak self] in self?.hop(dx: 0, dy: 420) }
            for (index, at) in [0.8, 1.15, 1.5].enumerated() {
                occasionStep(after: at) { [weak self] in
                    guard let self else { return }
                    sound(index == 2 ? .munch : .crunch, pan: self.pan(self.body.position.x))
                    if index == 0 { self.occasionMarker("CHOMP") }
                }
            }
            occasionStep(after: 2.2) { [weak self] in
                guard let self, let canvas = self.occasionCanvas() else { return }
                self.react(.love)
                NotchMascotPlayEffects.float("♥", in: canvas, at: self.onOccasion(self.head), size: max(10, self.size * 0.3),
                                             color: NotchMascotRPGShapes.rgb(0xFF5E8A), count: 3)
                self.occasionMarker("♥ YUM")
            }
            NotchMascotBondStore.shared.record(.moment)
            finishOccasion(after: 4)
        case .other:
            react(.peek)
            occasionStep(after: 1.2) { [weak self] in
                self?.react(.confused)
                self?.occasionMarker("?")
            }
            finishOccasion(after: 2.8)
        }
    }
    // Tickles and the trampoline.
    func trackTickles(at point: CGPoint) {
        guard occasion == nil, press == nil, !inPlay, !inEncounter, !usingItem, !body.airborne, peekDepth == 0, !isDozing
        else { tickles.reset(); return }
        let frame = figureFrame
        let belly = CGRect(x: frame.minX + frame.width * 0.15, y: frame.minY + size * 0.12,
                           width: frame.width * 0.7, height: size * 0.55)
        guard tickles.track(x: point.x, over: belly.contains(point), time: CACurrentMediaTime()) else { return }
        tickled()
    }
    /// It cannot stand it: it laughs, cries with laughter and ends up
    /// rolling on its back kicking.
    private func tickled() {
        guard let canvas = beginOccasion(.tickled) else { return }
        lastTouched = CACurrentMediaTime()
        let side = roomier
        react(.celebrate)
        occasionMarker("HAHAHA!")
        sound(.giggle, pan: pan(body.position.x))
        sound(.giggle, pan: pan(body.position.x), after: 0.6)
        sway(amplitude: 0.22, speed: 38, duration: 1.6)
        occasionStep(after: 0.9) { [weak self] in
            guard let self else { return }
            NotchMascotPlayEffects.float("~", in: canvas, at: self.onOccasion(self.head), size: max(9, self.size * 0.22),
                                         color: NotchMascotRPGShapes.rgb(0x64B5F6), count: 2)
        }
        occasionStep(after: 1.8) { [weak self] in
            guard let self else { return }
            self.tilt(side * 1.5, for: 2.0)
            sound(.giggle, pan: self.pan(self.body.position.x), after: 0.3)
        }
        occasionStep(after: 2.2) { [weak self] in self?.react(.bounce) }
        occasionStep(after: 4.0) { [weak self] in self?.react(.love) }
        NotchMascotBondStore.shared.record(.moment)
        finishOccasion(after: 5)
    }
    /// Falling, it lands on the pointer held under its feet and bounces off
    /// it, higher, with a somersault.
    func checkTrampoline() {
        // Only a fall the user started: dropping down a window on its own,
        // it passes a pointer busy in that window by.
        guard dropped, !inPlay, !leaping, press == nil, occasion != .laser else { return }
        let pointer = NSEvent.mouseLocation
        let now = CACurrentMediaTime()
        guard now - lastBounce > 0.25, bounces < NotchMascotTrampoline.most,
              pointer.y > area(for: body.position).minY + 6,
              NotchMascotTrampoline.bounces(feet: body.position, width: size * figureAspect,
                                            velocityY: body.velocity.dy, pointer: pointer),
              !NotchMascotTrampoline.onLedge(pointer: pointer, ledges: inPlay ? [] : currentLedges())
        else { return }
        lastBounce = now
        bounces += 1
        body.velocity.dy = NotchMascotTrampoline.bounce(velocityY: body.velocity.dy)
        body.velocity.dx *= 0.6
        thrown = false
        lastTouched = now
        sound(.boing, pan: pan(pointer.x))
        host?.mascot.spin(turns: bounces.isMultiple(of: 2) ? -2 : 2, duration: 0.7)
        occasionMarker(bounces == 1 ? "BOING!" : "X\(bounces)", at: CGPoint(x: pointer.x, y: pointer.y + size * 0.3))
    }
    // The laser pointer.
    /// A red dot follows the pointer for a while and it chases it all over.
    @objc func menuLaser() {
        startLaser()
        askedFor = occasion == .laser
    }
    func startLaser() {
        guard let canvas = beginOccasion(.laser) else { return }
        excursionWork?.cancel(); excursionWork = nil
        lastTouched = CACurrentMediaTime()
        let dot = CAShapeLayer()
        dot.path = CGPath(ellipseIn: CGRect(x: -4, y: -4, width: 8, height: 8), transform: nil)
        dot.fillColor = NotchMascotRPGShapes.rgb(0xFF1744)
        dot.shadowColor = NotchMascotRPGShapes.rgb(0xFF1744)
        dot.shadowOpacity = 1
        dot.shadowRadius = 7
        dot.shadowOffset = .zero
        canvas.addSublayer(dot)
        laserDot = dot
        react(.perk)
        sound(.zap, pan: pan(body.position.x))
        let started = CACurrentMediaTime()
        var lastThought = started
        var lastCatch = -CFTimeInterval.infinity
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(16))
        timer.setEventHandler { [weak self] in
            guard let self, self.occasion == .laser, self.isOut else { timer.cancel(); return }
            let now = CACurrentMediaTime()
            let pointer = NSEvent.mouseLocation
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dot.isHidden = self.playScreen?.frame.contains(pointer) != true
            dot.position = self.onOccasion(pointer)
            CATransaction.commit()
            if now - started >= NotchMascotLaser.length {
                self.stopLaser()
                return
            }
            if self.figureFrame.insetBy(dx: -8, dy: -8).contains(pointer), now - lastCatch > 1.4 {
                lastCatch = now
                self.react(.celebrate)
                sound(.pop, pan: self.pan(pointer.x))
                self.occasionMarker("GOT IT!")
            }
            guard now - lastThought >= NotchMascotLaser.think else { return }
            lastThought = now
            self.chaseLaser(to: pointer)
        }
        laserTimer = timer
        timer.resume()
    }
    private func chaseLaser(to pointer: CGPoint) {
        guard playScreen?.frame.contains(pointer) == true, press == nil else { return }
        face(toward: pointer.x)
        guard !body.airborne else { return }
        let dx = pointer.x - body.position.x
        let rise = pointer.y - body.position.y
        let eager: CGFloat = [.cat, .dog, .frog].contains(look.style) ? 1.25 : 1
        if abs(dx) < size * 1.4, rise > size * 0.7, rise < size * 7 {
            let dy = min(1600, sqrt(2 * NotchMascotRoam.gravity * max(40, rise + size * 0.3)) * eager)
            hop(dx: dx * 2.4, dy: dy)
        } else if abs(dx) > size * 0.4 {
            stroll(to: pointer.x, pace: 3.4 * eager)
        }
    }
    private func stopLaser() {
        guard occasion == .laser else { return }
        laserTimer?.cancel(); laserTimer = nil
        laserDot?.removeFromSuperlayer(); laserDot = nil
        if isWalking {
            setRun(nil)
            mode = .standing
        }
        react(.relax)
        occasionMarker("PHEW")
        finishOccasion(after: 1.5)
    }
    // Fishing at the Dock.
    func maybeFish() -> Bool {
        let now = CACurrentMediaTime()
        guard perch == nil, !isDozing,
              NotchMascotFishing.shouldStart(since: now - lastFishing, random: Double.random(in: 0..<1))
        else { return false }
        fish()
        return true
    }
    @objc func menuFishing() {
        excursionWork?.cancel(); excursionWork = nil
        fish()
        askedFor = occasion != nil
    }
    /// It sits by the Dock with a little rod and waits; when it bites, a click
    /// helps it pull, and what comes up is a surprise. Missed, it gets away.
    func fish() {
        guard let canvas = beginOccasion(.fishing) else { return }
        lastFishing = CACurrentMediaTime()
        let way = roomier
        let area = self.area(for: body.position)
        let bite = 1.4 + TimeInterval.random(in: NotchMascotFishing.wait)
        let pullAt = bite + NotchMascotFishing.window
        face(toward: body.position.x + way * 100)
        react(.relax)
        NotchMascotOccasionArt.rod(in: canvas, hand: onOccasion(hand(toward: way)), way: way,
                                   water: onOccasion(CGPoint(x: 0, y: area.minY + size * 0.05)).y, size: size,
                                   duration: pullAt + 0.8, biteAt: bite, pullAt: pullAt)
        sound(.whoosh, pan: pan(body.position.x + way * size), after: 0.3)
        sound(.pop, pan: pan(body.position.x + way * size * 1.6), after: 0.8)
        occasionStep(after: bite * 0.5) { [weak self] in self?.react(.hush) }
        occasionStep(after: bite) { [weak self] in
            guard let self else { return }
            self.occasion = .bite
            self.react(.surprised)
            self.occasionMarker("!")
            sound(.alert, pan: self.pan(self.body.position.x))
        }
        occasionStep(after: pullAt) { [weak self] in
            guard let self, self.occasion == .bite else { return }
            self.occasion = .fishing
            self.react(.confused)
            self.occasionMarker("...")
            sound(.sad, pan: self.pan(self.body.position.x))
            self.finishOccasion(after: 2)
        }
    }
    /// You helped it pull in time.
    private func pullCatch() {
        occasionWork.forEach { $0.cancel() }
        occasionWork.removeAll()
        occasionStage?.close()
        occasion = .fishing
        lastTouched = CACurrentMediaTime()
        guard let canvas = occasionCanvas() else { return }
        let way = roomier
        let haul = NotchMascotCatch.pull(random: Double.random(in: 0..<1))
        let from = CGPoint(x: body.position.x + way * size * 1.6, y: area(for: body.position).minY + size * 0.05)
        NotchMascotOccasionArt.caught(haul, in: canvas, from: onOccasion(from), head: onOccasion(head), size: max(24, size * 0.6))
        sound(.whoosh, pan: pan(from.x))
        hop(dx: 0, dy: 360)
        occasionStep(after: 0.7) { [weak self] in
            guard let self, let canvas = self.occasionCanvas() else { return }
            self.occasionMarker(haul.marker, at: CGPoint(x: self.head.x, y: self.head.y + self.size * 1.2))
            switch haul {
            case .goldfish:
                self.react(.celebrate)
                sound(.coin, pan: self.pan(self.body.position.x))
            case .boot:
                self.react(.sweat)
                sound(.splat, pan: self.pan(self.body.position.x))
            case .key:
                self.react(.perk)
                sound(.chime, pan: self.pan(self.body.position.x))
                NotchMascotPlayEffects.burst(.sparkles, in: canvas, at: self.onOccasion(self.head), size: self.size, energy: self.energy)
            case .pearl:
                self.react(.love)
                sound(.magic, pan: self.pan(self.body.position.x))
                NotchMascotPlayEffects.burst(.sparkles, in: canvas, at: self.onOccasion(self.head), size: self.size, energy: self.energy)
            }
        }
        if haul == .boot { occasionStep(after: 2.0) { [weak self] in self?.react(.confused) } }
        NotchMascotBondStore.shared.record(.moment)
        finishOccasion(after: 3.4)
    }
    // Rock, paper, scissors.
    @objc func menuRoshambo(_ item: NSMenuItem) {
        guard let raw = item.representedObject as? String, let yours = NotchMascotRoshambo(rawValue: raw) else { return }
        playRoshambo(yours)
        askedFor = occasion != nil
    }
    /// One, two, three: it shows its pick in a bubble, and claps and pays
    /// up when you win, or dances a cheeky victory when it does.
    func playRoshambo(_ yours: NotchMascotRoshambo) {
        guard let canvas = beginOccasion(.game) else { return }
        excursionWork?.cancel(); excursionWork = nil
        lastTouched = CACurrentMediaTime()
        let its = NotchMascotRoshambo.pick(random: Double.random(in: 0..<1))
        for (index, at) in [0.0, 0.6, 1.2].enumerated() {
            occasionStep(after: at) { [weak self] in
                guard let self else { return }
                self.occasionMarker("\(index + 1)")
                self.hop(dx: 0, dy: 280)
                sound(.bleep, pan: self.pan(self.body.position.x))
            }
        }
        occasionStep(after: 1.8) { [weak self] in
            guard let self else { return }
            NotchMascotOccasionArt.thought(in: canvas, over: self.onOccasion(self.head), size: max(40, self.size * 0.95),
                                           icon: .roshambo(its), duration: 3.4)
            sound(.pop, pan: self.pan(self.body.position.x))
        }
        occasionStep(after: 2.7) { [weak self] in
            guard let self else { return }
            switch yours.outcome(against: its) {
            case .youWin:
                self.react(.bounce)
                let prize = self.payRoshamboWin()
                NotchMascotPlayEffects.goldCoins(in: canvas, at: self.onOccasion(self.head), radius: max(3, self.size * 0.14))
                sound(.coin, pan: self.pan(self.body.position.x))
                self.occasionMarker(prize > 0 ? "+\(prize)" : "YOU WIN")
                self.occasionStep(after: 0.9) { [weak self] in self?.react(.celebrate) }
            case .itWins:
                self.react(.celebrate)
                self.occasionMarker("I WIN!")
                self.host?.mascot.spin(turns: 1, duration: 0.6)
                self.occasionStep(after: 0.7) { [weak self] in self?.hop(dx: 0, dy: 460) }
                self.occasionStep(after: 1.3) { [weak self] in
                    guard let self else { return }
                    self.hop(dx: 0, dy: 460)
                    NotchMascotPlayEffects.burst(.hearts, in: canvas, at: self.onOccasion(self.head), size: self.size,
                                                 energy: self.energy)
                }
            case .tie:
                self.react(.confused)
                self.occasionMarker("TIE!")
            }
        }
        finishOccasion(after: 5)
    }
    /// Pays a win in gold while today's paid wins last; the gold it paid.
    private func payRoshamboWin() -> Int {
        let defaults = UserDefaults.standard
        let today = NotchMascotSpecialDays.key(for: Date())
        let saved = (defaults.string(forKey: DefaultsKey.notchMascotRoshamboWins) ?? "").split(separator: ":")
        let wins = saved.count == 2 && String(saved[0]) == today ? Int(saved[1]) ?? 0 : 0
        let prize = NotchMascotRoshambo.payout(winsToday: wins)
        defaults.set("\(today):\(wins + 1)", forKey: DefaultsKey.notchMascotRoshamboWins)
        if prize > 0 { NotchMascotRPG.collect(gold: prize) }
        return prize
    }
    // Hide and seek.
    func maybeHideAndSeek() -> Bool {
        guard !isDozing, CACurrentMediaTime() - lastTouched >= NotchMascotHideAndSeek.boredAfter else { return false }
        hideAndSeek()
        return true
    }
    @objc func menuHideAndSeek() {
        excursionWork?.cancel(); excursionWork = nil
        hideAndSeek()
        askedFor = occasion != nil
    }
    /// Bored, it calls out and hides behind the window it stands on or the
    /// bottom of the screen, only the top of its head showing. Found with a
    /// click, it cheers; not found in a while, it comes out on its own.
    func hideAndSeek() {
        guard beginOccasion(.seeking) != nil else { return }
        lastTouched = CACurrentMediaTime()
        react(.wave)
        occasionMarker("FIND ME!")
        sound(.chime, pan: pan(body.position.x))
        var walk: TimeInterval = 0
        if perch == nil {
            let floor = self.floor
            let x = CGFloat.random(in: floor)
            let far = abs(x - body.position.x) < size * 4
                ? onFloor(body.position.x + roomier * min(floor.upperBound - floor.lowerBound, size * 8) * 0.6) : x
            walk = walkTime(to: far, from: body.position.x, pace: 2.4)
            occasionStep(after: 1.2) { [weak self] in self?.stroll(to: far, pace: 2.4) }
        }
        occasionStep(after: 1.4 + walk) { [weak self] in
            guard let self else { return }
            self.setRun(nil)
            if self.isWalking { self.mode = .standing }
            self.sink(to: self.size * NotchMascotHideAndSeek.depth, over: 0.4) {}
        }
        occasionStep(after: 1.4 + walk + NotchMascotHideAndSeek.gives) { [weak self] in
            guard let self, self.occasion == .seeking else { return }
            self.sink(to: 0, over: 0.25) { [weak self] in
                guard let self else { return }
                self.react(.wave)
                self.occasionMarker("HERE!")
            }
            self.lastTouched = CACurrentMediaTime()
            self.finishOccasion(after: 2)
        }
    }
    private func found() {
        occasionWork.forEach { $0.cancel() }
        occasionWork.removeAll()
        lastTouched = CACurrentMediaTime()
        sink(to: 0, over: 0.2) { [weak self] in
            guard let self, let canvas = self.occasionCanvas() else { return }
            self.react(.celebrate)
            self.hop(dx: 0, dy: 520)
            NotchMascotPlayEffects.burst(.confetti, in: canvas, at: self.onOccasion(self.head), size: self.size * 1.2,
                                         energy: self.energy)
            sound(.magic, pan: self.pan(self.body.position.x))
            self.occasionMarker("YOU FOUND ME!")
        }
        occasion = .game
        NotchMascotBondStore.shared.record(.moment)
        finishOccasion(after: 3)
    }
    // Yard games, played by `NotchMascotYardPlay`.
    /// Takes `play` up as what it is busy with: it stops a walk and its
    /// plans, wakes, comes down off any window onto the floor, stays out
    /// and moves for the game even with Reduce Motion. False when it cannot now.
    func beginYard(_ play: NotchMascotYardPlay) -> Bool {
        guard beginOccasion(.yard) != nil else { return false }
        excursionWork?.cancel(); excursionWork = nil
        lastTouched = CACurrentMediaTime()
        askedFor = true
        yardPlay = play
        host?.mascot.wake(animated: true)
        if play.ownsClicks { panel?.ignoresMouseEvents = true }
        if perch != nil {
            perch = nil
            body.airborne = true
            mode = .flying
            resumeTicking()
        }
        return true
    }
    /// The game is over: it goes on with its own life `delay` seconds from now.
    func endYard(after delay: TimeInterval) {
        guard occasion == .yard else { return }
        finishOccasion(after: delay)
    }
    /// Its feet on screen wherever it is, and the part of its body that shows.
    var yardFeet: CGPoint { body.position }
    var yardFigure: CGRect { shownFigureFrame }
    /// It stops a walk where it is.
    func yardStand() {
        guard isWalking else { return }
        setRun(nil)
        mode = .standing
    }
    /// Puts on `face` for the game, or its own face again with nil.
    func yardFace(_ face: NotchMascotMood?) {
        host?.mascot.setMood(face ?? mood, animated: !reduceMotion)
    }
    func yardSpin(turns: CGFloat, duration: TimeInterval) { host?.mascot.spin(turns: turns, duration: duration) }
    /// Over to `x` along the floor at once, as from one hole to the next.
    func yardMove(to x: CGFloat) {
        yardStand()
        body.position.x = onFloor(x)
        place()
    }
    /// Down into the floor `depth` below its feet, or back up with 0, over `duration`.
    func yardBurrow(to depth: CGFloat, over duration: TimeInterval, then done: @escaping () -> Void) {
        sink(to: depth, over: duration, then: done)
    }
    // What the Mac and the calendar bring.
    /// Shows `occasion` where it stands. True when it did.
    @discardableResult
    func show(_ occasion: NotchMascotOccasion) -> Bool {
        guard isOut, !isHoming, press == nil, !inEncounter, !inPlay else { return false }
        // Coming back answers the moment before; anything else waits its turn.
        if let current = self.occasion {
            guard case .show = current, occasion == .online || occasion == .charged else { return false }
        }
        guard let canvas = beginOccasion(.show(occasion)) else { return false }
        let side = roomier
        let feet = body.position
        let area = self.area(for: feet)
        let length: TimeInterval
        // Back online or on power, it puts away what it waited with.
        if occasion == .online || occasion == .charged { endDressUp() }
        wear(occasion.costume, for: 12)
        switch occasion {
        case .boost:
            length = 6.5
            react(.ready)
            NotchMascotOccasionArt.turboFan(in: canvas, at: onOccasion(CGPoint(x: feet.x - side * size * 0.75, y: feet.y + size * 0.6)),
                                            size: size * 0.6, duration: length)
            sound(.whoosh, pan: pan(feet.x))
            for at in stride(from: 0.3, to: 5.5, by: 0.6) {
                occasionStep(after: at) { [weak self] in
                    guard let self else { return }
                    NotchMascotPlayEffects.sparks(in: canvas, at: self.onOccasion(self.body.position), reach: self.size * 0.7,
                                                  energy: NotchMascotPlay.Energy(red: 1, green: 0.85, blue: 0.2), count: 6)
                }
            }
            occasionStep(after: 1.2) { [weak self] in
                guard let self else { return }
                self.react(.flash)
                NotchMascotPlayEffects.lightning(in: canvas, around: self.onOccasion(self.figureCenter), radius: self.size * 0.8,
                                                 energy: NotchMascotPlay.Energy(red: 1, green: 0.9, blue: 0.3))
                sound(.zap, pan: self.pan(self.body.position.x))
            }
            occasionStep(after: 2.0) { [weak self] in self?.sway(amplitude: 0.06, speed: 70, duration: 2.5) }
        case .cold:
            length = 7
            react(.sweat)
            occasionStep(after: 0.4) { [weak self] in self?.sway(amplitude: 0.07, speed: 60, duration: 3.5) }
            for at in [1.0, 2.6, 4.2] {
                occasionStep(after: at) { [weak self] in
                    guard let self else { return }
                    NotchMascotPlayEffects.magicSmoke(in: canvas, at: self.onOccasion(self.hand(toward: side)), radius: self.size * 0.25,
                                                      energy: NotchMascotPlay.Energy(red: 0.92, green: 0.97, blue: 1), count: 3)
                }
            }
            occasionStep(after: 5.0) { [weak self] in self?.react(.relax) }
        case .hot:
            length = 8.5
            NotchMascotOccasionArt.beach(in: canvas, left: onOccasion(CGPoint(x: feet.x - size, y: 0)).x,
                                         floor: onOccasion(CGPoint(x: 0, y: feet.y)).y, width: size * 2,
                                         sunAt: onOccasion(CGPoint(x: feet.x + side * size * 2.2, y: min(area.maxY - 40, feet.y + size * 3))),
                                         duration: length)
            react(.sweat)
            occasionStep(after: 1.0) { [weak self] in
                self?.tilt(-side * 1.45, for: 5.5)
                self?.react(.relax)
            }
            for at in [2.0, 3.5, 5.0] {
                occasionStep(after: at) { [weak self] in
                    guard let self else { return }
                    NotchMascotPlayEffects.float("~", in: canvas, at: self.onOccasion(self.head), size: max(9, self.size * 0.2),
                                                 color: NotchMascotRPGShapes.rgb(0x64B5F6), count: 1)
                }
            }
            occasionStep(after: 7.0) { [weak self] in self?.react(.sweat) }
        case .lowBattery:
            length = 9
            perform(.doze(length), toward: side)
            occasionStep(after: 0.3) { [weak self] in
                guard let self else { return }
                self.stroll(to: feet.x + side * self.size * 1.2, pace: 0.4)
            }
            occasionStep(after: 3.6) { [weak self] in
                guard let self else { return }
                NotchMascotOccasionArt.plugSign(in: canvas, at: self.onOccasion(self.hand(toward: side)), size: self.size * 0.9,
                                                duration: length - 3.6)
                self.react(.yawn)
            }
        case .charged:
            length = 4
            react(.flash)
            NotchMascotPlayEffects.lightning(in: canvas, around: onOccasion(figureCenter), radius: size * 0.9,
                                             energy: NotchMascotPlay.Energy(red: 0.5, green: 1, blue: 0.5))
            sound(.zap, pan: pan(feet.x))
            occasionStep(after: 0.5) { [weak self] in
                guard let self else { return }
                self.react(.celebrate)
                self.hop(dx: 0, dy: 820)
                NotchMascotPlayEffects.burst(.sparkles, in: canvas, at: self.onOccasion(self.head), size: self.size, energy: self.energy)
                sound(.chime, pan: self.pan(self.body.position.x))
            }
        case .offline:
            length = 20
            react(.confused)
            occasionStep(after: 1.2) { [weak self] in self?.react(.relax) }
            for at in stride(from: 2.0, to: length - 1, by: 2.4) {
                occasionStep(after: at) { [weak self] in
                    guard let self else { return }
                    sound(.bleep, pan: self.pan(self.body.position.x))
                    NotchMascotPlayEffects.float("♪", in: canvas, at: self.onOccasion(self.head), size: max(9, self.size * 0.2),
                                                 color: NotchMascotRPGShapes.rgb(0x8BC34A), count: 1)
                }
            }
            wear(occasion.costume, for: length)
        case .online:
            length = 3
            react(.perk)
            occasionStep(after: 0.4) { [weak self] in
                self?.react(.celebrate)
                self?.hop(dx: 0, dy: 620)
            }
        case .birthday:
            length = 10
            NotchMascotOccasionArt.garland(in: canvas, area: onOccasionRect(area), duration: length)
            NotchMascotOccasionArt.cake(in: canvas, x: onOccasion(CGPoint(x: onFloor(feet.x + side * size * 1.3), y: 0)).x,
                                        floor: onOccasion(CGPoint(x: 0, y: feet.y)).y, size: size * 0.7, duration: length)
            celebrate(on: canvas, for: length, fanfare: true)
            // It knows how many you turn when it knows the year you were born.
            if let age = NotchMascotSpecialDays.ageMarker(on: Date()) {
                occasionStep(after: 3) { [weak self] in self?.occasionMarker(age) }
            }
        case .halloween:
            length = 9
            NotchMascotOccasionArt.bats(in: canvas, area: onOccasionRect(area), count: 6, duration: 7)
            NotchMascotOccasionArt.pumpkin(in: canvas, x: onOccasion(CGPoint(x: onFloor(feet.x + side * size * 1.3), y: 0)).x,
                                           floor: onOccasion(CGPoint(x: 0, y: feet.y)).y, size: size * 0.7, duration: length)
            sound(.hoot, pan: pan(feet.x), after: 0.6)
            react(.peek)
            occasionStep(after: 1.6) { [weak self] in self?.react(.surprised) }
            occasionStep(after: 3.0) { [weak self] in
                guard let self else { return }
                NotchMascotPlayEffects.fly(.cookie, in: canvas, from: self.onOccasion(CGPoint(x: self.head.x + side * self.size * 1.5,
                                                                                              y: self.head.y + self.size)),
                                           to: self.onOccasion(self.head), duration: 0.7, side: max(14, self.size * 0.34),
                                           while: self.outingLasts)
            }
            occasionStep(after: 3.8) { [weak self] in self?.react(.celebrate) }
        case .christmas:
            length = 12
            NotchMascotOccasionArt.snow(in: canvas, area: onOccasionRect(area), count: 60, duration: length - 2)
            sound(.chime, pan: pan(feet.x), after: 0.4)
            react(.wave)
            occasionStep(after: 2.0) { [weak self] in self?.react(.love) }
            occasionStep(after: 4.0) { [weak self] in
                guard let self else { return }
                NotchMascotPlayEffects.burst(.sparkles, in: canvas, at: self.onOccasion(self.head), size: self.size, energy: self.energy)
                self.react(.celebrate)
            }
        case .newYear:
            length = 9
            NotchMascotOccasionArt.fireworks(in: canvas, area: onOccasionRect(area), duration: 8)
            for at in stride(from: 0.4, to: 7.5, by: 0.9) {
                sound(.boom, pan: Float.random(in: -0.8...0.8), after: at)
            }
            celebrate(on: canvas, for: length, fanfare: false)
        case .aprilFools:
            length = 8
            upsideDown = true
            host?.mascot.setUpsideDown(true)
            react(.confused)
            occasionStep(after: 1.0) { [weak self] in
                guard let self else { return }
                self.occasionMarker(NotchMascotSpecialDays.foolsCall(for: self.look.style))
                sound(.squeak, pan: self.pan(self.body.position.x))
            }
            occasionStep(after: 2.0) { [weak self] in
                guard let self else { return }
                self.stroll(to: feet.x + side * self.size * 2, pace: 0.8)
            }
            occasionStep(after: 6.0) { [weak self] in
                guard let self else { return }
                self.upsideDown = false
                self.host?.mascot.setUpsideDown(false)
                self.react(.lookAround)
            }
        }
        if occasion != .aprilFools {
            occasionStep(after: 0.3) { [weak self] in self?.occasionMarker(occasion.marker) }
        }
        finishOccasion(after: length)
        return true
    }
    private func onOccasionRect(_ rect: CGRect) -> CGRect {
        let origin = onOccasion(rect.origin)
        return CGRect(origin: origin, size: rect.size)
    }
    /// A party where it stands: confetti, hearts and a little fanfare.
    private func celebrate(on canvas: CALayer, for length: TimeInterval, fanfare: Bool) {
        react(.celebrate)
        if fanfare {
            for (index, at) in [0.3, 0.6, 0.9, 1.4].enumerated() {
                sound(index == 3 ? .magic : .chime, pan: pan(body.position.x), after: at)
            }
        }
        for at in stride(from: 0.6, to: length - 2, by: 2.2) {
            occasionStep(after: at) { [weak self] in
                guard let self else { return }
                NotchMascotPlayEffects.burst(.confetti, in: canvas, at: self.onOccasion(self.head), size: self.size * 1.2,
                                             energy: self.energy)
                self.hop(dx: 0, dy: 520)
            }
        }
        occasionStep(after: length - 1.5) { [weak self] in self?.react(.love) }
    }
    // Dancing alone.
    func maybeDanceSolo() -> Bool {
        let moves = NotchMascotSoloDance.moves(for: look.style)
        let now = CACurrentMediaTime()
        guard !moves.isEmpty, !isDozing,
              NotchMascotSoloDance.shouldStart(since: now - lastSolo, random: Double.random(in: 0..<1))
        else { return false }
        lastSolo = now
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0) ?? .null)
        if idle >= NotchMascotSoloDance.restAfterIdle, NotchMascotSoloDance.restsWithIce(look.style), Bool.random() {
            restWithIce()
        } else if let move = moves.randomElement() {
            dance(move)
        }
        return true
    }
    /// After a long rehearsal it sits with an ice pack, sighing; getting up,
    /// its knees crack.
    private func restWithIce() {
        guard beginOccasion(.dance) != nil else { return }
        wear(.icePack, for: 14)
        react(.relax)
        occasionMarker("AHH...")
        occasionStep(after: 6) { [weak self] in self?.react(.hush) }
        occasionStep(after: 14) { [weak self] in
            guard let self else { return }
            self.occasionMarker("CRACK!")
            sound(.crunch, pan: self.pan(self.body.position.x))
            self.react(.sweat)
        }
        finishOccasion(after: 16)
    }
    /// One of its own moves: rosin first before a great jump; turns on a
    /// window's glass without it slip.
    func dance(_ move: NotchMascotSoloDance) {
        guard let canvas = beginOccasion(.dance) else { return }
        let way = roomier
        let rosined = CACurrentMediaTime() < rosinUntil
        if move.turns, perch != nil, !rosined {
            slip()
            return
        }
        let start = move.leaps && !rosined && perch == nil ? rosin(on: canvas, toward: way) : 0
        occasionStep(after: start) { [weak self] in
            guard let self else { return }
            self.occasionMarker(move.marker)
            sound(Self.cue(for: move), pan: self.pan(self.body.position.x))
            self.host?.mascot.dance(move)
            self.perform(move, toward: way, on: canvas)
        }
        finishOccasion(after: start + move.length)
    }
    /// The sound a move opens with: a chime on stage, a spell for the fox,
    /// a honk for the penguin, a bleep for the hologram and a zap for the android.
    static func cue(for move: NotchMascotSoloDance) -> NotchMascotSoundEffect {
        switch move {
        case .foxfire, .leafTrick: return .magic
        case .pounce: return .whoosh
        case .bellySlide, .flightAttempt, .pebbleGift: return .honk
        case .phaseShift, .glitch, .greeting: return .bleep
        case .scan, .boost, .recharge: return .zap
        case .coffeeSip: return .slurp
        case .eureka: return .chime
        case .imLate, .bunnyHops: return .boing
        default: return .chime
        }
    }
    /// Steps into the rosin box beside it and grinds its feet in the
    /// crystals; the seconds that takes.
    private func rosin(on canvas: CALayer, toward way: CGFloat) -> TimeInterval {
        let boxX = onFloor(body.position.x + way * size * 1.4)
        let walk = walkTime(to: boxX, from: body.position.x, pace: 1.4)
        NotchMascotOccasionArt.rosinBox(in: canvas, x: onOccasion(CGPoint(x: boxX, y: 0)).x,
                                        floor: onOccasion(CGPoint(x: 0, y: body.position.y)).y, size: size * 0.9,
                                        duration: walk + 3.4)
        stroll(to: boxX, pace: 1.4)
        for (index, at) in [walk + 0.3, walk + 0.8, walk + 1.3].enumerated() {
            occasionStep(after: at) { [weak self] in
                guard let self else { return }
                sound(.crunch, pan: self.pan(boxX))
                NotchMascotPlayEffects.magicSmoke(in: canvas, at: self.onOccasion(self.body.position), radius: self.size * 0.3,
                                                  energy: NotchMascotPlay.Energy(red: 1, green: 0.97, blue: 0.88), count: 3)
                self.sway(amplitude: 0.08, speed: 40, duration: 0.4)
                if index == 0 { self.occasionMarker("CRUNCH") }
            }
        }
        rosinUntil = CACurrentMediaTime() + walk + 1.8 + NotchMascotSoloDance.rosinLasts
        return walk + 2.0
    }
    /// Turns on slippery glass without rosin: it loses its axis and sits down hard.
    private func slip() {
        host?.mascot.spin(turns: 0.5, duration: 0.4)
        occasionStep(after: 0.4) { [weak self] in
            guard let self else { return }
            self.tilt(-1.1, for: 1.4)
            self.react(.sweat)
            self.occasionMarker("OOPS!")
            sound(.splat, pan: self.pan(self.body.position.x))
        }
        occasionStep(after: 2.0) { [weak self] in self?.react(.confused) }
        finishOccasion(after: 3)
    }
    func perform(_ move: NotchMascotSoloDance, toward way: CGFloat, on canvas: CALayer) {
        let mascot = host?.mascot
        switch move {
        case .bourree:
            let length = stroll(to: body.position.x + way * size * 2.5, pace: 2.8)
            sway(amplitude: 0.05, speed: 70, duration: max(1, length))
        case .portDeBras:
            sway(amplitude: 0.2, speed: 3.2, duration: 3.5)
            react(.love)
            NotchMascotPlayEffects.float("~", in: canvas, at: onOccasion(head), size: max(9, size * 0.22),
                                         color: NotchMascotRPGShapes.rgb(0xFFFFFF), count: 3)
        case .dyingSwan:
            tilt(-0.55, for: 2.6)
            occasionStep(after: 0.3) { [weak self] in self?.react(.hush) }
            occasionStep(after: 2.0) { [weak self] in
                guard let self else { return }
                NotchMascotPlayEffects.burst(.sparkles, in: canvas, at: self.onOccasion(self.head), size: self.size, energy: self.energy)
            }
            occasionStep(after: 2.9) { [weak self] in self?.react(.love) }
        case .arabesque:
            react(.ready)
            tilt(way * 0.45, for: 2.2)
            occasionStep(after: 2.2) { [weak self] in
                guard let self else { return }
                NotchMascotPlayEffects.burst(.sparkles, in: canvas, at: self.onOccasion(self.head), size: self.size, energy: self.energy)
            }
        case .fouettes:
            mascot?.spin(turns: 8, duration: 4)
            for at in [0.5, 1.5, 2.5, 3.5] { sound(.whoosh, pan: pan(body.position.x), after: at) }
            occasionStep(after: 4.0) { [weak self] in
                guard let self else { return }
                NotchMascotPlayEffects.burst(.confetti, in: canvas, at: self.onOccasion(self.head), size: self.size * 1.3,
                                             energy: NotchMascotPlay.Energy(red: 1, green: 0.84, blue: 0.3))
                self.react(.celebrate)
                sound(.magic, pan: self.pan(self.body.position.x))
            }
        case .grandJete:
            hop(dx: way * 460, dy: 860)
            tilt(-way * 0.3, for: 0.7)
            occasionStep(after: 1.2) { [weak self] in self?.react(.celebrate) }
        case .reverence:
            tilt(way * 0.45, for: 1.6)
            react(.love)
            NotchMascotPlayEffects.burst(.hearts, in: canvas, at: onOccasion(head), size: size, energy: energy)
        case .pirouettes:
            mascot?.spin(turns: 6, duration: 4.5)
            for at in [0.6, 1.8, 3.0, 4.0] { sound(.whoosh, pan: pan(body.position.x), after: at) }
            occasionStep(after: 4.6) { [weak self] in
                self?.tilt(way * 0.35, for: 1.3)
                self?.react(.love)
            }
        case .sautDeBasque:
            hop(dx: way * 380, dy: 820)
            mascot?.spin(turns: 2, duration: 0.75)
        case .doubleTour:
            hop(dx: 0, dy: 950)
            mascot?.spin(turns: 2, duration: 0.75)
            occasionStep(after: 1.1) { [weak self] in self?.react(.ready) }
        case .cabriole:
            hop(dx: way * 320, dy: 800)
            sound(.clash, pan: pan(body.position.x), after: 0.3)
        case .floorwork:
            tilt(way * 1.5, for: 2.4)
            occasionStep(after: 0.3) { [weak self] in
                guard let self else { return }
                self.stroll(to: self.body.position.x + way * self.size * 1.5, pace: 1.2)
            }
            occasionStep(after: 1.0) { mascot?.spin(turns: way > 0 ? -1 : 1, duration: 1.2) }
            occasionStep(after: 2.6) { [weak self] in self?.react(.relax) }
        case .contractRelease:
            tilt(0.3, for: 0.7)
            sound(.whoosh, pan: pan(body.position.x))
            occasionStep(after: 0.8) { [weak self] in
                guard let self else { return }
                NotchMascotPlayEffects.burst(.magic, in: canvas, at: self.onOccasion(self.head), size: self.size, energy: self.energy)
                self.react(.celebrate)
                self.hop(dx: 0, dy: 420)
            }
        case .fallRecovery:
            tilt(way * 0.75, for: 1.0)
            occasionStep(after: 1.0) { [weak self] in
                self?.hop(dx: -way * 120, dy: 420)
                self?.react(.bounce)
            }
        case .handstand:
            hop(dx: 0, dy: 300)
            occasionStep(after: 0.3) { [weak self] in
                self?.upsideDown = true
                mascot?.setUpsideDown(true)
            }
            occasionStep(after: 2.6) { [weak self] in
                self?.upsideDown = false
                mascot?.setUpsideDown(false)
                self?.react(.celebrate)
            }
        case .foxfire:
            // Its tails fan, two blue wisps light beside it and circle up.
            react(.ready)
            for (index, at) in [0.3, 1.4, 2.5].enumerated() {
                occasionStep(after: at) { [weak self] in
                    guard let self else { return }
                    self.host?.mascot.foxfire(for: 1.2)
                    NotchMascotPlayEffects.magicSmoke(in: canvas, at: self.onOccasion(self.head), radius: self.size * 0.35,
                                                      energy: self.energy, count: 4)
                    sound(.fire, pan: self.pan(self.body.position.x))
                    if index == 2 { self.react(.celebrate) }
                }
            }
            sway(amplitude: 0.06, speed: 4, duration: 3.6)
        case .pounce:
            // A fox hunting under snow: it listens, crouches, leaps high
            // and dives nose first.
            react(.peek)
            occasionStep(after: 0.7) { [weak self] in
                guard let self else { return }
                self.tilt(-way * 0.2, for: 0.4)
                self.hop(dx: way * 220, dy: 900)
            }
            occasionStep(after: 1.2) { [weak self] in self?.tilt(way * 1.2, for: 0.6) }
            occasionStep(after: 1.9) { [weak self] in
                guard let self else { return }
                NotchMascotPlayEffects.magicSmoke(in: canvas, at: self.onOccasion(self.body.position), radius: self.size * 0.4,
                                                  energy: NotchMascotPlay.Energy(red: 1, green: 1, blue: 1), count: 6)
                sound(.thud, pan: self.pan(self.body.position.x))
                self.react(.celebrate)
            }
        case .leafTrick:
            // A leaf on its head, a puff of smoke, a spin: and it is itself again.
            react(.perk)
            occasionStep(after: 0.8) { [weak self] in
                guard let self else { return }
                NotchMascotPlayEffects.float("~", in: canvas, at: self.onOccasion(self.head), size: max(9, self.size * 0.24),
                                             color: NotchMascotRPGShapes.rgb(0x6BCB5A), count: 1)
            }
            occasionStep(after: 1.4) { [weak self] in
                guard let self else { return }
                NotchMascotPlayEffects.burst(.smoke, in: canvas, at: self.onOccasion(self.head), size: self.size * 1.3,
                                             energy: self.energy)
                sound(.poof, pan: self.pan(self.body.position.x))
                mascot?.spin(turns: 1, duration: 0.6)
            }
            occasionStep(after: 2.3) { [weak self] in self?.react(.surprised) }
            occasionStep(after: 3.0) { [weak self] in self?.react(.love) }
        case .bellySlide:
            // Flops onto its belly and toboggans along, flippers out.
            react(.ready)
            occasionStep(after: 0.4) { [weak self] in
                guard let self else { return }
                self.tilt(way * 1.35, for: 2.6)
                self.stroll(to: self.body.position.x + way * self.size * 3.2, pace: 3.2)
                sound(.whoosh, pan: self.pan(self.body.position.x))
            }
            occasionStep(after: 1.6) { [weak self] in
                guard let self else { return }
                NotchMascotPlayEffects.burst(.sparkles, in: canvas, at: self.onOccasion(self.body.position), size: self.size,
                                             energy: self.energy)
            }
            occasionStep(after: 3.2) { [weak self] in self?.react(.celebrate) }
        case .flightAttempt:
            // Three hops, flapping as hard as it can; it looks at the sky and sighs.
            for (index, at) in [0.2, 1.0, 1.8].enumerated() {
                occasionStep(after: at) { [weak self] in
                    guard let self else { return }
                    self.react(.bounce)
                    self.hop(dx: 0, dy: 380 + CGFloat(index) * 120)
                }
            }
            occasionStep(after: 2.8) { [weak self] in
                guard let self else { return }
                self.react(.sweat)
                self.occasionMarker("...")
            }
            occasionStep(after: 3.6) { [weak self] in self?.react(.confused) }
        case .pebbleGift:
            // Penguins court with the best pebble they can find.
            react(.peek)
            occasionStep(after: 0.8) { [weak self] in
                guard let self else { return }
                NotchMascotPlayEffects.float("o", in: canvas, at: self.onOccasion(self.head), size: max(9, self.size * 0.24),
                                             color: NotchMascotRPGShapes.rgb(0x9AA0A6), count: 1)
                sound(.pop, pan: self.pan(self.body.position.x))
            }
            occasionStep(after: 1.6) { [weak self] in
                guard let self else { return }
                self.tilt(way * 0.4, for: 1.0)
                self.react(.love)
                NotchMascotPlayEffects.burst(.hearts, in: canvas, at: self.onOccasion(self.head), size: self.size,
                                             energy: self.energy)
            }
        case .phaseShift:
            // The projection cuts out, and while it is dark she runs on; she
            // lights up again further along.
            mascot?.phase(for: 1.6)
            NotchMascotPlayEffects.burst(.sparkles, in: canvas, at: onOccasion(head), size: size, energy: energy)
            occasionStep(after: 0.4) { [weak self] in
                guard let self else { return }
                self.stroll(to: self.body.position.x + way * self.size * 3, pace: 4)
            }
            occasionStep(after: 1.6) { [weak self] in
                guard let self else { return }
                NotchMascotPlayEffects.burst(.sparkles, in: canvas, at: self.onOccasion(self.head), size: self.size,
                                             energy: self.energy)
                self.react(.perk)
            }
        case .glitch:
            // A bad signal: she shakes, breaks up and comes back clear.
            mascot?.phase(for: 0.9)
            sway(amplitude: 0.12, speed: 60, duration: 0.9)
            occasionStep(after: 0.5) { [weak self] in
                guard let self else { return }
                NotchMascotPlayEffects.burst(.magic, in: canvas, at: self.onOccasion(self.head), size: self.size,
                                             energy: self.energy)
                sound(.zap, pan: self.pan(self.body.position.x))
            }
            occasionStep(after: 1.3) { [weak self] in self?.react(.confused) }
            occasionStep(after: 2.1) { [weak self] in self?.react(.love) }
        case .greeting:
            // A message for you: she waves, then sends a heart.
            react(.wave)
            occasionStep(after: 1.4) { [weak self] in
                guard let self else { return }
                NotchMascotPlayEffects.burst(.hearts, in: canvas, at: self.onOccasion(self.head), size: self.size,
                                             energy: self.energy)
                self.react(.love)
            }
        case .scan:
            // It looks over the windows one way and the other, and finds
            // everything in order.
            react(.peek)
            tilt(way * 0.25, for: 1.2)
            occasionStep(after: 1.4) { [weak self] in
                guard let self else { return }
                self.tilt(-way * 0.25, for: 1.2)
                sound(.bleep, pan: self.pan(self.body.position.x))
            }
            occasionStep(after: 2.8) { [weak self] in
                guard let self else { return }
                sound(.bleep, pan: self.pan(self.body.position.x))
                self.occasionMarker("ALL OK")
                self.react(.ready)
            }
        case .boost:
            // Its jet flares, it shoots up and comes down soft.
            react(.ready)
            occasionStep(after: 0.4) { [weak self] in
                guard let self else { return }
                NotchMascotPlayEffects.magicSmoke(in: canvas, at: self.onOccasion(self.body.position), radius: self.size * 0.4,
                                                  energy: self.energy, count: 6)
                sound(.whoosh, pan: self.pan(self.body.position.x))
                self.hop(dx: way * 160, dy: 1000)
            }
            occasionStep(after: 2.2) { [weak self] in self?.react(.celebrate) }
        case .recharge:
            // It powers down a moment while its gauge fills, cell by cell.
            react(.relax)
            mascot?.charge(for: 3.4)
            for (index, at) in [0.9, 1.75, 2.6, 3.4].enumerated() {
                occasionStep(after: at) { [weak self] in
                    guard let self else { return }
                    sound(.bleep, pan: self.pan(self.body.position.x))
                    if index == 3 {
                        self.occasionMarker("FULL!")
                        NotchMascotPlayEffects.burst(.sparkles, in: canvas, at: self.onOccasion(self.head), size: self.size,
                                                     energy: self.energy)
                        self.react(.perk)
                    }
                }
            }
        case .coffeeSip:
            // A long sip from the mug he never puts down, and a happy sigh.
            react(.sip)
            occasionStep(after: 1.2) { [weak self] in
                guard let self else { return }
                NotchMascotPlayEffects.float("~", in: canvas, at: self.onOccasion(self.head), size: max(9, self.size * 0.22),
                                             color: NotchMascotRPGShapes.rgb(0xFFFFFF), count: 3)
            }
            occasionStep(after: 2.4) { [weak self] in self?.react(.relax) }
        case .eureka:
            // He stops, thinks, and has it: up he jumps.
            react(.lookAround)
            occasionStep(after: 1.0) { [weak self] in
                guard let self else { return }
                NotchMascotPlayEffects.burst(.sparkles, in: canvas, at: self.onOccasion(self.head), size: self.size,
                                             energy: self.energy)
                self.react(.perk)
                self.hop(dx: 0, dy: 560)
            }
            occasionStep(after: 2.2) { [weak self] in self?.react(.celebrate) }
        case .imLate:
            // It is late, it is late: off it dashes, and back again.
            react(.surprised)
            occasionStep(after: 0.5) { [weak self] in
                guard let self else { return }
                self.react(.sweat)
                self.stroll(to: self.body.position.x + way * self.size * 3, pace: 3.6)
            }
            occasionStep(after: 2.2) { [weak self] in
                guard let self else { return }
                self.stroll(to: self.body.position.x - way * self.size * 3, pace: 3.6)
            }
            occasionStep(after: 3.6) { [weak self] in self?.react(.confused) }
        case .bunnyHops:
            // Three hops, each a little higher.
            for (index, at) in [0.2, 1.0, 1.8].enumerated() {
                occasionStep(after: at) { [weak self] in
                    guard let self else { return }
                    self.react(.bounce)
                    self.hop(dx: way * 90, dy: 420 + CGFloat(index) * 140)
                }
            }
            occasionStep(after: 2.9) { [weak self] in self?.react(.love) }
        }
    }
    /// With fresh rosin, its steps leave little white prints that fade.
    func leaveFootprint() {
        guard CACurrentMediaTime() < rosinUntil, perch == nil else { lastPrintX = nil; return }
        let x = body.position.x
        guard abs(x - (lastPrintX ?? -.infinity)) >= size * 0.3, let canvas = occasionCanvas() else { return }
        lastPrintX = x
        NotchMascotOccasionArt.footprint(in: canvas, at: onOccasion(CGPoint(x: x, y: body.position.y + 1)), size: size,
                                         duration: 3)
    }
}
