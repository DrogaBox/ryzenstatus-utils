// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import QuartzCore

/// The display link and what each of its ticks moves.
extension NotchMascotDesktop {
    /// The rate `walking` asks for: walking, or anything faster.
    static func frameRates(walking: Bool) -> CAFrameRateRange { walking ? walkFrameRates : frameRates }

    func resumeTicking() {
        if displayLink == nil, let stage {
            let link = stage.displayLink(target: NotchMascotDisplayLinkTarget(self),
                                         selector: #selector(NotchMascotDisplayLinkTarget.step(_:)))
            link.preferredFrameRateRange = Self.frameRates
            link.add(to: .main, forMode: .common)
            displayLink = link
            walkPaced = false
        }
        if displayLink?.isPaused != false { lastTick = CACurrentMediaTime() }
        displayLink?.isPaused = false
    }

    private func stopTicking() {
        displayLink?.isPaused = true
    }

    /// In again, the link goes: it holds on to the companion while it lasts,
    /// and the next outing makes a new one.
    func invalidateTicking() {
        displayLink?.invalidate()
        displayLink = nil
    }

    func tick(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        let dt = (now - lastTick) * cheatPace
        lastTick = now
        var walking = false
        if case .walking = mode { walking = true }
        if walking != walkPaced {
            walkPaced = walking
            link.preferredFrameRateRange = Self.frameRates(walking: walking)
        }
        switch mode {
        case .standing, .held:
            stopTicking()
        case .flying:
            fly(by: dt)
        case .walking(let direction, let until):
            walk(direction, until: until, by: dt, now: now)
        case .homing(let from, let to, let began, let duration, let fromScale, let toScale):
            let t = CGFloat(min(1, (now - began) / max(0.01, duration)))
            let scale = fromScale + (toScale - fromScale) * t
            placeFigure(center: NotchMascotRoam.homeArc(from: from, to: to, at: t), scale: scale)
            if t >= 1 { finishHome(fading: false) }
        case .gliding(let from, let to, let began, let duration):
            let t = CGFloat(min(1, (now - began) / max(0.01, duration)))
            body.position = CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t)
            place()
            if t >= 1 { finishGlide() }
        }
    }

    private func fly(by dt: TimeInterval) {
        if body.airborne { checkTrampoline() }
        let area = cheatArea(flightArea(around: self.area(for: body.position)), body: &body)
        let events = NotchMascotRoam.step(&body, by: dt, in: area, width: size * figureAspect,
                                          ledges: inPlay || yardPlay != nil || cheatPassesThrough ? [] : currentLedges(),
                                          gravityScale: cheatGravity)
        place()
        if body.airborne, leaping { catchEdge() }
        if !body.airborne {
            // A leap ends where it was aimed, not sliding on past it.
            if leaping { body.velocity.dx = 0 }
            updatePerch()
        }
        if body.airborne {
            host?.mascot.lean(NotchMascotRoam.lean(forSpeed: body.velocity.dx))
            setRun(abs(body.velocity.dx) >= NotchMascotRoam.runSpeed ? body.velocity.dx : nil)
        }
        // Stretched along its flight, round again on the ground.
        host?.mascot.setFlight(speed: body.airborne ? body.velocity.dy : nil)
        for event in events {
            switch event {
            case .landed(let impact):
                host?.mascot.land(impact: impact / 2000)
                host?.mascot.lean(0)
                let soft = roaming.softLanding
                roaming.landed()
                if impact >= NotchMascotRoam.dizzySpeed, !cheatInvulnerable, !soft { landDizzy(); thrown = false; landedHard?() }
            case .bumped(let speed):
                host?.mascot.land(impact: speed / 3000)
                if speed >= NotchMascotRoam.dizzySpeed, !cheatInvulnerable { landDizzy(); thrown = false; landedHard?() }
            case .settled:
                bounces = 0
                dropped = false
                roaming.settled()
                leapTarget = nil
                setRun(nil)
                host?.mascot.lean(0)
                mode = .standing
                if isDizzy {
                    stumbleDizzy()
                    return
                }
                if thrown { react(.wave) }
                // Up on the window it leapt for, it cheers.
                if leaping, perch != nil, !thrown { react(.celebrate) }
                leaping = false
                thrown = false
                planNext(after: 2)
                return
            }
        }
    }

    /// A leap that comes up a little short, past its peak and just under the
    /// edge it was aimed at, catches hold of it and pulls itself up.
    private func catchEdge() {
        guard let target = leapTarget, body.velocity.dy <= 0, body.position.y < target.y,
              body.position.y >= target.y - size * 0.5,
              let ledge = ledges.first(where: { $0.window == target.window && $0.holds(body.position.x) })
        else { return }
        body.position.y = ledge.y
        body.velocity = .zero
        body.airborne = false
        place()
        host?.mascot.land(impact: 0.1)
    }
    private func walk(_ direction: CGFloat, until: CFTimeInterval, by dt: TimeInterval, now: CFTimeInterval) {
        let area = self.area(for: body.position)
        let half = size * figureAspect / 2
        var direction = direction
        body.position.x += direction * NotchMascotRoam.walkSpeed * pace * CGFloat(min(dt, 0.05))
        leaveTrail(now: now)
        // On a window it walks its top edge; on the floor, the screen's width.
        let walkway = perch == nil ? nil : perchLedge
        let low = walkway.map { $0.minX + half * 0.5 } ?? area.minX + half
        let high = walkway.map { $0.maxX - half * 0.5 } ?? area.maxX - half
        // At the end of the way it turns around, or jumps off when it meant
        // to; on the floor, it may walk on into a display beside it.
        let onward = walkway == nil && (body.position.x <= low || body.position.x >= high)
            ? walksOn(direction, low: low, high: high) : .back
        if onward == .leapt { return }
        if onward == .back, body.position.x <= low || body.position.x >= high {
            body.position.x = min(high, max(low, body.position.x))
            if leavesLedge, walkway != nil {
                leavesLedge = false
                setRun(nil)
                perch = nil
                hop(dx: direction * 210, dy: 430)
                return
            }
            direction = -direction
            setRun(direction)
            mode = .walking(direction: direction, until: until)
        }
        // A floor a stride higher, on the display it walked into, it steps up onto.
        if perch == nil, area.minY > body.position.y, area.minY - body.position.y <= NotchMascotDisplays.stride {
            body.position.y = area.minY
        }
        // The floor moved under it, as a Dock that shows or hides, or the
        // window it walks on went away.
        if perch == nil ? abs(body.position.y - area.minY) > 0.5 : walkway == nil {
            perch = nil
            body.airborne = true
            mode = .flying
        }
        place()
        leaveFootprint()
        // Up to its friend, it stops, and waves if they have not lately.
        if !inPlay, perch == nil, let other = neighbor?(),
           NotchMascotRoam.meets(walking: direction, from: body.position.x, friendX: other.x) {
            setRun(nil)
            mode = .standing
            if !greetIfNear() { planNext(after: 2) }
            return
        }
        if now >= until {
            setRun(nil)
            mode = .standing
            pace = 1
            planNext(after: 0)
        }
    }
}
