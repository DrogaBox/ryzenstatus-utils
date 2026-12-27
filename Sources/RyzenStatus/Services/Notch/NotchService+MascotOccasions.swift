// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit

/// What it wears and celebrates: accessories, occasions, alarms.
extension NotchService {
    /// Ends any dress-up play on the desktop when the companion's item is picked in Settings.
    func pickMascotAccessory() {
        mascotDesktop.wearChosenAccessory()
        if UserDefaults.standard.string(forKey: DefaultsKey.notchMascotFriendAccessory)?.isEmpty ?? true {
            mascotFriend.wearChosenAccessory()
        }
    }

    /// Something was bought for the figure `style`: a reward seen at once.
    /// Out on the desktop it puts the thing on and shows it off; resting in
    /// the island the companion plays the thing's trick where it sits; and
    /// a notice says what was bought and for whom.
    func celebrateMascotPurchase(_ item: NotchMascotAccessory, for style: NotchMascotStyle) {
        let life = FeatureStrings.notchMascotLife(L10n.shared.language)
        let who = style == NotchMascotShop.activeStyle() && !NotchMascotBondStore.shared.displayName.isEmpty
            ? NotchMascotBondStore.shared.displayName : NotchMascotFusionDirector.name(of: style)
        if let one = mascotGang.member(of: style) {
            one.showOff(item)
        } else if style == NotchMascotShop.activeStyle(), !mascotIslandPlaying, mascotItemUseFits,
                  let use = NotchMascotItemUse.of(item, style: style) {
            var score = NotchMascotIslandPlay.Score(byLeader: true)
            score.act(0, starter: .celebrate)
            score.burst(0.1, .coins, onStarter: true)
            score.marker(0.3, FeatureStrings.notchMascotCraft(L10n.shared.language).newThing.uppercased(), onStarter: true)
            score.append(NotchMascotIslandPlay.Score(byLeader: true, beats: use.islandBeats(byLeader: true)), after: 1.2)
            lastMascotItemUse = CACurrentMediaTime()
            startMascotIslandPlay(NotchMascotIslandPlay(kind: .item(item), beats: score.beats), solo: true)
        }
        let shown = show(NotchNotice(event: .companion, title: life.unlockedAccessory(life.name(of: item)), detail: who,
                                     symbol: "bag.fill", mascot: .celebrate))
        if !shown { reactMascot(.celebrate, countsAsMoment: false) }
    }

    /// Settings asks it to try what it wears: out on the desktop, it does
    /// its own thing with it there. True when it did.
    @discardableResult
    func useMascotItemOnDesktop() -> Bool {
        guard mascotDesktop.isOut else { return false }
        mascotDesktop.wearChosenAccessory()
        guard let use = NotchMascotItemUse.of(mascotDesktop.playLook.accessory, style: mascotDesktop.playLook.style)
        else { return false }
        mascotDesktop.useItem(use)
        return true
    }

    /// The Mac or the calendar brought `occasion`: the companion shows it out
    /// on the desktop or resting in the island, or as soon as it can.
    func playMascotOccasion(_ occasion: NotchMascotOccasion) {
        guard NotchMascotSupport.reacts() else { return }
        if tryMascotOccasion(occasion) {
            pendingMascotOccasion = nil
        } else {
            pendingMascotOccasion = (occasion, CACurrentMediaTime() + 120)
        }
    }
    func tryMascotOccasion(_ occasion: NotchMascotOccasion) -> Bool {
        // Out on the desktop in Low Power Mode it does nothing of its own:
        // the moment waits, as it does while the companion is busy.
        if mascotOnDesktop { return !ProcessInfo.processInfo.isLowPowerModeEnabled && mascotDesktop.show(occasion) }
        guard !mascotIslandPlaying, mascotItemUseFits else { return false }
        startMascotIslandPlay(NotchMascotIslandPlay(kind: .occasion(occasion), beats: occasion.islandBeats(byLeader: true)),
                              solo: true)
        return true
    }
    /// On the island's slow tick: a waiting occasion, the day's own once a
    /// day, and fireworks as a new year starts.
    func checkMascotOccasions() {
        if let pending = pendingMascotOccasion {
            if CACurrentMediaTime() > pending.until || tryMascotOccasion(pending.occasion) { pendingMascotOccasion = nil }
        }
        guard NotchMascotSupport.reacts() else { return }
        let defaults = UserDefaults.standard
        let now = Date()
        let key = NotchMascotSpecialDays.key(for: now)
        guard defaults.string(forKey: DefaultsKey.notchMascotDayShown) != key else { return }
        if NotchMascotSpecialDays.isNewYearMidnight(now) {
            defaults.set(key, forKey: DefaultsKey.notchMascotDayShown)
            mascotMidnightFireworks()
            return
        }
        let birthday = NotchMascotSpecialDays.birthday(from: defaults.string(forKey: DefaultsKey.notchMascotBirthday))
        guard let day = NotchMascotSpecialDays.moment(on: now, birthday: birthday), tryMascotOccasion(day) else { return }
        defaults.set(key, forKey: DefaultsKey.notchMascotDayShown)
    }
    /// The new year comes in: fireworks over the screen, the companion
    /// cheering where it is.
    private func mascotMidnightFireworks() {
        if mascotOnDesktop, !ProcessInfo.processInfo.isLowPowerModeEnabled, mascotDesktop.show(.newYear) { return }
        if let screen = NSScreen.main, let canvas = mascotFireworks.layer(over: screen) {
            NotchMascotOccasionArt.fireworks(in: canvas, area: CGRect(origin: .zero, size: screen.frame.size), duration: 10)
            mascotFireworksWork.forEach { $0.cancel() }
            let sky = NotchMascotSoundMap.pan(screenX: screen.frame.midX, across: NSScreen.screens.map(\.frame))
            mascotFireworksWork = stride(from: 0.4, to: 9.5, by: 0.8).map { at in
                let pan = NotchMascotSoundMap.pan(Float.random(in: -0.8...0.8), about: sky)
                let work = DispatchWorkItem { NotchMascotSound.play(.boom, pan: pan) }
                DispatchQueue.main.asyncAfter(deadline: .now() + at, execute: work)
                return work
            }
            let close = DispatchWorkItem { [weak self] in
                self?.mascotFireworks.close()
                self?.mascotFireworksWork.removeAll()
            }
            mascotFireworksWork.append(close)
            DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: close)
        }
        _ = tryMascotOccasion(.newYear)
    }
    /// The hollow voice: the companion comes out and shows the next of the
    /// Mac's and the calendar's moments, whatever the Mac and the date are.
    func previewMascotOccasion() {
        guard NotchMascotSupport.isEnabled() else { return }
        let all = NotchMascotOccasion.allCases
        let occasion = all[nextPreviewedOccasion % all.count]
        nextPreviewedOccasion += 1
        let wasOut = mascotOnDesktop
        if !wasOut { beginMascotDesktop(grabbedAt: nil) }
        DispatchQueue.main.asyncAfter(deadline: .now() + (wasOut ? 0.4 : 2.8)) { [weak self] in
            guard let self, self.mascotOnDesktop else { return }
            self.mascotDesktop.show(occasion)
        }
    }
    /// Settings asks it to say hello now: a stroll where it rests or over
    /// what the closed island shows, or a glad hop where the open island
    /// keeps it. False when the island has no room for it at the moment.
    @discardableResult
    func greetMascot() -> Bool {
        guard NotchMascotSupport.isEnabled(), mascotVisit == nil else { return false }
        if mascotResidentShows {
            mascotReaction = NotchMascotReactionEvent(id: UUID(), reaction: .celebrate, start: CACurrentMediaTime())
            return true
        }
        guard canHostMascotVisit() else { return false }
        nextMascotVisitWork?.cancel()
        beginMascotVisit(greeting: .wink, asked: true)
        return mascotVisit != nil
    }

    /// The companion and everyone out with it, for an alarm or for sending
    /// the guests home; nil while the island is stopped or the companion off.
    var mascotAlarmCast: (lead: NotchMascotDesktop, gang: NotchMascotGang)? {
        guard running, panel != nil, NotchMascotSupport.isEnabled() else { return nil }
        return (mascotDesktop, mascotGang)
    }

    /// Brings the companion out onto the desktop on its own, as an alarm
    /// does; false when it may not go there.
    @discardableResult
    func bringMascotOutForAlarm() -> Bool {
        guard mascotAlarmCast != nil, NotchMascotSupport.roamsDesktop() else { return false }
        if !mascotOnDesktop { beginMascotDesktop(grabbedAt: nil) }
        return mascotOnDesktop
    }

    /// Where the companion rests in the closed island, its centre on screen
    /// and its size, and the top of that screen; nil while it is out or the
    /// island is stopped.
    var mascotAlarmRest: (center: CGPoint, size: CGFloat, screenTop: CGFloat)? {
        guard mascotAlarmCast != nil, !mascotOnDesktop else { return nil }
        let rest = mascotRestScreenPoint
        return (rest.center, rest.size, geometry.screen.maxY)
    }
}
