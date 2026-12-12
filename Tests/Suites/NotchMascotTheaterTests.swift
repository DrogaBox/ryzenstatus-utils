// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import CoreGraphics
import Foundation

/// The theater: sixteen things drawn, named in every language, priced and
/// sold, each worn its own way, used on its own, taken their own way by some
/// figures, making combos, luring rare sights, and each throwing or taking a
/// stimulus in a chain.
enum NotchMascotTheaterTests {
    static func run(_ suite: TestSuite) {
        catalog(suite)
        words(suite)
        drawings(suite)
        shop(suite)
        uses(suite)
        combos(suite)
        chainRoles(suite)
    }

    private static let items = NotchMascotAccessory.theaterItems

    /// Every letter is in the arcade font: a glyph is 4 cells, a space 2.
    private static func drawable(_ text: String) -> Bool {
        let spaces = text.filter { $0 == " " }.count
        return !text.isEmpty && NotchMascotRPGShapes.cells(of: text) == (text.count - spaces) * 4 + spaces * 2 - 1
    }

    private static func markers(_ steps: [NotchMascotItemUse.Step]) -> [String] {
        steps.compactMap { step -> String? in
            if case .marker(let text) = step.action { return text } else { return nil }
        }
    }

    private static func catalog(_ suite: TestSuite) {
        suite.expect(items.count == 16 && Set(items).count == 16, "the theater holds sixteen things, none twice")
        suite.expect(items.allSatisfy { $0.isPurchasable && $0.isPickable }, "all of them are sold and can be picked")
        suite.expect(items.allSatisfy { $0.isTheaterItem && !$0.isLabItem && !$0.isMayhemItem },
                     "each belongs to the theater alone")
        var older = Set(NotchMascotAccessory.rpgItems)
        older.formUnion(NotchMascotAccessory.shopItems)
        older.formUnion(NotchMascotAccessory.danceItems)
        older.formUnion(NotchMascotAccessory.toyItems)
        older.formUnion(NotchMascotAccessory.partyItems)
        older.formUnion(NotchMascotAccessory.oddityItems)
        older.formUnion(NotchMascotAccessory.craftItems)
        older.formUnion(NotchMascotAccessory.fairItems)
        older.formUnion(NotchMascotAccessory.labItems)
        older.formUnion(NotchMascotAccessory.mayhemItems)
        suite.expect(Set(items).isDisjoint(with: older), "no theater thing belongs to an older family")
        suite.expect(NotchMascotAccessory.magicHat.placement == .head && NotchMascotAccessory.dramaMasks.placement == .eyes
                     && NotchMascotAccessory.operaGlasses.placement == .eyes && NotchMascotAccessory.phantomMask.placement == .eyes
                     && NotchMascotAccessory.unicycle.placement == .feet && NotchMascotAccessory.spotlight.placement == .hand
                     && NotchMascotAccessory.gramophone.placement == .hand,
                     "each sits where it belongs")
        suite.expect(NotchMascotWearables.coversHead(.magicHat), "the magic hat covers the head")
        suite.expect(Array(NotchMascotAccessory.wardrobe.suffix(items.count)) == items,
                     "the theater comes last in the wardrobe")
        suite.expect(Set(items.map(\.rawValue)).count == 16
                     && items.allSatisfy { NotchMascotAccessory(rawValue: $0.rawValue) == $0 },
                     "each is kept by a name of its own, so what is bought is saved and read back")
    }

    private static func words(_ suite: TestSuite) {
        for language in AppLanguage.allCases {
            let strings = FeatureStrings.notchMascotTheater(language)
            suite.expect(strings.isComplete && Set(strings.items).count == items.count,
                         "\(language) names every theater thing apart")
            suite.expect(items.allSatisfy { strings.name(of: $0) != nil && strings.gag(of: $0) != nil },
                         "\(language) says what every theater thing does")
        }
        let language = L10n.shared.language
        let strings = FeatureStrings.notchMascotTheater(language)
        let life = FeatureStrings.notchMascotLife(language)
        let shop = FeatureStrings.notchMascotShop(language)
        suite.expect(items.allSatisfy { life.name(of: $0) == strings.name(of: $0) && shop.gag(of: $0) == strings.gag(of: $0) },
                     "the wardrobe and the shop word them as their own strings do")
        // The older families keep their own words.
        let lab = FeatureStrings.notchMascotLab(language)
        suite.expect(life.name(of: .torch) == lab.name(of: .torch) && shop.gag(of: .voodooDoll) == lab.gag(of: .voodooDoll),
                     "the lab and mayhem are worded as before")
    }

    private static func drawings(_ suite: TestSuite) {
        let round = NotchMascotWearableFrame(outline: CGRect(x: 4, y: 6, width: 20, height: 18), size: 28,
                                             leftEye: CGPoint(x: 11, y: 14), rightEye: CGPoint(x: 18, y: 14))
        for item in items {
            let parts = NotchMascotWearableShapes.parts(for: item, in: round)
            suite.expect(!parts.isEmpty && parts.allSatisfy { !$0.path.boundingBoxOfPath.isNull && !$0.path.isEmpty },
                         "\(item.rawValue) is drawn")
            let box = parts.reduce(CGRect.null) { $0.union($1.path.boundingBoxOfPath) }
            suite.expect(box.width > 1 && box.height > 1 && box.width < round.size * 4 && box.height < round.size * 4,
                         "\(item.rawValue) is drawn at the figure's scale")
        }
        // No two of them are the same drawing.
        let boxes = items.map { item -> String in
            let parts = NotchMascotWearableShapes.parts(for: item, in: round)
            let box = parts.reduce(CGRect.null) { $0.union($1.path.boundingBoxOfPath) }
            return "\(parts.count) \(Int(box.minX * 10)) \(Int(box.minY * 10)) \(Int(box.width * 10)) \(Int(box.height * 10))"
        }
        suite.expect(Set(boxes).count == items.count, "every theater thing has a drawing of its own")
    }

    private static func shop(_ suite: TestSuite) {
        suite.expect(items.allSatisfy { $0.price > 0 && $0.rarity.priceRange.contains($0.price) },
                     "every theater thing costs what its rarity costs")
        suite.expect(Set(items.map(\.rarity)) == Set(NotchMascotRarity.allCases), "the theater has something of every rarity")
        suite.expect(NotchMascotAccessory.phantomMask.rarity == .legendary && NotchMascotAccessory.magicHat.rarity == .rare
                     && NotchMascotAccessory.spotlight.rarity == .uncommon && NotchMascotAccessory.tomato.rarity == .common,
                     "the mask is legendary, the hat rare, the spotlight uncommon, the tomato common")
        suite.expect(items.allSatisfy { NotchMascotShop.forSale.contains($0) }, "the shop can sell every theater thing")
        suite.expect(NotchMascotStyle.allCases.allSatisfy { style in
            NotchMascotShop.startingKit(for: style).allSatisfy { !$0.isTheaterItem }
        }, "no figure's kit from home changes")
    }

    private static func uses(_ suite: TestSuite) {
        for item in items {
            suite.expect(!NotchMascotItemTrait.of(item).isPlain, "\(item.rawValue) shows while it is worn")
            suite.expect(NotchMascotItemSignature.of(item) != nil, "\(item.rawValue) opens a combo its own way")
            for roll in [0.0, 0.2, 0.5, 0.99] {
                guard let use = NotchMascotItemUse.of(item, random: { roll }) else {
                    suite.expect(false, "\(item.rawValue) is used on its own")
                    continue
                }
                suite.expect(use.length > 0.5 && use.length < 15 && !use.islandBeats(byLeader: true).isEmpty,
                             "\(item.rawValue) plays out in a few seconds, in the island too")
                for text in markers(use.steps) {
                    suite.expect(drawable(text), "\(item.rawValue) marker \(text) can be drawn in pixels")
                }
            }
        }
        let twists = NotchMascotItemTwists.pairs.filter { $0.item.isTheaterItem }
        suite.expect(twists.count >= 6 && Set(twists).count == twists.count,
                     "at least six figures take a theater thing their own way: \(twists.count)")
        for pair in twists {
            suite.expect(NotchMascotItemUse.of(pair.item, style: pair.style) != NotchMascotItemUse.of(pair.item, random: { 0.1 }),
                         "the \(pair.style.rawValue) has its own take on the \(pair.item.rawValue)")
        }
        let lures = items.filter { !NotchMascotEncounters.lured(by: $0).isEmpty }
        suite.expect(lures.count >= 6, "some theater things lure rare sights in: \(lures.count)")
    }

    private static func combos(_ suite: TestSuite) {
        let theater = NotchMascotSynergyCatalog.synergies(in: .theater)
        let mayhem = NotchMascotSynergyCatalog.synergies(in: .mayhem)
        let all = NotchMascotSynergyCatalog.all
        suite.expect(theater.count >= 36, "the theater brings thirty-six combos or more: \(theater.count)")
        suite.expect(all.map(\.number) == Array(1...all.count) && Set(all.map(\.id)).count == all.count,
                     "the catalog is numbered without gaps, an id each")
        suite.expect(theater.first?.number == (mayhem.last?.number ?? 0) + 1 && theater.last?.number == all.count,
                     "the theater's combos follow mayhem's and close the catalog")
        suite.expect(SynergyCategory.theater.title == "The theater" && SynergyCategory.theater.titleES == "El teatro",
                     "the new family is named")
        for synergy in theater {
            suite.expect(!synergy.name.isEmpty && !synergy.nameES.isEmpty && !synergy.description.isEmpty
                         && !synergy.descriptionES.isEmpty, "\(synergy.id) is named and told in both languages")
            let play = synergy.play(starterIsLeader: true)
            suite.expect(!play.beats.isEmpty && play.length < 20, "\(synergy.id) plays out")
            for beat in play.beats {
                if let marker = beat.marker {
                    suite.expect(drawable(marker.text) || marker.text.contains("♥") || marker.text.contains("♪"),
                                 "\(synergy.id) marker \(marker.text) is drawable")
                }
            }
        }
        suite.expect(Set(theater.map(\.name)).count == theater.count && Set(theater.map(\.nameES)).count == theater.count,
                     "every theater combo has a name of its own in both languages")
        // Each new pair finds its own combo, whoever wears which.
        for synergy in theater {
            guard case .pair(let a, let b) = synergy.match else { continue }
            let found = NotchMascotSynergyCatalog.candidates(leaderWears: a, friendWears: b, leaderStyle: .minimal,
                                                             friendStyle: .minimal)
            let swapped = NotchMascotSynergyCatalog.candidates(leaderWears: b, friendWears: a, leaderStyle: .minimal,
                                                               friendStyle: .minimal)
            suite.expect(found.contains(synergy) && swapped.contains(synergy), "\(a.rawValue) and \(b.rawValue) make \(synergy.id)")
        }
        var appearances: [NotchMascotAccessory: Int] = [:]
        for synergy in theater {
            let worn: [NotchMascotAccessory]
            switch synergy.match {
            case .pair(let a, let b): worn = [a, b]
            case .twin(let a), .wears(let a), .styleWears(_, let a), .formWears(let a): worn = [a]
            default: worn = []
            }
            for item in Set(worn) where item.isTheaterItem { appearances[item, default: 0] += 1 }
        }
        for item in items {
            suite.expect(appearances[item, default: 0] >= 2, "\(item.rawValue) is in two combos or more")
        }
    }

    /// Every theater thing has a part to play in a chain: it throws
    /// something, or makes something of what is thrown at it.
    private static func chainRoles(_ suite: TestSuite) {
        let reactions = NotchMascotChainReactions.self
        for item in items {
            let throwsIt = reactions.itemEmission(item) != nil
            let takesIt = NotchMascotStimulus.allCases.contains { reactions.itemReaction(item, to: $0, random: { 0.5 }) != nil }
            suite.expect(throwsIt || takesIt, "\(item.rawValue) plays a part in chains")
        }
        let throwers: [(NotchMascotAccessory, NotchMascotStimulus)] = [
            (.spotlight, .light), (.clapperboard, .sound), (.tomato, .goo), (.roseBouquet, .sweet),
            (.conductorBaton, .sound), (.metronome, .hypno), (.fogMachine, .wind), (.castanets, .sound),
        ]
        for (item, stimulus) in throwers {
            suite.expect(reactions.itemEmission(item)?.stimulus == stimulus, "the \(item.rawValue) throws \(stimulus)")
        }
        func take(_ item: NotchMascotAccessory, _ stimulus: NotchMascotStimulus, roll: Double = 0.5) -> NotchMascotChainReaction? {
            reactions.itemReaction(item, to: stimulus, random: { roll })
        }
        suite.expect(take(.operaGlasses, .light)?.stops == true && take(.phantomMask, .light)?.stops == true,
                     "the glasses are dazzled and the phantom vanishes: the light stops there")
        suite.expect(take(.fogMachine, .fire)?.stops == true, "the fog swallows a flame")
        suite.expect(take(.dramaMasks, .water)?.stops == true && take(.dramaMasks, .tickle)?.emits == .sound,
                     "the masks weep at water and laugh out loud at a tickle")
        suite.expect(take(.thunderSheet, .impact)?.emits == .sound && take(.thunderSheet, .impact)?.target == .everyone
                     && take(.thunderSheet, .wind)?.emits == .sound,
                     "a bonk on the sheet is thunder for everyone, and wind rattles it")
        suite.expect(take(.gramophone, .sound)?.emits == .sound && take(.gramophone, .sound)?.target == .everyone,
                     "the gramophone plays a sound louder, for everyone")
        suite.expect(take(.conductorBaton, .sound)?.emits == .sound && take(.conductorBaton, .sound)?.target == .everyone,
                     "the baton brings the whole orchestra in")
        suite.expect(take(.castanets, .sound)?.target == .back, "the castanets answer back")
        suite.expect(take(.unicycle, .wind)?.emits == .impact && take(.unicycle, .goo)?.emits == .impact,
                     "wind or goo under the wheel ends in a fall")
        suite.expect(take(.marionette, .hypno)?.target == .random && take(.marionette, .magnet)?.target == .random,
                     "the puppet's dance goes on to anyone")
        suite.expect(take(.magicHat, .impact) != nil && take(.phantomMask, .sound)?.emits == .sound,
                     "a tap on the hat brings something out, and the phantom answers a sound")
        // A thing worn decides before the figure.
        let robot = NotchMascotChainMember(.operaGlasses, .robot, x: 0)
        suite.expect(NotchMascotChain.reaction(of: robot, to: .light, random: { 0.5 }).source == .item(.operaGlasses),
                     "what it wears comes before its figure")
        // The older things still take what they took.
        suite.expect(take(.rubberBoots, .shock)?.stops == true && take(.pocketMirror, .light)?.emits == .light,
                     "the lab's things react as before")
    }
}
