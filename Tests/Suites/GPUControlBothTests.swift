// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// GPUSensors 0.10.0: a power limit and an undervolt (or a fan curve, a
/// clock) held together by the app. The two calls and their order, what
/// happens when one of them is not taken, everything that ends a hold, an
/// older kext, what is remembered, profiles, and what the page says.
enum GPUControlBothTests {
    static func run(_ suite: TestSuite) {
        requests(suite)
        order(suite)
        changingOne(suite)
        neverHalf(suite)
        wayBack(suite)
        sleep(suite)
        olderKext(suite)
        overclockSwitch(suite)
        facts(suite)
        remembered(suite)
        profiles(suite)
        page(suite)
        strings(suite)
    }

    private typealias Want = GPUControlOD8Want
    private typealias Harness = GPUControlChannelTests.Harness
    private typealias Kind = FakeGPUControlKext.Write.Kind
    private typealias Policy = GPUControlRememberPolicy

    private static let volt = Want(voltMV: 1_050)
    /// 230 W under the model's 240 W start-up limit, and 1050 mV.
    private static let pair = GPUControlRequest.both(watts: 230, od8: volt)

    /// The model as 0.10.0, armed.
    private static func harness(armed: Bool = true, reask: Bool = false,
                                setup: @escaping (FakeGPUControlKext) -> Void = { _ in }) -> Harness {
        Harness(armed: armed, reask: reask) {
            $0.takesOverclock = true
            $0.takesBoth = true
            setup($0)
        }
    }

    /// One that holds both already.
    private static func holding(reask: Bool = false) -> Harness {
        let h = harness(reask: reask)
        h.engine.choose(pair)
        h.run(ms: 3_000)
        return h
    }

    private static func kinds(_ h: Harness) -> [Kind] { h.fake.writes.map(\.kind) }

    // MARK: The request

    private static func requests(_ suite: TestSuite) {
        typealias R = GPUControlRequest
        suite.expect(R.state(watts: 230, od8: volt) == pair && R.state(watts: 230, od8: .stock) == .power(watts: 230)
                        && R.state(watts: nil, od8: volt) == .od8(volt) && R.state(watts: nil, od8: .stock) == .startUp,
                     "two parts make the request; the start-up value of a part leaves it out")
        suite.expect(R.both(watts: 230, od8: .stock).normalized == .power(watts: 230)
                        && R.od8(.stock).normalized == .startUp && pair.normalized == pair,
                     "a stock OD8 state next to a limit is the limit alone")
        suite.expect(pair.limitW == 230 && pair.od8State == volt && !pair.isPower && !pair.isOD8
                        && R.startUp.limitW == nil && R.power(watts: 230).od8State == .stock,
                     "each part of it")
        suite.expect(GPUControlFlags.both.rawValue == 4_096, "status flag 4096")
        let boot: UInt64 = 240
        func next(_ held: R?, _ wanted: R) -> R? { GPUControlEngine.nextPart(from: held, to: wanted, bootW: boot) }
        let raised = R.both(watts: 250, od8: volt)
        suite.expect(next(nil, pair) == .power(watts: 230) && next(.power(watts: 230), pair) == .od8(volt),
                     "from nothing: the lower limit, then the undervolt")
        suite.expect(next(nil, raised) == .od8(volt) && next(.od8(volt), raised) == .power(watts: 250),
                     "a limit above the start-up one goes last")
        suite.expect(next(pair, .od8(volt)) == .power(watts: 240) && next(pair, .power(watts: 230)) == .od8(.stock),
                     "one part given back: that part's start-up value, the other stays")
        suite.expect(next(pair, .od8(Want(voltMV: 1_025))) == .od8(Want(voltMV: 1_025))
                        && next(raised, .power(watts: 230)) == .power(watts: 230),
                     "both change: a limit that goes up goes last, one that goes down goes first")
        suite.expect(next(.power(watts: 250), .od8(volt)) == nil && next(.power(watts: 230), .startUp) == nil
                        && next(.od8(volt), .startUp) == nil,
                     "the only thing held is given back as everything, not as a change")
    }

    // MARK: Two calls

    private static func order(_ suite: TestSuite) {
        let h = harness()
        h.engine.choose(pair)
        h.run(ms: 0)
        suite.expect(h.held == .power(watts: 230) && h.engine.snapshot.isPartial && h.engine.snapshot.settled == nil
                        && h.engine.snapshot.activity == .applying(pair),
                     "after the first call: the limit is held, still applying the pair")
        h.run(ms: GPUControlWire.minChangeGapMs)
        suite.expect(h.held == pair && !h.engine.snapshot.isPartial && h.engine.snapshot.settled == pair
                        && h.engine.snapshot.activity == .none && h.engine.snapshot.outcome == nil,
                     "2 s later: both held")
        suite.expect(kinds(h) == [.power(230), .od8(volt)] && h.gapsKept, "two changes, 2 s apart, nothing given back")
        h.run(ms: 60_000)
        suite.expect(h.held == pair && h.fake.writes.count == 2 && h.fake.owningClient == h.connection.clientID,
                     "a minute later: still both, nothing more was sent")
        // Seen by the page: never a half of it as the whole.
        suite.expect(h.snapshots.allSatisfy { $0.settled == nil || $0.settled == pair }, "no snapshot calls one half settled")

        let up = harness()
        up.engine.choose(.both(watts: 250, od8: volt))
        up.run(ms: 5_000)
        suite.expect(kinds(up) == [.od8(volt), .power(250)] && up.gapsKept && up.held == .both(watts: 250, od8: volt),
                     "a raised limit: the undervolt first, the raise last")
        suite.expect(up.calls(.set).last?.input == [2, 250, 1], "the raise goes in its own form")

        // The start-up limit next to an undervolt is the undervolt.
        let stock = harness()
        stock.engine.choose(.both(watts: 240, od8: volt))
        stock.run(ms: 5_000)
        suite.expect(stock.held == .od8(volt) && kinds(stock) == [.od8(volt)], "240 W is the start-up limit: no set at all")
    }

    private static func changingOne(_ suite: TestSuite) {
        // The page's controls, one after the other.
        let h = harness()
        h.engine.refresh()
        h.run(ms: 0)
        h.engine.choosePower(230)
        h.run(ms: 3_000)
        h.engine.chooseVolt(1_050)
        h.run(ms: 3_000)
        suite.expect(h.held == pair && kinds(h) == [.power(230), .od8(volt)] && h.replies(.release) == 0,
                     "a voltage after a limit: the limit stays, nothing is given back first")
        h.engine.choosePower(210)
        h.run(ms: 3_000)
        suite.expect(h.held == .both(watts: 210, od8: volt) && kinds(h).last == .power(210), "another limit: the voltage stays")
        let curve = GPUControlFanDraft.testedCurve
        h.engine.chooseFan(curve: curve, zeroRpmOff: false)
        h.run(ms: 3_000)
        let withFan = Want(curve: curve, voltMV: 1_050)
        suite.expect(h.held == .both(watts: 210, od8: withFan), "a fan curve: the voltage and the limit stay")
        h.engine.chooseVolt(nil)
        h.engine.chooseFan(curve: nil, zeroRpmOff: false)
        h.run(ms: 3_000)
        suite.expect(h.held == .power(watts: 210) && kinds(h).last == .od8Back && h.fake.owningClient == h.connection.clientID,
                     "fan and voltage back to stock: only they go back, the limit is still held")
        h.engine.chooseVolt(1_050)
        h.run(ms: 3_000)
        h.engine.choosePower(nil)
        h.run(ms: 3_000)
        suite.expect(h.held == .od8(volt) && kinds(h).last == .limitBack && h.replies(.release) == 0
                        && !h.engine.snapshot.ownerReleased,
                     "the start-up limit: only the limit goes back, the voltage is still held")
        h.engine.chooseVolt(nil)
        h.run(ms: 3_000)
        suite.expect(h.held == nil && h.replies(.release) == 1 && h.engine.snapshot.ownerReleased && h.gapsKept,
                     "the last one back: everything released")

        // Choices that follow each other before the first one went out.
        let quick = harness()
        quick.engine.refresh()
        quick.run(ms: 0)
        quick.engine.choosePower(230)
        quick.engine.chooseVolt(1_050)
        quick.run(ms: 5_000)
        suite.expect(quick.held == pair, "a limit and a voltage chosen at once: both")
        quick.engine.choosePower(nil)
        quick.engine.chooseVolt(nil)
        quick.run(ms: 5_000)
        suite.expect(quick.held == nil && quick.fake.owningClient == 0, "both given back at once: nothing is left on the card")

        // A waiting voltage given up with the limit: the limit goes back too.
        let undone = harness()
        undone.engine.choose(.power(watts: 230))
        undone.run(ms: 0)
        undone.engine.chooseVolt(1_050)
        undone.engine.choosePower(nil)
        undone.engine.chooseVolt(nil)
        undone.run(ms: 5_000)
        suite.expect(undone.held == nil && undone.fake.owningClient == 0 && !kinds(undone).contains(.od8(volt)),
                     "a voltage not sent yet and the limit, both taken back: released, the voltage never sent")

        // Raised to an undervolt alone: the raise goes back first.
        let raised = harness()
        raised.engine.choose(.power(watts: 250))
        raised.run(ms: 0)
        raised.engine.choose(.od8(volt))
        raised.run(ms: 6_000)
        suite.expect(raised.held == .od8(volt) && kinds(raised) == [.power(250), .wayBack, .od8(volt)] && raised.gapsKept,
                     "a raised limit replaced by an undervolt: back to the start-up values, then the undervolt")
    }

    // MARK: Never half of it

    private static func neverHalf(_ suite: TestSuite) {
        // The undervolt refused after the limit went out for it.
        let h = harness()
        h.fake.refuseNextOD8 = .voltRange
        h.engine.choose(pair)
        h.run(ms: 0)
        suite.expect(h.held == .power(watts: 230) && h.engine.snapshot.isPartial, "the first part is on the card")
        h.run(ms: 5_000)
        if case .refused(.od8(volt), let answer)? = h.engine.snapshot.outcome {
            suite.expect(answer.check == .voltRange, "the refusal names the part the kext refused")
        } else {
            suite.expect(false, "the refusal names the part the kext refused")
        }
        suite.expect(h.held == nil && !h.engine.snapshot.isPartial && h.fake.owningClient == 0
                        && kinds(h) == [.power(230), .wayBack],
                     "the second part refused: the first goes back too")
        var saved: [GPUControlRemembered] = []
        for snapshot in h.snapshots {
            if let save = Policy.toSave(held: snapshot.settled, ownerChoseStartUp: false, active: true) { saved.append(save) }
        }
        suite.expect(saved.isEmpty, "and nothing was there to remember")

        // The same refusal for a change to a limit that was held on its own.
        let kept = harness()
        kept.engine.choose(.power(watts: 230))
        kept.run(ms: 3_000)
        kept.fake.refuseNextOD8 = .voltRange
        kept.engine.chooseVolt(1_050)
        kept.run(ms: 3_000)
        suite.expect(kept.held == .power(watts: 230) && kinds(kept) == [.power(230)] && kept.replies(.release) == 0,
                     "a refused voltage next to a held limit: the limit stays as it was")

        // The kext takes everything back when an OD8 change does not apply.
        // It is tried again as a whole, but not for ever.
        let never = harness()
        var halves = 0
        never.engine.onSnapshot = { [unowned never] in
            guard $0.isPartial, !never.fake.notAppliedNextOD8 else { return }
            never.fake.notAppliedNextOD8 = true
            halves += 1
        }
        never.engine.choose(pair)
        never.run(ms: 10 * 60_000)
        suite.expect(never.held == nil && never.fake.owningClient == 0 && halves > 1 && halves < 20,
                     "an undervolt that never applies: tried again, then given up with nothing held (\(halves))")
        if case .gaveUp(pair, _)? = never.engine.snapshot.outcome {} else {
            suite.expect(false, "and the page says it gave up: \(String(describing: never.engine.snapshot.outcome))")
        }
        let writes = never.fake.writes.count
        never.run(ms: 5 * 60_000)
        suite.expect(never.fake.writes.count == writes, "after that nothing more is written")

        // Another choice while the second part waits.
        let changed = harness()
        changed.engine.choose(pair)
        changed.run(ms: 0)
        changed.engine.choosePower(210)
        changed.run(ms: 5_000)
        suite.expect(changed.held == .both(watts: 210, od8: volt) && changed.gapsKept, "a newer limit half way: the newer pair")
        let settled = harness()
        settled.engine.choose(pair)
        settled.run(ms: 0)
        settled.engine.choose(.power(watts: 230))
        settled.run(ms: 5_000)
        suite.expect(settled.held == .power(watts: 230) && settled.engine.snapshot.settled == .power(watts: 230)
                        && kinds(settled) == [.power(230)],
                     "choosing what the first part already holds: that is all of it")
    }

    // MARK: What puts the card back

    private static func wayBack(_ suite: TestSuite) {
        func gone(_ h: Harness) -> Bool {
            let status = h.fake.statusFor(h.connection)
            return h.held == nil && status?.holdsPower == false && status?.holdsOD8 == false
        }
        do {
            let h = holding()
            h.engine.choose(.startUp)
            h.run(ms: 2_000)
            suite.expect(gone(h) && h.replies(.release) == 1 && h.engine.snapshot.outcome == .backToStartUp,
                         "Back to the start-up values: one release, both back")
        }
        do {
            let h = holding()
            h.engine.shutdown()
            h.fake.advance(by: 2_000)
            suite.expect(gone(h) && h.replies(.release) == 1, "quitting: both back")
        }
        do {
            let h = holding()
            // The app stops answering: nothing steps the engine.
            h.fake.advance(by: 40_000)
            let status = h.fake.statusFor(h.connection)
            suite.expect(status?.holdsPower == false && status?.holdsOD8 == false && status?.flags.contains(.owned) == false,
                         "no word for 30 s: the kext takes both back on its own")
            h.run(ms: 6_000)
            suite.expect(h.held == nil && h.engine.snapshot.outcome == .lost, "and the app says the hold is gone")
        }
        do {
            let h = holding()
            h.engine.close()
            h.run(ms: 5_000)
            suite.expect(gone(h) && h.engine.snapshot.closing == .closed && h.fake.statusFor(h.connection)?.flags.contains(.armed) == false,
                         "Close changes: both back, then closed")
        }
        do {
            let h = harness()
            h.engine.choose(pair)
            h.run(ms: 0)
            h.engine.close()
            h.run(ms: 5_000)
            suite.expect(gone(h) && !kinds(h).contains(.od8(volt)) && h.engine.snapshot.closing == .closed,
                         "Close changes half way: the first part back, the second never sent")
        }
        do {
            // A curve and a raised limit under the watchdog.
            let h = harness()
            let state = Want(curve: GPUControlFanDraft.testedCurve, voltMV: 1_050)
            h.engine.choose(.both(watts: 250, od8: state))
            h.run(ms: 5_000)
            suite.expect(h.held == .both(watts: 250, od8: state), "a raised limit and a curve with a voltage")
            h.fake.tripFanWatchdog()
            h.run(ms: 6_000)
            suite.expect(gone(h) && h.engine.snapshot.stopped == .writingOff(GPUControlWriteOff.od8Watchdog.rawValue)
                            && h.notices == [.writingOff(.od8Watchdog)],
                         "the watchdog: both back, writing off, the owner hears of it")
        }
        do {
            let h = holding()
            h.fake.failNextChange = true
            h.engine.choosePower(210)
            h.run(ms: 5_000)
            suite.expect(h.held == nil && h.engine.snapshot.stopped != nil && h.fake.statusFor(h.connection)?.holdsOD8 == false,
                         "a change that is not confirmed: both back and the control stops")
        }
        do {
            let h = harness(armed: false)
            h.engine.choose(pair)
            h.run(ms: 5_000)
            suite.expect(h.engine.snapshot.outcome == .closed && h.fake.writes.isEmpty && h.replies(.set) + h.replies(.setOD8) == 0,
                         "writing not opened by the administrator: nothing is sent")
        }
        do {
            let h = harness()
            let other = h.fake.connection()
            _ = other.open()
            _ = other.setPower(watts: 220)
            h.fake.advance(by: 3_000)
            h.engine.choose(pair)
            h.run(ms: 5_000)
            suite.expect(h.engine.snapshot.outcome == .otherProgram && h.replies(.set) + h.replies(.setOD8) == 0,
                         "another program holds a limit: nothing is sent over it")
        }
    }

    private static func sleep(_ suite: TestSuite) {
        func slept(_ h: Harness) {
            h.fake.sleep()
            h.fake.advance(by: 60_000)
            h.fake.wake(driverReadAfterMs: 3_000)
            h.engine.didWake()
        }
        do {
            let h = holding()
            slept(h)
            let calls = h.replies(.set) + h.replies(.setOD8)
            h.run(ms: 60_000)
            let status = h.fake.statusFor(h.connection)
            suite.expect(h.held == nil && status?.holdsPower == false && status?.holdsOD8 == false
                            && h.replies(.set) + h.replies(.setOD8) == calls && h.engine.snapshot.outcome == .backAfterWake,
                         "after a sleep without Remember: both at their start-up values, nothing asked again")
        }
        do {
            let h = holding(reask: true)
            h.engine.reaskFilter = { Policy.checkedAgain($0, stockGfxMaxMHz: 2_359, volt: .init(min: 881, stock: 1_075), bootW: 240) }
            slept(h)
            let wokeAt = h.fake.nowMs
            h.run(ms: 1_000)
            suite.expect(h.engine.snapshot.activity == .afterWake(pair) && h.held == nil, "with Remember: waits, nothing shown as held")
            h.run(ms: 40_000)
            suite.expect(h.held == pair && Array(kinds(h).suffix(3)) == [.wayBack, .power(230), .od8(volt)] && h.gapsKept,
                         "then both again, the limit first, after the kext's own way back")
            suite.expect(h.calls(.set).last.map { $0.atMs >= wokeAt + GPUControlEngine.wakeSettleMs } == true,
                         "not in the first 15 s after the wake")
        }
        // The raise goes with the switch, the rest stays.
        func again(_ request: GPUControlRequest, overclockOn: Bool) -> GPUControlRequest? {
            Policy.checkedAgain(request, stockGfxMaxMHz: 2_359, volt: .init(min: 881, stock: 1_075),
                                overclock: .init(stock: 2_359, max: 2_800), overclockAllowed: overclockOn, bootW: 240)
        }
        suite.expect(again(.both(watts: 250, od8: volt), overclockOn: true) == .both(watts: 250, od8: volt)
                        && again(.both(watts: 250, od8: volt), overclockOn: false) == .od8(volt)
                        && again(pair, overclockOn: false) == pair,
                     "after a wake with overclocking off: a raised limit is left out, the voltage stays")
        suite.expect(again(.both(watts: 230, od8: Want(voltMV: 1_060)), overclockOn: true) == .power(watts: 230)
                        && again(.both(watts: 250, od8: Want(voltMV: 1_060)), overclockOn: false) == nil,
                     "a voltage the card does not take now: the limit alone, or nothing")
    }

    // MARK: An older kext

    private static func olderKext(_ suite: TestSuite) {
        let h = Harness { $0.takesOverclock = true }
        h.engine.refresh()
        h.run(ms: 0)
        h.engine.choosePower(230)
        h.run(ms: 3_000)
        h.engine.chooseVolt(1_050)
        h.run(ms: 6_000)
        suite.expect(h.held == .od8(volt) && kinds(h) == [.power(230), .wayBack, .od8(volt)],
                     "before 0.10.0: the limit goes back first, then the voltage, as always")
        h.engine.choosePower(230)
        h.run(ms: 6_000)
        suite.expect(h.held == .power(watts: 230), "and the other way round")
        let calls = h.replies(.set) + h.replies(.setOD8)
        h.engine.choose(pair)
        h.run(ms: 6_000)
        suite.expect(h.engine.snapshot.outcome == .oneAtATime && h.held == .power(watts: 230)
                        && h.replies(.set) + h.replies(.setOD8) == calls,
                     "the pair is never sent to it: said, and what was held stays")
        var asked = false
        for snapshot in h.snapshots { if case .both? = snapshot.held { asked = true } }
        suite.expect(!asked, "never both held")
    }

    private static func overclockSwitch(_ suite: TestSuite) {
        let h = harness()
        h.engine.choose(.both(watts: 250, od8: Want(gfxMaxMHz: 2_500, voltMV: 1_050, overclock: true)))
        h.run(ms: 5_000)
        h.engine.dropRaises()
        h.run(ms: 6_000)
        suite.expect(h.held == .od8(volt), "overclocking off: the raised limit and the raised clock go, the voltage stays")
        let lower = holding()
        let writes = lower.fake.writes.count
        lower.engine.dropRaises()
        lower.run(ms: 6_000)
        suite.expect(lower.held == pair && lower.fake.writes.count == writes, "nothing raised: nothing changes")
    }

    // MARK: The facts

    private static func facts(_ suite: TestSuite) {
        let new = FakeGPUControlKext()
        new.takesBoth = true
        let old = FakeGPUControlKext()
        func properties(_ fake: FakeGPUControlKext) -> GPUControlFacts? {
            GPUControlService.fakeControl(fake).flatMap(GPUControlFacts.init(control:))
        }
        suite.expect(properties(new)?.takesBoth == true && properties(old)?.takesBoth == false,
                     "from the properties: NotBack in WriteState came with it")
        for (fake, both) in [(new, true), (old, false)] {
            fake.arm()
            let c = fake.connection()
            _ = c.open()
            suite.expect(c.status().flatMap(GPUControlFacts.init(status:))?.takesBoth == both, "from status: the flag (\(both))")
        }
    }

    private static func cardFacts(takesBoth: Bool = true) -> GPUControlFacts {
        var f = GPUControlFacts(source: .properties)
        f.ready = true
        f.armed = true
        f.od8Ready = true
        f.takesRaise = true
        f.takesBoth = takesBoth
        f.bootW = 240
        f.powerRange = GPUControlPowerRange(source: .kext, floorW: 225, maxW: 240, ceilW: 261, stepW: 10,
                                            percentMin: -6, percentMax: 9)
        return f
    }

    // MARK: Remembering

    private static func remembered(_ suite: TestSuite) {
        let defaults = ScratchDefaults.make("gpucontrol-both")
        let all = Want(curve: GPUControlFanDraft.testedCurve, zeroRpmOff: true, gfxMaxMHz: 2_200, gfxMinMHz: 1_600, voltMV: 1_050)
        for state in [volt, all] {
            GPUControlRemembered.both(watts: 230, od8: state).save(defaults)
            suite.expect(GPUControlRemembered.load(defaults) == .both(watts: 230, od8: state), "both written and read back")
        }
        suite.expect(defaults.string(forKey: DefaultsKey.gpuControlRememberedKind) == "both",
                     "under a name of its own: an older app asks for nothing, never for one half")
        defaults.set(0, forKey: DefaultsKey.gpuControlRememberedWatts)
        suite.expect(GPUControlRemembered.load(defaults) == .nothing, "no limit in it: nothing")
        GPUControlRemembered.both(watts: 230, od8: volt).save(defaults)
        GPUControlRemembered.od8(volt).save(defaults)
        suite.expect(defaults.object(forKey: DefaultsKey.gpuControlRememberedWatts) == nil
                        && GPUControlRemembered.load(defaults) == .od8(volt), "one of them later: no old limit is left behind")
        GPUControlRemembered.nothing.save(defaults)

        suite.expect(Policy.toSave(held: pair, ownerChoseStartUp: false, active: true) == .both(watts: 230, od8: volt)
                        && Policy.toSave(held: pair, ownerChoseStartUp: false, active: false) == nil,
                     "both held: both saved, only with Remember on")

        func atLaunch(_ saved: GPUControlRemembered, _ facts: GPUControlFacts = cardFacts(),
                      overclockOn: Bool = false) -> GPUControlRequest? {
            Policy.request(remembered: saved, active: true, facts: facts, stopped: nil, stockGfxMaxMHz: 2_359,
                           kextVersion: nil, volt: .init(min: 881, stock: 1_075),
                           overclock: .init(stock: 2_359, max: 2_800), overclockAllowed: overclockOn)
        }
        let saved = GPUControlRemembered.both(watts: 230, od8: volt)
        suite.expect(atLaunch(saved) == pair, "at launch: both asked for")
        suite.expect(atLaunch(saved, cardFacts(takesBoth: false)) == nil
                        && !Policy.forgets(remembered: saved, facts: cardFacts(takesBoth: false)),
                     "an older kext at launch: neither, and it stays remembered")
        var closed = cardFacts()
        closed.armed = false
        suite.expect(atLaunch(saved, closed) == nil, "writing closed: nothing, never a password")
        var unread = cardFacts()
        unread.od8Ready = false
        suite.expect(atLaunch(saved, unread) == nil, "OD8 not read: not the limit alone either")
        suite.expect(atLaunch(.both(watts: 250, od8: volt), overclockOn: true) == .od8(volt)
                        && !Policy.forgets(remembered: .both(watts: 250, od8: volt), facts: cardFacts()),
                     "a raised limit is never asked for at launch: the undervolt goes alone")
        suite.expect(atLaunch(.both(watts: 200, od8: volt)) == nil
                        && Policy.forgets(remembered: .both(watts: 200, od8: volt), facts: cardFacts()),
                     "a limit under this card's floor: the undervolt does not go with more power than it was held at")
        suite.expect(atLaunch(.both(watts: 230, od8: Want(curve: GPUControlFanDraft.testedCurve))) == nil,
                     "a curve and a kext nobody checked it with: nothing")
    }

    // MARK: Profiles

    private static func profiles(_ suite: TestSuite) {
        let card = GPUControlProfileCard(deviceID: 0x73BF, bootW: 240, floorW: 225, ceilW: 261, stockGfxMaxMHz: 2_359,
                                         gfxMaxTopMHz: 2_800, gfxMinStockMHz: 500, voltStockMV: 1_075, voltMinMV: 881)
        func profile(_ request: GPUControlRequest) -> GPUControlProfile {
            GPUControlProfile(name: "Cool", request: request, card: card)
        }
        let data = GPUControlProfileStore(profiles: [profile(pair)]).encoded()
        suite.expect(data.flatMap(GPUControlProfileStore.decode)?.profiles == [profile(pair)], "a profile with both: written and read back")
        suite.expect(GPUControlProfiles.profile(named: "Cool", held: pair, card: card) == profile(pair), "saved from what is held")
        let half = Data(#"{"version":1,"profiles":[{"name":"Half","kind":"both","voltMV":1050,"card":{"bootW":240}}]}"#.utf8)
        suite.expect(GPUControlProfileStore.decode(half)?.profiles.isEmpty == true, "a stored pair without its limit is not half a pair")

        func load(_ request: GPUControlRequest, _ facts: GPUControlFacts = cardFacts(), overclockOn: Bool = false,
                  voltage: GPUControlVoltLogic.Limits? = .init(min: 881, stock: 1_075)) -> GPUControlProfileLoad {
            GPUControlProfiles.load(profile(request), card: card, facts: facts, stockGfxMaxMHz: 2_359, od8Ready: facts.od8Ready,
                                    kextVersion: nil, gfxMin: nil, volt: voltage,
                                    overclock: .init(stock: 2_359, max: 2_800), overclockAllowed: overclockOn)
        }
        suite.expect(load(pair).request == pair && load(pair).blocked == nil && load(pair).leftOut.isEmpty, "loaded: both go out")
        suite.expect(load(pair, cardFacts(takesBoth: false)).blocked == .oneAtATime && load(pair, cardFacts(takesBoth: false)).request == nil,
                     "an older kext: said, and neither goes out")
        let raise = load(.both(watts: 250, od8: volt))
        suite.expect(raise.request == .od8(volt) && raise.leftOut == [.power] && raise.raiseNeedsOverclock,
                     "a raised limit with overclocking off: left out and said, the undervolt goes")
        suite.expect(load(.both(watts: 250, od8: volt), overclockOn: true).request == .both(watts: 250, od8: volt), "with it on: both")
        suite.expect(load(.both(watts: 200, od8: volt)).request == nil && load(.both(watts: 200, od8: volt)).blocked == .outOfRange,
                     "a limit this card does not take: the undervolt does not go with more power")
        let noVolt = load(pair, voltage: nil)
        suite.expect(noVolt.request == .power(watts: 230) && noVolt.leftOut == [.volt] && noVolt.blocked == nil,
                     "a card without a voltage now: the limit goes, the voltage is named")
        // A profile is the whole state: with only an undervolt in it, a held
        // limit goes back.
        let h = holding()
        h.engine.choose(.od8(volt))
        h.run(ms: 3_000)
        suite.expect(h.held == .od8(volt) && kinds(h).last == .limitBack, "a profile with the undervolt alone puts the limit back")
        suite.expect(GPUControlProfiles.match([profile(pair)], held: pair) == "Cool"
                        && GPUControlProfiles.match([profile(pair)], held: .power(watts: 230)) == nil,
                     "it matches both held, not one of them")
    }

    // MARK: The page

    private static func page(_ suite: TestSuite) {
        let s = GPUControlPageStrings.enUS
        func input(_ held: GPUControlRequest, takesBoth: Bool = true, partial: Bool = false) -> GPUControlPageInput {
            var snapshot = GPUControlSnapshot()
            snapshot.held = held
            snapshot.isPartial = partial
            return GPUControlPageInput(facts: cardFacts(takesBoth: takesBoth), state: .heldByApp(held), snapshot: snapshot)
        }
        suite.expect(input(pair).stateTitle(s, short: false) == "RyzenStatus is holding 230 W and a GFX voltage of 1050 mV",
                     "the state names both")
        suite.expect(input(pair).stateTitle(s, short: true) == "RyzenStatus is holding 230 W and OD8", "the panel row, in short")
        suite.expect(input(pair).heldOD8 == volt && input(pair).held?.limitW == 230 && !input(pair).limitGoesBackFirst,
                     "each control finds its own part, and nothing warns of a way back")
        suite.expect(input(.power(watts: 230), takesBoth: false).limitGoesBackFirst && !input(.od8(volt), takesBoth: false).limitGoesBackFirst,
                     "an older kext with a limit held: the controls say it goes back first")
        suite.expect(input(.od8(volt), partial: true).heldOD8 == .stock && input(.od8(volt)).heldOD8 == volt,
                     "half way the controls keep still: they follow once, when all of it is held")
        var snapshot = GPUControlSnapshot()
        snapshot.activity = .applying(pair)
        suite.expect(GPUControlPageLogic.shownWatts(facts: cardFacts(), snapshot: snapshot) == 230, "asked for: the limit in the pair")
        snapshot.activity = .applying(.od8(volt))
        var held = cardFacts()
        held.heldW = 230
        suite.expect(GPUControlPageLogic.shownWatts(facts: held, snapshot: snapshot) == 240,
                     "a request without a limit gives the limit back: the start-up value")
        held.takesBoth = false
        suite.expect(GPUControlPageLogic.shownWatts(facts: held, snapshot: snapshot) == 230, "an older kext: what is held until it goes back")
        snapshot.activity = .afterWake(pair)
        suite.expect(GPUControlPageNote.make(snapshot, s)?.sentence == s.reaskingBoth, "after a wake: both are being asked for again")
        snapshot.activity = .none
        snapshot.outcome = .oneAtATime
        suite.expect(GPUControlPageNote.make(snapshot, s) == GPUControlPageNote(sentence: s.exclusiveNote, kextText: nil, isProblem: true),
                     "a kext that holds one at a time: said")
    }

    private static func strings(_ suite: TestSuite) {
        for language in AppLanguage.allCases {
            let t = FeatureStrings.gpuControlPage(language)
            let title = t.od8Held(volt, watts: 230)
            suite.expect(title.contains("230") && title.contains("1050") && title != t.od8Held(volt), "\(language.rawValue): both in the state")
            suite.expect(String(format: t.heldBothShortFormat, 230).count <= 40 && t.heldBothShortFormat.contains("OD8"),
                         "\(language.rawValue): the short form fits the panel row")
            suite.expect(t.togetherNote != t.exclusiveNote && !t.togetherNote.contains("%") && !t.reaskingBoth.contains("%"),
                         "\(language.rawValue): the note for a kext that holds both")
            let o = FeatureStrings.gpuControlOverclock(language)
            suite.expect(o.ocFooterTogether != o.ocFooter && !o.ocFooterTogether.isEmpty, "\(language.rawValue): the overclock note")
            let p = FeatureStrings.gpuControlProfile(language)
            suite.expect(!p.blockedOneAtATime.isEmpty && p.blockedOneAtATime != p.blockedOutOfRange, "\(language.rawValue): the profile's reason")
            guard language != .enUS else { continue }
            suite.expect(t.togetherNote != GPUControlPageStrings.enUS.togetherNote && t.reaskingBoth != GPUControlPageStrings.enUS.reaskingBoth
                            && o.ocFooterTogether != GPUControlOverclockStrings.enUS.ocFooterTogether
                            && p.blockedOneAtATime != GPUControlProfileStrings.enUS.blockedOneAtATime,
                         "\(language.rawValue): translated")
        }
    }
}
