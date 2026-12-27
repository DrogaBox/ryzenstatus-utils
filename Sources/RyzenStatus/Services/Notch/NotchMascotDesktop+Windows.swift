// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import QuartzCore

/// Walking on windows, and what happens when one moves.
extension NotchMascotDesktop {
    private var climbsWindows: Bool { UserDefaults.standard.bool(forKey: DefaultsKey.notchMascotClimbsWindows) }

    /// The tops of the other apps' windows, read again when older than `maxAge`.
    func currentLedges(maxAge: CFTimeInterval = 0.2) -> [NotchMascotLedges.Ledge] {
        guard climbsWindows else {
            ledges = []
            return ledges
        }
        let now = CACurrentMediaTime()
        guard now - ledgesRead > maxAge else { return ledges }
        ledgesRead = now
        let windows = NotchMascotWindowReader.windows()
        windowFrames = Dictionary(windows.map { ($0.id, $0.frame) }, uniquingKeysWith: { first, _ in first })
        ledges = NotchMascotLedges.ledges(in: windows, areas: NSScreen.screens.map(\.visibleFrame), headroom: size * 0.8)
        return ledges
    }

    /// The stretch of the window it stands on under its feet.
    var perchLedge: NotchMascotLedges.Ledge? {
        guard let perch else { return nil }
        return ledges.first { $0.window == perch.window && $0.holds(body.position.x) }
    }

    /// On its feet, it notes the window it stands on, or the floor.
    func updatePerch() {
        let area = self.area(for: body.position)
        if body.position.y > area.minY + 0.5,
           let ledge = NotchMascotLedges.ledge(under: body.position, in: ledges),
           let frame = windowFrames[ledge.window] {
            if perch?.window != ledge.window { perch = (ledge.window, frame) }
        } else {
            perch = nil
        }
        updateWindowWatch()
    }

    /// Standing on a window it watches that window, closely while it may be
    /// dragged, to ride along; on the floor it looks only while a window may
    /// be dragged up beside it.
    func updateWindowWatch() {
        let wanted = !isOut ? 0
            : NotchMascotLedges.watchInterval(climbs: climbsWindows, perched: perch != nil, riding: riding,
                                              pressed: buttonHeld,
                                              lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
        guard wanted != watchInterval else { return }
        watchInterval = wanted
        watchTimer?.cancel(); watchTimer = nil
        guard wanted > 0 else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .milliseconds(wanted), repeating: .milliseconds(wanted),
                       leeway: .milliseconds(wanted / 4))
        timer.setEventHandler { [weak self] in self?.watchWindows() }
        watchTimer = timer
        timer.resume()
    }

    private func watchWindows() {
        guard isOut, !isHoming else { return }
        guard climbsWindows else {
            if perch != nil, !body.airborne { loseFooting() }
            updateWindowWatch()
            return
        }
        if let perch {
            follow(perch)
        } else {
            lookForRides()
        }
    }

    /// Rides the window it stands on as it moves, and falls when it closes,
    /// hides, goes behind another window or leaves no room to stand.
    func follow(_ current: (window: CGWindowID, frame: CGRect)) {
        guard press == nil, mode != .held, !body.airborne else { return }
        guard let frame = NotchMascotWindowReader.frame(of: current.window) else {
            loseFooting()
            return
        }
        let now = CACurrentMediaTime()
        if frame != current.frame {
            let dx = frame.minX - current.frame.minX
            perch = (current.window, frame)
            body.position.x += dx
            body.position.y += frame.maxY - current.frame.maxY
            // Carried past a screen's edge it would stand on no screen, where
            // its window gets no frames to fall or go home with: it lets go
            // at the edge instead.
            if !NSScreen.screens.contains(where: { $0.frame.contains(body.position) }) {
                body.position = keptOnScreen(body.position)
                place()
                loseFooting()
                return
            }
            if !riding {
                riding = true
                updateWindowWatch()
                endPeek()
                leavesLedge = false
                planWork?.cancel(); planWork = nil
                if isWalking {
                    setRun(nil)
                    mode = .standing
                }
                host?.mascot.react(.surprised, lift: 0)
                emote(.exclaim)
            }
            rideMoved = now
            host?.mascot.lean(NotchMascotRoam.lean(forSpeed: dx * 30))
            place()
            return
        }
        if riding {
            // The window came to rest: it straightens up, glad of the ride.
            guard now - rideMoved > 0.3 else { return }
            riding = false
            updateWindowWatch()
            host?.mascot.lean(0)
            ledgesRead = -.infinity
            if mode == .standing {
                react(.celebrate)
                planNext(after: NotchMascotReaction.celebrate.length + 2)
            }
        }
        let ledges = currentLedges(maxAge: 0.4)
        guard let under = ledges.first(where: { $0.window == current.window && $0.holds(body.position.x) }) else {
            loseFooting()
            return
        }
        // Its feet stay on the edge, never a hair above it in the air.
        if peekDepth == 0, abs(body.position.y - under.y) > 1 {
            body.position.y = under.y
            place()
        }
    }

    /// The window under it is gone: it drops.
    private func loseFooting() {
        perch = nil
        riding = false
        endPeek()
        leavesLedge = false
        host?.mascot.lean(0)
        updateWindowWatch()
        guard isOut, press == nil, !isHoming else { return }
        planWork?.cancel(); planWork = nil
        setRun(nil)
        body.airborne = true
        body.velocity = CGVector(dx: 0, dy: 80)
        mode = .flying
        react(.surprised)
        resumeTicking()
        fellOffLedge?()
    }

    /// A window dragged up close beside it is a ride: it jumps on.
    private func lookForRides() {
        guard mode == .standing || isWalking, press == nil, !inPlay, !body.airborne, !isDozing, !staysPut,
              !reduceMotion, climbWork == nil, CACurrentMediaTime() - lastHitch > 6
        else { return }
        // Not looked at for a while, the windows' last places are no baseline:
        // this look only takes them, and the next one sees what moves.
        let stale = CACurrentMediaTime() - ledgesRead > 0.6
        let before = windowFrames
        let ledges = currentLedges(maxAge: 0)
        guard !stale else { return }
        let feet = body.position
        for (id, frame) in windowFrames {
            guard let old = before[id], NotchMascotLedges.hitchable(old: old, new: frame, feet: feet, figure: size),
                  let ledge = ledges.filter({ $0.window == id }).min(by: {
                      NotchMascotLedges.distance(from: feet.x, to: $0) < NotchMascotLedges.distance(from: feet.x, to: $1)
                  })
            else { continue }
            lastHitch = CACurrentMediaTime()
            leap(to: ledge, eager: true)
            return
        }
    }

    /// Something to do with the windows, if it feels like it: up onto one
    /// from the floor; on one, hide behind it, look at what it shows, jump
    /// across to another or down. True when it does.
    func windowActivity() -> Bool {
        guard climbsWindows else { return false }
        let roll = Double.random(in: 0..<1)
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let width = size * figureAspect + 24
        guard let ledge = perchLedge else {
            guard perch == nil, roll < 0.24,
                  let target = NotchMascotLedges.climbTarget(from: body.position, in: currentLedges(maxAge: 0),
                                                             standingOn: nil, preferring: front, minimumWidth: width,
                                                             random: { Double.random(in: 0..<1) })
            else { return false }
            leap(to: target)
            return true
        }
        if roll < 0.16 {
            hideBehind()
            return true
        }
        if roll < 0.28 {
            jumpOff(ledge)
            return true
        }
        if roll < 0.36, let target = NotchMascotLedges.climbTarget(from: body.position, in: currentLedges(maxAge: 0),
                                                                    standingOn: ledge.window, preferring: front,
                                                                    minimumWidth: width,
                                                                    random: { Double.random(in: 0..<1) }) {
            leap(to: target)
            return true
        }
        if roll < 0.52, let kind = NotchMascotLedges.kind(of: NSRunningApplication(processIdentifier: ledge.pid)?.bundleIdentifier) {
            watchApp(kind)
            return true
        }
        return false
    }

    /// Sitting on the app's window, it takes an interest in what is under it.
    private func watchApp(_ kind: NotchMascotLedges.AppKind) {
        guard let host else { return }
        switch kind {
        case .browser, .code, .files, .design:
            // It leans over the edge to read along.
            let side: CGFloat = Bool.random() ? 1 : -1
            host.attend(toScreenPoint: CGPoint(x: body.position.x + side * size, y: body.position.y - size * 2))
            host.mascot.lookAhead(after: 3.5)
            planNext(after: 5)
        case .video:
            react(.relax)
            planNext(after: NotchMascotReaction.relax.length + 6)
        case .music:
            react(.groove)
            planNext(after: NotchMascotReaction.groove.length + 3)
        case .chat, .game:
            react(NotchMascotLedges.reaction(to: kind))
            planNext(after: NotchMascotReaction.wave.length + 3)
        }
    }

    /// Leaps up onto `ledge`, after a look and a crouch.
    private func leap(to ledge: NotchMascotLedges.Ledge, eager: Bool = false) {
        guard isOut, !isHoming, press == nil, !inPlay else { return }
        endPeek()
        planWork?.cancel(); planWork = nil
        if isWalking {
            setRun(nil)
            mode = .standing
        }
        let half = size * figureAspect / 2
        let target = CGPoint(x: NotchMascotLedges.spot(on: ledge, from: body.position.x, margin: half + 8,
                                                       jitter: CGFloat.random(in: -1...1)),
                             y: ledge.y)
        host?.attend(toScreenPoint: CGPoint(x: target.x, y: target.y + size / 2))
        react(.perk)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.climbWork = nil
            guard self.isOut, self.mode == .standing, self.press == nil, !self.inPlay else { return }
            // Reduce Motion came on meanwhile: it stays where it is and thinks again.
            guard !self.holdsStill else {
                self.planNext(after: 2)
                return
            }
            let velocity = NotchMascotLedges.leap(from: self.body.position, to: target,
                                                  gravity: NotchMascotRoam.gravity, drag: NotchMascotRoam.airDrag)
            self.perch = nil
            self.leaping = true
            self.leapTarget = (ledge.window, ledge.y)
            self.hop(dx: velocity.dx, dy: velocity.dy)
        }
        climbWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (eager ? 0.25 : 0.6), execute: work)
    }

    /// Walks to the nearer end of the window it stands on and jumps down.
    private func jumpOff(_ ledge: NotchMascotLedges.Ledge) {
        let toward: CGFloat = body.position.x - ledge.minX < ledge.maxX - body.position.x ? -1 : 1
        leavesLedge = true
        mode = .walking(direction: toward, until: CACurrentMediaTime() + 30)
        setRun(toward)
        resumeTicking()
    }

    /// Ducks down behind the window it stands on, peeks over its edge for a
    /// moment, eyes on the pointer, and pops back out.
    private func hideBehind() {
        guard perch != nil, let host, !host.mascot.isDozing else { return }
        setRun(nil)
        sink(to: size * 0.74, over: 0.35) { [weak self] in
            guard let self else { return }
            let work = DispatchWorkItem { [weak self] in
                self?.peekWork = nil
                self?.popOut(surprised: false)
            }
            self.peekWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Double.random(in: 1.8...4), execute: work)
        }
    }

    func popOut(surprised: Bool) {
        guard peekDepth > 0 else { return }
        sink(to: 0, over: 0.2) { [weak self] in
            guard let self else { return }
            self.react(surprised ? .surprised : .wave)
            self.planNext(after: 3)
        }
    }

    /// Lowers it `depth` below the edge it stands on over `duration`.
    func sink(to depth: CGFloat, over duration: TimeInterval, then done: @escaping () -> Void) {
        peekTimer?.cancel()
        let from = peekDepth, start = CACurrentMediaTime()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(16))
        timer.setEventHandler { [weak self] in
            guard let self, self.isOut, self.press == nil else {
                timer.cancel()
                return
            }
            let t = min(1, (CACurrentMediaTime() - start) / max(0.01, duration))
            let next = from + (depth - from) * CGFloat(t * t * (3 - 2 * t))
            self.body.position.y += self.peekDepth - next
            self.peekDepth = next
            self.place()
            guard t >= 1 else { return }
            timer.cancel()
            self.peekTimer = nil
            done()
        }
        peekTimer = timer
        timer.resume()
    }

    /// Back up on the edge at once, whatever it was hiding for.
    func endPeek() {
        peekTimer?.cancel(); peekTimer = nil
        peekWork?.cancel(); peekWork = nil
        guard peekDepth > 0 else { return }
        body.position.y += peekDepth
        peekDepth = 0
        place()
    }

    func cancelWindowPlans() {
        climbWork?.cancel(); climbWork = nil
        leavesLedge = false
        leaping = false
        leapTarget = nil
        endPeek()
    }

    /// Another app came to the front: it reacts to the kind of app, and now
    /// and then goes over and climbs onto its window.
    func appCameToFront(bundleID: String?, pid: pid_t?) {
        guard isOut, climbsWindows, mode == .standing || isWalking, press == nil, !inPlay, !isHoming, !isDozing,
              peekDepth == 0, let pid, pid != ProcessInfo.processInfo.processIdentifier,
              let kind = NotchMascotLedges.kind(of: bundleID)
        else { return }
        let now = CACurrentMediaTime()
        guard now - lastAppReaction > 8 else { return }
        lastAppReaction = now
        if isWalking {
            setRun(nil)
            mode = .standing
        }
        react(NotchMascotLedges.reaction(to: kind))
        guard perchLedge?.pid != pid, !staysPut, !reduceMotion, !ProcessInfo.processInfo.isLowPowerModeEnabled,
              climbWork == nil, Double.random(in: 0..<1) < 0.5
        else {
            planNext(after: 3)
            return
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isOut, self.mode == .standing, !self.inPlay else { return }
            self.planWork = nil
            guard let target = NotchMascotLedges.climbTarget(from: self.body.position, in: self.currentLedges(maxAge: 0),
                                                             standingOn: self.perch?.window, preferring: pid,
                                                             minimumWidth: self.size * self.figureAspect + 24,
                                                             random: { 0 }),
                  target.pid == pid
            else {
                self.planNext(after: 2)
                return
            }
            self.leap(to: target)
        }
        planWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4, execute: work)
    }
}
