// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import QuartzCore

/// Being petted, dragged and thrown, and following the pointer.
extension NotchMascotDesktop {
    func pressBegan(at point: CGPoint, clicks: Int) {
        guard isOut, !isHoming else { return }
        lastTouched = CACurrentMediaTime()
        if clicks < 2, answerOccasion() { return }
        endOccasion()
        shakeTracker.reset()
        cancelDizzy()
        cancelWindowPlans()
        cancelItemUse()
        endEncounter()
        host?.mascot.setFlight(speed: nil)
        // Fused, a press is a cue for a power move; a double click still
        // sends it home, which splits the two.
        if inPlay, !(clicks < 2 && fusedLook != nil && fusedTap?() == true) { interrupted?() }
        // Played with, it is no longer on a walk of its own: it stays out.
        excursionWork?.cancel(); excursionWork = nil
        abandonTrip()
        if clicks >= 2 { goHome(); return }
        planWork?.cancel(); planWork = nil
        setRun(nil)
        press = (point, CACurrentMediaTime(), 0)
        grabOffset = CGVector(dx: body.position.x - point.x, dy: body.position.y - point.y)
        samples.removeAll()
        NotchMascotRoam.record(.init(point: body.position, time: CACurrentMediaTime()), into: &samples)
        switch mode {
        // Caught in the air, it hangs there.
        case .flying: mode = .held
        // Stopped on a walk, it stands for the pat or the grab.
        case .walking: mode = .standing
        default: break
        }
    }

    func pressMoved(to point: CGPoint) {
        guard isOut, !isHoming, var current = press else { return }
        let now = CACurrentMediaTime()
        let deltaX = point.x - current.point.x
        shakeTracker.track(deltaX: deltaX, time: now)
        current.moved = max(current.moved, hypot(point.x - current.point.x, point.y - current.point.y))
        current.point = point
        press = current
        guard mode == .held || current.moved >= NotchMascotRoam.tapSlop else { return }
        if mode != .held {
            mode = .held
            host?.mascot.react(.surprised, lift: 0)
            emote(.exclaim)
        }
        if shakeTracker.isDizzy {
            host?.mascot.daze(for: 1.2)
            emote(.question)
        }
        body.position = clampedToScreens(CGPoint(x: point.x + grabOffset.dx, y: point.y + grabOffset.dy))
        body.velocity = .zero
        body.airborne = true
        NotchMascotRoam.record(.init(point: body.position, time: now), into: &samples)
        place()
        // It runs toward where it is pulled, and hangs still when held still.
        if let velocity = NotchMascotRoam.velocity(of: samples, at: now) {
            if abs(velocity.dx) >= NotchMascotRoam.runSpeed {
                setRun(velocity.dx)
            } else if abs(velocity.dx) < NotchMascotRoam.stillSpeed, abs(velocity.dy) < NotchMascotRoam.stillSpeed {
                setRun(nil)
            }
            host?.mascot.lean(NotchMascotRoam.lean(forSpeed: velocity.dx))
        }
    }

    func pressEnded(at point: CGPoint) {
        guard isOut, !isHoming, let current = press else { return }
        press = nil
        let shaken = shakeTracker.isDizzy
        shakeTracker.reset()
        let now = CACurrentMediaTime()
        if mode != .held, NotchMascotRoam.isTap(held: now - current.time, moved: current.moved) {
            pat()
            planNext(after: 3)
            return
        }
        setRun(nil)
        if let rest = restingPlace?(), NotchMascotRoam.dropsHome(at: point, rest: rest.center, screenTop: rest.screenTop) {
            goHome()
            return
        }
        let velocity = NotchMascotRoam.velocity(of: samples, at: now) ?? .zero
        samples.removeAll()
        body.velocity = velocity
        body.airborne = true
        roaming.letGo(at: velocity)
        thrown = hypot(velocity.dx, velocity.dy) > 600
        dropped = true
        mode = .flying
        if thrown { emote(.interrobang) }
        if shaken, !cheatInvulnerable {
            isDizzy = true
            host?.mascot.daze(for: 1)
        }
        resumeTicking()
    }

    /// A pat: a hop or a wave, never the same twice in a row, with the hearts
    /// and the bond's experience at most as often as a pat counts.
    private func pat() {
        guard let host else { return }
        let now = CACurrentMediaTime()
        guard now - lastPat >= 0.35 else { return }
        lastPat = now
        patFlip.toggle()
        host.mascot.wake(animated: true)
        react(patFlip ? .celebrate : .wave)
        if let said = patStreak.note(at: now) {
            emote(said)
            // Patted on and on, it has had enough.
            if said == .anger { host.mascot.show(.angry, for: 1.2) }
        }
        patted?()
        if NotchSupport.usesHapticFeedback() {
            NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
        }
        guard now - Self.lastPatCounted > NotchMascotGrowth.petInterval else { return }
        Self.lastPatCounted = now
        let gained = NotchMascotBondStore.shared.record(.petted, for: look.style)
        host.mascot.showPetted(gained: gained)
    }

    /// Down hard enough to see stars: a curse and a dizzy face as it lands,
    /// and the dizzy spell once it comes to rest.
    func landDizzy() {
        isDizzy = true
        host?.mascot.daze(for: 1)
        emote(.curse)
    }
    func stumbleDizzy() {
        cancelDizzy()
        isDizzy = true
        // Spiral eyes and stars round its head for the whole spell.
        host?.mascot.daze(for: 2.4)
        if NotchSupport.usesHapticFeedback() {
            NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
        }
        let start = CACurrentMediaTime()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(35))
        timer.setEventHandler { [weak self] in
            guard let self, self.isOut, self.isDizzy else {
                timer.cancel()
                return
            }
            let elapsed = CACurrentMediaTime() - start
            if elapsed >= 2.4 {
                timer.cancel()
                self.dizzyTimer = nil
                self.recoverFromDizzy()
                return
            }
            let decay = CGFloat(max(0, 1 - elapsed / 2.4))
            let wobble = sin(elapsed * 14) * 0.28 * decay
            self.host?.mascot.lean(wobble)
        }
        dizzyTimer = timer
        timer.resume()
    }

    private func recoverFromDizzy() {
        guard isDizzy else { return }
        isDizzy = false
        host?.mascot.lean(0)
        host?.mascot.wake(animated: true)
        react(.relax)
        planNext(after: 1.5)
    }

    func cancelDizzy() {
        dizzyTimer?.cancel()
        dizzyTimer = nil
        isDizzy = false
    }

    func menu() -> NSMenu {
        if let guest = guestMenu?() { return guest }
        let text = FeatureStrings.notchMascotDesktop(L10n.shared.language)
        let menu = NSMenu()
        let shop = NSMenuItem(title: FeatureStrings.notchMascotShop(L10n.shared.language).title + "…",
                              action: #selector(menuShop), keyEquivalent: "")
        shop.target = self
        shop.image = NSImage(systemSymbolName: "bag", accessibilityDescription: nil)
        menu.addItem(shop)
        menu.addItem(gamesItem())
        if let fusion = fusionMenu?() { menu.addItem(fusion) }
        let alarmText = FeatureStrings.notchMascotAlarms(L10n.shared.language)
        let alarms = NSMenuItem(title: alarmText.alarmsMenu, action: #selector(menuAlarms), keyEquivalent: "")
        alarms.target = self
        alarms.image = NSImage(systemSymbolName: "alarm", accessibilityDescription: nil)
        menu.addItem(alarms)
        if NotchService.shared.mascotAlarmCast?.gang.hasGuests == true {
            let home = NSMenuItem(title: alarmText.everyoneHome, action: #selector(menuEveryoneHome), keyEquivalent: "")
            home.target = self
            home.image = NSImage(systemSymbolName: "light.beacon.max", accessibilityDescription: nil)
            menu.addItem(home)
        }
        menu.addItem(.separator())
        let home = NSMenuItem(title: text.goHome, action: #selector(menuGoHome), keyEquivalent: "")
        home.target = self
        menu.addItem(home)
        let stay = NSMenuItem(title: text.stayPut, action: #selector(menuStayPut), keyEquivalent: "")
        stay.target = self
        stay.state = staysPut ? .on : .off
        menu.addItem(stay)
        menu.addItem(.separator())
        let settings = NSMenuItem(title: text.settings, action: #selector(menuSettings), keyEquivalent: "")
        settings.target = self
        menu.addItem(settings)
        return menu
    }

    /// The games to play with it, under "Play".
    private func gamesItem() -> NSMenuItem {
        let games = FeatureStrings.notchMascotGames(L10n.shared.language)
        let item = NSMenuItem(title: games.play, action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: "gamecontroller", accessibilityDescription: nil)
        let menu = NSMenu()
        let roshambo = NSMenuItem(title: games.roshambo, action: nil, keyEquivalent: "")
        roshambo.image = NSImage(systemSymbolName: "hand.raised", accessibilityDescription: nil)
        let picks = NSMenu()
        for (choice, title, symbol) in [(NotchMascotRoshambo.rock, games.rock, "circle.fill"),
                                        (.paper, games.paper, "doc"), (.scissors, games.scissors, "scissors")] {
            let pick = NSMenuItem(title: title, action: #selector(menuRoshambo(_:)), keyEquivalent: "")
            pick.target = self
            pick.representedObject = choice.rawValue
            pick.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            picks.addItem(pick)
        }
        roshambo.submenu = picks
        menu.addItem(roshambo)
        for (title, action, symbol) in [(games.laser, #selector(menuLaser), "light.max"),
                                        (games.fishing, #selector(menuFishing), "fish"),
                                        (games.hideAndSeek, #selector(menuHideAndSeek), "eye.slash")] {
            let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
            entry.target = self
            entry.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            menu.addItem(entry)
        }
        menu.addItem(.separator())
        yardGameItems().forEach(menu.addItem)
        item.submenu = menu
        return item
    }
    @objc private func menuGoHome() { goHome() }

    @objc private func menuStayPut() {
        staysPut.toggle()
        if staysPut { endTrip(arrived: false) }
        if staysPut, isWalking {
            setRun(nil)
            mode = .standing
            planNext(after: 4)
        }
    }

    @objc private func menuSettings() { openSettings?() }

    @objc private func menuShop() { openShop?() }
    @objc private func menuAlarms() { NotchMascotAlarmSign.shared.open(heldBy: self) }
    @objc private func menuEveryoneHome() { NotchService.shared.mascotAlarmCast?.gang.sendEveryoneHome(from: self) }


    func installMonitors() {
        NotchMascotPointerHub.add(self)
        screenObserver = screenObserver ?? NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            self?.screensChanged()
        }
        appObserver = appObserver ?? NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            self?.appCameToFront(bundleID: app?.bundleIdentifier, pid: app?.processIdentifier)
        }
        updateWindowWatch()
    }

    func removeMonitors() {
        NotchMascotPointerHub.remove(self)
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        if let appObserver { NSWorkspace.shared.notificationCenter.removeObserver(appObserver) }
        appObserver = nil
        watchTimer?.cancel(); watchTimer = nil
        watchInterval = 0
        buttonHeld = false
    }

    func buttonChanged(held: Bool) {
        guard buttonHeld != held else { return }
        buttonHeld = held
        updateWindowWatch()
    }

    /// Its eyes go to a pointer that comes near, and it takes clicks only
    /// where its body is, so the space around it stays the desktop's.
    func pointerMoved(_ point: CGPoint) {
        guard isOut, let panel, let host else { return }
        let figure = shownFigureFrame.insetBy(dx: -4, dy: -4)
        // A yard game that takes every click keeps it out of the pointer's way.
        let over = figure.contains(point) && yardPlay?.ownsClicks != true && !fusedAway
        // Mid-play it still takes a grab, which ends the play (see `pressBegan`).
        if panel.ignoresMouseEvents == over { panel.ignoresMouseEvents = !over }
        guard !inPlay, !isHoming, mode != .held else { return }
        let near = hypot(point.x - figure.midX, point.y - figure.midY) < 320
        trackTickles(at: point)
        // Hiding behind a window, it pops out when the pointer comes close.
        if peekWork != nil, hypot(point.x - figure.midX, point.y - figure.maxY) < 150 {
            peekWork?.cancel(); peekWork = nil
            popOut(surprised: true)
        }
        if near {
            watching = true
            host.attend(toScreenPoint: point)
        } else if watching {
            watching = false
            host.mascot.lookAhead(after: 0.4)
        }
    }

    /// The pointer moving over it, which the monitors may not hear while
    /// the app is in the background.
    func pointerMovedOver(_ point: CGPoint) { pointerMoved(point) }
    func screensChanged() {
        guard isOut else { return }
        // A display that went away takes it back to the island.
        // Brought onto the nearest screen first: a window on none gets no
        // frames, and its way home would never play.
        if !NSScreen.screens.contains(where: { $0.frame.contains(body.position) }) {
            body.position = keptOnScreen(body.position)
            place()
            goHome()
            return
        }
        if mode == .standing {
            body.airborne = true
            mode = .flying
            resumeTicking()
        }
    }
}
