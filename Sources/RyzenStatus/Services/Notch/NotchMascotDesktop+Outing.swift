// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import QuartzCore

/// Coming out of the island and going home.
extension NotchMascotDesktop {
    /// Comes out of the island where it rests, `center` on screen at
    /// `fromSize`. Grabbed, it hangs from the pointer until let go; on its
    /// own, it hops out and falls to the bottom of the screen, and goes back
    /// in after a while, or once the companion it came out with does. It
    /// hops toward `hop`, right when positive, or toward the wider side.
    func comeOut(from center: CGPoint, fromSize: CGFloat, look: NotchMascotLook, mood: NotchMascotMood,
                 grabbedAt pointer: CGPoint?, hop: CGFloat? = nil) {
        guard !isOut else { return }
        isOut = true
        outing += 1
        configure(look: look, mood: mood)
        guard let panel, let host else { return }
        staysPut = false
        thrown = false
        samples.removeAll()
        // Its first turn with what it wears comes a little after it is out.
        lastItemUse = CACurrentMediaTime() - NotchMascotItemUse.desktopInterval + 20
        // Its own cravings, outings and dances wait a little too.
        let now = CACurrentMediaTime()
        lastCraving = now - NotchMascotCravings.interval + 90
        lastFishing = now - NotchMascotFishing.interval + 150
        lastSolo = now - NotchMascotSoloDance.interval + 45
        lastTouched = now
        let start = CGPoint(x: center.x, y: center.y - size / 2)
        lastArea = area(for: start)
        if let pointer {
            // It hangs by the head from the pointer that pulled it out.
            grabOffset = CGVector(dx: 0, dy: -size * 0.8)
            body = NotchMascotRoam.Body(position: CGPoint(x: pointer.x, y: pointer.y + grabOffset.dy), airborne: true)
            press = (pointer, CACurrentMediaTime(), NotchMascotRoam.tapSlop)
            mode = .held
        } else if reduceMotion {
            // With Reduce Motion it does not hop out: it is simply there, on the floor.
            let area = self.area(for: start)
            let half = size * figureAspect / 2
            body = NotchMascotRoam.Body(position: CGPoint(x: min(area.maxX - half, max(area.minX + half, start.x)),
                                                          y: area.minY), airborne: false)
            mode = .standing
            planNext(after: 2)
            if leads { scheduleExcursionEnd() }
        } else {
            let area = self.area(for: start)
            let toward: CGFloat = hop.map { $0 > 0 ? 1 : -1 } ?? (start.x < area.midX ? 1 : -1)
            body = NotchMascotRoam.Body(position: start, velocity: CGVector(dx: toward * CGFloat.random(in: 140...260), dy: 420),
                                        airborne: true)
            mode = .flying
            thrown = true
            if leads { scheduleExcursionEnd() }
        }
        place()
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        host.scale(from: fromSize / size, to: 1, duration: reduceMotion ? 0 : 0.35)
        if pointer != nil { host.mascot.react(.surprised, lift: 0) }
        installMonitors()
        resumeTicking()
    }

    /// A drag begun on it in the closed island carries on here.
    func continueGrab(_ grab: NotchMascotGrab) {
        switch grab {
        case .began: break
        case .moved(let point): pressMoved(to: point)
        case .ended(let point): pressEnded(at: point)
        }
    }

    /// Keeps a new look or mood while it is out. A new pick from its person
    /// ends any dress-up play, so what was chosen shows at once.
    func configure(look newLook: NotchMascotLook, mood: NotchMascotMood) {
        if newLook.accessory != baseLook.accessory || newLook.style != baseLook.style {
            endDressUp()
            hideWork?.cancel(); hideWork = nil
            itemHidden = false
        } else if dressUpItem != nil, !UserDefaults.standard.bool(forKey: DefaultsKey.notchMascotDressUp) {
            endDressUp()
        }
        baseLook = newLook
        self.mood = mood
        var look = fusedLook ?? newLook
        if fusedLook == nil, let dressUpItem { look.accessory = dressUpItem }
        if fusedLook == nil, itemHidden { look.accessory = .none }
        let size = (NotchMascotRoam.size(for: look) * growth * NotchMascotItemTrait.of(look.accessory).scale).rounded()
        // A window made just now has no size yet, whatever size it was made for.
        let resized = size != self.size || self.stage == nil
        let panel = self.panel ?? makePanel()
        let stage = self.stage ?? makeStage(in: panel)
        self.look = look
        self.size = size
        if resized {
            let window = NotchMascotRoam.windowSize(for: size)
            panel.setContentSize(window)
            stage.frame = CGRect(origin: .zero, size: window)
        }
        stage.host.configure(look: look, size: size, mood: mood, idles: true, reduceMotion: reduceMotion,
                             animated: isOut && !resized)
        // Its feet on the window's bottom inset, centred across; the view is flipped.
        let window = NotchMascotRoam.windowSize(for: size)
        stage.host.place(at: CGPoint(x: window.width / 2,
                                     y: window.height - NotchMascotRoam.footInset(for: size) - size / 2),
                         visible: nil)
        panel.sharingType = NotchSupport.showsInCaptures() ? .readOnly : .none
        if isOut { place() }
    }

    /// Plays a reaction where it stands.
    func react(_ reaction: NotchMascotReaction) {
        guard isOut, let host, !isHoming else { return }
        host.react(NotchMascotReactionEvent(id: UUID(), reaction: reaction, start: CACurrentMediaTime()), lift: size * 0.3)
    }

    /// Its feet on screen while it stands or walks on the floor.
    var feet: CGPoint? {
        guard isOut else { return nil }
        switch mode {
        case .standing, .walking: return body.airborne ? nil : body.position
        default: return nil
        }
    }

    /// Waves back at the companion that waved at it from `point`, stopping
    /// a walk to do so; held, flying or on the way home, it lets it pass.
    func greet(toward point: CGPoint) {
        guard isOut, let host, feet != nil else { return }
        if isWalking {
            setRun(nil)
            mode = .standing
        }
        host.attend(toScreenPoint: point)
        host.mascot.wake(animated: true)
        react(.wave)
        host.mascot.lookAhead(after: NotchMascotReaction.wave.length)
        planNext(after: NotchMascotReaction.wave.length + 2)
    }

    /// Waves at the other companion when it stands close and they have not
    /// waved in a while. True when they did.
    func greetIfNear() -> Bool {
        guard let other = neighbor?(), let host, !host.mascot.isDozing else { return false }
        let now = CACurrentMediaTime()
        guard NotchMascotRoam.greets(distance: abs(other.x - body.position.x), since: now - Self.lastGreeting)
        else { return false }
        Self.lastGreeting = now
        greet(toward: CGPoint(x: other.x, y: other.y + size / 2))
        greetNeighbor?(figureCenter)
        return true
    }


    var isHoming: Bool {
        if case .homing = mode { return true }
        return false
    }

    /// Flies back up into the island, shrinking to its size there, and is
    /// in again once it lands. Without room there, it fades out and is in.
    func goHome() {
        guard isOut, !isHoming, let host else { return }
        cancelDizzy()
        abandonTrip()
        if inPlay { interrupted?() }
        cancelPlans()
        cancelWindowPlans()
        cancelItemUse()
        endEncounter()
        endOccasion()
        perch = nil
        // It keeps what it put on for the flight home, but the timer stops:
        // back out, it wears what was chosen for it.
        dressUpWork?.cancel(); dressUpWork = nil; dressUpItem = nil
        press = nil
        setRun(nil)
        host.mascot.lean(0)
        guard let rest = restingPlace?(), !reduceMotion else {
            finishHome(fading: true)
            return
        }
        let from = figureCenter
        let distance = hypot(rest.center.x - from.x, rest.center.y - from.y)
        let duration = NotchMascotRoam.homeDuration(distance: distance)
        let toScale = rest.size / size
        mode = .homing(from: from, to: rest.center, began: CACurrentMediaTime(), duration: duration, fromScale: 1,
                       toScale: toScale)
        host.scale(from: 1, to: toScale, duration: duration, timing: CAMediaTimingFunction(name: .linear))
        host.mascot.react(.celebrate, lift: 0)
        resumeTicking()
    }

    /// Gone at once, as the island stops or the companion is switched off.
    func dismiss() {
        guard isOut else { return }
        outing += 1
        cancelDizzy()
        abandonTrip()
        if inPlay { interrupted?() }
        cancelPlans()
        cancelWindowPlans()
        cancelItemUse()
        endEncounter()
        endOccasion()
        resetItemState()
        encounterStage?.close()
        occasionStage?.close()
        perch = nil
        // Whatever it had put on stays home: out again, it wears what was chosen.
        dressUpWork?.cancel(); dressUpWork = nil; dressUpItem = nil
        removeMonitors()
        invalidateTicking()
        panel?.orderOut(nil)
        isOut = false
        fusedAway = false
        mode = .standing
    }

    func finishHome(fading: Bool) {
        outing += 1
        let outing = self.outing
        cancelPlans()
        resetItemState()
        removeMonitors()
        invalidateTicking()
        mode = .standing
        // Dismissed while it fades, it is already in: nothing more to report.
        let landed = { [weak self] in
            guard let self, self.outing == outing else { return }
            self.invalidateTicking()
            self.panel?.orderOut(nil)
            self.isOut = false
            self.fusedAway = false
            self.cameHome?(.happy)
        }
        guard fading, let panel, !reduceMotion else { landed(); return }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.25
            panel.animator().alphaValue = 0
        }, completionHandler: landed)
    }
}
