// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import QuartzCore

/// What it does on its own.
extension NotchMascotDesktop {
    /// What it does next on its own, `delay` seconds from now. It stays put
    /// when told to, dozing, with Reduce Motion or in Low Power Mode.
    func planNext(after delay: TimeInterval) {
        planWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.startActivity() }
        planWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func startActivity() {
        planWork = nil
        guard isOut, mode == .standing, !inPlay, peekDepth == 0, climbWork == nil, !riding, !usingItem, !inEncounter,
              occasion == nil, let host
        else { return }
        // On its way to another display, it walks on before anything else.
        if perch == nil, continueTrip() { return }
        if perch == nil, invitePlay?() == true { return }
        if perch == nil, greetIfNear() { return }
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        // Saving power, it does nothing of its own; with Reduce Motion,
        // nothing that leaps about.
        if !lowPower {
            if maybeEncounter() { return }
            if maybePlayDressUp() { return }
            if maybeUseItem() { return }
            if !reduceMotion, maybeDanceSolo() { return }
            if maybeCrave() { return }
            if maybeFish() { return }
            if !reduceMotion, maybeHideAndSeek() { return }
        }
        let still = staysPut || reduceMotion || lowPower || host.mascot.isDozing
        if !still, perch == nil, maybeWander() { return }
        if !still, windowActivity() { return }
        let area = self.area(for: body.position)
        let half = size * figureAspect / 2
        let walkway = perch == nil ? nil : perchLedge
        let activity = NotchMascotRoam.nextActivity(x: body.position.x,
                                                    minX: walkway.map { $0.minX + half * 0.5 } ?? area.minX + half,
                                                    maxX: walkway.map { $0.maxX - half * 0.5 } ?? area.maxX - half,
                                                    friendX: perch == nil ? neighbor?()?.x : nil,
                                                    random: { Double.random(in: 0..<1) })
        switch activity {
        case .stand(let length):
            planNext(after: length)
        case .lookAround:
            if !host.mascot.isDozing { react(.lookAround) }
            planNext(after: NotchMascotReaction.lookAround.length + 3)
        case .walk(let direction, let duration):
            guard !still, walkway.map({ $0.width > size * figureAspect + 12 }) ?? true else { planNext(after: 8); return }
            // What it wears sets its pace and the face it sets off with.
            pace = gait * trait.gait
            if let face = trait.face { pullFace(face, for: min(duration, NotchMascotItemTrait.faceLength)) }
            mode = .walking(direction: direction, until: CACurrentMediaTime() + duration)
            setRun(direction)
            resumeTicking()
        }
    }

    func scheduleExcursionEnd() {
        excursionWork?.cancel()
        scheduleExcursionEnd(after: NotchMascotRoam.excursionLength(random: Double.random(in: 0..<1)))
    }

    func scheduleExcursionEnd(after delay: TimeInterval) {
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isOut else { return }
            // In the air just then, it goes home once it has landed.
            guard self.mode == .standing || self.isWalking else {
                self.scheduleExcursionEnd(after: 5)
                return
            }
            self.headHome()
        }
        excursionWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    var isWalking: Bool {
        if case .walking = mode { return true }
        return false
    }

    func cancelPlans() {
        planWork?.cancel(); planWork = nil
        excursionWork?.cancel(); excursionWork = nil
    }

    func setRun(_ direction: CGFloat?) {
        let wanted = direction.map { $0 > 0 ? CGFloat(1) : CGFloat(-1) }
        guard wanted != runDirection else { return }
        runDirection = wanted
        host?.mascot.setStride(toward: cheatStride(wanted))
    }
}
