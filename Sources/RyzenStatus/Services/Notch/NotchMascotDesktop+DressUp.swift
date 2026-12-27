// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import QuartzCore

/// Dress-up play.
extension NotchMascotDesktop {
    /// Standing about with nothing to do, now and then it digs into
    /// everything it owns and puts on whatever it feels like for a while,
    /// then goes back to what its person picked. True when it dressed up.
    func maybePlayDressUp() -> Bool {
        guard UserDefaults.standard.bool(forKey: DefaultsKey.notchMascotDressUp),
              look.style.takesAccessory,
              dressUpItem == nil, !isDozing,
              NotchMascotDressUp.shouldStart(sinceLastDig: CACurrentMediaTime() - lastDressUp,
                                             random: Double.random(in: 0..<1)),
              let item = NotchMascotDressUp.pick(current: look.accessory,
                                                 level: NotchMascotBondStore.shared.shownLevel(for: look.style),
                                                 owns: { [style = look.style] in NotchMascotShop.owns($0, by: style) },
                                                 random: Double.random(in: 0..<1))
        else { return false }
        lastDressUp = CACurrentMediaTime()
        dressUpItem = item
        configure(look: baseLook, mood: mood)
        react(.perk)
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.dressUpItem != nil else { return }
            self.endDressUp()
        }
        dressUpWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + NotchMascotDressUp.duration(random: Double.random(in: 0..<1)),
                                      execute: work)
        planNext(after: NotchMascotReaction.perk.length + 2)
        return true
    }

    /// Back to what was chosen for it. Redraws only while it is still out.
    func endDressUp() {
        dressUpWork?.cancel(); dressUpWork = nil
        guard dressUpItem != nil else { return }
        dressUpItem = nil
        if isOut { configure(look: baseLook, mood: mood) }
    }

    /// Something was just bought for it: it puts it on at once, shows it
    /// off with the trick the thing plays, under a shower of coins and a
    /// "new" marker, and keeps it on a while before going back to what its
    /// person picked. The reward for a purchase, seen the moment it is made.
    func showOff(_ item: NotchMascotAccessory) {
        guard isOut, !isHoming, look.style.takesAccessory else { return }
        if inPlay { interrupted?() }
        cancelItemUse()
        endDressUp()
        hideWork?.cancel(); hideWork = nil
        itemHidden = false
        dressUpItem = item
        lastDressUp = CACurrentMediaTime()
        configure(look: baseLook, mood: mood)
        react(.celebrate)
        sound(.chime, pan: soundPan)
        if let canvas = itemCanvas() {
            NotchMascotPlayEffects.burst(.coins, in: canvas, at: onItemCanvas(head), size: size * 0.9,
                                         energy: NotchMascotPlay.Energy(red: 1, green: 0.85, blue: 0.3))
            NotchMascotPlayEffects.arcadeMarker(FeatureStrings.notchMascotCraft(L10n.shared.language).newThing.uppercased(),
                                                in: canvas, at: onItemCanvas(CGPoint(x: head.x, y: head.y + size * 0.45)),
                                                cell: max(1.6, size * 0.05))
        }
        if let use = NotchMascotItemUse.of(item, style: look.style) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
                guard let self, self.dressUpItem == item else { return }
                self.useItem(use)
            }
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.dressUpItem == item else { return }
            self.endDressUp()
        }
        dressUpWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 40, execute: work)
    }

    /// Ends any dress-up play at once when its person picks its item in Settings.
    func wearChosenAccessory() {
        endDressUp()
        hideWork?.cancel(); hideWork = nil
        if itemHidden {
            itemHidden = false
            if isOut { configure(look: baseLook, mood: mood) }
        }
    }
}
