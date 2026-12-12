// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// The GPU control page (plan phase 2): its states from the kext model and
/// from the real 0.7.2 properties, the power pop-up, the notes, opening
/// writing (the file checks, never the dialog), remembering, the connection
/// rules, the page's visibility, and the strings.
enum GPUControlPageTests {
    static func run(_ suite: TestSuite) {
        statesFromStatus(suite)
        statesFromProperties(suite)
        powerChoices(suite)
        notes(suite)
        armTool(suite)
        remember(suite)
        connection(suite)
        visibility(suite)
        strings(suite)
        reviewFixes(suite)
        armWords(suite)
        kext080(suite)
    }

    /// GPUSensors.kext 0.8.0 on the page: the read-only card, closing
    /// changes, the facts' range from the properties, the notices about
    /// another program (security review S-5, S-9), no watts in the texts.
    private static func kext080(_ suite: TestSuite) {
        let s = GPUControlPageStrings.enUS
        // The read-only card: a state of its own, nothing accepted.
        do {
            let fake = FakeGPUControlKext()
            fake.makeReadOnlyCard()
            let facts = GPUControlService.fakeControl(fake).flatMap(GPUControlFacts.init(control:))
            let state = facts.map { GPUControlPageLogic.state(facts: $0, snapshot: nil) }
            suite.expect(facts?.isReadOnlyCard == true && state == .readOnlyCard && state?.acceptsChoices == false,
                         "WriteOff 15: the read-only state, no choices")
            suite.expect(facts?.bootW == 240 && facts?.powerRange?.isKnown == true, "the readings stay, the range too")
            suite.expect(GPUControlPageLogic.powerChoices(facts: facts, state: state) == [240],
                         "the range is for showing only: no value below the start-up one is offered")
            let input = GPUControlPageInput(facts: facts, state: state, snapshot: nil)
            suite.expect(input.stateTitle(s, short: false) == s.readOnlyTitle, "its title")
            var stopped = GPUControlSnapshot()
            stopped.stopped = .writingOff(GPUControlWriteOff.readOnlyCard.rawValue)
            let after = GPUControlPageLogic.facts(snapshot: stopped, control: GPUControlService.fakeControl(fake))
            suite.expect(after.map { GPUControlPageLogic.state(facts: $0, snapshot: stopped) } == .readOnlyCard,
                         "the controller stopped on it: still the read-only state, not writing off")
        }
        // The range and disarm come from the properties, also with the channel's facts.
        do {
            let fake = FakeGPUControlKext()
            fake.powerPercentMin = -6
            fake.arm()
            let c = fake.connection()
            _ = c.open()
            var snapshot = GPUControlSnapshot()
            snapshot.status = c.status()
            let facts = GPUControlPageLogic.facts(snapshot: snapshot, control: GPUControlService.fakeControl(fake))
            suite.expect(facts?.source == .channel && facts?.powerRange?.floorW == 225 && facts?.canDisarm == true,
                         "status facts carry the published range and know disarm")
            fake.generation = .v07
            let old = GPUControlService.fakeControl(fake).flatMap(GPUControlFacts.init(control:))
            suite.expect(old?.canDisarm == false && old?.powerRange == nil,
                         "0.7.2 publishes neither: no close button, and (without its OD8 table here) no floor")
        }
        // The close note.
        do {
            typealias N = GPUControlPageNote
            let still = GPUControlAnswer(replyCode: GPUControlReply.stillApplied.rawValue)
            suite.expect(N.closing(.refused(still), state: .heldByOther, s)
                            == N(sentence: s.closeRefused, kextText: GPUControlReply.stillApplied.kextText, isProblem: true),
                         "still applied: the app's sentence, the kext's words under it")
            suite.expect(N.closing(.notSupported, state: .ready, s)?.sentence == s.closeNotSupported, "0.7.x: said so")
            suite.expect(N.closing(.closed, state: .closed, s)?.sentence == s.closedAgain
                            && N.closing(.closed, state: .ready, s) == nil,
                         "closed: said while the page shows closed, not after it opens again")
            suite.expect(N.closing(.waiting, state: .ready, s) == nil && N.closing(nil, state: .ready, s) == nil,
                         "nothing while it waits")
        }
        // Another program (S-5, S-9).
        do {
            var watch = GPUControlForeignWatch()
            var facts = GPUControlFacts(source: .properties)
            facts.ready = true
            facts.armed = true
            suite.expect(watch.next(facts: facts, appHolds: false, appClosing: false) == nil, "open, nothing held: nothing")
            facts.owned = true
            suite.expect(watch.next(facts: facts, appHolds: false, appClosing: false) == .changed,
                         "S-5: a hold while the app holds nothing")
            suite.expect(watch.next(facts: facts, appHolds: false, appClosing: false) == nil, "told once per hold")
            facts.owned = false
            _ = watch.next(facts: facts, appHolds: false, appClosing: false)
            facts.owned = true
            suite.expect(watch.next(facts: facts, appHolds: true, appClosing: false) == nil, "the app's own hold: nothing")
            facts.owned = false
            _ = watch.next(facts: facts, appHolds: false, appClosing: false)
            facts.armed = false
            suite.expect(watch.next(facts: facts, appHolds: false, appClosing: false) == .closed,
                         "S-9: closed without the app asking")
            facts.armed = true
            _ = watch.next(facts: facts, appHolds: false, appClosing: false)
            facts.armed = false
            suite.expect(watch.next(facts: facts, appHolds: false, appClosing: true) == nil, "the app's own close: nothing")
            facts.armed = true
            _ = watch.next(facts: facts, appHolds: false, appClosing: false)
            facts.armed = false
            facts.off = true
            suite.expect(watch.next(facts: facts, appHolds: false, appClosing: false) == nil,
                         "writing off is the kext's own notice, not a close by another program")
        }
        // No watts written into a text: the numbers come from the card.
        for language in AppLanguage.allCases {
            let texts = FeatureStrings.gpuControlPage(language).all
            let fixed = texts.filter { $0.contains("200") || $0.contains("225") }
            suite.expect(fixed.isEmpty, "\(language.rawValue): no fixed watts in the page texts (\(fixed))")
        }
        suite.expect(String(format: s.cardRangeFormat, 225, 240) == "Card minimum: 225 W · maximum: 240 W", "the limits line")
        // When "Close changes" shows and can be pressed.
        do {
            typealias C = GPUControlPageContent
            var facts = GPUControlFacts(source: .properties)
            facts.ready = true
            facts.armed = true
            facts.canDisarm = true
            func input(_ state: GPUControlPageState, _ edit: (inout GPUControlPageInput) -> Void = { _ in }) -> GPUControlPageInput {
                var value = GPUControlPageInput(facts: facts, state: state, snapshot: GPUControlSnapshot())
                edit(&value)
                return value
            }
            suite.expect(C.closeButton(input(.ready)) == (true, true), "open with a kext that can close: shown, enabled")
            suite.expect(C.closeButton(input(.heldByOther)).enabled, "another program holds: enabled, the kext answers why")
            suite.expect(C.closeButton(input(.reverting)) == (true, false) && C.closeButton(input(.sleeping)) == (true, false),
                         "a way back or a sleep: shown, disabled")
            suite.expect(C.closeButton(input(.ready) { $0.snapshot?.closing = .waiting }) == (true, false),
                         "a close on its way: disabled")
            suite.expect(C.closeButton(input(.ready) { $0.snapshot?.activity = .applying(.power(watts: 220)) }) == (true, false),
                         "a request on its way: disabled")
            suite.expect(C.closeButton(input(.ready) { $0.canChoose = false }) == (true, false), "no controller: disabled")
            var old = facts
            old.canDisarm = false
            suite.expect(C.closeButton(GPUControlPageInput(facts: old, state: .ready, snapshot: nil)) == (false, false),
                         "0.7.x: no button")
            var closed = facts
            closed.armed = false
            suite.expect(C.closeButton(GPUControlPageInput(facts: closed, state: .closed, snapshot: nil)).shown == false,
                         "closed: nothing to close")
            var readOnly = facts
            readOnly.armed = false
            readOnly.off = true
            readOnly.writeOffCode = GPUControlWriteOff.readOnlyCard.rawValue
            suite.expect(C.closeButton(GPUControlPageInput(facts: readOnly, state: .readOnlyCard, snapshot: nil)).shown == false,
                         "read-only card: no button")
        }
    }

    /// The arm flow's words (as decided for the page) and the warning's reach
    /// (security review S-1: the kext checks no user, so "this Mac").
    private static func armWords(_ suite: TestSuite) {
        let en = GPUControlPageStrings.enUS
        let es = GPUControlPageStrings.es
        suite.expect(en.openWriting == "Allow GPU Changes…" && es.openWriting == "Permitir cambios en la GPU…",
                     "the arm button names the consequence")
        suite.expect(en.closed == "Control closed" && es.closed == "Control cerrado",
                     "the closed state says what is closed, in sentence case like the other states")
        suite.expect(es.armPrompt == "Permitir cambios en el límite de potencia, el ventilador y el reloj de la GPU hasta que los cierres o reinicies el Mac.",
                     "the password prompt says how far the permission goes")
        suite.expect(en.readyWarning.contains("any program on this Mac") && es.readyWarning.contains("cualquier programa de este Mac"),
                     "S-1: the warning names every program on the Mac, not one user's")
        for language in AppLanguage.allCases {
            let t = FeatureStrings.gpuControlPage(language)
            suite.expect(t.armPrompt != t.openWriting && !t.armPrompt.contains("RyzenStatus"),
                         "\(language.rawValue): the prompt does not repeat the dialog's own app name")
        }
        let view = (try? String(contentsOfFile: FileManager.default.currentDirectoryPath
                                + "/Sources/RyzenStatus/UI/Settings/GPUControlSettingsView.swift", encoding: .utf8)) ?? ""
        suite.expect(view.contains("Button(s.openWriting) { actions.openWriting() }\n                        .buttonStyle(.borderedProminent)"),
                     "the only action while closed is the prominent one")
    }

    /// Fixes from the review of phase 2.
    private static func reviewFixes(_ suite: TestSuite) {
        let s = GPUControlPageStrings.es
        var facts = GPUControlFacts(source: .channel)
        facts.ready = true
        facts.armed = true
        facts.bootW = 240
        facts.heldW = 240
        // Any pending request reads "Applying…", never "Ready" next to watts
        // the kext has not taken.
        for activity: GPUControlSnapshot.Activity in [.applying(.power(watts: 220)),
                                                      .retrying(.power(watts: 220), .reply(.busy)),
                                                      .switching(.power(watts: 220)),
                                                      .afterWake(.power(watts: 220))] {
            var snapshot = GPUControlSnapshot()
            snapshot.activity = activity
            let input = GPUControlPageInput(facts: facts, state: .ready, snapshot: snapshot)
            suite.expect(input.isPending && input.stateTitle(s, short: false) == s.applying
                            && input.stateTitle(s, short: true) == s.applying,
                         "\(activity): applying on the page and in the panel")
        }
        let idle = GPUControlPageInput(facts: facts, state: .ready, snapshot: GPUControlSnapshot())
        suite.expect(!idle.isPending && idle.stateTitle(s, short: false) == s.ready, "nothing pending: ready")
        // OD8 holds in words, not "Ready".
        let curve = GPUControlOD8Want(curve: GPUControlChannelTests.testedCurve, zeroRpmOff: true)
        let held = GPUControlPageInput(facts: facts, state: .heldByApp(.od8(curve)), snapshot: GPUControlSnapshot())
        suite.expect(held.stateTitle(s, short: false)
                        == "RyzenStatus mantiene una curva de ventilador y el ventilador siempre girando",
                     "a held curve and zero RPM off, in one sentence")
        let all = GPUControlOD8Want(curve: GPUControlChannelTests.testedCurve, zeroRpmOff: true, gfxMaxMHz: 2_300)
        suite.expect(GPUControlPageStrings.enUS.od8Held(all)
                        == "RyzenStatus is holding a fan curve, the fan always running and a GFX maximum of 2300 MHz",
                     "three held settings: commas, then the language's \"and\"")
        suite.expect(GPUControlPageStrings.ja.od8Held(curve) == "RyzenStatus が保持中: ファンカーブと常に回るファン",
                     "Japanese joins with と, not an English comma")
        suite.expect(GPUControlPageStrings.zhHans.od8Held(all) == "RyzenStatus 正在维持：风扇曲线、始终转动的风扇和GFX 最大时钟频率 2300 MHz",
                     "Chinese: 、 between the items, 和 before the last")
        suite.expect(GPUControlPageStrings.enUS.od8Held(GPUControlOD8Want(gfxMaxMHz: 2_300))
                        == "RyzenStatus is holding a GFX maximum of 2300 MHz", "a held clock, in words")
        suite.expect(GPUControlPageStrings.ru.od8Held(GPUControlOD8Want(gfxMaxMHz: 2_300))
                        == "RyzenStatus удерживает макс. частоту GFX 2300 МГц", "Russian: no colon after the verb")
        // An empty hold never leaves the sentence hanging.
        for language in AppLanguage.allCases {
            let t = FeatureStrings.gpuControlPage(language)
            suite.expect(t.od8Held(.stock) == t.heldOD8Short, "\(language.rawValue): an empty hold says the short form")
        }
        // The panel row has two caption lines: a short title, not the list.
        let heldAll = GPUControlPageInput(facts: facts, state: .heldByApp(.od8(all)), snapshot: GPUControlSnapshot())
        for language in AppLanguage.allCases {
            let t = FeatureStrings.gpuControlPage(language)
            let short = heldAll.stateTitle(t, short: true)
            suite.expect(short == t.heldOD8Short && short.count <= 40 && short.count < heldAll.stateTitle(t, short: false).count,
                         "\(language.rawValue): an OD8 hold in the panel row is short (\(short.count))")
        }
        // The channel version is an argument, not a "2" in the text.
        let other = GPUControlPageInput(facts: facts, state: .otherVersion(1), snapshot: nil)
        suite.expect(other.stateTitle(GPUControlPageStrings.enUS, short: false)
                        == "The kext speaks channel version 1 and the app version 2. Update one of them.",
                     "both versions come from numbers")
        // The changelog keeps its own structure.
        let changelog = (try? String(contentsOfFile: FileManager.default.currentDirectoryPath + "/CHANGELOG.md",
                                     encoding: .utf8)) ?? ""
        suite.expect(!changelog.contains("## [Unreleased]"), "no invented changelog heading")
        // Its text sits in a release from 1.90.0 on, never only in older ones.
        let olderReleases = changelog.range(of: "\n## [1.89.0]")?.lowerBound ?? changelog.endIndex
        suite.expect(changelog[..<olderReleases].localizedCaseInsensitiveContains("power limit"),
                     "the GPU control page has its paragraph in the newest release or above it")
        // The page source: the status header, the remember section apart.
        let view = (try? String(contentsOfFile: FileManager.default.currentDirectoryPath
                                + "/Sources/RyzenStatus/UI/Settings/GPUControlSettingsView.swift", encoding: .utf8)) ?? ""
        suite.expect(view.contains("Text(s.stateSection)"), "the status section has its header")
        suite.expect(view.contains("            rememberSection\n"), "remembering has its own section, shown while closed")
    }

    private typealias Harness = GPUControlChannelTests.Harness

    private static func state(_ h: Harness) -> GPUControlPageState? {
        let facts = GPUControlPageLogic.facts(snapshot: h.engine.snapshot, control: nil)
        return facts.map { GPUControlPageLogic.state(facts: $0, snapshot: h.engine.snapshot) }
    }

    /// Every state of plan 7.4 that `status` shows, made by the model.
    private static func statesFromStatus(_ suite: TestSuite) {
        do {
            let h = Harness(armed: false)
            h.engine.refresh()
            h.run(ms: 0)
            suite.expect(state(h) == .closed, "not armed: closed")
        }
        do {
            let h = Harness()
            h.engine.refresh()
            h.run(ms: 0)
            suite.expect(state(h) == .ready, "armed, nothing held: ready")
            let facts = GPUControlPageLogic.facts(snapshot: h.engine.snapshot, control: nil)
            suite.expect(facts?.source == .channel && facts?.bootW == 240 && facts?.heldW == 240,
                         "from status: the start-up 240 W")
        }
        do {
            let h = Harness()
            h.engine.choose(.power(watts: 220))
            h.run(ms: 0)
            suite.expect(state(h) == .heldByApp(.power(watts: 220)), "mine: held by the app")
            let facts = GPUControlPageLogic.facts(snapshot: h.engine.snapshot, control: nil)!
            suite.expect(GPUControlPageLogic.shownWatts(facts: facts, snapshot: h.engine.snapshot) == 220,
                         "the pop-up shows the held 220 W")
            h.engine.choose(.startUp)
            h.run(ms: 0)
            suite.expect(state(h) == .reverting, "going back: reverting")
        }
        do {
            let h = Harness()
            let other = h.fake.connection()
            _ = other.open()
            _ = other.setPower(watts: 230)
            h.engine.refresh()
            h.run(ms: 0)
            suite.expect(state(h) == .heldByOther, "owned without mine: another program")
            let facts = GPUControlPageLogic.facts(snapshot: h.engine.snapshot, control: nil)!
            suite.expect(GPUControlPageLogic.shownWatts(facts: facts, snapshot: h.engine.snapshot) == 230,
                         "the pop-up shows what the kext holds, 230 W")
            suite.expect(!GPUControlPageState.heldByOther.acceptsChoices, "another program: the controls are off")
        }
        do {
            let h = Harness()
            h.fake.sleep()
            h.engine.refresh()
            h.run(ms: 0)
            suite.expect(state(h) == .sleeping, "between sleep and wake: sleeping")
        }
        do {
            let h = Harness()
            h.fake.driverReady = false
            h.engine.refresh()
            h.run(ms: 0)
            suite.expect(state(h) == .waitingForDriver, "no ready flag: waiting for the driver")
        }
        // Writing off: stopped controller, facts from the properties. The
        // read-only card has a state of its own (kext080 below).
        for reason in GPUControlWriteOff.allCases where reason != .none && reason != .readOnlyCard {
            let fake = FakeGPUControlKext()
            fake.arm()
            fake.turnOff(reason)
            let control = GPUControlService.fakeControl(fake)
            let facts = GPUControlPageLogic.facts(snapshot: nil, control: control)
            let shown = facts.map { GPUControlPageLogic.state(facts: $0, snapshot: nil) }
            suite.expect(shown == .writingOff(reason, text: reason.kextText, restart: false),
                         "off for \(reason): writing off with the kext's reason")
        }
        // Restart the Mac only when OD8 may not be at stock and nothing runs.
        do {
            var facts = GPUControlFacts(source: .channel)
            facts.ready = true
            facts.off = true
            facts.writeOffCode = GPUControlWriteOff.od8Failed.rawValue
            facts.od8Held = .unknown
            suite.expect(GPUControlPageLogic.state(facts: facts, snapshot: nil)
                            == .writingOff(.od8Failed, text: nil, restart: true), "OD8 held 8 after a failure: restart")
            facts.reverting = true
            if case .writingOff(_, _, let restart) = GPUControlPageLogic.state(facts: facts, snapshot: nil) {
                suite.expect(!restart, "a way back still running: no restart sentence yet")
            }
            facts.reverting = false
            facts.writeOffCode = GPUControlWriteOff.od8Watchdog.rawValue
            if case .writingOff(_, _, let restart) = GPUControlPageLogic.state(facts: facts, snapshot: nil) {
                suite.expect(!restart, "the watchdog's own way back: its own sentence, not restart")
            }
        }
        // Another version, and a dead connection, come from the controller.
        do {
            let h = Harness { $0.version = 1 }
            h.engine.refresh()
            h.run(ms: 0)
            let facts = GPUControlFacts(source: .properties)
            suite.expect(GPUControlPageLogic.state(facts: facts, snapshot: h.engine.snapshot) == .otherVersion(1),
                         "a version 1 kext: other version")
        }
        do {
            let h = Harness()
            h.engine.refresh()
            h.run(ms: 0)
            h.connection.close()
            h.engine.refresh()
            h.run(ms: 0)
            let facts = GPUControlFacts(source: .properties)
            suite.expect(GPUControlPageLogic.state(facts: facts, snapshot: h.engine.snapshot) == .connectionLost,
                         "a dead connection: lost")
        }
    }

    /// Without a connection: the properties (the real 0.7.2 table).
    private static func statesFromProperties(_ suite: TestSuite) {
        let path = FileManager.default.currentDirectoryPath + "/Tests/Fixtures/GPUSensors/ioreg-0.7.2-2026-11-20.plist"
        guard let data = FileManager.default.contents(atPath: path),
              let table = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              let control = GPUControlStatus.parse(table) else {
            suite.expect(false, "the 0.7.2 fixture loads")
            return
        }
        let facts = GPUControlPageLogic.facts(snapshot: nil, control: control)
        suite.expect(facts?.source == .properties && facts?.bootW == 240 && facts?.heldW == 240,
                     "0.7.2 properties: the start-up 240 W from PowerWatch and WriteState")
        suite.expect(facts.map { GPUControlPageLogic.state(facts: $0, snapshot: nil) } == .closed,
                     "0.7.2 here: closed")
        suite.expect(control.writing?.kextVersion == "REL-072-2026-11-19", "the kext's build name")
        // The model's properties read the same way as the kext's.
        let fake = FakeGPUControlKext()
        fake.arm()
        let c = fake.connection()
        _ = c.open()
        _ = c.setPower(watts: 220)
        let other = GPUControlService.fakeControl(fake).flatMap { GPUControlPageLogic.facts(snapshot: nil, control: $0) }
        suite.expect(other.map { GPUControlPageLogic.state(facts: $0, snapshot: nil) } == .heldByOther,
                     "from the properties a hold is someone's: the app holds nothing without its connection")
        // A stopped controller (no channel) falls back to the properties.
        let noChannel = GPUControlEngine(channel: nil, clock: { 0 }).snapshot
        suite.expect(GPUControlPageLogic.facts(snapshot: noChannel, control: control)?.source == .properties,
                     "no channel: the properties")
        // Without the write path there is no page.
        var old = table
        old["Write"] = nil
        suite.expect(GPUControlStatus.parse(old).flatMap { GPUControlFacts(control: $0) } == nil,
                     "a kext before 0.5.0: no facts, no page")
    }

    /// A range as the kext publishes it.
    static func range(_ floor: Int?, _ top: Int?) -> GPUControlPowerRange {
        GPUControlPowerRange(source: .kext, floorW: floor, maxW: top, stepW: 10)
    }

    private static func powerChoices(_ suite: TestSuite) {
        typealias L = GPUControlPageLogic
        suite.expect(L.powerChoices(bootW: 240, range: range(225, 240)) == [240, 230],
                     "the test RX 6800 XT: 240 W and its floor of 225 W leave 230 W only")
        suite.expect(L.powerChoices(bootW: 240, range: range(192, 240)) == [240, 230, 220, 210, 200],
                     "a lower floor: every 10 W down to it")
        suite.expect(L.powerChoices(bootW: 264, range: range(248, 264)) == [264, 260, 250],
                     "264 W: the start-up value, then the multiples of 10 down to the floor")
        suite.expect(L.powerChoices(bootW: 240, range: nil) == [240] && L.powerChoices(bootW: 240, range: range(nil, nil)) == [240],
                     "floor not known: only the start-up value")
        suite.expect(L.limits(bootW: 240, range: nil) == .unknown, "floor not known: said so")
        suite.expect(L.powerChoices(bootW: 240, range: range(240, 240)) == [240]
                        && L.limits(bootW: 240, range: range(240, 240)) == .nothingToLower(240),
                     "floor at the start-up value: nothing to lower")
        suite.expect(L.powerChoices(bootW: 240, range: range(225, 250)) == [240] && L.limits(bootW: 240, range: range(225, 250)) == .unknown,
                     "a range for another start-up value is not used")
        suite.expect(L.limits(bootW: 240, range: range(225, 240)) == .range(floorW: 225, maxW: 240), "the card's limits")
        suite.expect(L.powerChoices(bootW: nil, range: range(225, 240)).isEmpty
                         && L.powerChoices(bootW: 150, range: nil).isEmpty
                         && L.powerChoices(bootW: 301, range: nil).isEmpty,
                     "no believable start-up value: no choices")
        // Every value offered is one the kext takes: the model's range, as it publishes it.
        for (boot, percent) in [(200, -20), (205, -20), (240, -6), (240, -20), (264, -6), (300, -20)] {
            let fake = FakeGPUControlKext()
            fake.bootW = UInt32(boot)
            fake.powerPercentMin = percent
            fake.arm()
            let published = GPUControlPowerRange.parse(fake.properties()["PowerRange"])
            for watts in GPUControlPageLogic.powerChoices(bootW: boot, range: published) {
                let c = fake.connection()
                _ = c.open()
                let reply = c.setPower(watts: UInt32(watts))?.reply
                suite.expect(reply == .ok, "boot \(boot) W: \(watts) W is taken")
                c.close()
                fake.advance(by: 3_000)
            }
        }
        // While asking, the pop-up shows the request.
        var snapshot = GPUControlSnapshot()
        snapshot.activity = .applying(.power(watts: 210))
        var facts = GPUControlFacts(source: .channel)
        facts.bootW = 240
        facts.heldW = 240
        suite.expect(GPUControlPageLogic.shownWatts(facts: facts, snapshot: snapshot) == 210, "applying: the asked value")
        snapshot.activity = .applying(.startUp)
        suite.expect(GPUControlPageLogic.shownWatts(facts: facts, snapshot: snapshot) == 240, "going back: the start-up value")
    }

    private static func notes(_ suite: TestSuite) {
        let s = GPUControlPageStrings.enUS
        func note(_ outcome: GPUControlSnapshot.Outcome?, activity: GPUControlSnapshot.Activity = .none) -> GPUControlPageNote? {
            var snapshot = GPUControlSnapshot()
            snapshot.outcome = outcome
            snapshot.activity = activity
            return GPUControlPageNote.make(snapshot, s)
        }
        let below = GPUControlAnswer(replyCode: GPUControlReply.belowFloor.rawValue)
        suite.expect(note(.refused(.power(watts: 190), below))
                        == GPUControlPageNote(sentence: s.notAllowed,
                                              kextText: "refused: below the card's minimum power limit (PowerRange)",
                                              isProblem: true),
                     "a refusal: the group's sentence, the kext's words under it")
        let unknown = GPUControlAnswer(replyCode: 77)
        suite.expect(note(.refused(.power(watts: 220), unknown))?.sentence == "reply 77",
                     "an unknown reply: its number, no group")
        suite.expect(note(.gaveUp(.power(watts: 220), .notReady))?.sentence == String(format: s.gaveUpFormat, s.notReady),
                     "given up: after a minute, why")
        suite.expect(note(.otherProgram)?.sentence == s.heldByOther, "another program")
        suite.expect(note(.closed)?.sentence == s.closedGroup, "closed")
        suite.expect(note(.timedOut)?.kextText == GPUControlReply.timeout.kextText, "timeout with the kext's words")
        suite.expect(note(.lost)?.isProblem == false && note(.backAfterWake)?.sentence == s.backAfterWake,
                     "lost and back after the wake: information, not errors")
        suite.expect(note(.backToStartUp) == GPUControlPageNote(sentence: s.backToStartUp, kextText: nil, isProblem: false)
                        && note(.alreadyAtStartUp) == GPUControlPageNote(sentence: s.alreadyAtStartUp, kextText: nil, isProblem: false),
                     "the way back, taken or with nothing to give back: one sentence, information")
        suite.expect(note(nil, activity: .afterWake(.power(watts: 220)))?.sentence == String(format: s.reaskingFormat, 220),
                     "after a wake with remembering: asking again, never shown as held")
        suite.expect(note(nil) == nil, "nothing happened: no note")
    }

    private static func armTool(_ suite: TestSuite) {
        typealias Tool = GPUControlArmTool
        let rootDir = Tool.FileInfo(kind: .directory, uid: 0, permissions: 0o755)
        let rootTool = Tool.FileInfo(kind: .regular, uid: 0, permissions: 0o755)
        let helperDir = Tool.FileInfo(kind: .directory, uid: 0, permissions: 0o1755)
        let safe: [String: Tool.FileInfo] = [
            "/Library/PrivilegedHelperTools/gpucontrol": rootTool,
            "/Library/PrivilegedHelperTools": helperDir, "/Library": rootDir,
            "/": Tool.FileInfo(kind: .directory, uid: 0, permissions: 0o1755),
        ]
        let ours: Tool.Signature = { _ in Tool.identifier }
        func availability(_ table: [String: Tool.FileInfo], signature: @escaping Tool.Signature = ours) -> Tool.Availability {
            Tool.availability(lookup: { table[$0] }, signature: signature)
        }
        suite.expect(availability(safe) == .button, "our signed tool, root's, in root's folders: the button")
        suite.expect(Tool.armCommand == "/Library/PrivilegedHelperTools/gpucontrol arm", "the dialog runs a fixed command")
        suite.expect(AdminShell.appleScriptSource(command: Tool.armCommand, prompt: "p")
                        == "do shell script \"/Library/PrivilegedHelperTools/gpucontrol arm\" with administrator privileges with prompt \"p\"",
                     "the administrator script carries the fixed command and nothing else")
        // The installer's rule is "no group or other write", not one mode.
        for mode: UInt16 in [0o755, 0o555, 0o700, 0o750] {
            var table = safe
            table["/Library/PrivilegedHelperTools/gpucontrol"] = Tool.FileInfo(kind: .regular, uid: 0, permissions: mode)
            suite.expect(availability(table) == .button, "mode \(String(mode, radix: 8)): no group or other write, the button")
        }
        let cases: [(String, Tool.FileInfo, String)] = [
            ("/Library/PrivilegedHelperTools/gpucontrol", Tool.FileInfo(kind: .regular, uid: 501, permissions: 0o755), "the user's file"),
            ("/Library/PrivilegedHelperTools/gpucontrol", Tool.FileInfo(kind: .regular, uid: 0, permissions: 0o775), "group can write the file"),
            ("/Library/PrivilegedHelperTools/gpucontrol", Tool.FileInfo(kind: .regular, uid: 0, permissions: 0o757), "others can write the file"),
            ("/Library/PrivilegedHelperTools/gpucontrol", Tool.FileInfo(kind: .regular, uid: 0, permissions: 0o4755), "setuid file"),
            ("/Library/PrivilegedHelperTools/gpucontrol", Tool.FileInfo(kind: .symlink, uid: 0, permissions: 0o755), "a link"),
            ("/Library/PrivilegedHelperTools/gpucontrol", Tool.FileInfo(kind: .regular, uid: 0, permissions: 0o755, hasACL: true),
             "an access control list on the file"),
            ("/Library/PrivilegedHelperTools", Tool.FileInfo(kind: .directory, uid: 501, permissions: 0o755), "the user's tools folder"),
            ("/Library/PrivilegedHelperTools", Tool.FileInfo(kind: .directory, uid: 0, permissions: 0o775), "group can write the tools folder"),
            ("/Library/PrivilegedHelperTools", Tool.FileInfo(kind: .directory, uid: 0, permissions: 0o755, hasACL: true),
             "an access control list on the tools folder"),
            ("/Library", Tool.FileInfo(kind: .directory, uid: 0, permissions: 0o757), "others can write /Library"),
            ("/Library", Tool.FileInfo(kind: .symlink, uid: 0, permissions: 0o755), "/Library is a link"),
            ("/", Tool.FileInfo(kind: .directory, uid: 501, permissions: 0o755), "the root folder is not root's"),
        ]
        for (path, info, why) in cases {
            var table = safe
            table[path] = info
            guard case .unsafe(let reason, let failed) = availability(table) else {
                suite.expect(false, "\(why): no button")
                continue
            }
            suite.expect(failed == path, "\(why): the failing path is \(path)")
            suite.expect(!GPUControlPageStrings.es.sentence(reason).isEmpty, "\(why): a translated reason")
            suite.expect(availability(table).command == "sudo /Library/PrivilegedHelperTools/gpucontrol arm", "\(why): the command to copy")
        }
        suite.expect(availability(safe, signature: { _ in nil }) == .unsafe(.signature, path: Tool.installedPath),
                     "a broken signature: no button")
        suite.expect(availability(safe, signature: { _ in "com.example.gpucontrol" })
                        == .unsafe(.otherProgram, path: Tool.installedPath), "another identifier: no button")
        // Setuid or setgid is its own reason: nobody but root can change a
        // 4755 file, so "anyone other than root can change it" would be wrong.
        let setIDModes: [(UInt16, String)] = [(0o4755, "setuid"), (0o2755, "setgid"), (0o6755, "both")]
        for (mode, why) in setIDModes {
            var table = safe
            table[Tool.installedPath] = Tool.FileInfo(kind: .regular, uid: 0, permissions: mode)
            suite.expect(availability(table) == .unsafe(.setID, path: Tool.installedPath), "\(why): the setuid/setgid reason")
        }
        var groupWrite = safe
        groupWrite[Tool.installedPath] = Tool.FileInfo(kind: .regular, uid: 0, permissions: 0o4775)
        suite.expect(availability(groupWrite) == .unsafe(.writable, path: Tool.installedPath),
                     "setuid and group write: the write comes first")
        suite.expect(GPUControlPageStrings.enUS.sentence(.setID) == "It has the setuid or setgid bit set."
                        && GPUControlPageStrings.enUS.sentence(.writable) == "Anyone other than root can change it.",
                     "the two English sentences")
        // The rule and the reason read as two sentences, in every language.
        suite.expect(String(format: GPUControlPageStrings.enUS.unsafeToolFormat, GPUControlPageStrings.enUS.sentence(.notRoot))
                        == "The button needs gpucontrol and every folder above it to belong to root alone. It does not belong to root.",
                     "the rule, a full stop, then the reason")
        for language in AppLanguage.allCases {
            let t = FeatureStrings.gpuControlPage(language)
            let text = String(format: t.unsafeToolFormat, t.sentence(.notRoot))
            suite.expect(!text.contains(":") && !text.contains("：") && text.hasSuffix(t.sentence(.notRoot)),
                         "\(language.rawValue): no colon before the reason")
        }
        var homebrewBin = safe
        homebrewBin["/usr/local/bin"] = Tool.FileInfo(kind: .directory, uid: 501, permissions: 0o755)
        suite.expect(availability(homebrewBin) == .button,
                     "a user-owned /usr/local/bin (Homebrew on Intel): the dialog runs the real folder, not the link there")
        for reason in Tool.UnsafeReason.allCases {
            for language in AppLanguage.allCases {
                suite.expect(!FeatureStrings.gpuControlPage(language).sentence(reason).isEmpty,
                             "\(language.rawValue): a sentence for \(reason)")
            }
        }
        var unreadable = safe
        unreadable["/Library"] = nil
        if case .unsafe = availability(unreadable) {} else { suite.expect(false, "a folder that cannot be read: no button") }
        var missing = safe
        missing["/Library/PrivilegedHelperTools/gpucontrol"] = nil
        suite.expect(availability(missing) == .missing, "not installed: missing")
        suite.expect(availability(missing).command == "sudo /Library/PrivilegedHelperTools/gpucontrol arm", "missing: the installed command")
        // Only /Library/PrivilegedHelperTools is looked at: a copy anywhere else, even a
        // plain file the user built, is never offered as a command.
        var asked: [String] = []
        _ = Tool.availability(lookup: { asked.append($0); return missing[$0] }, signature: ours)
        suite.expect(asked == [Tool.installedPath], "not installed: no other path is looked at (\(asked))")
        let page = (try? String(contentsOfFile: FileManager.default.currentDirectoryPath
                                    + "/Sources/RyzenStatus/Services/Metrics/GPUControlPage.swift", encoding: .utf8)) ?? ""
        suite.expect(!page.isEmpty && !page.contains("Desktop/") && !page.contains("NSHomeDirectory"),
                     "no build folder under the home folder is a fallback")
        // B8: the page sends people to the RyzenStatus GPU app in the DMG,
        // never to a source folder or a script.
        for language in AppLanguage.allCases {
            let t = FeatureStrings.gpuControlPage(language)
            suite.expect(t.notInstalled.contains("RyzenStatus GPU") && t.notInstalled.contains("GPU RX 6000")
                            && t.notInstalled.contains("/Library/PrivilegedHelperTools") && t.notInstalled.contains("DMG"),
                         "\(language.rawValue): not installed names the app, the DMG folder and the tools folder")
            suite.expect(t.unsafeOtherProgram.contains("RyzenStatus GPU"),
                         "\(language.rawValue): another program is told apart from the one RyzenStatus GPU installs")
            for text in t.all {
                suite.expect(!text.contains("DrogaBox") && !text.contains("sensors.sh") && !text.contains("Desktop"),
                             "\(language.rawValue): no text names the old source tree: \(text)")
            }
        }
        suite.expect(GPUControlPageStrings.es.notInstalled.contains("Instálalo"), "Spanish: tú, like its neighbours")
        suite.expect(!GPUControlPageStrings.zhTW.notInstalled.contains("应用") && GPUControlPageStrings.zhTW.unsafeOtherProgram.hasSuffix("。")
                        && GPUControlPageStrings.zhHans.unsafeOtherProgram.hasSuffix("。"),
                     "Chinese: traditional characters in zh-Hant, a full-width stop in both")

        realFiles(suite)

        // The service runs only that command from the button, and the start-up
        // daemon's fixed install or remove command from its switch.
        let source = (try? String(contentsOfFile: FileManager.default.currentDirectoryPath
                                    + "/Sources/RyzenStatus/Services/Metrics/GPUControlService.swift", encoding: .utf8)) ?? ""
        suite.expect(source.components(separatedBy: "AdminShell.").count == 3
                        && source.contains("AdminShell.run(GPUControlArmTool.armCommand, prompt: prompt)")
                        && source.contains("let command = on ? GPUControlBootArm.installCommand : GPUControlBootArm.removeCommand\n        AdminShell.run(command, prompt: prompt)"),
                     "two administrator calls, each with a fixed command")
        suite.expect(source.contains("guard armTool == .button else { return }"),
                     "the button checks the file again right before the dialog")
    }

    /// The same checks on real files in a folder this test owns: its user
    /// stands in for root and the folder for "/". Never the real tool.
    private static func realFiles(_ suite: TestSuite) {
        typealias Tool = GPUControlArmTool
        @discardableResult
        func run(_ tool: String, _ arguments: [String]) -> Int32 {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return -1 }
            process.waitUntilExit()
            return process.terminationStatus
        }
        let top = NSTemporaryDirectory() + "gpucontrol-armtool-\(getpid())"
        let bin = top + "/bin"
        let tool = bin + "/gpucontrol"
        try? FileManager.default.removeItem(atPath: top)
        try? FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o755])
        run("/bin/chmod", ["755", top])
        try? FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: tool)
        run("/bin/chmod", ["755", tool])
        // An ad hoc signature with our identifier, as the tool is signed.
        let signed = run("/usr/bin/codesign", ["--force", "--sign", "-", "--identifier", Tool.identifier, tool])
        suite.expect(signed == 0, "the test's copy is signed ad hoc as com.droga.gpucontrol")
        let me = getuid()
        func check(_ path: String = tool) -> Tool.Problem? {
            Tool.problem(path: path, owner: me, top: top, lookup: Tool.lstatInfo, signature: Tool.signingIdentifier)
        }
        suite.expect(Tool.signingIdentifier(tool) == Tool.identifier, "the signature reads back as com.droga.gpucontrol")
        suite.expect(Tool.signingIdentifier("/usr/bin/true") == "com.apple.true", "a system tool reads as its own identifier")
        suite.expect(check() == nil, "own folder, own signed tool, mode 755, no ACL: safe")
        suite.expect(Tool.lstatInfo(tool) == Tool.FileInfo(kind: .regular, uid: me, permissions: 0o755, hasACL: false),
                     "lstat: a plain file, the user's, mode 755, no ACL")

        run("/bin/chmod", ["775", tool])
        suite.expect(check() == Tool.Problem(reason: .writable, path: tool, detail: "mode 775"),
                     "group write on the file: unsafe")
        run("/bin/chmod", ["700", tool])
        suite.expect(check() == nil, "mode 700, no group or other write: safe")
        run("/bin/chmod", ["757", bin])
        run("/bin/chmod", ["755", tool])
        suite.expect(check()?.reason == .writable && check()?.path == bin, "others can write the folder: unsafe")
        run("/bin/chmod", ["755", bin])

        run("/bin/chmod", ["+a", "everyone allow write", tool])
        suite.expect(Tool.hasExtendedACL(tool), "an ACL on the file is seen")
        suite.expect(check() == Tool.Problem(reason: .accessControlList, path: tool), "an ACL on the file: unsafe")
        run("/bin/chmod", ["-N", tool])
        suite.expect(!Tool.hasExtendedACL(tool) && check() == nil, "the ACL removed: safe again")

        run("/bin/chmod", ["+a", "everyone allow add_file", bin])
        suite.expect(check() == Tool.Problem(reason: .accessControlList, path: bin), "an ACL on the folder: unsafe")
        run("/bin/chmod", ["-N", bin])

        try? FileManager.default.createSymbolicLink(atPath: bin + "/link", withDestinationPath: tool)
        suite.expect(Tool.lstatInfo(bin + "/link")?.kind == .symlink, "lstat does not follow a link")
        suite.expect(check(bin + "/link")?.reason == .notPlain, "a link to the tool: unsafe")

        if let handle = FileHandle(forWritingAtPath: tool) {
            handle.seekToEndOfFile()
            handle.write(Data([0]))
            try? handle.close()
        }
        suite.expect(Tool.signingIdentifier(tool) == nil, "a byte added after signing: the signature is broken")
        suite.expect(check() == Tool.Problem(reason: .signature, path: tool), "a changed tool: unsafe")
        suite.expect(Tool.problem(path: tool, lookup: Tool.lstatInfo, signature: Tool.signingIdentifier) != nil,
                     "with the app's own rule (root, \"/\") a user's file is never safe")
        suite.expect(Tool.lstatInfo(top + "/none") == nil, "lstat: nothing there")
        try? FileManager.default.removeItem(atPath: top)
    }

    private static func remember(_ suite: TestSuite) {
        typealias Policy = GPUControlRememberPolicy
        suite.expect(Policy.isActive(enabled: true, isDeveloperBuild: false), "on in the installed app")
        suite.expect(!Policy.isActive(enabled: true, isDeveloperBuild: true), "never in a development build")
        suite.expect(!Policy.isActive(enabled: false, isDeveloperBuild: false), "off by default")

        suite.expect(Policy.toSave(held: .power(watts: 220), ownerChoseStartUp: false, active: true) == .power(watts: 220),
                     "a confirmed hold is saved")
        suite.expect(Policy.toSave(held: .power(watts: 220), ownerChoseStartUp: false, active: false) == nil,
                     "nothing saved while remembering is off")
        suite.expect(Policy.toSave(held: nil, ownerChoseStartUp: true, active: true) == .nothing,
                     "going back by choice forgets it")
        suite.expect(Policy.toSave(held: nil, ownerChoseStartUp: false, active: true) == nil,
                     "a hold lost to a wake or the kext keeps what was saved")

        var facts = GPUControlFacts(source: .properties)
        facts.ready = true
        facts.armed = true
        facts.bootW = 240
        facts.heldW = 240
        facts.powerRange = range(192, 240)
        let remembered = GPUControlRemembered.power(watts: 220)
        suite.expect(Policy.request(remembered: remembered, active: true, facts: facts, stopped: nil) == .power(watts: 220),
                     "writing open, nobody holding: ask for it")
        suite.expect(Policy.request(remembered: remembered, active: false, facts: facts, stopped: nil) == nil,
                     "remembering off: nothing")
        suite.expect(Policy.request(remembered: .nothing, active: true, facts: facts, stopped: nil) == nil,
                     "nothing remembered: nothing")
        suite.expect(Policy.request(remembered: remembered, active: true, facts: facts, stopped: .writingOff(14)) == nil,
                     "after a failure or the watchdog: nothing until the app starts again")
        suite.expect(Policy.request(remembered: .power(watts: 225), active: true, facts: facts, stopped: nil) == nil,
                     "a value the pop-up would not offer: nothing")
        // A value saved with 0.7.x below this card's floor is forgotten.
        var owners = facts
        owners.powerRange = range(225, 240)
        suite.expect(Policy.request(remembered: .power(watts: 200), active: true, facts: owners, stopped: nil) == nil
                        && Policy.forgets(remembered: .power(watts: 200), facts: owners),
                     "200 W under a 225 W floor: not asked, forgotten")
        suite.expect(!Policy.forgets(remembered: .power(watts: 230), facts: owners), "230 W is kept")
        var unknownFloor = facts
        unknownFloor.powerRange = nil
        suite.expect(!Policy.forgets(remembered: .power(watts: 200), facts: unknownFloor)
                        && Policy.request(remembered: .power(watts: 200), active: true, facts: unknownFloor, stopped: nil) == nil,
                     "floor not known yet: not asked, but kept for when it is")
        suite.expect(Policy.request(remembered: .power(watts: 240), active: true, facts: facts, stopped: nil) == nil,
                     "the start-up value: nothing to ask")
        var closed = facts
        closed.armed = false
        suite.expect(Policy.request(remembered: remembered, active: true, facts: closed, stopped: nil) == nil,
                     "writing closed: nothing, never a password")
        var other = facts
        other.owned = true
        suite.expect(Policy.request(remembered: remembered, active: true, facts: other, stopped: nil) == nil,
                     "another program holds it: nothing")
        var off = facts
        off.off = true
        off.writeOffCode = GPUControlWriteOff.od8Watchdog.rawValue
        suite.expect(Policy.request(remembered: remembered, active: true, facts: off, stopped: nil) == nil,
                     "writing off: nothing")
        var smaller = facts
        smaller.bootW = 230
        smaller.powerRange = range(192, 230)
        suite.expect(Policy.request(remembered: .power(watts: 230), active: true, facts: smaller, stopped: nil) == nil,
                     "a remembered value that is now the start-up one: nothing")

        // The keys round-trip.
        let suiteName = "ryzenstatus.tests.gpucontrol.\(getpid())"
        guard let defaults = UserDefaults(suiteName: suiteName) else { return }
        suite.expect(GPUControlRemembered.load(defaults) == .nothing, "nothing saved: nothing")
        GPUControlRemembered.power(watts: 210).save(defaults)
        suite.expect(defaults.string(forKey: DefaultsKey.gpuControlRememberedKind) == "power"
                        && defaults.integer(forKey: DefaultsKey.gpuControlRememberedWatts) == 210,
                     "saved as kind power, 210 W")
        suite.expect(GPUControlRemembered.load(defaults) == .power(watts: 210), "loads back")
        GPUControlRemembered.nothing.save(defaults)
        suite.expect(GPUControlRemembered.load(defaults) == .nothing
                        && defaults.object(forKey: DefaultsKey.gpuControlRememberedWatts) == nil, "forgotten")
        suite.expect(defaults.object(forKey: DefaultsKey.gpuControlRemember) == nil, "the box is off unless set")
        defaults.removePersistentDomain(forName: suiteName)

        // The controller asks again after a wake only when told to.
        let h = Harness(reask: true)
        h.engine.choose(.power(watts: 220), origin: .remembered)
        h.run(ms: 0)
        suite.expect(h.engine.snapshot.held == .power(watts: 220), "a remembered request is held like any other")
    }

    private static func connection(_ suite: TestSuite) {
        let suiteName = "ryzenstatus.tests.gpucontrol.mode.\(getpid())"
        guard let defaults = UserDefaults(suiteName: suiteName) else { return }
        typealias Mode = GPUControlConnectionMode
        suite.expect(Mode.choose(isDeveloperBuild: false, defaults: defaults) == .real, "the installed app: the real channel")
        suite.expect(Mode.choose(isDeveloperBuild: true, defaults: defaults) == .none,
                     "a development build: nothing, it never takes the control from the installed app")
        defaults.set(true, forKey: "gpuControlReal")
        suite.expect(Mode.choose(isDeveloperBuild: true, defaults: defaults) == .real, "-gpuControlReal YES: real")
        defaults.set(true, forKey: "gpuControlFake")
        suite.expect(Mode.choose(isDeveloperBuild: true, defaults: defaults) == .fake, "-gpuControlFake YES: the model")
        suite.expect(Mode.choose(isDeveloperBuild: false, defaults: defaults) == .real,
                     "the installed app ignores the development switches")
        defaults.removePersistentDomain(forName: suiteName)
    }

    /// The page and its search rows exist only with the write path.
    private static func visibility(_ suite: TestSuite) {
        let language = AppLanguage.enUS
        let strings = Strings.enUS
        func state(_ on: Bool) -> SettingsSearchState {
            SettingsSearchState(defaults: .standard, hardware: .init(
                battery: false, notchedDisplay: false, plainDisplay: true, keyboardLight: false,
                bluetoothSleep: false, brightnessOSD: false, gpuControl: on))
        }
        let without = SettingsDirectory.searchItems(strings, language: language, superKeySource: .capsLock, state: state(false))
        let with = SettingsDirectory.searchItems(strings, language: language, superKeySource: .capsLock, state: state(true))
        suite.expect(!without.contains { $0.destination.page == .gpuControl }, "no write path: no GPU control in search")
        suite.expect(with.contains { $0.destination.page == .gpuControl }, "write path: GPU control in search")
        let all = SettingsDirectory.allItems(strings, language: language, superKeySource: .capsLock)
        suite.expect(all.contains { $0.page == .gpuControl }, "the directory itself always lists the page")
        suite.expect(FeatureVisibilitySupport.features(for: .gpuControl).isEmpty, "no feature switch gates the page")

        // The kext's no-card text is the only such signal it publishes. Only
        // that state hides the page; every other off state keeps it.
        let noCard = GPUControlStatus.parse([
            "Control": "off: no RX 6800 XT or RX 6900 XT (73BF rev C1 or C0) found",
        ])
        suite.expect(noCard?.hasNoSupportedCard == true, "the kext's no-card state is recognized")
        for text in ["off: -gpuctloff", "off: off until restart: see WriteState",
                     "read only: this card can only be read (see WriteState)",
                     "waiting for the driver's library"] {
            let status = GPUControlStatus.parse(["Control": text])
            suite.expect((status?.hasNoSupportedCard ?? true) == false,
                         "another off state is not the no-card state: \(text)")
            suite.expect(GPUControlVisibility.visible(hasWritePath: true,
                                                      hasUnsupportedCard: status?.hasNoSupportedCard ?? false),
                         "another off state keeps the page: \(text)")
        }
        suite.expect(!GPUControlVisibility.visible(hasWritePath: true, hasUnsupportedCard: true),
                     "no supported card: the page and its panel row are hidden")
        suite.expect(GPUControlVisibility.visible(hasWritePath: true, hasUnsupportedCard: false),
                     "a supported card with writing off keeps the page")
        suite.expect(!GPUControlVisibility.visible(hasWritePath: false, hasUnsupportedCard: false),
                     "without the write path there is no page")
        suite.expect(GPUControlVisibility.visible(hasWritePath: false, hasUnsupportedCard: true, fake: true),
                     "the development model ignores the real card")
    }

    private static func strings(_ suite: TestSuite) {
        func specifiers(_ text: String) -> [String] {
            let pattern = try? NSRegularExpression(pattern: "%(\\d\\$)?[@d]")
            let range = NSRange(text.startIndex..., in: text)
            return pattern?.matches(in: text, range: range).compactMap { Range($0.range, in: text).map { String(text[$0]) } } ?? []
        }
        let english = GPUControlPageStrings.enUS.all
        suite.expect(english.count == 99, "99 texts, the tool's own hold and the GPU package warning among them")
        for language in AppLanguage.allCases {
            let table = FeatureStrings.gpuControlPage(language).all
            suite.expect(table.count == english.count && table.allSatisfy { !$0.trimmingCharacters(in: .whitespaces).isEmpty },
                         "\(language.rawValue): every text is there")
            for (index, text) in table.enumerated() {
                suite.expect(specifiers(text) == specifiers(english[index]),
                             "\(language.rawValue): text \(index) keeps the English placeholders")
            }
            if language != .enUS {
                let same = zip(table, english).filter { $0.0 == $0.1 && $0.0.count > 8 }.map(\.0)
                suite.expect(same.isEmpty, "\(language.rawValue): translated (\(same))")
            }
        }
        // Every group has its sentence in every language.
        for group in GPUControlTextGroup.allCases {
            suite.expect(!GPUControlPageStrings.es.sentence(group).isEmpty, "a sentence for \(group)")
        }
        suite.expect(String(format: GPUControlPageStrings.es.heldPowerFormat, 220) == "RyzenStatus mantiene 220 W",
                     "the held limit in Spanish")
        suite.expect(String(format: GPUControlPageStrings.enUS.liveFormat, "201 W", "1203 RPM", "45 °C")
                        == "Board 201 W · Fan 1203 RPM · Hotspot 45 °C", "the live row's order")
    }
}
