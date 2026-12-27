// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import QuartzCore

/// Visiting the others out with it.
extension NotchMascotDesktop {
    /// Out on the desktop without coming from the island, as a guest of the
    /// gang does: its feet at `feet` on screen, standing, or flying off from
    /// there at `velocity`. It fades in over `fadeIn` and grows from
    /// `growFrom` times its size, then lives as when it hops out.
    func arrive(at feet: CGPoint, look: NotchMascotLook, mood: NotchMascotMood, velocity: CGVector? = nil,
                fadeIn: TimeInterval = 0.3, growFrom: CGFloat = 1) {
        guard !isOut else { return }
        isOut = true
        outing += 1
        configure(look: look, mood: mood)
        guard let panel, let host else { return }
        staysPut = false
        thrown = false
        samples.removeAll()
        // What it does on its own waits a little longer than for one of the
        // island's: a guest looks about first.
        let now = CACurrentMediaTime()
        lastItemUse = now - NotchMascotItemUse.desktopInterval + 40
        lastCraving = now - NotchMascotCravings.interval + 150
        lastFishing = now - NotchMascotFishing.interval + 200
        lastSolo = now - NotchMascotSoloDance.interval + 60
        lastTouched = now
        lastArea = area(for: feet)
        body = NotchMascotRoam.Body(position: feet, velocity: velocity ?? .zero, airborne: velocity != nil)
        mode = velocity == nil ? .standing : .flying
        place()
        let fades = fadeIn > 0 && !reduceMotion
        panel.alphaValue = fades ? 0 : 1
        panel.orderFrontRegardless()
        if fades {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = fadeIn
                panel.animator().alphaValue = 1
            }
        }
        if growFrom != 1 { host.scale(from: growFrom, to: 1, duration: reduceMotion ? 0 : 0.35) }
        installMonitors()
        if velocity == nil { planNext(after: 2) } else { resumeTicking() }
    }

    /// Carried in a straight line until its feet are at `feet`, over
    /// `duration`, stepping as it goes when the line runs along the floor.
    /// It stands where the line ends on the floor and falls from anywhere
    /// else, and `done` runs then, unless something takes it first.
    func glide(to feet: CGPoint, over duration: TimeInterval, then done: (() -> Void)? = nil) {
        guard isOut, !isHoming, press == nil else { return }
        planWork?.cancel(); planWork = nil
        let from = body.position
        if abs(feet.y - from.y) < 1, abs(feet.x - from.x) > 1 { setRun(feet.x > from.x ? 1 : -1) } else { setRun(nil) }
        body.velocity = .zero
        body.airborne = true
        glideDone = done
        mode = .gliding(from: from, to: feet, began: CACurrentMediaTime(), duration: max(0.05, duration))
        resumeTicking()
    }

    func finishGlide() {
        setRun(nil)
        let done = glideDone
        glideDone = nil
        let area = self.area(for: body.position)
        if abs(body.position.y - area.minY) <= 1 {
            body.position.y = area.minY
            body.airborne = false
            mode = .standing
            planNext(after: 1.5)
        } else {
            body.airborne = true
            mode = .flying
        }
        done?()
    }

    /// Gone without going home: it shrinks to `shrinkTo` of its size and
    /// fades over `duration`, then is in as when dismissed, and `done` runs.
    func depart(over duration: TimeInterval, shrinkTo: CGFloat = 1, then done: (() -> Void)? = nil) {
        guard isOut, let panel, let host else { done?(); return }
        let outing = self.outing
        planWork?.cancel(); planWork = nil
        guard !reduceMotion, duration > 0 else { dismiss(); done?(); return }
        if shrinkTo != 1 { host.scale(from: 1, to: shrinkTo, duration: duration) }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self else { return }
            if self.outing == outing { self.dismiss() }
            done?()
        })
    }

    /// Pulls `face` for `duration`, then goes back to the mood it wears.
    func pullFace(_ face: NotchMascotMood, for duration: TimeInterval) {
        guard isOut, let host, !napping else { return }
        faceWork?.cancel()
        host.mascot.setMood(face, animated: !reduceMotion)
        let work = DispatchWorkItem { [weak self] in
            guard let self, let host = self.host else { return }
            self.faceWork = nil
            host.mascot.setMood(self.napping ? .sleepy : self.mood, animated: !self.reduceMotion)
        }
        faceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }
}
