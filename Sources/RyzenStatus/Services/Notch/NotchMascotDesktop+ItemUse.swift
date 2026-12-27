// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import QuartzCore

/// Using what it wears.
extension NotchMascotDesktop {
    /// Standing about, now and then it does its own thing with what it
    /// wears. True when it started.
    func maybeUseItem() -> Bool {
        guard look.style.takesAccessory, !isDozing,
              NotchMascotItemUse.shouldStart(since: CACurrentMediaTime() - lastItemUse,
                                             interval: NotchMascotItemUse.desktopInterval,
                                             chance: NotchMascotItemUse.desktopChance,
                                             random: Double.random(in: 0..<1)),
              let use = NotchMascotItemUse.of(look.accessory, style: look.style)
        else { return false }
        useItem(use)
        return true
    }
    /// Plays `use` step by step, toward the wider side of where it stands,
    /// and goes on with its life once it is done.
    func useItem(_ planned: NotchMascotItemUse) {
        guard isOut, !isHoming, !inPlay else { return }
        let use = planned.settled()
        cancelItemUse()
        planWork?.cancel(); planWork = nil
        if isWalking {
            setRun(nil)
            mode = .standing
        }
        lastItemUse = CACurrentMediaTime()
        usingItem = true
        let side: CGFloat = body.position.x < area(for: body.position).midX ? 1 : -1
        face(toward: body.position.x + side * 100)
        for step in use.steps {
            itemStep(after: step.at) { [weak self] in self?.perform(step.action, toward: side) }
        }
        itemStep(after: use.length + 0.3) { [weak self] in
            guard let self else { return }
            self.usingItem = false
            self.itemWork.removeAll()
            self.host?.mascot.lookAhead(after: 0.3)
            if self.mode == .standing { self.planNext(after: 2) }
            let stage = self.itemStage
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, !self.usingItem, self.itemStage === stage else { return }
                stage?.close()
            }
        }
    }
    private func itemStep(after delay: TimeInterval, _ block: @escaping () -> Void) {
        let work = DispatchWorkItem(block: block)
        itemWork.append(work)
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, delay), execute: work)
    }
    /// Stops what it was doing with it. What lasts on its own, the thing
    /// eaten or the size grown, lasts on.
    func cancelItemUse() {
        itemWork.forEach { $0.cancel() }
        itemWork.removeAll()
        if dozeWork != nil {
            dozeWork?.cancel(); dozeWork = nil
            host?.mascot.setMood(mood, animated: !reduceMotion)
        }
        guard usingItem else { return }
        usingItem = false
        itemStage?.close()
    }
    /// Back home: what it ate is back in its hand and it is its own size.
    func resetItemState() {
        hideWork?.cancel(); hideWork = nil
        growWork?.cancel(); growWork = nil
        itemHidden = false
        growth = 1
        itemStage?.close()
    }
    func itemCanvas() -> CALayer? {
        let stage = itemStage ?? NotchMascotPlayStage()
        itemStage = stage
        guard let screen = playScreen else { return nil }
        return stage.layer(over: screen)
    }
    /// What it wears leaves its mark behind it as it walks: sparks off
    /// winged boots, notes off headphones, petals off a flower. Every so
    /// many steps, and the stage it draws on closes once it stands still.
    func leaveTrail(now: CFTimeInterval) {
        guard let trail = trait.trail, !reduceMotion, now - lastTrail >= NotchMascotItemTrait.trailStep,
              let canvas = itemCanvas() else { return }
        lastTrail = now
        let feet = onItemCanvas(CGPoint(x: body.position.x, y: body.position.y + 2))
        let count = 1
        switch trail {
        case .sparks:
            NotchMascotPlayEffects.sparks(in: canvas, at: feet, reach: size * 0.3, energy: energy, count: 3)
        case .dust:
            NotchMascotPlayEffects.magicSmoke(in: canvas, at: feet, radius: size * 0.14,
                                              energy: NotchMascotPlay.Energy(red: 0.72, green: 0.68, blue: 0.62), count: 1)
        case .notes, .bubbles, .petals, .snow, .hearts, .stars, .drops:
            let tint: NotchMascotItemAction.Tint
            switch trail {
            case .notes, .stars: tint = .gold
            case .bubbles, .drops: tint = .blue
            case .petals, .hearts: tint = .pink
            default: tint = .white
            }
            NotchMascotPlayEffects.float(trail.symbol ?? "·", in: canvas, at: feet, size: max(8, size * 0.16),
                                         color: Self.color(tint), count: count)
        }
        let stage = itemStage
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self, !self.usingItem, self.itemStage === stage,
                  CACurrentMediaTime() - self.lastTrail >= 2.4 else { return }
            stage?.close()
        }
    }
    func onItemCanvas(_ point: CGPoint) -> CGPoint { itemStage?.point(point) ?? point }
    static func color(_ tint: NotchMascotItemAction.Tint) -> CGColor {
        switch tint {
        case .gold: return CGColor(srgbRed: 1, green: 0.85, blue: 0.3, alpha: 1)
        case .pink: return CGColor(srgbRed: 1, green: 0.45, blue: 0.65, alpha: 1)
        case .blue: return CGColor(srgbRed: 0.5, green: 0.78, blue: 1, alpha: 1)
        case .white: return CGColor(srgbRed: 0.95, green: 0.96, blue: 1, alpha: 1)
        case .green: return CGColor(srgbRed: 0.55, green: 1, blue: 0.55, alpha: 1)
        case .purple: return CGColor(srgbRed: 0.75, green: 0.55, blue: 1, alpha: 1)
        }
    }
    // swiftlint:disable:next cyclomatic_complexity function_body_length
    func perform(_ action: NotchMascotItemAction, toward side: CGFloat) {
        guard isOut, !isHoming else { return }
        let energy = NotchMascotPlay.energy(for: look)
        switch action {
        case .react(let reaction): react(reaction)
        case .move(let move): perform(move, toward: side)
        case .burst(let burst):
            guard let canvas = itemCanvas() else { return }
            NotchMascotPlayEffects.burst(burst, in: canvas, at: onItemCanvas(head), size: size * 0.9, energy: energy)
        case .marker(let text):
            guard let canvas = itemCanvas() else { return }
            NotchMascotPlayEffects.arcadeMarker(text, in: canvas,
                                                at: onItemCanvas(CGPoint(x: head.x, y: head.y + size * 0.35)),
                                                cell: max(1.6, size * 0.05))
        case .symbol(let symbol, let tint, let count):
            guard let canvas = itemCanvas() else { return }
            NotchMascotPlayEffects.float(symbol, in: canvas, at: onItemCanvas(head), size: max(9, size * 0.2),
                                         color: Self.color(tint), count: count)
        case .fling(let thing, let back):
            guard !reduceMotion, let canvas = itemCanvas() else { return }
            let hand = self.hand(toward: side)
            let floor = self.floor
            let far = CGPoint(x: min(floor.upperBound, max(floor.lowerBound, hand.x + side * size * 3.4)),
                              y: hand.y + size * 0.3)
            let length = NotchMascotItemUse.flingLength
            NotchMascotPlayEffects.fly(thing, in: canvas, from: onItemCanvas(hand), to: onItemCanvas(far),
                                       duration: length, side: max(14, size * 0.34), energy: energy, while: outingLasts)
            guard back else { return }
            itemStep(after: length + 0.1) { [weak self] in
                guard let self, let canvas = self.itemCanvas() else { return }
                NotchMascotPlayEffects.fly(thing, in: canvas, from: self.onItemCanvas(far),
                                           to: self.onItemCanvas(self.hand(toward: side)), duration: length,
                                           side: max(14, self.size * 0.34), energy: energy, while: self.outingLasts)
            }
        case .juggle(let thing):
            guard !reduceMotion, let canvas = itemCanvas() else { return }
            NotchMascotPlayEffects.fly(thing, in: canvas, from: onItemCanvas(hand(toward: side)),
                                       to: onItemCanvas(hand(toward: -side)), duration: NotchMascotItemUse.juggleLength,
                                       side: max(12, size * 0.3), energy: energy, while: outingLasts)
        case .slash:
            guard let canvas = itemCanvas() else { return }
            let blade = NotchMascotPlayEffects.blade(in: canvas, hand: onItemCanvas(hand(toward: side)), direction: side,
                                                     length: size * 0.9, energy: energy)
            itemStep(after: 0.15) { NotchMascotPlayEffects.swing(blade, direction: side) }
            itemStep(after: 0.55) { NotchMascotPlayEffects.sheathe(blade) }
        case .lightning:
            guard let canvas = itemCanvas() else { return }
            NotchMascotPlayEffects.lightning(in: canvas, around: onItemCanvas(head), radius: size * 0.8, energy: energy)
        case .sparks:
            guard let canvas = itemCanvas() else { return }
            NotchMascotPlayEffects.sparks(in: canvas, at: onItemCanvas(hand(toward: side)), reach: size * 0.5, energy: energy)
        case .hide(let length):
            hideWork?.cancel()
            itemHidden = true
            configure(look: baseLook, mood: mood)
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.hideWork = nil
                self.itemHidden = false
                if self.isOut, !self.isHoming { self.configure(look: self.baseLook, mood: self.mood) }
            }
            hideWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + length, execute: work)
        case .grow(let length):
            growWork?.cancel()
            flicker(to: NotchMascotItemUse.growth)
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.growWork = nil
                guard self.isOut, !self.isHoming, self.growth != 1 else { self.growth = 1; return }
                self.react(.surprised)
                self.flicker(to: 1)
            }
            growWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + length, execute: work)
        case .gold(let amount):
            // Already paid as the use began (`NotchMascotItemUse.settled`).
            perform(.burst(.coins), toward: side)
            perform(.marker("+\(amount)"), toward: side)
        case .emote(let balloon):
            emote(balloon)
        case .doze(let length), .face(_, let length):
            guard let host else { return }
            host.mascot.setMood(action.heldMood ?? .sleepy, animated: !reduceMotion)
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.dozeWork = nil
                self.host?.mascot.setMood(self.mood, animated: !self.reduceMotion)
            }
            dozeWork?.cancel()
            dozeWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + length, execute: work)
        }
    }
    /// Big and small in turn a few times, as in the old games, then `target`.
    func flicker(to target: CGFloat) {
        let from = growth
        let sizes: [CGFloat] = reduceMotion ? [target] : [target, from, target, from, target]
        for (index, value) in sizes.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(index) * 0.09) { [weak self] in
                guard let self, self.isOut, !self.isHoming else { return }
                self.growth = value
                self.configure(look: self.baseLook, mood: self.mood)
            }
        }
    }
    /// A body move of its own, toward `side`.
    func perform(_ move: NotchMascotBodyMove, toward side: CGFloat) {
        guard !reduceMotion else { return }
        let x = body.position.x
        switch move {
        case .hop, .jumpTogether, .hopRound: hop(dx: 0, dy: 480 * trait.hop)
        case .highJump: hop(dx: 0, dy: 820 * trait.hop)
        case .float: hop(dx: 0, dy: 980 * trait.hop)
        case .spin, .spinTogether:
            sway(amplitude: 0.55, speed: 26, duration: 0.7)
            itemStep(after: 0.7) { [weak self] in self?.hop(dx: 0, dy: 300) }
        case .charge, .chase, .bump:
            stroll(to: x + side * 90, pace: 3.2)
            itemStep(after: 0.7) { [weak self] in self?.stroll(to: x, pace: 2) }
        case .backflip, .swap, .leapOver: hop(dx: -side * 150, dy: 640 * trait.hop)
        case .stomp:
            for step in 0..<3 { itemStep(after: Double(step) * 0.32) { [weak self] in self?.hop(dx: 0, dy: 230) } }
        case .bow, .bowTogether: tilt(-side * 0.35, for: 0.8)
        case .sneak:
            stroll(to: x - side * 46, pace: 0.9)
            itemStep(after: 1.0) { [weak self] in self?.stroll(to: x, pace: 1.4) }
        case .slip:
            stroll(to: x + side * 36, pace: 2.6)
            itemStep(after: 0.35) { [weak self] in
                self?.hop(dx: side * 140, dy: 200)
                self?.react(.confused)
            }
        case .shiver: sway(amplitude: 0.1, speed: 45, duration: 0.9)
        case .strut:
            stroll(to: x + side * 60, pace: 1.6)
            itemStep(after: 0.85) { [weak self] in self?.stroll(to: x, pace: 1.6) }
        }
    }
}
