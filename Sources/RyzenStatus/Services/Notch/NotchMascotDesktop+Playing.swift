// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import QuartzCore

/// Playing.
extension NotchMascotDesktop {
    /// Free to play: out, standing on the floor on its own and not held,
    /// and not on its way to another display.
    var isFree: Bool { standsIdle && !isTravelling }
    /// Out, standing on the floor with nothing in hand, whether or not it
    /// is on its way somewhere.
    var standsIdle: Bool {
        isOut && mode == .standing && press == nil && !inPlay && !body.airborne && perch == nil && peekDepth == 0
            && !usingItem && !inEncounter && occasion == nil
    }
    var isDozing: Bool { napping || host?.mascot.isDozing == true }
    var playLook: NotchMascotLook { look }
    var figureSize: CGFloat { size }
    /// Its middle on screen.
    var screenCenter: CGPoint { figureCenter }
    /// The screen it is on.
    var playScreen: NSScreen? { screen(for: body.position) }
    /// Where its feet may go along the floor.
    var floor: ClosedRange<CGFloat> {
        let area = self.area(for: body.position)
        let half = size * figureAspect / 2
        return (area.minX + half)...max(area.minX + half, area.maxX - half)
    }

    /// Its hand on screen, on the side toward `direction`.
    func hand(toward direction: CGFloat) -> CGPoint {
        CGPoint(x: body.position.x + (direction > 0 ? 1 : -1) * size * figureAspect * 0.34,
                y: body.position.y + size * 0.42)
    }

    /// Just over its head, on screen.
    var head: CGPoint { CGPoint(x: body.position.x, y: body.position.y + size * 1.02) }

    /// What it holds and what floats off it are drawn here, in its window's
    /// points, y up; `local(_:)` turns a screen point into them.
    var effects: CALayer? { stage?.effects.canvas }

    func local(_ point: CGPoint) -> CGPoint {
        guard let panel else { return point }
        return CGPoint(x: point.x - panel.frame.minX, y: point.y - panel.frame.minY)
    }

    /// It stops what it was doing for a play.
    func beginPlay() {
        guard isOut else { return }
        inPlay = true
        planWork?.cancel(); planWork = nil
        cancelWindowPlans()
        cancelItemUse()
        endOccasion()
        if isWalking {
            setRun(nil)
            mode = .standing
        }
        watching = false
    }

    /// The play is over: it wakes if it napped and goes on with its own
    /// life `delay` seconds from now.
    func endPlay(after delay: TimeInterval) {
        guard inPlay else { return }
        inPlay = false
        pace = 1
        if napping { setNapping(false) }
        stage?.effects.clear()
        host?.mascot.lookAhead(after: 0.3)
        if isOut, mode == .standing { planNext(after: delay) }
    }

    /// Out of sight inside the companion it fused with, or back: its window
    /// stays out but shows nothing and takes no clicks. Back, it stands at
    /// `x` along its floor, beside the one it was part of.
    func setFusedAway(_ away: Bool, at x: CGFloat? = nil) {
        guard isOut, let panel, fusedAway != away else { return }
        fusedAway = away
        if let x {
            let floor = self.floor
            body.position.x = min(floor.upperBound, max(floor.lowerBound, x))
            body.velocity = .zero
            place()
        }
        panel.ignoresMouseEvents = true
        panel.alphaValue = away ? 0 : 1
    }
    /// Walks to `x` along the floor at `pace` times its walking pace, and
    /// says how long that takes.
    @discardableResult
    func stroll(to x: CGFloat, pace: CGFloat = 1) -> TimeInterval {
        guard isOut, !isHoming, press == nil, !body.airborne, !holdsStill else { return 0 }
        let floor = self.floor
        let target = min(floor.upperBound, max(floor.lowerBound, x))
        let distance = target - body.position.x
        guard abs(distance) > 2 else { return 0 }
        planWork?.cancel(); planWork = nil
        self.pace = max(0.2, pace)
        let duration = TimeInterval(abs(distance) / (NotchMascotRoam.walkSpeed * self.pace))
        let direction: CGFloat = distance > 0 ? 1 : -1
        mode = .walking(direction: direction, until: CACurrentMediaTime() + duration)
        setRun(direction)
        resumeTicking()
        return duration
    }

    /// Walks toward `direction` for `duration` at `pace` times its walking
    /// pace, on into a display beside it where the floor goes on. False when
    /// it cannot walk off now.
    @discardableResult
    func wander(toward direction: CGFloat, for duration: TimeInterval, pace: CGFloat = 1) -> Bool {
        guard isOut, !isHoming, press == nil, !body.airborne, perch == nil, !holdsStill, duration > 0 else { return false }
        planWork?.cancel(); planWork = nil
        self.pace = max(0.2, pace)
        let way: CGFloat = direction > 0 ? 1 : -1
        mode = .walking(direction: way, until: CACurrentMediaTime() + duration)
        setRun(way)
        resumeTicking()
        return true
    }

    /// A hop of its own, `dx` and `dy` points a second.
    func hop(dx: CGFloat, dy: CGFloat) {
        guard isOut, !isHoming, press == nil, !holdsStill else { return }
        if isWalking { setRun(nil) }
        body.velocity = CGVector(dx: dx, dy: dy)
        body.airborne = true
        thrown = false
        dropped = false
        mode = .flying
        resumeTicking()
    }

    /// Its eyes turn toward screen point `x`.
    func face(toward x: CGFloat) {
        guard let host else { return }
        host.mascot.attend(to: CGPoint(x: (x >= body.position.x ? 1 : -1) * 0.08, y: 0))
    }

    /// Dozes off, or wakes, for a nap together.
    func setNapping(_ asleep: Bool) {
        guard let host, napping != asleep else { return }
        napping = asleep
        host.mascot.setMood(asleep ? .sleepy : .idle, animated: !reduceMotion)
    }

    /// Sways side to side for `duration`, fading out: wide and quick for a
    /// spin, small and fast for a shiver.
    func sway(amplitude: CGFloat, speed: Double, duration: TimeInterval) {
        guard isOut, host != nil, !reduceMotion else { return }
        swayTimer?.cancel()
        let start = CACurrentMediaTime()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(16))
        timer.setEventHandler { [weak self] in
            guard let self, self.isOut else {
                timer.cancel()
                return
            }
            let elapsed = CACurrentMediaTime() - start
            guard elapsed < duration else {
                timer.cancel()
                self.swayTimer = nil
                self.host?.mascot.lean(0)
                return
            }
            let fade = CGFloat(1 - elapsed / duration)
            self.host?.mascot.lean(amplitude * fade * CGFloat(sin(elapsed * speed)))
        }
        swayTimer = timer
        timer.resume()
    }
    /// Leans `angle` and holds it for `duration`, as for a bow.
    func tilt(_ angle: CGFloat, for duration: TimeInterval) {
        guard isOut, let host else { return }
        host.mascot.lean(angle)
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in self?.host?.mascot.lean(0) }
    }
    /// Bobs to the music while it plays.
    func setDancing(_ dancing: Bool) {
        guard let host else { return }
        let dances = dancing && isOut && !reduceMotion
        if host.dances != dances { host.dances = dances }
    }
}
