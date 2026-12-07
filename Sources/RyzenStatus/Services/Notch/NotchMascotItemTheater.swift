// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import CoreGraphics
import Foundation

/// The theater. Each of the sixteen has its price in the shop, what it
/// does to the companion all the while it is worn (a slow dramatic step
/// behind the phantom's mask, a wobbly rush on the unicycle, a heavy gait
/// under the gramophone), a little show it puts on now and then, and for
/// some figures a show of their own: the white rabbit climbs out of its own
/// hat, the ghost is at home behind the phantom's mask, the danseur takes
/// the spotlight as his due. Some things draw visitors in. Pure data, so
/// every rule is tested without a window.
extension NotchMascotAccessory {
    /// How rare the theater's things are in the shop; nil for everything
    /// else, which keeps the rarity it always had.
    static func theaterRarity(_ item: NotchMascotAccessory) -> NotchMascotRarity? {
        switch item {
        case .clapperboard, .tomato, .roseBouquet, .conductorBaton, .metronome, .castanets:
            return .common
        case .spotlight, .dramaMasks, .fogMachine, .operaGlasses, .unicycle:
            return .uncommon
        case .marionette, .magicHat, .thunderSheet, .gramophone:
            return .rare
        case .phantomMask:
            return .legendary
        default:
            return nil
        }
    }
}

extension NotchMascotItemTrait {
    // swiftlint:disable:next cyclomatic_complexity
    static func theater(_ item: NotchMascotAccessory) -> NotchMascotItemTrait? {
        switch item {
        // Always in its own light.
        case .spotlight: return .init(face: .starstruck, trail: .stars)
        case .clapperboard: return .init(gait: 1.05, face: .determined)
        // The face it keeps is whichever mask is turned out: it laughs one
        // step and weeps the next.
        case .dramaMasks: return .init(gait: 0.95, face: .happy, trail: .drops)
        case .tomato: return .init(face: .mischievous, trail: .drops)
        case .roseBouquet: return .init(gait: 0.95, face: .love, trail: .petals)
        case .conductorBaton: return .init(gait: 1.05, face: .determined, trail: .notes)
        // Tick, tock: a slow and even step, never a beat out.
        case .metronome: return .init(gait: 0.8, face: .thinking)
        case .marionette: return .init(gait: 0.95, hop: 1.1, face: .mischievous)
        case .magicHat: return .init(face: .smug, trail: .stars)
        // It walks slowly in its own cloud.
        case .fogMachine: return .init(gait: 0.8, trail: .dust)
        case .thunderSheet: return .init(gait: 0.95, face: .alert, trail: .sparks)
        // Quick, springy feet, as if every step were a stamp.
        case .castanets: return .init(gait: 1.2, hop: 1.15, trail: .notes)
        case .operaGlasses: return .init(gait: 0.9, face: .searching)
        // A horn and a crank are no light thing to carry.
        case .gramophone: return .init(gait: 0.8, face: .happy, trail: .notes)
        // One wheel: fast, wobbly, and every jump a high one.
        case .unicycle: return .init(gait: 1.35, hop: 1.3, trail: .dust)
        // A slow, sweeping step, with a cape that is not there.
        case .phantomMask: return .init(gait: 0.75, face: .smug, trail: .petals)
        default: return nil
        }
    }
}

extension NotchMascotItemUse {
    // swiftlint:disable:next cyclomatic_complexity function_body_length
    /// The theater's things, each with its own little show. `random`
    /// decides what luck brings: a clean take or a blooper, a catch or a
    /// tomato on its own head, what comes out of the hat this time.
    static func theaterUse(_ item: NotchMascotAccessory,
                           random: () -> Double = { Double.random(in: 0..<1) }) -> NotchMascotItemUse? {
        switch item {
        case .spotlight:
            // The beam sweeps the stage, looks for its star, finds it, and it bows.
            return .init([(0, .react(.lookAround)), (0.4, .sparks), (1.0, .symbol("✦", .white, count: 2)),
                          (1.6, .react(.flash)), (1.8, .marker("STAR!")), (2.0, .move(.bow)),
                          (2.8, .face(.starstruck, 1.4))])
        case .clapperboard:
            // Take one, action. Now and then it trips on its first step and it is a blooper.
            let slate: [(TimeInterval, NotchMascotItemAction)] = [
                (0, .face(.determined, 1.0)), (0.3, .marker("TAKE1")), (1.1, .marker("CLACK")),
                (1.2, .marker("ACTION!"))]
            if random() < 0.25 {
                return .init(slate + [(1.6, .move(.slip)), (2.2, .marker("CUT!")), (2.3, .face(.embarrassed, 1.6)),
                                      (2.6, .emote(.curse))])
            }
            return .init(slate + [(1.6, .move(.strut)), (3.2, .marker("PRINT!")), (3.3, .face(.smug, 1.4))])
        case .dramaMasks:
            // It laughs, it weeps, it laughs again, and cannot say which it means.
            return .init([(0, .face(.happy, 0.8)), (0.2, .marker("HAHA")), (0.9, .face(.crying, 0.8)),
                          (1.0, .symbol("•", .blue, count: 3)), (1.8, .face(.happy, 0.8)), (1.9, .marker("HAHA")),
                          (2.8, .emote(.question))])
        case .tomato:
            // Up and caught, up and caught, and now and then right on its head.
            if random() < 0.25 {
                return .init([(0, .face(.mischievous, 1.0)), (0.2, .juggle(.ball)), (1.0, .juggle(.ball)),
                              (1.8, .marker("SPLAT")), (1.9, .symbol("•", .pink, count: 4)), (2.0, .react(.surprised)),
                              (2.2, .face(.disgusted, 1.6))])
            }
            return .init([(0, .face(.mischievous, 1.0)), (0.2, .juggle(.ball)), (1.0, .juggle(.ball)),
                          (1.8, .juggle(.ball)), (2.6, .marker("BRAVO")), (2.8, .face(.smug, 1.4))])
        case .roseBouquet:
            // A deep sniff of the roses, a sneeze, and petals everywhere.
            return .init([(0, .react(.love)), (0.4, .symbol("♥", .pink, count: 1)), (1.2, .marker("AH...")),
                          (1.6, .marker("ACHOO!")), (1.6, .symbol("✿", .pink, count: 4)), (1.7, .move(.hop)),
                          (2.4, .face(.embarrassed, 1.4))])
        case .conductorBaton:
            // Softly, a little louder, louder still, and the crescendo lifts it off its feet.
            return .init([(0, .react(.hush)), (0.3, .symbol("♪", .white, count: 1)), (1.0, .symbol("♪", .gold, count: 2)),
                          (1.8, .marker("FORTE")), (1.9, .symbol("♪", .gold, count: 3)), (2.4, .move(.highJump)),
                          (3.6, .move(.bow)), (3.8, .face(.smug, 1.4))])
        case .metronome:
            // Tick, tock, tick, tock, and its eyes close on the beat.
            return .init([(0, .face(.thinking, 1.0)), (0.3, .marker("TICK")), (1.0, .marker("TOCK")),
                          (1.7, .marker("TICK")), (2.0, .face(.sleepy, 1.0)), (2.4, .marker("TOCK")),
                          (3.0, .doze(4))])
        case .marionette:
            // The puppet copies its every move, and then it finds itself copying the puppet.
            return .init([(0, .react(.peek)), (0.3, .move(.hop)), (1.3, .marker("COPY")), (1.6, .move(.spin)),
                          (2.8, .emote(.question)), (3.0, .move(.shiver)), (3.2, .marker("WHO?")),
                          (3.4, .face(.confused, 1.4))])
        case .magicHat:
            // A tap of the hat and out comes a rabbit, mostly; now and then a
            // dove, and once in a while nothing but smoke.
            let roll = random()
            let trick: [(TimeInterval, NotchMascotItemAction)] = [
                (0, .face(.smug, 1.0)), (0.3, .marker("ABRA")), (0.9, .marker("CADABRA")), (1.4, .burst(.magic))]
            let outcome: [(TimeInterval, NotchMascotItemAction)]
            if roll < 0.6 {
                outcome = [(1.6, .marker("BOING")), (1.7, .move(.hop)), (1.8, .symbol("♥", .white, count: 1)),
                           (2.4, .react(.celebrate))]
            } else if roll < 0.9 {
                outcome = [(1.6, .marker("COO")), (1.7, .burst(.sparkles)), (1.8, .symbol("~", .white, count: 2)),
                           (2.2, .face(.starstruck, 1.4))]
            } else {
                outcome = [(1.6, .burst(.smoke)), (1.8, .emote(.ellipsis)), (2.2, .face(.embarrassed, 1.4))]
            }
            return .init(trick + outcome)
        case .fogMachine:
            // The fog rolls in, it is lost in its own cloud, and it gropes its way out.
            return .init([(0, .react(.ready)), (0.2, .marker("PSSHHH")), (0.4, .burst(.smoke)),
                          (0.8, .symbol("☁", .white, count: 3)), (1.4, .hide(3)), (1.6, .move(.sneak)),
                          (3.2, .emote(.question)), (3.4, .face(.confused, 1.4))])
        case .thunderSheet:
            // A shake of the sheet, a peal of thunder, and the one holding it jumps out of its skin.
            return .init([(0, .face(.mischievous, 0.6)), (0.3, .move(.shiver)), (0.5, .marker("KRAKOOM")),
                          (0.6, .face(.terrified, 1.2)), (0.6, .move(.highJump)), (2.0, .move(.shiver)),
                          (2.8, .emote(.exclaim))])
        case .castanets:
            // Clack clack, a stamp, a twirl and an OLE.
            return .init([(0, .react(.groove)), (0.2, .marker("CLACK")), (0.5, .move(.stomp)),
                          (1.0, .symbol("♪", .gold, count: 2)), (1.7, .move(.spin)), (2.9, .marker("OLE!")),
                          (3.0, .face(.smug, 1.4))])
        case .operaGlasses:
            // It looks far, farther, over the whole house, and finds the pointer.
            return .init([(0, .face(.searching, 1.4)), (0.3, .react(.lookAround)), (1.6, .emote(.ellipsis)),
                          (2.2, .symbol("!", .gold, count: 1)), (2.3, .marker("THERE!")), (2.4, .react(.perk)),
                          (2.8, .react(.wave))])
        case .gramophone:
            // Wound up, a crackle, and a tune it sways along to.
            return .init([(0, .react(.ready)), (0.2, .marker("CRANK")), (0.8, .marker("CRACKLE")),
                          (1.4, .symbol("♪", .gold, count: 3)), (1.6, .react(.groove)), (2.6, .move(.spin)),
                          (3.8, .face(.happy, 1.4))])
        case .unicycle:
            // It wobbles, nearly falls, and saves it; now and then it does not.
            let wobble: [(TimeInterval, NotchMascotItemAction)] = [
                (0, .face(.determined, 1.0)), (0.2, .move(.shiver)), (1.1, .marker("WHOA")), (1.2, .move(.shiver))]
            if random() < 0.2 {
                return .init(wobble + [(2.1, .move(.slip)), (2.4, .marker("OOF")), (2.5, .burst(.smoke)),
                                       (2.7, .face(.dizzy, 1.4))])
            }
            return .init(wobble + [(2.1, .move(.highJump)), (3.4, .marker("TA-DA")), (3.5, .face(.smug, 1.4))])
        case .phantomMask:
            // It swirls a cape that is not there, is gone a beat, and is back somewhere else.
            return .init([(0, .face(.smug, 1.0)), (0.3, .move(.spin)), (1.4, .burst(.smoke)), (1.5, .hide(2)),
                          (1.6, .marker("FWOOSH")), (2.2, .move(.float)), (3.6, .symbol("♪", .purple, count: 2)),
                          (3.8, .face(.mischievous, 1.4))])
        default:
            return nil
        }
    }
}

extension NotchMascotItemTwists {
    // swiftlint:disable:next function_body_length
    /// The figures with a way of their own with a thing from the theater.
    static let theaterTable: [(pair: Pair, steps: [(TimeInterval, NotchMascotItemAction)])] = [
        // The white rabbit taps the hat, and what comes out is the white rabbit.
        (Pair(style: .whiteRabbit, item: .magicHat),
         [(0, .face(.smug, 1.0)), (0.3, .marker("ABRA")), (0.8, .burst(.magic)), (1.0, .hide(3)), (1.4, .emote(.question)),
          (2.0, .move(.highJump)), (3.2, .marker("ME!")), (3.4, .face(.starstruck, 1.4))]),
        // The ghost behind the phantom's mask: it really does vanish, and sings from nowhere.
        (Pair(style: .ghost, item: .phantomMask),
         [(0, .react(.hush)), (0.3, .move(.float)), (1.4, .burst(.smoke)), (1.5, .hide(4)),
          (1.8, .symbol("♪", .purple, count: 3)), (2.4, .marker("OOOOH")), (3.0, .face(.mischievous, 1.6))]),
        // The danseur steps into the light, and the light follows him through a grand jeté.
        (Pair(style: .danseur, item: .spotlight),
         [(0, .react(.ready)), (0.3, .sparks), (0.6, .move(.highJump)), (1.9, .move(.spin)), (3.0, .move(.bow)),
          (3.2, .marker("BRAVO!")), (3.3, .burst(.confetti))]),
        // The ballerina takes her curtain call with the roses, and throws one back.
        (Pair(style: .ballerina, item: .roseBouquet),
         [(0, .move(.bow)), (0.8, .symbol("✿", .pink, count: 3)), (1.1, .fling(.flower, back: false)),
          (2.0, .marker("ENCORE")), (2.2, .react(.love)), (2.4, .face(.smug, 1.4))]),
        // The cat sees the marionette's strings, and that is the end of the show.
        (Pair(style: .cat, item: .marionette),
         [(0, .face(.mischievous, 1.0)), (0.3, .move(.sneak)), (1.8, .move(.highJump)), (2.0, .marker("SWAT")),
          (2.3, .move(.spin)), (3.4, .marker("TANGLED")), (3.5, .face(.embarrassed, 1.6))]),
        // The robot syncs its clock to the metronome, and keeps the beat for ever.
        (Pair(style: .robot, item: .metronome),
         [(0, .react(.ready)), (0.3, .marker("TICK")), (0.8, .marker("TOCK")), (1.2, .marker("SYNC")),
          (1.4, .move(.stomp)), (2.5, .move(.stomp)), (3.6, .face(.determined, 1.4)), (3.8, .marker("120BPM"))]),
        // The contemporary dancer wears both masks at once, and dances the two of them.
        (Pair(style: .contemporary, item: .dramaMasks),
         [(0, .face(.happy, 0.8)), (0.2, .move(.spin)), (1.3, .face(.crying, 0.8)), (1.4, .move(.slip)),
          (2.6, .move(.float)), (3.9, .marker("CATHARSIS")), (4.0, .face(.starstruck, 1.4))]),
        // The penguin on one wheel: it never wobbles at all, and slides off on its belly.
        (Pair(style: .penguin, item: .unicycle),
         [(0, .react(.perk)), (0.2, .move(.charge)), (1.7, .marker("LOOK!")), (1.9, .move(.slip)),
          (2.6, .symbol("❄", .white, count: 2)), (3.4, .face(.smug, 1.4))]),
        // The dragon is handed the fog machine, and makes fog of its own, hotter.
        (Pair(style: .dragon, item: .fogMachine),
         [(0, .face(.greedy, 1.0)), (0.3, .marker("PSSHHH")), (0.5, .burst(.smoke)), (1.0, .fling(.fireball, back: false)),
          (1.9, .burst(.smoke)), (2.0, .marker("STEAM")), (2.2, .face(.smug, 1.4))]),
    ]
}

extension NotchMascotItemSignature {
    // swiftlint:disable:next cyclomatic_complexity
    /// The theater in a combo: a beam, a clack, a mask flipped, a splat, a
    /// rose, a downbeat, a tick, a string pulled, a rabbit, a cloud, a peal,
    /// a stamp, a far look, a tune, a wobble and a cape swirled.
    static func theater(_ item: NotchMascotAccessory) -> NotchMascotItemSignature? {
        switch item {
        case .spotlight: return .init(.strut, .star, .sparkles, .flash)
        case .clapperboard: return .init(.stomp, .star, .confetti, .ready)
        case .dramaMasks: return .init(.spin, .heart, .magic, .confused)
        case .tomato: return .init(.charge, .goo, .smoke, .surprised)
        case .roseBouquet: return .init(.bow, .flower, .hearts, .love)
        case .conductorBaton: return .init(.strut, .note, .sparkles, .groove)
        case .metronome: return .init(.sneak, .spiral, .magic, .yawn)
        case .marionette: return .init(.shiver, .star, .magic, .peek)
        case .magicHat: return .init(.highJump, .flower, .magic, .surprised)
        case .fogMachine: return .init(.sneak, .tornado, .smoke, .lookAround)
        case .thunderSheet: return .init(.shiver, .bolt, .smoke, .panic)
        case .castanets: return .init(.stomp, .note, .confetti, .celebrate)
        case .operaGlasses: return .init(.sneak, .star, .sparkles, .peek)
        case .gramophone: return .init(.spin, .note, .confetti, .groove)
        case .unicycle: return .init(.slip, .ball, .smoke, .sweat)
        case .phantomMask: return .init(.float, .flower, .magic, .hush)
        default: return nil
        }
    }
}

extension NotchMascotEncounters {
    /// What the theater draws in: a spotlight the fireflies, roses an
    /// admirer and the butterflies, a hat the box and the mimic, fog and the
    /// phantom's mask the ghost, the thunder sheet the rain, opera glasses
    /// the stars and the magpie, a tomato the trash can.
    static func theaterLured(_ item: NotchMascotAccessory) -> Set<NotchMascotEncounter> {
        switch item {
        case .spotlight: return [.fireflies]
        case .roseBouquet: return [.secretAdmirer, .butterflies]
        case .magicHat: return [.cardboardBox, .mimic]
        case .fogMachine, .phantomMask: return [.ghost]
        case .thunderSheet: return [.rainShower]
        case .operaGlasses: return [.shootingStar, .magpie]
        case .tomato: return [.trashCan]
        default: return []
        }
    }
}
